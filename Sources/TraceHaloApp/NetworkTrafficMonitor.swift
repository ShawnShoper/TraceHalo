import AppKit
import Foundation
import Observation
import TraceHaloCore

struct NetworkRunningApplication: Hashable, Sendable {
    let pid: Int32
    let name: String
    let path: String
    let launchDate: Date?

    @MainActor
    static func read(from workspace: NSWorkspace) -> Set<Self> {
        Set(workspace.runningApplications.compactMap { app in
            guard !app.isTerminated, app.processIdentifier > 0, let bundle = app.bundleURL,
                  bundle.pathExtension.lowercased() == "app" else { return nil }
            let path = bundle.standardizedFileURL.path
            // An embedded helper can register with the workspace as its own
            // application. Attribute its traffic to the enclosing app instead.
            guard NetworkProcessSampler.enclosingApplication(of: path + "/Contents/") == path else { return nil }
            return Self(pid: app.processIdentifier, name: app.localizedName ?? bundle.deletingPathExtension().lastPathComponent,
                        path: path, launchDate: app.launchDate)
        })
    }
}

struct NetworkTrafficGroup: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let applicationPath: String?
    let processes: [NetworkProcessRate]
    let download: Double?
    let upload: Double?
    var total: Double? {
        guard let download, let upload else { return nil }
        return download + upload
    }

    private init(id: String, name: String, applicationPath: String?, processes: [NetworkProcessRate],
                 unreportedRate: Double? = nil) {
        self.id = id
        self.name = name
        self.applicationPath = applicationPath
        self.processes = processes.sorted { $0.id < $1.id }
        download = Self.sum(processes.compactMap(\.download)) ?? unreportedRate
        upload = Self.sum(processes.compactMap(\.upload)) ?? unreportedRate
    }

    private static func sum(_ rates: [Double]) -> Double? {
        rates.isEmpty ? nil : rates.reduce(0, +)
    }

    /// Use the sampled executable paths to group traffic without a running-app inventory.
    static func sampled(_ rates: [NetworkProcessRate]) -> [Self] {
        Dictionary(grouping: rates) { $0.applicationPath ?? processID($0) }.compactMap { id, processes in
            guard let process = processes.first else { return nil }
            let name = process.applicationPath.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
                ?? process.name
            return Self(id: id, name: name, applicationPath: process.applicationPath, processes: processes)
        }.sorted { $0.id < $1.id }
    }

    func withoutSample(samplingSucceeded: Bool) -> Self {
        // The app can remain in the session even when its old process IDs are gone.
        Self(id: id, name: name, applicationPath: applicationPath, processes: [],
             unreportedRate: samplingSucceeded ? 0 : nil)
    }

    private static func processID(_ rate: NetworkProcessRate) -> String {
        "pid-\(rate.id)-\(rate.name)"
    }

    static func group(_ rates: [NetworkProcessRate], applications: Set<NetworkRunningApplication>,
                      settled: Set<NetworkRunningApplication>) -> [Self] {
        let appsByPath = Dictionary(grouping: applications, by: \.path)
        let appPathsByPID = Dictionary(applications.map { ($0.pid, $0.path) }, uniquingKeysWith: { first, _ in first })
        // An executable path can differ from the workspace URL, for example
        // behind a symlink. A main-process PID gives us the path alias for helpers.
        var aliases: [String: String] = [:]
        for rate in rates {
            if let appPath = appPathsByPID[rate.id], let networkPath = rate.applicationPath {
                aliases[networkPath] = appPath
            }
        }
        var appRates: [String: [NetworkProcessRate]] = [:]
        var groups: [Self] = []
        for rate in rates {
            let appPath = appPathsByPID[rate.id] ?? rate.applicationPath.flatMap { path in
                aliases[path] ?? (appsByPath[path] == nil ? nil : path)
            }
            if let appPath {
                appRates[appPath, default: []].append(rate)
            } else {
                groups.append(Self(id: processID(rate), name: rate.name, applicationPath: nil, processes: [rate]))
            }
        }
        for (path, instances) in appsByPath {
            var processes = appRates[path, default: []]
            let sampledPIDs = Set(processes.map(\.id))
            for app in instances where !sampledPIDs.contains(app.pid) {
                let rate: Double? = settled.contains(app) ? 0 : nil
                processes.append(.init(id: app.pid, name: app.name, applicationPath: path, download: rate, upload: rate))
            }
            let name = instances.min { $0.pid < $1.pid }?.name ?? URL(fileURLWithPath: path).lastPathComponent
            groups.append(Self(id: path, name: name, applicationPath: path, processes: processes))
        }
        return groups.sorted { $0.id < $1.id }
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || name.localizedStandardContains(query) || processes.contains {
            $0.name.localizedStandardContains(query) || String($0.id).contains(query)
        }
    }
}

