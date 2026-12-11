import Cocoa

private protocol SwitcherHUDContent: NSView {
    func updateSelection(index: Int)
    func refreshHiddenStates()
}

final class SwitcherController {
    static let shared = SwitcherController()

    private(set) var isVisible: Bool = false
    private var showAllWindows: Bool = true
    private var layout: SwitcherLayout = .horizontal
    private var items: [WindowItem] = []
    private var selectedIndex: Int = 0

    private var panel: NSPanel?
    private var hudView: SwitcherHUDContent?

    /// Prevents hover selection from firing under a stationary cursor when the HUD pops up or after keyboard stepping.
    private var hoverAnchorLocation: NSPoint = .zero
    private var hoverUnlocked: Bool = false
    private let hoverActivationDistance: CGFloat = 4.0

    private init() {}

    func showOrStep(reverse: Bool) {
        if !isVisible {
            showAllWindows = Settings.shared.showAllWindowsInSwitcher
            layout = Settings.shared.switcherLayout

            let ordered = buildItems(showAllWindows: showAllWindows)
            guard !ordered.isEmpty else {
                EventInterceptor.shared.clearSwitcherSession()
                return
            }

            items = ordered
            if items.count == 1 {
                selectedIndex = 0
            } else {
                selectedIndex = reverse ? (items.count - 1) : 1
            }
            isVisible = true
            presentPanel()

            if showAllWindows {
                WindowTracker.shared.refreshAllAppsAsync { [weak self] in
                    self?.refreshVisibleWindowList()
                }
            }
        } else {
            step(reverse: reverse)
        }
    }

    func step(reverse: Bool) {
        guard isVisible, !items.isEmpty else { return }
        resetHoverGate()
        if reverse {
            selectedIndex = (selectedIndex - 1 + items.count) % items.count
        } else {
            selectedIndex = (selectedIndex + 1) % items.count
        }
        hudView?.updateSelection(index: selectedIndex)
    }

    func select(index: Int) {
        guard isVisible, index >= 0, index < items.count else { return }
        selectedIndex = index
        hudView?.updateSelection(index: selectedIndex)
    }

    private func resetHoverGate() {
        hoverAnchorLocation = NSEvent.mouseLocation
        hoverUnlocked = false
    }

    private func handleHover(index: Int) {
        guard isVisible else { return }
        if !hoverUnlocked {
            let cur = NSEvent.mouseLocation
            let dist = hypot(cur.x - hoverAnchorLocation.x, cur.y - hoverAnchorLocation.y)
            guard dist >= hoverActivationDistance else { return }
            hoverUnlocked = true
        }
        if selectedIndex != index {
            select(index: index)
        }
    }

    func commit() {
        guard isVisible else { return }
        let modeAllWindows = showAllWindows
        let target: WindowItem? = (selectedIndex >= 0 && selectedIndex < items.count) ? items[selectedIndex] : nil

        hidePanel()

        guard let item = target, !item.app.isTerminated else { return }
        FocusGuard.shared.recordIntentionalSwitch(toPID: item.app.processIdentifier)
        if modeAllWindows {
            SingleWindowFocuser.focusWindow(item)
        } else {
            SingleWindowFocuser.focusLatestWindow(of: item.app, activateIfNoWindows: true)
        }
    }

    func cancel() {
        guard isVisible else { return }
        hidePanel()
    }

    func closeSelectedWindow() {
        guard isVisible, showAllWindows, selectedIndex >= 0, selectedIndex < items.count else { return }
        let item = items[selectedIndex]
        if SingleWindowFocuser.closeWindow(item) {
            items.remove(at: selectedIndex)
            if items.isEmpty {
                hidePanel()
                return
            }
            if selectedIndex >= items.count {
                selectedIndex = items.count - 1
            }
            rebuildPanelContent()
        }
    }

    func quitSelectedApp() {
        guard isVisible, selectedIndex >= 0, selectedIndex < items.count else { return }
        let app = items[selectedIndex].app
        let pid = app.processIdentifier
        app.terminate()
        items.removeAll { $0.app.processIdentifier == pid }
        if items.isEmpty {
            hidePanel()
            return
        }
        if selectedIndex >= items.count {
            selectedIndex = items.count - 1
        }
        rebuildPanelContent()
    }

