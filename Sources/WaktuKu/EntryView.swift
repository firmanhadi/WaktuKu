import SwiftUI
import WaktuKuCore

/// An entry to add or change in the entry window.
struct EntryDraft: Identifiable {
    /// Differs each time the window is opened, so that it starts with new values.
    let id = UUID()
    var entry: TimeEntry
    var isNew: Bool
}

struct EntryWindow: View {
    static let id = "entry"

    @EnvironmentObject private var tracker: Tracker

    var body: some View {
        Group {
            if let draft = tracker.entryDraft { EntryView(draft: draft).id(draft.id) }
        }
        .onAppear {
            if tracker.entryDraft == nil { tracker.draftEntry(on: Date()) }
        }
    }
}

struct EntryView: View {
    @EnvironmentObject private var tracker: Tracker
    @Environment(\.dismiss) private var dismiss
    private let isNew: Bool
    @ViewState private var entry: TimeEntry
    @ViewState private var isConfirmingDeletion = false
    @ViewState private var errorMessage: String?

    init(draft: EntryDraft) {
        isNew = draft.isNew
        _entry = ViewState(initialValue: draft.entry)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Form {
                TextField("What", text: $entry.name, prompt: Text("For example a lecture or a meeting"))
                Picker("Project", selection: $entry.projectID) {
                    Text("Automatic").tag(Project.ID?.none)
                    ForEach(tracker.projects) { project in
                        Text(tracker.projects.path(to: project.id).map(\.name).joined(separator: " › "))
                            .tag(Project.ID?.some(project.id))
                    }
                }
                DatePicker("From", selection: start)
                DatePicker("To", selection: $entry.end)
                LabeledContent("Duration") {
                    HStack {
                        Text(entry.end > entry.start ? formatDuration(entry.end.timeIntervalSince(entry.start)) : "–")
                            .monospacedDigit()
                        Spacer()
                        if !gaps.isEmpty {
                            Menu("Fill a Gap") {
                                ForEach(gaps, id: \.self) { gap in
                                    Button(label(for: gap)) { (entry.start, entry.end) = (gap.start, gap.end) }
                                }
                            }
                            .fixedSize()
                        }
                    }
                }
            }
            Text("Recorded time in between is not counted twice. It moves to the project you choose. With Automatic, it stays in its own project, and your keywords sort the rest.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if !isNew { Button("Delete…", role: .destructive) { isConfirmingDeletion = true } }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") { attempt { try tracker.saveEntry(entry) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(entry.end <= entry.start)
            }
        }
        .padding(20)
        .frame(width: 440)
        .confirmationDialog("Delete this entry?", isPresented: $isConfirmingDeletion) {
            Button("Delete", role: .destructive) { attempt { try tracker.deleteEntry(entry.id) } }
        } message: {
            Text("Time that WaktuKu recorded itself stays.")
        }
    }

    /// Changing the start moves the end along.
    private var start: Binding<Date> {
        Binding(
            get: { entry.start },
            set: { entry.end += $0.timeIntervalSince(entry.start); entry.start = $0 }
        )
    }

    private var gaps: [DateInterval] { (try? tracker.gaps(on: entry.start)) ?? [] }

    private func label(for gap: DateInterval) -> String {
        "\((gap.start..<gap.end).formatted(date: .omitted, time: .shortened)) (\(formatDuration(gap.duration)))"
    }

    private func attempt(_ action: () throws -> Void) {
        do {
            try action()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// An added entry in the dashboard's list.
struct EntryRow: View {
    @EnvironmentObject private var tracker: Tracker
    let entry: TimeEntry
    let edit: () -> Void

    var body: some View {
        HStack {
            Text(entry.name).lineLimit(1).truncationMode(.middle).help(entry.name)
            Spacer()
            Text(tracker.projects.first { $0.id == entry.projectID }?.name ?? "Automatic")
                .lineLimit(1)
                .foregroundStyle(.secondary)
            Text((entry.start..<entry.end).formatted(date: .abbreviated, time: .shortened))
                .foregroundStyle(.secondary)
            Durations(seconds: entry.end.timeIntervalSince(entry.start), machineSeconds: 0)
            Button("Edit…", action: edit).accessibilityLabel("Edit \(entry.name)")
        }
        .monospacedDigit()
    }
}
