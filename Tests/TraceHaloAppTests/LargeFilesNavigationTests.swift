import Foundation
import XCTest
@testable import TraceHaloApp

final class LargeFilesNavigationTests: XCTestCase {
    @MainActor
    func testApplicationReviewRoutesToExistingUninstallerWithExactTarget() throws {
        let router = AppNavigationRouter(destination: .largeFiles)
        let url = URL(fileURLWithPath: "/Applications/Editor.app")
        router.openApplicationReview(at: url)
        XCTAssertEqual(router.destination, .uninstaller)
        XCTAssertEqual(router.applicationReviewRequest?.url, url)
        let request = try XCTUnwrap(router.applicationReviewRequest)
        router.consumeApplicationReviewRequest(sequence: request.sequence)
        XCTAssertNil(router.applicationReviewRequest)
    }

    @MainActor
    func testStaleReviewCannotConsumeANewerApplicationRequest() throws {
        let router = AppNavigationRouter(destination: .largeFiles)
        router.openApplicationReview(at: URL(fileURLWithPath: "/Applications/First.app"))
        let first = try XCTUnwrap(router.applicationReviewRequest)
        let secondURL = URL(fileURLWithPath: "/Applications/Second.app")
        router.openApplicationReview(at: secondURL)
        router.consumeApplicationReviewRequest(sequence: first.sequence)
        XCTAssertEqual(router.applicationReviewRequest?.url, secondURL)
        XCTAssertNotEqual(router.applicationReviewRequest?.sequence, first.sequence)
    }

    @MainActor
    func testLeavingUninstallerDiscardsPendingReview() {
        let router = AppNavigationRouter()
        router.openApplicationReview(at: URL(fileURLWithPath: "/Applications/Editor.app"))
        router.navigate(to: .largeFiles)
        XCTAssertNil(router.applicationReviewRequest)
        router.openApplicationReview(at: URL(fileURLWithPath: "/Applications/Editor.app"))
        router.openMonitor(.menuBarLayout)
        XCTAssertNil(router.applicationReviewRequest)
    }

    func testLargeFilesExpandsItsSystemToolsGroup() {
        XCTAssertEqual(AppDestination(rawValue: "largeFiles"), .largeFiles)
        XCTAssertEqual(SidebarLayout.title(for: .largeFiles, locale: Locale(identifier: "zh-Hans")), "大文件与旧文件")
        XCTAssertTrue(SidebarLayout.shouldExpand(current: .largeFiles, destinations: SidebarLayout.systemToolDestinations))
        XCTAssertFalse(SidebarLayout.shouldExpand(current: .largeFiles, destinations: [.storage, .graphics, .inputDevices, .cooling]))
    }
}
