import SwiftUI
import AppKit
import UniformTypeIdentifiers
import MacSCPCore

/// Recursive folder tree node for displaying nested WinSCP/PuTTY folders cleanly in the sidebar.
struct SessionFolderNode: Identifiable {
    let id: String
    let name: String
    let fullPath: String
    var subfolders: [SessionFolderNode]
    var sessions: [SessionProfile]

    var totalSessionCount: Int {
        sessions.count + subfolders.reduce(0) { $0 + $1.totalSessionCount }
    }

    var flattenedSessions: [SessionProfile] {
        subfolders.flatMap(\.flattenedSessions) + sessions
    }

    static func flattenTree(folders: [SessionFolderNode], rootSessions: [SessionProfile]) -> [SessionProfile] {
        folders.flatMap(\.flattenedSessions) + rootSessions
    }

    static func buildTree(sessions: [SessionProfile], explicitFolders: [String]) -> (rootSessions: [SessionProfile], folders: [SessionFolderNode]) {
        class Builder {
            let name: String
            let fullPath: String
            var children: [String: Builder] = [:]
            var sessions: [SessionProfile] = []
            init(name: String, fullPath: String) {
                self.name = name
                self.fullPath = fullPath
            }
            func toNode() -> SessionFolderNode {
                SessionFolderNode(
                    id: "folder:\(fullPath)",
                    name: name,
                    fullPath: fullPath,
                    subfolders: children.values
                        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                        .map { $0.toNode() },
                    sessions: sessions.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                )
            }
        }

        let root = Builder(name: "", fullPath: "")

        func ensureFolder(_ path: String) -> Builder {
            let parts = path.split(separator: "/").map(String.init)
            var current = root
            var acc = ""
            for part in parts {
                acc = acc.isEmpty ? part : "\(acc)/\(part)"
                if let existing = current.children[part] {
                    current = existing
                } else {
                    let node = Builder(name: part, fullPath: acc)
                    current.children[part] = node
                    current = node
                }
            }
            return current
        }

        for f in explicitFolders where !f.isEmpty {
            _ = ensureFolder(f)
        }

        var rootSessions: [SessionProfile] = []
        for s in sessions {
            let trimmed = s.folder.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            if trimmed.isEmpty {
                rootSessions.append(s)
            } else {
                ensureFolder(trimmed).sessions.append(s)
            }
        }

        rootSessions.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let topFolders = root.children.values
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { $0.toNode() }
        return (rootSessions, topFolders)
    }
}

struct SessionFolderDisclosureView: View {
    let node: SessionFolderNode
    @Binding var selectedID: UUID?
    let onConnectCommander: (SessionProfile) -> Void
    let onConnectPuTTY: (SessionProfile) -> Void
    let onDuplicate: (SessionProfile) -> Void
    let onDelete: (SessionProfile) -> Void
    let onDeleteFolder: (SessionFolderNode) -> Void

    @ObservedObject private var l10n = LocalizationManager.shared
    @State private var isExpanded: Bool = true
    @State private var isHoveringHeader: Bool = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            ForEach(node.subfolders) { child in
                SessionFolderDisclosureView(
                    node: child,
                    selectedID: $selectedID,
                    onConnectCommander: onConnectCommander,
                    onConnectPuTTY: onConnectPuTTY,
                    onDuplicate: onDuplicate,
                    onDelete: onDelete,
                    onDeleteFolder: onDeleteFolder
                )
            }
            ForEach(node.sessions) { session in
                sessionRow(session)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isExpanded ? "folder.fill" : "folder")
                    .foregroundStyle(Color.accentColor)
                Text(node.name)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                if isHoveringHeader {
                    Button {
                        onDeleteFolder(node)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(l10n.text(.deleteFolder))
                }
                Text("\(node.totalSessionCount)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.14))
                    .clipShape(Capsule())
            }
            .contentShape(Rectangle())
            .onHover { hovering in
                isHoveringHeader = hovering
            }
            .contextMenu {
                Button(role: .destructive) {
                    onDeleteFolder(node)
                } label: {
                    Label(l10n.text(.deleteFolder), systemImage: "trash")
                }
            }
        }
    }

    private func sessionRow(_ session: SessionProfile) -> some View {
        let isSelected = selectedID == session.id
        return HStack(spacing: 6) {
            Image(systemName: session.protocolType == .sshOnly ? "terminal" : "server.rack")
                .font(.caption)
                .foregroundStyle(isSelected ? Color.white : Color.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.name)
                    .font(.callout)
                    .lineLimit(1)
                Text(session.displayAddress)
                    .font(.caption2)
                    .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(isSelected ? Color.accentColor : Color.clear)
        .foregroundStyle(isSelected ? Color.white : Color.primary)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            selectedID = session.id
            onConnectCommander(session)
        }
        .onTapGesture {
            selectedID = session.id
        }
        .contextMenu {
            Button(l10n.text(.connectCommander)) { onConnectCommander(session) }
            Button(l10n.text(.connectPuTTY)) { onConnectPuTTY(session) }
            Divider()
            Button(l10n.text(.duplicate)) { onDuplicate(session) }
            Button(l10n.text(.delete), role: .destructive) { onDelete(session) }
        }
    }
}

