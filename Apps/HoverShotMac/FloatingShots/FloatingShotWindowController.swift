@preconcurrency import AppKit
import Library

final class FloatingShotWindowController: NSWindowController {
    private enum MenuItemID {
        static let fitToScreen = NSUserInterfaceItemIdentifier("fit-to-screen")
        static let resetSize = NSUserInterfaceItemIdentifier("reset-size")
        static let visibilityEverywhere = NSUserInterfaceItemIdentifier("visibility-everywhere")
        static let visibilityCurrentSpace = NSUserInterfaceItemIdentifier("visibility-current-space")
        static let visibilityCurrentApp = NSUserInterfaceItemIdentifier("visibility-current-app")
        static let ignoreMouseClicks = NSUserInterfaceItemIdentifier("ignore-mouse-clicks")
        static let opacitySubmenu = NSUserInterfaceItemIdentifier("opacity-submenu")
    }

    private typealias Layout = FloatingShotPlacement.Layout

    let shotID: UUID

    var onStateChange: ((UUID, FloatingShotState) -> Void)?
    var onAnnotateRequested: ((UUID) -> Void)?
    var onCopyImageRequested: ((UUID) -> Void)?
    var onExportRequested: ((UUID) -> Void)?
    var onRevealInFinderRequested: ((UUID) -> Void)?
    var onDragFileURLRequested: ((UUID) -> URL?)?

    private let contentView = FloatingShotContentView()
    private var imageSize: NSSize
    private var state: FloatingShotState
    private var lastReportedState: FloatingShotState?
    private var windowObservers: [NSObjectProtocol] = []
    private var localScrollMonitor: Any?

    var floatingState: FloatingShotState {
        var snapshot = state
        if let window {
            snapshot.frame = ShotRect(window.frame)
        }
        return snapshot
    }

