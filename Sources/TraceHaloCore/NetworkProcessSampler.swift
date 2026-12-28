import Darwin
import Foundation

/// Per-process traffic for one interval. A missing rate needs a fresh baseline.
public struct NetworkProcessRate: Identifiable, Equatable, Sendable {
    public let id: Int32
    public let name: String
    public let applicationPath: String?
    public let download: Double?
    public let upload: Double?
    public var total: Double? {
        guard let download, let upload else { return nil }
        return download + upload
    }

    public init(id: Int32, name: String, applicationPath: String?, download: Double?, upload: Double?) {
        self.id = id
        self.name = name
        self.applicationPath = applicationPath
        self.download = download
        self.upload = upload
    }
}

/// Run from a utility task. A short-lived, summary-only read avoids retaining
/// sockets, endpoints, or a live child process between refreshes.
public struct NetworkProcessSampler: Sendable {
    struct Identity: Equatable, Sendable {
        let startedAt: UInt64?
        let applicationPath: String?
    }

    private struct Counter: Sendable {
        let name: String
        let identity: Identity
        let received: UInt64
        let sent: UInt64
    }

    enum ReadError: Error { case invalidOutput }
    private var previous: [Int32: Counter] = [:]
    private var previousTime: ContinuousClock.Instant?

    public init() {}

    public mutating func sample() throws -> [NetworkProcessRate]? {
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        command.arguments = ["-P", "-n", "-x", "-L", "1", "-t", "external", "-J", "bytes_in,bytes_out"]
        let data = try ProcessOutputReader.read(from: command, timeout: 3)
        try Task.checkCancellation()
        return try consume(data, at: .now, identity: Self.identity)
    }

    /// A nil result is a fresh baseline. New processes and counter resets need
    /// a second reading too. Never show a startup burst after sleep or failure.
    mutating func consume(
        _ data: Data, at time: ContinuousClock.Instant,
        identity: (Int32) -> Identity
    ) throws -> [NetworkProcessRate]? {
        let current = try Self.parse(data, identity: identity)
        defer { previous = current; previousTime = time }
        guard let previousTime else { return nil }
        let duration = previousTime.duration(to: time)
        guard duration > .zero, duration <= .seconds(10) else { return nil }
        let parts = duration.components
        let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        return current.map { pid, counter in
            var download: Double?
            var upload: Double?
            if let old = previous[pid], old.name == counter.name, old.identity == counter.identity,
               counter.received >= old.received, counter.sent >= old.sent {
                download = Double(counter.received - old.received) / seconds
                upload = Double(counter.sent - old.sent) / seconds
            }
            return NetworkProcessRate(
                id: pid, name: counter.name, applicationPath: counter.identity.applicationPath,
                download: download, upload: upload
            )
        }
    }

    private static func parse(_ data: Data, identity: (Int32) -> Identity) throws -> [Int32: Counter] {
        var lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).makeIterator()
        guard let first = lines.next() else { throw ReadError.invalidOutput }
        let header = fields(first)
        guard let input = header.firstIndex(of: "bytes_in"), let output = header.firstIndex(of: "bytes_out"),
              input != output, min(input, output) > 0, max(input, output) == header.count - 1,
              abs(input - output) == 1 else { throw ReadError.invalidOutput }

        var rows: [Int32: Counter] = [:]
        var hasData = false
        while let line = lines.next() {
            hasData = true
            // nettop may put a timestamp before the unnamed process column.
            // Read the two requested fields from the right, preserving commas
            // and dots in process names (the PID follows the final dot).
            let columns = fields(line)
            guard columns.count >= header.count else { continue }
            let values = columns.count - 2
            let label = columns[(header.count - 3)..<values].joined(separator: ",")
                .trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            guard let dot = label.lastIndex(of: "."), dot != label.startIndex,
                  let pid = Int32(label[label.index(after: dot)...]), pid > 0,
                  let received = UInt64(columns[values + (input < output ? 0 : 1)]),
                  let sent = UInt64(columns[values + (output < input ? 0 : 1)]) else { continue }
            rows[pid] = Counter(name: String(label[..<dot]), identity: identity(pid),
                                received: received, sent: sent)
        }
        guard !hasData || !rows.isEmpty else { throw ReadError.invalidOutput }
        return rows
    }

    private static func fields(_ line: Substring) -> [Substring] {
        let value = line.last == "," ? line.dropLast() : line
        return value.split(separator: ",", omittingEmptySubsequences: false)
    }

    private static func identity(_ pid: Int32) -> Identity {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        let startedAt = result == size ? info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec : nil
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = buffer.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
        let path = length > 0 ? String(decoding: buffer.prefix(Int(length)), as: UTF8.self) : ""
        return Identity(startedAt: startedAt, applicationPath: enclosingApplication(of: path))
    }

    public static func enclosingApplication(of path: String) -> String? {
        // Helpers often live in a second .app inside the main app's Frameworks.
        guard path.hasPrefix("/"), let range = path.range(of: ".app/Contents/", options: .caseInsensitive)
        else { return nil }
        return String(path[..<range.lowerBound]) + path[range.lowerBound...].prefix(4)
    }
}
