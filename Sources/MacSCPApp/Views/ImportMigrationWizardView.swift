import SwiftUI
import AppKit
import MacSCPCore

struct PendingImportPayload: Identifiable {
    let id = UUID()
    let sourceName: String
    let sourceURL: URL
    let sessions: [SessionProfile]
}

/// Wizard shown after selecting a WinSCP `.ini` or PuTTY `.reg` file.
/// Auto-detects the common Windows PPK base folder, suggests the matching macOS folder,
/// verifies every key file live on disk, and previews the imported folder hierarchy.
struct ImportMigrationWizardView: View {
    let payload: PendingImportPayload
    let onImport: ([SessionProfile]) -> Void
    let onCancel: () -> Void

    @ObservedObject var l10n = LocalizationManager.shared

    @State private var windowsBasePath: String = ""
    @State private var macTargetPath: String = ""
    @State private var resetWindowsLocalDirs: Bool = true

    private var verifications: [KeyPathVerification] {
        PathMigrationEngine.verifyKeyPaths(
            originalSessions: payload.sessions,
            keyWindowsBase: windowsBasePath,
            keyMacTarget: macTargetPath
        )
    }

    private var foundCount: Int {
        verifications.filter(\.existsOnDisk).count
    }

    private var distinctFolders: [String] {
        Array(Set(payload.sessions.map(\.folder).filter { !$0.isEmpty })).sorted()
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n.text(.importWizardTitle))
                        .font(.title3.bold())
                    Text("\(payload.sourceName) · \(payload.sessions.count) sessions · \(distinctFolders.count) folders")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(l10n.text(.cancel), action: onCancel)
            }
            .padding(16)

            Divider()

            // Path Migration Controls
            VStack(alignment: .leading, spacing: 12) {
                if !verifications.isEmpty {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(l10n.text(.detectedWindowsBase))
                                    .font(.caption.bold())
                                TextField("C:\\Users\\...\\SSH Keys", text: $windowsBasePath)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(.caption, design: .monospaced))
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                Text(l10n.text(.targetMacFolder))
                                    .font(.caption.bold())
                                HStack {
                                    TextField("/Users/.../SSH Keys", text: $macTargetPath)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.system(.caption, design: .monospaced))
                                    Button(l10n.text(.browse)) {
                                        pickTargetFolder()
                                    }
                                }
                            }

                            HStack(spacing: 8) {
                                Image(systemName: foundCount == verifications.count ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(foundCount == verifications.count ? .green : .orange)
                                Text(l10n.format(.keysVerifiedFormat, foundCount, verifications.count))
                                    .font(.caption.bold())
                                    .foregroundStyle(foundCount == verifications.count ? .green : .orange)
                                Spacer()
                            }
                        }
                        .padding(6)
                    }
                }

                Toggle(l10n.text(.resetWindowsLocalDirs), isOn: $resetWindowsLocalDirs)
                    .font(.callout)
            }
            .padding(16)

            Divider()

            // Preview Table of Sessions & Migrated Key Paths
            List(payload.sessions) { session in
                sessionPreviewRow(session)
            }
            .listStyle(.inset)

            Divider()

            // Footer
            HStack {
                if !distinctFolders.isEmpty {
                    Text("Folders: \(distinctFolders.prefix(6).joined(separator: ", "))\(distinctFolders.count > 6 ? "…" : "")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button(l10n.text(.cancel), action: onCancel)
                Button {
                    let migrated = PathMigrationEngine.applyMigration(
                        to: payload.sessions,
                        keyWindowsBase: windowsBasePath,
                        keyMacTarget: macTargetPath,
                        resetWindowsLocalDirsToHome: resetWindowsLocalDirs
                    )
                    onImport(migrated)
                } label: {
                    Label("\(l10n.text(.importNow)) (\(payload.sessions.count))", systemImage: "square.and.arrow.down.fill")
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(14)
        }
        .frame(width: 780, height: 560)
        .onAppear {
            let keyPaths = payload.sessions.compactMap(\.privateKeyPath)
            if let detected = PathMigrationEngine.detectCommonBaseFolder(from: keyPaths) {
                windowsBasePath = detected
                macTargetPath = PathMigrationEngine.suggestMacTargetFolder(
                    forWindowsBase: detected,
                    sourceFileURL: payload.sourceURL
                )
            } else {
                macTargetPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh").path
            }
        }
    }

    private func sessionPreviewRow(_ session: SessionProfile) -> some View {
        let ver = verifications.first(where: { $0.id == session.id })
        return HStack(spacing: 10) {
            if let ver {
                Image(systemName: ver.existsOnDisk ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(ver.existsOnDisk ? .green : .orange)
                    .help(ver.existsOnDisk ? l10n.text(.keyStatusFound) : l10n.text(.keyStatusMissing))
            } else {
                Image(systemName: "key.slash")
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if !session.folder.isEmpty {
                        Text(session.folder)
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.16))
                            .foregroundStyle(Color.accentColor)
                            .clipShape(Capsule())
                    }
                    Text(session.name)
                        .font(.callout.bold())
                    Text("(\(session.displayAddress))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let ver {
                    Text(ver.migratedPath)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(ver.existsOnDisk ? Color.secondary : Color.orange)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer()
        }
        .padding(.vertical, 2)
    }

    private func pickTargetFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if !macTargetPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (macTargetPath as NSString).expandingTildeInPath)
        }
        if panel.runModal() == .OK, let url = panel.url {
            SandboxBookmarkManager.shared.saveBookmark(for: url)
            macTargetPath = url.path
        }
    }
}
