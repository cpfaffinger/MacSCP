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

    var body: some View {
        VStack(spacing: 0) {
            // Session Tabs Bar
            if !appState.tabs.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(appState.tabs) { tab in
                            let isSelected = tab.id == appState.activeTabID
                            HStack(spacing: 6) {
                                Image(systemName: tab.iconName)
                                    .font(.caption)
                                Text(tab.title)
                                    .font(.caption)
                                    .lineLimit(1)
                                Button {
                                    appState.closeTab(id: tab.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                }
                                .buttonStyle(.plain)
                                .opacity(0.7)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(isSelected ? Color.accentColor.opacity(0.2) : Color(nsColor: .controlBackgroundColor))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.2), lineWidth: 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .onTapGesture {
                                appState.activeTabID = tab.id
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                .background(Color(nsColor: .windowBackgroundColor))
                Divider()
            }

            // Active Tab Content or Welcome Quick-Connect Dashboard
            if let activeID = appState.activeTabID,
               let activeTab = appState.tabs.first(where: { $0.id == activeID }) {
                switch activeTab {
                case .commander(let vm):
                    CommanderView(viewModel: vm)
                case .terminal(let vm):
                    PuTTYTerminalView(viewModel: vm)
                }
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
                if let update = appState.availableUpdate {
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
                            DashboardFolderNodeView(node: folderNode, appState: appState)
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

private struct DashboardFolderNodeView: View {
    let node: SessionFolderNode
    @ObservedObject var appState: AppState
    @ObservedObject var l10n = LocalizationManager.shared
    @State private var isExpanded: Bool = true

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            ForEach(node.subfolders) { child in
                DashboardFolderNodeView(node: child, appState: appState)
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
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isExpanded ? "folder.fill" : "folder")
                    .foregroundStyle(Color.accentColor)
                Text(node.name)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Text("\(node.totalSessionCount)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.14))
                    .clipShape(Capsule())
            }
        }
    }
}
