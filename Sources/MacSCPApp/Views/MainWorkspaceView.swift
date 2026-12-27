import SwiftUI
import AppKit
import MacSCPCore

struct MainWorkspaceView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var l10n = LocalizationManager.shared

    // Quick Connect state on welcome dashboard
    @State private var quickHost: String = ""
    @State private var quickPort: Int = 22
    @State private var quickUser: String = NSUserName()
    @State private var quickPassword: String = ""
    @State private var quickKeyPath: String = ""
    @State private var quickPassphrase: String = ""
    @State private var quickAuth: AuthMethodType = .privateKey
    @State private var quickProtocol: FileProtocolType = .sftpWithSCPFallback
    @State private var folderPendingDelete: SessionFolderNode?

    var body: some View {
        VStack(spacing: 0) {
            // Session Tabs Bar
            if !appState.tabs.isEmpty {
                HStack(spacing: 0) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(appState.tabs) { tab in
                                SessionTabItemView(
                                    tab: tab,
                                    isSelected: tab.id == appState.activeTabID,
                                    tabCount: appState.tabs.count,
                                    onSelect: { appState.activeTabID = tab.id },
                                    onRestart: { appState.restartTab(id: tab.id) },
                                    onDuplicate: { appState.duplicateTab(id: tab.id) },
                                    onOpenTerminal: {
                                        if case .commander(let vm) = tab {
                                            vm.openFullPuTTYTab()
                                        }
                                    },
                                    onClose: { appState.closeTab(id: tab.id) },
                                    onCloseOthers: { appState.closeOtherTabs(keeping: tab.id) }
                                )
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                    }

                    Divider().frame(height: 22)

                    Button {
                        appState.showSiteManager = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 28, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(l10n.text(.newSession))
                    .padding(.horizontal, 6)
                }
                .background(Color(nsColor: .windowBackgroundColor))
                Divider()
            }

            // Active Tab Content (ZStack keeps SwiftTerm buffers alive when switching tabs)
            if !appState.tabs.isEmpty {
                ZStack {
                    ForEach(appState.tabs) { tab in
                        let isSelected = tab.id == appState.activeTabID
                        Group {
                            switch tab {
                            case .commander(let vm):
                                CommanderView(viewModel: vm)
                            case .terminal(let vm):
                                PuTTYTerminalView(viewModel: vm)
                            }
                        }
                        .id(tab.id)
                        .opacity(isSelected ? 1 : 0)
                        .allowsHitTesting(isSelected)
                        .zIndex(isSelected ? 1 : 0)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                welcomeDashboard
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    appState.showSiteManager = true
                } label: {
                    Label(l10n.text(.siteManager), systemImage: "server.rack")
                }
                .help(l10n.text(.siteManager))
            }

            ToolbarItemGroup(placement: .primaryAction) {
                if AppDistribution.supportsSelfUpdater, let update = appState.availableUpdate {
                    Button {
                        appState.showUpdates = true
                    } label: {
                        Label("v\(update.version.description)", systemImage: "arrow.down.circle.fill")
                            .foregroundStyle(.green)
                    }
                    .help(l10n.text(.updateAvailableTitle))
                }

                Button {
                    appState.showPuTTYgen = true
                } label: {
                    Label(l10n.text(.puttyGen), systemImage: "key.fill")
                }
                .help(l10n.text(.puttyGen))

                Button {
                    appState.showKeyAgent = true
                } label: {
                    Label(l10n.text(.keyAgent), systemImage: "person.badge.key.fill")
                }
                .help(l10n.text(.keyAgent))

                Picker("", selection: $l10n.language) {
                    ForEach(AppLanguage.allCases) { lang in
                        Text(lang.rawValue.uppercased()).tag(lang)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 78)
                .help(l10n.text(.settingsLanguage))

                Button {
                    appState.showSettings = true
                } label: {
                    Label(l10n.text(.settings), systemImage: "gearshape")
                }
                .help(l10n.text(.settings))
            }
        }
        .sheet(isPresented: $appState.showSiteManager) {
            SiteManagerView(appState: appState)
        }
        .sheet(isPresented: $appState.showPuTTYgen) {
            PuTTYgenView(appState: appState)
        }
        .sheet(isPresented: $appState.showKeyAgent) {
            KeyAgentView(appState: appState)
        }
        .sheet(isPresented: $appState.showSettings) {
            SettingsView(appState: appState)
        }
        .sheet(isPresented: $appState.showUpdates) {
            UpdateSheetView(appState: appState)
        }
        .sheet(item: $appState.pendingHostKeyAlert) { alert in
            HostKeyPromptView(challenge: alert.challenge) { decision in
                appState.resolveHostKeyAlert(with: decision)
            }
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
                appState.deleteFolder(folder.fullPath)
                folderPendingDelete = nil
            }
        } message: { folder in
            Text(l10n.format(.confirmDeleteFolderMessageFormat, folder.fullPath, folder.totalSessionCount))
        }
    }

    private var welcomeDashboard: some View {
        HSplitView {
            // Left: Quick Connect Card
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 12) {
                        Image(systemName: "externaldrive.connected.to.line.below.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("MacSCP")
                                .font(.largeTitle.bold())
                            Text("Native WinSCP Commander + PuTTY Terminal + PuTTYgen + Pageant for macOS")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }

                    GroupBox(l10n.text(.quickConnect)) {
                        VStack(spacing: 10) {
                            HStack {
                                Picker(l10n.text(.protocolLabel), selection: $quickProtocol) {
                                    ForEach(FileProtocolType.allCases) { p in
                                        Text(l10n.text(p.localizationKey)).tag(p)
                                    }
                                }
                                Picker(l10n.text(.authMethod), selection: $quickAuth) {
                                    ForEach(AuthMethodType.allCases) { a in
                                        Text(l10n.text(a.localizationKey)).tag(a)
                                    }
                                }
                            }

                            HStack {
                                TextField(l10n.text(.hostName), text: $quickHost)
                                    .textFieldStyle(.roundedBorder)
                                TextField(l10n.text(.port), value: $quickPort, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 72)
                                TextField(l10n.text(.username), text: $quickUser)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 150)
                            }

                            if quickAuth == .password || quickAuth == .keyboardInteractive {
                                SecureField(l10n.text(.password), text: $quickPassword)
                                    .textFieldStyle(.roundedBorder)
                            } else if quickAuth == .privateKey {
                                HStack {
                                    TextField(l10n.text(.privateKeyFile), text: $quickKeyPath)
                                        .textFieldStyle(.roundedBorder)
                                    Button(l10n.text(.browse)) {
                                        let panel = NSOpenPanel()
                                        panel.showsHiddenFiles = true
                                        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
                                        if panel.runModal() == .OK, let url = panel.url {
                                            SandboxBookmarkManager.shared.saveBookmark(for: url)
                                            quickKeyPath = url.path
                                        }
                                    }
                                }
                                SecureField(l10n.text(.passphrase), text: $quickPassphrase)
                                    .textFieldStyle(.roundedBorder)
                            }

                            HStack(spacing: 10) {
                                Button {
                                    connectQuick(asTerminalOnly: false)
                                } label: {
                                    Label(l10n.text(.connectCommander), systemImage: "rectangle.split.2x1")
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(quickHost.trimmingCharacters(in: .whitespaces).isEmpty)

                                Button {
                                    connectQuick(asTerminalOnly: true)
                                } label: {
                                    Label(l10n.text(.connectPuTTY), systemImage: "terminal")
                                }
                                .disabled(quickHost.trimmingCharacters(in: .whitespaces).isEmpty)

                                Spacer()

                                Button {
                                    appState.showSiteManager = true
                                } label: {
                                    Label(l10n.text(.siteManager), systemImage: "server.rack")
                                }
                            }
                            .padding(.top, 4)
                        }
                        .padding(10)
                    }

                    // Tools Row
                    HStack(spacing: 12) {
                        toolCard(
                            title: l10n.text(.puttyGen),
                            subtitle: "Ed25519 / ECDSA / RSA · .ppk v2/v3 ↔ OpenSSH",
                            icon: "key.fill"
                        ) {
                            appState.showPuTTYgen = true
                        }
                        toolCard(
                            title: l10n.text(.keyAgent),
                            subtitle: "\(appState.builtinAgentIdentities.count) loaded · macOS ssh-agent",
                            icon: "person.badge.key.fill"
                        ) {
                            appState.showKeyAgent = true
                        }
                    }
                }
                .padding(28)
            }
            .frame(minWidth: 520)

            // Right: Saved Sessions Quick-Launch Sidebar
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(l10n.text(.savedSessions)).font(.headline)
                    Spacer()
                    Button {
                        appState.showSiteManager = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.borderless)
                }
                .padding(12)

                Divider()

                if appState.sessions.isEmpty {
                    VStack(spacing: 10) {
                        Text(l10n.text(.noSessionSelected))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button(l10n.text(.siteManager)) {
                            appState.showSiteManager = true
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    let tree = SessionFolderNode.buildTree(sessions: appState.sessions, explicitFolders: appState.folders)
                    List {
                        ForEach(tree.folders) { folderNode in
                            DashboardFolderNodeView(
                                node: folderNode,
                                appState: appState,
                                onDeleteFolder: { folderPendingDelete = $0 }
                            )
                        }
                        if !tree.rootSessions.isEmpty {
                            Section(l10n.text(.savedSessions)) {
                                ForEach(tree.rootSessions) { session in
                                    dashboardSessionRow(session)
                                }
                            }
                        }
                    }
                    .listStyle(.sidebar)
                }
            }
            .frame(minWidth: 260, idealWidth: 320, maxWidth: 400)
        }
    }

    private func dashboardSessionRow(_ session: SessionProfile) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.name).font(.callout).lineLimit(1)
                Text(session.displayAddress)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                appState.openCommander(for: session)
            } label: {
                Image(systemName: "rectangle.split.2x1")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(l10n.text(.connectCommander))

            Button {
                appState.openStandaloneTerminal(for: session)
            } label: {
                Image(systemName: "terminal")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(l10n.text(.connectPuTTY))
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            appState.openCommander(for: session)
        }
    }

    private func toolCard(title: String, subtitle: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.bold())
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(12)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.2)))
        }
        .buttonStyle(.plain)
    }

    private func connectQuick(asTerminalOnly: Bool) {
        let profile = SessionProfile(
            name: quickHost,
            protocolType: asTerminalOnly ? .sshOnly : quickProtocol,
            host: quickHost.trimmingCharacters(in: .whitespaces),
            port: quickPort,
            username: quickUser.trimmingCharacters(in: .whitespaces),
            authMethod: quickAuth,
            privateKeyPath: quickKeyPath.isEmpty ? nil : quickKeyPath,
            saveCredentialsInKeychain: false,
            terminalSettings: appState.settings.defaultTerminalSettings
        )
        let pwd = quickPassword.isEmpty ? nil : quickPassword
        let pass = quickPassphrase.isEmpty ? nil : quickPassphrase
        if asTerminalOnly {
            appState.openStandaloneTerminal(for: profile, password: pwd, passphrase: pass)
        } else {
            appState.openCommander(for: profile, password: pwd, passphrase: pass)
        }
    }
}

