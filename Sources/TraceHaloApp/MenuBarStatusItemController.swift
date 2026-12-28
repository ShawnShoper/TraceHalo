import AppKit
import Observation
import os
import SwiftUI
import TraceHaloCore

enum MainWindowActivationSource: String {
    case dock
    case menuBar
    case activation
}

@MainActor
final class MenuBarStatusItemController: NSObject, NSPopoverDelegate {
    private static let windowLogger = Logger(
        subsystem: TraceHaloBundleIdentifiers.application,
        category: "MainWindow"
    )
    private static let signposter = OSSignposter(
        subsystem: TraceHaloBundleIdentifiers.application,
        category: "MenuBarPopover"
    )

    private let model: AppModel
    private let navigationRouter: AppNavigationRouter
    private let mainWindowActivationPolicy: NSApplication.ActivationPolicy
    private let activateMainApplication: @MainActor () -> Void
    private let popover = NSPopover()
    private let popoverLayoutState = MenuBarPopoverLayoutState(
        maximumColumnHeight: MenuBarPopoverSizingPolicy.maximumColumnHeight
    )

    private var statusItem: NSStatusItem?
    private weak var popoverAnchorOverride: NSButton?
    private var statusHostingView: PassthroughHostingView?
    private var popoverHostingView: MenuBarPopoverHostingView?
    private var openMainWindowAction: (() -> Void)?
    private var hasPendingMainWindowActivation = false
    private weak var registeredMainWindow: NSWindow?
    private weak var closedMainWindow: NSWindow?
    private var mainWindowPresentationGeneration = 0
    private var isMainWindowPresentationPending = false
    private var isStarted = false
    private var observationGeneration = 0
    private var popoverPresentation = MenuBarPopoverPresentation()
    private var popoverColumnHeight = MenuBarPopoverSizingPolicy.layout(
        availableHeight: NSScreen.main?.visibleFrame.height
    ).columnHeight
    private var pendingPresentationMeasurement: PendingPopoverPresentationMeasurement?
    private var completedPresentationCount = 0
    private var totalPopoverContentSizeChangeCount = 0
    private var presentationSizeChangeStartCount = 0
    private var lastOpeningLatencyMilliseconds: Double?
    private var lastOpeningContentSizeChangeCount: Int?
    private var lastOpeningWasCold: Bool?
    private var languagePreferenceObserver: NSObjectProtocol?
    private var systemLocaleObserver: NSObjectProtocol?
    private var accessibilityDisplayObserver: NSObjectProtocol?
    private var systemAppearanceObservation: NSKeyValueObservation?

    init(
        model: AppModel,
        navigationRouter: AppNavigationRouter,
        popoverAnchorOverride: NSButton? = nil,
        mainWindowActivationPolicy: NSApplication.ActivationPolicy = .accessory,
        activateMainApplication: @escaping @MainActor () -> Void = {
            MenuBarStatusItemController.activateMainApplicationUsingWorkspace()
        }
    ) {
        self.model = model
        self.navigationRouter = navigationRouter
        self.mainWindowActivationPolicy = mainWindowActivationPolicy
        self.activateMainApplication = activateMainApplication
        self.popoverAnchorOverride = popoverAnchorOverride
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(mainWindowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(mainWindowDidBecomeKey(_:)),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        if popoverAnchorOverride == nil {
            installStatusItem()
            guard statusItem != nil else {
                isStarted = false
                return
            }
        }
        installPopover()
        synchronizeFromModel()
        observeLanguagePreference()
        observeSystemAppearance()
        observeAccessibilityDisplayOptions()
        observePresentationPreferences()
    }

    func stop() {
        cancelMainWindowPresentation()
        guard isStarted else { return }
        isStarted = false
        observationGeneration += 1
        popover.performClose(nil)
        finishPendingPresentationMeasurement(didShow: false)
        releasePopoverContent()
        popoverPresentation = MenuBarPopoverPresentation()
        statusHostingView?.removeFromSuperview()
        statusHostingView = nil
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
        }
        statusItem = nil
        stopObservingLanguagePreference()
        stopObservingSystemAppearance()
        stopObservingAccessibilityDisplayOptions()
    }

    func setOpenMainWindowAction(_ action: @escaping () -> Void) {
        openMainWindowAction = action
        if hasPendingMainWindowActivation {
            hasPendingMainWindowActivation = false
            activateMainWindowPreservingDestination()
        }
    }

    func registerMainWindow(_ window: NSWindow) {
        registeredMainWindow = window
        closedMainWindow = nil
        if isMainWindowPresentationPending {
            scheduleMainWindowPresentation()
        }
    }

    private func isMainWindow(_ window: NSWindow) -> Bool {
        window === registeredMainWindow
            || (registeredMainWindow == nil && window.identifier == TraceHaloWindowIdentity.main)
    }

