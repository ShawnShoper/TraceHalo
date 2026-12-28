import AppKit
import SwiftUI
import XCTest
@testable import TraceHaloApp
import TraceHaloCore

final class MenuBarStatusLayoutTests: XCTestCase {
    func testSenseiDefaultLayoutUsesFullVariableWidth() {
        var configuration = MonitorConfiguration.standard
        XCTAssertEqual(MenuBarStatusLayout.estimatedStatusItemWidth(for: configuration), 280)
        configuration.statusBarComponents.removeAll { $0.network != nil }
        XCTAssertEqual(MenuBarStatusLayout.estimatedStatusItemWidth(for: configuration), 226)
    }

    func testCompactAndIconOnlyModesUseExpectedWidths() {
        var configuration = MonitorConfiguration.standard
        configuration.statusBarLayoutMode = .compact
        XCTAssertEqual(
            MenuBarStatusLayout.estimatedStatusItemWidth(for: configuration),
            54
        )

        configuration.statusBarLayoutMode = .iconOnly
        XCTAssertEqual(
            MenuBarStatusLayout.estimatedStatusItemWidth(for: configuration),
            24
        )
    }

    func testNetworkRateUnitsAndMissingReadings() {
        let locale = Locale(identifier: "en")
        let automatic = NetworkStatusOptions.Unit.automatic
        for value: Double? in [nil, -.infinity, .nan, -1] {
            XCTAssertEqual(automatic.formatted(value, locale: locale), "—")
        }
        XCTAssertEqual(automatic.formatted(0, locale: locale), "0 B/s")
        XCTAssertEqual(automatic.formatted(1023, locale: locale), "1023 B/s")
        XCTAssertEqual(automatic.formatted(1024, locale: locale), "1 KB/s")
        XCTAssertEqual(automatic.formatted(1_310_720, locale: locale), "1.25 MB/s")
        XCTAssertEqual(automatic.formatted(1_073_741_824, locale: locale), "1 GB/s")
        XCTAssertEqual(NetworkStatusOptions.Unit.kilobytes.formatted(1_048_576, locale: locale), "1024 KB/s")
        XCTAssertEqual(NetworkStatusOptions.Unit.megabytes.formatted(1, locale: locale), "<0.01 MB/s")
        XCTAssertEqual(NetworkStatusOptions.Unit.megabits.formatted(1_000_000, locale: locale), "8 Mbps")
    }

    func testNetworkDirectionLabelsAndValuesStayPaired() {
        let reading = DashboardNetworkReading(interfaces: [
            .init(name: "en0", displayName: "Wi-Fi", localAddress: nil, isActive: true,
                  receivedBytesPerSecond: 2048, sentBytesPerSecond: 0)
        ])
        var options = NetworkStatusOptions()
        let locale = Locale(identifier: "zh-Hans")
        let rows = options.rows(for: reading, locale: locale)
        XCTAssertEqual(rows.map(\.metric), [.networkSent, .networkReceived])
        XCTAssertEqual(rows.map(\.value), ["0 B/s", "2 KB/s"])
        XCTAssertEqual(rows.map(\.label), ["↑", "↓"])
        options.labels = .abbreviations
        XCTAssertEqual(options.rows(for: reading, locale: locale).map(\.label), ["UP", "DN"])
        options.labels = .custom
        options.uploadLabel = " 出 "
        options.downloadLabel = "  "
        options.direction = .download
        XCTAssertEqual(options.rows(for: reading, locale: locale).map(\.label), ["↓"])
        options.direction = .upload
        XCTAssertEqual(options.rows(for: reading, locale: locale).map(\.label), ["出"])
        XCTAssertEqual(options.rows(for: reading, locale: locale).map(\.value), ["0 B/s"])
    }

