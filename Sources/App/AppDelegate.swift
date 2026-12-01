import AppKit
import ServiceManagement

struct Metrics {
    var context: ContextInfo?
    var fiveHour: RateWindow?
    var sevenDay: RateWindow?
    var rateLimitsSeen = false
    var sessionCost: Double?
    var modelName: String?
}

func baseModelId(_ s: String) -> String { s.firstIndex(of: "[").map { String(s[..<$0]) } ?? s }

let debugNotification = Notification.Name("com.yazan.claudetouchbar.debug")

enum MetricsCalculator {
    /// Context comes from the session's status line when it is fresh, otherwise from its transcript tail
    /// (sessions without a status line, e.g. the desktop app). Plan limits are account-wide: newest wins.
    static func compute(primary: SessionState?, snapshots: [StatusSnapshot]) -> Metrics {
        var m = Metrics()
        m.rateLimitsSeen = snapshots.contains { $0.fiveHour != nil || $0.sevenDay != nil }
        m.fiveHour = snapshots.first(where: { $0.fiveHour != nil })?.fiveHour
        m.sevenDay = snapshots.first(where: { $0.sevenDay != nil })?.sevenDay
        guard let p = primary else { return m }

        var learned: [String: Int] = [:]
        for s in snapshots {
            if let id = s.modelId.map(baseModelId), let w = s.contextWindow, learned[id] == nil { learned[id] = w }
        }
        let snap = snapshots.first { $0.sessionId == safeFileComponent(p.sessionId) }
        let tail = p.transcriptPath.flatMap { TranscriptReader.lastMainUsage(path: $0) }
        m.sessionCost = snap?.costUSD

        // The status line is only trusted when it is at least as new as the last reply in the transcript.
        var snapIsFresh = false
        if let snap {
            if let lastReply = tail?.at { snapIsFresh = snap.modified.addingTimeInterval(5) >= lastReply } else { snapIsFresh = true }
        }
        if let snap, snapIsFresh, let pct = snap.contextPercent {
            let window = snap.contextWindow ?? guessContextWindow(model: snap.modelId, used: snap.contextUsed ?? 0)
            m.context = ContextInfo(percent: pct, used: snap.contextUsed ?? Int(Double(window) * pct / 100),
                                    window: window, model: snap.modelId, fromStatusline: true)
            m.modelName = snap.modelName ?? StatusPresenter.prettyModel(snap.modelId)
        } else if let tail {
            let window = tail.model.map(baseModelId).flatMap { learned[$0] }
                ?? guessContextWindow(model: tail.model ?? p.model, used: tail.used)
            m.context = ContextInfo(percent: min(100, Double(tail.used) / Double(window) * 100), used: tail.used,
                                    window: window, model: tail.model, fromStatusline: false)
            m.modelName = StatusPresenter.prettyModel(tail.model ?? p.model)
        }
        return m
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var config = AppConfig()
    private let store = SessionStore()
    private let counter = TodayTokenCounter()
    private let work = DispatchQueue(label: "ctb.work", qos: .utility)
    private var bar: TouchBarController!
    private var statusItem: NSStatusItem?
    private var watchers: [DispatchSourceFileSystemObject] = []
    private var timer: Timer?

    private var today = TokenTotals()
    private var metrics = Metrics()
    private var ticks = 0
    private var commandsCwd: String?
    private var sessionsReloadPending = false
    private var metricsPending = false
    private var lastMetricsAt = Date.distantPast
    private var finishedSeen: Set<String> = []
    private var flashText: String?
    private var flashUntil = Date.distantPast

    // MARK: lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        let fm = FileManager.default
        try? fm.createDirectory(at: CTBPaths.sessions, withIntermediateDirectories: true)
        try? fm.createDirectory(at: CTBPaths.statusline, withIntermediateDirectories: true)
        AppConfig.writeDefaultIfMissing()
        config = AppConfig.load()
        Log.info("launch; private Touch Bar API available: \(PrivateTouchBar.isAvailable)")

        bar = TouchBarController(config: config)
        bar.onCommand = { [weak self] cmd, submit in self?.send(cmd, submit: submit) }
        bar.onEsc = { [weak self] in self?.sendEsc() }
        bar.onSessionTap = { s in if let host = s.host { HostApps.focus(host) {} } }
        bar.onDetailsOpen = { [weak self] in self?.renderDetails() }
        bar.install()

        setupStatusItem()
        startWatching()
        store.reload()
        refreshCommands()
        refreshMetrics(full: true)
        render()

        timer = Timer.scheduledTimer(timeInterval: 1, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(representBar), name: NSWorkspace.didWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(representBar), name: NSWorkspace.screensDidWakeNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(representBar),
                                                            name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(debugPoke(_:)),
                                                            name: debugNotification, object: nil)
    }