    @objc
    private func mainWindowDidBecomeKey(_ notification: Notification) {
        // AppKit can also reopen the scene directly from the Window menu.
        guard let window = notification.object as? NSWindow, isMainWindow(window) else { return }
        navigationRouter.isMainWindowPresented = true
    }

    @objc
    private func mainWindowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, isMainWindow(window) else { return }
        closedMainWindow = window
        registeredMainWindow = nil
        navigationRouter.isMainWindowPresented = false
        cancelMainWindowPresentation()
    }

    private func cancelMainWindowPresentation() {
        mainWindowPresentationGeneration += 1
        hasPendingMainWindowActivation = false
        isMainWindowPresentationPending = false
    }

    /// Ensures Command-Q cannot leave TraceHalo running without any way back
    /// into the app. Entering menu-bar mode is refused if AppKit cannot create
    /// the status item.
    func prepareForMenuBarMode() -> Bool {
        if !isStarted {
            start()
        }
        guard let statusItem else { return false }
        cancelMainWindowPresentation()
        if !model.showMenuBarSummary {
            model.showMenuBarSummary = true
        }
        synchronizeFromModel()
        statusItem.isVisible = true
        return statusItem.isVisible
    }

    private func installStatusItem() {
        let initialWidth = MenuBarStatusLayout.estimatedStatusItemWidth(
            for: model.presentableStatusConfiguration
        )
        let item = NSStatusBar.system.statusItem(withLength: initialWidth)
        guard let button = item.button else {
            NSStatusBar.system.removeStatusItem(item)
            return
        }

        statusItem = item
        button.title = ""
        button.image = nil
        button.imagePosition = .noImage
        button.target = self
        button.action = #selector(togglePopover(_:))
        button.sendAction(on: MenuBarStatusInteractionPolicy.actionEventMask)
        refreshLocalizedStatusButtonText()
        TraceHaloFocusAppearance.configureStatusButton(button)

        let hostedContent = MenuBarStatusHostingRoot(
            model: model,
            presentation: popoverPresentation,
            onContentSizeChange: { [weak self] size in
                self?.applyStatusContentSize(size)
            }
        )
        let hostingView = PassthroughHostingView(rootView: AnyView(hostedContent))
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        hostingView.setContentHuggingPriority(.required, for: .horizontal)
        hostingView.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.addSubview(hostingView)

        let inset = MenuBarStatusLayout.statusItemHorizontalInset
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: inset),
            hostingView.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -inset),
            hostingView.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            hostingView.heightAnchor.constraint(equalToConstant: 22)
        ])
        statusHostingView = hostingView
    }

    private func observeLanguagePreference() {
        guard languagePreferenceObserver == nil,
              systemLocaleObserver == nil else { return }
        languagePreferenceObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshLanguagePresentation()
            }
        }
        systemLocaleObserver = NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshLanguagePresentation()
            }
        }
    }

    private func stopObservingLanguagePreference() {
        if let languagePreferenceObserver {
            NotificationCenter.default.removeObserver(languagePreferenceObserver)
            self.languagePreferenceObserver = nil
        }
        if let systemLocaleObserver {
            NotificationCenter.default.removeObserver(systemLocaleObserver)
            self.systemLocaleObserver = nil
        }
    }

    private func observeSystemAppearance() {
        guard systemAppearanceObservation == nil else { return }
        systemAppearanceObservation = NSApp.observe(
            \.effectiveAppearance,
            options: [.new]
        ) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.synchronizePopoverAppearance()
            }
        }
    }

    private func stopObservingSystemAppearance() {
        systemAppearanceObservation?.invalidate()
        systemAppearanceObservation = nil
    }

    private func observeAccessibilityDisplayOptions() {
        guard accessibilityDisplayObserver == nil else { return }
        accessibilityDisplayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.synchronizePopoverAppearance()
            }
        }
    }

    private func stopObservingAccessibilityDisplayOptions() {
        guard let accessibilityDisplayObserver else { return }
        NSWorkspace.shared.notificationCenter.removeObserver(accessibilityDisplayObserver)
        self.accessibilityDisplayObserver = nil
    }

    private func refreshLocalizedStatusButtonText() {
        guard let button = statusItem?.button else { return }
        let localizedText = MenuBarStatusItemLocalizedText.resolve(
            locale: AppLocalization.currentLocale
        )
        button.toolTip = localizedText.toolTip
        button.setAccessibilityLabel(localizedText.accessibilityLabel)
    }

    private func refreshLanguagePresentation() {
        refreshLocalizedStatusButtonText()
        synchronizePopoverAppearance()
        statusHostingView?.needsLayout = true
        statusItem?.button?.needsLayout = true
        // Localized default labels can have different intrinsic widths. Reuse
        // the same measurement path as a configuration change so the real
        // NSStatusItem, not only the settings preview, updates immediately.
        synchronizeFromModel()
    }

    private func installPopover() {
        popover.behavior = .transient
        // The system animation magnifies first-frame layout work and makes a
        // status item feel delayed even when the content is ready.
        popover.animates = false
        popover.delegate = self
        synchronizePopoverAppearance()
        let initialLayout = MenuBarPopoverSizingPolicy.layout(
            availableHeight: NSScreen.main?.visibleFrame.height
        )
        popoverColumnHeight = initialLayout.columnHeight
        applyPopoverContentSize(initialLayout.contentSize)
    }

    private func synchronizeFromModel() {
        synchronizePopoverOpacity()
        guard let statusItem else { return }
        statusItem.isVisible = model.showMenuBarSummary
        if !model.showMenuBarSummary,
           popover.isShown || popoverPresentation.isPresented {
            closePopover()
        }

        let fallbackWidth = MenuBarStatusLayout.estimatedStatusItemWidth(
            for: model.presentableStatusConfiguration
        )
        applyStatusItemWidth(fallbackWidth)

        DispatchQueue.main.async { [weak self] in
            self?.measureAndApplyStatusWidth()
        }
    }

    private func observePresentationPreferences() {
        guard isStarted else { return }
        let generation = observationGeneration
        withObservationTracking {
            _ = model.monitorConfiguration
            _ = model.showMenuBarSummary
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.isStarted,
                      self.observationGeneration == generation else { return }
                self.synchronizeFromModel()
                self.observePresentationPreferences()
            }
        }
    }

    private func measureAndApplyStatusWidth() {
        guard let statusHostingView else { return }
        statusHostingView.invalidateIntrinsicContentSize()
        statusHostingView.layoutSubtreeIfNeeded()
        applyStatusContentSize(statusHostingView.fittingSize)
    }

    private func applyStatusContentSize(_ size: CGSize) {
        guard size.width.isFinite, size.width > 0 else { return }
        let estimatedContentWidth = MenuBarStatusLayout.estimatedContentWidth(
            for: model.presentableStatusConfiguration
        )
        let measuredContentWidth = max(ceil(size.width), ceil(estimatedContentWidth))
        let requiredWidth = max(
            MenuBarStatusLayout.minimumStatusItemWidth,
            measuredContentWidth + MenuBarStatusLayout.statusItemHorizontalInset * 2
        )
        applyStatusItemWidth(requiredWidth)
    }

    private func applyStatusItemWidth(_ width: CGFloat) {
        guard let statusItem else { return }
        let normalizedWidth = max(MenuBarStatusLayout.minimumStatusItemWidth, ceil(width))
        guard abs(statusItem.length - normalizedWidth) > 0.5 else { return }
        statusItem.length = normalizedWidth
        statusItem.button?.needsLayout = true
    }

    @discardableResult
    private func applyPopoverContentSize(_ size: CGSize) -> Bool {
        guard size.width.isFinite, size.height.isFinite else { return false }
        let normalized = CGSize(
            width: MenuBarPopoverSizingPolicy.normalizedContentWidth(
                preferredWidth: size.width
            ),
            height: ceil(size.height)
        )
        guard MenuBarPopoverSizingPolicy.needsUpdate(
            current: popover.contentSize,
            target: normalized
        ) else { return false }
        popover.contentSize = normalized
        totalPopoverContentSizeChangeCount += 1
        Self.signposter.emitEvent(
            "MenuBarPopoverContentSizeChanged",
            "count: \(self.totalPopoverContentSizeChangeCount, privacy: .public), width: \(normalized.width, privacy: .public), height: \(normalized.height, privacy: .public)"
        )
        return true
    }

    @objc
    private func togglePopover(_ sender: Any?) {
        if popover.isShown || popoverPresentation.isPresented {
            closePopover(sender)
        } else {
            showPopover()
        }
    }

    /// Presents the popover without exposing AppKit implementation details to
    /// integration tests. Repeated calls while visible are idempotent.
    @discardableResult
    func showPopover() -> Bool {
        guard isStarted, let button = popoverAnchorButton else { return false }
        // Apply before `show` so a warm cached hosting tree cannot draw one
        // frame using the popover's default Vibrant Light appearance.
        synchronizePopoverAppearance()
        if popover.isShown {
            if !popoverPresentation.isPresented {
                popoverPresentation.present()
            }
            popoverHostingView?.activatePreferredContentSizeMeasurements(
                for: popoverPresentation.presentationID
            )
            return true
        }
        if popoverPresentation.isPresented {
            finishPopoverDismissal()
        }

        beginPresentationMeasurement()
        let layout = updatePopoverLayout(for: button.window?.screen)
        guard popoverPresentation.present() else {
            finishPendingPresentationMeasurement(didShow: popover.isShown)
            return popover.isShown
        }
        presentationSizeChangeStartCount = totalPopoverContentSizeChangeCount
        mountPopoverContentIfNeeded(contentSize: layout.contentSize)
        synchronizePopoverAppearance()
        popoverHostingView?.activatePreferredContentSizeMeasurements(
            for: popoverPresentation.presentationID
        )
        // The first mount may change AppKit's provisional size. Applying the
        // policy here is harmless on warm opens and keeps one size authority.
        applyPopoverContentSize(layout.contentSize)

        button.highlight(true)
        popover.show(
            relativeTo: button.bounds,
            of: button,
            preferredEdge: .minY
        )

        guard popover.isShown else {
            finishPendingPresentationMeasurement(didShow: false)
            finishPopoverDismissal()
            return false
        }
        // The popover's backing window does not exist until after `show`.
        // Reapply here so it receives the same resolved appearance before
        // AppKit makes the panel key.
        synchronizePopoverAppearance()
        popover.contentViewController?.view.window?.makeKey()
        popoverHostingView?.requestPreferredContentSizeMeasurement()
        return true
    }

    @discardableResult
    private func updatePopoverLayout(for screen: NSScreen?) -> MenuBarPopoverLayout {
        let availableHeight = screen?.visibleFrame.height
            ?? NSScreen.main?.visibleFrame.height
        let layout = MenuBarPopoverSizingPolicy.layout(availableHeight: availableHeight)
        if MenuBarPopoverSizingPolicy.needsUpdate(
            current: popoverColumnHeight,
            target: layout.columnHeight
        ) {
            popoverColumnHeight = layout.columnHeight
            popoverLayoutState.maximumColumnHeight = layout.columnHeight
        }
        return layout
    }

    private func mountPopoverContentIfNeeded(contentSize: CGSize) {
        // Once mounted, AppKit owns the hosting view's frame inside the
        // popover chrome. Replacing the entire frame on a warm open resets the
        // system-provided origin to zero, which shifts the dashboard underneath
        // the popover border and clips both horizontal edges. Content size and
        // the autoresizing mask below remain the single source of truth for
        // subsequent collapsed/expanded size changes.
        guard popoverHostingView == nil else { return }
        let root = MenuBarPopoverHostingRoot(
            model: model,
            navigationRouter: navigationRouter,
            presentation: popoverPresentation,
            layoutState: popoverLayoutState,
            openMainWindowAction: { [weak self] in
                self?.showMainWindow()
            },
            quitApplicationAction: {
                NSApplication.shared.terminate(nil)
            }
        )
        let hostingView = MenuBarPopoverHostingView(rootView: AnyView(root))
        hostingView.frame = CGRect(origin: .zero, size: contentSize)
        hostingView.autoresizingMask = [.width, .height]
        hostingView.onPreferredContentSizeChange = { [weak self] size, presentationID in
            self?.applyPopoverPreferredContentSize(
                size,
                presentationID: presentationID
            )
        }
        let viewController = NSViewController()
        viewController.view = hostingView
        popoverHostingView = hostingView
        popover.contentViewController = viewController
        synchronizePopoverAppearance()
    }

    private func synchronizePopoverAppearance() {
        let storedValue = UserDefaults.standard.string(
            forKey: TraceHaloAppearanceMode.storageKey
        )
        TraceHaloAppearancePolicy.apply(
            TraceHaloAppearanceMode(storedValue: storedValue),
            to: popover
        )
        synchronizePopoverOpacity()
    }

    private func synchronizePopoverOpacity() {
        MenuBarPopoverOpacityPolicy.apply(
            to: popover.contentViewController?.view.window,
            preferredAlphaValue: model.monitorConfiguration.menuBarPopoverOpacity
        )
    }

    private func releasePopoverContent() {
        popoverHostingView?.deactivatePreferredContentSizeMeasurements()
        popoverHostingView?.onPreferredContentSizeChange = nil
        popoverHostingView = nil
        popover.contentViewController = nil
    }

    private func applyPopoverPreferredContentSize(
        _ preferredSize: CGSize,
        presentationID: UInt64
    ) {
        guard popoverPresentation.isPresented,
              popoverPresentation.presentationID == presentationID
        else { return }
        let normalized = MenuBarPopoverSizingPolicy.contentSize(
            preferredWidth: preferredSize.width,
            columnHeight: popoverColumnHeight
        )
        applyPopoverContentSize(normalized)
    }

    private func beginPresentationMeasurement() {
        finishPendingPresentationMeasurement(didShow: false)
        let isCold = completedPresentationCount == 0
        let phase = isCold ? "cold" : "warm"
        let intervalState = Self.signposter.beginInterval(
            "MenuBarPopoverOpen",
            "phase: \(phase, privacy: .public)"
        )
        pendingPresentationMeasurement = PendingPopoverPresentationMeasurement(
            intervalState: intervalState,
            startedAt: ProcessInfo.processInfo.systemUptime,
            contentSizeChangeCountAtStart: totalPopoverContentSizeChangeCount,
            wasCold: isCold
        )
    }

    private func finishPendingPresentationMeasurement(didShow: Bool) {
        guard let measurement = pendingPresentationMeasurement else { return }
        pendingPresentationMeasurement = nil
        let latencyMilliseconds = max(
            0,
            (ProcessInfo.processInfo.systemUptime - measurement.startedAt) * 1_000
        )
        let sizeChangeCount = totalPopoverContentSizeChangeCount
            - measurement.contentSizeChangeCountAtStart
        Self.signposter.endInterval(
            "MenuBarPopoverOpen",
            measurement.intervalState,
            "shown: \(didShow, privacy: .public), cold: \(measurement.wasCold, privacy: .public), latency_ms: \(latencyMilliseconds, privacy: .public), size_changes: \(sizeChangeCount, privacy: .public)"
        )
        guard didShow else { return }
        completedPresentationCount += 1
        lastOpeningLatencyMilliseconds = latencyMilliseconds
        lastOpeningContentSizeChangeCount = sizeChangeCount
        lastOpeningWasCold = measurement.wasCold
    }

    func showMainWindow(source: MainWindowActivationSource = .menuBar) {
        presentMainWindow(navigatingTo: .dashboard, source: source)
    }

    func activateMainWindowPreservingDestination() {
        presentMainWindow(navigatingTo: nil, source: .activation)
    }

    private func presentMainWindow(
        navigatingTo destination: AppDestination?,
        source: MainWindowActivationSource
    ) {
        Self.windowLogger.notice("Main window requested: source=\(source.rawValue, privacy: .public)")
        closePopover()
        let application = NSApplication.shared
        if application.activationPolicy() != mainWindowActivationPolicy {
            application.setActivationPolicy(mainWindowActivationPolicy)
        }
        application.unhide(nil)
        if let destination {
            navigationRouter.navigate(to: destination)
        }
        mainWindowPresentationGeneration += 1
        isMainWindowPresentationPending = true
        // SwiftUI owns the scene lifecycle. A retained NSWindow can belong to
        // a closed scene, so finding one must never bypass reopening the scene.
        if let openMainWindowAction {
            openMainWindowAction()
        } else if mainWindow == nil {
            // Finder/Dock activation can precede the SwiftUI view bridge.
            // Preserve the request rather than silently dropping it.
            hasPendingMainWindowActivation = true
        }
        restoreMainWindowIfAvailable()
        // Changing accessory -> regular and creating a SwiftUI scene can both
        // finish after this event. Reassert focus on the next main-loop turn;
        // registration also completes requests whose scene takes longer.
        scheduleMainWindowPresentation()
        if source == .menuBar {
            // A status popover can be interactive while another app remains
            // active. Launch Services performs the cooperative activation
            // handoff; activate() alone can leave the restored window inactive.
            // Its reopen event takes the Dock path, so this cannot recurse.
            activateMainApplication()
        }
    }

    private static func activateMainApplicationUsingWorkspace() {
        let bundle = Bundle.main
        // In-memory XCTest/CLI hosts have no application to reopen.
        guard bundle.bundleURL.pathExtension == "app",
              bundle.bundleIdentifier == TraceHaloBundleIdentifiers.application else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        configuration.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: bundle.bundleURL, configuration: configuration) { _, error in
            guard let error else { return }
            Task { @MainActor in
                Self.windowLogger.error("Main application activation failed: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func scheduleMainWindowPresentation() {
        let generation = mainWindowPresentationGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.mainWindowPresentationGeneration == generation else { return }
            self.restoreMainWindowIfAvailable()
        }
    }

    private func restoreMainWindowIfAvailable() {
        guard let window = mainWindow else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        if !window.collectionBehavior.contains(.canJoinAllSpaces) {
            window.collectionBehavior.insert(.moveToActiveSpace)
        }
        if let recoveredFrame = MainWindowRecoveryPolicy.recoveredFrame(
            for: window.frame,
            visibleFrames: NSScreen.screens.map(\.visibleFrame),
            preferredVisibleFrame: NSScreen.main?.visibleFrame
        ) {
            window.setFrameOrigin(recoveredFrame.origin)
        }
        NSApplication.shared.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        isMainWindowPresentationPending = !window.isVisible
        if window.isVisible {
            navigationRouter.isMainWindowPresented = true
        }
        Self.windowLogger.notice(
            "Main window restored: visible=\(window.isVisible), minimized=\(window.isMiniaturized), key=\(window.isKeyWindow), activeSpace=\(window.isOnActiveSpace)"
        )
    }

    private var mainWindow: NSWindow? {
        if let window = registeredMainWindow, window !== closedMainWindow {
            return window
        }
        return NSApplication.shared.windows.first {
            $0.identifier == TraceHaloWindowIdentity.main
                && ($0 !== closedMainWindow || $0.isVisible || $0.isMiniaturized)
        }
    }

    func closePopover() {
        closePopover(nil)
    }

    private func closePopover(_ sender: Any?) {
        popoverHostingView?.deactivatePreferredContentSizeMeasurements()
        if popover.isShown {
            popover.performClose(sender)
        } else {
            finishPopoverDismissal()
        }
    }

    private func finishPopoverDismissal() {
        popoverHostingView?.deactivatePreferredContentSizeMeasurements()
        finishPendingPresentationMeasurement(didShow: false)
        popoverPresentation.dismiss()
        popoverAnchorButton?.highlight(false)
    }

    private var popoverAnchorButton: NSButton? {
        statusItem?.button ?? popoverAnchorOverride
    }

    func popoverDidShow(_ notification: Notification) {
        // NSPopover creates and configures its backing window during
        // presentation. Reassert the product opacity after that lifecycle
        // boundary so cold and warm openings render identically.
        MenuBarPopoverOpacityPolicy.apply(
            to: popover.contentViewController?.view.window,
            preferredAlphaValue: model.monitorConfiguration.menuBarPopoverOpacity
        )
        finishPendingPresentationMeasurement(didShow: true)
    }

    func popoverDidClose(_ notification: Notification) {
        finishPopoverDismissal()
    }

    /// Read-only diagnostics for tests and Instruments correlation. It keeps
    /// AppKit objects private while exposing host reuse and the work performed
    /// during the most recent opening.
    var performanceSnapshot: MenuBarPopoverPerformanceSnapshot {
        MenuBarPopoverPerformanceSnapshot(
            isPresented: popoverPresentation.isPresented,
            isHostingViewMounted: popoverHostingView != nil,
            presentationCount: completedPresentationCount,
            totalContentSizeChangeCount: totalPopoverContentSizeChangeCount,
            currentPresentationContentSizeChangeCount: popoverPresentation.isPresented
                ? totalPopoverContentSizeChangeCount - presentationSizeChangeStartCount
                : nil,
            lastOpeningLatencyMilliseconds: lastOpeningLatencyMilliseconds,
            lastOpeningContentSizeChangeCount: lastOpeningContentSizeChangeCount,
            lastOpeningWasCold: lastOpeningWasCold
        )
    }

    /// Geometry exposed to the in-memory AppKit lifecycle tests. Values are
    /// read directly from the mounted hierarchy so warm-open regressions cannot
    /// be hidden by the dashboard's intrinsic size alone.
    var popoverGeometrySnapshot: MenuBarPopoverGeometrySnapshot? {
        guard let popoverHostingView else { return nil }
        return MenuBarPopoverGeometrySnapshot(
            hostingViewID: ObjectIdentifier(popoverHostingView),
            popoverContentSize: popover.contentSize,
            hostingFrame: popoverHostingView.frame,
            hostingBounds: popoverHostingView.bounds,
            hostingFrameInWindow: popoverHostingView.window.map { _ in
                popoverHostingView.convert(popoverHostingView.bounds, to: nil)
            },
            windowContentLayoutRect: popoverHostingView.window?.contentLayoutRect,
            windowAlphaValue: popoverHostingView.window?.alphaValue
        )
    }
}

