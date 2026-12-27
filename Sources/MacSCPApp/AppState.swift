import Foundation
import SwiftUI
import AppKit
import Combine
import MacSCPCore

public enum WorkspaceTabKind: Identifiable {
    case commander(CommanderViewModel)
    case terminal(TerminalViewModel)

    public var id: UUID {
        switch self {
        case .commander(let vm): return vm.id
        case .terminal(let vm): return vm.id
        }
    }

    @MainActor
    public var title: String {
        switch self {
        case .commander(let vm): return vm.profile.name.isEmpty ? vm.profile.host : vm.profile.name
        case .terminal(let vm): return vm.windowTitle
        }
    }

    public var iconName: String {
        switch self {
        case .commander: return "rectangle.split.2x1"
        case .terminal: return "terminal"
        }
    }
}

public struct PendingHostKeyAlert: Identifiable {
    public let id = UUID()
    public let challenge: HostKeyChallenge
    public let continuation: CheckedContinuation<HostKeyPromptDecision, Never>
}

@MainActor
public final class AppState: ObservableObject {
    public static let shared = AppState()

    @Published public var sessions: [SessionProfile] = []
    @Published public var folders: [String] = []
    @Published public var settings: MacSCPSettings = MacSCPSettings()

    @Published public var tabs: [WorkspaceTabKind] = []
    @Published public var activeTabID: UUID?
    @Published public var selectedDashboardSessionID: UUID?

    @Published public var showSiteManager: Bool = false
    @Published public var showPuTTYgen: Bool = false
    @Published public var showKeyAgent: Bool = false
    @Published public var showSettings: Bool = false
    @Published public var showUpdates: Bool = false
    @Published public var availableUpdate: GitHubReleaseInfo?

    @Published public var pendingHostKeyAlert: PendingHostKeyAlert?
    @Published public var globalBannerMessage: String?

    @Published public var builtinAgentIdentities: [SSHAgentIdentity] = []
    @Published public var systemAgentIdentities: [SSHAgentIdentity] = []
    @Published public var isAgentSocketRunning: Bool = false

    public let store: SessionStore
    public let l10n: LocalizationManager
    public let keyAgent: MacSCPKeyAgent

    private var cancellables = Set<AnyCancellable>()

    public init(
        store: SessionStore = SessionStore(),
        l10n: LocalizationManager? = nil,
        keyAgent: MacSCPKeyAgent = .shared
    ) {
        self.store = store
        self.l10n = l10n ?? LocalizationManager.shared
        self.keyAgent = keyAgent

        self.sessions = store.sessions
        self.folders = store.folders
        self.settings = store.settings

        // Restore any previously user-authorized Security-Scoped Bookmarks (Mac App Store Sandbox)
        SandboxBookmarkManager.shared.restoreAllBookmarks()

        keyAgent.includeSystemAgent = AppDistribution.supportsSystemSSHAgent && settings.includeSystemSSHAgent
        keyAgent.onChange = { [weak self] in
            Task { @MainActor in
                self?.refreshAgentState()
            }
        }

        if AppDistribution.supportsExternalAgentSocket && settings.autoStartBuiltinAgent {
            try? keyAgent.startSocketServer()
        }
        refreshAgentState()

        self.l10n.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // Silent background check for newer GitHub releases (Direct distribution builds only; disabled in Mac App Store per Guideline 2.5.2)
        if AppDistribution.supportsSelfUpdater {
            Task { [weak self] in
                if let status = try? await UpdateChecker.checkForUpdates(),
                   case .updateAvailable(_, let latest) = status {
                    await MainActor.run {
                        self?.availableUpdate = latest
                    }
                }
            }
        }
    }

    // MARK: - Session CRUD

    public func saveSession(_ profile: SessionProfile, password: String? = nil, passphrase: String? = nil) {
        store.upsert(profile)
        if profile.saveCredentialsInKeychain {
            if let password {
                KeychainService.shared.saveSecret(password, for: profile.id, kind: .password)
            }
            if let passphrase {
                KeychainService.shared.saveSecret(passphrase, for: profile.id, kind: .keyPassphrase)
            }
        }
        reloadStore()
    }

    public func deleteSession(id: UUID) {
        store.delete(id: id)
        reloadStore()
    }

    public func deleteAllSessions() {
        store.deleteAllSessions()
        reloadStore()
    }

