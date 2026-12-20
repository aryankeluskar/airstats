import Testing
import Foundation
@testable import AirStatKit

@Suite("Widget snapshots round-trip and stay readable")
struct WidgetSnapshotTests {

    @Test("fans and loads survive a JSON write next to settings")
    func writesBesideSettings() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AirStatWidget-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let snapshot = WidgetSnapshot(
            capturedAt: Date(timeIntervalSince1970: 1_766_000_000),
            cpuBusy: 0.21, gpuUtilization: 0.44, memoryUsedFraction: 0.63,
            fans: [WidgetFan(id: 0, name: "Fan 1", rpm: 3612)])
        try WidgetSnapshotStore.write(snapshot, settingsDirectory: directory)

        let url = directory.appendingPathComponent(WidgetSnapshotStore.fileName)
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = try decoder.decode(WidgetSnapshot.self, from: data)
        #expect(loaded.cpuBusy == 0.21)
        #expect(loaded.fans.first?.rpm == 3612)
        #expect(loaded.history.isEmpty)
        #expect(!WidgetSnapshotStore.publishesLiveCopies(settingsDirectory: directory))
    }

    @Test("a snapshot written before the hour chart still loads")
    func legacySnapshotWithoutHistoryLoads() throws {
        let json = """
        {"batteryPercent":76,"capturedAt":"2026-12-20T18:00:00Z","cpuBusy":0.2,\
        "fans":[],"gpuUtilization":0.4,"memoryUsedFraction":0.5}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = try decoder.decode(WidgetSnapshot.self, from: Data(json.utf8))
        #expect(loaded.cpuBusy == 0.2)
        #expect(loaded.history.isEmpty)
    }

    @Test("the widget chart keeps the last hour and drops older samples")
    func historyKeepsLastHour() {
        let end = Date(timeIntervalSince1970: 1_766_000_000)
        var samples: [UsageLogSample] = []
        for minute in 0..<90 {
            samples.append(UsageLogSample(
                timestamp: end.addingTimeInterval(Double(minute - 89) * 60),
                cpuBusy: Float(minute) / 100,
                gpuUtilization: 0.5,
                memoryUsedFraction: 0.6,
                memoryUsedBytes: 1))
        }
        let hour = samples.filter { $0.timestamp >= end.addingTimeInterval(-3600) }
        let points = WidgetSnapshot.history(from: hour)
        #expect(hour.count == 61)
        #expect(points.count == 60)
        #expect(points.first!.timestamp >= end.addingTimeInterval(-3600))
        #expect(points.last!.cpuBusy != nil)
    }

    @Test("a populated system snapshot keeps fan RPM rather than dropping it")
    func fromSystemSnapshotKeepsFans() {
        let payload = WidgetSnapshot.from(SnapshotFixtures.fullyPopulated)
        #expect(!payload.fans.isEmpty)
        #expect(payload.fans[0].rpm > 0)
        #expect(payload.cpuBusy != nil)
        #expect(payload.memoryUsedFraction != nil)
        #expect(payload.batteryPercent == SnapshotFixtures.fullyPopulated.power.value?.percentage)
        if let battery = payload.batteryPercent {
            #expect(battery >= 0 && battery <= 100)
        }
    }
}
