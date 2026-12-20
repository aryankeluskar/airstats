import SwiftUI
import AppKit
import Charts
import AirStatKit

/// Lookup for the forever CPU / GPU / RAM log.
///
/// The files themselves live next to settings and never expire. This pane is the
/// in-app way to pick a day, see the min/avg/max, and export a CSV without
/// opening Terminal.
struct HistoryPane: View {
    let settings: SettingsStore
    let engine: MetricsEngine?

    @State private var day = Date()
    @State private var result: UsageLogQueryResult?
    @State private var days: [String] = []
    @State private var errorText: String?
    @State private var exportMessage: String?

    private var formatter: MetricFormatter {
        MetricFormatter(settings: settings.settings.general)
    }

    var body: some View {
        Form {
            Section {
                DatePicker("Day", selection: $day, displayedComponents: .date)
                if days.isEmpty {
                    Text("No days logged yet. Sampling writes a new file as soon as AirStats is running.")
                        .foregroundStyle(Design.Palette.secondaryText)
                } else {
                    Text("\(days.count) day\(days.count == 1 ? "" : "s") on disk, oldest \(days.first ?? "—"), newest \(days.last ?? "—").")
                        .foregroundStyle(Design.Palette.secondaryText)
                }
                HStack {
                    Button("Reveal Logs Folder") { revealFolder() }
                    Button("Export CSV…") { exportCSV() }
                }
                if let exportMessage {
                    Text(exportMessage).foregroundStyle(Design.Palette.secondaryText)
                }
                if let errorText {
                    SettingsCaution(errorText)
                }
            } header: {
                Text("Usage Log")
            } footer: {
                Text("CPU, GPU and RAM are appended every sample and kept forever. Nothing is deleted on a timer.")
            }

            if let result {
                Section {
                    summaryRow("CPU", result.cpu) { formatter.percent($0) }
                    summaryRow("GPU", result.gpu) { formatter.percent($0) }
                    summaryRow("RAM", result.memory) { formatter.percent($0) }
                    Text("\(result.samples.count) samples")
                        .foregroundStyle(Design.Palette.secondaryText)
                } header: {
                    Text("Summary")
                }

                if result.samples.count >= 2 {
                    Section {
                        Chart(chartPoints(result.samples)) { point in
                            LineMark(
                                x: .value("Time", point.date),
                                y: .value(point.series, point.value)
                            )
                            .foregroundStyle(by: .value("Series", point.series))
                        }
                        .chartYScale(domain: 0...1)
                        .chartYAxis {
                            AxisMarks(values: [0, 0.5, 1]) { value in
                                AxisGridLine()
                                AxisValueLabel {
                                    if let fraction = value.as(Double.self) {
                                        Text(formatter.percent(fraction))
                                    }
                                }
                            }
                        }
                        .frame(height: 180)
                    } header: {
                        Text("Day")
                    }
                }
            }
        }
        .settingsFormStyle()
        .onAppear(perform: reload)
        .onChange(of: day) { _, _ in reload() }
    }

    private func summaryRow(_ title: String, _ summary: UsageLogSummary,
                            format: (Double) -> String) -> some View {
        HStack {
            Text(title)
            Spacer()
            if summary.isEmpty {
                Text(MetricFormatter.unavailable)
                    .foregroundStyle(Design.Palette.secondaryText)
            } else {
                Text("min \(format(summary.minimum))  avg \(format(summary.average))  max \(format(summary.maximum))")
                    .font(Design.Text.value)
                    .monospacedDigit()
            }
        }
    }

    private func chartPoints(_ samples: [UsageLogSample]) -> [HistoryChartPoint] {
        let drawn = UsageLogStore.downsample(samples, limit: 240)
        var points: [HistoryChartPoint] = []
        points.reserveCapacity(drawn.count * 3)
        for sample in drawn {
            if sample.cpuBusy.isFinite {
                points.append(HistoryChartPoint(date: sample.timestamp, series: "CPU",
                                                value: Double(sample.cpuBusy)))
            }
            if sample.gpuUtilization.isFinite {
                points.append(HistoryChartPoint(date: sample.timestamp, series: "GPU",
                                                value: Double(sample.gpuUtilization)))
            }
            if sample.memoryUsedFraction.isFinite {
                points.append(HistoryChartPoint(date: sample.timestamp, series: "RAM",
                                                value: Double(sample.memoryUsedFraction)))
            }
        }
        return points
    }

    private func reload() {
        errorText = nil
        guard let store = engine?.usageLog else {
            result = nil
            days = []
            return
        }
        store.flush()
        days = store.availableDays()
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: day)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start)?.addingTimeInterval(-0.001) else {
            errorText = "Could not build the selected day's range."
            return
        }
        do {
            result = try store.query(from: start, to: end)
        } catch {
            result = nil
            errorText = String(describing: error)
        }
    }

    private func revealFolder() {
        guard let directory = engine?.usageLog?.directory else { return }
        NSWorkspace.shared.open(directory)
    }

    private func exportCSV() {
        guard let store = engine?.usageLog else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "airstats-usage-\(UsageLogStore.dayStamp(for: day)).csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: day)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start)?.addingTimeInterval(-0.001) else { return }
        do {
            try store.exportCSV(from: start, to: end, to: url)
            exportMessage = "Wrote \(url.lastPathComponent)"
        } catch {
            errorText = String(describing: error)
        }
    }
}

private struct HistoryChartPoint: Identifiable {
    var id: String { "\(series)-\(date.timeIntervalSince1970)" }
    var date: Date
    var series: String
    var value: Double
}
