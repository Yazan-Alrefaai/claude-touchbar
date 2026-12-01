import AppKit
import ServiceManagement

struct Metrics {
    var context: ContextInfo?
    /// Plan windows from the newest status line snapshot, with the snapshot's time.
    var statusFive: (window: RateWindow, at: Date)?
    var statusWeek: (window: RateWindow, at: Date)?
    var statuslineSeen = false
    var sessionCost: Double?
    var modelName: String?
}

struct PlanLimits {
    var fiveHour: RateWindow?
    var sevenDay: RateWindow?
    var extra: [(name: String, window: RateWindow)] = []
    var hit: LimitHit?
}

func baseModelId(_ s: String) -> String { s.firstIndex(of: "[").map { String(s[..<$0]) } ?? s }

let debugNotification = Notification.Name("com.yazan.claudetouchbar.debug")

enum MetricsCalculator {
    /// Context comes from the session's status line when it is fresh, otherwise from its transcript tail
    /// (sessions without a status line, e.g. the desktop app). Plan limits are account-wide: newest wins.
    static func compute(primary: SessionState?, snapshots: [StatusSnapshot]) -> Metrics {
        var m = Metrics()
        m.statuslineSeen = snapshots.contains { $0.fiveHour != nil || $0.sevenDay != nil }
        if let s = snapshots.first(where: { $0.fiveHour != nil }), let w = s.fiveHour { m.statusFive = (w, s.modified) }
        if let s = snapshots.first(where: { $0.sevenDay != nil }), let w = s.sevenDay { m.statusWeek = (w, s.modified) }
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

/// Current git branch for a directory (walks up to the repo root; handles worktrees). Cached briefly.
enum GitInfo {
    private static var cache: [String: (branch: String?, at: Date)] = [:]

    static func branch(for cwd: String?) -> String? {
        guard let cwd, !cwd.isEmpty else { return nil }
        if let hit = cache[cwd], Date().timeIntervalSince(hit.at) < 5 { return hit.branch }
        var dir = URL(fileURLWithPath: cwd)
        var result: String?
        for _ in 0..<25 {
            let git = dir.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: git.path, isDirectory: &isDir) {
                var head = git.appendingPathComponent("HEAD")
                if !isDir.boolValue, let text = try? String(contentsOf: git, encoding: .utf8),
                   let r = text.range(of: "gitdir: ") {
                    let gitdir = text[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                    head = URL(fileURLWithPath: gitdir, relativeTo: dir).appendingPathComponent("HEAD")
                }
                if let h = (try? String(contentsOf: head, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    result = h.hasPrefix("ref: refs/heads/") ? String(h.dropFirst(16)) : String(h.prefix(7))
                }
                break
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        cache[cwd] = (result, Date())
        return result
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var config = AppConfig()
    private let store = SessionStore()
    private let counter = TodayTokenCounter()
    private let planUsage = PlanUsageClient()
    private let work = DispatchQueue(label: "ctb.work", qos: .utility)
    private var bar: TouchBarController!
    private var statusItem: NSStatusItem?
    private var watchers: [DispatchSourceFileSystemObject] = []
    private var timer: Timer?
    private var animationTimer: Timer?

    private var today = TodayStats()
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
        Log.info("launch v1.1; private Touch Bar API available: \(PrivateTouchBar.isAvailable)")

        bar = TouchBarController(config: config)
        bar.onCommand = { [weak self] cmd, submit in self?.send(cmd, submit: submit) }
        bar.onEsc = { [weak self] in self?.sendEsc() }
        bar.onSessionTap = { s in if let host = s.host { HostApps.focus(host) {} } }
        bar.onDetailsOpen = { [weak self] in
            self?.refreshPlanUsage(force: true)
            self?.renderDetails()
        }
        bar.onStatusLongPress = { [weak self] in
            guard let self, let host = self.store.primary(now: Date().timeIntervalSince1970)?.host else { return }
            HostApps.focus(host) {}
        }
        bar.install()

        setupStatusItem()
        startWatching()
        store.reload()
        refreshCommands()
        refreshMetrics(full: true)
        refreshPlanUsage(force: false)
        render()

        timer = Timer.scheduledTimer(timeInterval: 1, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(representBar), name: NSWorkspace.didWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(representBar), name: NSWorkspace.screensDidWakeNotification, object: nil)
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(representBar), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        dnc.addObserver(self, selector: #selector(debugPoke(_:)), name: debugNotification, object: nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        bar?.teardown()
    }

    @objc private func representBar() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.bar.present() }
    }

    @objc private func debugPoke(_ n: Notification) {
        switch n.object as? String {
        case "details": bar.showDetails()
        case "hide": bar.hideDetails()
        case "present": bar.present()
        default: break
        }
    }

    @objc private func tick() {
        ticks += 1
        if ticks % 2 == 0 { reloadSessions() }
        if ticks % 20 == 0 { refreshMetrics(full: true) }
        if ticks % 60 == 0 { refreshCommands() }
        if ticks % 30 == 0 { refreshPlanUsage(force: false) }
        if bar.isShowingDetails && ticks % 2 == 0 { renderDetails() }
        render()
    }

    @objc private func animate() { bar.advanceAnimation() }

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
        if turnEnded { refreshPlanUsage(force: true) }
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
            let stats: TodayStats? = full ? self.counter.scan() : nil
            let m = MetricsCalculator.compute(primary: primary, snapshots: StatuslineReader.all())
            DispatchQueue.main.async {
                if let stats { self.today = stats }
                self.metrics = m
                self.renderGauges()
            }
        }
    }

    private func refreshPlanUsage(force: Bool) {
        guard config.planUsageEnabled else {
            if planUsage.status != .off { planUsage.disable(); renderGauges() }
            return
        }
        planUsage.refreshIfDue(force: force) { [weak self] in self?.renderGauges() }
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
        refreshPlanUsage(force: true)
        renderGauges()
        Log.info("config reloaded")
    }

    /// Newest source wins: status line (terminal sessions), the usage endpoint (Keychain token),
    /// or a limit Claude Code hit today (transcript) when that is newer than both.
    private func planLimits() -> PlanLimits {
        var limits = PlanLimits()
        var five = metrics.statusFive, week = metrics.statusWeek
        if let api = planUsage.snapshot {
            if let f = api.fiveHour, five.map({ api.fetchedAt > $0.at }) ?? true { five = (f, api.fetchedAt) }
            if let w = api.sevenDay, week.map({ api.fetchedAt > $0.at }) ?? true { week = (w, api.fetchedAt) }
            limits.extra = api.extra
        }
        if let hit = today.limitHit, hit.resetsAt > Date() {
            limits.hit = hit
            let maxed = RateWindow(percent: 100, resetsAt: hit.resetsAt)
            if hit.type == "five_hour", five.map({ hit.at > $0.at }) ?? true { five = (maxed, hit.at) }
            if hit.type.hasPrefix("seven_day"), week.map({ hit.at > $0.at }) ?? true { week = (maxed, hit.at) }
        }
        let now = Date()
        limits.fiveHour = five.flatMap { ($0.window.resetsAt ?? .distantFuture) > now ? $0.window : nil }
        limits.sevenDay = week.flatMap { ($0.window.resetsAt ?? .distantFuture) > now ? $0.window : nil }
        return limits
    }

    // MARK: rendering

    private func pillContext(for s: SessionState?) -> PillContext {
        var ctx = PillContext()
        ctx.branch = GitInfo.branch(for: s?.cwd)
        ctx.modelName = metrics.modelName
        if let hit = today.limitHit {
            ctx.limitText = "\(hit.type == "five_hour" ? "5h" : "weekly") limit · resets \(untilString(hit.resetsAt) ?? "soon")"
        }
        return ctx
    }

    private func render() {
        let now = Date().timeIntervalSince1970
        let ranked = store.ranked(now: now)
        let model: StatusPillView.Model
        if let flashText, Date() < flashUntil {
            model = StatusPresenter.flash(flashText)
        } else {
            let others = Array(ranked.dropFirst()).filter { SessionStore.effectivePhase($0, now: now) != .idle }
            model = StatusPresenter.model(for: ranked.first, others: others, now: now, pulse: ticks % 2 == 0,
                                          ctx: pillContext(for: ranked.first))
        }
        bar.updateStatus(model)
        if model.animated && animationTimer == nil {
            animationTimer = Timer.scheduledTimer(timeInterval: 1.0 / 12, target: self, selector: #selector(animate),
                                                  userInfo: nil, repeats: true)
        } else if !model.animated, let t = animationTimer {
            t.invalidate()
            animationTimer = nil
        }
        updateMenuBarIcon(now: now)
    }

    private func renderGauges() {
        let limits = planLimits()
        var g: [GaugesView.Gauge] = []
        func pct(_ p: Double?) -> String { p.map { $0 >= 99.5 ? "MAX" : "\(Int($0.rounded()))%" } ?? "—" }
        for key in config.gaugeList {
            switch key {
            case "ctx":
                let ctx = metrics.context?.percent
                g.append(.init(caption: "CTX", value: pct(ctx), fraction: ctx.map { $0 / 100 },
                               color: StatusPresenter.color(forPercent: ctx)))
            case "5h" where limits.fiveHour != nil:
                let f = limits.fiveHour
                let caption = f?.percent ?? 0 >= 99.5 ? "↻ \(shortUntil(f?.resetsAt))" : "5H"
                g.append(.init(caption: caption, value: pct(f?.percent), fraction: f.map { $0.percent / 100 },
                               color: StatusPresenter.color(forPercent: f?.percent)))
            case "week" where limits.sevenDay != nil:
                let w = limits.sevenDay
                g.append(.init(caption: "WEEK", value: pct(w?.percent), fraction: w.map { $0.percent / 100 },
                               color: StatusPresenter.color(forPercent: w?.percent)))
            case "today":
                g.append(.init(caption: "TODAY", value: compactTokens(today.totals.total), fraction: nil, color: .white))
            case "cost":
                g.append(.init(caption: "API $", value: compactDollars(today.totals.cost), fraction: nil,
                               color: NSColor(srgbRed: 0.55, green: 0.85, blue: 0.62, alpha: 1)))
            default:
                break
            }
        }
        bar.updateGauges(g)
    }

    private func shortUntil(_ date: Date?) -> String {
        guard let date else { return "" }
        let s = Int(max(0, date.timeIntervalSinceNow))
        return s >= 3_600 ? "\(s / 3_600)h\(String(format: "%02d", (s % 3_600) / 60))" : "\(s / 60)m"
    }

    private func renderDetails() {
        typealias Chip = TouchBarController.Chip
        let now = Date().timeIntervalSince1970
        let ranked = store.ranked(now: now)
        let primary = ranked.first
        let sessions: [(SessionState, Chip)] = ranked.prefix(6).map { s in
            let phase = SessionStore.effectivePhase(s, now: now)
            let what: String
            switch phase {
            case .tool: what = prettyToolName(s.tool ?? "tool")
            case .thinking: what = "thinking"
            case .waiting: what = "needs you"
            case .done: what = "done"
            case .error: what = "stopped"
            case .compacting: what = "compacting"
            case .idle: what = "idle"
            }
            let symbol = phase == .tool ? StatusPresenter.toolSymbol(s.tool) : "circle.fill"
            return (s, Chip(symbol: symbol, text: "\(s.projectName) · \(what)",
                            tint: StatusPresenter.phaseColor(phase).withAlphaComponent(0.45)))
        }

        var chips: [Chip] = []
        if let p = primary, let tasks = p.tasks, !tasks.isEmpty {
            let current = p.currentTask.map { ": " + ($0.activeForm ?? $0.content) } ?? ""
            chips.append(Chip(symbol: "checklist", text: "\(p.tasksDone)/\(tasks.count) tasks\(current)"))
        }
        if let c = metrics.context {
            chips.append(Chip(symbol: "gauge.with.dots.needle.50percent",
                              text: "context \(Int(c.percent.rounded()))%  \(compactTokens(c.used)) / \(compactTokens(c.window))"))
        }
        let limits = planLimits()
        if let f = limits.fiveHour {
            chips.append(Chip(symbol: "hourglass", text: "5h \(Int(f.percent.rounded()))%" + (untilString(f.resetsAt).map { " · resets \($0)" } ?? ""),
                              tint: f.percent >= 85 ? NSColor.systemRed.withAlphaComponent(0.5) : nil))
        }
        if let w = limits.sevenDay {
            chips.append(Chip(symbol: "calendar", text: "week \(Int(w.percent.rounded()))%" + (untilString(w.resetsAt).map { " · resets \($0)" } ?? ""),
                              tint: w.percent >= 85 ? NSColor.systemRed.withAlphaComponent(0.5) : nil))
        }
        for e in limits.extra {
            chips.append(Chip(symbol: "calendar", text: "\(prettyWindowName(e.name)) \(Int(e.window.percent.rounded()))%"))
        }
        if limits.fiveHour == nil && limits.sevenDay == nil {
            switch planUsage.status {
            case .tokenExpired:
                chips.append(Chip(symbol: "key", text: "plan %: Claude Code login expired, run `claude` in a terminal once"))
            case .tokenMissing:
                chips.append(Chip(symbol: "key", text: "plan %: log in with `claude` in a terminal"))
            case .failed(let why):
                chips.append(Chip(symbol: "exclamationmark.triangle", text: "plan %: \(why)"))
            case .off where !metrics.statuslineSeen:
                chips.append(Chip(symbol: "hourglass", text: "plan %: appears after a terminal session replies"))
            default:
                break
            }
        }
        let sessionCost = primary.flatMap { metrics.sessionCost ?? today.costBySession[$0.sessionId] }
        chips.append(Chip(symbol: "dollarsign.circle",
                          text: "≈ \(compactDollars(today.totals.cost)) API value today"
                            + (sessionCost.map { " · \(compactDollars($0)) this session" } ?? "")))
        chips.append(Chip(symbol: "number",
                          text: "\(compactTokens(today.totals.total)) tokens today · out \(compactTokens(today.totals.output)) · cache \(compactTokens(today.totals.cacheRead + today.totals.cacheWrite))"))
        if let p = primary {
            var work: [String] = []
            if let l = StatusPresenter.linesPart(p) { work.append("\(l) lines") }
            if let t = p.turnTools, t > 0 { work.append("\(t) tools this turn") }
            if let t = p.sessionTools, t > 0 { work.append("\(t) this session") }
            if !work.isEmpty { chips.append(Chip(symbol: "hammer", text: work.joined(separator: " · "))) }
            let setup = [metrics.modelName ?? StatusPresenter.prettyModel(p.model), p.effort.map { "\($0) effort" },
                         p.permissionMode.map { "\($0) mode" }].compactMap { $0 }
            if !setup.isEmpty { chips.append(Chip(symbol: "cpu", text: setup.joined(separator: " · "))) }
            if let b = GitInfo.branch(for: p.cwd) { chips.append(Chip(symbol: "arrow.triangle.branch", text: b)) }
            if let msg = p.lastMessage { chips.append(Chip(symbol: "text.bubble", text: "“\(msg)”")) }
        }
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

        let primary = store.primary(now: now)
        let pill = StatusPresenter.model(for: primary, others: [], now: now, pulse: false, ctx: pillContext(for: primary))
        info([pill.title, pill.detail, pill.time].compactMap { $0 }.joined(separator: "  "))
        if let meta = pill.meta { info(meta) }
        let limits = planLimits()
        var usage = "Today \(compactTokens(today.totals.total)) tokens · ≈ \(compactDollars(today.totals.cost))"
        if let c = metrics.context { usage += " · context \(Int(c.percent.rounded()))%" }
        if let f = limits.fiveHour { usage += " · 5h \(Int(f.percent.rounded()))%" }
        if let w = limits.sevenDay { usage += " · week \(Int(w.percent.rounded()))%" }
        info(usage)
        if let e = AppConfig.lastError { info("⚠︎ " + e) }
        if !PrivateTouchBar.isAvailable { info("⚠︎ This macOS does not expose the Touch Bar API") }
        menu.addItem(.separator())

        action("Show on Touch Bar", #selector(showBar))
        action("Hide from Touch Bar", #selector(hideBar))
        action("Full Width (hide Control Strip)", #selector(toggleFullWidth), on: config.fullWidth)
        action("Plan Usage via Claude Code Login (Keychain)", #selector(togglePlanUsage), on: config.planUsageEnabled)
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

    @objc private func togglePlanUsage() {
        var c = config
        c.planUsageFromKeychain = !config.planUsageEnabled
        AppConfig.save(c)
        config = c
        refreshPlanUsage(force: true)
        renderGauges()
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
        refreshPlanUsage(force: true)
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
        let ranked = store.ranked(now: now)
        for s in ranked {
            let age = Int(now - s.updatedAt)
            out.append("session \(s.projectName) [\(SessionStore.effectivePhase(s, now: now).rawValue)] event=\(s.event) tool=\(s.tool ?? "-") detail=\(s.detail ?? "-") host=\(s.host ?? "-") agents=\(s.subagents) tasks=\(s.tasksDone)/\(s.tasks?.count ?? 0) lines=+\(s.linesAdded ?? 0)/-\(s.linesRemoved ?? 0) tools=\(s.turnTools ?? 0)/\(s.sessionTools ?? 0) effort=\(s.effort ?? "-") age=\(age)s")
        }
        let t0 = Date()
        let today = TodayTokenCounter().scan()
        let m = MetricsCalculator.compute(primary: ranked.first, snapshots: StatuslineReader.all())
        let ctx = PillContext(branch: GitInfo.branch(for: ranked.first?.cwd), modelName: m.modelName, limitText: nil)
        let pill = StatusPresenter.model(for: ranked.first, others: Array(ranked.dropFirst()), now: now, pulse: false, ctx: ctx)
        out.append("pill: [\(pill.symbol)] \(pill.title)  \(pill.time ?? "")  \(pill.detail ?? "")")
        out.append("pill2: \(pill.meta ?? "-") dots=\(pill.dots.count)")
        out.append("today: total=\(compactTokens(today.totals.total)) in=\(today.totals.input) out=\(today.totals.output) cacheWrite=\(today.totals.cacheWrite) cacheRead=\(today.totals.cacheRead) responses=\(today.totals.messages) cost=\(String(format: "%.2f", today.totals.cost)) scan=\(Int(Date().timeIntervalSince(t0) * 1000))ms")
        if let hit = today.limitHit { out.append("limit hit: \(hit.type) resets \(untilString(hit.resetsAt) ?? "?")") }
        if let c = m.context {
            out.append(String(format: "context: %.1f%% (%@ / %@) source=%@ model=%@", c.percent, compactTokens(c.used), compactTokens(c.window),
                              c.fromStatusline ? "statusline" : "transcript", m.modelName ?? "?"))
        } else { out.append("context: -") }
        out.append("5h: \(m.statusFive.map { "\($0.window.percent)% resets \(untilString($0.window.resetsAt) ?? "?")" } ?? "-")  week: \(m.statusWeek.map { "\($0.window.percent)% resets \(untilString($0.window.resetsAt) ?? "?")" } ?? "-")")
        let cmds = CommandCatalog.build(config: config, cwd: ranked.first?.cwd)
        out.append("commands (\(cmds.count)): " + cmds.map { $0.submits ? $0.name : $0.name + "…" }.joined(separator: " "))
        return out.joined(separator: "\n")
    }

    /// `ClaudeTouchBar --parse-usage < usage.json` (tests the usage endpoint parser).
    static func parseUsage(_ data: Data) -> String {
        guard let s = PlanUsageClient.parse(data) else { return "unparseable" }
        func w(_ r: RateWindow?) -> String { r.map { "\($0.percent)% resets \(untilString($0.resetsAt) ?? "?")" } ?? "-" }
        return "5h: \(w(s.fiveHour))  week: \(w(s.sevenDay))  extra: \(s.extra.map { "\(prettyWindowName($0.name))=\($0.window.percent)%" }.joined(separator: ","))"
    }
}
