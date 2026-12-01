import AppKit

func symbolImage(_ name: String, color: NSColor, size: CGFloat, weight: NSFont.Weight = .semibold) -> NSImage? {
    let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: weight).applying(.init(paletteColors: [color]))
    return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
}

// MARK: - status pill

/// Two-line live status: what Claude is doing + timer on top; tasks, project/branch, lines, tools, model below.
final class StatusPillView: NSView {
    struct Model: Equatable {
        var symbol = "sparkle"
        var symbolColor: NSColor = .white
        var tint: NSColor?
        var title = ""
        var detail: String?
        var time: String?
        var meta: String?
        /// Other sessions, colored by state.
        var dots: [NSColor] = []
        /// Dark text, for bright tints (yellow "needs you").
        var dark = false
        var spin = false
        var pulse = false
        var animated: Bool { spin || pulse }
    }

    var model = Model() {
        didSet { if model != oldValue { needsDisplay = true } }
    }
    /// Advanced by the app's animation timer while the model is animated.
    var phase: CGFloat = 0 {
        didSet { if model.animated { needsDisplay = true } }
    }
    var onTap: (() -> Void)?
    var onLongPress: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        let tap = NSClickGestureRecognizer(target: self, action: #selector(tapped))
        tap.allowedTouchTypes = .direct
        addGestureRecognizer(tap)
        let press = NSPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.allowedTouchTypes = .direct
        press.minimumPressDuration = 0.5
        addGestureRecognizer(press)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func tapped() { onTap?() }
    @objc private func pressed(_ r: NSPressGestureRecognizer) { if r.state == .began { onLongPress?() } }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        (model.tint ?? NSColor(white: 1, alpha: 0.13)).setFill()
        NSBezierPath(roundedRect: b, xRadius: 7, yRadius: 7).fill()

        // icon: spins while thinking, breathes while a tool runs / Claude waits
        if let img = symbolImage(model.symbol, color: model.symbolColor, size: 14) {
            NSGraphicsContext.saveGraphicsState()
            let t = NSAffineTransform()
            t.translateX(by: 15, yBy: b.midY)
            if model.spin { t.rotate(byRadians: -phase * 0.6) }
            t.concat()
            let alpha: CGFloat = model.pulse ? 0.45 + 0.55 * (0.5 + 0.5 * sin(phase)) : 1
            let s = img.size
            img.draw(in: NSRect(x: -s.width / 2, y: -s.height / 2, width: s.width, height: s.height),
                     from: .zero, operation: .sourceOver, fraction: alpha)
            NSGraphicsContext.restoreGraphicsState()
        }

        let strong: NSColor = model.dark ? .black : .white
        let soft: NSColor = model.dark ? NSColor(white: 0, alpha: 0.62) : NSColor(white: 1, alpha: 0.6)
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let left: CGFloat = 29, right = b.width - 8
        let twoLines = model.meta?.nilIfBlank != nil || !model.dots.isEmpty
        let line1Y: CGFloat = twoLines ? 12.5 : 6.5

        var timeWidth: CGFloat = 0
        if let time = model.time {
            let t = NSAttributedString(string: time, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium), .foregroundColor: soft])
            timeWidth = t.size().width
            t.draw(at: NSPoint(x: right - timeWidth, y: line1Y + 1.5))
        }

        let line1 = NSMutableAttributedString(string: model.title, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: strong, .paragraphStyle: para])
        if let d = model.detail?.nilIfBlank {
            line1.append(NSAttributedString(string: "  " + d, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .regular), .foregroundColor: strong.withAlphaComponent(0.9),
                .paragraphStyle: para]))
        }
        let line1Width = right - left - timeWidth - (timeWidth > 0 ? 6 : 0)
        line1.draw(with: NSRect(x: left, y: line1Y, width: line1Width, height: 17),
                   options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])

        guard twoLines else { return }
        var dotsWidth: CGFloat = 0
        if !model.dots.isEmpty {
            dotsWidth = CGFloat(model.dots.count) * 8
            for (i, c) in model.dots.enumerated() {
                c.setFill()
                NSBezierPath(ovalIn: NSRect(x: right - dotsWidth + CGFloat(i) * 8 + 2, y: 4.5, width: 5, height: 5)).fill()
            }
        }
        if let meta = model.meta?.nilIfBlank {
            let m = NSAttributedString(string: meta, attributes: [
                .font: NSFont.systemFont(ofSize: 9.5, weight: .medium), .foregroundColor: soft, .paragraphStyle: para])
            m.draw(with: NSRect(x: left, y: 1, width: right - left - dotsWidth - 4, height: 12),
                   options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }
}

