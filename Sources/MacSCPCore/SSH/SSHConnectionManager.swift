import Foundation

public struct SessionLogEntry: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    public let level: Level
    public let message: String

    public enum Level: String, Sendable {
        case info = "INFO"
        case warning = "WARN"
        case error = "ERROR"
        case transfer = "XFER"
    }

    public init(level: Level, message: String, timestamp: Date = Date()) {
        self.level = level
        self.message = message
        self.timestamp = timestamp
    }
}

public enum ActiveFileProtocol: String, Sendable {
    case sftp = "SFTP"
    case scp = "SCP"
    case sshOnly = "SSH"
}

/// Unified live SSH session powered by macOS native OpenSSH ControlMaster + pure-Swift Binary SFTP v3 +
/// automatic SCP fallback + dynamic port forwarding tunnels + native POSIX PTY PuTTY terminals.
public final class SSHConnectionSession: @unchecked Sendable {
    public let profile: SessionProfile
    public private(set) var controlMaster: OpenSSHControlMaster?
    public private(set) var sftpClient: BinarySFTPClient?
    public private(set) var scpService: SCPFallbackService?
    public private(set) var tunnelManager: TunnelManager?
    public private(set) var activeFileProtocol: ActiveFileProtocol = .sftp

    public var onLog: (@Sendable (SessionLogEntry) -> Void)?
    public var onDisconnect: (@Sendable () -> Void)?

    public init(profile: SessionProfile) {
        self.profile = profile
    }

    public var isConnected: Bool {
        controlMaster?.isConnected ?? false
    }

    public var fileOperations: RemoteFileOperations? {
        switch activeFileProtocol {
        case .sftp: return sftpClient ?? scpService
        case .scp: return scpService
        case .sshOnly: return nil
        }
    }

    public func connect(
        password: String?,
        passphrase: String?,
        onHostKeyPrompt: (@Sendable (HostKeyChallenge) async -> HostKeyPromptDecision)? = nil
    ) async throws {
        log(.info, "Connecting to \(profile.displayAddress) (auth: \(profile.authMethod.rawValue))...")

        let master = OpenSSHControlMaster(profile: profile)
        master.onLog = { [weak self] entry in self?.onLog?(entry) }
        master.onDisconnect = { [weak self] in
            self?.log(.warning, "SSH connection closed by remote host.")
            self?.onDisconnect?()
        }

        try await master.connect(
            password: password,
            passphrase: passphrase,
            onHostKeyPrompt: onHostKeyPrompt
        )

        self.controlMaster = master
        self.scpService = SCPFallbackService(controlMaster: master)
        self.tunnelManager = TunnelManager(controlMaster: master)

        log(.info, "SSH authenticated successfully (\(profile.displayAddress)).")

        switch profile.protocolType {
        case .sftp:
            let client = try master.openBinarySFTP()
            self.sftpClient = client
            self.activeFileProtocol = .sftp
            log(.info, "SFTP v\(client.serverVersion) binary subsystem initialized.")

        case .sftpWithSCPFallback:
            do {
                let client = try master.openBinarySFTP()
                self.sftpClient = client
                self.activeFileProtocol = .sftp
                log(.info, "SFTP v\(client.serverVersion) binary subsystem initialized.")
            } catch {
                self.activeFileProtocol = .scp
                log(.warning, "SFTP subsystem unavailable (\(SSHErrorFormatter.shortDescription(error))); falling back to SCP.")
            }

        case .scp:
            self.activeFileProtocol = .scp
            log(.info, "Using SCP file transfer mode.")

        case .sshOnly:
            self.activeFileProtocol = .sshOnly
            log(.info, "SSH terminal-only session established.")
        }

        // Auto-start configured SSH tunnels
        for tunnel in profile.tunnels where tunnel.autoStart {
            do {
                try await tunnelManager?.start(tunnel: tunnel)
                log(.info, "Started tunnel: \(tunnel.summary)")
            } catch {
                log(.error, "Failed to start tunnel \(tunnel.summary): \(SSHErrorFormatter.shortDescription(error))")
            }
        }
    }