    func toggleHideSelectedApp() {
        guard isVisible, selectedIndex >= 0, selectedIndex < items.count else { return }
        let app = items[selectedIndex].app
        if app.isHidden {
            app.unhide()
        } else {
            app.hide()
        }
        hudView?.refreshHiddenStates()
    }

    // MARK: - Helpers

    private func buildItems(showAllWindows: Bool) -> [WindowItem] {
        if showAllWindows {
            return WindowTracker.shared.cachedOrderedWindows()
        }
        return WindowTracker.shared.orderedApps().map { app in
            WindowItem(
                app: app,
                windowElement: nil,
                windowID: nil,
                title: app.localizedName ?? "",
                isMinimized: false,
                isHidden: app.isHidden
            )
        }
    }

    private func refreshVisibleWindowList() {
        guard isVisible, showAllWindows else { return }
        let selectedKey = (selectedIndex >= 0 && selectedIndex < items.count) ? items[selectedIndex].key : nil
        let selectedPID = (selectedIndex >= 0 && selectedIndex < items.count) ? items[selectedIndex].app.processIdentifier : nil

        let updated = WindowTracker.shared.cachedOrderedWindows()
        guard !updated.isEmpty else { return }

        let changed = updated.count != items.count || zip(updated, items).contains { lhs, rhs in
            lhs.windowID != rhs.windowID ||
            lhs.app.processIdentifier != rhs.app.processIdentifier ||
            lhs.title != rhs.title ||
            lhs.isMinimized != rhs.isMinimized
        }
        guard changed else { return }

        items = updated
        if let key = selectedKey, let newIdx = updated.firstIndex(where: { $0.key == key }) {
            selectedIndex = newIdx
        } else if let pid = selectedPID, let newIdx = updated.firstIndex(where: { $0.app.processIdentifier == pid }) {
            selectedIndex = newIdx
        } else {
            selectedIndex = min(selectedIndex, updated.count - 1)
        }
        rebuildPanelContent()
    }

    // MARK: - Panel UI

    private func presentPanel() {
        resetHoverGate()
        let p = ensurePanel()
        rebuildPanelContent()
        p.orderFrontRegardless()
    }

    private func hidePanel() {
        isVisible = false
        hoverUnlocked = false
        items = []
        selectedIndex = 0
        EventInterceptor.shared.clearSwitcherSession()
        panel?.orderOut(nil)
    }

    private func ensurePanel() -> NSPanel {
        if let existing = panel {
            return existing
        }
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 140),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .screenSaver
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = false
        p.acceptsMouseMovedEvents = true
        p.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .transient,
            .ignoresCycle
        ]
        self.panel = p
        return p
    }

    private func activeScreen() -> NSScreen {
        let mouseLoc = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) {
            return screen
        }
        return NSScreen.main ?? NSScreen.screens[0]
    }

    private func rebuildPanelContent() {
        guard let p = panel else { return }
        let screen = activeScreen()

        let view: SwitcherHUDContent
        switch layout {
        case .horizontal:
            let maxWidth = screen.visibleFrame.width * 0.90
            view = HorizontalStripHUDView(
                items: items,
                selectedIndex: selectedIndex,
                showWindowSubtitles: showAllWindows,
                maxWidth: maxWidth,
                onHover: { [weak self] idx in self?.handleHover(index: idx) },
                onClick: { [weak self] idx in
                    self?.select(index: idx)
                    self?.commit()
                }
            )
        case .vertical:
            let maxWidth = min(600, screen.visibleFrame.width * 0.85)
            let maxHeight = screen.visibleFrame.height * 0.68
            view = WindowListHUDView(
                items: items,
                selectedIndex: selectedIndex,
                showWindowDetails: showAllWindows,
                width: maxWidth,
                maxHeight: maxHeight,
                onHover: { [weak self] idx in self?.handleHover(index: idx) },
                onClick: { [weak self] idx in
                    self?.select(index: idx)
                    self?.commit()
                }
            )
        }

        self.hudView = view
        let size = view.intrinsicContentSize
        let origin = NSPoint(
            x: floor(screen.frame.midX - size.width / 2),
            y: floor(screen.frame.midY - size.height / 2)
        )
        p.setFrame(NSRect(origin: origin, size: size), display: false)
        p.contentView = view
    }
}

// MARK: - Horizontal (Native Mac-like) Strip HUD

