import AppKit

/// Owns the global (system-modal) Touch Bar:
///   [esc] [status pill] [/commands … scrollable …] <flex> [CTX] [5H] [WEEK] [TODAY]
final class TouchBarController: NSObject, NSTouchBarDelegate {
    static let trayId = NSTouchBarItem.Identifier("com.yazan.claudetouchbar.tray")
    private static let escId = NSTouchBarItem.Identifier("com.yazan.claudetouchbar.esc")
    private static let statusId = NSTouchBarItem.Identifier("com.yazan.claudetouchbar.status")
    private static let commandsId = NSTouchBarItem.Identifier("com.yazan.claudetouchbar.commands")
    private static let gaugesId = NSTouchBarItem.Identifier("com.yazan.claudetouchbar.gauges")
    private static let detailsId = NSTouchBarItem.Identifier("com.yazan.claudetouchbar.details")
    private static let backId = NSTouchBarItem.Identifier("com.yazan.claudetouchbar.back")

    var onCommand: ((SlashCommand, Bool) -> Void)?
    var onEsc: (() -> Void)?
    var onSessionTap: ((SessionState) -> Void)?
    var onDetailsOpen: (() -> Void)?

    private(set) var config: AppConfig
    private(set) var touchBar = NSTouchBar()
    private let detailsBar = NSTouchBar()
    private var trayItem: NSCustomTouchBarItem?
    private var showingDetails = false
    private var detailsTimer: Timer?
    private var presented = false

    private let statusButton = NSButton(title: "", target: nil, action: nil)
    private let commandsStack = NSStackView()
    private let commandsScroll = NSScrollView()
    let gaugesView = GaugesView(frame: .zero)
    private let detailsStack = NSStackView()
    private let detailsScroll = NSScrollView()

    private var commands: [SlashCommand] = []
    private var detailSessions: [SessionState] = []
    private var lastLongPress = Date.distantPast
    private var statusWidth: NSLayoutConstraint?
    private var commandsWidth: [NSLayoutConstraint] = []
    private var lastLook: StatusLook?
    private var measuredWidth: CGFloat?
    private var measuredStatusX: CGFloat?
    private var detailsWidth: NSLayoutConstraint?

    init(config: AppConfig) {
        self.config = config
        super.init()
        detailsBar.delegate = self
        detailsBar.defaultItemIdentifiers = [Self.backId, Self.detailsId]
        configureViews()
        rebuildBar()
    }

    // MARK: presenting

