import SwiftUI
import AppKit
import MacSCPCore

/// Native Pageant equivalent + macOS System ssh-agent Inspector.
struct KeyAgentView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var l10n = LocalizationManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var errorMessage: String?
    @State private var pendingKeyURL: URL?
    @State private var passphraseInput: String = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(l10n.text(.keyAgentTitle), systemImage: "person.badge.key.fill")
                    .font(.title3.bold())
                Spacer()
                Button(l10n.text(.refresh)) { appState.refreshAgentState() }
                Button(l10n.text(.close)) { dismiss() }
            }
            .padding(14)

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                // Socket Daemon Controls (Direct builds) or App Sandbox Notice (MAS builds)
                if AppDistribution.supportsExternalAgentSocket {
                    GroupBox {
                        HStack(spacing: 12) {
                            Circle()
                                .fill(appState.isAgentSocketRunning ? Color.green : Color.gray)
                                .frame(width: 10, height: 10)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(l10n.text(.agentSocketPath)) (\(appState.isAgentSocketRunning ? l10n.text(.agentRunning) : l10n.text(.agentStopped)))")
                                    .font(.caption.bold())
                                Text(appState.keyAgent.socketPath)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            Spacer()
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString("export SSH_AUTH_SOCK=\"\(appState.keyAgent.socketPath)\"", forType: .string)
                            } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .help("Copy export SSH_AUTH_SOCK")

                            Button(appState.isAgentSocketRunning ? l10n.text(.stopAgentServer) : l10n.text(.startAgentServer)) {
                                appState.toggleAgentServer()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(6)
                    }
                } else {
                    GroupBox {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.shield.fill")
                                .foregroundStyle(.green)
                            Text(l10n.text(.sandboxAgentNotice))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(6)
                    }
                }

                if let err = errorMessage {
                    Text(err).font(.caption).foregroundStyle(.red)
                }

                // Built-in Agent Keys (PPK & OpenSSH)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(l10n.text(.builtinAgentSection)).font(.headline)
                        Spacer()
                        Button {
                            pickKeyToAdd()
                        } label: {
                            Label(l10n.text(.addKeyToAgent), systemImage: "plus")
                        }
                        .controlSize(.small)

                        Button(role: .destructive) {
                            appState.keyAgent.removeAllKeys()
                        } label: {
                            Text(l10n.text(.removeAllKeys))
                        }
                        .disabled(appState.builtinAgentIdentities.isEmpty)
                        .controlSize(.small)
                    }

                    if appState.builtinAgentIdentities.isEmpty {
                        Text(l10n.text(.noKeysLoaded))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 80)
                            .background(Color(nsColor: .controlBackgroundColor))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    } else {
                        List(appState.builtinAgentIdentities) { identity in
                            HStack {
                                Image(systemName: "key.fill").foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(identity.comment.isEmpty ? identity.algorithm : identity.comment)
                                        .font(.body)
                                    Text("\(identity.algorithm) · \(identity.fingerprintSHA256)")
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(role: .destructive) {
                                    appState.keyAgent.removeKey(publicKeyBlob: identity.publicKeyBlob)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .frame(height: 150)
                    }
                }

                // macOS System ssh-agent (outside App Sandbox)
                if AppDistribution.supportsSystemSSHAgent {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(l10n.text(.systemAgentSection)).font(.headline)
                        if appState.systemAgentIdentities.isEmpty {
                            Text(SystemSSHAgentClient().isAvailable ? l10n.text(.noKeysLoaded) : l10n.text(.systemAgentUnavailable))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, minHeight: 60)
                                .background(Color(nsColor: .controlBackgroundColor))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        } else {
                            List(appState.systemAgentIdentities) { identity in
                                HStack {
                                    Image(systemName: "apple.terminal").foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(identity.comment.isEmpty ? identity.algorithm : identity.comment)
                                        Text("\(identity.algorithm) · \(identity.fingerprintSHA256)")
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .frame(height: 110)
                        }
                    }
                }
            }
            .padding(16)
        }
        .frame(width: 680, height: 520)
        .onAppear { appState.refreshAgentState() }
        .sheet(isPresented: Binding(get: { pendingKeyURL != nil }, set: { if !$0 { pendingKeyURL = nil } })) {
            VStack(alignment: .leading, spacing: 12) {
                Text(l10n.text(.keyPassphrase)).font(.headline)
                SecureField(l10n.text(.passphrase), text: $passphraseInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { loadPendingKey() }
                HStack {
                    Spacer()
                    Button(l10n.text(.cancel)) { pendingKeyURL = nil }
                    Button(l10n.text(.ok)) { loadPendingKey() }.buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
            .frame(width: 340)
        }
    }

    private func pickKeyToAdd() {
        errorMessage = nil
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        SandboxBookmarkManager.shared.saveBookmark(for: url)

        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            if OpenSSHKeyCodec.isEncryptedKey(text: text) {
                passphraseInput = ""
                pendingKeyURL = url
            } else {
                try appState.keyAgent.addKeyFile(at: url.path)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadPendingKey() {
        guard let url = pendingKeyURL else { return }
        do {
            try appState.keyAgent.addKeyFile(at: url.path, passphrase: passphraseInput)
            pendingKeyURL = nil
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
