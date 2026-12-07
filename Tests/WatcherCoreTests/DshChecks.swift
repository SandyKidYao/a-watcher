import Foundation
import WatcherCore

// DeepSeek Harness checks. Synthetic data only: no prompts, tool input or credentials.

private struct DshCheckFailure: Error, CustomStringConvertible {
    let description: String
}
private func check(_ condition: Bool, _ message: @autoclosure () -> String = "", line: UInt = #line) throws {
    if !condition { throw DshCheckFailure(description: "line \(line): \(message())") }
}
private func line(_ value: [String: Any]) throws -> Data {
    var data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]); data.append(10); return data
}
/// A valid Zstandard frame made of raw (stored) blocks, without a checksum.
private func rawFrame(_ payload: Data) -> Data {
    var frame = Data([0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x38]) // magic, descriptor, 128 KiB window
    var rest = payload[...]
    repeat {
        let chunk = rest.prefix(128 * 1024); rest = rest.dropFirst(chunk.count)
        let header = UInt32(chunk.count) << 3 | (rest.isEmpty ? 1 : 0)
        frame.append(contentsOf: [UInt8(header & 0xFF), UInt8(header >> 8 & 0xFF), UInt8(header >> 16 & 0xFF)])
        frame.append(contentsOf: chunk)
    } while !rest.isEmpty
    return frame
}
/// Produced by `zstd --check -19`: an entropy-coded, checksummed frame holding
/// a v4 header and one assistant message (300 + 600 cached input, 50 output).
private let compressedFixture = Data(base64Encoded: "KLUv/QRofQYAIs0mGVB3DrPboRWd+HQbC92Z9Xm7/3LyYmacGQLA933DoUyyq0amXGYjRx6dVUU815WqpjOrZoefnJ7A0AJpl63d+Qg/7awqlRwsq/jwAcSUF+/Fy5aTWIr24RB/LR9+Icm8lNBVNlNmCXyPeAoO7Y26diw8fm7O4YAoCRHfy9yWizmHXyxrjj7BJBd7/KSHRsRWO3ytKPPy49fq+l4TADVJlwoMh+L2BWFjA47hT1hk5YW1kuVnGz3CMx9IxQwsFTFcBioM6QwFwyWtVxEDRQe4TQ==")!

private func folder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("a-watcher-dsh-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath()
}
private func header(_ id: String, cwd: String = "/synthetic/dsh", version: Int = 4, seeded: Bool = false, at ms: Int64) -> [String: Any] {
    ["type": "session", "version": version, "id": id, "createdAt": ms, "cwd": cwd, "isSeeded": seeded]
}
private func event(_ type: String, _ seq: Int, at ms: Int64, _ data: [String: Any] = [:]) -> [String: Any] {
    ["type": type, "seq": seq, "time": ms, "data": data]
}
private func reply(_ id: String, _ seq: Int, at ms: Int64, input: Int = 100, read: Int = 0, output: Int = 10, total: Int? = nil) -> [String: Any] {
    var usage: [String: Any] = ["inputTokens": input, "cacheReadTokens": read, "outputTokens": output]
    usage["totalTokens"] = total ?? input + read + output
    return event("assistant/message", seq, at: ms, ["turn": 1, "step": seq, "usage": usage,
        "message": ["id": id, "role": "assistant", "content": [], "source": ["kind": "model", "provider": "synthetic", "model": "deepseek-v4-flash"]]])
}
private func sessionFile(_ root: URL, _ name: String, _ file: String = "session.v4.jsonl.zstd") throws -> URL {
    let directory = root.appendingPathComponent("sessions/--synthetic-dsh--/\(name)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appendingPathComponent(file)
}
private func append(_ data: Data, to url: URL) throws {
    guard let handle = FileHandle(forWritingAtPath: url.path) else { try data.write(to: url); return }
    defer { try? handle.close() }
    try handle.seekToEnd(); try handle.write(contentsOf: data)
}

/// S1–S3: frames are consumed whole; a torn tail waits; a damaged frame is skipped.
func dshZstdFramesAdvanceOnlyWhenComplete() throws {
    let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("session.v4.jsonl.zstd")
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    let first = rawFrame(try line(header("s1", at: now)) + line(event("turn/start", 0, at: now)))
    let second = rawFrame(try line(reply("m1", 1, at: now)))
    try (first + second.prefix(9)).write(to: url)
    var lines: [Data] = []
    let torn = try TranscriptReader.read(url, cursor: ReadCursor()) { data, _ in lines.append(data) }
    try check(lines.count == 2 && torn.cursor.offset == UInt64(first.count) && torn.skipped == 0, "torn tail must wait at the frame boundary")
    try append(second.dropFirst(9), to: url)
    let resumed = try TranscriptReader.read(url, cursor: torn.cursor) { data, _ in lines.append(data) }
    try check(lines.count == 3 && resumed.cursor.offset == UInt64(first.count + second.count), "completed frame must be read once")
    // Entropy-coded frame from the reference encoder, then one with a damaged payload.
    var damaged = compressedFixture
    damaged[damaged.count / 2] ^= 0xFF
    try append(compressedFixture + damaged + second, to: url)
    var decoded: [[String: Any]] = []
    let mixed = try TranscriptReader.read(url, cursor: resumed.cursor) { data, _ in
        decoded.append(try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:])
    }
    try check(decoded.count == 3 && decoded.first?["id"] as? String == "real-fixture", "reference frame decodes; damaged frame skipped, later frame kept: \(decoded.count)")
    try check(mixed.skipped == 1 && !mixed.cursor.dropping, "damaged frame counts as skipped")
    // Bad magic: the remainder cannot be framed and stays marked.
    try append(Data([0x01, 0x02, 0x03, 0x04, 0x05]), to: url)
    let corrupt = try TranscriptReader.read(url, cursor: mixed.cursor) { _, _ in }
    try check(corrupt.cursor.dropping && corrupt.skipped == 0, "unframeable remainder is marked once, by the cursor")
}