    @MainActor
    func testNetworkChartAndRatesUseOnlyTheSelectedLinkAndClearOnDisconnect() async {
        var active = SystemSnapshot.fixture
        active.networkInterfaces = [
            .init(name: "en0", displayName: "Wi-Fi", localAddress: nil, isActive: true,
                  receivedBytesPerSecond: 1024, sentBytesPerSecond: 128),
            .init(name: "en7", displayName: "Ethernet", localAddress: nil, isActive: true,
                  receivedBytesPerSecond: 512, sentBytesPerSecond: 256),
            .init(name: "utun1", displayName: "VPN", localAddress: nil, isActive: true,
                  receivedBytesPerSecond: 1024, sentBytesPerSecond: 128)
        ]
        var offline = active
        offline.networkInterfaces[0].isActive = false
        var unplugged = offline
        unplugged.networkInterfaces.removeFirst()
        let model = AppModel(metricsProvider: SequencedMetricsProvider(snapshots: [active, offline, unplugged, active]))
        model.monitorConfiguration.statusBarComponents = [.networkRates]
        model.monitorConfiguration.statusBarComponents[0].network?.interfaceName = "en0"
        await model.refreshAll()
        XCTAssertEqual(model.history(for: .networkReceived).last, 1536)
        XCTAssertEqual(model.history(for: .networkSent).last, 384)
        XCTAssertEqual(model.formattedValue(for: .networkReceived), MetricFormatter.rate(bytesPerSecond: 1536))
        XCTAssertEqual(model.history(for: .networkReceived, interfaceName: "en0"), [1024])
        XCTAssertEqual(model.history(for: .networkSent, interfaceName: "en0"), [128])
        XCTAssertEqual(model.networkReading(interfaceName: "en0").sentBytesPerSecond, 128)
        for _ in 0..<2 {
            await model.refreshAll()
            XCTAssertNil(model.networkReading(interfaceName: "en0").receivedBytesPerSecond)
            XCTAssertTrue(model.history(for: .networkReceived, interfaceName: "en0").isEmpty)
            XCTAssertEqual(model.networkReading().receivedBytesPerSecond, 512)
            XCTAssertEqual(model.history(for: .networkSent).last, 256)
        }
        model.monitorConfiguration.statusBarComponents[0].network?.interfaceName = "en7"
        await model.refreshAll()
        XCTAssertEqual(model.history(for: .networkSent, interfaceName: "en7"), [256])
        XCTAssertTrue(model.history(for: .networkSent, interfaceName: "en0").isEmpty)
    }

    @MainActor
    func testUnavailableBatteryDoesNotDisplaceNetworkInCompactMode() {
        let model = AppModel()
        model.monitorConfiguration = MonitorConfiguration(
            panels: [],
            statusBarLayoutMode: .compact,
            statusBarComponents: [
                .init(style: .value, metric: .batteryCharge, title: "BAT"),
                .networkRates
            ]
        )
        let configuration = model.presentableStatusConfiguration
        XCTAssertNotNil(MenuBarStatusLayout.displayedComponents(in: configuration).first?.network)
        XCTAssertEqual(model.monitorConfiguration.statusBarComponents.count, 2)
    }

    @MainActor
    func testNetworkInCompactModeIsOneItemWithStableMeasuredWidth() async throws {
        var idle = SystemSnapshot.fixture
        idle.networkInterfaces[0].sentBytesPerSecond = 0
        idle.networkInterfaces[0].receivedBytesPerSecond = 0
        let model = AppModel(metricsProvider: SequencedMetricsProvider(snapshots: [idle, .fixture]))
        model.monitorConfiguration = .standard
        let last = model.monitorConfiguration.statusBarComponents.count - 1
        model.monitorConfiguration.statusBarComponents.swapAt(0, last)
        model.monitorConfiguration.statusBarLayoutMode = .compact
        let host = NSHostingView(rootView: MenuBarStatusStrip().environment(model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 22),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }

        func render() async throws -> Data {
            let width = MenuBarStatusLayout.estimatedContentWidth(for: model.monitorConfiguration)
            window.setContentSize(NSSize(width: width, height: 22))
            await InMemoryHostingRenderer.settleUI(host)
            XCTAssertEqual(host.fittingSize.width, width, accuracy: 0.5)
            XCTAssertEqual(host.fittingSize.height, 22, accuracy: 0.5)
            return try InMemoryHostingRenderer.bitmapData(for: host)
        }

        await model.refreshAll()
        let first = try await render()
        let stackedWidth = host.fittingSize.width
        await model.refreshAll()
        let second = try await render()
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(host.fittingSize.width, stackedWidth)
        model.monitorConfiguration.statusBarComponents[0].style = .miniChart
        model.monitorConfiguration.statusBarComponents[0].network?.layout = .inline
        model.monitorConfiguration.statusBarComponents[0].network?.labels = .custom
        model.monitorConfiguration.statusBarComponents[0].network?.unit = .megabits
        _ = try await render()
        XCTAssertGreaterThan(host.fittingSize.width, stackedWidth)
        model.monitorConfiguration.statusBarComponents[0].network?.direction = .download
        _ = try await render()
        model.monitorConfiguration.statusBarComponents[0].isVisible = false
        XCTAssertEqual(MenuBarStatusLayout.displayedComponents(in: model.monitorConfiguration).first?.metric, .memoryPressure)
    }