    public func duplicateSession(id: UUID) -> SessionProfile? {
        let copy = store.duplicate(id: id)
        reloadStore()
        return copy
    }

    public func addFolder(_ name: String) {
        store.addFolder(name)
        reloadStore()
    }

    @discardableResult
    public func deleteFolder(_ folderPath: String) -> Int {
        let removed = store.deleteFolder(folderPath)
        reloadStore()
        return removed
    }

    public func importSessions(_ profiles: [SessionProfile]) -> Int {
        let count = store.importSessions(profiles)
        reloadStore()
        return count
    }

    public func importSessionsWithStats(_ profiles: [SessionProfile]) -> SessionStore.ImportResult {
        let result = store.importSessionsWithStats(profiles)
        reloadStore()
        return result
    }

    public func saveSettings() {
        store.settings = settings
        keyAgent.includeSystemAgent = AppDistribution.supportsSystemSSHAgent && settings.includeSystemSSHAgent
        try? store.save()
        refreshAgentState()
    }

    private func reloadStore() {
        sessions = store.sessions
        folders = store.folders
        settings = store.settings
    }

    // MARK: - Agent

    public func refreshAgentState() {
        builtinAgentIdentities = keyAgent.builtinIdentities()
        systemAgentIdentities = keyAgent.systemIdentities()
        isAgentSocketRunning = keyAgent.isRunning
    }

    public func toggleAgentServer() {
        if keyAgent.isRunning {
            keyAgent.stopSocketServer()
        } else {
            try? keyAgent.startSocketServer()
        }
        refreshAgentState()
    }

    // MARK: - Connecting

    public func openCommander(for profile: SessionProfile, password: String? = nil, passphrase: String? = nil) {
        var updated = profile
        updated.lastConnectedAt = Date()
        if sessions.contains(where: { $0.id == profile.id }) {
            store.upsert(updated)
            reloadStore()
        }

        let resolvedPassword = password ?? KeychainService.shared.readSecret(for: profile.id, kind: .password)
        let resolvedPassphrase = passphrase ?? KeychainService.shared.readSecret(for: profile.id, kind: .keyPassphrase)

        let vm = CommanderViewModel(profile: updated, appState: self)
        tabs.append(.commander(vm))
        activeTabID = vm.id
        showSiteManager = false

        Task {
            await vm.connect(password: resolvedPassword, passphrase: resolvedPassphrase)
        }
    }

    public func openStandaloneTerminal(
        for profile: SessionProfile,
        password: String? = nil,
        passphrase: String? = nil,
        initialDirectory: String? = nil
    ) {
        let resolvedPassword = password ?? KeychainService.shared.readSecret(for: profile.id, kind: .password)
        let resolvedPassphrase = passphrase ?? KeychainService.shared.readSecret(for: profile.id, kind: .keyPassphrase)

        let vm = TerminalViewModel(profile: profile, existingConnection: nil, initialDirectory: initialDirectory, appState: self)
        tabs.append(.terminal(vm))
        activeTabID = vm.id
        showSiteManager = false

        Task {
            await vm.connectAndStart(password: resolvedPassword, passphrase: resolvedPassphrase)
        }
    }

    public func openTerminalSharingConnection(
        _ connection: SSHConnectionSession,
        initialDirectory: String?,
        password: String? = nil,
        passphrase: String? = nil
    ) {
        let vm = TerminalViewModel(
            profile: connection.profile,
            existingConnection: connection,
            initialDirectory: initialDirectory,
            appState: self,
            password: password,
            passphrase: passphrase
        )
        tabs.append(.terminal(vm))
        activeTabID = vm.id
        vm.startOnExistingConnection()
    }

    public var canOpenTerminalForActiveTab: Bool {
        if let activeID = activeTabID,
           let tab = tabs.first(where: { $0.id == activeID }) {
            switch tab {
            case .commander(let vm):
                return vm.connectionState == .connected
            case .terminal(let vm):
                return vm.isConnected
            }
        }
        // On the start screen (no active tab), allow ⌘P to launch PuTTY for the selected saved session
        if let selID = selectedDashboardSessionID {
            return sessions.contains(where: { $0.id == selID })
        }
        return false
    }

