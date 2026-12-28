import AppKit
import XCTest

@MainActor
enum InMemoryHostingRenderer {
    static func settleUI(_ view: NSView, milliseconds: Int = 60) async {
        InMemoryTestApplicationLifecycle.installObserver()
        view.layoutSubtreeIfNeeded()
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(milliseconds))
        view.layoutSubtreeIfNeeded()
        await Task.yield()
    }

    static func bitmapData(for view: NSView, in requestedRect: NSRect? = nil) throws -> Data {
        InMemoryTestApplicationLifecycle.installObserver()
        view.layoutSubtreeIfNeeded()
        let captureRect = requestedRect ?? view.bounds

        XCTAssertFalse(captureRect.isEmpty, "内存截图区域不能为空")
        XCTAssertTrue(
            view.bounds.contains(captureRect),
            "内存截图区域必须位于视图边界内：\(captureRect) / \(view.bounds)"
        )

        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: captureRect))
        view.cacheDisplay(in: captureRect, to: bitmap)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }
}

@MainActor
enum InMemoryTestApplicationLifecycle {
    // Install once and retain the observer for the entire test process, even
    // when only a rendering test is selected.
    private static let observer: InMemoryTestBundleObserver = {
        let observer = InMemoryTestBundleObserver()
        XCTestObservationCenter.shared.addTestObserver(observer)
        _ = NSApplication.shared.setActivationPolicy(.accessory)
        return observer
    }()

    static func installObserver() {
        _ = observer
    }

    static func prepareForTest() -> Bool {
        installObserver()
        let application = NSApplication.shared
        _ = application.setActivationPolicy(.accessory)
        return application.activationPolicy() == .accessory
    }

    static func finishTest() -> Bool {
        let application = NSApplication.shared
        closeWindows(in: application, includingAuxiliaryWindows: false)
        _ = application.setActivationPolicy(.accessory)
        return application.activationPolicy() == .accessory
    }

    fileprivate static func finishBundle() {
        guard let application = NSApp else { return }
        closeWindows(in: application, includingAuxiliaryWindows: true)
        application.hide(nil)
        _ = application.setActivationPolicy(.prohibited)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        print("TRACEHALO_TEST_HOST_CLEANUP prohibited=\(application.activationPolicy() == .prohibited) visible_windows=\(application.windows.filter(\.isVisible).count)")
    }

    private static func closeWindows(in application: NSApplication, includingAuxiliaryWindows: Bool) {
        for window in application.windows where includingAuxiliaryWindows || window.level == .normal {
            if let parent = window.sheetParent {
                parent.endSheet(window)
            }
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
    }
}

private final class InMemoryTestBundleObserver: NSObject, XCTestObservation {
    func testBundleDidFinish(_ testBundle: Bundle) {
        // Finish before returning to XCTest so process exit cannot overtake an
        // asynchronous AppKit cleanup task. No runner termination is requested.
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                InMemoryTestApplicationLifecycle.finishBundle()
            }
        } else {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    InMemoryTestApplicationLifecycle.finishBundle()
                }
            }
        }
    }
}