    init(shot: Shot, image: NSImage) {
        self.shotID = shot.id
        self.imageSize = image.size
        self.state = shot.floatingState

        let initialFrame = shot.floatingState.frame?.cgRect
            ?? Self.defaultInitialFrame(for: image.size)

        let panel = FloatingShotPanel(
            contentRect: initialFrame,
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = Self.collectionBehavior(for: shot.floatingState.visibilityMode)
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.alphaValue = shot.floatingState.opacity
        panel.ignoresMouseEvents = shot.floatingState.ignoresMouseEvents
        panel.contentMinSize = NSSize(width: 160, height: 220)

        super.init(window: panel)

        panel.onCopyRequested = { [weak self] in
            guard let self else {
                return
            }

            self.onCopyImageRequested?(self.shotID)
        }

        contentView.titleField.stringValue = shot.title
        contentView.imageView.image = image
        contentView.imageView.draggingPasteboardWriterProvider = { [weak self] in
            guard let url = self?.onDragFileURLRequested?(shot.id) else {
                return nil
            }

            return url as NSURL
        }

        panel.contentView = contentView
        configureSizing(for: panel, imageSize: image.size)
        // AppKit can reposition a new panel onto another screen during initialization.
        // Reapply the global capture/saved frame before clamping to the panel's screen.
        panel.setFrame(initialFrame, display: false)
        recoverOffscreenFrame(for: panel)
        lastReportedState = floatingState
        refreshContextMenus()
        installWindowObservers(for: panel)
        installScrollMonitor(for: panel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    func reveal() {
        guard let window else { return }
        // ShotStore owns the frame. AppKit autosaving can restore an older
        // position each time the same window is brought back to the front.
        recoverOffscreenFrame(for: window)
        window.orderFrontRegardless()
    }

    func update(shot: Shot, image: NSImage) {
        let imageSizeChanged = imageSize != image.size
        imageSize = image.size
        contentView.titleField.stringValue = shot.title
        contentView.imageView.image = image
        if imageSizeChanged, let window {
            configureSizing(for: window, imageSize: image.size)
        }
    }

    func setClickThrough(_ isEnabled: Bool, notify: Bool = false) {
        guard state.ignoresMouseEvents != isEnabled else { return }
        state.ignoresMouseEvents = isEnabled
        applyStateToWindow()
        refreshContextMenus()
        if notify {
            persistState()
        } else {
            lastReportedState = floatingState
        }
    }

    private func adjustOpacity(by delta: Double) {
        setOpacity(state.opacity + delta, updatesMenu: false)
    }

    private func persistState() {
        let snapshot = floatingState
        guard snapshot != lastReportedState else { return }
        lastReportedState = snapshot
        onStateChange?(shotID, snapshot)
    }

    private func applyStateToWindow() {
        window?.alphaValue = state.opacity
        window?.ignoresMouseEvents = state.ignoresMouseEvents
        window?.collectionBehavior = Self.collectionBehavior(for: state.visibilityMode)
    }

    private func refreshContextMenus() {
        contentView.menu = makeContextMenu()
        contentView.imageView.menu = makeContextMenu()
    }

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy Image", action: #selector(handleCopyImage), keyEquivalent: "")
        menu.addItem(withTitle: "Export…", action: #selector(handleExport), keyEquivalent: "")
        menu.addItem(withTitle: "Reveal Original in Finder", action: #selector(handleRevealInFinder), keyEquivalent: "")
        menu.addItem(withTitle: "Annotate…", action: #selector(handleAnnotate), keyEquivalent: "")
        menu.addItem(.separator())
        let fitToScreenItem = NSMenuItem(title: "Fit to Screen", action: #selector(handleFitToScreen), keyEquivalent: "")
        fitToScreenItem.identifier = MenuItemID.fitToScreen
        menu.addItem(fitToScreenItem)
        let resetSizeItem = NSMenuItem(title: "Reset Size", action: #selector(handleResetSize), keyEquivalent: "")
        resetSizeItem.identifier = MenuItemID.resetSize
        menu.addItem(resetSizeItem)
        menu.addItem(.separator())
        let opacityItem = NSMenuItem(title: "Opacity", action: nil, keyEquivalent: "")
        opacityItem.identifier = MenuItemID.opacitySubmenu
        opacityItem.submenu = makeOpacitySubmenu()
        menu.addItem(opacityItem)
        let everywhereItem = NSMenuItem(title: "Everywhere", action: #selector(handleSetEverywhere), keyEquivalent: "")
        everywhereItem.identifier = MenuItemID.visibilityEverywhere
        everywhereItem.state = state.visibilityMode == .everywhere ? .on : .off
        menu.addItem(everywhereItem)
        let currentSpaceItem = NSMenuItem(title: "Current Space", action: #selector(handleSetCurrentSpace), keyEquivalent: "")
        currentSpaceItem.identifier = MenuItemID.visibilityCurrentSpace
        currentSpaceItem.state = state.visibilityMode == .currentSpace ? .on : .off
        menu.addItem(currentSpaceItem)
        let currentAppItem = NSMenuItem(title: "Current App", action: #selector(handleSetCurrentApp), keyEquivalent: "")
        currentAppItem.identifier = MenuItemID.visibilityCurrentApp
        currentAppItem.state = state.visibilityMode == .currentApp ? .on : .off
        menu.addItem(currentAppItem)
        menu.addItem(.separator())
        let ignoreClicksItem = NSMenuItem(title: "Ignore Mouse Clicks", action: #selector(handleToggleIgnoreMouseClicks), keyEquivalent: "")
        ignoreClicksItem.identifier = MenuItemID.ignoreMouseClicks
        ignoreClicksItem.state = state.ignoresMouseEvents ? .on : .off
        menu.addItem(ignoreClicksItem)
        menu.items.forEach { $0.target = self }
        return menu
    }

    @objc
    nonisolated private func handleCopyImage() {
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            self.onCopyImageRequested?(self.shotID)
        }
    }

    @objc
    nonisolated private func handleExport() {
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            self.onExportRequested?(self.shotID)
        }
    }

    @objc
    nonisolated private func handleRevealInFinder() {
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            self.onRevealInFinderRequested?(self.shotID)
        }
    }

    @objc
    nonisolated private func handleAnnotate() {
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            self.onAnnotateRequested?(self.shotID)
        }
    }

    @objc
    nonisolated private func handleSetEverywhere() {
        Task { @MainActor [weak self] in
            self?.setVisibilityMode(.everywhere)
        }
    }

    @objc
    nonisolated private func handleSetCurrentSpace() {
        Task { @MainActor [weak self] in
            self?.setVisibilityMode(.currentSpace)
        }
    }

    @objc
    nonisolated private func handleSetCurrentApp() {
        Task { @MainActor [weak self] in
            self?.setVisibilityMode(.currentApp)
        }
    }

    @objc
    nonisolated private func handleToggleIgnoreMouseClicks() {
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            self.setClickThrough(!self.state.ignoresMouseEvents, notify: true)
        }
    }

    @objc
    nonisolated private func handleSetOpacity(_ sender: NSMenuItem) {
        let opacity = Double(sender.tag) / 100
        Task { @MainActor [weak self] in
            self?.setOpacity(opacity)
        }
    }

    @objc
    nonisolated private func handleFitToScreen() {
        Task { @MainActor [weak self] in
            self?.fitWindowToVisibleScreen()
        }
    }

    @objc
    nonisolated private func handleResetSize() {
        Task { @MainActor [weak self] in
            self?.resetWindowToDefaultSize()
        }
    }

    private func setVisibilityMode(_ mode: ShotVisibilityMode) {
        state.visibilityMode = mode
        applyStateToWindow()
        persistState()
        refreshContextMenus()
    }

    private func setOpacity(_ opacity: Double, updatesMenu: Bool = true) {
        let value = min(max(opacity, 0.25), 1.0)
        guard value != state.opacity else { return }
        state.opacity = value
        window?.alphaValue = value
        persistState()
        if updatesMenu {
            refreshContextMenus()
        }
    }

    private func makeOpacitySubmenu() -> NSMenu {
        let submenu = NSMenu(title: "Opacity")
        submenu.identifier = MenuItemID.opacitySubmenu

        [100, 90, 75, 60, 45, 30].forEach { percent in
            let item = NSMenuItem(
                title: "\(percent)%",
                action: #selector(handleSetOpacity(_:)),
                keyEquivalent: ""
            )
            item.tag = percent
            item.target = self
            item.state = Int((state.opacity * 100).rounded()) == percent ? .on : .off
            submenu.addItem(item)
        }

        return submenu
    }

    private func installWindowObservers(for window: NSWindow) {
        let center = NotificationCenter.default

        let moveObserver = center.addObserver(
            forName: NSWindow.didMoveNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.persistState()
            }
        }

        let resizeObserver = center.addObserver(
            forName: NSWindow.didEndLiveResizeNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.persistState()
            }
        }

        let screenParametersObserver = center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let window = self.window else {
                    return
                }

                self.recoverOffscreenFrame(for: window)
                self.persistState()
            }
        }

        let closeObserver = center.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else {
                    return
                }

                self.state.isVisible = false
                self.persistState()
                self.invalidate()
            }
        }

        windowObservers = [moveObserver, resizeObserver, screenParametersObserver, closeObserver]
    }