    public func openTerminalForActiveCommander() {
        if let activeID = activeTabID,
           let tab = tabs.first(where: { $0.id == activeID }) {
            switch tab {
            case .commander(let vm):
                vm.openFullPuTTYTab()
            case .terminal(let vm):
                vm.duplicateTerminal()
            }
            return
        }
        if let selID = selectedDashboardSessionID,
           let session = sessions.first(where: { $0.id == selID }) {
            openStandaloneTerminal(for: session)
        }
    }

    public func closeTab(id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let removed = tabs.remove(at: idx)
        switch removed {
        case .commander(let vm):
            Task { await vm.disconnect() }
        case .terminal(let vm):
            Task { await vm.close() }
        }
        if activeTabID == id {
            if tabs.isEmpty {
                activeTabID = nil
            } else {
                let nextIdx = min(idx, tabs.count - 1)
                activeTabID = tabs[nextIdx].id
            }
        }
    }

    public func closeOtherTabs(keeping keepID: UUID) {
        let toClose = tabs.filter { $0.id != keepID }.map(\.id)
        for id in toClose {
            closeTab(id: id)
        }
        activeTabID = keepID
    }

    public func closeActiveTab() {
        guard let activeID = activeTabID else { return }
        closeTab(id: activeID)
    }

    public func restartTab(id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        switch tab {
        case .commander(let vm):
            Task { await vm.reconnect() }
        case .terminal(let vm):
            Task { await vm.restart() }
        }
    }

    public func restartActiveTab() {
        guard let activeID = activeTabID else { return }
        restartTab(id: activeID)
    }

    public func duplicateTab(id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        switch tab {
        case .commander(let vm):
            openCommander(for: vm.profile, password: vm.cachedPassword, passphrase: vm.cachedPassphrase)
        case .terminal(let vm):
            vm.duplicateTerminal()
        }
    }

    public func duplicateActiveTab() {
        guard let activeID = activeTabID else { return }
        duplicateTab(id: activeID)
    }

    // MARK: - Host Key Verification Prompt

    public func promptHostKey(_ challenge: HostKeyChallenge) async -> HostKeyPromptDecision {
        await withCheckedContinuation { continuation in
            self.pendingHostKeyAlert = PendingHostKeyAlert(challenge: challenge, continuation: continuation)
        }
    }

    public func resolveHostKeyAlert(with decision: HostKeyPromptDecision) {
        guard let alert = pendingHostKeyAlert else { return }
        pendingHostKeyAlert = nil
        alert.continuation.resume(returning: decision)
    }
}

// MARK: - Commander ViewModel

