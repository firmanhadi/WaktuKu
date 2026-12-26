import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WaktuKuCore

/// Shows and changes what is not recorded.
struct ExclusionsView: View {
    static let windowID = "exclusions"

    @EnvironmentObject private var tracker: Tracker
    @ViewState private var keyword = ""
    @ViewState private var privateTitleCount = 0
    @ViewState private var isConfirmingRemoval = false
    @ViewState private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Do Not Record").font(.headline)
            Text("WaktuKu skips these apps, and windows and pages with these keywords. Time already recorded stays.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            List {
                ForEach(tracker.exclusions.apps, id: \.self) { bundleID in
                    row(AppIcons.name(for: bundleID), remove: { $0.apps.removeAll { $0 == bundleID } }) {
                        Image(nsImage: AppIcons.icon(for: bundleID)).resizable().frame(width: 18, height: 18)
                    }
                }
                ForEach(tracker.exclusions.keywords, id: \.self) { keyword in
                    row(keyword, remove: { $0.keywords.removeAll { $0 == keyword } }) {
                        Image(systemName: "text.magnifyingglass").frame(width: 18)
                    }
                }
            }
            .frame(height: 170)
            .border(.separator)
            .overlay {
                if tracker.exclusions == Exclusions() { Text("Everything is recorded").foregroundStyle(.secondary) }
            }

            HStack {
                TextField("Keyword", text: $keyword, prompt: Text("Keyword, such as internet banking"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .onSubmit { addKeyword() }
                Button("Add") { addKeyword() }.disabled(keyword.allSatisfy(\.isWhitespace))
                Menu("Add App") {
                    ForEach(runningApps, id: \.bundleID) { app in
                        Button(app.name) { add(Exclusions(apps: [app.bundleID])) }
                    }
                    Divider()
                    Button("Other…") { chooseApp() }
                }
                .fixedSize()
            }
            Text("Looks in app names and window titles for words that start with a keyword. Keywords of up to 3 characters must match a whole word.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()
            Text("Private Windows").font(.headline)
            Text("In private windows of Brave, Chrome, Edge and Firefox, WaktuKu counts the time but does not store the title. Safari, Arc and Dia don't show in the title that a window is private.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if privateTitleCount > 0 {
                HStack {
                    Text("Older titles from private windows: \(privateTitleCount.formatted())")
                    Spacer()
                    Button("Remove Titles…") { isConfirmingRemoval = true }
                }
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { attempt { privateTitleCount = try tracker.privateTitleCount() } }
        .confirmationDialog("Remove the titles of old private windows?", isPresented: $isConfirmingRemoval) {
            Button("Remove Titles", role: .destructive) {
                attempt {
                    try tracker.removePrivateTitles()
                    privateTitleCount = try tracker.privateTitleCount()
                }
            }
        } message: {
            Text("The time stays, but projects can no longer find it by title. This cannot be undone.")
        }
    }

    private func row(
        _ name: String, remove: @escaping (inout Exclusions) -> Void, @ViewBuilder icon: () -> some View
    ) -> some View {
        HStack {
            icon().accessibilityHidden(true)
            Text(name).lineLimit(1).truncationMode(.middle).help(name)
            Spacer()
            Button {
                var exclusions = tracker.exclusions
                remove(&exclusions)
                attempt { try tracker.saveExclusions(exclusions) }
            } label: {
                Image(systemName: "xmark.circle")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(name)")
        }
    }

    private var runningApps: [(bundleID: String, name: String)] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            .compactMap { app in
                app.bundleIdentifier.map { ($0, app.localizedName ?? $0) }
            }
            .filter { !tracker.exclusions.apps.contains($0.0) }
            .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let bundleID = Bundle(url: url)?.bundleIdentifier else {
            errorMessage = "\(url.lastPathComponent) has no bundle ID, so it cannot be recognized. Add its name as a keyword."
            return
        }
        add(Exclusions(apps: [bundleID]))
    }

    private func addKeyword() {
        if add(Exclusions(keywords: [keyword])) { keyword = "" }
    }

    @discardableResult
    private func add(_ exclusions: Exclusions) -> Bool {
        attempt { try tracker.saveExclusions(tracker.exclusions.adding(exclusions)) }
    }

    @discardableResult
    private func attempt(_ action: () throws -> Void) -> Bool {
        do {
            try action()
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}
