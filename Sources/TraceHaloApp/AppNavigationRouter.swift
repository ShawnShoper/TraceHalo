import Foundation
import Observation

enum MonitorWorkspace: Equatable {
    case live(MenuBarDashboardSection)
    case menuBarLayout
}

struct DashboardSectionRequest: Equatable {
    let section: MenuBarDashboardSection
    let sequence: UInt
}

struct ApplicationReviewRequest: Equatable {
    let url: URL
    let sequence: UInt
}

@MainActor
@Observable
final class AppNavigationRouter {
    // SwiftUI may keep a closed window's scene and its observation graph alive.
    var isMainWindowPresented = true
    private(set) var destination: AppDestination?
    private(set) var dashboardSectionRequest: DashboardSectionRequest?
    private var dashboardSectionSequence: UInt = 0
    private(set) var applicationReviewRequest: ApplicationReviewRequest?
    private var applicationReviewSequence: UInt = 0

    init(destination: AppDestination? = nil) {
        self.destination = destination == .monitor ? .dashboard : destination
    }

    func navigate(to destination: AppDestination) {
        applicationReviewRequest = nil
        let destination: AppDestination = destination == .monitor ? .dashboard : destination
        if dashboardSectionRequest != nil {
            dashboardSectionRequest = nil
        }
        guard self.destination != destination else { return }
        self.destination = destination
    }

    func openApplicationReview(at url: URL) {
        applicationReviewSequence &+= 1
        dashboardSectionRequest = nil
        applicationReviewRequest = ApplicationReviewRequest(
            url: url.standardizedFileURL,
            sequence: applicationReviewSequence
        )
        destination = .uninstaller
    }

    func consumeApplicationReviewRequest(sequence: UInt) {
        guard applicationReviewRequest?.sequence == sequence else { return }
        applicationReviewRequest = nil
    }

    func openMonitor(_ workspace: MonitorWorkspace) {
        applicationReviewRequest = nil
        switch workspace {
        case .live(let section):
            dashboardSectionSequence &+= 1
            dashboardSectionRequest = DashboardSectionRequest(section: section, sequence: dashboardSectionSequence)
            if destination != .dashboard { destination = .dashboard }
        case .menuBarLayout:
            if dashboardSectionRequest != nil { dashboardSectionRequest = nil }
            if destination != .monitor { destination = .monitor }
        }
    }
}
