import SwiftUI
import TraceHaloCore

extension NetworkStatusOptions.Unit {
    /// Match the dashboard's memory-style byte units. Mbps is decimal bits per second.
    func formatted(_ bytesPerSecond: Double?, locale: Locale) -> String {
        guard let bytesPerSecond, bytesPerSecond.isFinite, bytesPerSecond >= 0 else { return "—" }
        let rate: Double
        let suffix: String
        switch self {
        case .automatic:
            let units = ["B/s", "KB/s", "MB/s", "GB/s", "TB/s"]
            var scaled = bytesPerSecond
            var index = 0
            while scaled >= 1024 && index < units.count - 1 {
                scaled /= 1024
                index += 1
            }
            (rate, suffix) = (scaled, units[index])
        case .kilobytes:
            (rate, suffix) = (bytesPerSecond / 1024, "KB/s")
        case .megabytes:
            (rate, suffix) = (bytesPerSecond / (1024 * 1024), "MB/s")
        case .megabits:
            (rate, suffix) = (bytesPerSecond / 125_000, "Mbps")
        }
        let digits = rate < 10 ? 2 : (rate < 100 ? 1 : 0)
        let small = rate > 0 && rate < 0.01
        let number = (small ? 0.01 : rate).formatted(
            .number.grouping(.never).precision(.fractionLength(0...digits)).locale(locale)
        )
        return "\(small ? "<" : "")\(number) \(suffix)"
    }
}

extension NetworkStatusOptions {
    struct Row: Identifiable {
        let metric: MonitorMetric
        let label: String
        let value: String
        var id: MonitorMetric { metric }
    }

    func rows(for reading: DashboardNetworkReading, locale: Locale) -> [Row] {
        var rows: [Row] = []
        if direction != .download {
            rows.append(Row(
                metric: .networkSent,
                label: label(arrow: "↑", abbreviation: "UP", custom: uploadLabel),
                value: unit.formatted(reading.sentBytesPerSecond, locale: locale)
            ))
        }
        if direction != .upload {
            rows.append(Row(
                metric: .networkReceived,
                label: label(arrow: "↓", abbreviation: "DN", custom: downloadLabel),
                value: unit.formatted(reading.receivedBytesPerSecond, locale: locale)
            ))
        }
        return rows
    }

    private func label(arrow: String, abbreviation: String, custom: String) -> String {
        switch labels {
        case .arrows: return arrow
        case .abbreviations: return abbreviation
        case .custom:
            let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? arrow : String(trimmed.prefix(4))
        }
    }
}

