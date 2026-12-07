import Foundation

/// DeepSeek Harness v4 session events: `{type, seq, time, data}` after a
/// `session` header. Reads usage and lifecycle metadata only.
struct DshParser: SessionParser {
    static let formatVersion = 4
    static let questionTool = "ask_user_question"
    var state: ParserState

    mutating func consume(_ line: Data, offset: UInt64) -> [UsageRecord] {
        guard let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = entry["type"] as? String else { state.malformed += 1; return [] }
        state.session.provider = .dsh
        if type == "session" {
            guard let id = entry["id"] as? String, !id.isEmpty, id.utf8.count <= 256,
                  integer(entry["version"]) == Int64(Self.formatVersion) else { state.malformed += 1; state.session.id = ""; return [] }
            let created = milliseconds(entry["createdAt"])
            state.session.id = id
            state.session.project = AgentProvider.dsh.name
            if let created { state.session.observedAt = max(created, state.session.observedAt) }
            if let cwd = entry["cwd"] as? String { state.session.observeDirectory(cwd, at: created) }
            return []
        }
        guard !state.session.id.isEmpty else { return [] }
        let time = milliseconds(entry["time"])
        let data = entry["data"] as? [String: Any] ?? [:]
        observe(type, data, at: time)
        switch type {
        case "assistant/message":
            let message = data["message"] as? [String: Any]
            let source = message?["source"] as? [String: Any]
            guard let usage = data["usage"] as? [String: Any] else {
                // A model reply without usage leaves the ledger incomplete.
                if source?["kind"] as? String == "model" { state.malformed += 1 }
                return []
            }
            return record(usage, identity: message?["id"] as? String, kind: "m", model: source?["model"] as? String, at: time, compaction: false)
        case "compaction/summary":
            guard let usage = data["usage"] as? [String: Any] else { return [] }
            return record(usage, identity: data["compactionId"] as? String, kind: "c", model: data["model"] as? String, at: time, compaction: true)
        default: return []
        }
    }

    /// Each transition depends only on the session record and one event, so a
    /// live reader that keeps the record (not parser state) agrees. Parallel
    /// tool calls are common: only the matching answer or decision ends a wait.
    private mutating func observe(_ type: String, _ data: [String: Any], at time: Date?) {
        if type == "workspace-root/change", let cwd = data["cwd"] as? String { state.session.observeDirectory(cwd, at: time) }
        guard let time, time >= state.session.observedAt else { return }
        let waiting = state.session.waitingFor != nil && state.session.status.needsAttention
        var next: SessionStatus?
        switch type {
        case "turn/start", "step/start": next = waiting ? nil : .running
        case "tool/call":
            let name = data["name"] as? String
            state.session.tool = name.map { String($0.prefix(128)) }
            if name == Self.questionTool {
                next = .waitingInput; state.session.waitingFor = "call:" + (data["callId"] as? String ?? "")
            } else { next = waiting ? nil : .tool }
        case "tool/result":
            let call = (data["message"] as? [String: Any])?["toolCallId"] as? String ?? data["callId"] as? String
            if waiting { if state.session.waitingFor == "call:" + (call ?? "") { next = .running; state.session.waitingFor = nil } }
            else { next = .running }
        case "approval/asked":
            next = .waitingApproval; state.session.waitingFor = "approval:" + (data["id"] as? String ?? "")
        case "approval/decided":
            if state.session.waitingFor == "approval:" + (data["id"] as? String ?? "") { next = .running; state.session.waitingFor = nil }
        case "turn/end":
            state.session.tool = nil; state.session.waitingFor = nil
            switch ((data["reason"] as? [String: Any])?["kind"] as? String) {
            case "completed": next = .idle
            case "aborted", "interrupted", "blocked": next = .interrupted
            case "error": next = .error
            default: next = .unknown // max-tokens, forked seed closers, future kinds
            }
        default: break
        }
        state.session.observedAt = time
        if let next { state.session.status = next }
    }

    private mutating func record(_ usage: [String: Any], identity: String?, kind: String, model: String?, at time: Date?, compaction: Bool) -> [UsageRecord] {
        guard let identity, !identity.isEmpty, identity.utf8.count <= 256, let time,
              let input = integer(usage["inputTokens"]), let output = integer(usage["outputTokens"]) else { state.malformed += 1; return [] }
        let read = integer(usage["cacheReadTokens"]) ?? 0, write = integer(usage["cacheWriteTokens"]) ?? 0
        let (subtotal, first) = input.addingReportingOverflow(read)
        let (combined, second) = subtotal.addingReportingOverflow(write)
        let (total, third) = combined.addingReportingOverflow(output)
        // inputTokens excludes cache; totalTokens, when present, must agree.
        guard !first, !second, !third, usage["totalTokens"] == nil || integer(usage["totalTokens"]) == total else { state.malformed += 1; return [] }
        let name = String((model ?? "unknown").prefix(256))
        if name != "unknown" { state.session.model = name }
        state.ordinal += 1
        // Message and compaction IDs survive fork copies, so a copied record
        // shares its key with the original and is counted once.
        return [UsageRecord(key: "dsh:\(kind):" + stableHash(identity), sessionID: state.session.id, ordinal: state.ordinal,
                            timestamp: time, model: name, tier: "unknown",
                            tokens: TokenUsage(input: combined, cached: read, cacheWrite: write, output: output, reasoning: integer(usage["reasoningTokens"]) ?? 0),
                            compaction: compaction)]
    }

    private func milliseconds(_ value: Any?) -> Date? {
        guard let value = integer(value), value < 32_503_680_000_000 else { return nil }
        return Date(timeIntervalSince1970: Double(value) / 1000)
    }
}
