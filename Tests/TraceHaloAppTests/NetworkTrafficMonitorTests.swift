import AppKit
import SwiftUI
import TraceHaloCore
import XCTest
import os
@testable import TraceHaloApp

final class NetworkTrafficMonitorTests: XCTestCase {
    private let browser = NetworkRunningApplication(pid: 901, name: "Browser", path: "/Apps/Browser.app", launchDate: nil)
    private let sync = NetworkRunningApplication(pid: 172, name: "Sync", path: "/Apps/Sync.app", launchDate: nil)
    private let idle = NetworkRunningApplication(pid: 467, name: "Idle", path: "/Apps/Idle.app", launchDate: nil)

    private var groups: [NetworkTrafficGroup] {
        let apps: Set<NetworkRunningApplication> = [browser, sync, idle]
        return NetworkTrafficGroup.group([
            .init(id: 901, name: "Browser", applicationPath: "/Apps/Browser.app", download: 13, upload: 2),
            .init(id: 145, name: "Web Helper", applicationPath: "/Apps/Browser.app", download: 2, upload: 6),
            .init(id: 172, name: "Sync", applicationPath: "/Apps/Sync.app", download: 1, upload: 20),
            .init(id: 221, name: "Audio", applicationPath: nil, download: 17, upload: 0),
        ], applications: apps, settled: apps)
    }

    func testGroupingRequiresMatchingBundlePathsAndPreservesBothDirections() throws {
        let browser = try XCTUnwrap(groups.first { $0.name == "Browser" })
        XCTAssertEqual(browser.processes.map(\.id), [145, 901])
        XCTAssertEqual(browser.download, 15)
        XCTAssertEqual(browser.upload, 8)
        XCTAssertEqual(browser.total, 23)
        let paths: [String?] = [nil, nil, "/Apps/A.app", "/Other/A.app"]
        let helpers = NetworkTrafficGroup.group(paths.enumerated().map {
            .init(id: Int32($0.offset + 1), name: "Helper", applicationPath: $0.element, download: 5, upload: 10)
        }, applications: [], settled: [])
        XCTAssertEqual(helpers.count, 4)
        let sort = NetworkTrafficSort()
        XCTAssertEqual(sort.ranked(helpers).map(\.id), sort.ranked(helpers.reversed()).map(\.id))
    }

    func testHeaderTogglesSortingAndAppliesToChildProcesses() throws {
        var sort = NetworkTrafficSort()
        let browser = try XCTUnwrap(groups.first { $0.name == "Browser" })
        XCTAssertEqual(sort.ranked(groups).map(\.name), ["Browser", "Sync", "Audio"])
        sort.select(.total)
        XCTAssertEqual(sort.ranked(groups).map(\.name), ["Audio", "Sync", "Browser"])
        sort.select(.download)
        XCTAssertEqual(sort.ranked(groups).map(\.name), ["Audio", "Browser", "Sync"])
        XCTAssertEqual(sort.sortedProcesses(browser).map(\.id), [901, 145])
        sort.select(.upload)
        XCTAssertEqual(sort.ranked(groups).map(\.name), ["Sync", "Browser", "Audio"])
        XCTAssertEqual(sort.sortedProcesses(browser).map(\.id), [145, 901])
        sort.select(.upload)
        XCTAssertEqual(sort.ranked(groups).map(\.name), ["Audio", "Browser", "Sync"])
        sort.select(.name)
        XCTAssertEqual(sort.ranked(groups).map(\.name), ["Audio", "Browser", "Sync"])
        sort.select(.name)
        XCTAssertEqual(sort.ranked(groups).map(\.name), ["Sync", "Browser", "Audio"])
    }

    func testSearchAcceptsBundleNameProcessAndPIDAndRespectsActiveFilter() {
        let sort = NetworkTrafficSort()
        for query in ["broWSer", "  WEB HELPER ", "145"] {
            XCTAssertEqual(sort.ranked(groups, query: query).map(\.name), ["Browser"])
        }
        XCTAssertTrue(sort.ranked(groups, query: "Idle").isEmpty)
        XCTAssertEqual(sort.ranked(groups, query: "Idle", activeOnly: false).map(\.name), ["Idle"])
        XCTAssertEqual(sort.ranked(groups, query: "   ", activeOnly: false).count, 4)
    }