@MainActor
public final class CommanderViewModel: ObservableObject, Identifiable {
    public enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case connected
        case error(String)
    }

    public let id = UUID()
    public let profile: SessionProfile
    private weak var appState: AppState?

    @Published public var connectionState: ConnectionState = .disconnected
    @Published public var activeProtocolLabel: String = "SFTP"

    @Published public var localPath: String
    @Published public var localFiles: [RemoteFile] = []
    @Published public var selectedLocalIDs: Set<String> = []
    @Published public var localAccessDenied: Bool = false

    @Published public var remotePath: String = "/"
    @Published public var remoteFiles: [RemoteFile] = []
    @Published public var selectedRemoteIDs: Set<String> = []

    @Published public var showHiddenFiles: Bool
    @Published public var transfers: [TransferTask] = []
    @Published public var logs: [SessionLogEntry] = []

    @Published public var showSplitTerminal: Bool = false
    @Published public var embeddedTerminalVM: TerminalViewModel?
    @Published public var showSyncSheet: Bool = false
    @Published public var showTunnelSheet: Bool = false

    @Published public var isBusy: Bool = false
    @Published public var statusError: String?
    @Published public var statusErrorReport: String?

    public let connection: SSHConnectionSession
    private let editWatcher = RemoteEditWatcher()
    private var lastPassword: String?
    private var lastPassphrase: String?

    public var cachedPassword: String? { lastPassword }
    public var cachedPassphrase: String? { lastPassphrase }

    public init(profile: SessionProfile, appState: AppState) {
        self.profile = profile
        self.appState = appState
        self.showHiddenFiles = profile.showHiddenFiles
        let initialLocal = profile.localStartDirectory.isEmpty
            ? FileManager.default.homeDirectoryForCurrentUser.path
            : (profile.localStartDirectory as NSString).expandingTildeInPath
        self.localPath = initialLocal
        self.connection = SSHConnectionSession(profile: profile)

        self.connection.onLog = { [weak self] entry in
            Task { @MainActor in
                self?.logs.append(entry)
                if (self?.logs.count ?? 0) > 1000 {
                    self?.logs.removeFirst(200)
                }
            }
        }
        self.connection.onDisconnect = { [weak self] in
            Task { @MainActor in
                self?.connectionState = .disconnected
            }
        }

        refreshLocal()
    }

    public func connect(password: String?, passphrase: String?) async {
        self.lastPassword = password
        self.lastPassphrase = passphrase
        self.connectionState = .connecting
        self.statusError = nil
        self.statusErrorReport = nil

        let hostAppState = self.appState
        do {
            try await connection.connect(password: password, passphrase: passphrase) { challenge in
                guard let hostAppState else { return .reject }
                return await hostAppState.promptHostKey(challenge)
            }
            self.connectionState = .connected
            self.activeProtocolLabel = connection.activeFileProtocol.rawValue
            self.appState?.objectWillChange.send()

            let startDir = profile.remoteStartDirectory.isEmpty ? "." : profile.remoteStartDirectory
            let resolved = (try? await connection.resolveRealPath(startDir)) ?? "/"
            self.remotePath = resolved
            await refreshRemote()
        } catch {
            let short = SSHErrorFormatter.shortDescription(error)
            self.logs.append(SessionLogEntry(level: .error, message: short))
            self.connectionState = .error(short)
            self.statusError = short
            self.statusErrorReport = SSHErrorFormatter.fullDiagnosticReport(
                error: error,
                profile: profile,
                recentLogs: self.logs
            )
        }
    }

    public func reconnect() async {
        await disconnect()
        await connect(password: lastPassword, passphrase: lastPassphrase)
    }

    public func disconnect() async {
        editWatcher.stopAll()
        await embeddedTerminalVM?.close()
        embeddedTerminalVM = nil
        await connection.disconnect()
        connectionState = .disconnected
    }

    // MARK: - Local Filesystem

    public func refreshLocal() {
        let fm = FileManager.default
        let dirURL = URL(fileURLWithPath: localPath).standardizedFileURL
        localPath = dirURL.path
        SandboxBookmarkManager.shared.ensureAccess(forPath: dirURL.path)

        var entries: [RemoteFile] = []
        if dirURL.path != "/" {
            let parent = dirURL.deletingLastPathComponent().path
            entries.append(RemoteFile(
                name: "..",
                fullPath: parent,
                isDirectory: true,
                isParentEntry: true
            ))
        }

        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        do {
            let contents = try fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: keys, options: [])
            localAccessDenied = false
            var parsed: [RemoteFile] = []
            for url in contents {
                let name = url.lastPathComponent
                if !showHiddenFiles && name.hasPrefix(".") { continue }
                let vals = try? url.resourceValues(forKeys: Set(keys))
                let attrs = try? fm.attributesOfItem(atPath: url.path)
                let perms = (attrs?[.posixPermissions] as? NSNumber)?.uint32Value ?? 0o644
                let owner = (attrs?[.ownerAccountName] as? String) ?? ""
                let group = (attrs?[.groupOwnerAccountName] as? String) ?? ""

                parsed.append(RemoteFile(
                    name: name,
                    fullPath: url.path,
                    isDirectory: vals?.isDirectory ?? false,
                    isSymlink: vals?.isSymbolicLink ?? false,
                    size: UInt64(max(0, vals?.fileSize ?? 0)),
                    permissions: perms,
                    owner: owner,
                    group: group,
                    modifiedAt: vals?.contentModificationDate
                ))
            }
            parsed.sort { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
            entries.append(contentsOf: parsed)
        } catch {
            let nsErr = error as NSError
            if nsErr.domain == NSCocoaErrorDomain && nsErr.code == NSFileReadNoPermissionError ||
               nsErr.domain == NSPOSIXErrorDomain && (nsErr.code == Int(EACCES) || nsErr.code == Int(EPERM)) {
                localAccessDenied = true
            }
        }
        localFiles = entries
        selectedLocalIDs.removeAll()
    }

    public func navigateLocal(to path: String) {
        let expanded = (path as NSString).expandingTildeInPath
        SandboxBookmarkManager.shared.ensureAccess(forPath: expanded)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
            localPath = expanded
            refreshLocal()
        } else if AppDistribution.isSandboxed || AppDistribution.isAppStoreBuild {
            localPath = expanded
            refreshLocal()
        }
    }

    public func chooseLocalFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = showHiddenFiles
        panel.prompt = LocalizationManager.shared.text(.grantFolderAccess)
        if FileManager.default.fileExists(atPath: localPath) {
            panel.directoryURL = URL(fileURLWithPath: localPath)
        }
        if panel.runModal() == .OK, let url = panel.url {
            SandboxBookmarkManager.shared.saveBookmark(for: url)
            localPath = url.path
            localAccessDenied = false
            refreshLocal()
        }
    }

    public func createLocalDirectory(name: String) {
        let target = URL(fileURLWithPath: localPath).appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        refreshLocal()
    }

    public func deleteLocal(file: RemoteFile) {
        guard !file.isParentEntry else { return }
        try? FileManager.default.removeItem(atPath: file.fullPath)
        refreshLocal()
    }

    public func renameLocal(file: RemoteFile, newName: String) {
        guard !file.isParentEntry else { return }
        let dst = URL(fileURLWithPath: file.fullPath).deletingLastPathComponent().appendingPathComponent(newName)
        try? FileManager.default.moveItem(atPath: file.fullPath, toPath: dst.path)
        refreshLocal()
    }

    // MARK: - Remote Filesystem

    public func refreshRemote() async {
        guard connectionState == .connected else { return }
        isBusy = true
        defer { isBusy = false }

        do {
            let list = try await connection.listDirectory(at: remotePath)
            var entries: [RemoteFile] = []
            if remotePath != "/" {
                let parent = URL(fileURLWithPath: remotePath).deletingLastPathComponent().path
                entries.append(RemoteFile(
                    name: "..",
                    fullPath: parent.isEmpty ? "/" : parent,
                    isDirectory: true,
                    isParentEntry: true
                ))
            }
            let filtered = showHiddenFiles ? list : list.filter { !$0.isHidden }
            entries.append(contentsOf: filtered)
            remoteFiles = entries
            selectedRemoteIDs.removeAll()
        } catch {
            let short = SSHErrorFormatter.shortDescription(error)
            statusError = short
            logs.append(SessionLogEntry(level: .error, message: "List failed: \(short)"))
            statusErrorReport = SSHErrorFormatter.fullDiagnosticReport(error: error, profile: profile, recentLogs: logs)
        }
    }

    public func navigateRemote(to path: String) async {
        remotePath = path.isEmpty ? "/" : path
        await refreshRemote()
    }

    public func createRemoteDirectory(name: String) async {
        let target = joinRemote(remotePath, name)
        do {
            try await connection.createDirectory(at: target)
            await refreshRemote()
        } catch {
            statusError = error.localizedDescription
        }
    }

    public func deleteRemote(file: RemoteFile) async {
        guard !file.isParentEntry else { return }
        do {
            try await connection.delete(remoteFile: file)
            await refreshRemote()
        } catch {
            statusError = error.localizedDescription
        }
    }

    public func renameRemote(file: RemoteFile, newName: String) async {
        guard !file.isParentEntry else { return }
        let parent = URL(fileURLWithPath: file.fullPath).deletingLastPathComponent().path
        let newPath = joinRemote(parent, newName)
        do {
            try await connection.rename(from: file.fullPath, to: newPath)
            await refreshRemote()
        } catch {
            statusError = error.localizedDescription
        }
    }

    public func chmodRemote(file: RemoteFile, permissions: UInt32) async {
        do {
            try await connection.chmod(remotePath: file.fullPath, permissions: permissions)
            await refreshRemote()
        } catch {
            statusError = error.localizedDescription
        }
    }

    // MARK: - Transfers (Upload / Download)

    public func uploadSelectedLocal() {
        let items = localFiles.filter { selectedLocalIDs.contains($0.id) && !$0.isParentEntry }
        for item in items {
            uploadLocalURL(URL(fileURLWithPath: item.fullPath))
        }
    }

    public func uploadLocalURL(_ url: URL) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return }

        if isDir.boolValue {
            Task { await uploadDirectoryRecursively(localURL: url, remoteBase: remotePath) }
            return
        }

        let remoteTarget = joinRemote(remotePath, url.lastPathComponent)
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.uint64Value ?? 0
        enqueueTransfer(direction: .upload, localPath: url.path, remotePath: remoteTarget, totalBytes: size)
    }

    private func uploadDirectoryRecursively(localURL: URL, remoteBase: String) async {
        let dirRemote = joinRemote(remoteBase, localURL.lastPathComponent)
        try? await connection.createDirectory(at: dirRemote)
        let fm = FileManager.default
        if let children = try? fm.contentsOfDirectory(at: localURL, includingPropertiesForKeys: [.isDirectoryKey]) {
            for child in children {
                let isDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir {
                    await uploadDirectoryRecursively(localURL: child, remoteBase: dirRemote)
                } else {
                    let size = ((try? fm.attributesOfItem(atPath: child.path)[.size]) as? NSNumber)?.uint64Value ?? 0
                    enqueueTransfer(direction: .upload, localPath: child.path, remotePath: joinRemote(dirRemote, child.lastPathComponent), totalBytes: size)
                }
            }
        }
        await refreshRemote()
    }

    public func downloadSelectedRemote() {
        let items = remoteFiles.filter { selectedRemoteIDs.contains($0.id) && !$0.isParentEntry }
        for item in items {
            if item.isDirectory {
                Task { await downloadDirectoryRecursively(remoteFile: item, localBase: localPath) }
            } else {
                let localTarget = URL(fileURLWithPath: localPath).appendingPathComponent(item.name).path
                enqueueTransfer(direction: .download, localPath: localTarget, remotePath: item.fullPath, totalBytes: item.size)
            }
        }
    }

    private func downloadDirectoryRecursively(remoteFile: RemoteFile, localBase: String) async {
        let targetLocalDir = URL(fileURLWithPath: localBase).appendingPathComponent(remoteFile.name).path
        try? FileManager.default.createDirectory(atPath: targetLocalDir, withIntermediateDirectories: true)
        if let children = try? await connection.listDirectory(at: remoteFile.fullPath) {
            for child in children {
                if child.isDirectory && !child.isSymlink {
                    await downloadDirectoryRecursively(remoteFile: child, localBase: targetLocalDir)
                } else {
                    let dst = URL(fileURLWithPath: targetLocalDir).appendingPathComponent(child.name).path
                    enqueueTransfer(direction: .download, localPath: dst, remotePath: child.fullPath, totalBytes: child.size)
                }
            }
        }
        refreshLocal()
    }

    private func enqueueTransfer(direction: TransferDirection, localPath: String, remotePath: String, totalBytes: UInt64) {
        var taskItem = TransferTask(
            sessionID: id,
            direction: direction,
            localPath: localPath,
            remotePath: remotePath,
            totalBytes: totalBytes,
            status: .running,
            usedProtocol: activeProtocolLabel
        )
        taskItem.startedAt = Date()
        transfers.insert(taskItem, at: 0)
        let taskID = taskItem.id

        Task {
            do {
                let onProgress: @Sendable (UInt64, UInt64) -> Void = { done, total in
                    Task { @MainActor in
                        guard let idx = self.transfers.firstIndex(where: { $0.id == taskID }) else { return }
                        self.transfers[idx].transferredBytes = done
                        if total > 0 { self.transfers[idx].totalBytes = total }
                    }
                }
                switch direction {
                case .upload:
                    try await connection.upload(localPath: localPath, remotePath: remotePath, progress: onProgress)
                    await refreshRemote()
                case .download:
                    try await connection.download(remotePath: remotePath, localPath: localPath, progress: onProgress)
                    refreshLocal()
                }
                if let idx = transfers.firstIndex(where: { $0.id == taskID }) {
                    transfers[idx].status = .completed
                    transfers[idx].transferredBytes = transfers[idx].totalBytes
                    transfers[idx].finishedAt = Date()
                }
            } catch {
                if let idx = transfers.firstIndex(where: { $0.id == taskID }) {
                    transfers[idx].status = .failed
                    transfers[idx].errorMessage = error.localizedDescription
                    transfers[idx].finishedAt = Date()
                }
            }
        }
    }

    public func clearCompletedTransfers() {
        transfers.removeAll { $0.status == .completed || $0.status == .cancelled }
    }

    // MARK: - Edit Remote File Locally (WinSCP-style auto-upload on save)

    public func editRemoteFileLocally(_ file: RemoteFile) {
        guard !file.isDirectory, !file.isParentEntry else { return }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacSCP-Edit-\(id.uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let localEditURL = tempDir.appendingPathComponent(file.name)

        Task {
            do {
                try await connection.download(remotePath: file.fullPath, localPath: localEditURL.path)
                let editorPath = appState?.settings.externalEditorAppPath ?? ""
                if !AppDistribution.isSandboxed && !AppDistribution.isAppStoreBuild &&
                   !editorPath.isEmpty && FileManager.default.fileExists(atPath: editorPath) {
                    let config = NSWorkspace.OpenConfiguration()
                    _ = try? await NSWorkspace.shared.open([localEditURL], withApplicationAt: URL(fileURLWithPath: editorPath), configuration: config)
                } else {
                    NSWorkspace.shared.open(localEditURL)
                }

                installEditWatcher(localURL: localEditURL, remotePath: file.fullPath)
            } catch {
                statusError = error.localizedDescription
            }
        }
    }

    private func installEditWatcher(localURL: URL, remotePath: String) {
        _ = editWatcher.watch(localURL: localURL, remotePath: remotePath) { [weak self] url, remotePath in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.logs.append(SessionLogEntry(level: .transfer, message: "Detected save on \(url.lastPathComponent), auto-uploading to \(remotePath)..."))
                try? await self.connection.upload(localPath: url.path, remotePath: remotePath)
                await self.refreshRemote()
            }
        }
    }

    // MARK: - Embedded & Tab PuTTY Terminal

    public func toggleSplitTerminal() {
        showSplitTerminal.toggle()
        if showSplitTerminal && embeddedTerminalVM == nil && connectionState == .connected, let appState {
            let vm = TerminalViewModel(
                profile: profile,
                existingConnection: connection,
                initialDirectory: remotePath,
                appState: appState
            )
            embeddedTerminalVM = vm
            vm.startOnExistingConnection()
        }
    }

    public func openFullPuTTYTab() {
        guard connectionState == .connected else { return }
        appState?.openTerminalSharingConnection(
            connection,
            initialDirectory: remotePath,
            password: lastPassword,
            passphrase: lastPassphrase
        )
    }

    private func joinRemote(_ base: String, _ name: String) -> String {
        if base == "/" { return "/\(name)" }
        return base.hasSuffix("/") ? "\(base)\(name)" : "\(base)/\(name)"
    }
}