private struct SessionTabItemView: View {
    let tab: WorkspaceTabKind
    let isSelected: Bool
    let tabCount: Int
    let onSelect: () -> Void
    let onRestart: () -> Void
    let onDuplicate: () -> Void
    let onOpenTerminal: () -> Void
    let onClose: () -> Void
    let onCloseOthers: () -> Void

    @ObservedObject var l10n = LocalizationManager.shared
    @State private var isHovered: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            // Left: dedicated select-tab Button so inner action buttons never collide with a parent tap gesture
            Button(action: onSelect) {
                HStack(spacing: 6) {
                    tabStatusDot
                    Image(systemName: tab.iconName)
                        .font(.system(size: 11))
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    tabTitleLabel
                }
                .padding(.leading, 10)
                .padding(.trailing, 4)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Right: spacious 22x22pt action controls (Restart, Duplicate, Close)
            HStack(spacing: 2) {
                if isSelected || isHovered {
                    TabActionIconButton(
                        systemImage: "arrow.clockwise",
                        helpText: "\(l10n.text(.restartSession)) (⌘R)",
                        isDestructive: false,
                        action: onRestart
                    )
                    TabActionIconButton(
                        systemImage: "plus.square.on.square",
                        helpText: "\(l10n.text(.duplicateSession)) (⌘D)",
                        isDestructive: false,
                        action: onDuplicate
                    )
                }

                TabActionIconButton(
                    systemImage: "xmark",
                    helpText: "\(l10n.text(.closeTab)) (⌘W)",
                    isDestructive: true,
                    action: onClose
                )
            }
            .padding(.trailing, 6)
        }
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : (isHovered ? Color.secondary.opacity(0.12) : Color(nsColor: .controlBackgroundColor)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(isSelected ? Color.accentColor.opacity(0.85) : Color.secondary.opacity(0.24), lineWidth: 1)
        )
        .onHover { hovering in
            isHovered = hovering
        }
        .contextMenu {
            Button {
                onRestart()
            } label: {
                Label(l10n.text(.restartSession), systemImage: "arrow.clockwise")
            }

            Button {
                onDuplicate()
            } label: {
                Label(l10n.text(.duplicateSession), systemImage: "plus.square.on.square")
            }

            if case .commander(let vm) = tab {
                Button {
                    onOpenTerminal()
                } label: {
                    Label(l10n.text(.openInTerminal), systemImage: "terminal")
                }
                .disabled(vm.connectionState != .connected)
            }

            Divider()

            Button(role: .destructive) {
                onClose()
            } label: {
                Label(l10n.text(.closeTab), systemImage: "xmark")
            }

            Button {
                onCloseOthers()
            } label: {
                Label(l10n.text(.closeOtherTabs), systemImage: "xmark.square")
            }
            .disabled(tabCount <= 1)
        }
    }

    @ViewBuilder
    private var tabStatusDot: some View {
        switch tab {
        case .commander(let vm):
            CommanderStatusDot(viewModel: vm)
        case .terminal(let vm):
            TerminalStatusDot(viewModel: vm)
        }
    }

    @ViewBuilder
    private var tabTitleLabel: some View {
        switch tab {
        case .commander(let vm):
            Text(vm.profile.name.isEmpty ? vm.profile.host : vm.profile.name)
                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                .lineLimit(1)
                .frame(maxWidth: 180, alignment: .leading)
        case .terminal(let vm):
            TerminalTitleText(viewModel: vm, isSelected: isSelected)
        }
    }
}

