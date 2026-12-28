import AppKit
import SwiftUI
import TraceHaloCore

private func networkText(_ key: String, _ locale: Locale) -> String {
    AppLocalization.string(key, defaultValue: key, locale: locale)
}

private func cachedNetworkLabel(_ state: NetworkTrafficMonitor.State, locale: Locale) -> String? {
    guard let sampledAt = state.cachedSampleTime() else { return nil }
    let time = sampledAt.formatted(.dateTime.hour().minute().second().locale(locale))
    return String(format: networkText("上次采样 %@", locale), locale: locale, time)
}

struct NetworkMonitorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale
    @State private var search = ""
    @State private var showsAllApps = false
    @State private var sort = NetworkTrafficSort()
    @State private var expanded = Set<String>()

    var body: some View {
        GeometryReader { geometry in
            let narrow = geometry.size.width < 720
            let width: CGFloat = narrow ? 84 : 125
            let reading = model.networkReading()
            let interfaces = reading.activeInterfaces.map(\.displayName)
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    Text(t("网络监控")).font(.system(size: 28, weight: .bold)).accessibilityAddTraits(.isHeader)
                        .fixedSize()
                    Spacer()
                    HStack(spacing: 6) {
                        Text(verbatim: interfaces.prefix(2).joined(separator: " · "))
                        if interfaces.count > 2 {
                            Text(verbatim: "+\(interfaces.count - 2)").fixedSize()
                        }
                    }
                    .font(.callout).foregroundStyle(CalmTheme.secondaryText).lineLimit(1)
                    .help(interfaces.joined(separator: "\n"))
                }
                HStack(spacing: 14) {
                    summary(title: "总下载", rate: reading.receivedBytesPerSecond, metric: .networkReceived,
                            symbol: "arrow.down", color: CalmTheme.cyan, narrow: narrow)
                    summary(title: "总上传", rate: reading.sentBytesPerSecond, metric: .networkSent,
                            symbol: "arrow.up", color: CalmTheme.amber, narrow: narrow)
                }
                NetworkTrafficContent(includesRunningApplications: showsAllApps) { state in
                    let rows = showsAllApps ? state.runningGroups : state.seenGroups
                    let groups = sort.ranked(rows, query: search, activeOnly: false)
                    VStack(alignment: .leading, spacing: 0) {
                        toolbar(narrow: narrow, state: state)
                        CalmDivider()
                        HStack(spacing: 6) {
                            ForEach(NetworkTrafficSort.Column.allCases) { column in
                                Button {
                                    sort.select(column)
                                } label: {
                                    HStack(spacing: 5) {
                                        Text(t(column.rawValue))
                                        if column == sort.column {
                                            Image(systemName: sort.ascending ? "arrow.up" : "arrow.down")
                                        }
                                    }
                                    .lineLimit(1).minimumScaleFactor(0.8)
                                    .frame(width: column == .name ? nil : width, alignment: .trailing)
                                    .frame(maxWidth: column == .name ? .infinity : nil, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(column == sort.column ? CalmTheme.accent : CalmTheme.secondaryText)
                                .accessibilityValue(column == sort.column ? t(sort.ascending ? "升序" : "降序") : "")
                            }
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 16).frame(height: 38)
                        .background(CalmTheme.canvasElevated)
                        CalmDivider()
                        if groups.isEmpty {
                            NetworkTrafficPlaceholder(state: state, searching: !search.isEmpty,
                                                      showsAllApps: showsAllApps, compact: false)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            // Filtering must not make one small process look like all the traffic.
                            let total = state.currentGroups.compactMap(\.total).reduce(0, +)
                            ScrollView {
                                LazyVStack(spacing: 0) {
                                    ForEach(groups) { group in
                                        groupRow(group, width: width, total: total, showsSampling: state.phase != .unavailable)
                                        CalmDivider().padding(.leading, 16)
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .calmCard(padding: 0)
                    .clipShape(RoundedRectangle(cornerRadius: CalmTheme.cardRadius))
                    .onChange(of: Set(rows.map(\.id))) { _, ids in expanded.formIntersection(ids) }
                }
                Text(t("代理或 VPN 可能代应用收发数据，进程速率之和可能与网卡总速率不同。"))
                    .font(.caption).foregroundStyle(CalmTheme.secondaryText).fixedSize(horizontal: false, vertical: true)
            }
            .padding(narrow ? 16 : 24)
            .foregroundStyle(CalmTheme.primaryText)
            .navigationTitle(t("网络监控"))
        }
    }

    private func summary(title: String, rate: Double?, metric: MonitorMetric, symbol: String,
                         color: Color, narrow: Bool) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 7) {
                Label {
                    Text(t(title)).foregroundStyle(CalmTheme.secondaryText)
                } icon: {
                    Image(systemName: symbol).foregroundStyle(color)
                }
                .font(.system(size: 13, weight: .medium))
                Text(NetworkStatusOptions.Unit.automatic.formatted(rate, locale: locale))
                    .font(.system(size: narrow ? 20 : 26, weight: .semibold, design: .rounded))
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            Sparkline(values: model.history(for: metric), color: color)
                .frame(maxWidth: narrow ? 68 : 190).frame(height: 44)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .calmCard(padding: narrow ? 12 : 18)
    }

    private func toolbar(narrow: Bool, state: NetworkTrafficMonitor.State) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Text(t("应用流量")).font(.system(size: 16, weight: .semibold))
                Text(refreshStatus(state))
                    .font(.caption).foregroundStyle(CalmTheme.secondaryText)
                Spacer(minLength: 0)
                Picker(t("显示范围"), selection: $showsAllApps) {
                    Text(t("本次有流量")).tag(false)
                    Text(t("全部")).tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 170)
                if !narrow { searchField.frame(width: 245) }
            }
            if narrow { searchField }
        }
        .padding(16)
    }

    private func refreshStatus(_ state: NetworkTrafficMonitor.State) -> String {
        if model.dataSource == .fixture { return t("演示数据") }
        if let label = cachedNetworkLabel(state, locale: locale) { return label }
        switch state.phase {
        case .sampling: return t("采样中")
        case .unavailable: return t("流量暂不可读")
        case .ready: return t("每 2 秒更新")
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
            TextField(t("搜索应用、进程或 PID"), text: $search).textFieldStyle(.plain)
                .foregroundStyle(CalmTheme.primaryText)
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel(t("清除搜索"))
            }
        }
        .foregroundStyle(CalmTheme.secondaryText).padding(.horizontal, 10).frame(height: 30)
        .background(CalmTheme.canvas, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(CalmTheme.hairline))
    }

    @ViewBuilder
    private func groupRow(_ group: NetworkTrafficGroup, width: CGFloat, total: Double, showsSampling: Bool) -> some View {
        let multiple = group.processes.count > 1
        let open = multiple && expanded.contains(group.id)
        let line = HStack(spacing: 6) {
            HStack(spacing: 9) {
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(CalmTheme.secondaryText)
                    .frame(width: 11).opacity(multiple ? 1 : 0)
                NetworkTrafficIcon(group: group, size: 25)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: group.name).font(.system(size: 13, weight: .semibold))
                    if multiple {
                        Text(String(format: t("%lld 个进程"), locale: locale, Int64(group.processes.count)))
                            .font(.caption).foregroundStyle(CalmTheme.secondaryText)
                    } else if let process = group.processes.first {
                        Text(verbatim: (process.name == group.name ? "" : process.name + " · ") + "PID \(process.id)")
                            .font(.caption).foregroundStyle(CalmTheme.secondaryText)
                    }
                }
                .lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            values(down: group.download, up: group.upload, width: width, total: total, showsSampling: showsSampling)
        }
        .padding(.horizontal, 16).frame(height: 54).contentShape(Rectangle())
        .help(group.applicationPath ?? group.name)

        if multiple {
            Button {
                if !expanded.insert(group.id).inserted { expanded.remove(group.id) }
            } label: { line }
            .buttonStyle(.plain)
            .accessibilityHint(t(open ? "收起进程" : "展开进程"))
        } else {
            line.accessibilityElement(children: .combine)
        }
        if open {
            ForEach(sort.sortedProcesses(group)) { process in
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: process.name).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: "PID \(process.id)").font(.caption)
                    }
                    .padding(.leading, 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    values(down: process.download, up: process.upload, width: width, total: nil, showsSampling: showsSampling)
                }
                .font(.callout).foregroundStyle(CalmTheme.secondaryText)
                .padding(.horizontal, 16).frame(height: 44)
                .background(CalmTheme.canvasElevated)
                .accessibilityElement(children: .combine)
                .help(process.name)
            }
        }
    }

    @ViewBuilder
    private func values(down: Double?, up: Double?, width: CGFloat, total: Double?, showsSampling: Bool) -> some View {
        rateCell(down, width: width)
        rateCell(up, width: width)
        VStack(alignment: .trailing, spacing: 4) {
            if let down, let up {
                rateCell(down + up, width: width).fontWeight(.semibold)
                if let total, total > 0 {
                    HStack(spacing: 0) {
                        Rectangle().fill(CalmTheme.cyan).frame(width: width * down / total)
                        Rectangle().fill(CalmTheme.amber).frame(width: width * up / total)
                    }
                    .frame(width: width, height: 3, alignment: .leading)
                    .background(CalmTheme.controlBackground).clipShape(Capsule()).accessibilityHidden(true)
                }
            } else if showsSampling {
                Text(t("采样中")).font(.caption).foregroundStyle(CalmTheme.secondaryText)
                    .frame(width: width, alignment: .trailing)
            } else {
                rateCell(nil, width: width)
            }
        }
    }

    private func rateCell(_ value: Double?, width: CGFloat) -> some View {
        Text(NetworkStatusOptions.Unit.automatic.formatted(value, locale: locale))
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.75).frame(width: width, alignment: .trailing)
    }

    private func t(_ key: String) -> String { networkText(key, locale) }
}

