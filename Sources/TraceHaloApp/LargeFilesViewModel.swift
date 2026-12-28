import Foundation
import Observation
import TraceHaloCore

@MainActor
@Observable
final class LargeFilesViewModel {
    enum ScanState: Equatable { case idle, scanning, complete, cancelled, limited }
    struct TrashReview {
        let items: [LargeFileItem]
        let roots: [FileScanRoot]
    }
    typealias Scan = @Sendable (LargeFileScanRequest) -> AsyncStream<LargeFileScanUpdate>
    typealias Trash = @Sendable ([LargeFileItem], [FileScanRoot]) async -> LargeFileTrashResult

    private(set) var roots: [FileScanRoot]
    private(set) var items: [LargeFileItem] = []
    private(set) var visibleItems: [LargeFileItem] = []
    private(set) var selectedIDs: Set<String> = []
    var inspectedID: String?
    var filter = LargeFileFilter() { didSet { refreshVisibleItems() } }
    private(set) var scanState: ScanState = .idle
    private(set) var visitedCount = 0
    private(set) var issueCount = 0
    private(set) var issues: [FileScanIssue] = []
    private(set) var pendingReview: TrashReview?
    private(set) var isTrashing = false
    private(set) var trashResult: LargeFileTrashResult?
    private(set) var operationRevision = 0
    let isPreview: Bool
    @ObservationIgnored private let scan: Scan
    @ObservationIgnored private let trash: Trash
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt = 0
    @ObservationIgnored private var removedApplicationPaths = Set<String>()

    init(roots: [FileScanRoot]? = nil, isPreview: Bool = false,
         scan: @escaping Scan = { LargeFileScanner().updates(for: $0) },
         trash: @escaping Trash = { await LargeFileTrashExecutor().execute(items: $0, roots: $1) },
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.roots = roots ?? Self.defaultRoots()
        self.isPreview = isPreview
        self.scan = scan
        self.trash = trash
        self.now = now
    }

    deinit { scanTask?.cancel() }

    var isScanning: Bool { scanState == .scanning }
    var inspectedItem: LargeFileItem? { visibleItems.first { $0.id == inspectedID } }
    var selectedItems: [LargeFileItem] { visibleItems.filter { $0.canTrash && selectedIDs.contains($0.id) } }
    var selectedBytes: UInt64 { Self.totalBytes(selectedItems) }
    var selectableItems: [LargeFileItem] { visibleItems.filter(\.canTrash) }
    var allVisibleSelected: Bool {
        !selectableItems.isEmpty && selectableItems.allSatisfy { selectedIDs.contains($0.id) }
    }
    var canReviewTrash: Bool { !isScanning && !isTrashing && !selectedItems.isEmpty }

