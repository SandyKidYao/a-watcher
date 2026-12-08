import AppKit
import SwiftUI
import Combine
import WatcherCore
import Sparkle

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private var item: NSStatusItem?
    private var panel: MenuPanel?
    private var model: WatcherModel?
    private var activity = ActivityTracker()
    private var activityIcon: ActivityIconView?
    private var receiptsURL: URL?
    private var expiryTask: Task<Void, Never>?
    private var expiryAt: Date?
    private var motionSubscription: AnyCancellable?
    private var activityLog: URL?
    private var lastLoggedActivity = ""
    private var updaterController: SPUStandardUpdaterController?
    func applicationDidFinishLaunching(_ notification: Notification) {
        let launchArgs = CommandLine.arguments
        if let i = launchArgs.firstIndex(of: "--export-motion"), launchArgs.count > i + 1 {
            let directory = URL(fileURLWithPath: launchArgs[i + 1])
            Task { await MotionPreview.export(to: directory); NSApp.terminate(nil) }
            return
        }
        if let i = launchArgs.firstIndex(of: "--export-icon-states"), launchArgs.count > i + 1 {
            let directory = URL(fileURLWithPath: launchArgs[i + 1])
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            exportIconStates(to: directory); NSApp.terminate(nil); return
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let activityIcon = ActivityIconView(frame: NSRect(x: 0, y: 0, width: 24, height: 22))
        item.length = 28
        activityIcon.frame.origin.x = 2
        item.button?.addSubview(activityIcon); self.activityIcon = activityIcon
        item.button?.setAccessibilityLabel("Agent Watcher，查看各 Agent 的工作状态")
        item.button?.target = self; item.button?.action = #selector(toggle)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        self.item = item
        let model = WatcherModel()
        self.model = model
        receiptsURL = model.dataDirectory.appendingPathComponent("completion-\(stableHash([.codex, .claude].compactMap { model.roots[$0]?.path }.joined(separator: "|")).prefix(16)).json")
        if let url = receiptsURL, let data = try? Data(contentsOf: url), data.count <= 65536,
           let receipts = try? JSONDecoder().decode(CompletionReceipts.self, from: data) { activity = ActivityTracker(receipts: receipts) }
        activityIcon.apply(activity.current(), animate: false)
        motionSubscription = MotionMonitor.shared.$enabled.dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateStatus() }
        }
        model.resize = { [weak self] height in self?.panel?.place(NSSize(width: self?.model?.panelWidth ?? 320, height: height)) }
        model.changed = { [weak self] in self?.updateStatus() }
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--export-showcase"), args.count > i + 1 {
            model.offline = true
            let directory = URL(fileURLWithPath: args[i + 1])
            Task { await self.exportShowcase(to: directory); NSApp.terminate(nil) }
            return
        }
        model.start()
        // Preview/smoke runs must not make update requests or show updater windows.
        if !args.contains("--export-preview"), !args.contains("--smoke-seconds"),
           Bundle.main.bundleURL.pathExtension == "app",
           let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
           Data(base64Encoded: key)?.count == 32 {
            updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        }
        if let i = args.firstIndex(of: "--activity-log"), args.count > i + 1 { activityLog = URL(fileURLWithPath: args[i + 1]) }
        if args.contains("--show") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.toggle() } }
        if let i = args.firstIndex(of: "--export-preview"), args.count > i + 1 {
            let directory = URL(fileURLWithPath: args[i + 1])
            Task { await self.exportPreviews(to: directory) }
        }
        if let i = args.firstIndex(of: "--smoke-seconds"), args.count > i + 1, let seconds = Double(args[i + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + max(5, seconds)) { NSApp.terminate(nil) }
        }
    }
    @objc private func toggle() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            let updates = NSMenuItem(title: updaterController == nil ? "检查更新…（尚未配置）" : "检查更新…",
                                     action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)), keyEquivalent: "")
            updates.target = updaterController
            if updaterController == nil { updates.action = nil; updates.isEnabled = false }
            menu.addItem(updates)
            if let updaterController {
                let automatic = NSMenuItem(title: "自动检查更新", action: #selector(toggleAutomaticUpdates), keyEquivalent: "")
                automatic.target = self
                automatic.state = updaterController.updater.automaticallyChecksForUpdates ? .on : .off
                menu.addItem(automatic)
            }
            menu.addItem(.separator())
            let quit = NSMenuItem(title: "退出 a-watcher", action: #selector(quit), keyEquivalent: "q"); quit.target = self
            menu.addItem(quit)
            if let button = item?.button { menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.minY), in: button) }
            return
        }
        if panel?.isShown == true { panel?.close(); return }
        guard let model, let button = item?.button else { return }
        model.opened()
        let hadUnread = activity.receipts.unread > 0
        activityIcon?.apply(activity.acknowledge(), animate: false)
        if hadUnread { saveReceipts() }
        updateStatus()
        let content = NSHostingController(rootView: WatcherPanel(model: model))
        content.sizingOptions = []
        let panel = MenuPanel(content: content)
        panel.onClose = { [weak self, weak panel] in self?.panelDidClose(panel) }
        self.panel = panel
        button.highlight(true)
        panel.show(below: button, size: NSSize(width: model.panelWidth, height: model.panelHeight))
    }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func toggleAutomaticUpdates() {
        guard let updater = updaterController?.updater else { return }
        updater.automaticallyChecksForUpdates.toggle()
    }
    private func updateStatus() {
        guard let model else { return }
        let update = activity.ingest(model.allSessions, bootstrapping: model.isIndexing)
        let iconWidth = ActivityIconView.width(for: update.active)
        if item?.length != iconWidth + 4 { item?.length = iconWidth + 4; activityIcon?.frame.size.width = iconWidth }
        activityIcon?.apply(update)
        let note = update.unread > 0 ? "，\(update.unread) 个完成未读" : ""
        let text = "Agent Watcher，\(update.active) 个确认工作中，\(update.attention) 个需要处理" + note
        if item?.button?.toolTip != text { item?.button?.toolTip = text; item?.button?.setAccessibilityLabel(text) }
        if update.completed > 0 { saveReceipts() }
        if let activityLog {
            let signature = "\(update.mode.rawValue):\(update.active):\(update.unread):\(update.started):\(update.completed)"
            if signature != lastLoggedActivity {
                lastLoggedActivity = signature
                let event: [String: Any] = ["mode": update.mode.rawValue, "active": update.active, "attention": update.attention, "unread": update.unread, "started": update.started, "completed": update.completed,
                    "workAnimationCount": activityIcon?.workRepeatCounts.count ?? 0, "displayedCount": activityIcon?.displayedCount ?? "", "motionReduced": NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || ProcessInfo.processInfo.isLowPowerModeEnabled]
                if var data = try? JSONSerialization.data(withJSONObject: event, options: .sortedKeys) {
                    data.append(10)
                    if !FileManager.default.fileExists(atPath: activityLog.path) { FileManager.default.createFile(atPath: activityLog.path, contents: nil) }
                    if let file = try? FileHandle(forWritingTo: activityLog) { _ = try? file.seekToEnd(); try? file.write(contentsOf: data); try? file.close() }
                }
            }
        }
        // One deadline for stale status evidence; no repeating animation timer.
        let next = model.allSessions.filter { $0.status.isWorking || ($0.confirmedCompletions != nil && $0.status.needsAttention) }
            .map { $0.observedAt.addingTimeInterval(181) }.filter { $0 > Date() }.min()
        if let next {
            if let expiryAt, expiryAt <= next { return }
            expiryTask?.cancel(); expiryAt = next
            expiryTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(1, next.timeIntervalSinceNow))) } catch { return }
                self?.expiryAt = nil
                self?.model?.objectWillChange.send()
                self?.updateStatus()
            }
        } else { expiryTask?.cancel(); expiryTask = nil; expiryAt = nil }
    }
    private func saveReceipts() {
        guard let url = receiptsURL, let data = try? JSONEncoder().encode(activity.receipts) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    func applicationWillTerminate(_ notification: Notification) {
        model?.stop(); expiryTask?.cancel()
        motionSubscription = nil
    }
    /// Render this application's own native view for offline visual QA. This
    /// does not capture the desktop or automate any other application.
    private func exportPreviews(to directory: URL) async {
        guard let model else { return }
        for _ in 0..<100 {
            if model.snapshots[.codex, default: IndexSnapshot()].usage.filesTotal > 0, !model.isIndexing, model.snapshots[.claude, default: IndexSnapshot()].usage.filesTotal > 0, !model.quotaBusy { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if panel?.isShown != true { toggle() }
        for (name, page) in [("home", PanelPage.home), ("detail", .detail), ("help", .help)] {
            model.navigate(page)
            try? await Task.sleep(for: .milliseconds(300))
            renderPanel(to: directory.appendingPathComponent("\(name).png"))
        }
        panel?.contentViewController?.view.window?.appearance = NSAppearance(named: .darkAqua)
        try? await Task.sleep(for: .milliseconds(300))
        renderPanel(to: directory.appendingPathComponent("help-dark.png"))
        panel?.contentViewController?.view.window?.appearance = nil
        model.showDetail(.claude)
        try? await Task.sleep(for: .milliseconds(300))
        renderPanel(to: directory.appendingPathComponent("claude-detail.png"))
        model.detailProvider = .codex
        if let session = model.allSessions.first(where: { model.projectedStatus($0) == .unknown }) ?? model.allSessions.first {
            model.navigate(.session(session.key))
            try? await Task.sleep(for: .milliseconds(300))
            renderPanel(to: directory.appendingPathComponent("session.png"))
        }
        model.navigate(.history)
        for _ in 0..<50 { if !model.historyLoading { break }; try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .milliseconds(300))
        renderPanel(to: directory.appendingPathComponent("history.png"))
        model.selectHistoryScope(.claude)
        try? await Task.sleep(for: .milliseconds(300))
        renderPanel(to: directory.appendingPathComponent("history-claude.png"))
        panel?.contentViewController?.view.window?.appearance = NSAppearance(named: .darkAqua)
        try? await Task.sleep(for: .milliseconds(300))
        renderPanel(to: directory.appendingPathComponent("history-dark.png"))
        panel?.contentViewController?.view.window?.appearance = nil
        model.selectHistoryScope(nil)
        model.selectedProvider = .claude; model.navigate(.home)
        try? await Task.sleep(for: .milliseconds(300))
        renderPanel(to: directory.appendingPathComponent("claude-sessions.png"))
        model.selectedProvider = nil
        if let button = item?.button { renderView(button, to: directory.appendingPathComponent("menubar-single.png")) }
        exportIconStates(to: directory)
        model.navigate(.home)
        panel?.contentViewController?.view.window?.appearance = NSAppearance(named: .darkAqua)
        try? await Task.sleep(for: .milliseconds(300))
        renderPanel(to: directory.appendingPathComponent("home-dark.png"))
        panel?.contentViewController?.view.window?.appearance = nil
        let report: [String: Any] = ["nativeViewRendering": true, "manualClickTest": false,
            "filesIndexed": model.snapshots[.codex, default: IndexSnapshot()].usage.filesTotal, "sessions": model.allSessions.count,
            "claudeFilesIndexed": model.snapshots[.claude, default: IndexSnapshot()].usage.filesTotal, "claudeSessions": model.snapshots[.claude, default: IndexSnapshot()].sessions.count, "claudeQuotaAvailable": model.quotas[.claude] != nil, "claudeQuotaError": model.quotaErrors[.claude]?.code.rawValue ?? "none",
            "quotaWindows": model.quotas[.codex]?.windows.count ?? 0, "quotaError": model.quotaErrors[.codex]?.code.rawValue ?? "none",
            "partialUsage": model.snapshots[.codex, default: IndexSnapshot()].usage.isPartial]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: directory.appendingPathComponent("render-result.json"), options: .atomic)
        }
        // Explicit synthetic rendering cases. Stop live updates first so these
        // cannot be mixed with real observations or written to the ledger.
        model.stop()
        model.snapshots.removeAll()
        model.readyProviders = Set(AgentProvider.allCases)
        model.quotas[.codex] = nil; model.quotaErrors[.codex] = QuotaFailure(.offline)
        model.quotas[.claude] = nil; model.quotaErrors[.claude] = QuotaFailure(.offline)
        model.navigate(.home)
        try? await Task.sleep(for: .milliseconds(300))
        renderPanel(to: directory.appendingPathComponent("fixture-empty.png"))
        let names = ["项目名称很长时仍需保留右侧状态与时间", "a-watcher-with-a-very-long-project-name", "completed-project", "silent-project"]
        model.snapshots[.codex, default: IndexSnapshot()].sessions = names.enumerated().map { i, name in
            SessionRecord(id: "render-fixture-\(i)", project: name, status: [SessionStatus.waitingInput, .tool, .idle, .running][i], observedAt: Date().addingTimeInterval(i == 3 ? -600 : -10))
        }
        model.navigate(.home)
        try? await Task.sleep(for: .milliseconds(300))
        renderPanel(to: directory.appendingPathComponent("fixture-long-names.png"))
        panel?.close()
    }
    /// README screenshots from synthetic data only: no logs, credentials or network are read.
    private func exportShowcase(to directory: URL) async {
        guard let model else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let now = Date()
        let exampleModels: [AgentProvider: String] = [.codex: "gpt-5-codex", .claude: "claude-sonnet", .pi: "local", .dsh: "deepseek-v4-flash"]
        func session(_ provider: AgentProvider, _ id: String, _ project: String, _ status: SessionStatus, _ age: TimeInterval) -> SessionRecord {
            var record = SessionRecord(id: "showcase-\(id)", project: project, directory: "/Users/demo/\(project)", model: exampleModels[provider] ?? "unknown", status: status, observedAt: now.addingTimeInterval(-age))
            record.provider = provider; record.projectDirectory = record.directory
            return record
        }
        var codex = IndexSnapshot(), claude = IndexSnapshot()
        codex.sessions = [session(.codex, "1", "aurora-web", .running, 4), session(.codex, "2", "payments-api", .waitingApproval, 95),
                          session(.codex, "3", "design-system", .idle, 1500), session(.codex, "4", "data-notebooks", .idle, 7200)]
        claude.sessions = [session(.claude, "5", "mobile-app", .tool, 12), session(.claude, "6", "docs-site", .idle, 420),
                           session(.claude, "7", "infra-scripts", .waitingInput, 3000)]
        codex.usage.tokens = TokenUsage(input: 9_820_000, cached: 7_100_000, output: 214_000); codex.usage.filesTotal = 12; codex.usage.filesDone = 12
        claude.usage.tokens = TokenUsage(input: 5_960_000, cached: 4_800_000, output: 168_000); claude.usage.filesTotal = 9; claude.usage.filesDone = 9
        var pi = IndexSnapshot()
        pi.sessions = [session(.pi, "8", "pi-tools", .unknown, 45)]
        pi.usage.tokens = TokenUsage(input: 2500, output: 500); pi.usage.filesDone = 1; pi.usage.filesTotal = 1
        var dsh = IndexSnapshot()
        dsh.sessions = [session(.dsh, "9", "harness-lab", .running, 20)]
        dsh.usage.tokens = TokenUsage(input: 1_240_000, cached: 980_000, output: 36_000); dsh.usage.filesDone = 3; dsh.usage.filesTotal = 3
        model.snapshots = [.codex: codex, .claude: claude, .pi: pi, .dsh: dsh]
        model.readyProviders = Set(AgentProvider.allCases)
        func snapshot(_ windows: [[String: Any]]) -> QuotaSnapshot? {
            let object: [String: Any] = ["binding": "showcase", "capturedAt": now.timeIntervalSinceReferenceDate, "windows": windows, "unlimitedCredits": false]
            return (try? JSONSerialization.data(withJSONObject: object)).flatMap { try? JSONDecoder().decode(QuotaSnapshot.self, from: $0) }
        }
        let day = 86400.0
        model.quotas[.codex] = snapshot([["id": "codex:primary_window", "name": "Codex", "seconds": 18000, "usedPercent": 22, "resetsAt": now.timeIntervalSinceReferenceDate + 9000],
                                ["id": "codex:secondary_window", "name": "Codex", "seconds": 604800, "usedPercent": 38, "resetsAt": now.timeIntervalSinceReferenceDate + 3.2 * day]])
        model.quotas[.claude] = snapshot([["id": "five_hour", "name": "Claude", "seconds": 18000, "usedPercent": 14, "resetsAt": now.timeIntervalSinceReferenceDate + 6000],
                                      ["id": "seven_day", "name": "Claude", "seconds": 604800, "usedPercent": 57, "resetsAt": now.timeIntervalSinceReferenceDate + 2.1 * day],
                                      ["id": "scoped-0", "name": "Fable", "seconds": 604800, "usedPercent": 94]])
        model.quotaErrors[.codex] = nil; model.quotaErrors[.claude] = nil
        let calendar = model.historyCalendar
        var seed: UInt64 = 0x5eed
        func next() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 33) / Double(1 << 31) }
        var sources: [AgentProvider: UsageHistory] = [:]
        for provider in AgentProvider.allCases {
            var history = UsageHistory(); history.isPartial = false
            for offset in 0..<200 {
                guard let date = calendar.date(byAdding: .day, value: -offset, to: calendar.startOfDay(for: now)), next() > (calendar.isDateInWeekend(date) ? 0.7 : 0.15) else { continue }
                var usage = UsageDay(date: date)
                let scale = (provider == .codex ? 9_000_000.0 : 6_000_000.0) * (0.15 + next())
                usage.tokens = TokenUsage(input: Int64(scale), cached: Int64(scale * 0.7), output: Int64(scale * 0.03)); usage.records = Int(scale / 40_000)
                usage.models = [exampleModels[provider] ?? "unknown": usage.tokens.total]
                history.days.append(usage)
            }
            history.days.sort { $0.date < $1.date }; history.firstRecordedAt = history.days.first?.date
            sources[provider] = history
        }
        try? await Task.sleep(for: .seconds(1))
        if panel?.isShown != true { toggle() }
        try? await Task.sleep(for: .milliseconds(500))
        func shot(_ name: String, dark: Bool = false) async {
            panel?.contentViewController?.view.window?.appearance = dark ? NSAppearance(named: .darkAqua) : nil
            try? await Task.sleep(for: .milliseconds(400))
            renderPanel(to: directory.appendingPathComponent("\(name).png"))
        }
        model.navigate(.home); await shot("home"); await shot("home-dark", dark: true)
        model.showDetail(.claude); await shot("detail")
        model.showDetail(.pi); await shot("pi-detail")
        model.showDetail(.dsh); await shot("dsh-detail")
        model.navigate(.history); model.applyShowcaseHistory(sources); await shot("history")
        model.navigate(.help); await shot("help")
        model.navigate(.home)
        model.quotas[.claude] = nil
        model.quotaErrors[.claude] = QuotaFailure(.noCredentials)
        await shot("home-claude-signed-out")
        model.quotaErrors[.codex] = QuotaFailure(.offline)
        await shot("home-no-quota")
        exportIconStates(to: directory)
        panel?.close()
    }
    private func exportIconStates(to directory: URL) {
        let now = Date(); var sample = ActivityTracker()
        var session = SessionRecord(id: "visual-fixture", status: .running, observedAt: now)
        let idle = sample.ingest([], bootstrapping: false, now: now)
        let working = sample.ingest([session], bootstrapping: false, now: now)
        var multi = ActivityTracker()
        let twelve = (0..<12).map { SessionRecord(id: "visual-\($0)", status: .running, observedAt: now) }
        let many = multi.ingest(twelve, bootstrapping: false, now: now)
        session.status = .idle; session.observedAt = now.addingTimeInterval(1)
        let done = sample.ingest([session], bootstrapping: false, now: now.addingTimeInterval(1))
        for (name, state) in [("idle", idle), ("working", working), ("working-12", many), ("completed", done)] {
            let width = ActivityIconView.width(for: state.active)
            let icon = ActivityIconView(frame: NSRect(x: 0, y: 0, width: width, height: 22))
            icon.appearance = NSAppearance(named: .aqua); icon.apply(state, animate: false)
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * 4), pixelsHigh: 88, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0), let context = NSGraphicsContext(bitmapImageRep: bitmap) else { continue }
            let cg = context.cgContext
            cg.setFillColor(NSColor.white.cgColor); cg.fill(CGRect(x: 0, y: 0, width: width * 4, height: 88)); cg.scaleBy(x: 4, y: 4)
            icon.layer?.render(in: cg)
            if let data = bitmap.representation(using: .png, properties: [:]) { try? data.write(to: directory.appendingPathComponent("wave-\(name).png"), options: .atomic) }
        }
    }
    private func renderPanel(to url: URL) {
        guard let view = panel?.contentViewController?.view else { return }
        renderView(view, to: url)
    }
    private func renderView(_ view: NSView, to url: URL) {
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        if let data = bitmap.representation(using: .png, properties: [:]) { try? data.write(to: url, options: .atomic) }
    }
}

extension AppDelegate {
    fileprivate func panelDidClose(_ closed: MenuPanel?) {
        guard let closed, closed === panel else { return }
        item?.button?.highlight(false)
        panel?.contentViewController = nil; panel = nil; model?.closed()
    }
}