struct NetworkTrafficSession {
    private var observed: [String: NetworkTrafficGroup] = [:]

    mutating func rows(for current: [NetworkTrafficGroup], samplingSucceeded: Bool) -> [NetworkTrafficGroup] {
        if samplingSucceeded {
            for group in current where (group.total ?? 0) > 0 {
                observed[group.id] = group.withoutSample(samplingSucceeded: false)
            }
        }
        let byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        return observed.values.map { group in
            if samplingSucceeded, let latest = byID[group.id] { return latest }
            return group.withoutSample(samplingSucceeded: samplingSucceeded)
        }.sorted { $0.id < $1.id }
    }
}

struct NetworkTrafficSort: Equatable {
    enum Column: String, CaseIterable, Identifiable {
        case name = "应用与进程"
        case download = "下载"
        case upload = "上传"
        case total = "总速率"
        var id: Self { self }
    }

    var column: Column = .total
    var ascending = false

    mutating func select(_ newColumn: Column) {
        ascending = column == newColumn ? !ascending : newColumn == .name
        column = newColumn
    }

    func ranked(_ groups: [NetworkTrafficGroup], query: String = "", activeOnly: Bool = true) -> [NetworkTrafficGroup] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return groups.filter { (!activeOnly || ($0.total ?? 0) > 0) && $0.matches(search) }
            .sorted { a, b in
                let order = compare(a.name, a.download, a.upload, b.name, b.download, b.upload)
                if order != .orderedSame { return order == .orderedAscending }
                let byName = a.name.localizedStandardCompare(b.name)
                if byName != .orderedSame { return byName == .orderedAscending }
                return a.id < b.id
            }
    }

    func sortedProcesses(_ group: NetworkTrafficGroup) -> [NetworkProcessRate] {
        group.processes.sorted { a, b in
            let order = compare(a.name, a.download, a.upload, b.name, b.download, b.upload)
            if order != .orderedSame { return order == .orderedAscending }
            return a.id < b.id
        }
    }

    private func compare(_ name: String, _ down: Double?, _ up: Double?,
                         _ otherName: String, _ otherDown: Double?, _ otherUp: Double?) -> ComparisonResult {
        let order: ComparisonResult
        switch column {
        case .name:
            order = name.localizedStandardCompare(otherName)
        case .download, .upload, .total:
            let a = rate(down: down, up: up)
            let b = rate(down: otherDown, up: otherUp)
            // Pending rates always follow measured rates, in either sort direction.
            guard let a else { return b == nil ? .orderedSame : .orderedDescending }
            guard let b else { return .orderedAscending }
            if a == b { return .orderedSame }
            order = a < b ? .orderedAscending : .orderedDescending
        }
        if ascending || order == .orderedSame { return order }
        return order == .orderedAscending ? .orderedDescending : .orderedAscending
    }

    private func rate(down: Double?, up: Double?) -> Double? {
        switch column {
        case .name: return nil
        case .download: return down
        case .upload: return up
        case .total:
            guard let down, let up else { return nil }
            return down + up
        }
    }
}