    func testAllHiddenComponentsFallBackToClickableIconWidth() {
        var configuration = MonitorConfiguration.standard
        for index in configuration.statusBarComponents.indices {
            configuration.statusBarComponents[index].isVisible = false
        }

        XCTAssertTrue(MenuBarStatusLayout.showsStatusIcon(in: configuration))
        XCTAssertEqual(
            MenuBarStatusLayout.estimatedStatusItemWidth(for: configuration),
            24
        )
    }

    func testAddingStatusIconExpandsInsteadOfClippingContent() {
        var configuration = MonitorConfiguration.standard
        let withoutIcon = MenuBarStatusLayout.estimatedStatusItemWidth(for: configuration)
        configuration.showsStatusBarIcon = true

        XCTAssertEqual(
            MenuBarStatusLayout.estimatedStatusItemWidth(for: configuration),
            withoutIcon + 22
        )
    }

    func testReorderingKeepsWidthAndChangesDisplayOrder() {
        var configuration = MonitorConfiguration.standard
        let originalWidth = MenuBarStatusLayout.estimatedStatusItemWidth(for: configuration)
        configuration.statusBarComponents.swapAt(0, 3)

        XCTAssertEqual(
            MenuBarStatusLayout.estimatedStatusItemWidth(for: configuration),
            originalWidth
        )
        XCTAssertEqual(
            MenuBarStatusLayout.displayedComponents(in: configuration).first?.metric,
            .temperature
        )
    }

