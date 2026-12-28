import Foundation
import TraceHaloCore

extension AppModel {
    func canShowStatusMetric(_ metric: MonitorMetric) -> Bool {
        switch metric {
        case .batteryCharge, .batteryHealth: PowerPresentationPolicy.isAvailable(in: snapshot)
        default: true
        }
    }

    /// Filter before taking the first visible item in compact mode. A saved
    /// battery item on a desktop must not displace the network item after it.
    var presentableStatusConfiguration: MonitorConfiguration {
        var configuration = monitorConfiguration
        configuration.statusBarComponents.removeAll { !canShowStatusMetric($0.metric) }
        return configuration
    }
}

enum MenuBarStatusLayout {
    static let minimumStatusItemWidth: CGFloat = 24
    static let statusItemHorizontalInset: CGFloat = 1

    private static let stripHorizontalPadding: CGFloat = 2
    private static let componentSpacing: CGFloat = 7
    private static let statusIconWidth: CGFloat = 15
    private static let verticalLabelWidth: CGFloat = 8
    private static let labelContentSpacing: CGFloat = 3
    private static let chartLabelSpacing: CGFloat = 2
    private static let chartWidthWithPadding: CGFloat = 40
    private static let gaugeWidth: CGFloat = 7

    static func visibleComponents(
        in configuration: MonitorConfiguration
    ) -> [MonitorStatusBarComponent] {
        configuration.statusBarComponents.filter(\.isVisible)
    }

    static func displayedComponents(
        in configuration: MonitorConfiguration
    ) -> [MonitorStatusBarComponent] {
        let visible = visibleComponents(in: configuration)
        switch configuration.statusBarLayoutMode {
        case .full:
            return visible
        case .compact:
            return Array(visible.prefix(1))
        case .iconOnly:
            return []
        }
    }

    static func showsStatusIcon(in configuration: MonitorConfiguration) -> Bool {
        configuration.statusBarLayoutMode == .iconOnly
            || configuration.showsStatusBarIcon
            || visibleComponents(in: configuration).isEmpty
    }

    static func estimatedContentWidth(for configuration: MonitorConfiguration) -> CGFloat {
        let components = displayedComponents(in: configuration)
        let includesIcon = showsStatusIcon(in: configuration)
        let elementCount = components.count + (includesIcon ? 1 : 0)
        let spacing = CGFloat(max(elementCount - 1, 0)) * componentSpacing
        let iconWidth = includesIcon ? statusIconWidth : 0
        let componentsWidth = components.reduce(CGFloat.zero) { partial, component in
            partial + componentWidth(component)
        }
        return stripHorizontalPadding + spacing + iconWidth + componentsWidth
    }

    static func estimatedStatusItemWidth(for configuration: MonitorConfiguration) -> CGFloat {
        max(
            minimumStatusItemWidth,
            ceil(estimatedContentWidth(for: configuration)) + statusItemHorizontalInset * 2
        )
    }

    static func valueWidth(for metric: MonitorMetric) -> CGFloat {
        switch metric {
        case .fanSpeed, .networkReceived, .networkSent, .uptime:
            48
        case .temperature:
            34
        default:
            32
        }
    }

    private static func componentWidth(_ component: MonitorStatusBarComponent) -> CGFloat {
        if let network = component.network {
            return NetworkStatusLayout(options: network, style: component.style).width
        }
        return switch component.style {
        case .miniChart:
            verticalLabelWidth + chartLabelSpacing + chartWidthWithPadding
        case .value:
            verticalLabelWidth + labelContentSpacing + valueWidth(for: component.metric)
        case .verticalGaugeValue:
            verticalLabelWidth
                + labelContentSpacing
                + gaugeWidth
                + labelContentSpacing
                + valueWidth(for: component.metric)
        }
    }
}

/// Reserve space for the selected format, never for the latest sample. This
/// keeps adjacent status items still when the number of digits or unit changes.
struct NetworkStatusLayout {
    let stacked: Bool
    let labelWidth: CGFloat
    let valueWidth: CGFloat
    let chartWidth: CGFloat
    let width: CGFloat
    let spacing: CGFloat = 2
    let columnSpacing: CGFloat = 7

    init(options: NetworkStatusOptions, style: MonitorStatusBarComponentStyle) {
        stacked = options.direction == .both && options.layout == .stacked
        switch options.labels {
        case .arrows: labelWidth = stacked ? 8 : 11
        case .abbreviations: labelWidth = stacked ? 14 : 18
        case .custom:
            let upload = options.direction == .download ? 0 : options.uploadLabel.count
            let download = options.direction == .upload ? 0 : options.downloadLabel.count
            let count = min(4, max(1, upload, download))
            labelWidth = CGFloat(count) * (stacked ? 10 : 12)
        }
        valueWidth = switch options.unit {
        case .automatic: stacked ? 37 : 55
        case .kilobytes: stacked ? 56 : 78
        case .megabytes, .megabits: stacked ? 48 : 65
        }
        chartWidth = style == .miniChart ? (stacked ? 26 : 34) : 0
        let rowWidth = labelWidth + spacing + valueWidth + (chartWidth > 0 ? spacing + chartWidth : 0)
        width = options.direction == .both && !stacked ? 2 * rowWidth + columnSpacing : rowWidth
    }
}
