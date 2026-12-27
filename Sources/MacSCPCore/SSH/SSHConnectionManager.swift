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

/// Unified live SSH session powered 100% by MacSCP's embedded in-process `libssh2` + OpenSSL 3.6 engine:
/// - In-process SFTP v3 (`SFTPService`) with automatic embedded SCP fallback (`SCPFallbackService`)
/// - In-process PuTTY PTY terminals (`InteractiveShellSession` + `SwiftTerm`)
/// - In-process Local (-L), Remote (-R), and Dynamic SOCKS5 (-D) tunnels (`TunnelManager`)
/// Zero external `/usr/bin/ssh` processes and zero private key temp files on disk!
public final class SSHConnectionSession: @unchecked Sendable {
    public let profile: SessionProfile
    public private(set) var sshClient: EmbeddedSSHClient?
    public private(set) var sftpService: SFTPService?
    public private(set) var scpService: SCPFallbackService?
    public private(set) var tunnelManager: TunnelManager?
    public private(set) var activeFileProtocol: ActiveFileProtocol = .sftp

    // Held strictly in RAM while connected so secondary PTY terminals and tunnels
    // can open dedicated embedded libssh2 connections pinned to the verified host key.
    private let credLock = NSLock()
    private var sessionPassword: String?
    private var sessionPassphrase: String?
    private var verifiedHostKeyBlob: Data?

    public var onLog: (@Sendable (SessionLogEntry) -> Void)?
    public var onDisconnect: (@Sendable () -> Void)?

    public init(profile: SessionProfile) {
        self.profile = profile
    }

    public var isConnected: Bool {
        sshClient?.isConnected ?? false
    }

    public var fileOperations: RemoteFileOperations? {
        switch activeFileProtocol {
        case .sftp: return sftpService ?? scpService
        case .scp: return scpService
        case .sshOnly: return nil
        }
    }

    public func connect(
        password: String?,
        passphrase: String?,
        onHostKeyPrompt: (@Sendable (HostKeyChallenge) async -> HostKeyPromptDecision)? = nil
    ) async throws {
        log(.info, "Connecting to \(profile.displayAddress) via \(EmbeddedSSHClient.engineDescription) (auth: \(profile.authMethod.rawValue))...")

        let client = EmbeddedSSHClient(profile: profile)
        client.onLog = { [weak self] entry in self?.onLog?(entry) }
        client.onDisconnect = { [weak self] in
            self?.log(.warning, "SSH connection closed by remote host.")
            self?.onDisconnect?()
        }

        try await client.connect(
            password: password,
            passphrase: passphrase,
            expectedHostKeyBlob: nil,
            onHostKeyPrompt: onHostKeyPrompt
        )

        credLock.withLock {
            self.sessionPassword = password
            self.sessionPassphrase = passphrase
            self.verifiedHostKeyBlob = client.verifiedHostKeyBlob
        }

        self.sshClient = client
        self.scpService = SCPFallbackService(client: client)
        self.tunnelManager = TunnelManager(makeClient: { [weak self] in
            guard let self else { throw SSHTransportError.disconnected }
            return try await self.makeSecondaryClient()
        })

        log(.info, "SSH authenticated successfully (\(profile.displayAddress)).")

        switch profile.protocolType {
        case .sftp:
            let sftp = try SFTPService(client: client)
            self.sftpService = sftp
            self.activeFileProtocol = .sftp
            log(.info, "Embedded SFTP v3 subsystem initialized.")

        case .sftpWithSCPFallback:
            do {
                let sftp = try SFTPService(client: client)
                self.sftpService = sftp
                self.activeFileProtocol = .sftp
                log(.info, "Embedded SFTP v3 subsystem initialized.")
            } catch {
                self.activeFileProtocol = .scp
                log(.warning, "SFTP subsystem unavailable (\(SSHErrorFormatter.shortDescription(error))); falling back to embedded SCP.")
            }

        case .scp:
            self.activeFileProtocol = .scp
            log(.info, "Using embedded SCP file transfer mode.")

        case .sshOnly:
            self.activeFileProtocol = .sshOnly
            log(.info, "SSH terminal-only session established.")
        }

        // Auto-start configured SSH tunnels
        for tunnel in profile.tunnels where tunnel.autoStart {
            do {
                try await tunnelManager?.start(tunnel: tunnel)
                log(.info, "Started embedded tunnel: \(tunnel.summary)")
            } catch {
                log(.error, "Failed to start tunnel \(tunnel.summary): \(SSHErrorFormatter.shortDescription(error))")
            }
        }
    }

    public func disconnect() async {
        await tunnelManager?.stopAll()
        await sftpService?.close()
        await sshClient?.disconnect()

        credLock.withLock {
            self.sessionPassword = nil
            self.sessionPassphrase = nil
            self.verifiedHostKeyBlob = nil
        }

        sftpService = nil
        scpService = nil
        tunnelManager = nil
        sshClient = nil
        log(.info, "Disconnected from \(profile.host).")
    }

    /// Opens a dedicated embedded `EmbeddedSSHClient` for an interactive PuTTY terminal or tunnel relay,
    /// pinned to the already-verified host key blob of the primary session.
    private func makeSecondaryClient() async throws -> EmbeddedSSHClient {
        let (pwd, pass, hostBlob) = credLock.withLock {
            (sessionPassword, sessionPassphrase, verifiedHostKeyBlob)
        }
        guard isConnected, let hostBlob else {
            throw SSHTransportError.disconnected
        }
        let secondary = EmbeddedSSHClient(profile: profile)
        try await secondary.connect(
            password: pwd,
            passphrase: pass,
            expectedHostKeyBlob: hostBlob,
            onHostKeyPrompt: nil
        )
        return secondary
    }

    // MARK: - Unified File Operations (SFTP with SCP Fallback)

    public func resolveRealPath(_ path: String) async throws -> String {
        if activeFileProtocol == .sftp, let sftpService {
            return try await sftpService.realPath(path)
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
        if activeFileProtocol == .sftp, let sftpService {
            try await sftpService.deleteRecursively(at: remoteFile.fullPath, isDirectory: remoteFile.isDirectory && !remoteFile.isSymlink)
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
        if activeFileProtocol == .sftp, let sftpService {
            try await sftpService.rename(from: oldPath, to: newPath)
        } else if let scpService {
            try await scpService.rename(from: oldPath, to: newPath)
        }
        log(.info, "Renamed \(oldPath) → \(newPath)")
    }

    public func chmod(remotePath: String, permissions: UInt32) async throws {
        if activeFileProtocol == .sftp, let sftpService {
            try await sftpService.setPermissions(at: remotePath, permissions: permissions)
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

    // MARK: - Embedded PuTTY Terminal Spawning

    public func openInteractiveShell(initialDirectory: String? = nil) throws -> InteractiveShellSession {
        guard isConnected else {
            throw SSHTransportError.disconnected
        }
        log(.info, "Opening embedded PuTTY PTY terminal (\(profile.terminalSettings.terminalType))...")
        return InteractiveShellSession(
            makeClient: { [weak self] in
                guard let self else { throw SSHTransportError.disconnected }
                return try await self.makeSecondaryClient()
            },
            terminalSettings: profile.terminalSettings,
            initialDirectory: initialDirectory
        )
    }

    private func log(_ level: SessionLogEntry.Level, _ message: String) {
        onLog?(SessionLogEntry(level: level, message: message))
    }
}