struct MenuBarPopoverLayout: Equatable, Sendable {
    let columnHeight: CGFloat
    let contentSize: CGSize
}

enum MenuBarPopoverSizingPolicy {
    static let collapsedContentWidth = MenuBarDashboardLayout.collapsedContentWidth
    static let expandedContentWidth = MenuBarDashboardLayout.expandedContentWidth
    static let minimumColumnHeight = MenuBarDashboardLayout.minimumColumnHeight
    static let maximumColumnHeight = MenuBarDashboardLayout.maximumColumnHeight
    static let screenVerticalReservedSpace: CGFloat = 84
    static let contentVerticalChrome: CGFloat = 20

    static func layout(
        availableHeight: CGFloat?,
        fallbackHeight: CGFloat = 900
    ) -> MenuBarPopoverLayout {
        let safeFallbackHeight = fallbackHeight.isFinite && fallbackHeight > 0
            ? fallbackHeight
            : 900
        let usableHeight = availableHeight.flatMap { height in
            height.isFinite && height > 0 ? height : nil
        } ?? safeFallbackHeight
        let columnHeight = min(
            max(usableHeight - screenVerticalReservedSpace, minimumColumnHeight),
            maximumColumnHeight
        )
        return MenuBarPopoverLayout(
            columnHeight: columnHeight,
            contentSize: CGSize(
                width: collapsedContentWidth,
                height: columnHeight + contentVerticalChrome
            )
        )
    }