private struct CommanderStatusDot: View {
    @ObservedObject var viewModel: CommanderViewModel

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
    }

    private var color: Color {
        switch viewModel.connectionState {
        case .connected: return .green
        case .connecting: return .orange
        case .disconnected: return .gray
        case .error: return .red
        }
    }
}

private struct TerminalStatusDot: View {
    @ObservedObject var viewModel: TerminalViewModel

    var body: some View {
        Circle()
            .fill(viewModel.isConnected ? .green : (viewModel.isConnecting ? .orange : .red))
            .frame(width: 7, height: 7)
    }
}

private struct TerminalTitleText: View {
    @ObservedObject var viewModel: TerminalViewModel
    let isSelected: Bool

    var body: some View {
        Text(viewModel.windowTitle)
            .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
            .lineLimit(1)
            .frame(maxWidth: 180, alignment: .leading)
    }
}

private struct TabActionIconButton: View {
    let systemImage: String
    let helpText: String
    let isDestructive: Bool
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(foregroundColor)
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(backgroundColor)
                )
                .contentShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .help(helpText)
        .onHover { hovering in
            isHovered = hovering
        }
    }

    private var foregroundColor: Color {
        if isHovered {
            return isDestructive ? .red : .primary
        }
        return .secondary
    }

    private var backgroundColor: Color {
        if !isHovered { return .clear }
        return isDestructive ? Color.red.opacity(0.18) : Color.secondary.opacity(0.20)
    }
}