struct NetworkTrafficRanking: View {
    @Environment(\.locale) private var locale
    let compact: Bool
    @State private var sort = NetworkTrafficSort()

    var body: some View {
        NetworkTrafficContent { state in
            let groups = sort.ranked(state.currentGroups)
            HStack(spacing: 6) {
                ForEach([NetworkTrafficSort.Column.total, .download, .upload]) { column in
                    Button {
                        sort.select(column)
                    } label: {
                        HStack(spacing: 3) {
                            Text(networkText(column.rawValue, locale))
                            if column == sort.column {
                                Image(systemName: sort.ascending ? "arrow.up" : "arrow.down")
                            }
                        }
                        .font(.system(size: compact ? 10 : 12, weight: .medium))
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity).frame(height: compact ? 21 : 25)
                        .foregroundStyle(column == sort.column ? CalmTheme.selectionText : CalmTheme.secondaryText)
                        .background(column == sort.column ? CalmTheme.selectionBackground : CalmTheme.canvas,
                                    in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(column == sort.column ? networkText(sort.ascending ? "升序" : "降序", locale) : "")
                }
            }
            if groups.isEmpty {
                NetworkTrafficPlaceholder(state: state, searching: false, showsAllApps: false, compact: true)
                    .frame(maxWidth: .infinity).padding(.vertical, 8)
            } else {
                ForEach(groups.prefix(5)) { group in
                    HStack(spacing: 7) {
                        NetworkTrafficIcon(group: group, size: compact ? 16 : 21)
                        Text(verbatim: group.name).lineLimit(1).truncationMode(.middle)
                            .font(.system(size: compact ? 11 : 13, weight: .medium))
                        Spacer(minLength: 0)
                        let layout = compact ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 1))
                                             : AnyLayout(HStackLayout(spacing: 6))
                        layout {
                            value(group.download, arrow: "↓", tint: CalmTheme.cyan)
                            value(group.upload, arrow: "↑", tint: CalmTheme.amber)
                        }
                    }
                    .frame(minHeight: 27)
                    .accessibilityElement(children: .combine)
                    .help(group.name)
                }
            }
            if let label = cachedNetworkLabel(state, locale: locale) {
                Text(label).font(.caption).foregroundStyle(CalmTheme.secondaryText)
            }
        }
    }

    private func value(_ rate: Double?, arrow: String, tint: Color) -> some View {
        Text(verbatim: "\(arrow) \(NetworkStatusOptions.Unit.automatic.formatted(rate, locale: locale))")
            .font(.system(size: compact ? 10 : 12, weight: .medium)).foregroundStyle(tint)
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
            .frame(width: compact ? 84 : 88, alignment: .trailing)
    }
}