    @MainActor
    func testStatusStripRedrawsFromSharedModelWithoutChangingWidth() async throws {
        var lowSnapshot = SystemSnapshot.fixture
        lowSnapshot.cpu.totalPercent = 12
        lowSnapshot.cpu.userPercent = 7
        lowSnapshot.cpu.systemPercent = 5
        lowSnapshot.memory.pressurePercent = 21
        lowSnapshot.cpu.temperatureCelsius = 43

        var highSnapshot = lowSnapshot
        highSnapshot.cpu.totalPercent = 81
        highSnapshot.cpu.userPercent = 63
        highSnapshot.cpu.systemPercent = 18
        highSnapshot.memory.pressurePercent = 72
        highSnapshot.cpu.temperatureCelsius = 78

        let provider = SequencedMetricsProvider(snapshots: [lowSnapshot, highSnapshot])
        let model = AppModel(metricsProvider: provider)
        model.monitorConfiguration = .standard

        let hostingView = NSHostingView(
            rootView: MenuBarStatusStrip()
                .environment(model)
        )
        let expectedWidth = MenuBarStatusLayout.estimatedContentWidth(
            for: model.monitorConfiguration
        )
        hostingView.frame = NSRect(x: 0, y: 0, width: expectedWidth, height: 22)
        let window = NSWindow(
            contentRect: hostingView.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        window.orderOut(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        await model.refreshAll()
        await InMemoryHostingRenderer.settleUI(hostingView)
        let firstWidth = hostingView.fittingSize.width
        let firstImage = try InMemoryHostingRenderer.bitmapData(for: hostingView)

        await model.refreshAll()
        await InMemoryHostingRenderer.settleUI(hostingView)
        let secondWidth = hostingView.fittingSize.width
        let secondImage = try InMemoryHostingRenderer.bitmapData(for: hostingView)

        XCTAssertEqual(firstWidth, secondWidth, accuracy: 0.5)
        XCTAssertNotEqual(firstImage, secondImage)
        XCTAssertEqual(model.snapshot.cpu.totalPercent, 81)
        XCTAssertEqual(model.snapshot.memory.pressurePercent, 72)
        XCTAssertEqual(model.snapshot.cpu.temperatureCelsius, 78)
    }

    @MainActor
    func testPopoverMetricTransitionsStayStaticWithoutChangingPreviewOrInlineDetails() {
        let popover = MenuBarDashboardPresentationMode.popover
        XCTAssertEqual(popover.metricTransition(reduceMotion: false), .identity)
        XCTAssertEqual(popover.metricTransition(reduceMotion: true), .identity)
        for mode in [MenuBarDashboardPresentationMode.embeddedPreview, .inlineDetails(.cpu)] {
            XCTAssertEqual(mode.metricTransition(reduceMotion: false), .numericText())
            XCTAssertEqual(mode.metricTransition(reduceMotion: true), .identity)
        }
    }

    @MainActor
    func testPopoverCPUValueStillRedrawsWithStableGeometry() async throws {
        let samples = [12.0, 81.0].map { percent in
            var snapshot = SystemSnapshot.fixture
            snapshot.cpu.totalPercent = percent
            return snapshot
        }
        let model = AppModel(metricsProvider: SequencedMetricsProvider(snapshots: samples))
        let host = NSHostingView(
            rootView: MenuBarDashboardView(maximumColumnHeightOverride: 640)
                .environment(model)
                .environment(AppNavigationRouter(destination: .dashboard))
        )
        let size = host.fittingSize
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }

        func cpuTile() async throws -> Data {
            await model.refreshAll()
            await InMemoryHostingRenderer.settleUI(host)
            XCTAssertEqual(host.fittingSize, size)
            let height = MenuBarDashboardLayout.headerHeight
            let rect = NSRect(
                x: MenuBarDashboardLayout.horizontalChrome,
                y: host.isFlipped ? MenuBarDashboardLayout.verticalChrome
                    : size.height - MenuBarDashboardLayout.verticalChrome - height,
                width: MenuBarDashboardLayout.primaryColumnWidth / 3,
                height: height
            )
            return try InMemoryHostingRenderer.bitmapData(for: host, in: rect)
        }

        let low = try await cpuTile()
        let high = try await cpuTile()
        XCTAssertNotEqual(low, high, "关闭数字滚动过渡后，CPU 读数仍需随新样本更新")
    }

    @MainActor
    func testClosedPopoverStopsReadingTelemetryWhileStatusStripKeepsUpdating() async throws {
        let samples = [12.0, 81, 37, 63].map { percent in
            var snapshot = SystemSnapshot.fixture
            snapshot.cpu.totalPercent = percent
            return snapshot
        }
        let model = AppModel(metricsProvider: SequencedMetricsProvider(snapshots: samples))
        model.monitorConfiguration = .standard
        let presentation = MenuBarPopoverPresentation()
        var panelReads: [Double] = []
        let host = NSHostingView(rootView: VStack(spacing: 0) {
            MenuBarStatusStrip()
            MenuBarPopoverContent(presentation: presentation, columnHeight: 430) {
                PopoverSampleProbe(model: model) { panelReads.append($0) }
            }
        }.environment(model))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 472),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }

        await model.refreshAll()
        presentation.present()
        await InMemoryHostingRenderer.settleUI(host)
        XCTAssertEqual(panelReads.last, 12)

        presentation.dismiss()
        await InMemoryHostingRenderer.settleUI(host)
        let first = try InMemoryHostingRenderer.bitmapData(for: host)
        panelReads.removeAll()
        await model.refreshAll()
        await InMemoryHostingRenderer.settleUI(host)
        XCTAssertNotEqual(try InMemoryHostingRenderer.bitmapData(for: host), first)
        await model.refreshAll()
        await InMemoryHostingRenderer.settleUI(host)
        XCTAssertTrue(panelReads.isEmpty, "关闭后面板不应继续读取遥测数据")