private final class HorizontalStripHUDView: NSView, SwitcherHUDContent {
    private let items: [WindowItem]
    private var selectedIndex: Int
    private let showWindowSubtitles: Bool
    private let maxWidth: CGFloat
    private let onHover: (Int) -> Void
    private let onClick: (Int) -> Void

    private let barPane = NSVisualEffectView()
    private let pillPane = NSVisualEffectView()
    private var tileViews: [HorizontalTileView] = []
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")

    private let tileWidth: CGFloat
    private let tileHeight: CGFloat
    private let reserveCaptionRow: Bool
    private let countsByPID: [pid_t: Int]
    private let tileSpacing: CGFloat = 6
    private let barPadX: CGFloat = 14
    private let barPadY: CGFloat = 12
    private let paneGap: CGFloat = 10
    private let pillPadX: CGFloat = 18
    private let pillPadY: CGFloat = 8
    private let primaryLabelHeight: CGFloat = 19
    private let secondaryLabelHeight: CGFloat

    init(
        items: [WindowItem],
        selectedIndex: Int,
        showWindowSubtitles: Bool,
        maxWidth: CGFloat,
        onHover: @escaping (Int) -> Void,
        onClick: @escaping (Int) -> Void
    ) {
        self.items = items
        self.selectedIndex = selectedIndex
        self.showWindowSubtitles = showWindowSubtitles
        self.maxWidth = maxWidth
        self.onHover = onHover
        self.onClick = onClick
        self.secondaryLabelHeight = showWindowSubtitles ? 15 : 0

        var counts: [pid_t: Int] = [:]
        for item in items {
            counts[item.app.processIdentifier, default: 0] += 1
        }
        self.countsByPID = counts

        let count = max(items.count, 1)
        let available = maxWidth - (barPadX * 2) - CGFloat(count - 1) * tileSpacing
        let ideal: CGFloat = 86
        let computed = floor(available / CGFloat(count))
        let width = min(ideal, max(32, computed))
        self.tileWidth = width

        let hasMultiWindow = showWindowSubtitles && counts.values.contains(where: { $0 > 1 }) && width >= 56
        self.reserveCaptionRow = hasMultiWindow
        self.tileHeight = hasMultiWindow ? (width + 16) : width

        super.init(frame: .zero)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var barWidth: CGFloat {
        let count = CGFloat(max(items.count, 1))
        let contentWidth = count * tileWidth + max(0, count - 1) * tileSpacing + barPadX * 2
        return min(maxWidth, max(160, contentWidth))
    }

    private var barHeight: CGFloat {
        barPadY * 2 + tileHeight
    }

    private var pillHeight: CGFloat {
        pillPadY * 2 + primaryLabelHeight + secondaryLabelHeight
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: barWidth, height: barHeight + paneGap + pillHeight)
    }

    private func configureGlass(_ view: NSVisualEffectView, cornerRadius: CGFloat) {
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = cornerRadius
        view.layer?.masksToBounds = true
        view.layer?.borderWidth = 0.75
        view.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
    }

    private func setup() {
        let size = intrinsicContentSize
        frame = NSRect(origin: .zero, size: size)

        // 1. Tight icon bar pane on top
        configureGlass(barPane, cornerRadius: 20)
        barPane.frame = NSRect(x: 0, y: pillHeight + paneGap, width: barWidth, height: barHeight)
        addSubview(barPane)

        let totalTilesWidth = CGFloat(items.count) * tileWidth + CGFloat(max(0, items.count - 1)) * tileSpacing
        let startX = floor((barWidth - totalTilesWidth) / 2)

        for (i, item) in items.enumerated() {
            let x = startX + CGFloat(i) * (tileWidth + tileSpacing)
            let showMiniCaption = reserveCaptionRow && (countsByPID[item.app.processIdentifier] ?? 0) > 1
            let tile = HorizontalTileView(
                frame: NSRect(x: x, y: barPadY, width: tileWidth, height: tileHeight),
                item: item,
                isSelected: i == selectedIndex,
                reserveCaptionRow: reserveCaptionRow,
                showMiniCaption: showMiniCaption,
                onHover: { [weak self] in self?.onHover(i) },
                onClick: { [weak self] in self?.onClick(i) }
            )
            barPane.addSubview(tile)
            tileViews.append(tile)
        }

        // 2. Separate floating glass pill below for selected window info
        configureGlass(pillPane, cornerRadius: 14)
        addSubview(pillPane)

        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingMiddle
        pillPane.addSubview(titleLabel)

        if showWindowSubtitles {
            subtitleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
            subtitleLabel.textColor = .secondaryLabelColor
            subtitleLabel.alignment = .center
            subtitleLabel.lineBreakMode = .byTruncatingTail
            pillPane.addSubview(subtitleLabel)
        }

        updateTitle()
    }

