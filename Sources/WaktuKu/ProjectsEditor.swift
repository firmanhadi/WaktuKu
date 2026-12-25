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
        _projects = ViewState(initialValue: projects.inTreeOrder())
        _selection = ViewState(initialValue: projects.first?.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 16) {
                sidebar.frame(width: 220)
                detail.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
            }
            HStack {
                Text("If keywords from several projects match, the highest in the list gets the time, or a project inside it that matches too.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(projects.contains { isBlank($0.name) })
            }
        }
        .padding()
        .frame(width: 680, height: 640)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            List(selection: $selection) {
                ForEach(projects) { project in
                    Text(isBlank(project.name) ? "Untitled" : project.name)
                        .padding(.leading, CGFloat(projects.path(to: project.id).count - 1) * 14)
                        .tag(project.id)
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
                Picker("Inside", selection: parent(of: id)) {
                    Text("No other project").tag(Project.ID?.none)
                    // A project cannot be inside itself.
                    ForEach(projects.filter { !projects.path(to: $0.id).contains { $0.id == id } }) { choice in
                        Text(projects.path(to: choice.id).map(\.name).joined(separator: " › "))
                            .tag(Project.ID?.some(choice.id))
                    }
                }
                HStack {
                    Slider(value: rating(of: id), in: 0...100, step: 5) { Text("Productivity") }
                    Text("\(Int(rating(of: id).wrappedValue))%")
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
                .help("0% is very unproductive, 50% neutral and 100% very productive.")
                Text("Keywords, one per line")
                TextEditor(text: keywordText(id))
                    .font(.body)
                    .border(.separator)
                    .accessibilityLabel("Keywords, one per line")
                Text("Looks in app names and window titles for words that start with a keyword. Keywords of up to 3 characters must match a whole word.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                assigned(id, \.appKeywords, "Keywords for one app, used before the others") {
                    "\($0.keyword) – only in \(AppIcons.name(for: $0.bundleID))"
                }
                assigned(id, \.titles, "Assigned pages and windows, used before any keyword") { $0 }
                assigned(id, \.apps, "Assigned apps, used when no keyword matches", name: AppIcons.name)
            }
            .id(id)
        } else {
            ContentUnavailableView("Add a project with the + button", systemImage: "folder.badge.plus")
        }
    }

    @ViewBuilder
    private func assigned<Value: Hashable>(
        _ id: Project.ID, _ path: WritableKeyPath<Project, [Value]>, _ title: String,
        name: @escaping (Value) -> String
    ) -> some View {
        let values = binding(id, path, default: [])
        if !values.wrappedValue.isEmpty {
            Text(title)
            ScrollView {
                ForEach(values.wrappedValue, id: \.self) { value in
                    HStack {
                        Text(name(value)).lineLimit(1).truncationMode(.middle).help(name(value))
                        Spacer()
                        Button { values.wrappedValue.removeAll { $0 == value } } label: {
                            Image(systemName: "xmark.circle")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(name(value))")
                    }
                }
            }
            .frame(height: 48)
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

    private func parent(of id: Project.ID) -> Binding<Project.ID?> {
        let parent = binding(id, \.parentID, default: nil)
        return Binding(
            get: { parent.wrappedValue },
            set: {
                parent.wrappedValue = $0
                projects = projects.inTreeOrder()
            }
        )
    }

    /// In percent, like the score in the stats.
    private func rating(of id: Project.ID) -> Binding<Double> {
        let productivity = binding(id, \.productivity, default: 0)
        return Binding(
            get: { ((productivity.wrappedValue + 1) * 50).rounded() },
            set: { productivity.wrappedValue = $0 / 50 - 1 }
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
        projects = projects.removing(projects[index].id)
        selection = projects.isEmpty ? nil : projects[min(index, projects.count - 1)].id
    }

    private func canMove(_ offset: Int) -> Bool {
        selection.flatMap { projects.moving($0, by: offset) } != nil
    }

    private func move(_ offset: Int) {
        if let moved = selection.flatMap({ projects.moving($0, by: offset) }) { projects = moved }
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
