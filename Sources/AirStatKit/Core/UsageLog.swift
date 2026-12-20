import Foundation

/// One forever-kept sample of the three loads the user asked to keep.
///
/// Missing GPU or memory is stored as NaN rather than zero, so a later lookup can
/// tell "the collector had no reading" from "the machine was idle".
public struct UsageLogSample: Sendable, Equatable {
    public var timestamp: Date
    public var cpuBusy: Float
    public var gpuUtilization: Float
    public var memoryUsedFraction: Float
    public var memoryUsedBytes: UInt64

    public init(timestamp: Date, cpuBusy: Float, gpuUtilization: Float,
                memoryUsedFraction: Float, memoryUsedBytes: UInt64) {
        self.timestamp = timestamp
        self.cpuBusy = cpuBusy
        self.gpuUtilization = gpuUtilization
        self.memoryUsedFraction = memoryUsedFraction
        self.memoryUsedBytes = memoryUsedBytes
    }

    public static func from(_ snapshot: SystemSnapshot) -> UsageLogSample? {
        guard snapshot.liveSources.contains(.cpu), let cpu = snapshot.cpu.value else { return nil }
        let gpu: Float
        if snapshot.liveSources.contains(.gpu),
           let utilization = snapshot.gpu.value?.primary?.utilization {
            gpu = Float(utilization)
        } else {
            gpu = .nan
        }
        let memoryFraction: Float
        let memoryBytes: UInt64
        if snapshot.liveSources.contains(.memory), let memory = snapshot.memory.value {
            memoryFraction = Float(memory.usedFraction)
            memoryBytes = memory.usedBytes
        } else {
            memoryFraction = .nan
            memoryBytes = 0
        }
        return UsageLogSample(timestamp: snapshot.capturedAt,
                              cpuBusy: Float(cpu.total.busy),
                              gpuUtilization: gpu,
                              memoryUsedFraction: memoryFraction,
                              memoryUsedBytes: memoryBytes)
    }
}

/// Summary of one series over a queried window.
public struct UsageLogSummary: Sendable, Equatable {
    public var count: Int
    public var minimum: Double
    public var maximum: Double
    public var average: Double

    public init(count: Int = 0, minimum: Double = 0, maximum: Double = 0, average: Double = 0) {
        self.count = count
        self.minimum = minimum
        self.maximum = maximum
        self.average = average
    }

    public var isEmpty: Bool { count == 0 }
}

public struct UsageLogQueryResult: Sendable, Equatable {
    public var samples: [UsageLogSample]
    public var cpu: UsageLogSummary
    public var gpu: UsageLogSummary
    public var memory: UsageLogSummary

    public init(samples: [UsageLogSample]) {
        self.samples = samples
        self.cpu = Self.summarize(samples.compactMap { $0.cpuBusy.isFinite ? Double($0.cpuBusy) : nil })
        self.gpu = Self.summarize(samples.compactMap { $0.gpuUtilization.isFinite ? Double($0.gpuUtilization) : nil })
        self.memory = Self.summarize(samples.compactMap { $0.memoryUsedFraction.isFinite ? Double($0.memoryUsedFraction) : nil })
    }

    private static func summarize(_ values: [Double]) -> UsageLogSummary {
        guard let first = values.first else { return UsageLogSummary() }
        var lo = first, hi = first, sum = 0.0
        for value in values {
            lo = min(lo, value)
            hi = max(hi, value)
            sum += value
        }
        return UsageLogSummary(count: values.count, minimum: lo, maximum: hi,
                               average: sum / Double(values.count))
    }
}

/// Append-only daily files of CPU, GPU and RAM usage. Nothing expires.
///
/// A day is one file so a lookup of "last Tuesday" opens one file instead of
/// scanning the whole history. Records are a fixed 32 bytes, written little-endian,
/// so a year at the default 2-second interval is about 500 MB and a lookup never
/// has to parse text. Files are never rewritten, compacted or given a TTL: the
/// user asked for the logs to stay.
public final class UsageLogStore: @unchecked Sendable {
    public static let magic: UInt32 = 0x4149_524C
    public static let formatVersion: UInt32 = 1
    public static let headerSize = 16
    public static let recordSize = 32
    /// Flush at least this often so a crash loses seconds, not hours. The file is
    /// still append-only; this is an `fsync` cadence, not a retention policy.
    public static let flushInterval: TimeInterval = 15