    static func contentSize(
        preferredWidth: CGFloat,
        columnHeight: CGFloat
    ) -> CGSize {
        let normalizedWidth = normalizedContentWidth(preferredWidth: preferredWidth)
        let finiteColumnHeight = columnHeight.isFinite
            ? columnHeight
            : minimumColumnHeight
        let normalizedColumnHeight = min(
            max(finiteColumnHeight, minimumColumnHeight),
            maximumColumnHeight
        )
        return CGSize(
            width: normalizedWidth,
            height: normalizedColumnHeight + contentVerticalChrome
        )
    }

    static func normalizedContentWidth(preferredWidth: CGFloat) -> CGFloat {
        guard preferredWidth.isFinite else { return collapsedContentWidth }
        let expansionThreshold = (collapsedContentWidth + expandedContentWidth) / 2
        return preferredWidth < expansionThreshold
            ? collapsedContentWidth
            : expandedContentWidth
    }

    static func needsUpdate(
        current: CGFloat,
        target: CGFloat,
        tolerance: CGFloat = 0.5
    ) -> Bool {
        guard current.isFinite, target.isFinite else { return true }
        return abs(current - target) > tolerance
    }

    static func needsUpdate(
        current: CGSize,
        target: CGSize,
        tolerance: CGFloat = 0.5
    ) -> Bool {
        needsUpdate(current: current.width, target: target.width, tolerance: tolerance)
            || needsUpdate(current: current.height, target: target.height, tolerance: tolerance)
    }
}