struct NetworkStatusView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale
    let options: NetworkStatusOptions
    let style: MonitorStatusBarComponentStyle

    var body: some View {
        let layout = NetworkStatusLayout(options: options, style: style)
        let reading = model.networkReading(interfaceName: options.interfaceName)
        let stack = layout.stacked
            ? AnyLayout(VStackLayout(spacing: 0))
            : AnyLayout(HStackLayout(spacing: layout.columnSpacing))
        stack {
            ForEach(options.rows(for: reading, locale: locale)) { row in
                HStack(spacing: layout.spacing) {
                    Text(verbatim: row.label)
                        .fontWeight(.bold)
                        .frame(width: layout.labelWidth)
                    Text(verbatim: row.value)
                        .monospacedDigit()
                        .frame(width: layout.valueWidth, alignment: .trailing)
                    if layout.chartWidth > 0 {
                        StatusBarAreaChart(
                            values: model.history(for: row.metric, interfaceName: options.interfaceName),
                            ceiling: nil,
                            maximumBarCount: 28
                        )
                        .frame(width: layout.chartWidth, height: layout.stacked ? 8 : 15)
                    }
                }
                .font(.system(size: layout.stacked ? 9.5 : 12, weight: .semibold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .frame(height: layout.stacked ? 11 : 22)
            }
        }
        .frame(width: layout.width, height: 22)
    }
}

struct NetworkStatusSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale

    var body: some View {
        let configuration = model.binding(\.monitorConfiguration)
        let components = model.monitorConfiguration.statusBarComponents
        let full = components.count >= MonitorConfiguration.maximumStatusBarComponents
        VStack(alignment: .leading, spacing: 10) {
            if let index = components.firstIndex(where: { $0.network != nil }),
               let options = Binding(configuration.statusBarComponents[index].network) {
                let component = configuration.statusBarComponents[index]
                HStack {
                    title
                    Spacer()
                    Toggle(text("显示网络上下行"), isOn: component.isVisible)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                if components[index].isVisible {
                    if !MenuBarStatusLayout.displayedComponents(in: model.presentableStatusConfiguration)
                        .contains(where: { $0.id == components[index].id }) {
                        HStack {
                            Text(text("当前模式未显示网速。"))
                                .foregroundStyle(CalmTheme.secondaryText)
                            Button(text("切换到完整模式")) {
                                model.monitorConfiguration.statusBarLayoutMode = .full
                            }
                            .buttonStyle(.link)
                        }
                    }
                    controls(options, style: component.style)
                }
            } else {
                HStack {
                    title
                    Spacer()
                    Button {
                        model.monitorConfiguration.addNetworkStatus()
                    } label: {
                        Label(text("添加网速"), systemImage: "plus")
                    }
                    .disabled(full)
                }
                if full {
                    Text(text("状态区已满，请先在高级自定义中移除一项。"))
                        .foregroundStyle(CalmTheme.secondaryText)
                }
            }
        }
        .font(.callout)
        .controlSize(.small)
        .padding(12)
        .background(CalmTheme.controlBackground.opacity(0.48), in: RoundedRectangle(cornerRadius: 10))
    }

    private var title: some View {
        Label(text("网络上下行"), systemImage: "arrow.up.arrow.down")
            .font(.callout.weight(.semibold))
            .foregroundStyle(CalmTheme.primaryText, CalmTheme.accent)
    }

    private func controls(
        _ options: Binding<NetworkStatusOptions>,
        style: Binding<MonitorStatusBarComponentStyle>
    ) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
            row("显示") {
                StatusSegmentedPicker(label: text("显示"), selection: options.direction, choices: [
                    (.both, text("上下行")), (.upload, text("仅上传")), (.download, text("仅下载"))
                ])
            }
            if options.wrappedValue.direction == .both {
                row("排列方式") {
                    StatusSegmentedPicker(label: text("排列方式"), selection: options.layout, choices: [
                        (.stacked, text("上下双行")), (.inline, text("左右并排"))
                    ])
                }
            }
            row("样式") {
                StatusSegmentedPicker(label: text("样式"), selection: style, choices: [
                    (.value, text("数值")), (.miniChart, text("数值和迷你图"))
                ])
            }
            row("速率单位") {
                StatusSegmentedPicker(label: text("速率单位"), selection: options.unit, choices: [
                    (.automatic, text("自动")), (.kilobytes, "KB/s"), (.megabytes, "MB/s"), (.megabits, "Mbps")
                ])
            }
            row("标签") {
                StatusSegmentedPicker(label: text("标签"), selection: options.labels, choices: [
                    (.arrows, "↑  ↓"), (.abbreviations, "UP / DN"), (.custom, text("自定义"))
                ])
            }
            if options.wrappedValue.labels == .custom {
                row("短标签") {
                    HStack {
                        if options.wrappedValue.direction != .download {
                            customLabel("上传标签", value: options.uploadLabel)
                        }
                        if options.wrappedValue.direction != .upload {
                            customLabel("下载标签", value: options.downloadLabel)
                        }
                    }
                }
            }
            row("网卡") {
                interfacePicker(options.interfaceName)
            }
        }
        .labelsHidden()
    }

    private func row(_ label: String, @ViewBuilder content: () -> some View) -> some View {
        GridRow {
            Text(text(label))
                .foregroundStyle(CalmTheme.secondaryText)
                .fixedSize()
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func customLabel(_ label: String, value: Binding<String>) -> some View {
        TextField(text(label), text: Binding(
            get: { value.wrappedValue },
            set: { value.wrappedValue = String($0.prefix(4)) }
        ))
        .textFieldStyle(.roundedBorder)
        .help(text("最多 4 个字符，留空使用箭头"))
    }

    private func interfacePicker(_ selection: Binding<String?>) -> some View {
        let interfaces = model.hasLoadedSnapshot ? model.snapshot.networkInterfaces : []
        return Picker(text("网卡"), selection: selection) {
            Text(text("活跃物理网卡汇总")).tag(nil as String?)
            if let name = selection.wrappedValue, !interfaces.contains(where: { $0.name == name }) {
                Text("\(name) · \(text("未连接"))").tag(Optional(name))
            }
            ForEach(interfaces) { link in
                let name = link.displayName == link.name ? link.name : "\(link.displayName) (\(link.name))"
                Text(verbatim: link.isActive ? name : "\(name) · \(text("未连接"))").tag(Optional(link.name))
            }
        }
        .pickerStyle(.menu)
        .lineLimit(1)
    }

    private func text(_ key: String) -> String {
        MenuMonitorLocalization.catalogString(key, locale: locale)
    }
}
