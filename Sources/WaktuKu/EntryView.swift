import AppKit
import SwiftUI
import WaktuKuCore

/// The window to add or change an entry. It is opened from code, because it also has to appear by itself.
@MainActor
final class EntryWindow: NSObject, NSWindowDelegate {
    enum Purpose {
        case add, edit
        /// The user was away during the entry.
        case question
    }

    private static let shared = EntryWindow()
    private var window: NSWindow?
    private weak var tracker: Tracker?
    private var purpose = Purpose.add
    private var isEdited = false

    static func show(_ entry: TimeEntry, for purpose: Purpose, tracker: Tracker) {
        shared.show(entry, for: purpose, tracker)
    }

    private func show(_ entry: TimeEntry, for purpose: Purpose, _ tracker: Tracker) {
        let isVisible = window?.isVisible ?? false
        // A question must not replace what the user is writing.
        if purpose == .question, isVisible, isEdited || self.purpose != .question { return }
        self.tracker = tracker
        self.purpose = purpose
        isEdited = false

        let view = EntryView(
            entry: entry, purpose: purpose, onEdit: { [weak self] in self?.isEdited = true },
            close: { [weak self] in self?.window?.close() }
        )
        let window = window ?? NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.contentViewController = NSHostingController(rootView: view.environmentObject(tracker))
        window.title = purpose == .question ? "Welcome Back" : "Manual Time"
        window.isReleasedWhenClosed = false
        window.delegate = self
        // Stays in sight without taking the keyboard from the app the user came back to.
        window.level = purpose == .question ? .floating : .normal
        if !isVisible { window.center() }
        self.window = window
        if purpose == .question {
            window.orderFrontRegardless()
        } else {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        }
    }

    func windowWillClose(_ notification: Notification) {
        if purpose == .question { tracker?.answerQuestion() }
    }
}

struct EntryView: View {
    @EnvironmentObject private var tracker: Tracker
    private let purpose: EntryWindow.Purpose
    private let onEdit: () -> Void
    private let close: () -> Void
    @ViewState private var entry: TimeEntry
    private let awayDuration: TimeInterval
    @ViewState private var isConfirmingDeletion = false
    @ViewState private var errorMessage: String?

    init(
        entry: TimeEntry, purpose: EntryWindow.Purpose, onEdit: @escaping () -> Void = {},
        close: @escaping () -> Void
    ) {
        self.purpose = purpose
        self.onEdit = onEdit
        self.close = close
        awayDuration = entry.end.timeIntervalSince(entry.start)
        _entry = ViewState(initialValue: entry)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if purpose == .question {
                Text("You were away for \(formatDuration(awayDuration)). What did you do?").font(.headline)
            }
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
                if purpose == .edit { Button("Delete…", role: .destructive) { isConfirmingDeletion = true } }
                Spacer()
                Button(purpose == .question ? "Skip" : "Cancel", role: .cancel, action: close)
                    .keyboardShortcut(.cancelAction)
                Button(purpose == .edit ? "Save" : "Add") { attempt { try tracker.saveEntry(entry) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(entry.end <= entry.start)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onChange(of: entry) { onEdit() }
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
            close()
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