struct SiteManagerView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var l10n = LocalizationManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var selectedID: UUID?
    @State private var draft: SessionProfile = SessionProfile()
    @State private var draftPassword: String = ""
    @State private var draftPassphrase: String = ""
    @State private var searchText: String = ""
    @State private var editorTab: Int = 0

    @State private var importFeedback: String?
    @State private var pendingImport: PendingImportPayload?
    @State private var showNewFolderSheet = false
    @State private var newFolderText = ""
    @State private var showDeleteAllConfirm = false
    @State private var folderPendingDelete: SessionFolderNode?

    private var filteredSessions: [SessionProfile] {
        if searchText.isEmpty { return appState.sessions }
        return appState.sessions.filter {
            $0.name.localizedCaseInsensitiveContains(searchText) ||
            $0.host.localizedCaseInsensitiveContains(searchText) ||
            $0.folder.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var folderTree: (rootSessions: [SessionProfile], folders: [SessionFolderNode]) {
        let visibleFolders = searchText.isEmpty ? appState.folders : []
        return SessionFolderNode.buildTree(sessions: filteredSessions, explicitFolders: visibleFolders)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 8) {
                Label(l10n.text(.siteManager), systemImage: "server.rack")
                    .font(.title3.bold())
                Spacer()
                Menu {
                    Button(l10n.text(.importWinSCP)) { importWinSCPFile() }
                    Button(l10n.text(.importPuTTY)) { importPuTTYFile() }
                } label: {
                    Label(l10n.text(.importSessions), systemImage: "square.and.arrow.down")
                }
                .menuStyle(.borderedButton)

                Button {
                    exportWinSCPINIFile()
                } label: {
                    Label(l10n.text(.exportWinSCPINI), systemImage: "square.and.arrow.up")
                }
                .disabled(appState.sessions.isEmpty)

                Button(role: .destructive) {
                    showDeleteAllConfirm = true
                } label: {
                    Label(l10n.text(.deleteAllSessions), systemImage: "trash")
                }
                .disabled(appState.sessions.isEmpty && appState.folders.isEmpty)

                Button(l10n.text(.close)) { dismiss() }
            }
            .padding(14)

            if let fb = importFeedback {
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(fb).font(.caption)
                    Spacer()
                    Button(l10n.text(.close)) { importFeedback = nil }.buttonStyle(.borderless).font(.caption)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.green.opacity(0.12))
            }

            Divider()

            HSplitView {
                // Left Sidebar: Hierarchical Expandable Folder Tree
                VStack(spacing: 0) {
                    TextField(l10n.text(.searchSessions), text: $searchText)
                        .textFieldStyle(.roundedBorder)
                        .padding(8)

                    let tree = folderTree
                    let flatList = SessionFolderNode.flattenTree(folders: tree.folders, rootSessions: tree.rootSessions)
                    List {
                        ForEach(tree.folders) { folderNode in
                            SessionFolderDisclosureView(
                                node: folderNode,
                                selectedID: $selectedID,
                                onConnectCommander: { appState.openCommander(for: $0) },
                                onConnectPuTTY: { appState.openStandaloneTerminal(for: $0) },
                                onDuplicate: { s in
                                    if let copy = appState.duplicateSession(id: s.id) {
                                        selectSession(copy)
                                    }
                                },
                                onDelete: { s in
                                    appState.deleteSession(id: s.id)
                                    if selectedID == s.id { selectedID = nil }
                                },
                                onDeleteFolder: { folder in
                                    folderPendingDelete = folder
                                }
                            )
                        }

                        if !tree.rootSessions.isEmpty {
                            Section(l10n.text(.savedSessions)) {
                                ForEach(tree.rootSessions) { session in
                                    rootSessionRow(session)
                                }
                            }
                        }
                    }
                    .listStyle(.sidebar)
                    .focusable()
                    .onKeyPress(.upArrow) {
                        moveSelection(in: flatList, delta: -1)
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        moveSelection(in: flatList, delta: 1)
                        return .handled
                    }
                    .onKeyPress(.return) {
                        if let sel = selectedID, let found = flatList.first(where: { $0.id == sel }) {
                            appState.openCommander(for: found)
                            return .handled
                        }
                        return .ignored
                    }

                    Divider()

                    HStack(spacing: 6) {
                        Button {
                            let newProfile = SessionProfile(
                                name: l10n.text(.newSite),
                                folder: draft.folder,
                                terminalSettings: appState.settings.defaultTerminalSettings
                            )
                            appState.saveSession(newProfile)
                            selectSession(newProfile)
                        } label: {
                            Label(l10n.text(.newSite), systemImage: "plus")
                        }
                        .controlSize(.small)

                        Button {
                            newFolderText = ""
                            showNewFolderSheet = true
                        } label: {
                            Image(systemName: "folder.badge.plus")
                        }
                        .help(l10n.text(.newFolder))
                        .controlSize(.small)

                        Spacer()

                        Button(role: .destructive) {
                            if let id = selectedID {
                                appState.deleteSession(id: id)
                                selectedID = nil
                            }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .disabled(selectedID == nil)
                        .controlSize(.small)
                    }
                    .padding(8)
                }
                .frame(minWidth: 260, idealWidth: 295, maxWidth: 380)

                // Right Panel: Session Editor
                VStack(spacing: 0) {
                    TabView(selection: $editorTab) {
                        generalEditorTab
                            .tabItem { Text(l10n.text(.generalTab)) }
                            .tag(0)

                        authEditorTab
                            .tabItem { Text(l10n.text(.authTab)) }
                            .tag(1)

                        terminalEditorTab
                            .tabItem { Text(l10n.text(.terminalTab)) }
                            .tag(2)

                        tunnelsEditorTab
                            .tabItem { Text(l10n.text(.tunnelsTab)) }
                            .tag(3)

                        advancedEditorTab
                            .tabItem { Text(l10n.text(.advancedTab)) }
                            .tag(4)
                    }
                    .padding(14)

                    Divider()

                    // Action Footer
                    HStack(spacing: 10) {
                        Button(l10n.text(.save)) {
                            saveDraft()
                        }
                        .disabled(draft.host.trimmingCharacters(in: .whitespaces).isEmpty)

                        Spacer()

                        Button {
                            saveDraftIfNamed()
                            appState.openStandaloneTerminal(
                                for: draft,
                                password: draftPassword.isEmpty ? nil : draftPassword,
                                passphrase: draftPassphrase.isEmpty ? nil : draftPassphrase
                            )
                        } label: {
                            Label(l10n.text(.connectPuTTY), systemImage: "terminal")
                        }
                        .keyboardShortcut("p", modifiers: [.command])
                        .help("\(l10n.text(.connectPuTTY)) (⌘P)")
                        .disabled(draft.host.trimmingCharacters(in: .whitespaces).isEmpty)

                        Button {
                            saveDraftIfNamed()
                            appState.openCommander(
                                for: draft,
                                password: draftPassword.isEmpty ? nil : draftPassword,
                                passphrase: draftPassphrase.isEmpty ? nil : draftPassphrase
                            )
                        } label: {
                            Label(l10n.text(.connectCommander), systemImage: "rectangle.split.2x1")
                        }
                        .buttonStyle(.borderedProminent)
                        .help("\(l10n.text(.connectCommander)) (⏎)")
                        .disabled(draft.host.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    .padding(12)
                }
                .frame(minWidth: 500)
            }
        }
        .frame(width: 900, height: 590)
        .onAppear {
            if let first = appState.sessions.first {
                selectSession(first)
            }
        }
        .onChange(of: selectedID) { _, newID in
            if let id = newID, let found = appState.sessions.first(where: { $0.id == id }) {
                loadDraft(from: found)
            }
        }
        .sheet(isPresented: $showNewFolderSheet) {
            PromptTextSheet(
                title: l10n.text(.newFolder),
                placeholder: l10n.text(.folderName),
                text: $newFolderText,
                onConfirm: {
                    appState.addFolder(newFolderText)
                    draft.folder = newFolderText
                    showNewFolderSheet = false
                },
                onCancel: { showNewFolderSheet = false }
            )
        }
        .sheet(item: $pendingImport) { payload in
            ImportMigrationWizardView(
                payload: payload,
                onImport: { migrated in
                    let stats = appState.importSessionsWithStats(migrated)
                    importFeedback = l10n.format(.importStatsSuccessFormat, stats.total, stats.added, stats.updated)
                    pendingImport = nil
                    if let first = appState.sessions.last {
                        selectSession(first)
                    }
                },
                onCancel: {
                    pendingImport = nil
                }
            )
        }
        .alert(l10n.text(.confirmDeleteAllTitle), isPresented: $showDeleteAllConfirm) {
            Button(l10n.text(.cancel), role: .cancel) {}
            Button(l10n.text(.deleteAllSessions), role: .destructive) {
                appState.deleteAllSessions()
                selectedID = nil
                draft = SessionProfile(terminalSettings: appState.settings.defaultTerminalSettings)
                draftPassword = ""
                draftPassphrase = ""
                importFeedback = l10n.text(.deleteAllSuccess)
            }
        } message: {
            Text(l10n.format(.confirmDeleteAllMessageFormat, appState.sessions.count))
        }
        .alert(
            l10n.text(.confirmDeleteFolderTitle),
            isPresented: Binding(
                get: { folderPendingDelete != nil },
                set: { if !$0 { folderPendingDelete = nil } }
            ),
            presenting: folderPendingDelete
        ) { folder in
            Button(l10n.text(.cancel), role: .cancel) {
                folderPendingDelete = nil
            }
            Button(l10n.text(.delete), role: .destructive) {
                let targetPath = folder.fullPath
                appState.deleteFolder(targetPath)
                if let sel = selectedID, !appState.sessions.contains(where: { $0.id == sel }) {
                    selectedID = nil
                    draft = SessionProfile(terminalSettings: appState.settings.defaultTerminalSettings)
                    draftPassword = ""
                    draftPassphrase = ""
                }
                folderPendingDelete = nil
            }
        } message: { folder in
            Text(l10n.format(.confirmDeleteFolderMessageFormat, folder.fullPath, folder.totalSessionCount))
        }
    }

    private func rootSessionRow(_ session: SessionProfile) -> some View {
        let isSelected = selectedID == session.id
        return HStack(spacing: 6) {
            Image(systemName: session.protocolType == .sshOnly ? "terminal" : "server.rack")
                .font(.caption)
                .foregroundStyle(isSelected ? Color.white : Color.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.name).font(.callout).lineLimit(1)
                Text(session.displayAddress)
                    .font(.caption2)
                    .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(isSelected ? Color.accentColor : Color.clear)
        .foregroundStyle(isSelected ? Color.white : Color.primary)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            selectedID = session.id
            appState.openCommander(for: session)
        }
        .onTapGesture {
            selectedID = session.id
        }
        .contextMenu {
            Button(l10n.text(.connectCommander)) { appState.openCommander(for: session) }
            Button(l10n.text(.connectPuTTY)) { appState.openStandaloneTerminal(for: session) }
            Divider()
            Button(l10n.text(.duplicate)) {
                if let copy = appState.duplicateSession(id: session.id) { selectSession(copy) }
            }
            Button(l10n.text(.delete), role: .destructive) {
                appState.deleteSession(id: session.id)
                if selectedID == session.id { selectedID = nil }
            }
        }
    }

    // MARK: - Editor Tabs

    private var generalEditorTab: some View {
        Form {
            TextField(l10n.text(.sessionName), text: $draft.name)
            TextField(l10n.text(.folderName), text: $draft.folder)
            Picker(l10n.text(.protocolLabel), selection: $draft.protocolType) {
                ForEach(FileProtocolType.allCases) { p in
                    Text(l10n.text(p.localizationKey)).tag(p)
                }
            }
            HStack {
                TextField(l10n.text(.hostName), text: $draft.host)
                TextField(l10n.text(.port), value: $draft.port, format: .number)
                    .frame(width: 80)
            }
            TextField(l10n.text(.username), text: $draft.username)
        }
        .formStyle(.grouped)
    }

    private var authEditorTab: some View {
        Form {
            Picker(l10n.text(.authMethod), selection: $draft.authMethod) {
                ForEach(AuthMethodType.allCases) { m in
                    Text(l10n.text(m.localizationKey)).tag(m)
                }
            }

            if draft.authMethod == .password || draft.authMethod == .keyboardInteractive {
                SecureField(l10n.text(.password), text: $draftPassword)
            }

            if draft.authMethod == .privateKey || draft.authMethod == .sshAgent {
                HStack {
                    TextField(l10n.text(.privateKeyFile), text: Binding(
                        get: { draft.privateKeyPath ?? "" },
                        set: { draft.privateKeyPath = $0.isEmpty ? nil : $0 }
                    ))
                    Button(l10n.text(.browse)) {
                        pickKeyFile()
                    }
                }
                if let keyPath = draft.privateKeyPath, !keyPath.isEmpty {
                    let expanded = (keyPath as NSString).expandingTildeInPath
                    let exists = FileManager.default.fileExists(atPath: expanded)
                    HStack(spacing: 6) {
                        Image(systemName: exists ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(exists ? .green : .orange)
                        Text(exists ? l10n.text(.keyStatusFound) : "\(l10n.text(.keyStatusMissing)): \(expanded)")
                            .font(.caption)
                            .foregroundStyle(exists ? Color.secondary : Color.orange)
                    }
                }
                SecureField(l10n.text(.passphrase), text: $draftPassphrase)
            }

            Toggle(l10n.text(.saveCredentialsKeychain), isOn: $draft.saveCredentialsInKeychain)
            Toggle(l10n.text(.useSSHAgentForwarding), isOn: $draft.enableAgentForwarding)
        }
        .formStyle(.grouped)
    }

    private var terminalEditorTab: some View {
        Form {
            TextField(l10n.text(.terminalType), text: $draft.terminalSettings.terminalType)
            Picker(l10n.text(.terminalTheme), selection: $draft.terminalSettings.colorTheme) {
                ForEach(PuTTYColorTheme.allCases) { theme in
                    Text(theme.displayName).tag(theme)
                }
            }
            TextField(l10n.text(.terminalFont), text: $draft.terminalSettings.fontName)
            HStack {
                Text(l10n.text(.terminalFontSize))
                Spacer()
                Stepper("\(Int(draft.terminalSettings.fontSize)) pt", value: $draft.terminalSettings.fontSize, in: 9...28, step: 1)
            }
            TextField(l10n.text(.terminalScrollback), value: $draft.terminalSettings.scrollbackLines, format: .number)
            Toggle(l10n.text(.terminalRightClickPaste), isOn: $draft.terminalSettings.rightClickPastes)
            Toggle(l10n.text(.terminalCopyOnSelect), isOn: $draft.terminalSettings.copyOnSelect)
            Picker(l10n.text(.terminalBellMode), selection: $draft.terminalSettings.bellMode) {
                ForEach(TerminalBellMode.allCases) { bell in
                    Text(bell.rawValue.capitalized).tag(bell)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var tunnelsEditorTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(l10n.text(.tunnelTitle)).font(.headline)
                Spacer()
                Button {
                    draft.tunnels.append(TunnelConfig(name: "Tunnel \(draft.tunnels.count + 1)"))
                } label: {
                    Label(l10n.text(.addTunnel), systemImage: "plus")
                }
                .controlSize(.small)
            }

            List {
                ForEach($draft.tunnels) { $tunnel in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Picker("", selection: $tunnel.type) {
                                ForEach(TunnelType.allCases) { t in
                                    Text(l10n.text(t.localizationKey)).tag(t)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 155)

                            TextField(l10n.text(.bindAddress), text: $tunnel.bindAddress)
                                .frame(width: 100)
                            TextField(l10n.text(.sourcePort), value: $tunnel.sourcePort, format: .number)
                                .frame(width: 65)

                            if tunnel.type != .dynamicSOCKS5 {
                                Text("→")
                                TextField(l10n.text(.destinationHost), text: $tunnel.destinationHost)
                                TextField(l10n.text(.destinationPort), value: $tunnel.destinationPort, format: .number)
                                    .frame(width: 65)
                            }

                            Button(role: .destructive) {
                                draft.tunnels.removeAll { $0.id == tunnel.id }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                        Toggle(l10n.text(.autoStartTunnel), isOn: $tunnel.autoStart)
                            .font(.caption)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private var advancedEditorTab: some View {
        Form {
            TextField(l10n.text(.remoteStartDirectory), text: $draft.remoteStartDirectory)
            TextField(l10n.text(.localStartDirectory), text: $draft.localStartDirectory)
            TextField(l10n.text(.keepaliveSeconds), value: $draft.keepaliveIntervalSeconds, format: .number)
            Toggle(l10n.text(.showHiddenFiles), isOn: $draft.showHiddenFiles)
        }
        .formStyle(.grouped)
    }

    // MARK: - Actions

    private func moveSelection(in list: [SessionProfile], delta: Int) {
        guard !list.isEmpty else { return }
        if let sel = selectedID, let idx = list.firstIndex(where: { $0.id == sel }) {
            let nextIdx = max(0, min(list.count - 1, idx + delta))
            selectSession(list[nextIdx])
        } else {
            selectSession(list[0])
        }
    }

    private func selectSession(_ profile: SessionProfile) {
        selectedID = profile.id
        loadDraft(from: profile)
    }

    private func loadDraft(from profile: SessionProfile) {
        draft = profile
        draftPassword = KeychainService.shared.readSecret(for: profile.id, kind: .password) ?? ""
        draftPassphrase = KeychainService.shared.readSecret(for: profile.id, kind: .keyPassphrase) ?? ""
    }

    private func saveDraft() {
        if draft.name.trimmingCharacters(in: .whitespaces).isEmpty {
            draft.name = draft.host
        }
        appState.saveSession(
            draft,
            password: draftPassword.isEmpty ? nil : draftPassword,
            passphrase: draftPassphrase.isEmpty ? nil : draftPassphrase
        )
        selectedID = draft.id
    }

    private func saveDraftIfNamed() {
        if !draft.host.isEmpty {
            saveDraft()
        }
    }

    private func pickKeyFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if panel.runModal() == .OK, let url = panel.url {
            SandboxBookmarkManager.shared.saveBookmark(for: url)
            draft.privateKeyPath = url.path
        }
    }

    private func importWinSCPFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, UTType(filenameExtension: "ini") ?? .data]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let imported = try WinSCPImporter.importFile(at: url)
                pendingImport = PendingImportPayload(sourceName: url.lastPathComponent, sourceURL: url, sessions: imported)
            } catch {
                importFeedback = "\(l10n.text(.importError)): \(error.localizedDescription)"
            }
        }
    }

    private func importPuTTYFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, UTType(filenameExtension: "reg") ?? .data]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let imported = try PuTTYImporter.importFile(at: url)
                pendingImport = PendingImportPayload(sourceName: url.lastPathComponent, sourceURL: url, sessions: imported)
            } catch {
                importFeedback = "\(l10n.text(.importError)): \(error.localizedDescription)"
            }
        }
    }

    private func exportWinSCPINIFile() {
        guard !appState.sessions.isEmpty else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "WinSCP.ini"
        panel.allowedContentTypes = [UTType(filenameExtension: "ini") ?? .plainText]
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try WinSCPImporter.exportFile(sessions: appState.sessions, to: url)
                importFeedback = l10n.format(.exportSuccessFormat, appState.sessions.count, url.lastPathComponent)
            } catch {
                importFeedback = "\(l10n.text(.exportError)): \(error.localizedDescription)"
            }
        }
    }
}
