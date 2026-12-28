import CoreServices
import Darwin
import Foundation

/// Reads metadata only. It never opens file contents, follows symbolic links,
/// downloads cloud files, or grants access to otherwise inaccessible folders.
public struct LargeFileScanner: Sendable {
    public init() {}

    public func updates(for request: LargeFileScanRequest) -> AsyncStream<LargeFileScanUpdate> {
        AsyncStream { continuation in
            let worker = Task.detached(priority: .utility) {
                Self.scan(request: request, emit: { continuation.yield($0) },
                          isCancelled: { Task.isCancelled })
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in worker.cancel() }
        }
    }

    // Synchronous injection point keeps cancellation and limit tests deterministic.
    static func scan(request: LargeFileScanRequest,
                     emit: @escaping (LargeFileScanUpdate) -> Void,
                     isCancelled: @escaping () -> Bool,
                     homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let context = ScanContext(request: request, emit: emit, isCancelled: isCancelled,
                                  homeDirectory: homeDirectory)
        context.run()
    }
}

private final class ScanContext {
    private struct NodeIdentity: Hashable {
        let device: dev_t
        let inode: ino_t
        init(_ value: stat) { device = value.st_dev; inode = value.st_ino }
    }

    let request: LargeFileScanRequest
    let emit: (LargeFileScanUpdate) -> Void
    let isCancelled: () -> Bool
    let applicationDirectories: [String]
    let started = ProcessInfo.processInfo.systemUptime
    var lastEmission = ProcessInfo.processInfo.systemUptime
    var visitedCount = 0
    var resultCount = 0
    var issueCount = 0
    var issues: [FileScanIssue] = []
    var batch: [LargeFileItem] = []
    private var seenFiles = Set<NodeIdentity>()
    private var seenApplications = Set<NodeIdentity>()
    var seenPaths = Set<String>()
    var limited = false
    var cancelled = false

    init(request: LargeFileScanRequest, emit: @escaping (LargeFileScanUpdate) -> Void,
         isCancelled: @escaping () -> Bool, homeDirectory: URL) {
        self.request = request
        self.emit = emit
        self.isCancelled = isCancelled
        let applicationURLs = [URL(fileURLWithPath: "/Applications"),
                               URL(fileURLWithPath: "/System/Applications"),
                               homeDirectory.standardizedFileURL.resolvingSymlinksInPath()
                                .appendingPathComponent("Applications")]
        applicationDirectories = applicationURLs
            .flatMap { [$0.path, $0.resolvingSymlinksInPath().path] }
            .map(Self.protectionPath)
    }

    func run() {
        var acceptedRoots: [FileScanRoot] = []
        // Parents subsume duplicate/nested selections, without traversing twice.
        for root in request.roots.sorted(by: { $0.url.path.count < $1.url.path.count }) {
            guard root.url.isFileURL else {
                issue(root.url, "仅支持本地文件目录", "Only local file folders are supported")
                continue
            }
            guard !acceptedRoots.contains(where: { Self.contains(root.url.path, in: $0.url.path) }) else {
                continue
            }
            acceptedRoots.append(root)
        }
        for root in acceptedRoots {
            guard canContinue() else { break }
            if isApplicationDirectory(root.url.path) {
                issue(root.url, "已跳过应用目录，请在应用管理中查看", "Skipped an Applications folder; use Application Management")
                continue
            }
            if isProtected(root.url.path, root: root.url.path) {
                issue(root.url, "已跳过系统或应用数据目录", "Skipped a system or application-data folder")
                continue
            }
            if hasPackageAncestor(root.url) {
                issue(root.url, "已跳过应用或文稿包内部目录", "Skipped a folder inside an application or document package")
                continue
            }
            walk(root)
        }
        publish(finished: true)
    }

    func canContinue() -> Bool {
        if isCancelled() { cancelled = true; return false }
        if visitedCount >= request.maximumEntries || resultCount >= request.maximumResults
            || ProcessInfo.processInfo.systemUptime - started >= request.timeLimit {
            limited = true
            return false
        }
        return true
    }