private struct DashboardFolderNodeView: View {
    let node: SessionFolderNode
    @ObservedObject var appState: AppState
    let onDeleteFolder: (SessionFolderNode) -> Void
    @ObservedObject var l10n = LocalizationManager.shared
    @State private var isExpanded: Bool = true
    @State private var isHoveringHeader: Bool = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            ForEach(node.subfolders) { child in
                DashboardFolderNodeView(node: child, appState: appState, onDeleteFolder: onDeleteFolder)
            }
            ForEach(node.sessions) { session in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.name).font(.callout).lineLimit(1)
                        Text(session.displayAddress)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        appState.openCommander(for: session)
                    } label: {
                        Image(systemName: "rectangle.split.2x1")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(l10n.text(.connectCommander))

                    Button {
                        appState.openStandaloneTerminal(for: session)
                    } label: {
                        Image(systemName: "terminal")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(l10n.text(.connectPuTTY))
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    appState.openCommander(for: session)
                }
                .contextMenu {
                    Button(l10n.text(.connectCommander)) { appState.openCommander(for: session) }
                    Button(l10n.text(.connectPuTTY)) { appState.openStandaloneTerminal(for: session) }
                    Divider()
                    Button(l10n.text(.delete), role: .destructive) { appState.deleteSession(id: session.id) }
                }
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
}
