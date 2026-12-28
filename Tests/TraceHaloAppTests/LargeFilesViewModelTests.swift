import Foundation
import XCTest
import TraceHaloCore
@testable import TraceHaloApp

final class LargeFilesViewModelTests: XCTestCase {
    @MainActor
    func testDefaultScanOnlyRequestsCommonFileFolders() async {
        let spy = ScanSpy()
        let model = LargeFilesViewModel(scan: { spy.begin($0) })
        model.startScan()
        let home = FileManager.default.homeDirectoryForCurrentUser
        XCTAssertEqual(spy.requests.first?.roots.map(\.url),
                       ["Downloads", "Documents", "Movies", "Desktop"].map { home.appendingPathComponent($0) })
        spy.continuation?.yield(.init(isFinished: true))
        spy.continuation?.finish()
        await settle()
        XCTAssertEqual(model.scanState, .complete)
    }

    @MainActor
    func testOpeningModuleDoesNotScanAndExplicitScanPublishesBatches() async {
        let spy = ScanSpy()
        let model = LargeFilesViewModel(roots: [root], scan: { spy.begin($0) })
        XCTAssertEqual(spy.requests.count, 0)
        XCTAssertEqual(model.scanState, .idle)
        model.startScan()
        XCTAssertEqual(spy.requests.count, 1)
        XCTAssertEqual(spy.requests[0].minimumSizeBytes, 1_000_000)
        spy.continuation?.yield(.init(items: [file("first.zip")], visitedCount: 7))
        await settle()
        XCTAssertEqual(model.visibleItems.count, 1)
        XCTAssertTrue(model.isScanning)
        XCTAssertFalse(model.canReviewTrash)
        spy.continuation?.yield(.init(visitedCount: 7, isFinished: true))
        spy.continuation?.finish()
        await settle()
        XCTAssertEqual(model.scanState, .complete)
    }