private struct NetworkTrafficPlaceholder: View {
    @Environment(\.locale) private var locale
    let state: NetworkTrafficMonitor.State
    let searching: Bool
    let showsAllApps: Bool
    let compact: Bool

    var body: some View {
        VStack(spacing: 8) {
            if !compact {
                Image(systemName: state.phase == .unavailable ? "exclamationmark.circle" : "waveform.path.ecg")
                    .font(.system(size: 24)).foregroundStyle(CalmTheme.tertiaryText)
            }
            Text(networkText(message, locale))
                .font(compact ? .caption : .callout)
                .foregroundStyle(CalmTheme.secondaryText)
                .multilineTextAlignment(.center)
        }
    }

    private var message: String {
        if state.lastSampledAt == nil {
            switch state.phase {
            case .sampling: return "正在计算应用网速…"
            case .unavailable: return "暂时无法读取应用流量，稍后自动重试。"
            case .ready: break
            }
        }
        if searching { return "没有匹配的应用或进程" }
        if compact {
            return state.cachedSampleTime() == nil ? "当前没有应用在传输数据" : "上次采样未发现应用流量"
        }
        return showsAllApps ? "当前没有运行中的应用" : "本次尚未检测到应用流量"
    }
}

private struct NetworkTrafficIcon: View {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 96
        return cache
    }()

    let group: NetworkTrafficGroup
    let size: CGFloat

    var body: some View {
        Group {
            if let path = group.applicationPath {
                Image(nsImage: Self.icon(path)).resizable().scaledToFit()
            } else {
                Image(systemName: "gearshape.2").resizable().scaledToFit()
                    .foregroundStyle(CalmTheme.secondaryText).padding(2)
            }
        }
        .frame(width: size, height: size).accessibilityHidden(true)
    }

    private static func icon(_ path: String) -> NSImage {
        if let image = cache.object(forKey: path as NSString) { return image }
        let image = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(image, forKey: path as NSString)
        return image
    }
}

