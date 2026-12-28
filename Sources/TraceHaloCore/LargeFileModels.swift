import Foundation

public enum LargeFileKind: String, Hashable, Sendable {
    case file
    case application
}

public struct FileScanRoot: Identifiable, Hashable, Sendable {
    public let url: URL
    public let name: String
    public var id: String { url.path }

    public init(url: URL, name: String) {
        self.url = url.standardizedFileURL.resolvingSymlinksInPath()
        self.name = name
    }
}

/// Metadata captured during a scan and checked again before a file is moved.
public struct LargeFileIdentity: Hashable, Sendable {
    public let device: UInt64
    public let inode: UInt64
    public let size: UInt64
    public let mtimeSeconds: Int64
    public let mtimeNanoseconds: Int64
    public let ctimeSeconds: Int64
    public let ctimeNanoseconds: Int64

    public init(device: UInt64, inode: UInt64, size: UInt64,
                mtimeSeconds: Int64, mtimeNanoseconds: Int64,
                ctimeSeconds: Int64, ctimeNanoseconds: Int64) {
        self.device = device
        self.inode = inode
        self.size = size
        self.mtimeSeconds = mtimeSeconds
        self.mtimeNanoseconds = mtimeNanoseconds
        self.ctimeSeconds = ctimeSeconds
        self.ctimeNanoseconds = ctimeNanoseconds
    }
}

public struct LargeFileItem: Identifiable, Hashable, Sendable {
    public let url: URL
    public let rootID: String
    public let kind: LargeFileKind
    public let sizeBytes: UInt64
    public let allocatedBytes: UInt64?
    public let creationDate: Date?
    public let modificationDate: Date?
    public let lastOpenedDate: Date?
    public let identity: LargeFileIdentity
    public var id: String { url.path }
    public var name: String { url.lastPathComponent }
    public var canTrash: Bool { kind == .file }

    public init(url: URL, rootID: String, kind: LargeFileKind, sizeBytes: UInt64,
                allocatedBytes: UInt64? = nil, creationDate: Date? = nil,
                modificationDate: Date? = nil, lastOpenedDate: Date? = nil,
                identity: LargeFileIdentity) {
        self.url = url.standardizedFileURL
        self.rootID = rootID
        self.kind = kind
        self.sizeBytes = sizeBytes
        self.allocatedBytes = allocatedBytes
        self.creationDate = creationDate
        self.modificationDate = modificationDate
        self.lastOpenedDate = lastOpenedDate
        self.identity = identity
    }

    public func date(for basis: LargeFileTimeBasis) -> Date? {
        switch basis {
        case .modification: modificationDate
        case .creation: creationDate
        case .lastOpened: lastOpenedDate
        }
    }
}

public struct LargeFileScanRequest: Sendable {
    public let roots: [FileScanRoot]
    public let minimumSizeBytes: UInt64
    public let maximumEntries: Int
    public let maximumResults: Int
    public let timeLimit: TimeInterval
    public let includeHidden: Bool

    public init(roots: [FileScanRoot], minimumSizeBytes: UInt64 = 1_000_000,
                maximumEntries: Int = 250_000, maximumResults: Int = 20_000,
                timeLimit: TimeInterval = 120, includeHidden: Bool = false) {
        self.roots = roots
        self.minimumSizeBytes = minimumSizeBytes
        self.maximumEntries = max(0, maximumEntries)
        self.maximumResults = max(0, maximumResults)
        self.timeLimit = timeLimit.isFinite ? max(0, timeLimit) : 120
        self.includeHidden = includeHidden
    }
}

public struct FileScanIssue: Hashable, Sendable {
    public let url: URL
    public let reason: String
    public init(url: URL, reason: String) { self.url = url; self.reason = reason }
}

/// `items` is an incremental batch, while counts and bounded issues are cumulative.
public struct LargeFileScanUpdate: Sendable {
    public let items: [LargeFileItem]
    public let visitedCount: Int
    public let issueCount: Int
    public let issues: [FileScanIssue]
    public let isFinished: Bool
    public let isCancelled: Bool
    public let isLimited: Bool