enum MenuBarPopoverOpacityPolicy {
    /// The user-selected opacity is constrained by `MonitorConfiguration`.
    /// macOS Reduce Transparency takes precedence so users who requested
    /// stronger contrast still receive a fully opaque panel.
    static let defaultAlphaValue = MonitorConfiguration.defaultMenuBarPopoverOpacity

    static func resolvedAlphaValue(
        preferredAlphaValue: Double,
        reduceTransparency: Bool
    ) -> CGFloat {
        guard !reduceTransparency else { return 1 }
        return CGFloat(
            MonitorConfiguration.normalizedMenuBarPopoverOpacity(
                preferredAlphaValue
            )
        )
    }

    @MainActor
    @discardableResult
    static func apply(
        to window: NSWindow?,
        preferredAlphaValue: Double = defaultAlphaValue,
        reduceTransparency: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    ) -> Bool {
        let targetAlphaValue = resolvedAlphaValue(
            preferredAlphaValue: preferredAlphaValue,
            reduceTransparency: reduceTransparency
        )
        guard let window,
              abs(window.alphaValue - targetAlphaValue) > 0.001 else {
            return false
        }
        window.alphaValue = targetAlphaValue
        return true
    }
}

@MainActor
@Observable
final class MenuBarPopoverPresentation {
    private(set) var isPresented = false
    private(set) var presentationID: UInt64 = 0

