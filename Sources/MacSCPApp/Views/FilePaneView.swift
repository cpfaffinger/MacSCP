import SwiftUI
import UniformTypeIdentifiers
import MacSCPCore

struct FilePaneView: View {
    let title: String
    let isRemote: Bool
    @Binding var currentPath: String
    let files: [RemoteFile]
    @Binding var selection: Set<String>
    let isBusy: Bool
    let protocolBadge: String?

    let onNavigate: (String) -> Void
    let onRefresh: () -> Void
    let onPrimaryTransfer: () -> Void
    let onNewFolder: (String) -> Void
    let onRename: (RemoteFile, String) -> Void
    let onDelete: (RemoteFile) -> Void
    var onEditRemote: ((RemoteFile) -> Void)? = nil
    var onChmodRemote: ((RemoteFile, UInt32) -> Void)? = nil
    var onDropFileURLs: (([URL]) -> Void)? = nil
    var isAccessDenied: Bool = false
    var onChooseLocalFolder: (() -> Void)? = nil

    @ObservedObject private var l10n = LocalizationManager.shared
    @State private var editablePath: String = ""
    @State private var filterText: String = ""
    @State private var isDropTargeted: Bool = false

    @State private var showNewFolderSheet = false
    @State private var newFolderName = ""
    @State private var renamingFile: RemoteFile?
    @State private var renameText = ""
    @State private var deletingFile: RemoteFile?
    @State private var chmodFile: RemoteFile?

