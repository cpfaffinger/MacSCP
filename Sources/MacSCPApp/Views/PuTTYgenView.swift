import SwiftUI
import AppKit
import MacSCPCore

/// Native PuTTYgen equivalent for macOS: generate Ed25519/ECDSA/RSA keys, load & convert PPK v2/v3 <-> OpenSSH.
struct PuTTYgenView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var l10n = LocalizationManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var selectedAlgorithm: SSHKeyAlgorithm = .ed25519
    @State private var rsaBits: Int = 4096
    @State private var keyPair: SSHKeyPair?
    @State private var comment: String = "scp-for-mac-\(NSUserName())"
    @State private var passphrase: String = ""
    @State private var confirmPassphrase: String = ""
    @State private var statusMessage: String?
    @State private var isError: Bool = false
    @State private var isGenerating: Bool = false

    @State private var pendingEncryptedText: String?
    @State private var loadPassphraseInput: String = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(l10n.text(.puttyGenTitle), systemImage: "key.fill")
                    .font(.title3.bold())
                Spacer()
                Button(l10n.text(.close)) { dismiss() }
            }
            .padding(14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Key Generation & Load Section
                    GroupBox {
                        HStack(spacing: 12) {
                            Picker(l10n.text(.keyType), selection: $selectedAlgorithm) {
                                ForEach(SSHKeyAlgorithm.allCases) { alg in
                                    Text(alg.displayName).tag(alg)
                                }
                            }
                            .frame(width: 260)

                            if selectedAlgorithm == .rsa {
                                Picker(l10n.text(.keyBits), selection: $rsaBits) {
                                    Text("2048").tag(2048)
                                    Text("3072").tag(3072)
                                    Text("4096").tag(4096)
                                }
                                .frame(width: 140)
                            }

                            Spacer()

                            Button {
                                generateKey()
                            } label: {
                                Label(l10n.text(.generateKeyPair), systemImage: "wand.and.stars")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isGenerating)

                            Button {
                                loadKeyFromDisk()
                            } label: {
                                Label(l10n.text(.loadExistingKey), systemImage: "folder")
                            }
                        }
                        .padding(6)
                    }

                    if let msg = statusMessage {
                        HStack {
                            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(isError ? .red : .green)
                            Text(msg).font(.caption)
                            Spacer()
                        }
                        .padding(8)
                        .background((isError ? Color.red : Color.green).opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }

                    if let key = keyPair {
                        // Public Key & Fingerprints
                        GroupBox(l10n.text(.publicKeyOpenSSH)) {
                            VStack(alignment: .leading, spacing: 8) {
                                TextEditor(text: .constant(key.authorizedKeysLine))
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(height: 82)
                                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.25)))

                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("\(l10n.text(.fingerprintSHA256)): \(key.fingerprintSHA256)")
                                            .font(.system(.caption2, design: .monospaced))
                                            .textSelection(.enabled)
                                        Text("\(l10n.text(.fingerprintMD5)): \(key.fingerprintMD5)")
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                    }
                                    Spacer()
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(key.authorizedKeysLine, forType: .string)
                                    } label: {
                                        Label(l10n.text(.copyPublicKey), systemImage: "doc.on.doc")
                                    }

                                    Button {
                                        appState.keyAgent.addKey(key)
                                        setStatus("Loaded into SCP for Mac Key Agent (Pageant).", error: false)
                                    } label: {
                                        Label(l10n.text(.addToKeyAgent), systemImage: "person.badge.key")
                                    }
                                }
                            }
                            .padding(6)
                        }

                        // Metadata & Passphrase
                        GroupBox {
                            Form {
                                TextField(l10n.text(.keyComment), text: $comment)
                                    .onChange(of: comment) { _, newVal in
                                        keyPair?.comment = newVal
                                    }
                                SecureField(l10n.text(.keyPassphrase), text: $passphrase)
                                SecureField(l10n.text(.confirmPassphrase), text: $confirmPassphrase)
                            }
                            .padding(6)
                        }

                        // Export Actions (PPK v3, PPK v2, OpenSSH)
                        HStack(spacing: 10) {
                            Button {
                                savePPK(version: .v3)
                            } label: {
                                Label(l10n.text(.savePPKv3), systemImage: "square.and.arrow.down")
                            }
                            .buttonStyle(.borderedProminent)

                            Button {
                                savePPK(version: .v2)
                            } label: {
                                Label(l10n.text(.savePPKv2), systemImage: "square.and.arrow.down")
                            }

                            Button {
                                saveOpenSSH()
                            } label: {
                                Label(l10n.text(.saveOpenSSH), systemImage: "doc.badge.gearshape")
                            }

                            Spacer()
                        }
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 720, height: 540)
        .sheet(isPresented: Binding(get: { pendingEncryptedText != nil }, set: { if !$0 { pendingEncryptedText = nil } })) {
            VStack(alignment: .leading, spacing: 12) {
                Text(l10n.text(.keyPassphrase)).font(.headline)
                SecureField(l10n.text(.passphrase), text: $loadPassphraseInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { decryptPendingKey() }
                HStack {
                    Spacer()
                    Button(l10n.text(.cancel)) { pendingEncryptedText = nil }
                    Button(l10n.text(.ok)) { decryptPendingKey() }.buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
            .frame(width: 340)
        }
    }

    private func generateKey() {
        isGenerating = true
        let alg = selectedAlgorithm
        let bits = rsaBits
        let comm = comment
        Task.detached(priority: .userInitiated) {
            do {
                let generated = try SSHKeyPair.generate(algorithm: alg, rsaBits: bits, comment: comm)
                await MainActor.run {
                    self.keyPair = generated
                    self.isGenerating = false
                    self.setStatus(self.l10n.text(.keyGeneratedSuccess), error: false)
                }
            } catch {
                await MainActor.run {
                    self.isGenerating = false
                    self.setStatus(error.localizedDescription, error: true)
                }
            }
        }
    }

    private func loadKeyFromDisk() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            if OpenSSHKeyCodec.isEncryptedKey(text: text) {
                loadPassphraseInput = ""
                pendingEncryptedText = text
            } else {
                let loaded = try OpenSSHKeyCodec.loadAnyPrivateKey(text: text)
                applyLoadedKey(loaded)
            }
        } catch {
            setStatus(error.localizedDescription, error: true)
        }
    }

    private func decryptPendingKey() {
        guard let text = pendingEncryptedText else { return }
        do {
            let loaded = try OpenSSHKeyCodec.loadAnyPrivateKey(text: text, passphrase: loadPassphraseInput)
            pendingEncryptedText = nil
            applyLoadedKey(loaded)
        } catch {
            setStatus(error.localizedDescription, error: true)
        }
    }

    private func applyLoadedKey(_ loaded: SSHKeyPair) {
        keyPair = loaded
        comment = loaded.comment
        selectedAlgorithm = loaded.algorithm
        setStatus(l10n.text(.keyLoadedSuccess), error: false)
    }

    private func savePPK(version: PPKFormatVersion) {
        guard let key = keyPair else { return }
        guard passphrase == confirmPassphrase else {
            setStatus(l10n.text(.passphraseMismatch), error: true)
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "id_\(key.algorithm.rawValue.replacingOccurrences(of: "ssh-", with: "")).ppk"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let ppkText = try PPKCodec.serialize(
                keyPair: key,
                version: version,
                passphrase: passphrase.isEmpty ? nil : passphrase
            )
            try ppkText.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            setStatus("\(l10n.text(.keySavedSuccess)) (\(url.lastPathComponent))", error: false)
        } catch {
            setStatus(error.localizedDescription, error: true)
        }
    }

    private func saveOpenSSH() {
        guard let key = keyPair else { return }
        guard passphrase == confirmPassphrase else {
            setStatus(l10n.text(.passphraseMismatch), error: true)
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "id_\(key.algorithm.rawValue.replacingOccurrences(of: "ssh-", with: ""))"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let text = try OpenSSHKeyCodec.serializeOpenSSH(
                keyPair: key,
                passphrase: passphrase.isEmpty ? nil : passphrase
            )
            try text.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            // Also write matching .pub file
            let pubURL = url.appendingPathExtension("pub")
            try (key.authorizedKeysLine + "\n").write(to: pubURL, atomically: true, encoding: .utf8)
            setStatus("\(l10n.text(.keySavedSuccess)) (\(url.lastPathComponent) + .pub)", error: false)
        } catch {
            setStatus(error.localizedDescription, error: true)
        }
    }

    private func setStatus(_ msg: String, error: Bool) {
        statusMessage = msg
        isError = error
    }
}