    public let directory: URL
    private let queue = DispatchQueue(label: "com.airstat.AirStats.usage-log")
    private var handle: FileHandle?
    private var openDay: String?
    private var lastFlush = Date.distantPast
    private var pending: [UsageLogSample] = []

    public init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw UsageLogError.directoryUnavailable(directory.path)
        }
    }

    public static func directory(besideSettingsFile settingsFile: URL) -> URL {
        settingsFile.deletingLastPathComponent().appendingPathComponent("logs", isDirectory: true)
    }

    public static func dayStamp(for date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public func fileURL(forDay day: String) -> URL {
        directory.appendingPathComponent("usage-\(day).bin")
    }

    /// Queue a sample. Disk writes happen off the caller so a 2-second sampler
    /// never waits on storage.
    public func append(_ sample: UsageLogSample) {
        queue.async { [self] in
            pending.append(sample)
            if pending.count >= 8 || Date().timeIntervalSince(lastFlush) >= Self.flushInterval {
                flushLocked()
            }
        }
    }

    public func flush() {
        queue.sync { flushLocked() }
    }

    public func availableDays() -> [String] {
        queue.sync {
            flushLocked()
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            return names.compactMap { name -> String? in
                guard name.hasPrefix("usage-"), name.hasSuffix(".bin") else { return nil }
                let day = String(name.dropFirst(6).dropLast(4))
                return day.count == 10 ? day : nil
            }.sorted()
        }
    }

    public func query(from start: Date, to end: Date) throws -> UsageLogQueryResult {
        try queue.sync {
            flushLocked()
            guard start <= end else { throw UsageLogError.invalidRange }
            var samples: [UsageLogSample] = []
            for day in days(from: start, to: end) {
                samples.append(contentsOf: try readDayLocked(day, from: start, to: end))
            }
            return UsageLogQueryResult(samples: samples)
        }
    }

    public func exportCSV(from start: Date, to end: Date, to url: URL) throws {
        let result = try query(from: start, to: end)
        var csv = "timestamp,cpu_busy,gpu_utilization,memory_used_fraction,memory_used_bytes\n"
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for sample in result.samples {
            csv += formatter.string(from: sample.timestamp)
            csv += ","
            csv += sample.cpuBusy.isFinite ? String(sample.cpuBusy) : ""
            csv += ","
            csv += sample.gpuUtilization.isFinite ? String(sample.gpuUtilization) : ""
            csv += ","
            csv += sample.memoryUsedFraction.isFinite ? String(sample.memoryUsedFraction) : ""
            csv += ","
            csv += sample.memoryUsedFraction.isFinite ? String(sample.memoryUsedBytes) : ""
            csv += "\n"
        }
        try csv.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Downsample a query to at most `limit` points for a chart, keeping the
    /// peak of each bucket so a spike cannot disappear between two averages.
    public static func downsample(_ samples: [UsageLogSample], limit: Int) -> [UsageLogSample] {
        guard limit > 1, samples.count > limit else { return samples }
        let bucket = Double(samples.count) / Double(limit)
        var out: [UsageLogSample] = []
        out.reserveCapacity(limit)
        for index in 0..<limit {
            let start = Int((Double(index) * bucket).rounded(.down))
            let end = min(samples.count, Int((Double(index + 1) * bucket).rounded(.down)))
            guard start < end else { continue }
            let slice = samples[start..<end]
            var peak = slice[slice.startIndex]
            for sample in slice where sample.cpuBusy > peak.cpuBusy { peak = sample }
            out.append(peak)
        }
        return out
    }

    // MARK: Internals

    private func flushLocked() {
        guard !pending.isEmpty else { return }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        do {
            for sample in batch {
                try writeLocked(sample)
            }
            try handle?.synchronize()
            lastFlush = Date()
        } catch {
            pending.insert(contentsOf: batch, at: 0)
        }
    }

    private func writeLocked(_ sample: UsageLogSample) throws {
        let day = Self.dayStamp(for: sample.timestamp)
        if openDay != day {
            try handle?.synchronize()
            try handle?.close()
            handle = nil
            openDay = nil
            try openLocked(day: day)
        }
        guard let handle else { throw UsageLogError.writeFailed(day) }
        try handle.write(contentsOf: Self.encode(sample))
    }

    private func openLocked(day: String) throws {
        let url = fileURL(forDay: day)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: Self.header())
        }
        let opened = try FileHandle(forUpdating: url)
        let header = try opened.read(upToCount: Self.headerSize) ?? Data()
        guard header.count == Self.headerSize, Self.isValidHeader(header) else {
            throw UsageLogError.corruptFile(url.path)
        }
        try opened.seekToEnd()
        handle = opened
        openDay = day
    }

    private func readDayLocked(_ day: String, from start: Date, to end: Date) throws -> [UsageLogSample] {
        let url = fileURL(forDay: day)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        guard data.count >= Self.headerSize, Self.isValidHeader(data.prefix(Self.headerSize)) else {
            throw UsageLogError.corruptFile(url.path)
        }
        let payload = data.count - Self.headerSize
        guard payload % Self.recordSize == 0 else { throw UsageLogError.corruptFile(url.path) }
        var samples: [UsageLogSample] = []
        samples.reserveCapacity(payload / Self.recordSize)
        var offset = Self.headerSize
        while offset + Self.recordSize <= data.count {
            let sample = Self.decode(data, offset: offset)
            if sample.timestamp >= start && sample.timestamp <= end {
                samples.append(sample)
            }
            offset += Self.recordSize
        }
        return samples
    }

    private func days(from start: Date, to end: Date) -> [String] {
        var calendar = Calendar.current
        calendar.timeZone = .current
        var days: [String] = []
        var cursor = calendar.startOfDay(for: start)
        let last = calendar.startOfDay(for: end)
        while cursor <= last {
            days.append(Self.dayStamp(for: cursor, calendar: calendar))
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
        }
        return days
    }

    static func header() -> Data {
        var data = Data()
        append(magic, to: &data)
        append(formatVersion, to: &data)
        append(UInt32(recordSize), to: &data)
        append(UInt32(0), to: &data)
        return data
    }

    static func isValidHeader(_ data: Data) -> Bool {
        guard data.count >= headerSize else { return false }
        return readUInt32(data, 0) == magic
            && readUInt32(data, 4) == formatVersion
            && readUInt32(data, 8) == UInt32(recordSize)
    }

    static func encode(_ sample: UsageLogSample) -> Data {
        var data = Data(count: recordSize)
        data.replaceSubrange(0..<8, with: withBytes(Int64((sample.timestamp.timeIntervalSince1970 * 1000).rounded()).littleEndian))
        data.replaceSubrange(8..<12, with: withBytes(sample.cpuBusy.bitPattern.littleEndian))
        data.replaceSubrange(12..<16, with: withBytes(sample.gpuUtilization.bitPattern.littleEndian))
        data.replaceSubrange(16..<20, with: withBytes(sample.memoryUsedFraction.bitPattern.littleEndian))
        data.replaceSubrange(24..<32, with: withBytes(sample.memoryUsedBytes.littleEndian))
        return data
    }

    static func decode(_ data: Data, offset: Int) -> UsageLogSample {
        let millis = readInt64(data, offset)
        return UsageLogSample(
            timestamp: Date(timeIntervalSince1970: Double(millis) / 1000),
            cpuBusy: Float(bitPattern: readUInt32(data, offset + 8)),
            gpuUtilization: Float(bitPattern: readUInt32(data, offset + 12)),
            memoryUsedFraction: Float(bitPattern: readUInt32(data, offset + 16)),
            memoryUsedBytes: readUInt64(data, offset + 24)
        )
    }

    private static func append(_ value: UInt32, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private static func withBytes<T>(_ value: T) -> Data {
        var little = value
        return withUnsafeBytes(of: &little) { Data($0) }
    }

    private static func readUInt32(_ data: Data, _ offset: Int) -> UInt32 {
        data.subdata(in: offset..<(offset + 4)).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
    }

    private static func readUInt64(_ data: Data, _ offset: Int) -> UInt64 {
        data.subdata(in: offset..<(offset + 8)).withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
    }

    private static func readInt64(_ data: Data, _ offset: Int) -> Int64 {
        Int64(bitPattern: readUInt64(data, offset))
    }
}

public enum UsageLogError: Error, CustomStringConvertible, Equatable {
    case directoryUnavailable(String)
    case invalidRange
    case corruptFile(String)
    case writeFailed(String)

    public var description: String {
        switch self {
        case .directoryUnavailable(let path): return "usage log directory is unavailable: \(path)"
        case .invalidRange: return "usage log query range is inverted"
        case .corruptFile(let path): return "usage log file is not readable: \(path)"
        case .writeFailed(let day): return "usage log could not write \(day)"
        }
    }
}