    func testRegisteringAnAppWithoutTrafficStillMakesItSearchable() throws {
        let apps: Set<NetworkRunningApplication> = [browser, idle]
        let rows = NetworkTrafficGroup.group([], applications: apps, settled: [idle])
        var sort = NetworkTrafficSort()
        XCTAssertEqual(sort.ranked(rows, activeOnly: false).map(\.name), ["Idle", "Browser"])
        sort.select(.total)
        XCTAssertEqual(sort.ranked(rows, activeOnly: false).map(\.name), ["Idle", "Browser"])
        XCTAssertEqual(sort.ranked(rows, query: "901", activeOnly: false).map(\.name), ["Browser"])
        XCTAssertEqual(rows.first { $0.id == idle.path }?.total, 0)
        XCTAssertNil(try XCTUnwrap(rows.first { $0.id == browser.path }).total)
        XCTAssertTrue(sort.ranked(rows).isEmpty)
    }

    func testPIDAssociatesAnAliasWithItsHelpersWithoutMergingAnotherCopy() throws {
        let other = NetworkRunningApplication(pid: 456, name: "Browser", path: "/Other/Browser.app", launchDate: nil)
        let rows = NetworkTrafficGroup.group([
            .init(id: browser.pid, name: "Browser", applicationPath: "/Private/Browser.app", download: 10, upload: 3),
            .init(id: 10, name: "Web Helper", applicationPath: "/Private/Browser.app", download: 6, upload: 1),
            .init(id: 11, name: "Web Helper", applicationPath: "/Other/Browser.app", download: 4, upload: 2),
        ], applications: [browser, other], settled: [browser, other])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first { $0.id == browser.path }?.total, 20)
        XCTAssertEqual(rows.first { $0.id == other.path }?.total, 6)
    }

    func testExitDuringAReadDropsTheOldApplicationAndItsHelperRates() {
        let replaced = NetworkRunningApplication(pid: browser.pid, name: browser.name, path: browser.path,
                                                 launchDate: Date(timeIntervalSince1970: 300))
        let rows: [NetworkProcessRate] = [
            .init(id: browser.pid, name: browser.name, applicationPath: browser.path, download: 10, upload: 3),
            .init(id: 10, name: "Web Helper", applicationPath: browser.path, download: 6, upload: 1),
            .init(id: sync.pid, name: sync.name, applicationPath: sync.path, download: 4, upload: 2),
        ]
        let filtered = NetworkTrafficMonitor.discardExitedRates(rows, before: [browser, sync], current: [replaced, sync])
        XCTAssertEqual(filtered.map(\.id), [sync.pid])
        let projected = NetworkTrafficGroup.group(filtered, applications: [replaced, sync], settled: [sync])
        XCTAssertNil(projected.first { $0.id == replaced.path }?.total)
    }

    func testSessionAddsAppsWithTrafficAndRetainsThemAfterIdleOrMissingSamples() {
        var session = NetworkTrafficSession()
        let initial = NetworkTrafficGroup.sampled([
            .init(id: browser.pid, name: browser.name, applicationPath: browser.path, download: 25, upload: 5),
            .init(id: 145, name: "Web Helper", applicationPath: browser.path, download: 5, upload: 7),
            .init(id: idle.pid, name: idle.name, applicationPath: idle.path, download: 0, upload: 0),
            .init(id: 32, name: "Pending", applicationPath: "/Apps/Pending.app", download: nil, upload: nil),
        ])
        XCTAssertEqual(session.rows(for: initial, samplingSucceeded: true).map(\.total), [42])

        let next = NetworkTrafficGroup.sampled([
            .init(id: browser.pid, name: browser.name, applicationPath: browser.path, download: 0, upload: 0),
            .init(id: sync.pid, name: sync.name, applicationPath: sync.path, download: 1, upload: 6),
        ])
        let nowShowing = NetworkTrafficSort().ranked(session.rows(for: next, samplingSucceeded: true), activeOnly: false)
        XCTAssertEqual(nowShowing.map(\.id), [sync.path, browser.path])
        XCTAssertEqual(nowShowing.map(\.total), [7, 0])

        let missing = session.rows(for: [], samplingSucceeded: true)
        XCTAssertEqual(missing.map(\.id), [browser.path, sync.path])
        XCTAssertEqual(missing.map(\.total), [0, 0])
        XCTAssertTrue(missing.allSatisfy { $0.processes.isEmpty })

        let failed = session.rows(for: [], samplingSucceeded: false)
        XCTAssertEqual(failed.map(\.id), [browser.path, sync.path])
        XCTAssertTrue(failed.allSatisfy { $0.total == nil })
        XCTAssertEqual(session.rows(for: [], samplingSucceeded: true).map(\.id), [browser.path, sync.path])
    }

    @MainActor
    func testListUpdatesBeforeRatesAndSurvivesAReadFailure() async throws {
        let monitor = NetworkTrafficMonitor(workspace: nil) { _ in throw CocoaError(.fileReadUnknown) }
        let view = UUID()
        defer { monitor.stop() }
        monitor.setVisible(true, for: view, includesRunningApplications: true)
        monitor.start()
        monitor.updateApplications([browser])
        XCTAssertEqual(monitor.state.phase, .sampling)
        XCTAssertEqual(monitor.state.runningGroups.map(\.name), ["Browser"])
        monitor.updateApplications([browser, idle])
        XCTAssertEqual(monitor.state.runningGroups.map(\.name), ["Browser", "Idle"])
        monitor.updateApplications([idle])
        XCTAssertEqual(monitor.state.runningGroups.map(\.name), ["Idle"])
        try await waitForResult(monitor)
        XCTAssertEqual(monitor.state.phase, .unavailable)
        XCTAssertEqual(monitor.state.runningGroups.map(\.name), ["Idle"])
        XCTAssertNil(monitor.state.runningGroups.first?.total)
    }

    @MainActor
    func testWarmsWithoutAViewAndKeepsTheSnapshotAcrossBothEntrances() async throws {
        let invocations = OSAllocatedUnfairLock(initialState: 0)
        let cadence = NetworkTrafficMonitor.Cadence(visible: .milliseconds(30), background: .milliseconds(240),
                                                    retry: .milliseconds(240))
        let monitor = NetworkTrafficMonitor(workspace: nil, cadence: cadence) { _ in
            let call = invocations.withLock { value in value += 1; return value }
            if call == 1 { return nil }
            return [.init(id: 1, name: "App", applicationPath: nil, download: Double(call), upload: 1)]
        }
        let page = UUID(), popover = UUID()
        defer { monitor.stop() }
        XCTAssertEqual(invocations.withLock { $0 }, 0)
        monitor.start()
        monitor.start()
        try await waitForResult(monitor)
        let first = monitor.state
        XCTAssertEqual(first.currentGroups.first?.total, 3)
        XCTAssertNotNil(first.lastSampledAt)
        XCTAssertNil(first.cachedSampleTime())

        monitor.setVisible(true, for: page)
        XCTAssertEqual(monitor.state, first)
        monitor.setVisible(true, for: page)
        monitor.setVisible(true, for: popover)
        monitor.setVisible(false, for: page)
        monitor.setVisible(false, for: popover)
        XCTAssertEqual(monitor.state, first)
        try await waitUntil { monitor.state.lastSampledAt != first.lastSampledAt }
        let refreshed = monitor.state
        XCTAssertGreaterThan(refreshed.currentGroups.first?.total ?? 0, 3)
        monitor.setVisible(true, for: popover)
        XCTAssertEqual(monitor.state, refreshed)
    }

    @MainActor
    func testWakeAndSamplingFailureKeepCacheUntilAValidIntervalReplacesIt() async throws {
        let sample = OSAllocatedUnfairLock(initialState: 1)
        let cadence = NetworkTrafficMonitor.Cadence(visible: .milliseconds(30), background: .milliseconds(60),
                                                    retry: .milliseconds(60))
        let monitor = NetworkTrafficMonitor(workspace: nil, cadence: cadence) { _ in
            let value = sample.withLock { $0 }
            if value == -1 { throw CocoaError(.fileReadUnknown) }
            if value == 0 { return nil }
            return [.init(id: 1, name: "App", applicationPath: nil, download: Double(value), upload: 2)]
        }
        defer { monitor.stop() }
        monitor.start()
        try await waitForResult(monitor)
        let first = monitor.state
        let firstTime = try XCTUnwrap(first.lastSampledAt)
        XCTAssertEqual(first.cachedSampleTime(now: firstTime.addingTimeInterval(9)), firstTime)
        sample.withLock { $0 = -1 }
        monitor.refreshAfterWake()
        XCTAssertEqual(monitor.state.phase, .sampling)
        XCTAssertEqual(monitor.state.currentGroups, first.currentGroups)
        XCTAssertEqual(monitor.state.cachedSampleTime(), firstTime)

        try await waitUntil { monitor.state.phase == .unavailable }
        XCTAssertEqual(monitor.state.phase, .unavailable)
        XCTAssertEqual(monitor.state.seenGroups, first.seenGroups)
        XCTAssertEqual(monitor.state.cachedSampleTime(), firstTime)

        sample.withLock { $0 = 0 }
        try await waitUntil { monitor.state.phase == .sampling }
        XCTAssertEqual(monitor.state.currentGroups, first.currentGroups)
        XCTAssertEqual(monitor.state.cachedSampleTime(), firstTime)

        sample.withLock { $0 = 7 }
        try await waitUntil { monitor.state.phase == .ready }
        XCTAssertEqual(monitor.state.currentGroups.first?.total, 9)
        XCTAssertNotEqual(monitor.state.lastSampledAt, firstTime)
        XCTAssertNil(monitor.state.cachedSampleTime())
    }

    @MainActor
    func testOnlyAllModeAcceptsAnInventoryAndIdleAppsDoNotEnterTheSession() async throws {
        let traffic = [
            NetworkProcessRate(id: browser.pid, name: browser.name, applicationPath: browser.path, download: 4, upload: 9),
            NetworkProcessRate(id: idle.pid, name: idle.name, applicationPath: idle.path, download: 0, upload: 0),
        ]
        let listed: Set<NetworkRunningApplication> = [browser, idle, sync]
        let invocations = OSAllocatedUnfairLock(initialState: 0)
        let monitor = NetworkTrafficMonitor(workspace: nil) { _ in
            invocations.withLock { $0 += 1 }
            return traffic
        }
        let page = UUID(), ranking = UUID()
        defer { monitor.stop() }
        monitor.setVisible(true, for: page)
        monitor.setVisible(true, for: ranking)
        monitor.start()
        monitor.updateApplications(listed)
        try await waitForResult(monitor)
        XCTAssertTrue(monitor.state.runningGroups.isEmpty)
        XCTAssertEqual(monitor.state.seenGroups.map(\.name), ["Browser"])

        monitor.setVisible(true, for: page, includesRunningApplications: true)
        monitor.updateApplications(listed)
        XCTAssertEqual(monitor.state.runningGroups.map(\.name), ["Browser", "Idle", "Sync"])
        XCTAssertEqual(monitor.state.seenGroups.map(\.name), ["Browser"])
        monitor.setVisible(false, for: page)
        XCTAssertTrue(monitor.state.runningGroups.isEmpty)
        XCTAssertEqual(monitor.state.seenGroups.map(\.name), ["Browser"])
        XCTAssertEqual(invocations.withLock { $0 }, 1)
    }

    @MainActor
    private func waitForResult(_ monitor: NetworkTrafficMonitor) async throws {
        try await waitUntil { monitor.state.phase != .sampling }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "The traffic monitor did not reach the expected state.")
    }

    @MainActor
    func testNetworkDestinationAndBothPreviewsRenderWithoutLiveSampling() async throws {
        let model = AppModel()
        model.monitorConfiguration = .standard
        await model.refreshAll()
        let fixture = NetworkTrafficMonitor.State.fixture.currentGroups
        XCTAssertEqual(fixture.compactMap(\.download).reduce(0, +), model.networkReading().receivedBytesPerSecond)
        XCTAssertEqual(fixture.compactMap(\.upload).reduce(0, +), model.networkReading().sentBytesPerSecond)
        let router = AppNavigationRouter()
        router.openMonitor(.live(.network))
        router.navigate(to: .networkMonitor)
        XCTAssertEqual(router.destination, .networkMonitor)
        XCTAssertNil(router.dashboardSectionRequest)
        for (locale, width, height, dark) in [("zh-Hans", 1180, 700, false), ("en", 1320, 840, true)] {
            let page = RootView()
                .environment(model).environment(router)
                .environment(\.locale, Locale(identifier: locale))
                .preferredColorScheme(dark ? .dark : .light)
                .frame(width: CGFloat(width), height: CGFloat(height))
            let size = try await render(page, name: "network-\(locale)", dark: dark)
            XCTAssertEqual(size, CGSize(width: width, height: height))
        }
        let menu = MenuBarDashboardView(initialSection: .network, maximumColumnHeightOverride: 700)
            .environment(model).environment(router)
            .environment(\.locale, Locale(identifier: "zh-Hans"))
            .preferredColorScheme(.light)
        let size = try await render(menu, name: "network-menu", dark: false)
        XCTAssertEqual(size.width, MenuBarDashboardLayout.expandedContentWidth, accuracy: 0.5)
        router.openMonitor(.live(.network))
        let live = RootView()
            .environment(model).environment(router)
            .environment(\.locale, Locale(identifier: "zh-Hans"))
            .preferredColorScheme(.light)
            .frame(width: 1180, height: 700)
        _ = try await render(live, name: "network-dashboard", dark: false)
        XCTAssertEqual(model.networkTraffic.state, .sampling)
    }

    @MainActor
    private func render(_ root: some View, name: String, dark: Bool) async throws -> CGSize {
        let host = NSHostingView(rootView: root)
        host.layoutSubtreeIfNeeded()
        let frame = NSRect(origin: .zero, size: host.fittingSize)
        host.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        await InMemoryHostingRenderer.settleUI(host, milliseconds: 100)
        let bitmap = try InMemoryHostingRenderer.bitmapData(for: host)
        XCTAssertFalse(bitmap.isEmpty)
        if let path = ProcessInfo.processInfo.environment["TRACEHALO_NETWORK_SNAPSHOT_OUTPUT"] {
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try bitmap.write(to: folder.appendingPathComponent("\(name).png"))
        }
        return host.bounds.size
    }
}