    public func disconnect() async {
        await tunnelManager?.stopAll()
        await sftpClient?.close()
        await controlMaster?.disconnect()
        sftpClient = nil
        scpService = nil
        tunnelManager = nil
        controlMaster = nil
        log(.info, "Disconnected from \(profile.host).")
    }

    // MARK: - Unified File Operations (SFTP with SCP Fallback)

    public func resolveRealPath(_ path: String) async throws -> String {
        if activeFileProtocol == .sftp, let sftpClient {
            return try await sftpClient.realPath(path)
        }
        if let scpService {
            return try await scpService.realPath(path)
        }
        return path.isEmpty ? "/" : path
    }

    public func listDirectory(at remotePath: String) async throws -> [RemoteFile] {
        guard let ops = fileOperations else { return [] }
        return try await ops.listDirectory(at: remotePath)
    }

    public func createDirectory(at remotePath: String) async throws {
        guard let ops = fileOperations else { return }
        try await ops.createDirectory(at: remotePath)
        log(.info, "Created remote directory: \(remotePath)")
    }

    public func delete(remoteFile: RemoteFile) async throws {
        if activeFileProtocol == .sftp, let sftpClient {
            try await sftpClient.deleteRecursively(at: remoteFile.fullPath, isDirectory: remoteFile.isDirectory && !remoteFile.isSymlink)
        } else if let scpService {
            if remoteFile.isDirectory {
                try await scpService.deleteDirectory(at: remoteFile.fullPath)
            } else {
                try await scpService.deleteFile(at: remoteFile.fullPath)
            }
        }
        log(.info, "Deleted remote item: \(remoteFile.fullPath)")
    }

    public func rename(from oldPath: String, to newPath: String) async throws {
        if activeFileProtocol == .sftp, let sftpClient {
            try await sftpClient.rename(from: oldPath, to: newPath)
        } else if let scpService {
            try await scpService.rename(from: oldPath, to: newPath)
        }
        log(.info, "Renamed \(oldPath) → \(newPath)")
    }

    public func chmod(remotePath: String, permissions: UInt32) async throws {
        if activeFileProtocol == .sftp, let sftpClient {
            try await sftpClient.setPermissions(at: remotePath, permissions: permissions)
        } else if let scpService {
            try await scpService.setPermissions(at: remotePath, permissions: permissions)
        }
        log(.info, String(format: "Changed permissions on %@ to %04o", remotePath, permissions))
    }

    public func upload(
        localPath: String,
        remotePath: String,
        progress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws {
        guard let ops = fileOperations else { return }
        log(.transfer, "Uploading (\(activeFileProtocol.rawValue)): \(localPath) → \(remotePath)")
        try await ops.uploadFile(localPath: localPath, remotePath: remotePath, progress: progress)
        log(.transfer, "Upload completed: \(remotePath)")
    }

    public func download(
        remotePath: String,
        localPath: String,
        progress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws {
        guard let ops = fileOperations else { return }
        log(.transfer, "Downloading (\(activeFileProtocol.rawValue)): \(remotePath) → \(localPath)")
        try await ops.downloadFile(remotePath: remotePath, localPath: localPath, progress: progress)
        log(.transfer, "Download completed: \(localPath)")
    }

    // MARK: - Native PuTTY Terminal Spawning

    public func openInteractiveShell(initialDirectory: String? = nil) throws -> InteractiveShellSession {
        guard let controlMaster, controlMaster.isConnected else {
            throw SSHTransportError.disconnected
        }
        log(.info, "Opening interactive PuTTY PTY terminal (\(profile.terminalSettings.terminalType))...")
        return InteractiveShellSession(
            controlMaster: controlMaster,
            terminalSettings: profile.terminalSettings,
            initialDirectory: initialDirectory
        )
    }

    private func log(_ level: SessionLogEntry.Level, _ message: String) {
        onLog?(SessionLogEntry(level: level, message: message))
    }
}