/// S4, S12 and coverage: fork copies count once; newest generation wins; old formats are partial.
func dshLedgerDedupesForksAndSelectsGenerations() async throws {
    let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(), ms = Int64(now.timeIntervalSince1970 * 1000) - 10_000
    let parent = try line(header("parent", at: ms)) + line(reply("shared", 0, at: ms, input: 100, read: 400, output: 20))
    try rawFrame(parent).write(to: try sessionFile(root, "session-parent"))
    let fork = try line(header("child", seeded: true, at: ms)) + line(reply("shared", 0, at: ms, input: 100, read: 400, output: 20))
        + line(event("session/end-seed", 1, at: ms, ["inherited": true])) + line(reply("own", 2, at: ms + 1000, input: 30, output: 5))
    try (rawFrame(fork.prefix(through: fork.firstIndex(of: 10)!)) + rawFrame(fork.dropFirst(fork.firstIndex(of: 10)! + 1)))
        .write(to: try sessionFile(root, "session-child"))
    // An older generation beside a plain-text current one: only v4 is read.
    let legacy = try sessionFile(root, "session-upgraded", "session.jsonl.zstd")
    try rawFrame(try line(header("upgraded", version: 0, at: ms)) + line(reply("old", 0, at: ms, input: 9999))).write(to: legacy)
    try (line(header("upgraded", at: ms)) + line(reply("new", 0, at: ms, input: 7, output: 3))).write(to: try sessionFile(root, "session-upgraded", "session.v4.jsonl"))
    let database = root.appendingPathComponent("ledger.sqlite")
    let index = try AgentIndex(root: root, database: database, provider: .dsh)
    let clean = try await index.scanStep(now: now)
    try check(clean.usage.tokens.total == 520 + 35 + 10, "fork copy must count once: \(clean.usage.tokens.total)")
    try check(clean.usage.tokens.cached == 400 && !clean.usage.isPartial && clean.usage.unsupportedFiles == 0, "cache read is part of input")
    try check(clean.sessions.count == 3 && clean.sessions.allSatisfy { $0.provider == .dsh && $0.project == "dsh" }, "sessions: \(clean.sessions.map(\.project))")
    // A session left only in an old generation is reported, not guessed.
    try rawFrame(try line(header("ancient", version: 0, at: ms))).write(to: try sessionFile(root, "session-ancient", "session.jsonl.zstd"))
    // A reply whose total disagrees with its parts is not counted.
    try (line(header("odd", at: ms)) + line(reply("odd", 0, at: ms, input: 1, output: 1, total: 5))).write(to: try sessionFile(root, "session-odd", "session.v4.jsonl"))
    await index.invalidate()
    let partial = try await index.scanStep(now: now)
    try check(partial.usage.unsupportedFiles == 1 && partial.usage.skippedLines == 1 && partial.usage.isPartial && partial.usage.tokens.total == 565, "partial coverage: \(partial.usage)")
    // A damaged frame in a readable log reduces coverage without hiding the rest.
    var damaged = compressedFixture; damaged[damaged.count / 2] ^= 0xFF
    try (rawFrame(try line(header("damaged", at: ms))) + damaged + rawFrame(try line(reply("after", 1, at: ms, input: 1, output: 1))))
        .write(to: try sessionFile(root, "session-damaged"))
    await index.invalidate()
    let damagedScan = try await index.scanStep(now: now)
    try check(damagedScan.usage.skippedLines == 2 && damagedScan.usage.tokens.total == 567, "damaged frame is partial: \(damagedScan.usage.skippedLines) \(damagedScan.usage.tokens.total)")
    let restarted = try AgentIndex(root: root, database: database, provider: .dsh)
    let history = try await restarted.history(year: Calendar.current.component(.year, from: now), now: now)
    try check(history.days.map(\.tokens.total).reduce(0, +) == 567, "history reads the cached ledger")
    // Not installed: nothing to count is complete, not unknown.
    let absent = try AgentIndex(root: root.appendingPathComponent("missing"), database: root.appendingPathComponent("absent.sqlite"), provider: .dsh)
    _ = try await absent.scanStep(now: now)
    let none = try await absent.history(year: Calendar.current.component(.year, from: now), now: now)
    try check(!none.isPartial && none.days.isEmpty, "an absent source is not partial")
}

