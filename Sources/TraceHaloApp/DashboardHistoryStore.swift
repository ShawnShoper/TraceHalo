import Foundation

enum DashboardHistoryRetention: Int, CaseIterable, Identifiable, Codable, Sendable {
    case threeDays = 3
    case sevenDays = 7
    case fourteenDays = 14
    case thirtyDays = 30

    static let storageKey = "dashboardHistoryRetentionDays"
    static let defaultValue = DashboardHistoryRetention.threeDays

    var id: Int { rawValue }
    var duration: TimeInterval { TimeInterval(rawValue) * 24 * 60 * 60 }
}

struct DashboardHistoryLoadResult: Equatable, Sendable {
    let samples: [DashboardTelemetrySample]

    var lastPersistedAt: Date? { samples.last?.date }
}

protocol DashboardHistoryPersisting: Sendable {
    func load(
        retention: DashboardHistoryRetention,
        now: Date
    ) async -> DashboardHistoryLoadResult

    func record(
        _ sample: DashboardTelemetrySample,
        retention: DashboardHistoryRetention,
        now: Date
    ) async

    func updateRetention(
        _ retention: DashboardHistoryRetention,
        now: Date
    ) async -> DashboardHistoryLoadResult
}

struct DisabledDashboardHistoryStore: DashboardHistoryPersisting {
    func load(
        retention _: DashboardHistoryRetention,
        now _: Date
    ) async -> DashboardHistoryLoadResult {
        DashboardHistoryLoadResult(samples: [])
    }

    func record(
        _: DashboardTelemetrySample,
        retention _: DashboardHistoryRetention,
        now _: Date
    ) async {}

    func updateRetention(
        _: DashboardHistoryRetention,
        now _: Date
    ) async -> DashboardHistoryLoadResult {
        DashboardHistoryLoadResult(samples: [])
    }
}

