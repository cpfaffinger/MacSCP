import SwiftUI
import AppKit
import MacSCPCore

struct UpdateSheetView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var l10n = LocalizationManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var isChecking = false
    @State private var isInstalling = false
    @State private var status: UpdateCheckStatus?
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.app.fill")
                    .font(.largeTitle)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n.text(.checkForUpdates))
                        .font(.title3.bold())
                    Text("SCP for Mac v\(MacSCPVersion.current) · github.com/\(UpdateChecker.defaultRepo)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(l10n.text(.close)) { dismiss() }
            }

            Divider()

            if isChecking {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(l10n.text(.checkingForUpdates))
                }
                .frame(maxWidth: .infinity, minHeight: 110)
            } else if let err = errorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Button(l10n.text(.refresh)) {
                        Task { await checkNow() }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 110, alignment: .leading)
            } else if case .upToDate(let current) = status {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.title)
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n.text(.upToDateTitle)).font(.headline)
                        Text(l10n.format(.upToDateMessageFormat, current.description))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 110, alignment: .leading)
            } else if case .updateAvailable(let current, let latest) = status {
                VStack(alignment: .leading, spacing: 10) {
                    Text(l10n.text(.updateAvailableTitle))
                        .font(.headline)
                    Text(l10n.format(.updateAvailableMessageFormat, latest.version.description, current.description))
                        .font(.callout)

                    if !latest.releaseNotes.isEmpty {
                        ScrollView {
                            Text(latest.releaseNotes)
                                .font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                        }
                        .frame(height: 140)
                        .background(Color(nsColor: .textBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                    }

                    if isInstalling {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(l10n.text(.downloadingUpdate)).font(.caption)
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            NSWorkspace.shared.open(latest.htmlURL)
                        } label: {
                            Label(l10n.text(.openReleasePage), systemImage: "safari")
                        }

                        if let dmg = latest.dmgDownloadURL {
                            Button("Download .dmg") {
                                NSWorkspace.shared.open(dmg)
                            }
                        }

                        Spacer()

                        if latest.zipDownloadURL != nil {
                            Button {
                                Task { await install(latest) }
                            } label: {
                                Label(l10n.text(.installUpdateNow), systemImage: "arrow.down.circle.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isInstalling)
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 520)
        .task {
            if let existing = appState.availableUpdate {
                let current = SemanticVersion(string: MacSCPVersion.current) ?? SemanticVersion(major: 1, minor: 0, patch: 0)
                status = .updateAvailable(current: current, latest: existing)
            } else {
                await checkNow()
            }
        }
    }

    private func checkNow() async {
        isChecking = true
        errorMessage = nil
        defer { isChecking = false }
        do {
            let result = try await UpdateChecker.checkForUpdates()
            status = result
            if case .updateAvailable(_, let latest) = result {
                appState.availableUpdate = latest
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func install(_ release: GitHubReleaseInfo) async {
        isInstalling = true
        errorMessage = nil
        do {
            _ = try await UpdateChecker.downloadAndInstall(release: release)
            NSApplication.shared.terminate(nil)
        } catch {
            isInstalling = false
            errorMessage = error.localizedDescription
        }
    }
}