        presentation.present()
        await InMemoryHostingRenderer.settleUI(host)
        XCTAssertEqual(panelReads.first, 37, "重开时必须直接读取最新样本")
        await model.refreshAll()
        await InMemoryHostingRenderer.settleUI(host)
        XCTAssertEqual(panelReads.last, 63)
    }

    @MainActor
    func testCPUChartHeightRepresentsAbsoluteUsagePercent() async throws {
        for percentage in [0.0, 11.0, 81.0] {
            let fraction = try await renderedCPUChartFraction(history: [percentage])
            XCTAssertEqual(
                fraction,
                percentage / 100,
                accuracy: 0.015,
                "CPU \(percentage)% must occupy its corresponding fraction of the chart height"
            )
        }
    }

    @MainActor
    func testCPUChartKeepsSameHeightWhenHistoricalPeakChanges() async throws {
        let lowOnly = try await renderedCPUChartFraction(history: [11])
        let afterPeak = try await renderedCPUChartFraction(
            history: [81] + Array(repeating: 11, count: 27)
        )

        XCTAssertEqual(lowOnly, afterPeak, accuracy: 0.015)
        XCTAssertEqual(afterPeak, 0.11, accuracy: 0.015)
    }

    @MainActor
    private func renderedCPUChartFraction(history: [Double]) async throws -> Double {
        let first = try XCTUnwrap(history.first)
        let values = Array(repeating: first, count: max(32 - history.count, 0)) + history
        let snapshots = values.map { percentage in
            var snapshot = SystemSnapshot.fixture
            snapshot.cpu.totalPercent = percentage
            snapshot.cpu.userPercent = percentage
            snapshot.cpu.systemPercent = 0
            return snapshot
        }
        let model = AppModel(metricsProvider: SequencedMetricsProvider(snapshots: snapshots))
        model.monitorConfiguration = .standard
        model.monitorConfiguration.showsStatusBarIcon = false
        model.monitorConfiguration.statusBarComponents = [
            MonitorStatusBarComponent(style: .miniChart, metric: .cpuTotal, title: "CPU")
        ]
        for _ in snapshots {
            await model.refreshAll()
        }

        // Magnify the normal status-strip view so the original 15-point chart
        // can distinguish a true zero baseline from a minimum-height floor.
        let magnification: CGFloat = 4
        let width = MenuBarStatusLayout.estimatedContentWidth(for: model.monitorConfiguration)
        let size = CGSize(width: width * magnification, height: 22 * magnification)
        let hostingView = NSHostingView(
            rootView: MenuBarStatusStrip()
                .environment(model)
                .environment(\.colorScheme, .light)
                .scaleEffect(magnification, anchor: .topLeading)
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .background(Color.white)
        )
        hostingView.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: hostingView.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        window.orderOut(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        await InMemoryHostingRenderer.settleUI(hostingView)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            data: InMemoryHostingRenderer.bitmapData(for: hostingView)
        ))
        let pixelsPerPoint = Double(bitmap.pixelsHigh) / 22

        // Sample an interior column where the final low samples are flat.
        // The chart occupies y=3.5...18.5 in the original 22-point strip.
        let x = Int(45 * pixelsPerPoint)
        var weightedY = 0.0
        var weight = 0.0
        for y in Int(3 * pixelsPerPoint)..<Int(19 * pixelsPerPoint) {
            let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            let luminance = (color.redComponent + color.greenComponent + color.blueComponent) / 3
            if luminance < 0.25 {
                let darkness = 1 - luminance
                weightedY += (Double(y) + 0.5) * darkness
                weight += darkness
            }
        }
        if weight == 0 {
            // A zero-height area can clip its baseline stroke at the Canvas edge.
            XCTAssertEqual(history.last, 0, "A nonzero CPU value must produce a visible curve")
            return 0
        }
        return (18.5 - weightedY / max(weight, 1) / pixelsPerPoint) / 15
    }
}

private struct PopoverSampleProbe: View {
    let model: AppModel
    let record: (Double) -> Void

    var body: some View {
        let value = model.snapshot.cpu.totalPercent
        let _ = record(value)
        Text("\(value)")
    }
}

private actor SequencedMetricsProvider: SystemMetricsProviding {
    private let snapshots: [SystemSnapshot]
    private var index = 0

    init(snapshots: [SystemSnapshot]) {
        self.snapshots = snapshots
    }

    func snapshot() async -> SystemSnapshot {
        guard !snapshots.isEmpty else { return .fixture }
        let snapshot = snapshots[min(index, snapshots.count - 1)]
        index += 1
        return snapshot
    }
}
