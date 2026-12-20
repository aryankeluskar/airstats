import Foundation
import AirStatKit

/// `AirStats --logs` lookup for the forever usage files.
enum LogsCLI {
    static func run(_ arguments: [String]) {
        var day: String?
        var from: String?
        var to: String?
        var exportPath: String?
        var csv = false

        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--date":
                index += 1
                day = arguments[safe: index]
            case "--from":
                index += 1
                from = arguments[safe: index]
            case "--to":
                index += 1
                to = arguments[safe: index]
            case "--export":
                index += 1
                exportPath = arguments[safe: index]
            case "--csv":
                csv = true
            case "--help", "-h":
                print(usage)
                return
            default:
                FileHandle.standardError.write(Data("unknown flag '\(arguments[index])'\n".utf8))
                exit(2)
            }
            index += 1
        }

        let directory = UsageLogStore.directory(besideSettingsFile: SettingsStore.defaultDirectory
            .appendingPathComponent("settings.json"))
        let store: UsageLogStore
        do {
            store = try UsageLogStore(directory: directory)
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }

        let days = store.availableDays()
        if day == nil && from == nil && to == nil && exportPath == nil && !csv {
            if days.isEmpty {
                print("No usage logs yet in \(directory.path)")
            } else {
                print("Usage logs in \(directory.path)")
                for name in days { print("  \(name)") }
            }
            return
        }

        let start: Date
        let end: Date
        do {
            (start, end) = try range(day: day, from: from, to: to, days: days)
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(2)
        }

        do {
            if let exportPath {
                try store.exportCSV(from: start, to: end, to: URL(fileURLWithPath: exportPath))
                print("Wrote \(exportPath)")
                return
            }
            let result = try store.query(from: start, to: end)
            if csv {
                let formatter = ISO8601DateFormatter()
                print("timestamp,cpu_busy,gpu_utilization,memory_used_fraction,memory_used_bytes")
                for sample in result.samples {
                    let gpu = sample.gpuUtilization.isFinite ? String(sample.gpuUtilization) : ""
                    let ram = sample.memoryUsedFraction.isFinite ? String(sample.memoryUsedFraction) : ""
                    let bytes = sample.memoryUsedFraction.isFinite ? String(sample.memoryUsedBytes) : ""
                    print("\(formatter.string(from: sample.timestamp)),\(sample.cpuBusy),\(gpu),\(ram),\(bytes)")
                }
                return
            }
            print("\(result.samples.count) samples from \(iso(start)) to \(iso(end))")
            print(summaryLine("CPU", result.cpu))
            print(summaryLine("GPU", result.gpu))
            print(summaryLine("RAM", result.memory))
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
    }

    static let usage = """
    AirStats --logs [--date YYYY-MM-DD] [--from YYYY-MM-DD] [--to YYYY-MM-DD]
                    [--csv] [--export PATH]

      AirStats --logs                         list logged days
      AirStats --logs --date 2026-12-20       summarise one day
      AirStats --logs --from 2026-12-01 --to 2026-12-20 --csv
      AirStats --logs --date 2026-12-20 --export ~/Desktop/usage.csv
    """

    private static func range(day: String?, from: String?, to: String?,
                              days: [String]) throws -> (Date, Date) {
        if let day {
            return try dayRange(day)
        }
        let startDay = from ?? days.first
        let endDay = to ?? days.last
        guard let startDay, let endDay else { throw LogsCLIError.noLogs }
        let start = try dayRange(startDay).0
        let end = try dayRange(endDay).1
        return (start, end)
    }

    private static func dayRange(_ stamp: String) throws -> (Date, Date) {
        let parts = stamp.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { throw LogsCLIError.badDate(stamp) }
        var components = DateComponents()
        components.year = parts[0]
        components.month = parts[1]
        components.day = parts[2]
        guard let start = Calendar.current.date(from: components),
              let next = Calendar.current.date(byAdding: .day, value: 1, to: start) else {
            throw LogsCLIError.badDate(stamp)
        }
        return (start, next.addingTimeInterval(-0.001))
    }

    private static func summaryLine(_ name: String, _ summary: UsageLogSummary) -> String {
        guard !summary.isEmpty else { return "\(name)  no readings" }
        return String(format: "%@  min %.1f%%  avg %.1f%%  max %.1f%%  (%d)",
                      name, summary.minimum * 100, summary.average * 100,
                      summary.maximum * 100, summary.count)
    }

    private static func iso(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}

private enum LogsCLIError: Error, CustomStringConvertible {
    case badDate(String)
    case noLogs

    var description: String {
        switch self {
        case .badDate(let stamp): return "not a YYYY-MM-DD date: \(stamp)"
        case .noLogs: return "no usage logs to query"
        }
    }
}