private struct NetworkTrafficContent<Content: View>: View {
    @Environment(AppModel.self) private var model
    var includesRunningApplications = false
    @ViewBuilder let content: (NetworkTrafficMonitor.State) -> Content

    var body: some View {
        let live = model.dataSource == .live && RuntimeSafetyMode.current == .live
        VStack(spacing: 8) {
            content(model.dataSource == .fixture ? .fixture : (live ? model.networkTraffic.state : .unavailable))
        }
        .background {
            if live {
                NetworkTrafficSubscription(monitor: model.networkTraffic, includesRunningApplications: includesRunningApplications)
            }
        }
    }
}

/// SwiftUI can retain the main window and the popover after they are hidden.
/// Observe the hosting window so a retained off-screen card cannot keep sampling.
private struct NetworkTrafficSubscription: NSViewRepresentable {
    let monitor: NetworkTrafficMonitor
    let includesRunningApplications: Bool

    func makeNSView(context: Context) -> ObserverView { ObserverView() }
    func updateNSView(_ view: ObserverView, context: Context) {
        view.bind(monitor, includesRunningApplications: includesRunningApplications)
    }
    static func dismantleNSView(_ view: ObserverView, coordinator: ()) { view.bind(nil) }

    final class ObserverView: NSView {
        private let subscription = UUID()
        private weak var monitor: NetworkTrafficMonitor?
        private var includesRunningApplications = false

        func bind(_ newMonitor: NetworkTrafficMonitor?, includesRunningApplications: Bool = false) {
            if monitor !== newMonitor {
                monitor?.setVisible(false, for: subscription)
                monitor = newMonitor
            } else if self.includesRunningApplications == includesRunningApplications {
                return
            }
            self.includesRunningApplications = includesRunningApplications
            updateVisibility()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
            center.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
            if let window {
                center.addObserver(self, selector: #selector(updateVisibility(_:)),
                                   name: NSWindow.didChangeOcclusionStateNotification, object: window)
                center.addObserver(self, selector: #selector(stop(_:)),
                                   name: NSWindow.willCloseNotification, object: window)
            }
            updateVisibility()
        }

        override func viewDidHide() { super.viewDidHide(); stop() }
        override func viewDidUnhide() { super.viewDidUnhide(); updateVisibility() }

        @objc private func updateVisibility(_ notification: Notification? = nil) {
            let visible = window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor
            monitor?.setVisible(visible, for: subscription, includesRunningApplications: includesRunningApplications)
        }

        @objc private func stop(_ notification: Notification? = nil) {
            monitor?.setVisible(false, for: subscription)
        }
    }
}