    static func defaultRoots(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [FileScanRoot] {
        [
            FileScanRoot(url: home.appendingPathComponent("Downloads"), name: "下载"),
            FileScanRoot(url: home.appendingPathComponent("Documents"), name: "文稿"),
            FileScanRoot(url: home.appendingPathComponent("Movies"), name: "影片"),
            FileScanRoot(url: home.appendingPathComponent("Desktop"), name: "桌面")
        ]
    }

    func setRoots(_ newRoots: [FileScanRoot]) {
        guard !isTrashing else { return }
        cancelScan()
        var seen = Set<String>()
        roots = newRoots.filter { seen.insert($0.id).inserted }
        items = []; selectedIDs = []; inspectedID = nil
        removedApplicationPaths = []
        pendingReview = nil; trashResult = nil
        visitedCount = 0; issueCount = 0; issues = []; scanState = .idle
        filter.rootID = nil
        refreshVisibleItems()
    }

    func startScan() {
        guard !isPreview, !isTrashing, !roots.isEmpty else { return }
        cancelScan()
        generation &+= 1
        let requestGeneration = generation
        let request = LargeFileScanRequest(roots: roots, minimumSizeBytes: 1_000_000)
        items = []; selectedIDs = []; inspectedID = nil
        removedApplicationPaths = []
        pendingReview = nil; trashResult = nil
        visitedCount = 0; issueCount = 0; issues = []
        scanState = .scanning
        refreshVisibleItems()
        let updates = scan(request)
        scanTask = Task { [weak self] in
            for await update in updates {
                guard !Task.isCancelled, let self, self.generation == requestGeneration else { return }
                self.receive(update)
            }
            guard !Task.isCancelled, let self, self.generation == requestGeneration else { return }
            // A stream that ended without a final event is not a complete scan.
            if self.scanState == .scanning { self.scanState = .cancelled }
            self.scanTask = nil
        }
    }

    func cancelScan() {
        generation &+= 1
        scanTask?.cancel(); scanTask = nil
        if isScanning { scanState = .cancelled }
    }

    private func receive(_ update: LargeFileScanUpdate) {
        if !update.items.isEmpty {
            var ids = Set(items.map(\.id))
            items.append(contentsOf: update.items.filter {
                !($0.kind == .application && removedApplicationPaths.contains($0.url.standardizedFileURL.path))
                    && ids.insert($0.id).inserted
            })
            refreshVisibleItems()
        }
        visitedCount = update.visitedCount
        issueCount = update.issueCount
        issues = update.issues
        if update.isCancelled { scanState = .cancelled }
        else if update.isLimited { scanState = .limited }
        else if update.isFinished { scanState = .complete }
    }

    func toggleSelection(_ item: LargeFileItem) {
        guard !isScanning, !isTrashing, item.canTrash, visibleItems.contains(where: { $0.id == item.id }) else { return }
        pendingReview = nil
        if !selectedIDs.insert(item.id).inserted { selectedIDs.remove(item.id) }
        inspectedID = item.id
    }

    func toggleAllVisible() {
        guard !isScanning, !isTrashing else { return }
        pendingReview = nil
        selectedIDs = allVisibleSelected ? [] : Set(selectableItems.map(\.id))
    }

    func clearSelection() {
        guard !isTrashing else { return }
        selectedIDs = []; pendingReview = nil
    }

    private func refreshVisibleItems() {
        visibleItems = filter.apply(to: items, now: now())
        selectedIDs.formIntersection(Set(visibleItems.filter(\.canTrash).map(\.id)))
        if !visibleItems.contains(where: { $0.id == inspectedID }) { inspectedID = nil }
        pendingReview = nil
    }

    func requestTrashReview() {
        guard canReviewTrash else { return }
        pendingReview = TrashReview(items: selectedItems, roots: roots)
    }

    func cancelTrashReview() { pendingReview = nil }

    func applicationWasRemoved(at url: URL) {
        let path = url.standardizedFileURL.path
        removedApplicationPaths.insert(path)
        items.removeAll { $0.kind == .application && $0.url.standardizedFileURL.path == path }
        refreshVisibleItems()
    }

    func confirmTrash() async {
        guard !isPreview, !isScanning, !isTrashing, let review = pendingReview else { return }
        pendingReview = nil; isTrashing = true
        let result = await trash(review.items, review.roots)
        let moved = Set(result.movedIDs)
        items.removeAll { moved.contains($0.id) }
        selectedIDs.subtract(moved)
        isTrashing = false
        refreshVisibleItems()
        trashResult = result
        operationRevision &+= 1
    }

    static func totalBytes(_ items: [LargeFileItem]) -> UInt64 {
        items.reduce(0) { result, item in
            let sum = result.addingReportingOverflow(item.sizeBytes)
            return sum.overflow ? UInt64.max : sum.partialValue
        }
    }

    static func previewFixture() -> LargeFilesViewModel {
        let home = URL(fileURLWithPath: "/Users/demo")
        let clock = ISO8601DateFormatter().date(from: "2026-11-27T04:00:00Z")!
        let model = LargeFilesViewModel(roots: defaultRoots(home: home), isPreview: true, now: { clock })
        let rows: [(String, String, UInt64, String, String?)] = [
            ("Movies", "旅行素材.mov", 4_800_000_000, "2025-12-10", "2026-01-08"),
            ("Documents", "归档备份.zip", 3_200_000_000, "2025-11-05", nil),
            ("Downloads", "系统安装镜像.dmg", 1_600_000_000, "2026-02-15", "2026-02-16"),
            ("Documents", "项目素材.zip", 1_400_000_000, "2026-03-04", "2026-04-03"),
            ("Downloads", "设计资源.zip", 860_000_000, "2026-03-02", nil),
            ("Movies", "项目录屏.mp4", 720_000_000, "2026-04-11", "2026-04-13")
        ]
        func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value + "T04:00:00Z")! }
        model.items = rows.enumerated().map { index, row in
            let parent = row.0.hasPrefix("/") ? URL(fileURLWithPath: row.0) : home.appendingPathComponent(row.0)
            let modified = date(row.3)
            return LargeFileItem(url: parent.appendingPathComponent(row.1), rootID: parent.path,
                kind: row.1.hasSuffix(".app") ? .application : .file,
                sizeBytes: row.2, allocatedBytes: row.2,
                creationDate: row.1 == "归档备份.zip" ? date("2025-11-01") : modified,
                modificationDate: modified, lastOpenedDate: row.4.map(date),
                identity: LargeFileIdentity(device: 0, inode: UInt64(index + 1), size: row.2,
                    mtimeSeconds: Int64(modified.timeIntervalSince1970), mtimeNanoseconds: 0,
                    ctimeSeconds: Int64(modified.timeIntervalSince1970), ctimeNanoseconds: 0))
        }
        model.filter.olderThanDays = 180
        model.scanState = .complete; model.visitedCount = 846
        model.inspectedID = model.items[1].id
        model.selectedIDs = [model.items[1].id]
        return model
    }
}