// MARK: - PuTTY Terminal ViewModel

@MainActor
public final class TerminalViewModel: ObservableObject, Identifiable {
    public let id = UUID()
    public let profile: SessionProfile
    private weak var appState: AppState?

    @Published public var windowTitle: String
    @Published public var isConnected: Bool = false
    @Published public var isConnecting: Bool = false
    @Published public var errorMessage: String?
    @Published public var errorReport: String?
    @Published public var terminalSettings: PuTTYTerminalSettings
    @Published public var isLogging: Bool = false

    public var onDataReceived: ((Data) -> Void)?
    public var onClearScrollback: (() -> Void)?
    public var onResetTerminal: (() -> Void)?

    private var ownedConnection: SSHConnectionSession?
    private weak var sharedConnection: SSHConnectionSession?
    private var shellSession: InteractiveShellSession?
    private let initialDirectory: String?
    private var lastPassword: String?
    private var lastPassphrase: String?
    private var pendingCols: Int = 100
    private var pendingRows: Int = 30

    public init(
        profile: SessionProfile,
        existingConnection: SSHConnectionSession?,
        initialDirectory: String?,
        appState: AppState,
        password: String? = nil,
        passphrase: String? = nil
    ) {
        self.profile = profile
        self.sharedConnection = existingConnection
        self.initialDirectory = initialDirectory
        self.appState = appState
        self.lastPassword = password
        self.lastPassphrase = passphrase
        self.terminalSettings = profile.terminalSettings
        self.windowTitle = "PuTTY — \(profile.name.isEmpty ? profile.displayAddress : profile.name)"
    }

