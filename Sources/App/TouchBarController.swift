import AppKit

/// Owns the global (system-modal) Touch Bar:
///   [esc] [status pill, 2 lines] [/commands … scrollable …] <flex> [CTX] [5H] [WEEK] [TODAY] [API $]
/// Tapping the pill or gauges swaps in a details bar (sessions, limits, tokens, cost, tasks).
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
    var onStatusLongPress: (() -> Void)?

    private(set) var config: AppConfig
    private(set) var touchBar = NSTouchBar()
    private let detailsBar = NSTouchBar()
    private var trayItem: NSCustomTouchBarItem?
    private var presented = false
    private var showingDetails = false
    private var detailsTimer: Timer?

    let statusPill = StatusPillView(frame: .zero)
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
    private var detailsWidth: NSLayoutConstraint?
    private var measuredWidth: CGFloat?
    private var measuredStatusX: CGFloat?

    var isShowingDetails: Bool { showingDetails }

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
        let image = symbolImage("sparkle", color: StatusPresenter.claudeOrange, size: 15)
        tray.view = NSButton(image: image ?? NSImage(), target: self, action: #selector(trayTapped))
        trayItem = tray
        PrivateTouchBar.addSystemTrayItem(tray)
        PrivateTouchBar.setControlStripPresence(Self.trayId, true)
        present()
    }

    func present() {
        showingDetails = false
        detailsTimer?.invalidate()
        PrivateTouchBar.setShowsCloseBox(false)
        PrivateTouchBar.present(touchBar, placement: placement, trayIdentifier: Self.trayId)
        presented = true
        Log.info("present (fullWidth: \(config.fullWidth))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.fitToMeasuredWidth() }
    }

    private var placement: Int64 { config.fullWidth ? 1 : 0 }

    func minimize() {
        PrivateTouchBar.minimize(showingDetails ? detailsBar : touchBar)
        presented = false
        showingDetails = false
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
        measuredWidth = nil
        measuredStatusX = nil
        rebuildBar()
        if presented { present() }
    }

    /// A fresh NSTouchBar so the system re-measures every item.
    private func rebuildBar() {
        let bar = NSTouchBar()
        bar.delegate = self
        bar.defaultItemIdentifiers = [Self.escId, Self.statusId, Self.commandsId, .flexibleSpace, Self.gaugesId]
        touchBar = bar
        statusWidth?.constant = CGFloat(config.statusWidth ?? (config.fullWidth ? 290 : 210))
        updateCommandsWidth()
    }

    /// The region the system gives us is only known once the bar is on screen
    /// (1004pt full width on a 13" M1, 685pt next to the Control Strip, behind a ✕ box).
    private func fitToMeasuredWidth() {
        logGeometry()
        guard !showingDetails, let window = statusPill.window, window.frame.width > 300 else { return }
        let w = window.frame.width
        let statusX = statusPill.convert(statusPill.bounds, to: nil).minX
        let changed = (measuredWidth.map { abs($0 - w) > 1 } ?? true) || (measuredStatusX.map { abs($0 - statusX) > 1 } ?? true)
        measuredWidth = w
        measuredStatusX = statusX
        guard changed else { return }
        rebuildBar()
        PrivateTouchBar.present(touchBar, placement: placement, trayIdentifier: Self.trayId)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.logGeometry() }
    }

    private func logGeometry() {
        func describe(_ name: String, _ v: NSView) -> String {
            guard let w = v.window else { return "\(name)=hidden" }
            let r = v.convert(v.bounds, to: nil)
            return "\(name)=\(Int(r.minX))..\(Int(r.maxX)) win=\(Int(w.frame.width))"
        }
        Log.info("geometry " + [describe("status", statusPill), describe("commands", commandsScroll),
                                describe("gauges", gaugesView)].joined(separator: " ")
                 + " commandsContent=\(Int(commandsStack.fittingSize.width)) constraint=\(Int(commandsWidth.first?.constant ?? -1))")
    }

    // MARK: views

    private func configureViews() {
        statusPill.translatesAutoresizingMaskIntoConstraints = false
        let sw = statusPill.widthAnchor.constraint(equalToConstant: 290)
        sw.isActive = true
        statusWidth = sw
        statusPill.heightAnchor.constraint(equalToConstant: 30).isActive = true
        statusPill.onTap = { [weak self] in self?.showDetails() }
        statusPill.onLongPress = { [weak self] in self?.onStatusLongPress?() }

        for (stack, scroll) in [(commandsStack, commandsScroll), (detailsStack, detailsScroll)] {
            stack.orientation = .horizontal
            stack.spacing = 6
            stack.alignment = .centerY
            scroll.documentView = stack
            scroll.hasHorizontalScroller = false
            scroll.hasVerticalScroller = false
            scroll.drawsBackground = false
            scroll.horizontalScrollElasticity = .allowed
            scroll.verticalScrollElasticity = .none
            scroll.translatesAutoresizingMaskIntoConstraints = false
        }
        gaugesView.onTap = { [weak self] in self?.showDetails() }
    }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        let item = NSCustomTouchBarItem(identifier: identifier)
        switch identifier {
        case Self.escId:
            let b = NSButton(title: "esc", target: self, action: #selector(escTapped))
            b.widthAnchor.constraint(equalToConstant: 58).isActive = true
            item.view = b
            item.visibilityPriority = .high
        case Self.statusId:
            item.view = statusPill
            item.visibilityPriority = .high
        case Self.commandsId:
            item.view = commandsScroll
            item.visibilityPriority = .low
        case Self.gaugesId:
            item.view = gaugesView
            item.visibilityPriority = .normal
        case Self.backId:
            let img = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Back")
            let b = NSButton(image: img ?? NSImage(), target: self, action: #selector(backTapped))
            b.widthAnchor.constraint(equalToConstant: 56).isActive = true
            item.view = b
        case Self.detailsId:
            item.view = detailsScroll
        default:
            return nil
        }
        return item
    }

    // MARK: status

    func updateStatus(_ model: StatusPillView.Model) {
        statusPill.model = model
    }

    /// Called ~12x a second by the app while the pill animates.
    func advanceAnimation() {
        guard statusPill.model.animated else { return }
        statusPill.phase += 0.35
    }

    // MARK: details

    /// Popovers don't open inside a system-modal bar, so details is a second system-modal bar
    /// (back button + scrollable chips) that returns to the main bar on its own after 15s.
    func showDetails() {
        onDetailsOpen?()
        showingDetails = true
        PrivateTouchBar.present(detailsBar, placement: placement, trayIdentifier: Self.trayId)
        detailsTimer?.invalidate()
        detailsTimer = Timer.scheduledTimer(timeInterval: 15, target: self, selector: #selector(backTapped),
                                            userInfo: nil, repeats: false)
    }

    func hideDetails() {
        guard showingDetails else { return }
        showingDetails = false
        detailsTimer?.invalidate()
        PrivateTouchBar.present(touchBar, placement: placement, trayIdentifier: Self.trayId)
    }

    @objc private func backTapped() { hideDetails() }

    struct Chip {
        var symbol: String?
        var text: String
        var tint: NSColor?
    }

    func setDetails(sessions: [(SessionState, Chip)], chips: [Chip]) {
        detailSessions = sessions.map(\.0)
        detailsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        func button(_ c: Chip, action: Selector?) -> NSButton {
            let img = c.symbol.flatMap { symbolImage($0, color: .white, size: 12, weight: .medium) }
            let b = img.map { NSButton(title: c.text, image: $0, target: self, action: action) }
                ?? NSButton(title: c.text, target: self, action: action)
            b.imagePosition = .imageLeading
            // Opaque bezel + explicit white text: a translucent white bezel makes AppKit pick black text.
            b.bezelColor = c.tint ?? NSColor(white: 0.2, alpha: 1)
            b.attributedTitle = NSAttributedString(string: c.text, attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .medium), .foregroundColor: NSColor.white])
            return b
        }
        for (i, (_, chip)) in sessions.enumerated() {
            let b = button(chip, action: #selector(sessionTapped(_:)))
            b.tag = i
            detailsStack.addArrangedSubview(b)
        }
        for chip in chips { detailsStack.addArrangedSubview(button(chip, action: nil)) }
        let size = detailsStack.fittingSize
        detailsStack.frame = NSRect(x: 0, y: 0, width: max(size.width, 1), height: 30)
        let room = max(200, (measuredWidth ?? 1004) - (measuredStatusX ?? 68) - 4)
        detailsWidth?.isActive = false
        detailsWidth = detailsScroll.widthAnchor.constraint(equalToConstant: min(max(size.width, 1), room))
        detailsWidth?.isActive = true
    }

    @objc private func sessionTapped(_ sender: NSButton) {
        guard detailSessions.indices.contains(sender.tag) else { return }
        hideDetails()
        onSessionTap?(detailSessions[sender.tag])
    }

    // MARK: gauges

    func updateGauges(_ gauges: [GaugesView.Gauge]) {
        let countChanged = gauges.count != gaugesView.gauges.count
        gaugesView.gauges = gauges
        if countChanged { relayout() }
    }

    /// Gauge count changed: resize the commands row and re-present so it reflows.
    private func relayout() {
        updateCommandsWidth()
        guard presented, !showingDetails else { return }
        rebuildBar()
        PrivateTouchBar.present(touchBar, placement: placement, trayIdentifier: Self.trayId)
    }

    // MARK: commands

    func setCommands(_ list: [SlashCommand]) {
        guard list != commands else { return }
        commands = list
        commandsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i, c) in list.enumerated() {
            let title = c.submits ? c.name : c.name + "…"
            let img = StatusPresenter.commandSymbol(c).flatMap { symbolImage($0, color: .white, size: 11.5, weight: .medium) }
            let b = img.map { NSButton(title: title, image: $0, target: self, action: #selector(commandTapped(_:))) }
                ?? NSButton(title: title, target: self, action: #selector(commandTapped(_:)))
            b.imagePosition = .imageLeading
            b.bezelColor = StatusPresenter.commandTint(c)
            b.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .regular), .foregroundColor: NSColor.white])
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
            // [✕?][esc] 8 [status] 8 [commands] 8 [flex] [gauges] ~4pt edge
            let region = measuredWidth ?? (config.fullWidth ? 1004 : 685)
            let statusX = measuredStatusX ?? (config.fullWidth ? 66 : 130)
            let statusEnd = statusX + (statusWidth?.constant ?? 290)
            let available = max(80, region - statusEnd - 8 - 8 - gaugesView.intrinsicContentSize.width - 4)
            commandsWidth = [commandsScroll.widthAnchor.constraint(equalToConstant: min(content, available))]
        }
        NSLayoutConstraint.activate(commandsWidth)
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