    private func installScrollMonitor(for window: NSWindow) {
        removeScrollMonitor()

        localScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self, weak window] event in
            guard
                let self,
                let window,
                event.window === window,
                window.isVisible,
                window.ignoresMouseEvents == false
            else {
                return event
            }

            self.adjustOpacity(by: event.scrollingDeltaY * -0.01)
            return event
        }
    }

    func invalidate() {
        removeScrollMonitor()
        removeWindowObservers()
        onStateChange = nil
    }

    private func removeScrollMonitor() {
        guard let localScrollMonitor else {
            return
        }

        NSEvent.removeMonitor(localScrollMonitor)
        self.localScrollMonitor = nil
    }

    private func removeWindowObservers() {
        let center = NotificationCenter.default
        windowObservers.forEach(center.removeObserver)
        windowObservers.removeAll()
    }

    private static func collectionBehavior(for mode: ShotVisibilityMode) -> NSWindow.CollectionBehavior {
        switch mode {
        case .everywhere:
            return [.canJoinAllSpaces, .fullScreenAuxiliary]
        case .currentSpace:
            return [.fullScreenAuxiliary]
        case .currentApp:
            return [.moveToActiveSpace, .fullScreenAuxiliary]
        }
    }

    private static func defaultInitialFrame(for imageSize: NSSize) -> CGRect {
        let placementScreen = preferredPlacementScreen()
        let visibleFrame = placementScreen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? CGRect(x: 160, y: 160, width: 1440, height: 900)
        return FloatingShotPlacement.defaultInitialFrame(for: imageSize, visibleFrame: visibleFrame)
    }

    private static func fittedImageSize(
        _ imageSize: NSSize,
        maxSize: NSSize
    ) -> NSSize {
        FloatingShotPlacement.fittedImageSize(imageSize, maxSize: maxSize)
    }

    private static func preferredPlacementScreen() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.visibleFrame.contains(mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private func configureSizing(for window: NSWindow, imageSize: NSSize) {
        let safeImageSize = NSSize(
            width: max(imageSize.width, 1),
            height: max(imageSize.height, 1)
        )

        window.contentAspectRatio = safeImageSize
        window.contentResizeIncrements = NSSize(width: 1, height: 1)
        window.contentMinSize = NSSize(
            width: 96,
            height: 120
        )
    }

    private func fitWindowToVisibleScreen() {
        guard let window else {
            return
        }

        let targetFrame = Self.fitToScreenFrame(
            for: imageSize,
            anchoredAt: window.frame,
            on: Self.screenForPlacement(of: window.frame)
        )
        window.setFrame(targetFrame, display: true, animate: true)
        persistState()
    }

    private func resetWindowToDefaultSize() {
        guard let window else {
            return
        }

        let targetFrame = Self.defaultInitialFrame(for: imageSize)
        window.setFrame(targetFrame, display: true, animate: true)
        persistState()
    }

    private func recoverOffscreenFrame(for window: NSWindow) {
        // Respect a user's position near an edge or across two displays.
        // Recover a disconnected display only when the window is effectively out of reach.
        let frame = window.frame
        guard !NSScreen.screens.contains(where: { screen in
            let visiblePortion = frame.intersection(screen.visibleFrame)
            return visiblePortion.width >= min(48, frame.width)
                && visiblePortion.height >= min(48, frame.height)
        }) else { return }

        let fittedFrame = Self.fittedFrame(
            from: frame,
            on: Self.screenForPlacement(of: frame)
        )
        guard frame.integral != fittedFrame.integral else {
            return
        }

        window.setFrame(fittedFrame, display: true)
    }

    private static func screenForPlacement(of frame: CGRect) -> NSScreen? {
        // NSWindow.screen can lag behind the window's position during a move.
        let overlap = NSScreen.screens.compactMap { screen -> (NSScreen, CGFloat)? in
            let intersection = screen.visibleFrame.intersection(frame)
            guard !intersection.isEmpty else { return nil }
            return (screen, intersection.width * intersection.height)
        }
        return overlap.max { $0.1 < $1.1 }?.0 ?? preferredPlacementScreen()
    }

    private static func fittedFrame(
        from currentFrame: CGRect,
        on screen: NSScreen?
    ) -> CGRect {
        let visibleFrame = screen?.visibleFrame
            ?? preferredPlacementScreen()?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? CGRect(x: 160, y: 160, width: 1440, height: 900)

        let maxContentWidth = max(visibleFrame.width - Layout.horizontalChrome - (Layout.outerMargin * 2), Layout.minimumImageWidth)
        let maxContentHeight = max(visibleFrame.height - Layout.verticalChrome - (Layout.outerMargin * 2), Layout.minimumImageHeight)

        let availableSize = NSSize(width: maxContentWidth, height: maxContentHeight)
        let currentContentSize = NSSize(
            width: max(currentFrame.width - Layout.horizontalChrome, 1),
            height: max(currentFrame.height - Layout.verticalChrome, 1)
        )

        let clampedContentSize = fittedImageSize(currentContentSize, maxSize: availableSize)
        let clampedWindowSize = NSSize(
            width: clampedContentSize.width + Layout.horizontalChrome,
            height: clampedContentSize.height + Layout.verticalChrome
        )

        let desiredOrigin = CGPoint(
            x: min(
                max(currentFrame.minX, visibleFrame.minX + 16),
                max(visibleFrame.maxX - clampedWindowSize.width - 16, visibleFrame.minX + 16)
            ),
            y: min(
                max(currentFrame.minY, visibleFrame.minY + 16),
                max(visibleFrame.maxY - clampedWindowSize.height - 16, visibleFrame.minY + 16)
            )
        )

        let normalizedOrigin = CGPoint(
            x: desiredOrigin.x.isFinite ? desiredOrigin.x : visibleFrame.minX + Layout.outerMargin,
            y: desiredOrigin.y.isFinite ? desiredOrigin.y : max(visibleFrame.maxY - clampedWindowSize.height - Layout.outerMargin, visibleFrame.minY + 16)
        )

        return CGRect(origin: normalizedOrigin, size: clampedWindowSize).integral
    }

    private static func fitToScreenFrame(
        for imageSize: NSSize,
        anchoredAt currentFrame: CGRect,
        on screen: NSScreen?
    ) -> CGRect {
        let visibleFrame = screen?.visibleFrame
            ?? preferredPlacementScreen()?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? CGRect(x: 160, y: 160, width: 1440, height: 900)

        let maxContentWidth = max(visibleFrame.width - Layout.horizontalChrome - (Layout.outerMargin * 2), Layout.minimumImageWidth)
        let maxContentHeight = max(visibleFrame.height - Layout.verticalChrome - (Layout.outerMargin * 2), Layout.minimumImageHeight)

        let fittedContentSize = fittedImageSize(
            imageSize,
            maxSize: NSSize(width: maxContentWidth, height: maxContentHeight)
        )
        let targetSize = NSSize(
            width: fittedContentSize.width + Layout.horizontalChrome,
            height: fittedContentSize.height + Layout.verticalChrome
        )

        let centeredOrigin = CGPoint(
            x: min(
                max(currentFrame.midX - (targetSize.width / 2), visibleFrame.minX + 16),
                max(visibleFrame.maxX - targetSize.width - 16, visibleFrame.minX + 16)
            ),
            y: min(
                max(currentFrame.midY - (targetSize.height / 2), visibleFrame.minY + 16),
                max(visibleFrame.maxY - targetSize.height - 16, visibleFrame.minY + 16)
            )
        )

        return CGRect(origin: centeredOrigin, size: targetSize).integral
    }
}
