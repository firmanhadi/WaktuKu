import SwiftUI
import WaktuKuCore

struct TimingImportView: View {
    @EnvironmentObject private var sync: SyncController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let result = sync.timingResult {
                Text("Import finished").font(.headline)
                Text(summary(of: result)).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            } else {
                Text("Copy your Timing history to WaktuKu").font(.headline)
                Text("This imports apps, window titles, times and projects from before WaktuKu began recording. Timing's own data is not changed. A long history can take a few minutes.")
                    .fixedSize(horizontal: false, vertical: true)
                if let message = sync.timingError {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if sync.isWorking { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Import") { sync.importTiming() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(sync.isWorking)
                }
            }
        }
        .padding(20)
        .frame(width: 440, alignment: .leading)
    }

    private func summary(of result: TimingImportResult) -> String {
        guard let interval = result.interval else { return "Timing had no activities to import." }
        let dates = (interval.start..<interval.end).formatted(date: .abbreviated, time: .omitted)
        let hours = Int(result.seconds / 3600).formatted()
        return "\(result.activities.formatted()) activities and \(hours) hours, \(dates). New projects: \(result.newProjects)."
    }
}