    func install() {
        let tray = NSCustomTouchBarItem(identifier: Self.trayId)
        let image = NSImage(systemSymbolName: "sparkle", accessibilityDescription: "Claude")?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .semibold))
        let button = NSButton(image: image ?? NSImage(), target: self, action: #selector(trayTapped))
        button.contentTintColor = StatusPresenter.claudeOrange
        tray.view = button
        trayItem = tray
        PrivateTouchBar.addSystemTrayItem(tray)
        PrivateTouchBar.setControlStripPresence(Self.trayId, true)
        present()
    }

    func present() {
        showingDetails = false
        detailsTimer?.invalidate()
        PrivateTouchBar.setShowsCloseBox(false)
        PrivateTouchBar.present(touchBar, placement: config.fullWidth ? 1 : 0, trayIdentifier: Self.trayId)
        presented = true
        Log.info("present (fullWidth: \(config.fullWidth))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.fitToMeasuredWidth() }
    }

    /// The region the system gives us (685pt with the Control Strip on this Mac, more without) is only
    /// known once the bar is on screen. Size the commands row to it, then re-present so nothing is dropped.
    private func fitToMeasuredWidth() {
        logGeometry()
        guard let window = statusButton.window, window.frame.width > 300 else { return }
        let w = window.frame.width
        // Where the pill starts tells us whether the system put its ✕ close box in front of esc.
        let statusX = statusButton.convert(statusButton.bounds, to: nil).minX
        let changed = measuredWidth.map { abs($0 - w) > 1 } ?? true
        let insetChanged = measuredStatusX.map { abs($0 - statusX) > 1 } ?? true
        measuredWidth = w
        measuredStatusX = statusX
        guard changed || insetChanged else { return }
        updateCommandsWidth()
        rebuildBar()
        PrivateTouchBar.present(touchBar, placement: config.fullWidth ? 1 : 0, trayIdentifier: Self.trayId)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.logGeometry() }
    }

    private func logGeometry() {
        func describe(_ name: String, _ v: NSView) -> String {
            guard let w = v.window else { return "\(name)=hidden" }
            let r = v.convert(v.bounds, to: nil)
            return "\(name)=\(Int(r.minX))..\(Int(r.maxX)) win=\(Int(w.frame.minX))+\(Int(w.frame.width))"
        }
        Log.info("geometry " + [describe("status", statusButton), describe("commands", commandsScroll),
                                describe("gauges", gaugesView)].joined(separator: " ")
                 + " commandsContent=\(Int(commandsStack.fittingSize.width)) constraint=\(Int(commandsWidth.first?.constant ?? -1))")
    }

    func minimize() {
        PrivateTouchBar.minimize(touchBar)
        presented = false
    }

    func teardown() {
        PrivateTouchBar.dismiss(touchBar)
        if let trayItem {
            PrivateTouchBar.setControlStripPresence(Self.trayId, false)
            PrivateTouchBar.removeSystemTrayItem(trayItem)
        }
    }

    @objc private func trayTapped() {
        if presented && touchBar.isVisible { minimize() } else { present() }
    }

    func apply(config newConfig: AppConfig) {
        let layoutChanged = newConfig.fullWidth != config.fullWidth
            || newConfig.statusWidth != config.statusWidth || newConfig.commandsWidth != config.commandsWidth
        config = newConfig
        guard layoutChanged else { return }
        measuredWidth = nil   // the region changes size with the Control Strip
        measuredStatusX = nil
        rebuildBar()
        if presented { present() }
    }

    /// A fresh NSTouchBar so the system re-measures every item.
    private func rebuildBar() {
        let bar = NSTouchBar()
        bar.delegate = self
        // No minimize button: the system adds its own ✕ (close box) on the left.
        bar.defaultItemIdentifiers = [Self.escId, Self.statusId, Self.commandsId, .flexibleSpace, Self.gaugesId]
        touchBar = bar
        statusWidth?.constant = CGFloat(config.statusWidth ?? (config.fullWidth ? 250 : 200))
        updateCommandsWidth()
    }

    // MARK: views

    private func configureViews() {
        statusButton.target = self
        statusButton.action = #selector(statusTapped)
        statusButton.imagePosition = .imageLeading
        statusButton.imageHugsTitle = true
        statusButton.alignment = .left
        (statusButton.cell as? NSButtonCell)?.lineBreakMode = .byTruncatingTail
        statusButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusButton.translatesAutoresizingMaskIntoConstraints = false
        let sw = statusButton.widthAnchor.constraint(equalToConstant: 250)
        sw.isActive = true
        statusWidth = sw

        commandsStack.orientation = .horizontal
        commandsStack.spacing = 6
        commandsStack.alignment = .centerY
        commandsStack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        commandsScroll.documentView = commandsStack
        commandsScroll.hasHorizontalScroller = false
        commandsScroll.hasVerticalScroller = false
        commandsScroll.drawsBackground = false
        commandsScroll.horizontalScrollElasticity = .allowed
        commandsScroll.verticalScrollElasticity = .none
        commandsScroll.translatesAutoresizingMaskIntoConstraints = false

        gaugesView.onTap = { [weak self] in self?.showDetails() }

        detailsStack.orientation = .horizontal
        detailsStack.spacing = 6
        detailsStack.alignment = .centerY
        detailsScroll.documentView = detailsStack
        detailsScroll.hasHorizontalScroller = false
        detailsScroll.hasVerticalScroller = false
        detailsScroll.drawsBackground = false
        detailsScroll.verticalScrollElasticity = .none
        detailsScroll.translatesAutoresizingMaskIntoConstraints = false
    }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        switch identifier {
        case Self.escId:
            let item = NSCustomTouchBarItem(identifier: identifier)
            let b = NSButton(title: "esc", target: self, action: #selector(escTapped))
            b.widthAnchor.constraint(equalToConstant: 60).isActive = true
            item.view = b
            item.visibilityPriority = .high
            return item
        case Self.statusId:
            let item = NSCustomTouchBarItem(identifier: identifier)
            item.view = statusButton
            item.visibilityPriority = .high
            return item
        case Self.commandsId:
            let item = NSCustomTouchBarItem(identifier: identifier)
            item.view = commandsScroll
            item.visibilityPriority = .low
            return item
        case Self.gaugesId:
            let item = NSCustomTouchBarItem(identifier: identifier)
            item.view = gaugesView
            item.visibilityPriority = .normal
            return item
        case Self.backId:
            let item = NSCustomTouchBarItem(identifier: identifier)
            let img = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Back")
            let b = NSButton(image: img ?? NSImage(), target: self, action: #selector(backTapped))
            b.widthAnchor.constraint(equalToConstant: 56).isActive = true
            item.view = b
            return item
        case Self.detailsId:
            let item = NSCustomTouchBarItem(identifier: identifier)
            item.view = detailsScroll
            return item
        default:
            return nil
        }
    }

    // MARK: status

    func updateStatus(_ look: StatusLook) {
        guard look != lastLook else { return }
        lastLook = look
        statusButton.attributedTitle = look.title
        let img = NSImage(systemSymbolName: look.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
        statusButton.image = img
        statusButton.contentTintColor = look.symbolColor
        statusButton.bezelColor = look.tint
    }

    @objc private func statusTapped() { showDetails() }

    /// Popovers don't open inside a system-modal bar, so details is a second system-modal bar
    /// (back button + scrollable chips) that returns to the main bar on its own after 12s.
    func showDetails() {
        onDetailsOpen?()
        showingDetails = true
        PrivateTouchBar.present(detailsBar, placement: config.fullWidth ? 1 : 0, trayIdentifier: Self.trayId)
        detailsTimer?.invalidate()
        detailsTimer = Timer.scheduledTimer(timeInterval: 12, target: self, selector: #selector(backTapped),
                                            userInfo: nil, repeats: false)
    }

    func hideDetails() {
        guard showingDetails else { return }
        showingDetails = false
        detailsTimer?.invalidate()
        PrivateTouchBar.present(touchBar, placement: config.fullWidth ? 1 : 0, trayIdentifier: Self.trayId)
    }

    var isShowingDetails: Bool { showingDetails }

    @objc private func backTapped() { hideDetails() }

    // MARK: gauges + details

    func updateGauges(_ gauges: [GaugesView.Gauge]) {
        gaugesView.gauges = gauges
    }

    func setDetails(sessions: [(SessionState, String)], chips: [String]) {
        detailSessions = sessions.map(\.0)
        detailsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i, (_, text)) in sessions.enumerated() {
            let b = NSButton(title: text, target: self, action: #selector(sessionTapped(_:)))
            b.tag = i
            detailsStack.addArrangedSubview(b)
        }
        for c in chips {
            let label = NSTextField(labelWithString: c)
            label.font = .systemFont(ofSize: 13, weight: .medium)
            label.textColor = NSColor(white: 1, alpha: 0.85)
            detailsStack.addArrangedSubview(label)
        }
        let size = detailsStack.fittingSize
        detailsStack.frame = NSRect(x: 0, y: 0, width: size.width, height: 30)
        let room = max(200, (measuredWidth ?? 1004) - (measuredStatusX ?? 68) - 72)
        detailsWidth?.isActive = false
        detailsWidth = detailsScroll.widthAnchor.constraint(equalToConstant: min(max(size.width, 1), room))
        detailsWidth?.isActive = true
    }

    @objc private func sessionTapped(_ sender: NSButton) {
        guard detailSessions.indices.contains(sender.tag) else { return }
        hideDetails()
        onSessionTap?(detailSessions[sender.tag])
    }

    // MARK: commands

    func setCommands(_ list: [SlashCommand]) {
        guard list != commands else { return }
        commands = list
        commandsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i, c) in list.enumerated() {
            let b = NSButton(title: c.submits ? c.name : c.name + "…", target: self, action: #selector(commandTapped(_:)))
            b.tag = i
            let press = NSPressGestureRecognizer(target: self, action: #selector(commandPressed(_:)))
            press.allowedTouchTypes = .direct
            press.minimumPressDuration = 0.45
            b.addGestureRecognizer(press)
            commandsStack.addArrangedSubview(b)
        }
        updateCommandsWidth()
    }

    private func updateCommandsWidth() {
        let size = commandsStack.fittingSize
        commandsStack.frame = NSRect(x: 0, y: 0, width: max(size.width, 1), height: 30)
        NSLayoutConstraint.deactivate(commandsWidth)
        let content = max(size.width, 60)
        if let fixed = config.commandsWidth {
            commandsWidth = [commandsScroll.widthAnchor.constraint(equalToConstant: CGFloat(fixed))]
        } else {
            // [✕ close box?][esc] 8 [status] 8 [commands] 8 [flex] [gauges] ~3pt edge.
            // Measured on a 13" M1: full width = 1004pt region, pill at x=68 (no ✕);
            // with the Control Strip = 685pt, pill at x=132 (✕ box in front of esc).
            let region = measuredWidth ?? (config.fullWidth ? 1004 : 685)
            let statusX = measuredStatusX ?? (config.fullWidth ? 68 : 132)
            let statusEnd = statusX + (statusWidth?.constant ?? 250)
            let available = max(80, region - statusEnd - 8 - 8 - gaugesView.intrinsicContentSize.width - 4)
            commandsWidth = [commandsScroll.widthAnchor.constraint(equalToConstant: min(content, available))]
        }
        NSLayoutConstraint.activate(commandsWidth)
    }

    /// Gauge count changed (plan limits appeared): resize the commands row and re-present so it reflows.
    func relayout() {
        updateCommandsWidth()
        guard presented else { return }
        rebuildBar()
        PrivateTouchBar.present(touchBar, placement: config.fullWidth ? 1 : 0, trayIdentifier: Self.trayId)
    }

    @objc private func commandTapped(_ sender: NSButton) {
        guard Date().timeIntervalSince(lastLongPress) > 0.8, commands.indices.contains(sender.tag) else { return }
        let c = commands[sender.tag]
        onCommand?(c, c.submits && config.submitsByDefault)
    }

    @objc private func commandPressed(_ r: NSPressGestureRecognizer) {
        guard r.state == .began, let b = r.view as? NSButton, commands.indices.contains(b.tag) else { return }
        lastLongPress = Date()
        onCommand?(commands[b.tag], false)   // long press: type only, never submit
    }

    @objc private func escTapped() { onEsc?() }
}