    public var activeConnection: SSHConnectionSession? {
        sharedConnection ?? ownedConnection
    }

    public func connectAndStart(password: String?, passphrase: String?) async {
        self.lastPassword = password
        self.lastPassphrase = passphrase
        self.errorMessage = nil
        self.errorReport = nil
        self.isConnecting = true
        defer { self.isConnecting = false }

        var sshProfile = profile
        sshProfile.protocolType = .sshOnly
        let conn = SSHConnectionSession(profile: sshProfile)
        let logBuffer = SessionLogBuffer()
        conn.onLog = { entry in
            logBuffer.append(entry)
        }
        self.ownedConnection = conn

        let hostAppState = self.appState
        do {
            try await conn.connect(password: password, passphrase: passphrase) { challenge in
                guard let hostAppState else { return .reject }
                return await hostAppState.promptHostKey(challenge)
            }
            startShell(on: conn)
        } catch {
            let short = SSHErrorFormatter.shortDescription(error)
            errorMessage = short
            errorReport = SSHErrorFormatter.fullDiagnosticReport(
                error: error,
                profile: sshProfile,
                recentLogs: logBuffer.snapshot()
            )
            isConnected = false
            onDataReceived?(Data("\r\n\u{1B}[31mConnection failed: \(short)\u{1B}[0m\r\n".utf8))
        }
    }

