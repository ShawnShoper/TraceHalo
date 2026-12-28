import Darwin
import Foundation

public struct LargeFileTrashFailure: Equatable, Sendable {
    public let itemID: String
    public let message: String

    public init(itemID: String, message: String) {
        self.itemID = itemID
        self.message = message
    }
}

public struct LargeFileTrashResult: Equatable, Sendable {
    public let movedIDs: [String]
    public let failures: [LargeFileTrashFailure]
    public let cancelled: Bool

    public init(movedIDs: [String] = [], failures: [LargeFileTrashFailure] = [], cancelled: Bool = false) {
        self.movedIDs = movedIDs
        self.failures = failures
        self.cancelled = cancelled
    }
}

/// Ordinary files have their own removal boundary. This never invokes the
/// privileged uninstall helper, recurses into directories, or permanently deletes.
public struct LargeFileTrashExecutor: Sendable {
    public init() {}

    @concurrent
    public func execute(items: [LargeFileItem], roots: [FileScanRoot]) async -> LargeFileTrashResult {
        execute(
            items: items,
            roots: roots,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser,
            mode: RuntimeSafetyMode.current,
            isCancelled: { Task.isCancelled },
            moveToTrash: { url in
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
        )
    }

    /// Internal fixture seam: callers outside the module cannot override the
    /// production safety mode or substitute a different filesystem operation.
    func execute(
        items: [LargeFileItem],
        roots: [FileScanRoot],
        homeDirectory: URL,
        mode: RuntimeSafetyMode,
        isCancelled: () -> Bool = { false },
        beforeMove: (URL) throws -> Void = { _ in },
        moveToTrash: (URL) throws -> Void
    ) -> LargeFileTrashResult {
        guard !items.isEmpty else { return LargeFileTrashResult() }
        guard mode == .live else {
            let message = SafetyViolation.deniedInSafeTestMode(.fileTrash).localizedDescription
            return LargeFileTrashResult(failures: items.map { .init(itemID: $0.id, message: message) })
        }

        var paths = Set<String>()
        var identities = Set<FileIdentity>()
        var validated: [ValidatedTarget] = []
        var failures: [LargeFileTrashFailure] = []
        // Validate the entire confirmed selection before the first move. The
        // scope is bound to the root captured by the scan, not just any URL.
        for item in items {
            if isCancelled() { return LargeFileTrashResult(cancelled: true) }
            do {
                guard paths.insert(item.id).inserted,
                      identities.insert(.init(device: item.identity.device, inode: item.identity.inode)).inserted else {
                    throw Failure.duplicate
                }
                validated.append(try validate(item, roots: roots, homeDirectory: homeDirectory))
            } catch {
                failures.append(.init(itemID: item.id, message: error.localizedDescription))
            }
        }
        guard failures.isEmpty else {
            return LargeFileTrashResult(failures: failures)
        }

        var movedIDs: [String] = []
        for (index, target) in validated.enumerated() {
            if isCancelled() {
                return LargeFileTrashResult(movedIDs: movedIDs, cancelled: true)
            }
            do {
                try beforeMove(target.item.url)
                if isCancelled() { return LargeFileTrashResult(movedIDs: movedIDs, cancelled: true) }
                let current = try validate(target.item, roots: roots, homeDirectory: homeDirectory)
                // A replacement parent directory may contain a hard link to
                // the same inode. Check the directory chain as well as the file.
                guard current.parents == target.parents else { throw Failure.changed }
                try moveToTrash(target.item.url)
                movedIDs.append(target.item.id)
            } catch {
                failures.append(.init(itemID: target.item.id, message: error.localizedDescription))
                failures.append(contentsOf: validated.dropFirst(index + 1).map {
                    .init(itemID: $0.item.id, message: Failure.notProcessed.localizedDescription)
                })
                return LargeFileTrashResult(movedIDs: movedIDs, failures: failures)
            }
        }
        return LargeFileTrashResult(movedIDs: movedIDs)
    }

    private struct FileIdentity: Hashable {
        let device: UInt64
        let inode: UInt64
    }

    private struct ParentIdentity: Equatable {
        let path: String
        let identity: FileIdentity
    }

    private struct ValidatedTarget {
        let item: LargeFileItem
        let parents: [ParentIdentity]
    }

    private func validate(_ item: LargeFileItem, roots: [FileScanRoot], homeDirectory: URL) throws -> ValidatedTarget {
        let url = item.url
        guard url.isFileURL, url.path.hasPrefix("/"), url.path != "/",
              url.standardizedFileURL.path == url.path else { throw Failure.invalidPath }
        guard item.kind == .file else { throw Failure.application }
        guard let root = roots.first(where: { $0.id == item.rootID }),
              root.url.isFileURL,
              root.url.path != url.path,
              root.url.path == "/" || url.path.hasPrefix(root.url.path + "/") else {
            throw Failure.outsideScope
        }
        // Foundation deliberately shortens /private/var and /private/tmp to
        // their macOS aliases. Inspect the physical path without treating those
        // fixed, verified system aliases as user-controlled symbolic links.
        let physicalURL = try Self.physicalURL(url)
        let physicalRoot = try Self.physicalURL(root.url)
        let physicalHome = try Self.physicalURL(homeDirectory)
        guard try !Self.isProtected(physicalURL, root: physicalRoot, homeDirectory: physicalHome) else {
            throw Failure.protectedPath
        }
        guard url.pathExtension.caseInsensitiveCompare("app") != .orderedSame else { throw Failure.application }

        let file = try Self.metadata(physicalURL)
        guard file.st_mode & S_IFMT == S_IFREG else { throw Failure.notRegularFile }
        guard file.st_size >= 0, item.sizeBytes == item.identity.size,
              Self.identity(file) == item.identity else { throw Failure.changed }

        var parents: [ParentIdentity] = []
        var parent = physicalURL.deletingLastPathComponent()
        while parent.path != "/" {
            let metadata = try Self.metadata(parent)
            guard metadata.st_mode & S_IFMT == S_IFDIR else { throw Failure.symlink }
            guard parent.pathExtension.caseInsensitiveCompare("app") != .orderedSame else {
                throw Failure.application
            }
            // Keep the scanner's package boundary even when the owning app is
            // absent and LaunchServices has not registered the extension.
            guard !Self.packageExtensions.contains(parent.pathExtension.lowercased()) else {
                throw Failure.package
            }
            let values = try parent.resourceValues(forKeys: [.isPackageKey])
            guard values.isPackage != true else { throw Failure.package }
            parents.append(.init(path: parent.path, identity: .init(
                device: UInt64(UInt32(bitPattern: metadata.st_dev)), inode: UInt64(metadata.st_ino)
            )))
            parent.deleteLastPathComponent()
        }
        // Explicitly resolving the whole path catches an alias introduced in
        // any ancestor, including ancestors outside the selected scan root.
        guard try Self.resolvedPath(physicalURL.path) == physicalURL.path else { throw Failure.symlink }
        return ValidatedTarget(item: item, parents: parents)
    }

    private static func physicalURL(_ url: URL) throws -> URL {
        for (alias, destination) in [("/var", "/private/var"), ("/tmp", "/private/tmp"), ("/etc", "/private/etc")] {
            guard url.path == alias || url.path.hasPrefix(alias + "/") else { continue }
            guard try resolvedPath(alias) == destination else { throw Failure.symlink }
            return URL(fileURLWithPath: destination + url.path.dropFirst(alias.count), isDirectory: url.hasDirectoryPath)
        }
        return url
    }

    private static func resolvedPath(_ path: String) throws -> String {
        guard let resolved = realpath(path, nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func metadata(_ url: URL) throws -> stat {
        var result = stat()
        guard lstat(url.path, &result) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return result
    }

    private static func identity(_ metadata: stat) -> LargeFileIdentity {
        LargeFileIdentity(
            device: UInt64(UInt32(bitPattern: metadata.st_dev)),
            inode: UInt64(metadata.st_ino),
            size: UInt64(max(0, metadata.st_size)),
            mtimeSeconds: Int64(metadata.st_mtimespec.tv_sec),
            mtimeNanoseconds: Int64(metadata.st_mtimespec.tv_nsec),
            ctimeSeconds: Int64(metadata.st_ctimespec.tv_sec),
            ctimeNanoseconds: Int64(metadata.st_ctimespec.tv_nsec)
        )
    }

    private static func isProtected(_ url: URL, root: URL, homeDirectory: URL) throws -> Bool {
        let path = url.path.lowercased()
        let home = homeDirectory.path.lowercased()
        if path == "/private" || path.hasPrefix("/private/") {
            let temporary = try physicalURL(FileManager.default.temporaryDirectory).path.lowercased()
            let permitted = ["/private/tmp", temporary]
            let rootPath = root.path.lowercased()
            guard permitted.contains(where: { rootPath == $0 || rootPath.hasPrefix($0 + "/") }) else {
                return true
            }
        }
        let prefixes = ["/system", "/library", "/bin", "/sbin", "/usr", "/dev",
                        "/private/etc", "/private/var/db", "/private/var/root", "/private/var/vm",
                        "/private/var/log", home + "/library", home + "/.trash"]
        if prefixes.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return true }
        // Protect other user libraries too when a whole volume was selected.
        let components = url.pathComponents.map { $0.lowercased() }
        if components.count > 3, components[1] == "users", components[3] == "library" { return true }
        // Mounted-volume trash is also managed storage, not ordinary documents.
        return components.contains(".trashes") || components.contains(".trash")
    }

    private static let packageExtensions: Set<String> = [
        "photoslibrary", "photolibrary", "musiclibrary", "band", "logicx",
        "pages", "numbers", "key", "bundle", "framework", "plugin", "appex",
        "playground", "rtfd", "sparsebundle"
    ]

    private enum Failure: LocalizedError {
        case invalidPath, outsideScope, application, protectedPath, notRegularFile
        case changed, symlink, package, duplicate, notProcessed

        var errorDescription: String? {
            let entry: (String, String)
            switch self {
            case .invalidPath:
                entry = ("fileTrash.invalidPath", "The file path is invalid. Scan the folder again.")
            case .outsideScope:
                entry = ("fileTrash.outsideScope", "The file is outside its confirmed scan folder.")
            case .application:
                entry = ("fileTrash.application", "Use Application Management to uninstall apps; their contents cannot be removed here.")
            case .protectedPath:
                entry = ("fileTrash.protectedPath", "System, Library, and Trash files cannot be removed from this module.")
            case .notRegularFile:
                entry = ("fileTrash.notRegularFile", "Only ordinary files can be moved to the Trash here. Scan again if the item changed.")
            case .changed:
                entry = ("fileTrash.changed", "The file or its folder changed after the scan. Scan again before removing it.")
            case .symlink:
                entry = ("fileTrash.symlink", "The file path contains a symbolic link or a changed folder. Scan again.")
            case .package:
                entry = ("fileTrash.package", "Files inside a document package cannot be removed individually here.")
            case .duplicate:
                entry = ("fileTrash.duplicate", "The selection includes duplicate files or hard links. Review the selection.")
            case .notProcessed:
                entry = ("fileTrash.notProcessed", "Not processed because an earlier file could not be moved.")
            }
            return TraceHaloLocalization.string(entry.0, defaultValue: entry.1)
        }
    }
}
