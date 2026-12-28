import Darwin
import Foundation
import XCTest
@testable import TraceHaloCore

final class LargeFileTrashTests: XCTestCase {
    func testSafeModeRejectsEveryTargetBeforeTheMoverRuns() throws {
        try withFixture { fixture in
            let items = try [fixture.file("first.bin"), fixture.file("second.bin")]
            var calls = 0
            let result = LargeFileTrashExecutor().execute(
                items: items, roots: [fixture.root], homeDirectory: fixture.home,
                mode: .safeTest, moveToTrash: { _ in calls += 1 }
            )
            XCTAssertEqual(calls, 0)
            XCTAssertTrue(result.movedIDs.isEmpty)
            XCTAssertEqual(result.failures.count, 2)
            XCTAssertTrue(items.allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) })
        }
    }

    func testConfirmedOrdinaryFilesMoveThroughTheInjectedTrashOperation() throws {
        try withFixture { fixture in
            let items = try [fixture.file("first.bin"), fixture.file("second.bin")]
            let result = execute(items, fixture: fixture) { try fixture.moveToBin($0) }
            XCTAssertEqual(result.movedIDs, items.map(\.id))
            XCTAssertTrue(result.failures.isEmpty, result.failures.map(\.message).joined(separator: "; "))
            XCTAssertFalse(result.cancelled)
            for item in items {
                XCTAssertFalse(FileManager.default.fileExists(atPath: item.url.path))
                XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.bin.appendingPathComponent(item.name).path))
            }
        }
    }

    func testScannerCandidatesUnderBothMacOSTemporaryAliasesCanBeTrashed() throws {
        for base in [FileManager.default.temporaryDirectory, URL(fileURLWithPath: "/private/tmp", isDirectory: true)] {
            try withFixture(under: base) { fixture in
                _ = try fixture.file("scanned.bin")
                var candidates: [LargeFileItem] = []
                LargeFileScanner.scan(
                    request: LargeFileScanRequest(roots: [fixture.root], minimumSizeBytes: 0),
                    emit: { candidates.append(contentsOf: $0.items) },
                    isCancelled: { false }
                )
                XCTAssertEqual(candidates.count, 1)
                let result = execute(candidates, fixture: fixture) { try fixture.moveToBin($0) }
                XCTAssertEqual(result.movedIDs, candidates.map(\.id))
                XCTAssertTrue(result.failures.isEmpty, result.failures.map(\.message).joined(separator: "; "))
                XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.bin.appendingPathComponent("scanned.bin").path))
            }
        }
    }

    func testPreflightRejectsTheWholeBatchWhenOneFileWasReplaced() throws {
        try withFixture { fixture in
            let first = try fixture.file("first.bin")
            let changed = try fixture.file("changed.bin")
            let old = fixture.home.appendingPathComponent("old.bin")
            try FileManager.default.moveItem(at: changed.url, to: old)
            try Data("replacement".utf8).write(to: changed.url)
            var moved = 0
            let result = execute([first, changed], fixture: fixture) { _ in moved += 1 }
            XCTAssertEqual(moved, 0)
            XCTAssertTrue(result.movedIDs.isEmpty)
            XCTAssertEqual(result.failures.map(\.itemID), [changed.id])
        }
    }

    func testSameInodeContentChangeAfterScanIsRejected() throws {
        try withFixture { fixture in
            let item = try fixture.file("changing.bin")
            let handle = try FileHandle(forWritingTo: item.url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("appended".utf8))
            try handle.close()
            var moved = 0
            let result = execute([item], fixture: fixture) { _ in moved += 1 }
            XCTAssertEqual(moved, 0)
            XCTAssertEqual(result.failures.map(\.itemID), [item.id])
        }
    }

    func testModificationTimeChangeIsRejectedEvenWhenSizeMatches() throws {
        try withFixture { fixture in
            let item = try fixture.file("changed-date.bin")
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 123)], ofItemAtPath: item.url.path)
            let result = execute([item], fixture: fixture) { _ in XCTFail("Changed date must be rejected") }
            XCTAssertTrue(result.movedIDs.isEmpty)
            XCTAssertEqual(result.failures.count, 1)
        }
    }

    func testImmediateRecheckStopsLaterMovesAndPreservesCompletedIDs() throws {
        try withFixture { fixture in
            let items = try [fixture.file("first.bin"), fixture.file("second.bin"), fixture.file("third.bin")]
            let result = LargeFileTrashExecutor().execute(
                items: items, roots: [fixture.root], homeDirectory: fixture.home, mode: .live,
                beforeMove: { url in
                    if url == items[1].url {
                        try Data("changed before move".utf8).write(to: url)
                    }
                },
                moveToTrash: { try fixture.moveToBin($0) }
            )
            XCTAssertEqual(result.movedIDs, [items[0].id])
            XCTAssertEqual(result.failures.map(\.itemID), [items[1].id, items[2].id])
            XCTAssertTrue(FileManager.default.fileExists(atPath: items[1].url.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: items[2].url.path))
        }
    }

    func testMoverFailureDoesNotFallBackToPermanentDeletion() throws {
        try withFixture { fixture in
            let items = try [fixture.file("first.bin"), fixture.file("second.bin"), fixture.file("third.bin")]
            var attempts: [String] = []
            let result = execute(items, fixture: fixture) { url in
                attempts.append(url.path)
                if url == items[1].url { throw CocoaError(.fileWriteNoPermission) }
                try fixture.moveToBin(url)
            }
            XCTAssertEqual(result.movedIDs, [items[0].id])
            XCTAssertEqual(attempts, [items[0].id, items[1].id])
            XCTAssertEqual(result.failures.map(\.itemID), [items[1].id, items[2].id])
            XCTAssertTrue(FileManager.default.fileExists(atPath: items[1].url.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: items[2].url.path))
        }
    }

    func testCancellationRetainsCompletedWorkAndLeavesRemainingFiles() throws {
        try withFixture { fixture in
            let items = try [fixture.file("first.bin"), fixture.file("second.bin")]
            var cancelled = false
            let result = LargeFileTrashExecutor().execute(
                items: items, roots: [fixture.root], homeDirectory: fixture.home, mode: .live,
                isCancelled: { cancelled }, moveToTrash: { url in
                    try fixture.moveToBin(url)
                    cancelled = true
                }
            )
            XCTAssertEqual(result.movedIDs, [items[0].id])
            XCTAssertTrue(result.cancelled)
            XCTAssertTrue(result.failures.isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: items[1].url.path))
        }
    }

    func testRootMembershipAndPrefixBoundaryAreEnforced() throws {
        try withFixture { fixture in
            let outside = fixture.home.appendingPathComponent("scan-outside", isDirectory: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            let url = outside.appendingPathComponent("outside.bin")
            try Data("contents".utf8).write(to: url)
            let item = try fixture.item(url, rootID: fixture.root.id)
            let result = execute([item], fixture: fixture) { _ in XCTFail("Outside target must not move") }
            XCTAssertEqual(result.failures.count, 1)
            let inside = try fixture.file("inside.bin")
            let wrongRoot = try fixture.item(inside.url, rootID: "unconfirmed-root")
            let wrong = execute([wrongRoot], fixture: fixture) { _ in XCTFail("Wrong root must not move") }
            XCTAssertEqual(wrong.failures.count, 1)
        }
    }

    func testApplicationsPackagesLibrariesAndDirectoriesAreRejected() throws {
        try withFixture { fixture in
            let library = fixture.home.appendingPathComponent("Library", isDirectory: true)
            let app = fixture.scan.appendingPathComponent("Example.app", isDirectory: true)
            let package = fixture.scan.appendingPathComponent("Album.photoslibrary", isDirectory: true)
            let folder = fixture.scan.appendingPathComponent("OrdinaryFolder", isDirectory: true)
            for url in [library, app, package, folder] {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }
            let homeRoot = FileScanRoot(url: fixture.home, name: "Home")
            let urls = [library.appendingPathComponent("managed.bin"), app.appendingPathComponent("content.bin"), package.appendingPathComponent("photo.bin")]
            for url in urls { try Data("fixture".utf8).write(to: url) }
            var items = try urls.map { try fixture.item($0, rootID: homeRoot.id) }
            items.append(try fixture.item(folder, rootID: homeRoot.id))
            items.append(try fixture.item(app, rootID: homeRoot.id, kind: .application))
            for item in items {
                let result = LargeFileTrashExecutor().execute(
                    items: [item], roots: [homeRoot], homeDirectory: fixture.home, mode: .live,
                    moveToTrash: { _ in XCTFail("Managed target must not move") }
                )
                XCTAssertEqual(result.failures.count, 1, item.url.path)
            }
        }
    }

    func testTargetSymlinkAndSymlinkAncestorAreRejected() throws {
        try withFixture { fixture in
            let real = try fixture.file("real.bin")
            let link = fixture.scan.appendingPathComponent("linked.bin")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real.url)
            let linked = try fixture.item(link)
            let first = execute([linked], fixture: fixture) { _ in XCTFail("Symlink target must not move") }
            XCTAssertEqual(first.failures.count, 1)
            let directory = fixture.scan.appendingPathComponent("real-folder", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let nested = directory.appendingPathComponent("nested.bin")
            try Data("nested".utf8).write(to: nested)
            let alias = fixture.scan.appendingPathComponent("alias-folder", isDirectory: true)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
            let throughAlias = try fixture.item(alias.appendingPathComponent("nested.bin"))
            let second = execute([throughAlias], fixture: fixture) { _ in XCTFail("Symlink ancestor must not move") }
            XCTAssertEqual(second.failures.count, 1)
        }
    }

    func testExplicitRootsInsideUnregisteredPackagesCannotRemoveTheirContents() throws {
        try withFixture { fixture in
            for ext in ["photoslibrary", "photolibrary", "musiclibrary", "band", "logicx",
                        "pages", "numbers", "key", "bundle", "framework", "plugin", "appex",
                        "playground", "rtfd", "sparsebundle"] {
                let child = fixture.scan.appendingPathComponent("Unregistered." + ext, isDirectory: true)
                    .appendingPathComponent("child", isDirectory: true)
                try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
                let url = child.appendingPathComponent("internal.bin")
                try Data("fixture".utf8).write(to: url)
                let nestedRoot = FileScanRoot(url: child, name: "Nested package folder")
                let item = try fixture.item(url, rootID: nestedRoot.id)
                let result = LargeFileTrashExecutor().execute(
                    items: [item], roots: [nestedRoot], homeDirectory: fixture.home, mode: .live,
                    moveToTrash: { _ in XCTFail("A package descendant must not move: " + ext) }
                )
                XCTAssertTrue(result.movedIDs.isEmpty)
                XCTAssertEqual(result.failures.count, 1, ext)
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            }
        }
    }

    func testDuplicatePathsAndHardLinksRejectWholeBatch() throws {
        try withFixture { fixture in
            let original = try fixture.file("original.bin")
            let duplicate = execute([original, original], fixture: fixture) { _ in XCTFail("Duplicate selection must not move") }
            XCTAssertTrue(duplicate.movedIDs.isEmpty)
            XCTAssertEqual(duplicate.failures.count, 1)
            let link = fixture.scan.appendingPathComponent("hardlink.bin")
            try FileManager.default.linkItem(at: original.url, to: link)
            // Linking changes ctime, so take fresh metadata for both paths.
            let linkedItems = try [fixture.item(original.url), fixture.item(link)]
            let hardlinks = execute(linkedItems, fixture: fixture) { _ in XCTFail("Duplicate inode must not move") }
            XCTAssertTrue(hardlinks.movedIDs.isEmpty)
            XCTAssertEqual(hardlinks.failures.count, 1)
        }
    }

    func testReplacingParentWithSymlinkAfterConfirmationIsRejected() throws {
        try withFixture { fixture in
            let dir = fixture.scan.appendingPathComponent("folder", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("inside.bin")
            try Data("fixture".utf8).write(to: file)
            let item = try fixture.item(file)
            let retained = fixture.home.appendingPathComponent("retained-folder", isDirectory: true)
            let result = LargeFileTrashExecutor().execute(
                items: [item], roots: [fixture.root], homeDirectory: fixture.home, mode: .live,
                beforeMove: { _ in
                    try FileManager.default.moveItem(at: dir, to: retained)
                    try FileManager.default.createSymbolicLink(at: dir, withDestinationURL: retained)
                },
                moveToTrash: { _ in XCTFail("Changed parent must not move") }
            )
            XCTAssertTrue(result.movedIDs.isEmpty)
            XCTAssertEqual(result.failures.count, 1)
            XCTAssertTrue(FileManager.default.fileExists(atPath: retained.appendingPathComponent("inside.bin").path))
        }
    }

    private func execute(_ items: [LargeFileItem], fixture: Fixture, move: (URL) throws -> Void) -> LargeFileTrashResult {
        LargeFileTrashExecutor().execute(
            items: items, roots: [fixture.root], homeDirectory: fixture.home,
            mode: .live, moveToTrash: move
        )
    }

    private struct Fixture {
        let home: URL
        let scan: URL
        let bin: URL
        var root: FileScanRoot { .init(url: scan, name: "Fixture") }

        func file(_ name: String) throws -> LargeFileItem {
            let url = scan.appendingPathComponent(name)
            try Data("temporary fixture contents".utf8).write(to: url)
            return try item(url)
        }

        func item(_ url: URL, rootID: String? = nil, kind: LargeFileKind = .file) throws -> LargeFileItem {
            var metadata = stat()
            guard lstat(url.path, &metadata) == 0 else { throw POSIXError(.ENOENT) }
            let identity = LargeFileIdentity(
                device: UInt64(UInt32(bitPattern: metadata.st_dev)), inode: UInt64(metadata.st_ino),
                size: UInt64(max(0, metadata.st_size)),
                mtimeSeconds: Int64(metadata.st_mtimespec.tv_sec), mtimeNanoseconds: Int64(metadata.st_mtimespec.tv_nsec),
                ctimeSeconds: Int64(metadata.st_ctimespec.tv_sec), ctimeNanoseconds: Int64(metadata.st_ctimespec.tv_nsec)
            )
            return LargeFileItem(url: url, rootID: rootID ?? root.id, kind: kind, sizeBytes: identity.size, identity: identity)
        }

        func moveToBin(_ url: URL) throws {
            // This is a fixture-only stand-in: tests never touch the user's Trash.
            try FileManager.default.moveItem(at: url, to: bin.appendingPathComponent(url.lastPathComponent))
        }
    }

    private func withFixture(under base: URL = FileManager.default.temporaryDirectory, _ body: (Fixture) throws -> Void) throws {
        let home = base
            .appendingPathComponent("tracehalo-file-trash-tests-" + UUID().uuidString, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        let scan = home.appendingPathComponent("scan", isDirectory: true)
        let bin = home.appendingPathComponent("fixture-trash", isDirectory: true)
        try FileManager.default.createDirectory(at: scan, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try body(Fixture(home: home, scan: scan, bin: bin))
    }
}