    public init(items: [LargeFileItem] = [], visitedCount: Int = 0, issueCount: Int = 0,
                issues: [FileScanIssue] = [], isFinished: Bool = false,
                isCancelled: Bool = false, isLimited: Bool = false) {
        self.items = items
        self.visitedCount = visitedCount
        self.issueCount = issueCount
        self.issues = issues
        self.isFinished = isFinished
        self.isCancelled = isCancelled
        self.isLimited = isLimited
    }
}

public enum LargeFileTimeBasis: String, CaseIterable, Identifiable, Sendable {
    case modification, creation, lastOpened
    public var id: String { rawValue }
}

public enum LargeFileTypeFilter: String, CaseIterable, Identifiable, Sendable {
    case all, video, archive, diskImage, application, other
    public var id: String { rawValue }

    public static func category(for item: LargeFileItem) -> Self {
        if item.kind == .application { return .application }
        switch item.url.pathExtension.lowercased() {
        case "mov", "mp4", "mkv", "avi", "m4v", "webm", "mpeg", "mpg": return .video
        case "zip", "gz", "bz2", "xz", "7z", "rar", "tar", "tgz": return .archive
        case "dmg", "iso", "img", "sparseimage", "vhd", "vhdx": return .diskImage
        default: return .other
        }
    }
}

public struct LargeFileFilter: Equatable, Sendable {
    public var minimumSizeBytes: UInt64
    public var olderThanDays: Int?
    public var timeBasis: LargeFileTimeBasis
    public var searchText: String
    public var rootID: String?
    public var type: LargeFileTypeFilter

    public init(minimumSizeBytes: UInt64 = 500_000_000, olderThanDays: Int? = nil,
                timeBasis: LargeFileTimeBasis = .modification, searchText: String = "",
                rootID: String? = nil, type: LargeFileTypeFilter = .all) {
        self.minimumSizeBytes = minimumSizeBytes
        self.olderThanDays = olderThanDays
        self.timeBasis = timeBasis
        self.searchText = searchText
        self.rootID = rootID
        self.type = type
    }

    public func matches(_ item: LargeFileItem, now: Date = Date()) -> Bool {
        guard item.sizeBytes >= minimumSizeBytes,
              matchesLocation(item),
              type == .all || LargeFileTypeFilter.category(for: item) == type else { return false }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.isEmpty || item.url.path.localizedStandardContains(query) else { return false }
        if let days = olderThanDays {
            guard days >= 0, let date = item.date(for: timeBasis),
                  date.timeIntervalSince1970.isFinite, now.timeIntervalSince1970.isFinite,
                  date <= now else { return false }
            // Dates are evidence for their own field only. Missing opening dates
            // never fall back to creation/modification or filesystem access dates.
            let duration = Double(days) * 86_400
            guard duration.isFinite, now.timeIntervalSince(date) >= duration else { return false }
        }
        return true
    }

    private func matchesLocation(_ item: LargeFileItem) -> Bool {
        guard let rootID else { return true }
        // The scanner walks overlapping roots once, assigning results to the
        // outer root. A selected child location must still show its descendants.
        // FileScanRoot IDs are canonical absolute paths; keep non-path IDs
        // compatible with injected providers without broadening their matches.
        guard rootID.hasPrefix("/") else { return item.rootID == rootID }
        let path = item.url.path
        let prefix = rootID == "/" ? "/" : rootID + "/"
        return path == rootID || path.hasPrefix(prefix)
    }

    public func apply(to items: [LargeFileItem], now: Date = Date()) -> [LargeFileItem] {
        items.filter { matches($0, now: now) }.sorted {
            if $0.sizeBytes != $1.sizeBytes { return $0.sizeBytes > $1.sizeBytes }
            return $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending
        }
    }
}