    @objc private func debugPoke(_ n: Notification) {
        switch n.object as? String {
        case "details": bar.showDetails()
        case "hide": bar.hideDetails()
        case "present": bar.present()
        default: break
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        bar?.teardown()
    }

    @objc private func representBar() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.bar.present() }
    }

    @objc private func tick() {
        ticks += 1
        if ticks % 2 == 0 { reloadSessions() }
        if ticks % 20 == 0 { refreshMetrics(full: true) }
        if ticks % 60 == 0 { refreshCommands() }
        if bar.isShowingDetails && ticks % 2 == 0 { renderDetails() }
        render()
    }

    // MARK: data

    private func startWatching() {
        for url in [CTBPaths.sessions, CTBPaths.statusline, CTBPaths.root] {
            let fd = open(url.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
            src.setEventHandler { [weak self] in self?.directoryChanged(url) }
            src.setCancelHandler { close(fd) }
            src.resume()
            watchers.append(src)
        }
    }

    private func directoryChanged(_ url: URL) {
        if url == CTBPaths.sessions {
            guard !sessionsReloadPending else { return }
            sessionsReloadPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.sessionsReloadPending = false
                self?.reloadSessions()
            }
        } else if url == CTBPaths.statusline {
            refreshMetrics(full: false)
        } else {
            reloadConfigIfChanged()
        }
    }

    private func reloadSessions() {
        guard store.reload() else { return }
        let finished = Set(store.sessions.filter { $0.phase == .done || $0.phase == .error }.map { "\($0.sessionId)@\($0.updatedAt)" })
        let turnEnded = !finished.subtracting(finishedSeen).isEmpty
        finishedSeen = finished
        if store.primary(now: Date().timeIntervalSince1970)?.cwd != commandsCwd { refreshCommands() }
        refreshMetrics(full: turnEnded)
        render()
    }

    /// full = also rescan today's transcripts (every 20s and when a turn ends); otherwise status line + context only.
    private func refreshMetrics(full: Bool) {
        let since = Date().timeIntervalSince(lastMetricsAt)
        if !full && since < 1.5 {
            guard !metricsPending else { return }
            metricsPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + (1.6 - since)) { [weak self] in
                self?.metricsPending = false
                self?.refreshMetrics(full: false)
            }
            return
        }
        lastMetricsAt = Date()
        let primary = store.primary(now: Date().timeIntervalSince1970)
        work.async { [weak self] in
            guard let self else { return }
            let totals: TokenTotals? = full ? self.counter.scan() : nil
            let m = MetricsCalculator.compute(primary: primary, snapshots: StatuslineReader.all())
            DispatchQueue.main.async {
                if let totals { self.today = totals }
                self.metrics = m
                self.renderGauges()
            }
        }
    }

    private func refreshCommands() {
        let cwd = store.primary(now: Date().timeIntervalSince1970)?.cwd
        commandsCwd = cwd
        let cfg = config
        work.async { [weak self] in
            let list = CommandCatalog.build(config: cfg, cwd: cwd)
            DispatchQueue.main.async { self?.bar.setCommands(list) }
        }
    }

    private func reloadConfigIfChanged() {
        let c = AppConfig.load()
        guard c != config else { return }
        config = c
        bar.apply(config: c)
        setupStatusItem()
        refreshCommands()
        Log.info("config reloaded")
    }

    // MARK: rendering

    private func render() {
        let now = Date().timeIntervalSince1970
        if let flashText, Date() < flashUntil {
            bar.updateStatus(StatusLook(symbol: "exclamationmark.circle.fill",
                                        title: StatusPresenter.compose(project: nil, main: flashText, time: nil, sub: nil),
                                        tint: NSColor.systemBlue.withAlphaComponent(0.6), symbolColor: .white))
        } else {
            let ranked = store.ranked(now: now)
            let others = ranked.dropFirst().filter {
                let p = SessionStore.effectivePhase($0, now: now)
                return p.isWorking || p == .waiting
            }.count
            bar.updateStatus(StatusPresenter.look(for: ranked.first, others: others, now: now, pulse: ticks % 2 == 0))
        }
        updateMenuBarIcon(now: now)
    }

    private func renderGauges() {
        var g: [GaugesView.Gauge] = []
        let ctx = metrics.context?.percent
        g.append(.init(caption: "CTX", value: ctx.map { "\(Int($0.rounded()))%" } ?? "—",
                       fraction: ctx.map { $0 / 100 }, color: StatusPresenter.color(forPercent: ctx)))
        if metrics.rateLimitsSeen {
            let f = metrics.fiveHour?.percent, w = metrics.sevenDay?.percent
            g.append(.init(caption: "5H", value: f.map { "\(Int($0.rounded()))%" } ?? "—",
                           fraction: f.map { $0 / 100 }, color: StatusPresenter.color(forPercent: f)))
            g.append(.init(caption: "WEEK", value: w.map { "\(Int($0.rounded()))%" } ?? "—",
                           fraction: w.map { $0 / 100 }, color: StatusPresenter.color(forPercent: w)))
        }
        g.append(.init(caption: "TODAY", value: compactTokens(today.total), fraction: nil, color: .white))
        let countChanged = g.count != bar.gaugesView.gauges.count
        bar.updateGauges(g)
        if countChanged { bar.relayout() }
    }

    private func renderDetails() {
        let now = Date().timeIntervalSince1970
        let sessions: [(SessionState, String)] = store.ranked(now: now).prefix(6).map { s in
            let what: String
            switch SessionStore.effectivePhase(s, now: now) {
            case .tool: what = prettyToolName(s.tool ?? "tool")
            case .thinking: what = "thinking"
            case .waiting: what = "needs you"
            case .done: what = "done"
            case .error: what = "stopped"
            case .compacting: what = "compacting"
            case .idle: what = "idle"
            }
            return (s, "\(s.projectName) · \(what)")
        }
        var chips: [String] = []
        if let c = metrics.context {
            chips.append("context \(Int(c.percent.rounded()))%  \(compactTokens(c.used)) / \(compactTokens(c.window))")
        }
        if let f = metrics.fiveHour {
            chips.append("5h \(Int(f.percent.rounded()))%" + (untilString(f.resetsAt).map { " · resets \($0)" } ?? ""))
        }
        if let w = metrics.sevenDay {
            chips.append("week \(Int(w.percent.rounded()))%" + (untilString(w.resetsAt).map { " · resets \($0)" } ?? ""))
        }
        if !metrics.rateLimitsSeen { chips.append("plan limits appear after a terminal session replies") }
        chips.append("today \(compactTokens(today.total)) tokens  out \(compactTokens(today.output)) · in \(compactTokens(today.input)) · cache \(compactTokens(today.cacheRead + today.cacheWrite))")
        if let cost = metrics.sessionCost { chips.append(String(format: "session $%.2f", cost)) }
        if let m = metrics.modelName { chips.append(m) }
        bar.setDetails(sessions: sessions, chips: chips)
    }

    private func flash(_ text: String) {
        flashText = text
        flashUntil = Date().addingTimeInterval(3)
        render()
    }

    // MARK: actions

    private func send(_ cmd: SlashCommand, submit: Bool) {
        guard Keyboard.isTrusted(prompt: true) else {
            flash("Allow Accessibility to type commands")
            return
        }
        let text = submit ? cmd.name : cmd.name + " "
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let extra = Set(config.targetApps ?? []).union(store.sessions.compactMap(\.host))
        if HostApps.isHost(front, extra: extra) {
            Keyboard.type(text, thenReturn: submit)
        } else if let host = store.primary(now: Date().timeIntervalSince1970)?.host {
            HostApps.focus(host) { Keyboard.type(text, thenReturn: submit) }
        } else {
            flash("Click your Claude Code window first")
            return
        }
        Log.info("typed \(cmd.name) submit=\(submit) front=\(front ?? "?")")
    }

    private func sendEsc() {
        guard Keyboard.isTrusted(prompt: true) else {
            flash("Allow Accessibility for esc")
            return
        }
        Keyboard.press(53)
    }

    // MARK: menu bar

    private func setupStatusItem() {
        if !config.menuBarIcon {
            if let s = statusItem { NSStatusBar.system.removeStatusItem(s) }
            statusItem = nil
            return
        }
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let img = NSImage(systemSymbolName: "sparkle", accessibilityDescription: "Claude Touch Bar")
        img?.isTemplate = true
        item.button?.image = img
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    private func updateMenuBarIcon(now: Double) {
        guard let button = statusItem?.button else { return }
        let phase = store.primary(now: now).map { SessionStore.effectivePhase($0, now: now) } ?? .idle
        let tint: NSColor?
        switch phase {
        case .waiting: tint = .systemYellow
        case .thinking, .tool, .compacting: tint = StatusPresenter.claudeOrange
        case .error: tint = .systemRed
        default: tint = nil
        }
        if button.contentTintColor != tint { button.contentTintColor = tint }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let now = Date().timeIntervalSince1970
        func info(_ title: String) { let i = NSMenuItem(title: title, action: nil, keyEquivalent: ""); i.isEnabled = false; menu.addItem(i) }
        @discardableResult
        func action(_ title: String, _ sel: Selector, on: Bool? = nil, key: String = "") -> NSMenuItem {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            i.target = self
            if let on { i.state = on ? .on : .off }
            menu.addItem(i)
            return i
        }

        let look = StatusPresenter.look(for: store.primary(now: now), others: 0, now: now, pulse: false)
        info(look.title.string)
        var usage = "Today \(compactTokens(today.total)) tokens"
        if let c = metrics.context { usage += " · context \(Int(c.percent.rounded()))%" }
        if let f = metrics.fiveHour { usage += " · 5h \(Int(f.percent.rounded()))%" }
        if let w = metrics.sevenDay { usage += " · week \(Int(w.percent.rounded()))%" }
        info(usage)
        if let e = AppConfig.lastError { info("⚠︎ " + e) }
        if !PrivateTouchBar.isAvailable { info("⚠︎ This macOS does not expose the Touch Bar API") }
        menu.addItem(.separator())

        action("Show on Touch Bar", #selector(showBar))
        action("Hide from Touch Bar", #selector(hideBar))
        action("Full Width (hide Control Strip)", #selector(toggleFullWidth), on: config.fullWidth)
        let trusted = Keyboard.isTrusted(prompt: false)
        action(trusted ? "Typing Allowed (Accessibility)" : "Allow Typing (Accessibility)…", #selector(openAccessibility), on: trusted)
        let hooks = hooksInstalled()
        action(hooks ? "Claude Code Hooks Installed" : "Install Claude Code Hooks…", #selector(installHooks), on: hooks)
        action("Edit config.json…", #selector(editConfig))
        action("Reload", #selector(reloadEverything))
        menu.addItem(.separator())
        action("Open at Login", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled)
        action("Quit Claude Touch Bar", #selector(quit), key: "q")
    }

    @objc private func showBar() { bar.present() }

    @objc private func hideBar() { bar.minimize() }

    @objc private func toggleFullWidth() {
        var c = config
        c.hideControlStrip = !config.fullWidth
        AppConfig.save(c)
        config = c
        bar.apply(config: c)
        bar.present()
    }

    @objc private func openAccessibility() {
        _ = Keyboard.isTrusted(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func hooksInstalled() -> Bool {
        ((try? String(contentsOf: CTBPaths.settings, encoding: .utf8)) ?? "").contains("touchbar/bin/ctb-hook")
    }

    @objc private func installHooks() {
        if hooksInstalled() {
            alert("Hooks are installed", "Claude Code reports to the Touch Bar through hooks in \(CTBPaths.settings.path). Run `ctb-hook uninstall` to remove them.")
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let confirm = NSAlert()
        confirm.messageText = "Install Claude Code hooks?"
        confirm.informativeText = "Adds async hooks and a status line tap to ~/.claude/settings.json (a backup is saved next to it). Your current status line keeps rendering."
        confirm.addButton(withTitle: "Install")
        confirm.addButton(withTitle: "Cancel")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        guard let helper = Bundle.main.url(forAuxiliaryExecutable: "ctb-hook") else {
            alert("ctb-hook is missing", "Rebuild the app with ./build.sh.")
            return
        }
        let p = Process()
        p.executableURL = helper
        p.arguments = ["install"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { alert("Could not run ctb-hook", error.localizedDescription); return }
        p.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        alert(p.terminationStatus == 0 ? "Hooks installed" : "Install failed", out)
    }

    @objc private func editConfig() {
        AppConfig.writeDefaultIfMissing()
        NSWorkspace.shared.open(CTBPaths.config)
    }

    @objc private func reloadEverything() {
        reloadConfigIfChanged()
        store.reload()
        refreshCommands()
        refreshMetrics(full: true)
        bar.present()
        render()
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            alert("Could not change Open at Login", error.localizedDescription)
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}

/// `ClaudeTouchBar --snapshot`: everything the bar would show, as text (for testing without a Touch Bar).
enum Diagnostics {
    static func snapshot() -> String {
        let config = AppConfig.load()
        let store = SessionStore()
        store.reload()
        let now = Date().timeIntervalSince1970
        var out: [String] = []
        out.append("touch bar api: \(PrivateTouchBar.isAvailable ? "available" : "MISSING")")
        out.append("data dir: \(CTBPaths.root.path)")
        for s in store.ranked(now: now) {
            let age = Int(now - s.updatedAt)
            out.append("session \(s.projectName) [\(SessionStore.effectivePhase(s, now: now).rawValue)] event=\(s.event) tool=\(s.tool ?? "-") detail=\(s.detail ?? "-") host=\(s.host ?? "-") agents=\(s.subagents) age=\(age)s")
        }
        let ranked = store.ranked(now: now)
        let look = StatusPresenter.look(for: ranked.first, others: max(0, store.activeCount(now: now) - 1), now: now, pulse: false)
        out.append("pill: [\(look.symbol)] \(look.title.string)")
        let t0 = Date()
        let today = TodayTokenCounter().scan()
        out.append("today: total=\(compactTokens(today.total)) in=\(today.input) out=\(today.output) cacheWrite=\(today.cacheWrite) cacheRead=\(today.cacheRead) responses=\(today.messages) scan=\(Int(Date().timeIntervalSince(t0) * 1000))ms")
        let m = MetricsCalculator.compute(primary: ranked.first, snapshots: StatuslineReader.all())
        if let c = m.context {
            out.append(String(format: "context: %.1f%% (%@ / %@) source=%@ model=%@", c.percent, compactTokens(c.used), compactTokens(c.window),
                              c.fromStatusline ? "statusline" : "transcript", m.modelName ?? "?"))
        } else { out.append("context: -") }
        out.append("5h: \(m.fiveHour.map { "\($0.percent)% resets \(untilString($0.resetsAt) ?? "?")" } ?? "-")  week: \(m.sevenDay.map { "\($0.percent)% resets \(untilString($0.resetsAt) ?? "?")" } ?? "-")")
        let cmds = CommandCatalog.build(config: config, cwd: ranked.first?.cwd)
        out.append("commands (\(cmds.count)): " + cmds.map { $0.submits ? $0.name : $0.name + "…" }.joined(separator: " "))
        return out.joined(separator: "\n")
    }
}