// MARK: - gauges

/// Row of mini gauges: caption on top, value below, thin level bar at the bottom.
final class GaugesView: NSView {
    struct Gauge: Equatable {
        var caption: String
        var value: String
        var fraction: Double?
        var color: NSColor
    }

    static let gaugeWidth: CGFloat = 46
    static let spacing: CGFloat = 4

    var gauges: [Gauge] = [] {
        didSet {
            guard gauges != oldValue else { return }
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }
    var onTap: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        let tap = NSClickGestureRecognizer(target: self, action: #selector(tapped))
        tap.allowedTouchTypes = .direct
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func tapped() { onTap?() }

    override var intrinsicContentSize: NSSize {
        let n = CGFloat(max(1, gauges.count))
        return NSSize(width: n * Self.gaugeWidth + (n - 1) * Self.spacing, height: 30)
    }

    override func draw(_ dirtyRect: NSRect) {
        let h = bounds.height
        for (i, g) in gauges.enumerated() {
            let r = NSRect(x: CGFloat(i) * (Self.gaugeWidth + Self.spacing), y: 0, width: Self.gaugeWidth, height: h)
            NSColor(white: 1, alpha: 0.10).setFill()
            NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()

            let cap = NSAttributedString(string: g.caption, attributes: [
                .font: NSFont.systemFont(ofSize: 7.5, weight: .bold),
                .foregroundColor: NSColor(white: 1, alpha: 0.55),
                .kern: 0.4,
            ])
            let val = NSAttributedString(string: g.value, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: g.color,
            ])
            let cs = cap.size(), vs = val.size()
            cap.draw(at: NSPoint(x: r.midX - min(cs.width, r.width - 4) / 2, y: h - cs.height - 0.5))
            val.draw(at: NSPoint(x: r.midX - vs.width / 2, y: 5))

            if let f = g.fraction {
                let track = NSRect(x: r.minX + 6, y: 3, width: r.width - 12, height: 2.5)
                NSColor(white: 1, alpha: 0.18).setFill()
                NSBezierPath(roundedRect: track, xRadius: 1.25, yRadius: 1.25).fill()
                var fill = track
                fill.size.width = max(2.5, track.width * CGFloat(min(1, max(0, f))))
                g.color.setFill()
                NSBezierPath(roundedRect: fill, xRadius: 1.25, yRadius: 1.25).fill()
            }
        }
    }
}

// MARK: - presenter

/// Extra facts for the pill that don't live in the session file.
struct PillContext {
    var branch: String?
    var modelName: String?
    /// "5h limit · resets in 1h 20m"
    var limitText: String?
}

enum StatusPresenter {
    static let claudeOrange = NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1)   // #D97757

    static func toolSymbol(_ tool: String?) -> String {
        let t = tool ?? ""
        switch t {
        case "Bash", "BashOutput", "KillShell", "Monitor": return "terminal"
        case "Read": return "doc.text"
        case "Write": return "square.and.pencil"
        case "Edit", "MultiEdit", "NotebookEdit": return "pencil"
        case "Grep", "Glob", "ToolSearch": return "magnifyingglass"
        case "WebFetch", "WebSearch": return "globe"
        case "Task", "Agent": return "person.2.fill"
        case "Skill": return "wand.and.stars"
        case "TodoWrite": return "checklist"
        default:
            if t.hasSuffix("update_plan") { return "checklist" }
            if t.contains("Browser") || t.contains("chrome") { return "safari" }
            return t.hasPrefix("mcp__") ? "puzzlepiece.extension" : "gearshape"
        }
    }

