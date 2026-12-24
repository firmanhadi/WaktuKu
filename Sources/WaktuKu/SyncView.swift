import SwiftUI
import WaktuKuCore

struct SyncStatus: View {
    @EnvironmentObject private var sync: SyncController

    var body: some View {
        if sync.isWorking {
            ProgressView().controlSize(.small)
        } else if sync.isOn, sync.errorMessage != nil {
            Label("Sync failed", systemImage: "exclamationmark.triangle")
        } else if sync.isOn, let lastSync = sync.lastSync {
            Text("Synced \(lastSync.formatted(.relative(presentation: .named)))").foregroundStyle(.secondary)
        }
    }
}

struct SyncView: View {
    private static let minimumLength = 12

    @EnvironmentObject private var sync: SyncController
    @ViewState private var passphrase = ""
    @ViewState private var repeated = ""
    @ViewState private var isConfirmingTurnOff = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if sync.isOn {
                status
            } else if let state = sync.remoteState {
                passphraseForm(isNew: state == .empty)
            } else {
                repositoryForm
            }
            if let message = sync.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(sync.isWorking)
        .padding(20)
        .frame(width: 440, alignment: .leading)
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(sync.repository).font(.headline).textSelection(.enabled)
            Text("Your history and projects are encrypted, then synced when WaktuKu starts and every 30 minutes. Before you switch to another Mac, choose Sync Now.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                SyncStatus()
                Spacer()
                Button("Turn Off…") { isConfirmingTurnOff = true }
                Button("Sync Now") { sync.sync() }.keyboardShortcut(.defaultAction)
            }
        }
        .confirmationDialog("Turn off sync on this Mac?", isPresented: $isConfirmingTurnOff) {
            Button("Turn Off") { sync.turnOff() }
        } message: {
            Text("Your history stays on this Mac and on GitHub. You need the passphrase to turn sync on again.")
        }
    }

    private var repositoryForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Keep an encrypted copy of your history on GitHub, and restore it on another Mac.")
                .fixedSize(horizontal: false, vertical: true)
            TextField("Repository", text: $sync.repository, prompt: Text("owner/name"))
                .textFieldStyle(.roundedBorder)
                .onSubmit { sync.checkRepository() }
            HStack {
                Text("Use an empty private repository, or the one you already sync with.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                SyncStatus()
                Button("Continue") { sync.checkRepository() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    private func passphraseForm(isNew: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isNew ? "Choose a passphrase" : "Enter your passphrase").font(.headline)
            Text(isNew
                ? "You need it on every new Mac. Save it in your password manager: without it, nobody can restore the data on GitHub."
                : "This repository already contains WaktuKu data. Enter the passphrase you chose on your other Mac to restore it.")
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Passphrase", text: $passphrase)
                .textFieldStyle(.roundedBorder)
                .onSubmit { submit(isNew: isNew) }
            if isNew {
                SecureField("Repeat passphrase", text: $repeated)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { submit(isNew: isNew) }
                Text(hint).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                SyncStatus()
                Spacer()
                Button("Back") {
                    clear()
                    sync.cancelSetup()
                }
                Button(isNew ? "Turn On Sync" : "Restore") { submit(isNew: isNew) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid(isNew: isNew))
            }
        }
        .onDisappear { clear() }
    }

    private var hint: String {
        if passphrase.count < Self.minimumLength { return "Use at least \(Self.minimumLength) characters, for example four random words." }
        return passphrase == repeated ? "The passphrases match." : "The passphrases don't match yet."
    }

    private func isValid(isNew: Bool) -> Bool {
        isNew ? passphrase.count >= Self.minimumLength && passphrase == repeated : !passphrase.isEmpty
    }

    private func submit(isNew: Bool) {
        if isValid(isNew: isNew) { sync.setUp(passphrase: passphrase) }
    }

    private func clear() {
        passphrase = ""
        repeated = ""
    }
}
