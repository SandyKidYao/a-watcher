import Foundation

protocol SessionParser: Sendable {
    var state: ParserState { get set }
    mutating func consume(_ line: Data, offset: UInt64) -> [UsageRecord]
}
extension CodexParser: SessionParser {}
extension ClaudeParser: SessionParser {}

public protocol AgentQuotaClient: Sendable {
    func lastKnown() async -> QuotaSnapshot?
    func refresh(manual: Bool) async throws -> QuotaSnapshot
}
extension CodexQuotaClient: AgentQuotaClient {}
extension ClaudeQuotaClient: AgentQuotaClient {}

public protocol AgentStatusFeed: Actor {
    nonisolated var directory: URL { get }
    func update(paths: [String], now: Date) -> [String: SessionRecord]
}

struct LedgerPolicy: Sendable {
    typealias Match = @Sendable (SQLiteStore, String, String, [String: IndexedFile]) throws -> Bool
    let insert: @Sendable (SQLiteStore, UsageRecord, String, Bool) throws -> Void
    var matchFork: Match?

    static let codexPrefix = Self(insert: { store, record, path, fork in
        let excluded = try fork && !store.forkResolved(record.sessionID)
        try store.insertUsage(record, path: path, excluded: excluded)
    }, matchFork: { try $0.reconcilePrefix(child: $1, parent: $2, files: $3) })

    static let streamingResponses = Self(insert: { store, record, path, _ in
        try store.mergeStreamingResponse(record, path: path)
    })

    /// Records carry globally stable identities; copies collapse in canonical_usage.
    static let identified = Self(insert: { store, record, path, _ in
        try store.insertUsage(record, path: path, excluded: false)
    })

    static let piEntries = Self(insert: { store, record, path, fork in
        if fork {
            try store.run("UPDATE forks SET resolved=0 WHERE session=? AND resolved=1", [.text(record.sessionID)])
        }
        try store.insertUsage(record, path: path, excluded: fork)
    }, matchFork: { try $0.reconcileEntryIDs(child: $1, parent: $2, files: $3) })
}

/// Built-in adapters share file observation, indexing and presentation.
public struct AgentSource: Sendable {
    public let name: String
    public let shortName: String
    public let directories: [String]
    let environmentKey: String
    let defaultHome: String
    public let watchDirectory: String
    let ledger: LedgerPolicy
    let parser: @Sendable (ParserState, String) -> any SessionParser
    let headerDirectory: @Sendable ([String: Any]) -> String?
    public var applicationID: String? = nil
    public var darkAsset: String? = nil
    public var symbol = "app"
    var sessionDirectoryEnvironment: String? = nil
    public var reasoning = false
    public var billing = false
    public var statusFeed: (@Sendable (URL, URL) -> any AgentStatusFeed)? = nil
    public var quotaAuthFile: String? = nil
    public var automaticQuotaInterval: TimeInterval = 0
    public var quotaClient: (@Sendable (URL, URL) -> any AgentQuotaClient)? = nil
    public var weeklyWindow: @Sendable (QuotaWindow) -> Bool = { _ in false }
    /// Shown on the detail page when the source has no account quota client.
    public var quotaNote = "额度取决于模型服务商"
    /// Session log format generation encoded in a file name; nil = not a log.
    var generation: @Sendable (String) -> Int? = { $0.hasSuffix(".jsonl") ? 0 : nil }
    /// When set, each session directory contributes only its newest generation,
    /// and that generation must equal this value to be parsed.
    var currentGeneration: Int? = nil
    /// Paths relative to a transcript directory that indicate storage this build cannot read.
    var unsupportedMarkers: [String] = []

    public func isTranscript(_ url: URL) -> Bool { generation(url.lastPathComponent) != nil }
    /// Provisional session identity before the header is read. Sources whose
    /// file names repeat across sessions must wait for the header instead.
    func provisionalID(_ url: URL) -> String { currentGeneration == nil ? url.deletingPathExtension().lastPathComponent : "" }
    /// Choose readable logs; count files left unread because of their format.
    func selectTranscripts(_ urls: [URL]) -> (urls: [URL], unsupported: Int) {
        guard let current = currentGeneration else { return (urls, 0) }
        var newest: [String: (URL, Int)] = [:]
        for url in urls {
            guard let version = generation(url.lastPathComponent) else { continue }
            let folder = url.deletingLastPathComponent().path
            if let known = newest[folder], known.1 > version || (known.1 == version && known.0.pathExtension == "zstd") { continue }
            newest[folder] = (url, version)
        }
        let chosen = Set(newest.values.filter { $0.1 == current }.map(\.0))
        return (urls.filter { chosen.contains($0) }, newest.count - chosen.count)
    }