    static func prettyModel(_ id: String?) -> String? {
        guard var m = id?.nilIfBlank, m != "<synthetic>" else { return nil }
        if let b = m.firstIndex(of: "[") { m = String(m[..<b]) }
        let parts = m.replacingOccurrences(of: "claude-", with: "").split(separator: "-")
        guard let family = parts.first else { return m }
        let version = parts.dropFirst().prefix(while: { $0.count <= 2 && Int($0) != nil }).joined(separator: ".")
        return family.prefix(1).uppercased() + family.dropFirst() + (version.isEmpty ? "" : " " + version)
    }

    static func phaseColor(_ p: SessionPhase) -> NSColor {
        switch p {
        case .waiting: return .systemYellow
        case .thinking, .tool, .compacting: return claudeOrange
        case .done: return .systemGreen
        case .error: return .systemRed
        case .idle: return NSColor(white: 1, alpha: 0.35)
        }
    }

    // meta pieces
    static func projectPart(_ s: SessionState, _ ctx: PillContext) -> String {
        s.projectName + (ctx.branch.map { " ⎇ \($0)" } ?? "")
    }

    static func taskPart(_ s: SessionState) -> String? {
        guard let tasks = s.tasks, !tasks.isEmpty else { return nil }
        let current = s.currentTask.map { " " + ($0.activeForm ?? $0.content) } ?? ""
        return "✓\(s.tasksDone)/\(tasks.count)" + current
    }

    static func linesPart(_ s: SessionState) -> String? {
        let a = s.linesAdded ?? 0, r = s.linesRemoved ?? 0
        return a + r > 0 ? "+\(a) −\(r)" : nil
    }