    public func startOnExistingConnection() {
        guard let conn = activeConnection else { return }
        startShell(on: conn)
    }

    public func restart() async {
        errorMessage = nil
        shellSession?.close()
        shellSession = nil
        isConnected = false

        onDataReceived?(Data("\r\n\u{1B}[36m[Restarting SSH session…]\u{1B}[0m\r\n".utf8))

        // If we are sharing a still-connected Commander session, spawn a fresh PTY on it immediately
        if let shared = sharedConnection, shared.isConnected {
            startShell(on: shared)
            return
        }

        // Otherwise disconnect any previous owned session and open a fresh embedded connection
        if let owned = ownedConnection {
            await owned.disconnect()
            ownedConnection = nil
        }

        let resolvedPassword = lastPassword ?? KeychainService.shared.readSecret(for: profile.id, kind: .password)
        let resolvedPassphrase = lastPassphrase ?? KeychainService.shared.readSecret(for: profile.id, kind: .keyPassphrase)
        await connectAndStart(password: resolvedPassword, passphrase: resolvedPassphrase)
    }

    private func startShell(on conn: SSHConnectionSession) {
        do {
            let shell = try conn.openInteractiveShell(initialDirectory: initialDirectory)
            shell.onOutput = { [weak self] data in
                Task { @MainActor in
                    self?.onDataReceived?(data)
                }
            }
            shell.onClose = { [weak self] err in
                Task { @MainActor in
                    self?.isConnected = false
                    let msg = err.map { "\r\n\u{1B}[33m[Session closed: \($0.localizedDescription)]\u{1B}[0m\r\n" }
                        ?? "\r\n\u{1B}[33m[Session closed]\u{1B}[0m\r\n"
                    self?.onDataReceived?(Data(msg.utf8))
                }
            }
            self.shellSession = shell
            self.isConnected = true
            shell.start(cols: pendingCols, rows: pendingRows)
        } catch {
            errorMessage = error.localizedDescription
            isConnected = false
            onDataReceived?(Data("\r\n\u{1B}[31mFailed to open shell: \(error.localizedDescription)\u{1B}[0m\r\n".utf8))
        }
    }