@MainActor
@Observable
final class NetworkTrafficMonitor {
    enum Phase: Equatable, Sendable {
        case sampling
        case unavailable
        case ready
    }

    struct State: Equatable, Sendable {
        let phase: Phase
        let currentGroups: [NetworkTrafficGroup]
        let seenGroups: [NetworkTrafficGroup]
        let runningGroups: [NetworkTrafficGroup]
        let lastSampledAt: Date?

        static let sampling = Self(phase: .sampling, currentGroups: [], seenGroups: [], runningGroups: [], lastSampledAt: nil)
        static let unavailable = Self(phase: .unavailable, currentGroups: [], seenGroups: [], runningGroups: [], lastSampledAt: nil)

        func cachedSampleTime(now: Date = .now) -> Date? {
            guard let lastSampledAt else { return nil }
            let age = now.timeIntervalSince(lastSampledAt)
            return phase != .ready || age < 0 || age > 8 ? lastSampledAt : nil
        }

        static let fixture: Self = {
            let apps: Set<NetworkRunningApplication> = [
                .init(pid: 154, name: "Safari", path: "/Applications/Safari.app", launchDate: nil),
                .init(pid: 411, name: "Photos", path: "/System/Applications/Photos.app", launchDate: nil),
                .init(pid: 289, name: "Music", path: "/System/Applications/Music.app", launchDate: nil),
                .init(pid: 329, name: "Mail", path: "/System/Applications/Mail.app", launchDate: nil),
                .init(pid: 506, name: "Calendar", path: "/System/Applications/Calendar.app", launchDate: nil),
            ]
            let rates: [NetworkProcessRate] = [
                .init(id: 154, name: "Safari", applicationPath: "/Applications/Safari.app", download: 1_530_000, upload: 23_400),
                .init(id: 172, name: "Safari Helper", applicationPath: "/Applications/Safari.app", download: 800_000, upload: 16_400),
                .init(id: 411, name: "Photos", applicationPath: "/System/Applications/Photos.app", download: 84_000, upload: 298_000),
                .init(id: 289, name: "Music", applicationPath: "/System/Applications/Music.app", download: 236_000, upload: 512),
                .init(id: 329, name: "Mail", applicationPath: "/System/Applications/Mail.app", download: 132_000, upload: 22_688),
                .init(id: 102, name: "nsurlsessiond", applicationPath: nil, download: 58_000, upload: 3_000),
                .init(id: 196, name: "mDNSResponder", applicationPath: nil, download: 0, upload: 0),
            ]
            let current = NetworkTrafficGroup.sampled(rates)
            var session = NetworkTrafficSession()
            return Self(phase: .ready, currentGroups: current,
                        seenGroups: session.rows(for: current, samplingSucceeded: true),
                        runningGroups: NetworkTrafficGroup.group(rates, applications: apps, settled: apps),
                        lastSampledAt: nil)
        }()
    }

    struct Cadence: Sendable {
        let visible: Duration
        let background: Duration
        let retry: Duration

        static let standard = Self(visible: .seconds(2), background: .seconds(5), retry: .seconds(5))
    }

    private enum Reading: Sendable {
        case baseline
        case interval([NetworkProcessRate])
        case failed
    }

    private(set) var state = State.sampling
    @ObservationIgnored private let workspace: NSWorkspace?
    @ObservationIgnored private let cadence: Cadence
    @ObservationIgnored private let sample: @Sendable (inout NetworkProcessSampler) throws -> [NetworkProcessRate]?
    @ObservationIgnored private var applications = Set<NetworkRunningApplication>()
    @ObservationIgnored private var applicationsObservation: NSKeyValueObservation?
    @ObservationIgnored private var previousSampleApps = Set<NetworkRunningApplication>()
    @ObservationIgnored private var settledApps = Set<NetworkRunningApplication>()
    @ObservationIgnored private var rates: [NetworkProcessRate] = []
    @ObservationIgnored private var session = NetworkTrafficSession()
    @ObservationIgnored private var consumers: [UUID: Bool] = [:]
    @ObservationIgnored private var isMonitoring = false
    @ObservationIgnored private var baselineGeneration: UInt = 0
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var sampleDelay: Task<Void, Never>?
    @ObservationIgnored private var worker: Task<Void, Never>?