    @discardableResult
    func present() -> Bool {
        guard !isPresented else { return false }
        presentationID &+= 1
        isPresented = true
        return true
    }

    @discardableResult
    func dismiss() -> Bool {
        guard isPresented else { return false }
        isPresented = false
        return true
    }

    func configureDashboardTransaction(_ transaction: inout Transaction) {
        transaction.animation = nil
        // Prevent child animations during the transition to the parked host.
        if !isPresented {
            transaction.disablesAnimations = true
        }
    }
}

struct MenuBarPopoverPerformanceSnapshot: Equatable, Sendable {
    let isPresented: Bool
    let isHostingViewMounted: Bool
    let presentationCount: Int
    let totalContentSizeChangeCount: Int
    let currentPresentationContentSizeChangeCount: Int?
    let lastOpeningLatencyMilliseconds: Double?
    let lastOpeningContentSizeChangeCount: Int?
    let lastOpeningWasCold: Bool?
}

struct MenuBarPopoverGeometrySnapshot: Equatable, Sendable {
    let hostingViewID: ObjectIdentifier
    let popoverContentSize: CGSize
    let hostingFrame: CGRect
    let hostingBounds: CGRect
    let hostingFrameInWindow: CGRect?
    let windowContentLayoutRect: CGRect?
    let windowAlphaValue: CGFloat?
}