/// S5–S8, S10: lifecycle from log events, read incrementally like the live reader does.
func dshLiveStatusFollowsTurnEvents() async throws {
    let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: project.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: project.appendingPathComponent("app"), withIntermediateDirectories: true)
    let url = try sessionFile(root, "session-live")
    let reader = LiveStatusReader(root: root, provider: .dsh)
    var ms = Int64(Date().timeIntervalSince1970 * 1000) - 60_000
    func step(_ events: [[String: Any]]) async throws -> SessionRecord? {
        try append(rawFrame(events.reduce(Data()) { $0 + (try! line($1)) }), to: url)
        return await reader.update(paths: [url.path]).first { $0.id == "live" }
    }
    func next() -> Int64 { ms += 1000; return ms }
    let started = try await step([header("live", cwd: project.appendingPathComponent("app").path, at: next()), event("turn/start", 0, at: next())])
    try check(started?.status == .running && started?.project == "repo", "turn start: \(String(describing: started?.status)) \(String(describing: started?.project))")
    func result(_ seq: Int, _ call: String) -> [String: Any] { event("tool/result", seq, at: next(), ["message": ["role": "tool", "toolCallId": call]]) }
    let tool = try await step([event("tool/call", 1, at: next(), ["name": "bash", "callId": "c1"])])
    try check(tool?.status == .tool, "tool call")
    // Parallel calls: another call or result must not end a pending approval.
    let asked = try await step([event("approval/asked", 2, at: next(), ["id": "a1", "toolName": "bash"]), event("tool/call", 2, at: next(), ["name": "read", "callId": "c0"]), result(2, "c0")])
    try check(asked?.status == .waitingApproval, "approval wait survives a parallel call: \(String(describing: asked?.status))")
    let other = try await step([event("approval/decided", 3, at: next(), ["id": "other", "outcome": "approved"])])
    try check(other?.status == .waitingApproval, "an unrelated decision keeps the wait")
    let decided = try await step([event("approval/decided", 3, at: next(), ["id": "a1", "outcome": "approved"])])
    try check(decided?.status == .running, "approval decided")
    let question = try await step([event("tool/call", 4, at: next(), ["name": "ask_user_question", "callId": "c2"]), event("tool/call", 4, at: next(), ["name": "bash", "callId": "c3"]), result(4, "c3")])
    try check(question?.status == .waitingInput, "question survives a parallel result: \(String(describing: question?.status))")
    let moved = try await step([result(5, "c2"), event("workspace-root/change", 6, at: next(), ["cwd": root.path])])
    try check(moved?.status == .running && moved?.project == "repo" && moved?.directory == root.path, "project stays anchored")
    let completed = try await step([event("turn/end", 7, at: next(), ["reason": ["kind": "completed"]])])
    try check(completed?.status == .idle, "completed")
    let endings: [(String, SessionStatus)] = [("error", .error), ("aborted", .interrupted), ("interrupted", .interrupted), ("blocked", .interrupted), ("max-tokens", .unknown), ("forked", .unknown)]
    for (kind, expected) in endings {
        let status = try await step([event("turn/start", 8, at: next()), event("turn/end", 9, at: next(), ["reason": ["kind": kind]])])?.status
        try check(status == expected, "\(kind) -> \(String(describing: status))")
    }
}

/// A large compressed log without a cached cursor: header first, then the tail.
func dshLiveBootstrapUsesFrameBoundary() async throws {
    let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
    let url = try sessionFile(root, "session-large")
    let ms = Int64(Date().timeIntervalSince1970 * 1000) - 5000
    var data = rawFrame(try line(header("large", at: ms)))
    let filler = try line(event("session/title", 1, at: ms, ["title": String(repeating: "x", count: 4000)]))
    for _ in 0..<700 { data.append(rawFrame(filler)) }
    data.append(rawFrame(try line(event("turn/start", 2, at: ms + 1000))))
    try data.write(to: url)
    try check(data.count > 2 * 1024 * 1024, "fixture must exceed the bootstrap window")
    let reader = LiveStatusReader(root: root, provider: .dsh)
    var sessions = await reader.update(paths: [url.path])
    while await reader.hasPendingUpdates { sessions = await reader.update(paths: []) }
    try check(sessions.count == 1 && sessions.first?.id == "large" && sessions.first?.status == .running, "tail after header: \(sessions.map(\.status))")
}