    static func modelPart(_ s: SessionState, _ ctx: PillContext) -> String? {
        let parts = [ctx.modelName ?? prettyModel(s.model), s.effort].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    static func join(_ parts: [String?]) -> String? {
        let p = parts.compactMap { $0?.nilIfBlank }
        return p.isEmpty ? nil : p.joined(separator: "  ·  ")
    }

    static func model(for s: SessionState?, others: [SessionState], now: Double, pulse: Bool, ctx: PillContext) -> StatusPillView.Model {
        var m = StatusPillView.Model()
        m.dots = others.prefix(4).map { phaseColor(SessionStore.effectivePhase($0, now: now)) }
        guard let s else {
            m.title = "Claude Code"
            m.detail = "no active session"
            m.symbolColor = NSColor(white: 1, alpha: 0.6)
            return m
        }
        let phase = SessionStore.effectivePhase(s, now: now)
        let turn = s.turnStartedAt.map { compactDuration(now - $0) }
        let tools = (s.turnTools ?? 0) > 0 ? "\(s.turnTools!) tools" : nil
        let working = claudeOrange.withAlphaComponent(0.62)

        switch phase {
        case .thinking:
            m.symbol = "sparkle"; m.spin = true; m.tint = working
            m.title = "Thinking"
            m.detail = s.subagents > 0 ? "\(s.subagents) agent\(s.subagents == 1 ? "" : "s") running" : s.message
            m.time = turn
            m.meta = join([taskPart(s), projectPart(s, ctx), linesPart(s), tools, modelPart(s, ctx)])
        case .tool:
            m.symbol = toolSymbol(s.tool); m.pulse = true; m.tint = working
            m.title = prettyToolName(s.tool ?? "Tool")
            m.detail = s.detail
            m.time = turn
            m.meta = join([taskPart(s), projectPart(s, ctx), linesPart(s), tools, modelPart(s, ctx)])
        case .compacting:
            m.symbol = "arrow.down.right.and.arrow.up.left"; m.pulse = true
            m.tint = NSColor.systemPurple.withAlphaComponent(0.55)
            m.title = "Compacting"; m.detail = s.detail
            m.time = turn ?? compactDuration(now - s.stateSince)
            m.meta = join([projectPart(s, ctx), modelPart(s, ctx)])
        case .waiting:
            m.symbol = "hand.raised.fill"; m.pulse = true; m.dark = true; m.symbolColor = .black
            m.tint = (pulse ? NSColor.systemYellow : NSColor.systemOrange).withAlphaComponent(0.85)
            m.title = "Needs you"
            m.detail = s.message ?? s.detail
            m.time = compactDuration(now - s.stateSince)
            m.meta = join([s.message != nil ? s.detail : nil, projectPart(s, ctx)])
        case .done:
            m.symbol = "checkmark.circle.fill"; m.tint = NSColor.systemGreen.withAlphaComponent(0.5)
            m.title = "Done"
            m.time = s.lastTurnSeconds.map { compactDuration($0) }
            m.detail = linesPart(s) ?? projectPart(s, ctx)
            m.meta = s.lastMessage.map { "“\($0)”" } ?? join([projectPart(s, ctx), modelPart(s, ctx)])
        case .error:
            m.symbol = "exclamationmark.triangle.fill"; m.tint = NSColor.systemRed.withAlphaComponent(0.65)
            m.title = "Stopped"; m.detail = s.message
            m.meta = join([ctx.limitText, projectPart(s, ctx)])
        case .idle:
            m.symbol = "sparkle"; m.symbolColor = NSColor(white: 1, alpha: 0.6)
            m.title = "Ready"
            m.detail = projectPart(s, ctx)
            m.meta = join([taskPart(s), linesPart(s), modelPart(s, ctx)])
        }
        return m
    }

    static func flash(_ text: String) -> StatusPillView.Model {
        var m = StatusPillView.Model()
        m.symbol = "exclamationmark.circle.fill"
        m.tint = NSColor.systemBlue.withAlphaComponent(0.6)
        m.title = text
        return m
    }

    static func color(forPercent p: Double?) -> NSColor {
        guard let p else { return NSColor(white: 1, alpha: 0.5) }
        if p >= 85 { return .systemRed }
        if p >= 60 { return .systemYellow }
        return .systemGreen
    }

    /// Icons for the command buttons.
    static func commandSymbol(_ c: SlashCommand) -> String? {
        let known: [String: String] = [
            "/clear": "eraser", "/compact": "arrow.down.right.and.arrow.up.left", "/context": "gauge.with.dots.needle.50percent",
            "/usage": "chart.bar.fill", "/model": "cpu", "/resume": "clock.arrow.circlepath", "/rewind": "backward.fill",
            "/simplify": "wand.and.rays", "/code-review": "checkmark.seal", "/review": "checkmark.seal",
            "/security-review": "lock.shield", "/init": "doc.badge.plus", "/memory": "brain", "/mcp": "puzzlepiece.extension",
            "/agents": "person.2", "/hooks": "link", "/permissions": "hand.raised", "/status": "info.circle",
            "/cost": "dollarsign.circle", "/doctor": "stethoscope", "/export": "square.and.arrow.up", "/config": "gearshape",
            "/skills": "sparkles", "/plugin": "puzzlepiece", "/run": "play.fill", "/verify": "checkmark.circle",
            "/loop": "repeat", "/add-dir": "folder.badge.plus", "/batch": "square.stack.3d.up", "/debug": "ladybug",
            "/help": "questionmark.circle",
        ]
        if let s = known[c.name] { return s }
        switch c.source {
        case .plugin: return "puzzlepiece.extension"
        case .user, .project: return "wand.and.stars"
        case .config: return "bookmark"
        case .builtin: return nil
        }
    }

    /// Opaque, dark enough that AppKit keeps white titles: purple = your skills/commands, blue = plugins.
    static func commandTint(_ c: SlashCommand) -> NSColor? {
        switch c.source {
        case .user, .project: return NSColor(srgbRed: 0.36, green: 0.24, blue: 0.52, alpha: 1)
        case .plugin: return NSColor(srgbRed: 0.16, green: 0.30, blue: 0.52, alpha: 1)
        case .config: return NSColor(srgbRed: 0.12, green: 0.38, blue: 0.40, alpha: 1)
        case .builtin: return nil
        }
    }
}