    private var needsRunningApplications: Bool { isMonitoring && consumers.values.contains(true) }
    private var samplingContext: (generation: UInt, applications: Set<NetworkRunningApplication>) {
        (baselineGeneration, applications)
    }

    init(workspace: NSWorkspace? = .shared, cadence: Cadence = .standard,
         sample: @escaping @Sendable (inout NetworkProcessSampler) throws -> [NetworkProcessRate]? = { try $0.sample() }) {
        self.workspace = workspace
        self.cadence = cadence
        self.sample = sample
    }

    isolated deinit {
        worker?.cancel()
        sampleDelay?.cancel()
        removeWakeObserver()
    }

    func start() {
        guard !isMonitoring else { return }
        isMonitoring = true
        wakeObserver = workspace?.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshAfterWake() }
        }
        if needsRunningApplications { watchApplications() }
        beginSamplingIfNeeded()
    }

    func stop() {
        guard isMonitoring else { return }
        isMonitoring = false
        worker?.cancel()
        sampleDelay?.cancel()
        removeWakeObserver()
        stopWatchingApplications()
        publishState(phase: .sampling)
    }

    private func removeWakeObserver() {
        if let wakeObserver { workspace?.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
    }

    // Visibility controls sampling frequency and whether to read the full app inventory.
    func setVisible(_ visible: Bool, for id: UUID, includesRunningApplications: Bool = false) {
        let hadVisibleViews = !consumers.isEmpty
        let hadInventory = needsRunningApplications
        if visible {
            guard consumers[id] != includesRunningApplications else { return }
            consumers[id] = includesRunningApplications
        } else {
            guard consumers.removeValue(forKey: id) != nil else { return }
        }

        if hadInventory != needsRunningApplications {
            if needsRunningApplications {
                watchApplications()
            } else {
                stopWatchingApplications()
            }
            publishState(phase: state.phase)
        }
        let hasVisibleViews = !consumers.isEmpty
        if hadVisibleViews != hasVisibleViews { sampleDelay?.cancel() }
    }

    func refreshAfterWake() {
        guard isMonitoring else { return }
        baselineGeneration &+= 1
        previousSampleApps = []
        publishState(phase: .sampling)
        sampleDelay?.cancel()
    }

    private func beginSamplingIfNeeded() {
        // Also wait for a cancelled worker to finish cleaning up its child command.
        guard isMonitoring, worker == nil else { return }
        worker = Task.detached(priority: .utility) { [weak self, sample] in
            var sampler = NetworkProcessSampler()
            var generation: UInt?
            while !Task.isCancelled {
                guard let context = await self?.samplingContext else { return }
                if generation != context.generation {
                    sampler = NetworkProcessSampler()
                    generation = context.generation
                }
                let startedAt = ContinuousClock.now
                let reading: Reading
                do {
                    if let rates = try sample(&sampler) {
                        reading = .interval(rates)
                    } else {
                        reading = .baseline
                    }
                } catch is CancellationError {
                    break
                } catch {
                    sampler = NetworkProcessSampler()
                    reading = .failed
                }
                await self?.publish(reading, beforeRead: context.applications, generation: context.generation)
                await self?.waitForNextSample(after: startedAt, reading: reading, generation: context.generation)
            }
            await self?.workerFinished()
        }
    }

    private func waitForNextSample(after startedAt: ContinuousClock.Instant, reading: Reading, generation: UInt) async {
        while !Task.isCancelled, isMonitoring, generation == baselineGeneration {
            let interval: Duration
            switch reading {
            case .baseline: interval = cadence.visible
            case .failed: interval = cadence.retry
            case .interval: interval = consumers.isEmpty ? cadence.background : cadence.visible
            }
            let deadline = startedAt.advanced(by: interval)
            guard deadline > .now else { return }
            let delay = Task<Void, Never> {
                try? await Task.sleep(until: deadline, clock: .continuous)
            }
            sampleDelay = delay
            await delay.value
            sampleDelay = nil
        }
    }

    private func workerFinished() {
        worker = nil
        beginSamplingIfNeeded()
    }

    private func watchApplications() {
        applicationsObservation = workspace?.observe(\.runningApplications, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.refreshApplications() }
        }
        refreshApplications()
    }

    private func stopWatchingApplications() {
        applicationsObservation?.invalidate()
        applicationsObservation = nil
        applications = []
        previousSampleApps = []
        settledApps = []
    }

    private func refreshApplications() {
        guard let workspace, needsRunningApplications else { return }
        updateApplications(NetworkRunningApplication.read(from: workspace))
    }

    func updateApplications(_ current: Set<NetworkRunningApplication>) {
        guard needsRunningApplications, current != applications else { return }
        rates = Self.discardExitedRates(rates, before: applications, current: current)
        settledApps.formIntersection(current)
        previousSampleApps.formIntersection(current)
        applications = current
        publishState(phase: state.phase)
    }

    private func publish(_ reading: Reading, beforeRead: Set<NetworkRunningApplication>, generation: UInt) {
        guard !Task.isCancelled, isMonitoring, generation == baselineGeneration else { return }
        // Reconcile at the sampling cadence as well as on workspace changes.
        refreshApplications()
        let previousInventory = needsRunningApplications ? beforeRead : []
        let currentSampleApps = previousInventory.intersection(applications)
        switch reading {
        case .baseline:
            previousSampleApps = currentSampleApps
            publishState(phase: .sampling)
        case let .interval(sampled):
            rates = Self.discardExitedRates(sampled, before: previousInventory, current: applications)
            // An app that was present for both samples and has no reported
            // traffic is idle. A newly launched app still needs its baseline.
            settledApps = previousSampleApps.intersection(currentSampleApps)
            previousSampleApps = currentSampleApps
            publishState(phase: .ready, sampledAt: .now)
        case .failed:
            previousSampleApps = []
            publishState(phase: .unavailable)
        }
    }

    private func publishState(phase: Phase, sampledAt: Date? = nil) {
        let lastSampledAt = sampledAt ?? state.lastSampledAt
        let current = NetworkTrafficGroup.sampled(rates)
        let seen = session.rows(for: current, samplingSucceeded: lastSampledAt != nil)
        let running = needsRunningApplications
            ? NetworkTrafficGroup.group(rates, applications: applications, settled: settledApps)
            : []
        let update = State(phase: phase, currentGroups: current, seenGroups: seen, runningGroups: running,
                           lastSampledAt: lastSampledAt)
        if state != update { state = update }
    }

    nonisolated static func discardExitedRates(
        _ rates: [NetworkProcessRate], before: Set<NetworkRunningApplication>, current: Set<NetworkRunningApplication>
    ) -> [NetworkProcessRate] {
        let exited = before.subtracting(current)
        guard !exited.isEmpty else { return rates }
        let exitedPIDs = Set(exited.map(\.pid))
        let survivingPaths = Set(before.intersection(current).map(\.path))
        let stalePaths = Set(exited.map(\.path)).subtracting(survivingPaths)
        let staleMainPIDs = Set(exited.filter { stalePaths.contains($0.path) }.map(\.pid))
        let staleAliases = Set(rates.compactMap { staleMainPIDs.contains($0.id) ? $0.applicationPath : nil })
        return rates.filter { rate in
            !exitedPIDs.contains(rate.id)
                && rate.applicationPath.map { !stalePaths.contains($0) && !staleAliases.contains($0) } != false
        }
    }
}
