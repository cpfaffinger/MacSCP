import SwiftUI
import MacSCPCore

struct SyncDialogView: View {
    @ObservedObject var commander: CommanderViewModel
    @ObservedObject var l10n = LocalizationManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var config: SyncConfiguration
    @State private var diffItems: [SyncDiffItem] = []
    @State private var isScanning = false
    @State private var isSyncing = false
    @State private var progressText = ""
    @State private var syncResult: SyncResult?
    @State private var errorMessage: String?

    init(commander: CommanderViewModel) {
        self.commander = commander
        _config = State(initialValue: SyncConfiguration(
            localRoot: commander.localPath,
            remoteRoot: commander.remotePath,
            direction: .localToRemote,
            deleteOrphans: false,
            compareSize: true,
            compareTimestamp: true,
            includeHiddenFiles: commander.showHiddenFiles
        ))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(l10n.text(.syncTitle), systemImage: "arrow.triangle.2.circlepath")
                    .font(.title3.bold())
                Spacer()
                Button(l10n.text(.close)) { dismiss() }
            }
            .padding(14)

            Divider()

            Form {
                TextField(l10n.text(.syncLocalDir), text: $config.localRoot)
                TextField(l10n.text(.syncRemoteDir), text: $config.remoteRoot)

                Picker(l10n.text(.syncDirection), selection: $config.direction) {
                    Text(l10n.text(.syncLocalToRemote)).tag(SyncDirection.localToRemote)
                    Text(l10n.text(.syncRemoteToLocal)).tag(SyncDirection.remoteToLocal)
                    Text(l10n.text(.syncBoth)).tag(SyncDirection.both)
                }
                .pickerStyle(.segmented)

                HStack(spacing: 18) {
                    Toggle(l10n.text(.syncCompareSize), isOn: $config.compareSize)
                    Toggle(l10n.text(.syncCompareTimestamp), isOn: $config.compareTimestamp)
                    Toggle(l10n.text(.syncDeleteOrphans), isOn: $config.deleteOrphans)
                }
            }
            .formStyle(.grouped)
            .frame(height: 210)

            Divider()

            // Diff Preview Table
            VStack(spacing: 6) {
                HStack {
                    Button {
                        Task { await runPreview() }
                    } label: {
                        Label(l10n.text(.syncPreview), systemImage: "magnifyingglass")
                    }
                    .disabled(isScanning || isSyncing)

                    if isScanning || isSyncing {
                        ProgressView().controlSize(.small)
                        Text(progressText).font(.caption).foregroundStyle(.secondary)
                    }

                    Spacer()

                    if !diffItems.isEmpty {
                        let uploads = diffItems.filter { $0.selected && $0.action == .upload }.count
                        let downloads = diffItems.filter { $0.selected && $0.action == .download }.count
                        let deletes = diffItems.filter { $0.selected && ($0.action == .deleteLocal || $0.action == .deleteRemote) }.count
                        Text(l10n.format(.syncSummaryFormat, uploads, downloads, deletes))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)

                if let err = errorMessage {
                    Text(err).font(.caption).foregroundStyle(.red).padding(.horizontal, 14)
                }

                if let res = syncResult {
                    HStack {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text("Uploaded: \(res.uploadedCount), Downloaded: \(res.downloadedCount), Deleted: \(res.deletedCount), Dirs: \(res.createdDirectoriesCount), Errors: \(res.failedItems.count)")
                            .font(.caption)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color.green.opacity(0.12))
                }

                if diffItems.isEmpty && !isScanning {
                    Text(l10n.text(.syncNoChanges))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach($diffItems) { $item in
                            HStack(spacing: 10) {
                                Toggle("", isOn: $item.selected).labelsHidden()
                                actionBadge(item.action)
                                Text(item.relativePath)
                                    .font(.system(.caption, design: .monospaced))
                                    .lineLimit(1)
                                Spacer()
                                Text(item.reason)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listStyle(.inset)
                }
            }

            Divider()

            HStack {
                Spacer()
                Button(l10n.text(.cancel)) { dismiss() }
                Button {
                    Task { await runSync() }
                } label: {
                    Label(l10n.text(.syncStart), systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(diffItems.filter(\.selected).isEmpty || isScanning || isSyncing)
            }
            .padding(12)
        }
        .frame(width: 720, height: 560)
        .task {
            await runPreview()
        }
    }

    private func runPreview() async {
        guard let ops = commander.connection.fileOperations else { return }
        isScanning = true
        syncResult = nil
        errorMessage = nil
        progressText = "Scanning..."
        defer { isScanning = false }

        do {
            diffItems = try await DirectorySyncEngine.previewSync(config: config, remote: ops)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func runSync() async {
        guard let ops = commander.connection.fileOperations else { return }
        isSyncing = true
        errorMessage = nil
        defer { isSyncing = false }

        let result = await DirectorySyncEngine.executeSync(
            items: diffItems,
            config: config,
            remote: ops
        ) { current, total, item in
            Task { @MainActor in
                progressText = "[\(current)/\(total)] \(item.relativePath)"
            }
        }
        syncResult = result
        commander.refreshLocal()
        await commander.refreshRemote()
    }

    @ViewBuilder
    private func actionBadge(_ action: SyncActionType) -> some View {
        let (text, color): (String, Color) = {
            switch action {
            case .upload: return (l10n.text(.syncActionUpload), .blue)
            case .download: return (l10n.text(.syncActionDownload), .green)
            case .createRemoteDir: return ("Mkdir →", .blue)
            case .createLocalDir: return ("← Mkdir", .green)
            case .deleteLocal: return (l10n.text(.syncActionDeleteLocal), .red)
            case .deleteRemote: return (l10n.text(.syncActionDeleteRemote), .red)
            case .skip: return (l10n.text(.syncActionSkip), .gray)
            }
        }()

        Text(text)
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.18))
            .foregroundStyle(color)
            .clipShape(Capsule())
            .frame(width: 95)
    }
}