    public func sessionOverride(_ argument: String?) -> URL? {
        guard let key = sessionDirectoryEnvironment, let path = argument ?? ProcessInfo.processInfo.environment[key], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath()
    }
    func transcriptDirectories(root: URL, override: URL?) -> [URL] {
        if let override { return [override] }
        return directories.map { root.appendingPathComponent($0) }
    }
    public func root(override: String?) -> URL {
        URL(fileURLWithPath: override ?? ProcessInfo.processInfo.environment[environmentKey] ??
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(defaultHome).path).standardizedFileURL.resolvingSymlinksInPath()
    }
}
extension AgentProvider {
    public var source: AgentSource {
        switch self {
        case .codex: Self.codexSource
        case .claude: Self.claudeSource
        case .pi: Self.piSource
        case .dsh: Self.dshSource
        }
    }
    private static let codexSource = AgentSource(
        name: "Codex", shortName: "Codex", directories: ["sessions", "archived_sessions"],
        environmentKey: "CODEX_HOME", defaultHome: ".codex", watchDirectory: "",
        ledger: .codexPrefix, parser: { state, _ in CodexParser(state: state) },
        headerDirectory: { record in
            guard record["type"] as? String == "session_meta" else { return nil }
            return (record["payload"] as? [String: Any])?["cwd"] as? String
        },
        applicationID: "com.openai.codex", darkAsset: "codex-dark", reasoning: true, quotaAuthFile: "auth.json",
        quotaClient: { root, directory in
            CodexQuotaClient(root: root, cacheFile: directory.appendingPathComponent("quota-\(stableHash(root.path).prefix(16)).json"))
        },
        weeklyWindow: { $0.name == "Codex" && $0.seconds == 604800 }
    )

    private static let claudeSource = AgentSource(
        name: "Claude Code", shortName: "Claude", directories: ["projects"],
        environmentKey: "CLAUDE_CONFIG_DIR", defaultHome: ".claude", watchDirectory: "projects",
        ledger: .streamingResponses, parser: { ClaudeParser(state: $0, fileID: $1) },
        headerDirectory: { $0["cwd"] as? String }, billing: true, automaticQuotaInterval: 600,
        quotaClient: { root, directory in
            ClaudeQuotaClient(root: root, cacheFile: directory.appendingPathComponent("quota-claude-\(stableHash(root.path).prefix(16)).json"))
        },
        weeklyWindow: { $0.id == "seven_day" }
    )

    private static let piSource = AgentSource(
        name: "Pi", shortName: "Pi", directories: ["sessions"],
        environmentKey: "PI_CODING_AGENT_DIR", defaultHome: ".pi/agent", watchDirectory: "sessions",
        ledger: .piEntries, parser: { state, _ in PiParser(state: state) },
        headerDirectory: { $0["type"] as? String == "session" ? $0["cwd"] as? String : nil },
        darkAsset: "pi-dark", symbol: "p.circle", sessionDirectoryEnvironment: "PI_CODING_AGENT_SESSION_DIR",
        statusFeed: { root, directory in
            PiStatusReader(directory: directory.appendingPathComponent("pi-status"), agentRoot: root)
        }
    )

    /// DeepSeek Harness keeps one directory per session holding
    /// `session[.vN].jsonl[.zstd]`; readers use the newest generation.
    private static let dshSource: AgentSource = {
        var source = AgentSource(
            name: "DeepSeek Harness", shortName: "DSH", directories: ["sessions"],
            environmentKey: "DSH_HOME", defaultHome: ".dsh", watchDirectory: "sessions",
            ledger: .identified, parser: { state, _ in DshParser(state: state) },
            headerDirectory: { $0["type"] as? String == "session" ? $0["cwd"] as? String : nil },
            symbol: "d.circle"
        )
        source.quotaNote = "DeepSeek Harness 没有 7 日额度窗口"
        source.generation = dshGeneration
        source.currentGeneration = DshParser.formatVersion
        source.unsupportedMarkers = [".segments"] // optional SQLite session backend
        return source
    }()
}

/// `session.jsonl[.zstd]` is generation 0; `session.vN.jsonl[.zstd]` is N.
@Sendable func dshGeneration(_ name: String) -> Int? {
    var stem = Substring(name)
    if stem.hasSuffix(".zstd") { stem = stem.dropLast(5) }
    guard stem.hasSuffix(".jsonl"), stem.hasPrefix("session") else { return nil }
    stem = stem.dropLast(6).dropFirst(7)
    if stem.isEmpty { return 0 }
    guard stem.hasPrefix(".v"), let version = Int(stem.dropFirst(2)), version > 0, version < 1000,
          String(version) == stem.dropFirst(2) else { return nil }
    return version
}

