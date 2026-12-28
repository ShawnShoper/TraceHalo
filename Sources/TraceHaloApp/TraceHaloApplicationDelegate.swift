import AppKit
import Darwin

final class TraceHaloSingleInstanceGuard {
    enum Acquisition: Equatable {
        case primary
        case secondary
        case unavailable
    }

    private(set) var acquisition: Acquisition = .unavailable
    private var fileDescriptor: Int32 = -1

    init(lockFileURL: URL = TraceHaloSingleInstanceGuard.defaultLockFileURL()) {
        do {
            try FileManager.default.createDirectory(
                at: lockFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            return
        }

        let descriptor = Darwin.open(
            lockFileURL.path,
            O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else {
            // Permission/path failures do not prove another instance exists.
            // Only a nonblocking exclusive-lock conflict identifies a peer.
            acquisition = errno == EWOULDBLOCK
                ? .secondary
                : .unavailable
            return
        }

        fileDescriptor = descriptor
        acquisition = .primary
    }

    deinit {
        guard fileDescriptor >= 0 else { return }
        Darwin.close(fileDescriptor)
    }

    static func defaultLockFileURL(
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "com.tseai.tracehalo"
    ) -> URL {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return applicationSupport
            .appendingPathComponent("TraceHalo", isDirectory: true)
            .appendingPathComponent("Instances", isDirectory: true)
            .appendingPathComponent("\(bundleIdentifier).lock", isDirectory: false)
    }
}

enum TraceHaloWindowIdentity {
    // SwiftUI uses the scene ID as the NSWindow identifier.
    static let main = NSUserInterfaceItemIdentifier("main")
}

@MainActor
final class TraceHaloApplicationDelegate: NSObject, NSApplicationDelegate {
    private static let activateExistingInstanceNotification = Notification.Name(
        "com.tseai.tracehalo.activate-existing-instance"
    )

    let model: AppModel
    let navigationRouter: AppNavigationRouter
    let menuBarController: MenuBarStatusItemController
    private let preferencesController: PreferencesPersistenceController
    private let singleInstanceGuard: TraceHaloSingleInstanceGuard

    override convenience init() {
        self.init(mainWindowActivationPolicy: .regular)
    }

    init(mainWindowActivationPolicy: NSApplication.ActivationPolicy) {
        singleInstanceGuard = TraceHaloSingleInstanceGuard()
        let configuredModel = AppModel.configured()
        let router = AppNavigationRouter()
        model = configuredModel
        navigationRouter = router
        menuBarController = MenuBarStatusItemController(
            model: configuredModel,
            navigationRouter: router,
            mainWindowActivationPolicy: mainWindowActivationPolicy
        )
        preferencesController = PreferencesPersistenceController(model: configuredModel)
        super.init()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        guard singleInstanceGuard.acquisition != .secondary else {
            Self.requestExistingInstanceActivation()
            (notification.object as? NSApplication)?.terminate(nil)
            return
        }

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleExistingInstanceActivation),
            name: Self.activateExistingInstanceNotification,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard singleInstanceGuard.acquisition != .secondary else { return }
        preferencesController.start()
        model.startMonitoring()
        menuBarController.start()
        DispatchQueue.main.async { [weak self] in
            self?.menuBarController.activateMainWindowPreservingDestination()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        DistributedNotificationCenter.default().removeObserver(
            self,
            name: Self.activateExistingInstanceNotification,
            object: nil
        )
        menuBarController.stop()
        model.stopMonitoring()
        preferencesController.stop(flushPendingChanges: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(
        _: NSApplication,
        hasVisibleWindows _: Bool
    ) -> Bool {
        // A visible window can still be minimized, off-screen, or on another
        // Space. Every Dock reopen must run the same full restoration path.
        menuBarController.showMainWindow(source: .dock)
        return false
    }

    /// `Command-Q` is intentionally a "menu-bar mode" command for TraceHalo.
    /// Monitoring and the status item remain owned by the application delegate.
    func enterMenuBarMode() {
        menuBarController.closePopover()
        guard menuBarController.prepareForMenuBarMode() else { return }
        let application = NSApplication.shared
        guard application.setActivationPolicy(.accessory) else { return }
        // The status item's backing window must stay visible in menu-bar mode.
        for window in application.windows where window.isVisible && window.level == .normal {
            window.orderOut(nil)
        }
        // orderOut does not send NSWindow.willCloseNotification.
        navigationRouter.isMainWindowPresented = false
    }

    func terminateApplication() {
        NSApplication.shared.terminate(nil)
    }

    @objc
    private func handleExistingInstanceActivation() {
        menuBarController.activateMainWindowPreservingDestination()
    }

    private static func requestExistingInstanceActivation() {
        if let bundleIdentifier = Bundle.main.bundleIdentifier {
            NSRunningApplication.runningApplications(
                withBundleIdentifier: bundleIdentifier
            )
            .first { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }?
            .activate(options: [.activateAllWindows])
        }

        DistributedNotificationCenter.default().postNotificationName(
            activateExistingInstanceNotification,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}
