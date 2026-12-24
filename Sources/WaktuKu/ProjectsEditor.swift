import SwiftUI
import WaktuKuCore

/// Edits a copy of the projects; nothing changes until Save.
struct ProjectsEditor: View {
    @EnvironmentObject private var tracker: Tracker
    @Environment(\.dismiss) private var dismiss
    @ViewState private var projects: [Project]
    @ViewState private var selection: Project.ID?
    @ViewState private var errorMessage: String?

    init(projects: [Project]) {
        _projects = ViewState(initialValue: projects)
        _selection = ViewState(initialValue: projects.first?.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 16) {
                sidebar.frame(width: 200)
                detail.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
            }
            HStack {
                Text("If keywords from several projects match, the highest in the list gets the time.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(projects.contains { isBlank($0.name) })
            }
        }
        .padding()
        .frame(width: 640, height: 480)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            List(selection: $selection) {
                ForEach(projects) { project in
                    Text(isBlank(project.name) ? "Untitled" : project.name).tag(project.id)
                }
            }
            .border(.separator)

            HStack {
                Button { add() } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Add Project")
                Button { remove() } label: { Image(systemName: "minus") }
                    .accessibilityLabel("Remove Project")
                    .disabled(selectedIndex == nil)
                Spacer()
                Button { move(-1) } label: { Image(systemName: "arrow.up") }
                    .accessibilityLabel("Move Up")
                    .disabled(!canMove(-1))
                Button { move(1) } label: { Image(systemName: "arrow.down") }
                    .accessibilityLabel("Move Down")
                    .disabled(!canMove(1))
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let id = selection, selectedIndex != nil {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Name", text: binding(id, \.name, default: ""))
                    .textFieldStyle(.roundedBorder)
                Text("Keywords, one per line")
                TextEditor(text: keywordText(id))
                    .font(.body)
                    .border(.separator)
                    .accessibilityLabel("Keywords, one per line")
                Text("Looks in app names and window titles for words that start with a keyword. Keywords of up to 3 characters must match a whole word.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                assignedApps(id)
            }
            .id(id)
        } else {
            ContentUnavailableView("Add a project with the + button", systemImage: "folder.badge.plus")
        }
    }

    @ViewBuilder
    private func assignedApps(_ id: Project.ID) -> some View {
        let apps = binding(id, \.apps, default: [])
        if !apps.wrappedValue.isEmpty {
            Text("Assigned apps, used when no keyword matches")
            ScrollView {
                ForEach(apps.wrappedValue, id: \.self) { bundleID in
                    HStack {
                        Text(AppIcons.name(for: bundleID)).lineLimit(1)
                        Spacer()
                        Button { apps.wrappedValue.removeAll { $0 == bundleID } } label: {
                            Image(systemName: "xmark.circle")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(AppIcons.name(for: bundleID))")
                    }
                }
            }
            .frame(height: 80)
        }
    }

    private var selectedIndex: Int? {
        projects.firstIndex { $0.id == selection }
    }

    // Looks the project up by ID each time, because a text field can write once more after its project is removed.
    private func binding<Value>(
        _ id: Project.ID, _ path: WritableKeyPath<Project, Value>, default fallback: Value
    ) -> Binding<Value> {
        Binding(
            get: { projects.first { $0.id == id }?[keyPath: path] ?? fallback },
            set: { value in
                guard let index = projects.firstIndex(where: { $0.id == id }) else { return }
                projects[index][keyPath: path] = value
            }
        )
    }

    private func keywordText(_ id: Project.ID) -> Binding<String> {
        let keywords = binding(id, \.keywords, default: [])
        return Binding(
            get: { keywords.wrappedValue.joined(separator: "\n") },
            set: { keywords.wrappedValue = $0.components(separatedBy: "\n") }
        )
    }

    private func isBlank(_ text: String) -> Bool {
        text.allSatisfy(\.isWhitespace)
    }

    private func add() {
        let project = Project(name: "New Project")
        projects.append(project)
        selection = project.id
    }

    private func remove() {
        guard let index = selectedIndex else { return }
        projects.remove(at: index)
        selection = projects.isEmpty ? nil : projects[min(index, projects.count - 1)].id
    }

    private func canMove(_ offset: Int) -> Bool {
        selectedIndex.map { projects.indices.contains($0 + offset) } ?? false
    }

    private func move(_ offset: Int) {
        guard let index = selectedIndex, canMove(offset) else { return }
        projects.swapAt(index, index + offset)
    }

    private func save() {
        do {
            try tracker.saveProjects(projects)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