    func updateSelection(index: Int) {
        guard index >= 0, index < tileViews.count else { return }
        if selectedIndex >= 0, selectedIndex < tileViews.count {
            tileViews[selectedIndex].setSelected(false)
        }
        selectedIndex = index
        tileViews[selectedIndex].setSelected(true)
        updateTitle()
    }

    func refreshHiddenStates() {
        for (i, item) in items.enumerated() where i < tileViews.count {
            tileViews[i].setDimmed(item.isMinimized || item.app.isHidden)
        }
    }

    private func updateTitle() {
        guard selectedIndex >= 0, selectedIndex < items.count else {
            titleLabel.stringValue = ""
            subtitleLabel.stringValue = ""
            pillPane.isHidden = true
            return
        }

        pillPane.isHidden = false
        let item = items[selectedIndex]
        if showWindowSubtitles {
            titleLabel.stringValue = item.displayTitle
            var sub = item.appName
            if item.windowElement == nil {
                sub = sub.isEmpty ? "No windows" : "\(sub) · No windows"
            } else if item.isMinimized {
                sub = sub.isEmpty ? "Minimized" : "\(sub) · Minimized"
            } else if item.isHidden {
                sub = sub.isEmpty ? "Hidden" : "\(sub) · Hidden"
            }
            subtitleLabel.stringValue = sub
        } else {
            titleLabel.stringValue = item.appName
            subtitleLabel.stringValue = ""
        }

        // Size pill snugly around the selected title/subtitle and center under the icon bar
        let titleMeasured = titleLabel.attributedStringValue.size().width
        let subMeasured = showWindowSubtitles ? subtitleLabel.attributedStringValue.size().width : 0
        let maxPillW = min(560, barWidth)
        let minPillW = min(140, maxPillW)
        let pillW = min(maxPillW, max(minPillW, ceil(max(titleMeasured, subMeasured)) + pillPadX * 2 + 4))
        let pillX = floor((barWidth - pillW) / 2)

        pillPane.frame = NSRect(x: pillX, y: 0, width: pillW, height: pillHeight)
        titleLabel.frame = NSRect(
            x: pillPadX,
            y: pillPadY + secondaryLabelHeight,
            width: pillW - pillPadX * 2,
            height: primaryLabelHeight
        )
        if showWindowSubtitles {
            subtitleLabel.frame = NSRect(
                x: pillPadX,
                y: pillPadY,
                width: pillW - pillPadX * 2,
                height: secondaryLabelHeight
            )
        }

        window?.invalidateShadow()
    }
}

private final class HorizontalTileView: NSView {
    private let iconView = NSImageView()
    private let miniLabel = NSTextField(labelWithString: "")
    private let onHover: () -> Void
    private let onClick: () -> Void
    private var trackingAreaRef: NSTrackingArea?

    init(
        frame: NSRect,
        item: WindowItem,
        isSelected: Bool,
        reserveCaptionRow: Bool,
        showMiniCaption: Bool,
        onHover: @escaping () -> Void,
        onClick: @escaping () -> Void
    ) {
        self.onHover = onHover
        self.onClick = onClick
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true

        // Place every icon in the exact same square region at the top of its tile so all icons align identically
        let captionBand: CGFloat = reserveCaptionRow ? 16 : 0
        let iconSquare = NSRect(x: 0, y: captionBand, width: frame.width, height: frame.height - captionBand)
        let inset = floor(iconSquare.width * 0.12)
        iconView.frame = iconSquare.insetBy(dx: inset, dy: inset)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.image = item.app.icon ?? NSWorkspace.shared.icon(forFile: "/Applications")
        addSubview(iconView)

        if showMiniCaption {
            miniLabel.stringValue = item.displayTitle
            miniLabel.font = NSFont.systemFont(ofSize: 10, weight: .medium)
            miniLabel.textColor = .secondaryLabelColor
            miniLabel.alignment = .center
            miniLabel.lineBreakMode = .byTruncatingTail
            miniLabel.frame = NSRect(x: 4, y: 4, width: frame.width - 8, height: 14)
            addSubview(miniLabel)
        }

        setDimmed(item.isMinimized || item.isHidden)
        setSelected(isSelected)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHover()
    }

