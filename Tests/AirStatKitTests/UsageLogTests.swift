import Testing
import Foundation
@testable import AirStatKit

@Suite("Usage logs append forever and can be queried by day")
struct UsageLogTests {

    private func makeStore() throws -> (UsageLogStore, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AirStatUsageLog-\(UUID().uuidString)", isDirectory: true)
        return (try UsageLogStore(directory: directory), directory)
    }

    @Test("samples written on two days stay in separate files and both remain readable")
    func daysStaySeparateAndPersist() throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let calendar = Calendar.current
        let day1 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 9))!
        let day2 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 21))!
        store.append(UsageLogSample(timestamp: day1, cpuBusy: 0.2, gpuUtilization: 0.1,
                                    memoryUsedFraction: 0.5, memoryUsedBytes: 8_000))
        store.append(UsageLogSample(timestamp: day2, cpuBusy: 0.8, gpuUtilization: .nan,
                                    memoryUsedFraction: 0.7, memoryUsedBytes: 12_000))
        store.flush()

        #expect(store.availableDays() == ["2026-12-18", "2026-12-19"])
        #expect(FileManager.default.fileExists(atPath: store.fileURL(forDay: "2026-12-18").path))
        #expect(FileManager.default.fileExists(atPath: store.fileURL(forDay: "2026-12-19").path))

        let first = try store.query(from: calendar.startOfDay(for: day1),
                                    to: calendar.startOfDay(for: day2).addingTimeInterval(-1))
        #expect(first.samples.count == 1)
        #expect(first.cpu.average == Double(Float(0.2)))
        #expect(first.gpu.count == 1)

        let second = try store.query(from: calendar.startOfDay(for: day2),
                                     to: day2.addingTimeInterval(60))
        #expect(second.samples.count == 1)
        #expect(second.gpu.isEmpty)
        #expect(second.memory.maximum == Double(Float(0.7)))
    }

    @Test("a missing GPU is stored as absent rather than zero")
    func missingGPUIsNotZero() throws {
        let snapshot = SystemSnapshot(
            cpu: .value(CPUSnapshot(total: CPULoad(user: 0.2, system: 0.1, idle: 0.7))),
            gpu: .failure(.unsupported("no GPU")),
            liveSources: [.cpu, .gpu, .memory],
            capturedAt: Date()
        )
        let sample = UsageLogSample.from(snapshot)
        #expect(sample != nil)
        #expect(sample!.gpuUtilization.isNaN)
        #expect(sample!.memoryUsedFraction.isNaN)
    }

    @Test("ingesting a live snapshot appends a forever log sample")
    @MainActor
    func ingestWritesLog() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AirStatUsageIngest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = MetricsEngine(settingsStore: SettingsStore(directory: directory))
        engine.ingest(SnapshotFixtures.fullyPopulated)
        engine.usageLog?.flush()
        let days = engine.usageLog?.availableDays() ?? []
        #expect(!days.isEmpty)
        let result = try engine.usageLog!.query(from: Date.distantPast, to: Date.distantFuture)
        #expect(result.samples.count == 1)
        #expect(result.cpu.count == 1)
        #expect(result.memory.count == 1)
    }

    @Test("reopening the store reads samples written by a previous process")
    func survivesReopen() throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stamp = Date()
        store.append(UsageLogSample(timestamp: stamp, cpuBusy: 0.33, gpuUtilization: 0.11,
                                    memoryUsedFraction: 0.44, memoryUsedBytes: 99))
        store.flush()

        let reopened = try UsageLogStore(directory: directory)
        let result = try reopened.query(from: stamp.addingTimeInterval(-1),
                                        to: stamp.addingTimeInterval(1))
        #expect(result.samples.count == 1)
        #expect(result.samples[0].memoryUsedBytes == 99)
        #expect(abs(Double(result.samples[0].cpuBusy) - 0.33) < 0.0001)
    }
}