actor DashboardHistoryStore: DashboardHistoryPersisting {
    static let persistenceSampleInterval: TimeInterval = 60
    static let maximumPersistedSampleCount = 43_200
    static let hardDirectoryByteLimit = 16 * 1_024 * 1_024

    private struct Archive: Codable {
        static let currentVersion = 1

        let version: Int
        let samples: [DashboardTelemetrySample]

        init(samples: [DashboardTelemetrySample]) {
            version = Self.currentVersion
            self.samples = samples
        }
    }

    private static let filePrefix = "dashboard-history-"
    private static let fileSuffix = ".plist"
    private let directoryURL: URL
    private let fileManager: FileManager
    private let maximumSampleCount: Int
    private let hardByteLimit: Int
    // Use the same day boundaries as the on-disk segments. Unchanged days
    // share their buffers across writes and need no new plist encoding.
    private typealias Segments = [Int64: [DashboardTelemetrySample]]
    private var cachedDays: Segments = [:]
    private var encodedDaySizes: [Int64: Int] = [:]
    private var hasLoaded = false

    init(
        directoryURL: URL = DashboardHistoryStore.defaultDirectoryURL(),
        fileManager: FileManager = .default,
        maximumSampleCount: Int = DashboardHistoryStore.maximumPersistedSampleCount,
        hardByteLimit: Int = DashboardHistoryStore.hardDirectoryByteLimit
    ) {
        self.directoryURL = directoryURL
        self.fileManager = fileManager
        self.maximumSampleCount = max(maximumSampleCount, 0)
        self.hardByteLimit = max(hardByteLimit, 0)
    }

    static func defaultDirectoryURL(fileManager: FileManager = .default) -> URL {
        let applicationSupport = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return applicationSupport
            .appendingPathComponent("TraceHalo", isDirectory: true)
            .appendingPathComponent("History", isDirectory: true)
    }

    func load(
        retention: DashboardHistoryRetention,
        now: Date
    ) async -> DashboardHistoryLoadResult {
        guard ensureDirectoryExists() else {
            cachedDays = [:]
            encodedDaySizes = [:]
            hasLoaded = true
            return DashboardHistoryLoadResult(samples: [])
        }

        let URLs = segmentURLs()
        var loadedSamples: [DashboardTelemetrySample] = []
        var invalidURLs: [URL] = []
        var acceptedBytes = 0

        // Read newest segments first so an unexpectedly large directory can
        // never displace the current valid history or cause unbounded startup I/O.
        for URL in URLs.reversed() {
            guard let fileSize = fileSize(at: URL), fileSize <= hardByteLimit else {
                invalidURLs.append(URL)
                continue
            }
            guard acceptedBytes <= hardByteLimit - fileSize else {
                invalidURLs.append(URL)
                continue
            }
            guard let archive = decodeArchive(at: URL) else {
                invalidURLs.append(URL)
                continue
            }
            acceptedBytes += fileSize
            loadedSamples.append(contentsOf: archive.samples)
        }

        invalidURLs.forEach(removeItemIfPresent)
        let cutoff = now.addingTimeInterval(-retention.duration)
        var byMinute: [Int64: DashboardTelemetrySample] = [:]
        for sample in loadedSamples where sample.date >= cutoff && sample.date <= now && Self.isValid(sample) {
            let minute = Self.minuteBucket(for: sample.date)
            if let existing = byMinute[minute], existing.date > sample.date { continue }
            byMinute[minute] = sample
        }
        let sorted = byMinute.values.sorted { $0.date < $1.date }
        apply(Dictionary(grouping: sorted) { Self.dayIndex(for: $0.date) }, rewriteAll: true)
        hasLoaded = true
        return history()
    }

    func record(
        _ sample: DashboardTelemetrySample,
        retention: DashboardHistoryRetention,
        now: Date
    ) async {
        if !hasLoaded {
            _ = await load(retention: retention, now: now)
        }

        let cutoff = now.addingTimeInterval(-retention.duration)
        var next = retainedDays(from: cutoff, through: now)
        if sample.date >= cutoff, sample.date <= now, Self.isValid(sample) {
            let day = Self.dayIndex(for: sample.date)
            let minute = Self.minuteBucket(for: sample.date)
            if var rows = next[day], let last = rows.last,
               Self.minuteBucket(for: last.date) >= minute,
               let index = rows.firstIndex(where: { Self.minuteBucket(for: $0.date) >= minute }) {
                // An out-of-order sample still replaces its own minute.
                if Self.minuteBucket(for: rows[index].date) == minute {
                    rows[index] = sample
                } else {
                    rows.insert(sample, at: index)
                }
                next[day] = rows
            } else {
                next[day, default: []].append(sample)
            }
        }
        apply(next)
    }

    func updateRetention(
        _ retention: DashboardHistoryRetention,
        now: Date
    ) async -> DashboardHistoryLoadResult {
        if !hasLoaded {
            return await load(retention: retention, now: now)
        }

        apply(retainedDays(from: now.addingTimeInterval(-retention.duration), through: now))
        return history()
    }

    private func history() -> DashboardHistoryLoadResult {
        DashboardHistoryLoadResult(samples: cachedDays.keys.sorted().flatMap { cachedDays[$0] ?? [] })
    }

    private func retainedDays(from cutoff: Date, through now: Date) -> Segments {
        var days: Segments = [:]
        for (day, rows) in cachedDays {
            guard let first = rows.first, let last = rows.last,
                  first.date <= now, last.date >= cutoff else { continue }
            if first.date >= cutoff && last.date <= now {
                days[day] = rows
            } else {
                let kept = rows.filter { $0.date >= cutoff && $0.date <= now }
                if !kept.isEmpty { days[day] = kept }
            }
        }
        return days
    }

    /// Apply the count cap before the byte cap, newest first. Only the
    /// newest day can be partially retained to fit the byte budget.
    private func apply(_ days: Segments, rewriteAll: Bool = false) {
        var next: Segments = [:]
        var sizes: [Int64: Int] = [:]
        var writes: [Int64: Data] = [:]
        var remainingCount = maximumSampleCount
        var remainingBytes = hardByteLimit
        for day in days.keys.sorted(by: >) {
            guard remainingCount > 0, remainingBytes > 0, var rows = days[day] else { break }
            if rows.count > remainingCount {
                rows = Array(rows.suffix(remainingCount))
            }
            let size: Int
            if !rewriteAll, let cachedSize = encodedDaySizes[day], rows == cachedDays[day] {
                guard cachedSize <= remainingBytes else { break }
                size = cachedSize
            } else {
                guard let data = encodedArchive(rows) else { return }
                if data.count > remainingBytes {
                    guard next.isEmpty else { break }
                    rows = largestFittingSuffix(of: rows)
                    guard !rows.isEmpty, let trimmed = encodedArchive(rows),
                          trimmed.count <= remainingBytes else { break }
                    next[day] = rows
                    sizes[day] = trimmed.count
                    writes[day] = trimmed
                    break
                }
                writes[day] = data
                size = data.count
            }
            next[day] = rows
            sizes[day] = size
            remainingCount -= rows.count
            remainingBytes -= size
        }

        let removed = cachedDays.keys.filter { next[$0] == nil }
        cachedDays = next
        encodedDaySizes = sizes
        guard rewriteAll || !writes.isEmpty || !removed.isEmpty, ensureDirectoryExists() else { return }
        for (day, data) in writes {
            try? data.write(to: segmentURL(for: day), options: .atomic)
        }
        if rewriteAll {
            for url in segmentURLs() {
                guard let day = dayIndex(from: url), next[day] != nil else {
                    removeItemIfPresent(url)
                    continue
                }
            }
        } else {
            for day in removed { removeItemIfPresent(segmentURL(for: day)) }
        }
    }

    private func largestFittingSuffix(
        of samples: [DashboardTelemetrySample]
    ) -> [DashboardTelemetrySample] {
        var lowerBound = 0
        var upperBound = samples.count
        var best: [DashboardTelemetrySample] = []

        while lowerBound <= upperBound {
            let candidateCount = (lowerBound + upperBound) / 2
            let candidate = Array(samples.suffix(candidateCount))
            let size = encodedArchive(candidate)?.count ?? Int.max
            if size <= hardByteLimit {
                best = candidate
                lowerBound = candidateCount + 1
            } else {
                upperBound = candidateCount - 1
            }
        }
        return best
    }

    private func encodedArchive(
        _ samples: [DashboardTelemetrySample]
    ) -> Data? {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try? encoder.encode(Archive(samples: samples))
    }

    private func decodeArchive(at URL: URL) -> Archive? {
        guard let data = try? Data(contentsOf: URL, options: .mappedIfSafe),
              let archive = try? PropertyListDecoder().decode(Archive.self, from: data),
              archive.version == Archive.currentVersion
        else {
            return nil
        }
        return archive
    }

    private func fileSize(at URL: URL) -> Int? {
        guard let values = try? URL.resourceValues(forKeys: [.fileSizeKey]),
              let fileSize = values.fileSize,
              fileSize >= 0
        else {
            return nil
        }
        return fileSize
    }

    private func ensureDirectoryExists() -> Bool {
        do {
            try fileManager.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
            return true
        } catch {
            return false
        }
    }

    private func segmentURLs() -> [URL] {
        let URLs = (try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return URLs
            .filter {
                $0.lastPathComponent.hasPrefix(Self.filePrefix)
                    && $0.lastPathComponent.hasSuffix(Self.fileSuffix)
            }
            .sorted {
                (dayIndex(from: $0) ?? .min) < (dayIndex(from: $1) ?? .min)
            }
    }

    private func segmentURL(for day: Int64) -> URL {
        directoryURL.appendingPathComponent(
            "\(Self.filePrefix)\(day)\(Self.fileSuffix)",
            isDirectory: false
        )
    }

    private func dayIndex(from URL: URL) -> Int64? {
        let name = URL.lastPathComponent
        guard name.hasPrefix(Self.filePrefix), name.hasSuffix(Self.fileSuffix) else {
            return nil
        }
        let start = name.index(name.startIndex, offsetBy: Self.filePrefix.count)
        let end = name.index(name.endIndex, offsetBy: -Self.fileSuffix.count)
        return Int64(name[start ..< end])
    }

    private func removeItemIfPresent(_ URL: URL) {
        try? fileManager.removeItem(at: URL)
    }

    private static func minuteBucket(for date: Date) -> Int64 {
        Int64(floor(date.timeIntervalSince1970 / persistenceSampleInterval))
    }

    private static func dayIndex(for date: Date) -> Int64 {
        Int64(floor(date.timeIntervalSince1970 / (24 * 60 * 60)))
    }

    private static func isValid(_ sample: DashboardTelemetrySample) -> Bool {
        let networkRates = [
            sample.networkReceivedBytesPerSecond,
            sample.networkSentBytesPerSecond
        ].compactMap { $0 }
        guard (0 ... 100).contains(sample.cpuPercent),
              (0 ... 100).contains(sample.memoryPressurePercent),
              networkRates.allSatisfy({ $0.isFinite && $0 >= 0 })
        else {
            return false
        }

        let optionalPercentages = [sample.gpuPercent, sample.storageUsedPercent]
        guard optionalPercentages.allSatisfy({ value in
            value.map { $0.isFinite && (0 ... 100).contains($0) } ?? true
        }) else {
            return false
        }

        return sample.temperatureCelsius.map(\.isFinite) ?? true
    }
}