private struct PendingPopoverPresentationMeasurement {
    let intervalState: OSSignpostIntervalState
    let startedAt: TimeInterval
    let contentSizeChangeCountAtStart: Int
    let wasCold: Bool
}

private final class PassthroughHostingView: NSHostingView<AnyView> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

enum MenuBarStatusInteractionPolicy {
    static let actionEventMask: NSEvent.EventTypeMask = [.leftMouseDown]
}

@MainActor
@Observable
private final class MenuBarPopoverLayoutState {
    var maximumColumnHeight: CGFloat

    init(maximumColumnHeight: CGFloat) {
        self.maximumColumnHeight = maximumColumnHeight
    }
}

private final class MenuBarPopoverHostingView: NSHostingView<AnyView> {
    var onPreferredContentSizeChange: ((CGSize, UInt64) -> Void)?
    private var isMeasurementScheduled = false
    private var lastReportedPreferredSize = CGSize.zero
    private var activePresentationID: UInt64?

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        requestPreferredContentSizeMeasurement()
    }

    func activatePreferredContentSizeMeasurements(for presentationID: UInt64) {
        guard presentationID > 0 else { return }
        if activePresentationID != presentationID {
            activePresentationID = presentationID
            lastReportedPreferredSize = .zero
        }
        requestPreferredContentSizeMeasurement()
    }

    func deactivatePreferredContentSizeMeasurements() {
        activePresentationID = nil
    }

    func requestPreferredContentSizeMeasurement() {
        guard let presentationID = activePresentationID else { return }
        guard !isMeasurementScheduled else { return }
        isMeasurementScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isMeasurementScheduled = false
            guard self.activePresentationID == presentationID else {
                // A measurement requested by an older popover presentation
                // must never resize a newer one. If another presentation is
                // already active, schedule a fresh measurement for that ID.
                self.requestPreferredContentSizeMeasurement()
                return
            }
            let preferredSize = self.fittingSize
            guard preferredSize.width.isFinite,
                  preferredSize.height.isFinite,
                  preferredSize.width > 0,
                  preferredSize.height > 0,
                  MenuBarPopoverSizingPolicy.needsUpdate(
                    current: self.lastReportedPreferredSize,
                    target: preferredSize
                  ) else { return }
            self.lastReportedPreferredSize = preferredSize
            self.onPreferredContentSizeChange?(preferredSize, presentationID)
        }
    }
}

