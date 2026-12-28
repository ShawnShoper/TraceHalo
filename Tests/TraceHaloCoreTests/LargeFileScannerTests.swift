import Darwin
import Foundation
import XCTest
@testable import TraceHaloCore

final class LargeFileScannerTests: XCTestCase {
    func testSizeThresholdAndIdentityComeFromTheSameRegularFileMetadata() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try file(root, "small.bin", bytes: 511)
        let exact = try file(root, "exact.bin", bytes: 512)
        try file(root, "large.bin", bytes: 4_096)

        let updates = scan(root, minimum: 512)
        let items = updates.flatMap(\.items)
        XCTAssertEqual(Set(items.map(\.name)), ["exact.bin", "large.bin"])
        let item = try XCTUnwrap(items.first { $0.url == exact })
        var metadata = stat()
        XCTAssertEqual(lstat(exact.path, &metadata), 0)
        XCTAssertEqual(item.sizeBytes, 512)
        XCTAssertEqual(item.identity.size, 512)
        XCTAssertEqual(item.identity.inode, UInt64(metadata.st_ino))
        XCTAssertEqual(item.identity.mtimeSeconds, Int64(metadata.st_mtimespec.tv_sec))
        XCTAssertEqual(item.identity.ctimeNanoseconds, Int64(metadata.st_ctimespec.tv_nsec))
        XCTAssertTrue(item.canTrash)
        XCTAssertTrue(try XCTUnwrap(updates.last).isFinished)
        XCTAssertFalse(try XCTUnwrap(updates.last).isLimited)
    }

    func testHiddenItemsAreExcludedUnlessRequested() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try file(root, ".secret.bin")
        try file(root, ".hidden/nested.bin")
        try file(root, "visible.bin")
        XCTAssertEqual(scan(root).flatMap(\.items).map(\.name), ["visible.bin"])
        let request = LargeFileScanRequest(roots: [FileScanRoot(url: root, name: "test")],
                                          minimumSizeBytes: 0, includeHidden: true)
        XCTAssertEqual(run(request).flatMap(\.items).count, 3)
    }

    func testOverlappingAndDuplicateRootsProduceEachPathOnce() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try file(root, "nested/file.bin")
        let parent = FileScanRoot(url: root, name: "parent")
        let nested = FileScanRoot(url: root.appendingPathComponent("nested"), name: "nested")
        let updates = run(LargeFileScanRequest(roots: [nested, parent, parent], minimumSizeBytes: 0))
        let items = updates.flatMap(\.items)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.rootID, parent.id)
        let filter = LargeFileFilter(minimumSizeBytes: 0, rootID: nested.id)
        XCTAssertEqual(filter.apply(to: items).map(\.name), ["file.bin"],
                       "A deduplicated child scan root must remain a usable location filter")
    }

    func testHardLinkedFilesAreNotCountedTwice() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try file(root, "original.bin", bytes: 2_048)
        try FileManager.default.linkItem(at: original, to: root.appendingPathComponent("other.bin"))
        let items = scan(root).flatMap(\.items)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.sizeBytes, 2_048)
    }

    func testSymbolicFilesAndDirectoriesAreNeverFollowed() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let external = try file(root, "outside/private.bin")
        let scanRoot = root.appendingPathComponent("scan")
        try FileManager.default.createDirectory(at: scanRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: scanRoot.appendingPathComponent("file-link"),
                                                   withDestinationURL: external)
        try FileManager.default.createSymbolicLink(at: scanRoot.appendingPathComponent("directory-link"),
                                                   withDestinationURL: external.deletingLastPathComponent())
        XCTAssertTrue(scan(scanRoot).flatMap(\.items).isEmpty)
    }

    func testApplicationIsOneCandidateWithoutSelectableInternalFiles() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try file(root, "Demo.app/Contents/Resources/large.bin", bytes: 4_096)
        try file(root, "Demo.app/Contents/MacOS/Demo", bytes: 1_024)
        let items = scan(root).flatMap(\.items)
        XCTAssertEqual(items.count, 1)
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.name, "Demo.app")
        XCTAssertEqual(item.kind, .application)
        XCTAssertEqual(item.sizeBytes, 5_120)
        XCTAssertFalse(item.canTrash)
    }

    func testApplicationHardLinksOnlyCountOnceWithinTheBundle() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try file(root, "Demo.app/Contents/source.bin", bytes: 2_048)
        try FileManager.default.linkItem(at: file, to: file.deletingLastPathComponent().appendingPathComponent("copy.bin"))
        XCTAssertEqual(scan(root).flatMap(\.items).first?.sizeBytes, 2_048)
    }

    func testInstalledApplicationsRootsAndTheirContentsAreExcludedBeforeTraversal() {
        let userApplications = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications").path
        for path in ["/Applications", "/aPpLiCaTiOnS", "/Applications/Demo.app",
                     "/Applications/Demo.app/Contents", "/System/Applications",
                     "/System/Applications/Demo.app", userApplications,
                     userApplications + "/Demo.app/Contents", "/Users/example/Applications",
                     "/Users/example/aPpLiCaTiOnS/Demo.app"] {
            let updates = scan(URL(fileURLWithPath: path))
            XCTAssertEqual(updates.last?.visitedCount, 0, path)
            XCTAssertEqual(updates.last?.issueCount, 1, path)
            XCTAssertTrue(updates.flatMap(\.items).isEmpty, path)
            XCTAssertEqual(updates.last?.isLimited, false, path)
        }
    }

    func testApplicationsFolderIsPrunedFromParentWithoutMeasuringItsApps() throws {
        let home = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        for index in 0..<20 {
            try file(home, "Applications/Demo.app/Contents/Resources/file-\(index).bin")
        }
        try file(home, "Applications/loose.bin")
        try file(home, "Documents/document.bin")
        try file(home, "ApplicationsBackup/backup.bin")
        let request = LargeFileScanRequest(roots: [FileScanRoot(url: home, name: "home")],
                                          minimumSizeBytes: 0, maximumEntries: 8)
        let updates = run(request, homeDirectory: home)
        XCTAssertEqual(Set(updates.flatMap(\.items).map(\.name)), ["document.bin", "backup.bin"])
        XCTAssertEqual(updates.last?.visitedCount, 6, "Only the excluded folder itself may be visited")
        XCTAssertEqual(updates.last?.issueCount, 1)
        XCTAssertEqual(updates.last?.isLimited, false, "Excluded app contents must not spend the entry budget")
    }

    func testManuallySelectedUserApplicationsAndAppInternalsAreExcluded() throws {
        let home = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        try file(home, "Applications/Demo.app/Contents/Resources/file.bin")
        for relativePath in ["Applications", "Applications/Demo.app", "Applications/Demo.app/Contents"] {
            let root = FileScanRoot(url: home.appendingPathComponent(relativePath), name: "selected")
            let updates = run(LargeFileScanRequest(roots: [root], minimumSizeBytes: 0), homeDirectory: home)
            XCTAssertTrue(updates.flatMap(\.items).isEmpty, relativePath)
            XCTAssertEqual(updates.last?.visitedCount, 0, relativePath)
            XCTAssertEqual(updates.last?.issueCount, 1, relativePath)
        }
    }

    func testAppsOutsideInstalledApplicationsFoldersKeepTheirAggregateSize() throws {
        let home = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        try file(home, "Downloads/Installer.app/Contents/payload.bin", bytes: 4_096)
        try file(home, "Downloads/Applications/Portable.app/Contents/payload.bin", bytes: 2_048)
        let request = LargeFileScanRequest(roots: [FileScanRoot(url: home, name: "home")], minimumSizeBytes: 0)
        let items = run(request, homeDirectory: home).flatMap(\.items)
        XCTAssertEqual(Set(items.map(\.name)), ["Installer.app", "Portable.app"])
        XCTAssertTrue(items.allSatisfy { $0.kind == .application })
        XCTAssertEqual(items.first { $0.name == "Installer.app" }?.sizeBytes, 4_096)
        XCTAssertEqual(items.first { $0.name == "Portable.app" }?.sizeBytes, 2_048)
    }

    func testUserApplicationsSymlinkStillExcludesAResolvedManualSelection() throws {
        let home = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        try file(home, "Installed/Demo.app/Contents/file.bin")
        let applications = home.appendingPathComponent("Applications")
        try FileManager.default.createSymbolicLink(at: applications,
                                                   withDestinationURL: home.appendingPathComponent("Installed"))
        let root = FileScanRoot(url: applications.appendingPathComponent("Demo.app"), name: "selected")
        let updates = run(LargeFileScanRequest(roots: [root], minimumSizeBytes: 0), homeDirectory: home)
        XCTAssertEqual(updates.last?.visitedCount, 0)
        XCTAssertEqual(updates.last?.issueCount, 1)
        XCTAssertTrue(updates.flatMap(\.items).isEmpty)
    }

    func testDocumentPackagesAndSelectedAppInternalsAreOpaque() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try file(root, "Photos.photoslibrary/resources/photo.bin")
        try file(root, "Demo.app/Contents/data.bin")
        let package = scan(root.appendingPathComponent("Photos.photoslibrary"))
        XCTAssertTrue(package.flatMap(\.items).isEmpty)
        XCTAssertGreaterThan(try XCTUnwrap(package.last).issueCount, 0)
        let appInternal = scan(root.appendingPathComponent("Demo.app/Contents"))
        XCTAssertTrue(appInternal.flatMap(\.items).isEmpty)
        XCTAssertGreaterThan(try XCTUnwrap(appInternal.last).issueCount, 0)
    }

    func testMissingDirectoryIsReportedRatherThanClaimedAsAnEmptySuccess() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let updates = scan(root.appendingPathComponent("missing"))
        XCTAssertTrue(updates.flatMap(\.items).isEmpty)
        XCTAssertEqual(updates.last?.issueCount, 1)
        XCTAssertEqual(updates.last?.issues.count, 1)
        XCTAssertEqual(updates.last?.isFinished, true)
    }

    func testProtectedDirectoryIsReportedWithoutTraversal() {
        for path in ["/System", "/sYsTeM", "/Users/example/lIbRaRy", "/Users/example/.Trash",
                     "/var/log", "/VaR/root", "/private/var/db", "/etc", "/private/etc"] {
            let request = LargeFileScanRequest(roots: [FileScanRoot(url: URL(fileURLWithPath: path), name: "system")])
            let updates = run(request)
            XCTAssertEqual(updates.last?.visitedCount, 0)
            XCTAssertEqual(updates.last?.issueCount, 1)
            XCTAssertTrue(updates.flatMap(\.items).isEmpty)
        }
    }

    func testIssueDetailsAreBoundedButTotalCountIsPreserved() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let roots = (0..<55).map { FileScanRoot(url: root.appendingPathComponent("missing-\($0)"), name: "missing") }
        let updates = run(LargeFileScanRequest(roots: roots))
        XCTAssertEqual(updates.last?.issueCount, 55)
        XCTAssertEqual(updates.last?.issues.count, 50)
    }

    func testResultLimitReturnsPartialResultsWithAnExplicitLimitState() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<5 { try file(root, "file-\(i).bin") }
        let request = LargeFileScanRequest(roots: [FileScanRoot(url: root, name: "test")],
                                          minimumSizeBytes: 0, maximumResults: 2)
        let updates = run(request)
        XCTAssertEqual(updates.flatMap(\.items).count, 2)
        XCTAssertEqual(updates.last?.isLimited, true)
    }

    func testEntryAndTimeBudgetsApplyToApplicationContentsToo() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<10 { try file(root, "Demo.app/Contents/file-\(i).bin") }
        let roots = [FileScanRoot(url: root, name: "test")]
        let entries = run(LargeFileScanRequest(roots: roots, minimumSizeBytes: 0, maximumEntries: 4))
        XCTAssertLessThanOrEqual(try XCTUnwrap(entries.last).visitedCount, 4)
        XCTAssertEqual(entries.last?.isLimited, true)
        XCTAssertTrue(entries.flatMap(\.items).isEmpty, "An incomplete bundle size must not be a complete candidate")
        let timed = run(LargeFileScanRequest(roots: roots, timeLimit: 0))
        XCTAssertEqual(timed.last?.visitedCount, 0)
        XCTAssertEqual(timed.last?.isLimited, true)
    }

    func testCancellationStopsTheWalkAndMarksItsFinalUpdate() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<10 { try file(root, "file-\(i).bin") }
        var checks = 0
        var updates: [LargeFileScanUpdate] = []
        LargeFileScanner.scan(request: LargeFileScanRequest(roots: [FileScanRoot(url: root, name: "test")], minimumSizeBytes: 0),
                              emit: { updates.append($0) }, isCancelled: { checks += 1; return checks > 5 })
        XCTAssertEqual(updates.last?.isCancelled, true)
        XCTAssertEqual(updates.last?.isFinished, true)
        XCTAssertLessThan(updates.flatMap(\.items).count, 10)
    }

    func testAsyncStreamDeliversEachBatchExactlyOnceAndFinishes() async throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<270 { try file(root, "file-\(i).bin") }
        let request = LargeFileScanRequest(roots: [FileScanRoot(url: root, name: "test")], minimumSizeBytes: 0)
        var items: [LargeFileItem] = []
        var finished = false
        var updates = 0
        for await update in LargeFileScanner().updates(for: request) {
            items.append(contentsOf: update.items)
            finished = update.isFinished
            updates += 1
        }
        XCTAssertEqual(items.count, 270)
        XCTAssertEqual(Set(items.map(\.id)).count, 270)
        XCTAssertGreaterThanOrEqual(updates, 2)
        XCTAssertTrue(finished)
    }

    func testDateThresholdUsesOnlyItsChosenBasisAndRejectsUnknownOrFutureDates() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let threshold = now.addingTimeInterval(-180 * 86_400)
        let item = sample(modified: threshold, created: now.addingTimeInterval(-365 * 86_400))
        var filter = LargeFileFilter(minimumSizeBytes: 0, olderThanDays: 180)
        XCTAssertTrue(filter.matches(item, now: now))
        XCTAssertFalse(filter.matches(item, now: now.addingTimeInterval(-1)))
        filter.timeBasis = .lastOpened
        XCTAssertFalse(filter.matches(item, now: now), "Unknown must not fall back to modification time")
        XCTAssertFalse(filter.matches(sample(opened: now.addingTimeInterval(10)), now: now))
        filter.timeBasis = .creation
        XCTAssertTrue(filter.matches(item, now: now))
        filter.olderThanDays = nil
        XCTAssertTrue(filter.matches(sample(), now: now), "No age filter includes unknown dates")
    }

    func testSearchTypeRootSizeAndStableOrderingCompose() {
        let a = sample(name: "clip.mov", size: 10, rootID: "movies")
        let b = sample(name: "clip.zip", size: 20, rootID: "downloads")
        let c = sample(name: "b.mov", size: 10, rootID: "movies")
        let app = sample(name: "Example.app", size: 30, kind: .application)
        var filter = LargeFileFilter(minimumSizeBytes: 10)
        XCTAssertEqual(filter.apply(to: [a, b, c, app]).map(\.name), ["Example.app", "clip.zip", "b.mov", "clip.mov"])
        filter.type = .video
        filter.rootID = "movies"
        filter.searchText = "CLIP"
        XCTAssertEqual(filter.apply(to: [a, b, c, app]).map(\.name), ["clip.mov"])
        filter.minimumSizeBytes = 11
        XCTAssertTrue(filter.apply(to: [a, b, c, app]).isEmpty)
        XCTAssertEqual(LargeFileTypeFilter.category(for: app), .application)
    }

    func testLocationFilterUsesPathBoundariesRatherThanRootAttribution() {
        let nested = sample(name: "nested/a.mov", rootID: "/fixture")
        let sibling = sample(name: "nested-other/b.mov", rootID: "/fixture")
        let deeper = sample(name: "nested/sub/c.mov", rootID: "/fixture")
        var filter = LargeFileFilter(minimumSizeBytes: 0, rootID: "/fixture/nested")
        XCTAssertEqual(filter.apply(to: [nested, sibling, deeper]).map(\.name), ["a.mov", "c.mov"])
        filter.rootID = "/"
        XCTAssertEqual(filter.apply(to: [nested, sibling, deeper]).count, 3)
        filter.rootID = "/other"
        XCTAssertTrue(filter.apply(to: [nested, sibling, deeper]).isEmpty)
    }

    private func fixtureDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tracehalo-largefile-tests-\(UUID())")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func file(_ root: URL, _ path: String, bytes: UInt64 = 1_024) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data()))
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: bytes)
        return url
    }

    private func scan(_ root: URL, minimum: UInt64 = 0) -> [LargeFileScanUpdate] {
        run(LargeFileScanRequest(roots: [FileScanRoot(url: root, name: "test")], minimumSizeBytes: minimum))
    }

    private func run(_ request: LargeFileScanRequest,
                     homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> [LargeFileScanUpdate] {
        var updates: [LargeFileScanUpdate] = []
        LargeFileScanner.scan(request: request, emit: { updates.append($0) }, isCancelled: { false },
                              homeDirectory: homeDirectory)
        return updates
    }

    private func sample(name: String = "sample.bin", size: UInt64 = 100,
                        rootID: String = "fixture", kind: LargeFileKind = .file,
                        modified: Date? = nil, created: Date? = nil, opened: Date? = nil) -> LargeFileItem {
        LargeFileItem(url: URL(fileURLWithPath: "/fixture/\(name)"), rootID: rootID, kind: kind,
                      sizeBytes: size, creationDate: created, modificationDate: modified, lastOpenedDate: opened,
                      identity: LargeFileIdentity(device: 1, inode: 2, size: size,
                                                  mtimeSeconds: 0, mtimeNanoseconds: 0,
                                                  ctimeSeconds: 0, ctimeNanoseconds: 0))
    }
}