    private var filteredFiles: [RemoteFile] {
        guard !filterText.isEmpty else { return files }
        return files.filter { $0.isParentEntry || $0.name.localizedCaseInsensitiveContains(filterText) }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Pane Header Bar
            HStack(spacing: 6) {
                Image(systemName: isRemote ? "server.rack" : "desktopcomputer")
                    .foregroundStyle(isRemote ? Color.accentColor : Color.secondary)
                Text(title)
                    .font(.headline)
                if let badge = protocolBadge {
                    Text(badge)
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(badge == "SFTP" ? Color.green.opacity(0.2) : Color.orange.opacity(0.2))
                        .foregroundStyle(badge == "SFTP" ? Color.green : Color.orange)
                        .clipShape(Capsule())
                }
                Spacer()
                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(l10n.format(.itemsCountFormat, max(0, files.filter { !$0.isParentEntry }.count)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor))

            // Path & Mini Toolbar
            HStack(spacing: 5) {
                Button {
                    let parent = URL(fileURLWithPath: currentPath).deletingLastPathComponent().path
                    onNavigate(parent.isEmpty ? "/" : parent)
                } label: {
                    Image(systemName: "arrow.up.to.line")
                }
                .help(l10n.text(.parentDirectory))
                .buttonStyle(.bordered)
                .controlSize(.small)

                TextField("", text: $editablePath)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .onSubmit {
                        onNavigate(editablePath)
                    }

                Button {
                    onRefresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help(l10n.text(.refresh))
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    newFolderName = ""
                    showNewFolderSheet = true
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .help(l10n.text(.newDirectory))
                .buttonStyle(.bordered)
                .controlSize(.small)

                if !isRemote, let onChooseLocalFolder {
                    Button {
                        onChooseLocalFolder()
                    } label: {
                        Image(systemName: "folder.badge.gearshape")
                    }
                    .help(l10n.text(.chooseLocalFolder))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                TextField("Filter", text: $filterText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                    .controlSize(.small)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)

            Divider()

            if isAccessDenied, let onChooseLocalFolder {
                VStack(spacing: 12) {
                    Image(systemName: "lock.doc")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    Text(l10n.text(.sandboxFolderAccessHint))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                    Button {
                        onChooseLocalFolder()
                    } label: {
                        Label(l10n.text(.grantFolderAccess), systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(20)
            } else {
            // File Table
            Table(filteredFiles, selection: $selection) {
                TableColumn(l10n.text(.nameColumn)) { file in
                    HStack(spacing: 6) {
                        Image(systemName: iconForFile(file))
                            .foregroundStyle(colorForFile(file))
                            .frame(width: 16)
                        Text(file.name)
                            .lineLimit(1)
                        if file.isSymlink, let target = file.symlinkTarget {
                            Text("→ \(target)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        handleDoubleClick(file)
                    }
                }
                .width(min: 150, ideal: 230)

                TableColumn(l10n.text(.sizeColumn)) { file in
                    Text(file.formattedSize)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 65, ideal: 80, max: 110)

                TableColumn(l10n.text(.modifiedColumn)) { file in
                    Text(formatDate(file.modifiedAt))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .width(min: 100, ideal: 130, max: 170)

                TableColumn(l10n.text(.permissionsColumn)) { file in
                    Text(file.isParentEntry ? "" : file.permissionsSymbolicString)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .width(min: 80, ideal: 90, max: 110)

                TableColumn(l10n.text(.ownerColumn)) { file in
                    Text(file.isParentEntry ? "" : file.owner)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .width(min: 55, ideal: 75, max: 110)
            }
            .contextMenu(forSelectionType: String.self) { ids in
                let selectedFile = ids.first.flatMap { id in files.first(where: { $0.id == id }) }
                if let file = selectedFile, !file.isParentEntry {
                    Button {
                        selection = ids
                        onPrimaryTransfer()
                    } label: {
                        Label(
                            isRemote ? l10n.text(.download) : l10n.text(.upload),
                            systemImage: isRemote ? "arrow.down.circle" : "arrow.up.circle"
                        )
                    }

                    if isRemote, !file.isDirectory, let onEditRemote {
                        Button {
                            onEditRemote(file)
                        } label: {
                            Label(l10n.text(.editRemoteFile), systemImage: "pencil")
                        }
                    }

                    Divider()

                    Button {
                        renamingFile = file
                        renameText = file.name
                    } label: {
                        Label(l10n.text(.rename), systemImage: "character.cursor.ibeam")
                    }

                    if isRemote, onChmodRemote != nil {
                        Button {
                            chmodFile = file
                        } label: {
                            Label(l10n.text(.changePermissions), systemImage: "lock.shield")
                        }
                    }

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(file.fullPath, forType: .string)
                    } label: {
                        Label(l10n.text(.copy) + " Path", systemImage: "doc.on.doc")
                    }

                    Divider()

                    Button(role: .destructive) {
                        deletingFile = file
                    } label: {
                        Label(l10n.text(.delete), systemImage: "trash")
                    }
                } else {
                    Button {
                        onRefresh()
                    } label: {
                        Label(l10n.text(.refresh), systemImage: "arrow.clockwise")
                    }
                    Button {
                        newFolderName = ""
                        showNewFolderSheet = true
                    } label: {
                        Label(l10n.text(.newDirectory), systemImage: "folder.badge.plus")
                    }
                }
            } primaryAction: { ids in
                if let id = ids.first, let file = files.first(where: { $0.id == id }) {
                    handleDoubleClick(file)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(isDropTargeted ? Color.accentColor : Color.clear, lineWidth: 2)
            )
            .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { providers in
                guard isRemote, let onDropFileURLs else { return false }
                var urls: [URL] = []
                let group = DispatchGroup()
                for provider in providers {
                    group.enter()
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in
                        if let url { urls.append(url) }
                        group.leave()
                    }
                }
                group.notify(queue: .main) {
                    if !urls.isEmpty { onDropFileURLs(urls) }
                }
                return true
            }
            }
        }
        .onAppear { editablePath = currentPath }
        .onChange(of: currentPath) { _, newVal in editablePath = newVal }
        .sheet(isPresented: $showNewFolderSheet) {
            PromptTextSheet(
                title: l10n.text(.newDirectory),
                placeholder: l10n.text(.enterNewFolderName),
                text: $newFolderName,
                onConfirm: {
                    let trimmed = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { onNewFolder(trimmed) }
                    showNewFolderSheet = false
                },
                onCancel: { showNewFolderSheet = false }
            )
        }
        .sheet(item: $renamingFile) { file in
            PromptTextSheet(
                title: l10n.text(.rename),
                placeholder: l10n.text(.enterNewName),
                text: $renameText,
                onConfirm: {
                    let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty && trimmed != file.name {
                        onRename(file, trimmed)
                    }
                    renamingFile = nil
                },
                onCancel: { renamingFile = nil }
            )
        }
        .sheet(item: $chmodFile) { file in
            ChmodSheet(file: file) { newMode in
                onChmodRemote?(file, newMode)
                chmodFile = nil
            } onCancel: {
                chmodFile = nil
            }
        }
        .alert(
            l10n.text(.confirmDeleteTitle),
            isPresented: Binding(get: { deletingFile != nil }, set: { if !$0 { deletingFile = nil } }),
            presenting: deletingFile
        ) { file in
            Button(l10n.text(.delete), role: .destructive) {
                onDelete(file)
                deletingFile = nil
            }
            Button(l10n.text(.cancel), role: .cancel) {
                deletingFile = nil
            }
        } message: { file in
            Text(l10n.format(.confirmDeleteMessageFormat, file.name))
        }
    }

    private func handleDoubleClick(_ file: RemoteFile) {
        if file.isParentEntry || file.isDirectory {
            onNavigate(file.fullPath)
        } else if isRemote, let onEditRemote {
            onEditRemote(file)
        } else {
            onPrimaryTransfer()
        }
    }

    private func iconForFile(_ file: RemoteFile) -> String {
        if file.isParentEntry { return "arrow.turn.up.left" }
        if file.isSymlink { return "link" }
        if file.isDirectory { return "folder.fill" }
        return "doc"
    }

    private func colorForFile(_ file: RemoteFile) -> Color {
        if file.isParentEntry { return .secondary }
        if file.isDirectory { return .accentColor }
        if file.isSymlink { return .purple }
        return .secondary
    }

    private func formatDate(_ date: Date?) -> String {
        guard let date else { return "" }
        return Self.dateFormatter.string(from: date)
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()
}

struct PromptTextSheet: View {
    let title: String
    let placeholder: String
    @Binding var text: String
    let onConfirm: () -> Void
    let onCancel: () -> Void
    @ObservedObject var l10n = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            TextField(placeholder, text: $text)
                .textFieldStyle(.roundedBorder)
                .onSubmit { onConfirm() }
            HStack {
                Spacer()
                Button(l10n.text(.cancel), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(l10n.text(.ok), action: onConfirm)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 340)
    }
}

struct ChmodSheet: View {
    let file: RemoteFile
    let onApply: (UInt32) -> Void
    let onCancel: () -> Void

    @ObservedObject var l10n = LocalizationManager.shared
    @State private var mode: UInt32

    init(file: RemoteFile, onApply: @escaping (UInt32) -> Void, onCancel: @escaping () -> Void) {
        self.file = file
        self.onApply = onApply
        self.onCancel = onCancel
        _mode = State(initialValue: file.permissions & 0o777)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("\(l10n.text(.changePermissions)): \(file.name)")
                .font(.headline)

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    Text("")
                    Text(l10n.text(.readPerm)).font(.caption.bold())
                    Text(l10n.text(.writePerm)).font(.caption.bold())
                    Text(l10n.text(.executePerm)).font(.caption.bold())
                }
                permRow(l10n.text(.ownerPermissions), r: 0o400, w: 0o200, x: 0o100)
                permRow(l10n.text(.groupPermissions), r: 0o040, w: 0o020, x: 0o010)
                permRow(l10n.text(.otherPermissions), r: 0o004, w: 0o002, x: 0o001)
            }

            HStack {
                Text(l10n.text(.octalPermissions) + ":")
                Text(String(format: "%04o", mode))
                    .font(.system(.body, design: .monospaced).bold())
            }

            HStack {
                Spacer()
                Button(l10n.text(.cancel), action: onCancel)
                Button(l10n.text(.apply)) {
                    onApply(mode)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 340)
    }

    private func permRow(_ label: String, r: UInt32, w: UInt32, x: UInt32) -> some View {
        GridRow {
            Text(label)
            Toggle("", isOn: bitBinding(r)).labelsHidden()
            Toggle("", isOn: bitBinding(w)).labelsHidden()
            Toggle("", isOn: bitBinding(x)).labelsHidden()
        }
    }

    private func bitBinding(_ mask: UInt32) -> Binding<Bool> {
        Binding(
            get: { (mode & mask) != 0 },
            set: { enabled in
                if enabled { mode |= mask } else { mode &= ~mask }
            }
        )
    }
}