    public func sendToRemote(_ data: Data) {
        shellSession?.send(data)
    }

    public func resize(cols: Int, rows: Int) {
        pendingCols = cols
        pendingRows = rows
        shellSession?.resize(cols: cols, rows: rows)
    }

    public func toggleLogging() {
        guard let shell = shellSession else { return }
        if shell.isLogging {
            shell.stopLogging()
            isLogging = false
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "putty-\(profile.host).log"
        if panel.runModal() == .OK, let url = panel.url {
            try? shell.startLogging(to: url)
            isLogging = shell.isLogging
        }
    }

    public func duplicateTerminal() {
        if let conn = activeConnection, conn.isConnected {
            appState?.openTerminalSharingConnection(
                conn,
                initialDirectory: initialDirectory,
                password: lastPassword,
                passphrase: lastPassphrase
            )
        } else {
            appState?.openStandaloneTerminal(
                for: profile,
                password: lastPassword,
                passphrase: lastPassphrase,
                initialDirectory: initialDirectory
            )
        }
    }

    public func closeTab() {
        appState?.closeTab(id: id)
    }

    public func close() async {
        shellSession?.close()
        shellSession = nil
        isConnected = false
        isConnecting = false
        if let owned = ownedConnection {
            await owned.disconnect()
            ownedConnection = nil
        }
    }
}

private final class SessionLogBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [SessionLogEntry] = []

    func append(_ entry: SessionLogEntry) {
        lock.withLock { entries.append(entry) }
    }

    func snapshot() -> [SessionLogEntry] {
        lock.withLock { entries }
    }
}