    @MainActor
    func testChangingScopeRejectsUpdatesFromPreviousScan() async {
        let spy = ScanSpy()
        let model = LargeFilesViewModel(roots: [root], scan: { spy.begin($0) })
        model.startScan()
        let old = spy.continuation
        model.setRoots([FileScanRoot(url: URL(fileURLWithPath: "/tmp/second-scope"), name: "Second")])
        old?.yield(.init(items: [file("late.zip")], isFinished: true))
        old?.finish()
        await settle()
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.scanState, .idle)
        XCTAssertEqual(model.roots.first?.name, "Second")
    }

    @MainActor
    func testCancelledAndLimitedScansRemainExplicitlyIncomplete() async {
        let spy = ScanSpy()
        let model = LargeFilesViewModel(roots: [root], scan: { spy.begin($0) })
        model.startScan()
        spy.continuation?.yield(.init(items: [file("one.zip")]))
        await settle()
        model.cancelScan()
        XCTAssertEqual(model.scanState, .cancelled)
        XCTAssertEqual(model.items.count, 1)
        model.startScan()
        spy.continuation?.yield(.init(items: [file("two.zip")], isFinished: true, isLimited: true))
        spy.continuation?.finish()
        await settle()
        XCTAssertEqual(model.scanState, .limited)
        XCTAssertEqual(model.items.first?.name, "two.zip")
    }

    @MainActor
    func testSelectAllSkipsApplicationsAndFilteringDropsHiddenSelections() async {
        let entries = [file("a.zip"), file("b.mov"), file("Sketch.app", kind: .application)]
        let model = await loaded(entries)
        model.toggleAllVisible()
        XCTAssertEqual(model.selectedIDs.count, 2)
        XCTAssertTrue(model.allVisibleSelected)
        model.filter.searchText = "a.zip"
        XCTAssertEqual(model.selectedItems.map(\.name), ["a.zip"])
        model.filter.searchText = "Sketch.app"
        XCTAssertTrue(model.selectedIDs.isEmpty)
        XCTAssertFalse(model.canReviewTrash)
    }

    @MainActor
    func testTrashNeedsReviewAndCancelDoesNotCallExecutor() async {
        let spy = TrashSpy()
        let model = await loaded([file("a.zip")], trash: { await spy.run($0, $1) })
        model.toggleAllVisible()
        await model.confirmTrash()
        let before = await spy.calls
        XCTAssertEqual(before, 0)
        model.requestTrashReview()
        XCTAssertEqual(model.pendingReview?.items.count, 1)
        model.cancelTrashReview()
        await model.confirmTrash()
        let after = await spy.calls
        XCTAssertEqual(after, 0)
    }

    @MainActor
    func testPartialTrashResultRemovesOnlySuccessfullyMovedItems() async {
        let first = file("a.zip"), second = file("b.zip")
        let model = await loaded([first, second], trash: { _, _ in
            .init(movedIDs: [first.id], failures: [.init(itemID: second.id, message: "Denied")])
        })
        model.toggleAllVisible()
        model.requestTrashReview()
        await model.confirmTrash()
        XCTAssertEqual(model.items.map(\.id), [second.id])
        XCTAssertEqual(model.selectedIDs, [second.id])
        XCTAssertEqual(model.trashResult?.movedIDs, [first.id])
        XCTAssertEqual(model.trashResult?.failures.count, 1)
        XCTAssertNil(model.pendingReview)
        XCTAssertFalse(model.isTrashing)
    }

    @MainActor
    func testUnknownLastOpenedIsNeverSubstitutedForModification() async {
        let model = await loaded([file("old.zip")])
        model.filter.timeBasis = .lastOpened
        model.filter.olderThanDays = 30
        XCTAssertTrue(model.visibleItems.isEmpty)
        model.filter.timeBasis = .modification
        XCTAssertEqual(model.visibleItems.count, 1)
    }

    @MainActor
    func testPreviewUsesSelectedDesignStateAndCannotExecuteTrash() async {
        let model = LargeFilesViewModel.previewFixture()
        XCTAssertEqual(model.visibleItems.count, 6)
        XCTAssertTrue(model.visibleItems.allSatisfy { $0.kind == .file })
        XCTAssertEqual(model.inspectedItem?.name, "归档备份.zip")
        XCTAssertEqual(model.selectedItems.count, 1)
        XCTAssertTrue(model.canReviewTrash)
        model.requestTrashReview()
        await model.confirmTrash()
        XCTAssertEqual(model.items.count, 6)
        XCTAssertNil(model.trashResult)
    }

    @MainActor
    func testUninstalledApplicationDisappearsAndLateScanCannotRestoreIt() async {
        let spy = ScanSpy()
        let model = LargeFilesViewModel(roots: [root], scan: { spy.begin($0) })
        let removed = file("Removed.app", kind: .application)
        let retained = file("Retained.app", kind: .application)
        model.startScan()
        spy.continuation?.yield(.init(items: [removed, retained]))
        await settle()
        model.inspectedID = removed.id
        model.applicationWasRemoved(at: removed.url)
        XCTAssertNil(model.inspectedItem)
        XCTAssertEqual(model.items.map(\.id), [retained.id])
        spy.continuation?.yield(.init(items: [removed], isFinished: true))
        spy.continuation?.finish()
        await settle()
        XCTAssertEqual(model.items.map(\.id), [retained.id])
    }

    @MainActor
    private func loaded(_ items: [LargeFileItem],
        trash: @escaping LargeFilesViewModel.Trash = { _, _ in .init() }) async -> LargeFilesViewModel {
        let model = LargeFilesViewModel(roots: [root], scan: { _ in
            AsyncStream { continuation in
                continuation.yield(.init(items: items, isFinished: true))
                continuation.finish()
            }
        }, trash: trash)
        model.startScan()
        await settle()
        return model
    }
    @MainActor private func settle() async { for _ in 0..<8 { await Task.yield() } }

    private var root: FileScanRoot { FileScanRoot(url: URL(fileURLWithPath: "/tmp/large-files-fixture"), name: "Fixture") }
    private func file(_ name: String, kind: LargeFileKind = .file) -> LargeFileItem {
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        return LargeFileItem(url: root.url.appendingPathComponent(name), rootID: root.id,
            kind: kind, sizeBytes: 600_000_000, modificationDate: date,
            identity: .init(device: 1, inode: 2, size: 600_000_000,
                mtimeSeconds: 1_600_000_000, mtimeNanoseconds: 0,
                ctimeSeconds: 1_600_000_000, ctimeNanoseconds: 0))
    }
}

private final class ScanSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var storedRequests: [LargeFileScanRequest] = []
    private var storedContinuation: AsyncStream<LargeFileScanUpdate>.Continuation?
    var requests: [LargeFileScanRequest] { lock.withLock { storedRequests } }
    var continuation: AsyncStream<LargeFileScanUpdate>.Continuation? { lock.withLock { storedContinuation } }
    func begin(_ request: LargeFileScanRequest) -> AsyncStream<LargeFileScanUpdate> {
        AsyncStream { continuation in
            lock.withLock { storedRequests.append(request); storedContinuation = continuation }
        }
    }
}

private actor TrashSpy {
    var calls = 0
    func run(_ items: [LargeFileItem], _ roots: [FileScanRoot]) -> LargeFileTrashResult {
        calls += 1
        return .init(movedIDs: items.map(\.id))
    }
}