private struct MenuBarStatusContentSizePreferenceKey: PreferenceKey {
    static let defaultValue: CGSize = .zero

    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0, next.height > 0 {
            value = next
        }
    }
}

private struct MenuBarStatusContentSizeReader: View {
    var body: some View {
        GeometryReader { proxy in
            Color.clear.preference(
                key: MenuBarStatusContentSizePreferenceKey.self,
                value: proxy.size
            )
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct MenuBarStatusHostingRoot: View {
    let model: AppModel
    let presentation: MenuBarPopoverPresentation
    let onContentSizeChange: (CGSize) -> Void

    var body: some View {
        MenuBarStatusStrip()
            .environment(model)
            .traceHaloLanguageEnvironment()
            .foregroundStyle(presentation.isPresented ? Color.white : Color.primary)
            .background(MenuBarStatusContentSizeReader())
            .onPreferenceChange(MenuBarStatusContentSizePreferenceKey.self) { size in
                onContentSizeChange(size)
            }
    }
}

/// Keep AppKit's host and its collapsed geometry across presentations. Removing
/// the live subtree also removes its SwiftUI observations and view-bound tasks.
struct MenuBarPopoverContent<Dashboard: View>: View {
    let presentation: MenuBarPopoverPresentation
    let columnHeight: CGFloat
    @ViewBuilder let dashboard: () -> Dashboard

    var body: some View {
        if presentation.isPresented {
            dashboard()
        } else {
            Color.clear
                .frame(
                    width: MenuBarPopoverSizingPolicy.collapsedContentWidth,
                    height: columnHeight + MenuBarPopoverSizingPolicy.contentVerticalChrome
                )
                .accessibilityHidden(true)
        }
    }
}

private struct MenuBarPopoverHostingRoot: View {
    let model: AppModel
    let navigationRouter: AppNavigationRouter
    let presentation: MenuBarPopoverPresentation
    let layoutState: MenuBarPopoverLayoutState
    let openMainWindowAction: () -> Void
    let quitApplicationAction: () -> Void

    var body: some View {
        let columnHeight = layoutState.maximumColumnHeight
        MenuBarPopoverContent(presentation: presentation, columnHeight: columnHeight) {
            MenuBarDashboardView(
                maximumColumnHeightOverride: columnHeight,
                openMainWindowAction: openMainWindowAction,
                quitApplicationAction: quitApplicationAction
            )
            .environment(model)
            .environment(navigationRouter)
            .traceHaloLanguageEnvironment()
        }
        .transaction { transaction in
            presentation.configureDashboardTransaction(&transaction)
        }
        .traceHaloFocusAppearance()
    }
}