    override func mouseMoved(with event: NSEvent) {
        onHover()
    }

    override func mouseDown(with event: NSEvent) {
        onClick()
    }

    func setSelected(_ selected: Bool) {
        if selected {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.16).cgColor
            layer?.borderWidth = 1.5
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.32).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderWidth = 0
            layer?.borderColor = nil
        }
    }

    func setDimmed(_ dimmed: Bool) {
        let alpha: CGFloat = dimmed ? 0.5 : 1.0
        iconView.alphaValue = alpha
        miniLabel.alphaValue = alpha
    }
}

// MARK: - Vertical List HUD

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class WindowListHUDView: NSVisualEffectView, SwitcherHUDContent {
    private let items: [WindowItem]
    private var selectedIndex: Int
    private let showWindowDetails: Bool
    private let panelWidth: CGFloat
    private let maxPanelHeight: CGFloat
    private let onHover: (Int) -> Void
    private let onClick: (Int) -> Void

    private var rowViews: [WindowRowView] = []
    private let scrollView = NSScrollView()
    private let docView = FlippedView()

    private let outerPaddingX: CGFloat = 10
    private let topPadding: CGFloat = 10
    private let rowHeight: CGFloat = 42
    private let rowSpacing: CGFloat = 2
    private let footerHeight: CGFloat = 28

    init(
        items: [WindowItem],
        selectedIndex: Int,
        showWindowDetails: Bool,
        width: CGFloat,
        maxHeight: CGFloat,
        onHover: @escaping (Int) -> Void,
        onClick: @escaping (Int) -> Void
    ) {
        self.items = items
        self.selectedIndex = selectedIndex
        self.showWindowDetails = showWindowDetails
        self.panelWidth = width
        self.maxPanelHeight = maxHeight
        self.onHover = onHover
        self.onClick = onClick
        super.init(frame: .zero)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var contentListHeight: CGFloat {
        let count = CGFloat(max(items.count, 1))
        return count * rowHeight + max(0, count - 1) * rowSpacing
    }

    override var intrinsicContentSize: NSSize {
        let idealHeight = topPadding + contentListHeight + footerHeight + 6
        let height = min(maxPanelHeight, max(90, idealHeight))
        return NSSize(width: panelWidth, height: height)
    }

    private func setup() {
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 18
        layer?.masksToBounds = true
        layer?.borderWidth = 0.75
        layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        let size = intrinsicContentSize
        frame = NSRect(origin: .zero, size: size)

        let listHeight = size.height - topPadding - footerHeight - 6
        let listWidth = size.width - outerPaddingX * 2

        scrollView.frame = NSRect(
            x: outerPaddingX,
            y: footerHeight + 6,
            width: listWidth,
            height: listHeight
        )
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = contentListHeight > listHeight
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay

        docView.frame = NSRect(x: 0, y: 0, width: listWidth, height: contentListHeight)

        for (i, item) in items.enumerated() {
            let y = CGFloat(i) * (rowHeight + rowSpacing)
            let row = WindowRowView(
                frame: NSRect(x: 0, y: y, width: listWidth, height: rowHeight),
                item: item,
                showWindowDetails: showWindowDetails,
                isSelected: i == selectedIndex,
                onHover: { [weak self] in self?.onHover(i) },
                onClick: { [weak self] in self?.onClick(i) }
            )
            docView.addSubview(row)
            rowViews.append(row)
        }

        scrollView.documentView = docView
        addSubview(scrollView)

        let divider = NSView(frame: NSRect(x: 12, y: footerHeight + 2, width: size.width - 24, height: 0.5))
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
        addSubview(divider)

        let hint = showWindowDetails
            ? "Tab / ↑↓ Switch   ·   ⌘W Close Window   ·   ⌘Q Quit App   ·   Esc Cancel"
            : "Tab / ↑↓ Switch   ·   ⌘Q Quit App   ·   ⌘H Hide   ·   Esc Cancel"
        let footer = NSTextField(labelWithString: hint)
        footer.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        footer.textColor = .secondaryLabelColor
        footer.alignment = .center
        footer.frame = NSRect(x: 12, y: 6, width: size.width - 24, height: 16)
        addSubview(footer)

        scrollSelectedIntoView()
    }

    func updateSelection(index: Int) {
        guard index >= 0, index < rowViews.count else { return }
        if selectedIndex >= 0, selectedIndex < rowViews.count {
            rowViews[selectedIndex].setSelected(false)
        }
        selectedIndex = index
        rowViews[selectedIndex].setSelected(true)
        scrollSelectedIntoView()
    }

    func refreshHiddenStates() {
        for (i, item) in items.enumerated() where i < rowViews.count {
            rowViews[i].setDimmed(item.isMinimized || item.app.isHidden)
        }
    }

    private func scrollSelectedIntoView() {
        guard selectedIndex >= 0, selectedIndex < rowViews.count else { return }
        let targetRect = rowViews[selectedIndex].frame
        docView.scrollToVisible(targetRect.insetBy(dx: 0, dy: -4))
    }
}

private final class WindowRowView: NSView {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let appLabel = NSTextField(labelWithString: "")
    private let onHover: () -> Void
    private let onClick: () -> Void
    private var trackingAreaRef: NSTrackingArea?

    init(
        frame: NSRect,
        item: WindowItem,
        showWindowDetails: Bool,
        isSelected: Bool,
        onHover: @escaping () -> Void,
        onClick: @escaping () -> Void
    ) {
        self.onHover = onHover
        self.onClick = onClick
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true

        let iconSize: CGFloat = 26
        let iconX: CGFloat = 10
        let iconY = floor((frame.height - iconSize) / 2)
        iconView.frame = NSRect(x: iconX, y: iconY, width: iconSize, height: iconSize)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.image = item.app.icon ?? NSWorkspace.shared.icon(forFile: "/Applications")
        addSubview(iconView)

        var subtitle = showWindowDetails ? item.appName : ""
        if showWindowDetails && item.windowElement == nil {
            subtitle = subtitle.isEmpty ? "No windows" : "\(subtitle) · No windows"
        } else if item.isMinimized {
            subtitle = subtitle.isEmpty ? "Minimized" : "\(subtitle) · Minimized"
        } else if item.isHidden {
            subtitle = subtitle.isEmpty ? "Hidden" : "\(subtitle) · Hidden"
        }

        appLabel.stringValue = subtitle
        appLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        appLabel.textColor = .secondaryLabelColor
        appLabel.alignment = .right
        appLabel.lineBreakMode = .byTruncatingTail
        appLabel.sizeToFit()

        let rightPad: CGFloat = 12
        let maxAppWidth: CGFloat = 180
        let appWidth = subtitle.isEmpty ? 0 : min(maxAppWidth, ceil(appLabel.frame.width) + 4)
        let labelHeight: CGFloat = 18
        let labelY = floor((frame.height - labelHeight) / 2)
        appLabel.frame = NSRect(
            x: frame.width - rightPad - appWidth,
            y: labelY,
            width: appWidth,
            height: labelHeight
        )
        addSubview(appLabel)

        let titleX = iconX + iconSize + 10
        let rightLimit = subtitle.isEmpty ? (frame.width - rightPad) : (appLabel.frame.minX - 12)
        let titleWidth = max(60, rightLimit - titleX)
        titleLabel.stringValue = showWindowDetails ? item.displayTitle : item.appName
        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.frame = NSRect(x: titleX, y: labelY, width: titleWidth, height: labelHeight)
        addSubview(titleLabel)

        setDimmed(item.isMinimized || item.isHidden)
        setSelected(isSelected)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHover()
    }

    override func mouseMoved(with event: NSEvent) {
        onHover()
    }

    override func mouseDown(with event: NSEvent) {
        onClick()
    }

    func setSelected(_ selected: Bool) {
        if selected {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.15).cgColor
            layer?.borderWidth = 1.0
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.25).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderWidth = 0
            layer?.borderColor = nil
        }
    }

    func setDimmed(_ dimmed: Bool) {
        let alpha: CGFloat = dimmed ? 0.55 : 1.0
        iconView.alphaValue = alpha
        titleLabel.alphaValue = alpha
    }
}
