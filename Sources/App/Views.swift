import AppKit

/// Row of mini gauges: caption on top, value below, thin level bar at the bottom.
final class GaugesView: NSView {
    struct Gauge: Equatable {
        var caption: String
        var value: String
        var fraction: Double?
        var color: NSColor
    }

    static let gaugeWidth: CGFloat = 48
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
                .font: NSFont.systemFont(ofSize: 8, weight: .bold),
                .foregroundColor: NSColor(white: 1, alpha: 0.55),
                .kern: 0.5,
            ])
            let val = NSAttributedString(string: g.value, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold),
                .foregroundColor: g.color,
            ])
            let cs = cap.size(), vs = val.size()
            cap.draw(at: NSPoint(x: r.midX - cs.width / 2, y: h - cs.height - 0.5))
            val.draw(at: NSPoint(x: r.midX - vs.width / 2, y: 5))

            if let f = g.fraction {
                let track = NSRect(x: r.minX + 7, y: 3, width: r.width - 14, height: 2.5)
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

/// How the status pill looks for a session.
struct StatusLook: Equatable {
    var symbol: String
    var title: NSAttributedString
    var tint: NSColor?
    var symbolColor: NSColor
}

enum StatusPresenter {
    static let claudeOrange = NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1)   // #D97757

    static func toolSymbol(_ tool: String?) -> String {
        switch tool ?? "" {
        case "Bash", "BashOutput", "KillShell", "Monitor": return "terminal"
        case "Read": return "doc.text"
        case "Write": return "square.and.pencil"
        case "Edit", "MultiEdit", "NotebookEdit": return "pencil"
        case "Grep", "Glob", "ToolSearch": return "magnifyingglass"
        case "WebFetch", "WebSearch": return "globe"
        case "Task", "Agent": return "person.2.fill"
        case "Skill": return "wand.and.stars"
        case "TodoWrite": return "checklist"
        default: return (tool ?? "").hasPrefix("mcp__") ? "puzzlepiece.extension" : "gearshape"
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

    static func look(for s: SessionState?, others: Int, now: Double, pulse: Bool) -> StatusLook {
        guard let s else {
            return StatusLook(symbol: "sparkle", title: compose(project: nil, main: "Claude Code", time: nil, sub: "idle"),
                              tint: nil, symbolColor: NSColor(white: 1, alpha: 0.6))
        }
        let phase = SessionStore.effectivePhase(s, now: now)
        let turn = s.turnStartedAt.map { compactDuration(now - $0) }
        let project = s.projectName + (others > 0 ? " +\(others)" : "")
        let working = claudeOrange.withAlphaComponent(0.62)
        switch phase {
        case .thinking:
            var sub = s.message
            if s.subagents > 0 { sub = "\(s.subagents) agent\(s.subagents == 1 ? "" : "s") running" }
            return StatusLook(symbol: "sparkle", title: compose(project: project, main: "Thinking", time: turn, sub: sub),
                              tint: working, symbolColor: .white)
        case .tool:
            return StatusLook(symbol: toolSymbol(s.tool),
                              title: compose(project: project, main: prettyToolName(s.tool ?? "Tool"), time: turn, sub: s.detail),
                              tint: working, symbolColor: .white)
        case .compacting:
            return StatusLook(symbol: "arrow.down.right.and.arrow.up.left",
                              title: compose(project: project, main: "Compacting", time: turn ?? compactDuration(now - s.stateSince), sub: s.detail),
                              tint: NSColor.systemPurple.withAlphaComponent(0.55), symbolColor: .white)
        case .waiting:
            let tint = (pulse ? NSColor.systemYellow : NSColor.systemOrange).withAlphaComponent(0.8)
            return StatusLook(symbol: "hand.raised.fill",
                              title: compose(project: project, main: "Needs you", time: compactDuration(now - s.stateSince), sub: s.message ?? s.detail, dark: true),
                              tint: tint, symbolColor: .black)
        case .done:
            return StatusLook(symbol: "checkmark.circle.fill",
                              title: compose(project: project, main: "Done", time: s.lastTurnSeconds.map { compactDuration($0) }, sub: nil),
                              tint: NSColor.systemGreen.withAlphaComponent(0.5), symbolColor: .white)
        case .error:
            return StatusLook(symbol: "exclamationmark.triangle.fill",
                              title: compose(project: project, main: "Stopped", time: nil, sub: s.message),
                              tint: NSColor.systemRed.withAlphaComponent(0.65), symbolColor: .white)
        case .idle:
            return StatusLook(symbol: "sparkle", title: compose(project: project, main: "Ready", time: nil, sub: nil),
                              tint: nil, symbolColor: NSColor(white: 1, alpha: 0.6))
        }
    }

    /// "baflay  Bash  0:42  npm test" — the detail is last so truncation eats it first.
    static func compose(project: String?, main: String, time: String?, sub: String?, dark: Bool = false) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let strong: NSColor = dark ? .black : .white
        let soft: NSColor = dark ? NSColor(white: 0, alpha: 0.6) : NSColor(white: 1, alpha: 0.62)
        let out = NSMutableAttributedString()
        func add(_ s: String, _ font: NSFont, _ color: NSColor) {
            out.append(NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: para]))
        }
        if let project { add(project + "  ", .systemFont(ofSize: 11, weight: .medium), soft) }
        add(main, .systemFont(ofSize: 13, weight: .semibold), strong)
        if let time { add("  " + time, .monospacedDigitSystemFont(ofSize: 12, weight: .regular), soft) }
        if let sub = sub?.nilIfBlank { add("  " + sub, .systemFont(ofSize: 12, weight: .regular), strong) }
        return out
    }

    static func color(forPercent p: Double?) -> NSColor {
        guard let p else { return NSColor(white: 1, alpha: 0.5) }
        if p >= 85 { return .systemRed }
        if p >= 60 { return .systemYellow }
        return .systemGreen
    }
}
