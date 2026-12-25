import SwiftUI
import WaktuKuCore

/// The page or window whose title a new keyword is taken from.
struct PageToRemember: Identifiable {
    let id = UUID()
    var title: String
    var bundleID: String
    var appName: String
}

/// Puts everything with a certain word into a project, also in the future.
struct KeywordSheet: View {
    private enum Choice: Hashable {
        case none, existing(Project.ID), new
    }

    @EnvironmentObject private var tracker: Tracker
    @Environment(\.dismiss) private var dismiss
    private let page: PageToRemember
    @ViewState private var keyword: String
    @ViewState private var choice = Choice.none
    @ViewState private var newName = ""
    @ViewState private var isOnlyInApp = true
    @ViewState private var errorMessage: String?

    init(page: PageToRemember) {
        self.page = page
        _keyword = ViewState(initialValue: page.title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Remember by Keyword").font(.headline)
            Text("Keep only the word or words that similar pages have in common. They then go to the project you choose, now and in the future.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 4) {
                TextField("Keyword", text: $keyword).textFieldStyle(.roundedBorder)
                Text("From “\(page.title)”")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            Picker("Project", selection: $choice) {
                Text("Choose…").tag(Choice.none)
                ForEach(tracker.projects) { project in
                    Text(tracker.projects.path(to: project.id).map(\.name).joined(separator: " › "))
                        .tag(Choice.existing(project.id))
                }
                Divider()
                Text("New Project").tag(Choice.new)
            }
            if choice == .new {
                TextField("Name of the new project", text: $newName).textFieldStyle(.roundedBorder)
            }
            Toggle("Only in \(page.appName)", isOn: $isOnlyInApp)

            if let note = errorMessage ?? note {
                Label(note, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Remember") { save() }.keyboardShortcut(.defaultAction).disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private var assignment: Assignment {
        .keyword(
            keyword.trimmingCharacters(in: .whitespacesAndNewlines), app: isOnlyInApp ? page.bundleID : nil
        )
    }

    private var canSave: Bool {
        guard !keyword.allSatisfy(\.isWhitespace) else { return false }
        switch choice {
        case .none: return false
        case .existing: return true
        case .new: return !newName.allSatisfy(\.isWhitespace)
        }
    }

    /// Why the keyword would not do what the user expects.
    private var note: String? {
        guard !keyword.allSatisfy(\.isWhitespace) else { return nil }
        let only = ProjectClassifier(projects: [Project(name: "", keywords: [keyword])])
        guard only.project(bundleID: "", appName: "", title: page.title) != nil else {
            return "The title of this page does not contain that keyword."
        }
        guard case .existing(let id) = choice else { return nil }
        let winner = ProjectClassifier(projects: tracker.projects.assigning(assignment, to: id))
            .project(bundleID: page.bundleID, appName: page.appName, title: page.title)
        guard let winner, winner.id != id else { return nil }
        return "This page still goes to “\(winner.name)”, because it is assigned to it or another keyword wins."
    }

    private func save() {
        do {
            switch choice {
            case .none: return
            case .existing(let id): try tracker.assign(assignment, to: id)
            case .new: try tracker.addProject(named: newName, with: assignment)
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