    func walk(_ root: FileScanRoot) {
        var rootStat = stat()
        guard lstat(root.url.path, &rootStat) == 0,
              rootStat.st_mode & S_IFMT == S_IFDIR else {
            issue(root.url, "目录不存在或无法访问", "The folder does not exist or cannot be accessed")
            return
        }
        root.url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return }
            var roots = [UnsafeMutablePointer(mutating: path), nil]
            guard let tree = fts_open(&roots, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
                issue(root.url, "无法读取目录", "Unable to read the folder")
                return
            }
            defer { fts_close(tree) }
            while canContinue() {
                errno = 0
                guard let pointer = fts_read(tree) else {
                    if errno != 0 { issue(root.url, "目录扫描未完整结束", "The folder scan did not finish completely") }
                    break
                }
                let entry = pointer.pointee
                let type = Int32(entry.fts_info)
                if type == FTS_DP { continue }
                visitedCount += 1
                defer { publishIfNeeded() }
                guard let string = String(validatingCString: entry.fts_path) else {
                    issue(root.url, "已跳过无法表示的文件名", "Skipped a filename that could not be represented")
                    continue
                }
                let url = URL(fileURLWithPath: string).standardizedFileURL
                switch type {
                case FTS_D:
                    guard let metadata = entry.fts_statp?.pointee else { continue }
                    if metadata.st_dev != rootStat.st_dev {
                        fts_set(tree, pointer, FTS_SKIP)
                        issue(url, "已跳过其他磁盘，请单独选择该磁盘", "Skipped another volume; select that volume separately")
                        continue
                    }
                    if isApplicationDirectory(url.path) {
                        fts_set(tree, pointer, FTS_SKIP)
                        issue(url, "已跳过应用目录，请在应用管理中查看", "Skipped an Applications folder; use Application Management")
                        continue
                    }
                    if isProtected(url.path, root: root.url.path) {
                        fts_set(tree, pointer, FTS_SKIP)
                        issue(url, "已跳过系统或应用数据目录", "Skipped a system or application-data folder")
                        continue
                    }
                    if !request.includeHidden, entry.fts_level > 0, isHidden(url, metadata: metadata) {
                        fts_set(tree, pointer, FTS_SKIP)
                        continue
                    }
                    if url.pathExtension.caseInsensitiveCompare("app") == .orderedSame {
                        fts_set(tree, pointer, FTS_SKIP)
                        guard seenPaths.insert(url.path).inserted,
                              seenApplications.insert(NodeIdentity(metadata)).inserted else { continue }
                        if let sizes = applicationSize(at: url, rootDevice: metadata.st_dev),
                           sizes.logical >= request.minimumSizeBytes {
                            append(url: url, root: root, kind: .application, metadata: metadata,
                                   logical: sizes.logical, allocated: sizes.allocated)
                        }
                    } else if isPackage(url) {
                        fts_set(tree, pointer, FTS_SKIP)
                        issue(url, "已跳过文稿包内部，请使用对应应用管理", "Skipped package contents; manage them in their owning app")
                    }
                case FTS_F:
                    guard let metadata = entry.fts_statp?.pointee,
                          metadata.st_size >= 0, metadata.st_dev == rootStat.st_dev else { continue }
                    if !request.includeHidden, isHidden(url, metadata: metadata) { continue }
                    guard UInt64(metadata.st_size) >= request.minimumSizeBytes,
                          seenPaths.insert(url.path).inserted,
                          seenFiles.insert(NodeIdentity(metadata)).inserted else { continue }
                    append(url: url, root: root, kind: .file, metadata: metadata,
                           logical: UInt64(metadata.st_size), allocated: Self.allocated(metadata))
                case FTS_DNR, FTS_ERR, FTS_NS, FTS_DC:
                    issue(url, "无法读取此项目，扫描结果可能不完整", "This item could not be read; scan results may be incomplete")
                default:
                    // Includes symlinks, sockets and special devices. No targets
                    // are obtained by resolving an enumerated symbolic link.
                    continue
                }
            }
        }
    }

    /// A single app is one candidate. Its internal walk shares the scan's global
    /// count/deadline and never produces individually removable file results.
    func applicationSize(at url: URL, rootDevice: dev_t) -> (logical: UInt64, allocated: UInt64)? {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return nil }
            var roots = [UnsafeMutablePointer(mutating: path), nil]
            guard let tree = fts_open(&roots, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
                issue(url, "无法统计应用大小", "Unable to measure the application")
                return nil
            }
            defer { fts_close(tree) }
            var logical: UInt64 = 0
            var allocated: UInt64 = 0
            var identities = Set<NodeIdentity>()
            while canContinue() {
                errno = 0
                guard let pointer = fts_read(tree) else {
                    if errno == 0 { return (logical, allocated) }
                    issue(url, "应用大小统计不完整", "Application size could not be measured completely")
                    return nil
                }
                let entry = pointer.pointee
                let type = Int32(entry.fts_info)
                if type == FTS_DP { continue }
                visitedCount += 1
                publishIfNeeded()
                guard let metadata = entry.fts_statp?.pointee,
                      metadata.st_dev == rootDevice else {
                    issue(url, "应用大小统计不完整", "Application size could not be measured completely")
                    return nil
                }
                if type == FTS_DNR || type == FTS_ERR || type == FTS_NS || type == FTS_DC {
                    issue(url, "应用大小统计不完整", "Application size could not be measured completely")
                    return nil
                }
                guard type == FTS_F || type == FTS_D || type == FTS_SL || type == FTS_SLNONE else { continue }
                guard identities.insert(NodeIdentity(metadata)).inserted else { continue }
                guard metadata.st_size >= 0, let blocks = Self.allocated(metadata) else { return nil }
                let nextLogical = logical.addingReportingOverflow(type == FTS_F ? UInt64(metadata.st_size) : 0)
                let nextAllocated = allocated.addingReportingOverflow(blocks)
                guard !nextLogical.overflow, !nextAllocated.overflow else {
                    issue(url, "应用大小超出可表示范围", "Application size exceeds the supported range")
                    return nil
                }
                logical = nextLogical.partialValue
                allocated = nextAllocated.partialValue
            }
            return nil
        }
    }

    func append(url: URL, root: FileScanRoot, kind: LargeFileKind,
                metadata: stat, logical: UInt64, allocated: UInt64?) {
        // Metadata can change while a bundle is being measured; its removal is
        // routed to the app manager, which validates it independently.
        let identity = LargeFileIdentity(
            device: UInt64(UInt32(bitPattern: metadata.st_dev)), inode: UInt64(metadata.st_ino),
            size: UInt64(max(0, metadata.st_size)),
            mtimeSeconds: Int64(metadata.st_mtimespec.tv_sec),
            mtimeNanoseconds: Int64(metadata.st_mtimespec.tv_nsec),
            ctimeSeconds: Int64(metadata.st_ctimespec.tv_sec),
            ctimeNanoseconds: Int64(metadata.st_ctimespec.tv_nsec)
        )
        let opened: Date?
        if let mdItem = MDItemCreate(kCFAllocatorDefault, url.path as CFString) {
            opened = MDItemCopyAttribute(mdItem, kMDItemLastUsedDate) as? Date
        } else {
            opened = nil
        }
        batch.append(LargeFileItem(
            url: url, rootID: root.id, kind: kind, sizeBytes: logical, allocatedBytes: allocated,
            creationDate: Self.date(metadata.st_birthtimespec),
            modificationDate: Self.date(metadata.st_mtimespec), lastOpenedDate: opened,
            identity: identity
        ))
        resultCount += 1
    }

    static func date(_ value: timespec) -> Date? {
        guard value.tv_sec > 0, value.tv_nsec >= 0, value.tv_nsec < 1_000_000_000 else { return nil }
        return Date(timeIntervalSince1970: Double(value.tv_sec) + Double(value.tv_nsec) / 1_000_000_000)
    }

    static func allocated(_ value: stat) -> UInt64? {
        guard value.st_blocks >= 0 else { return nil }
        let result = UInt64(value.st_blocks).multipliedReportingOverflow(by: 512)
        return result.overflow ? nil : result.partialValue
    }

    func isHidden(_ url: URL, metadata: stat) -> Bool {
        url.lastPathComponent.hasPrefix(".") || metadata.st_flags & UInt32(UF_HIDDEN) != 0
    }

    func isPackage(_ url: URL) -> Bool {
        // Known document containers remain opaque even when the owning app is
        // absent and LaunchServices has not registered its package extension.
        let packages: Set<String> = ["photoslibrary", "photolibrary", "musiclibrary", "band",
                                     "logicx", "pages", "numbers", "key", "bundle", "framework",
                                     "plugin", "appex", "playground", "rtfd", "sparsebundle"]
        return packages.contains(url.pathExtension.lowercased())
            || (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
    }

    func hasPackageAncestor(_ url: URL) -> Bool {
        var parent = url.deletingLastPathComponent()
        while parent.path != "/" && !parent.path.isEmpty {
            if parent.pathExtension.lowercased() == "app" || isPackage(parent) { return true }
            parent.deleteLastPathComponent()
        }
        return false
    }

    func isApplicationDirectory(_ path: String) -> Bool {
        let foldedPath = Self.protectionPath(path)
        if applicationDirectories.contains(where: { Self.contains(foldedPath, in: $0) }) { return true }
        // A whole-volume scan must also leave other users' installed apps to
        // Application Management. The component check excludes similarly named
        // folders such as ApplicationsBackup, while Downloads apps remain visible.
        let components = foldedPath.split(separator: "/")
        return components.count >= 3 && components[0] == "users" && components[2] == "applications"
    }

    func isProtected(_ path: String, root: String) -> Bool {
        // Conservative case folding closes alternate-spelling paths on the
        // usual case-insensitive APFS volumes without weakening protected roots.
        let foldedPath = Self.protectionPath(path)
        let foldedRoot = Self.protectionPath(root)
        let protected = ["/system", "/library", "/bin", "/sbin", "/usr", "/dev",
                         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library").path.lowercased()]
        if protected.contains(where: { Self.contains(foldedPath, in: $0) }) { return true }
        let components = foldedPath.split(separator: "/")
        if components.contains(".trash") || components.contains(".trashes") { return true }
        if foldedPath.hasPrefix("/users/") {
            if components.count >= 3, components[2] == "library" { return true }
        }
        if Self.contains(foldedPath, in: "/private") {
            // Explicit temporary fixture roots can be scanned. A whole-volume
            // scan still skips private system state and caches.
            let temp = Self.protectionPath(FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path)
            return !Self.contains(foldedRoot, in: "/private/tmp") && !Self.contains(foldedRoot, in: temp)
        }
        return false
    }

    static func protectionPath(_ path: String) -> String {
        let folded = path.lowercased()
        // Foundation normalizes these macOS aliases back to /var, /etc and
        // /tmp even after resolving symlinks. Classify both spellings alike;
        // this is only for protection, never a rewrite of candidate/root IDs.
        for alias in ["/var", "/etc", "/tmp"] where contains(folded, in: alias) {
            return "/private" + folded
        }
        return folded
    }

    static func contains(_ path: String, in ancestor: String) -> Bool {
        path == ancestor || path.hasPrefix(ancestor == "/" ? "/" : ancestor + "/")
    }

    func issue(_ url: URL, _ chinese: String, _ english: String) {
        issueCount += 1
        if issues.count < 50 {
            let chineseLocale = TraceHaloLocalization.currentLocale().identifier.hasPrefix("zh")
            issues.append(FileScanIssue(url: url, reason: chineseLocale ? chinese : english))
        }
    }

    func publishIfNeeded() {
        let now = ProcessInfo.processInfo.systemUptime
        if batch.count >= 256 || now - lastEmission >= 0.2 { publish(finished: false) }
    }

    func publish(finished: Bool) {
        emit(LargeFileScanUpdate(items: batch, visitedCount: visitedCount, issueCount: issueCount,
                                 issues: issues, isFinished: finished,
                                 isCancelled: cancelled, isLimited: limited))
        batch.removeAll(keepingCapacity: true)
        lastEmission = ProcessInfo.processInfo.systemUptime
    }
}
