import Foundation
import NIO
import NIOSSH
import Citadel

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

/// Unified live SSH session combining SFTP, automatic SCP fallback, keepalive, port forwarding tunnels,
/// and interactive PuTTY PTY terminal spawning.
public final class SSHConnectionSession: @unchecked Sendable {
    public let profile: SessionProfile
    public private(set) var sshClient: SSHClient?
    public private(set) var sftpService: SFTPService?
    public private(set) var scpService: SCPFallbackService?
    public private(set) var tunnelManager: TunnelManager?
    public private(set) var activeFileProtocol: ActiveFileProtocol = .sftp

    private var keepaliveTask: Task<Void, Never>?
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
        log(.info, "Connecting to \(profile.displayAddress)...")

        let authMethod = try MacSCPAuthDelegate.buildAuthMethod(
            profile: profile,
            password: password,
            passphrase: passphrase,
            agent: .shared
        )

        let validator = MacSCPHostKeyValidator(
            host: profile.host,
            port: profile.port,
            knownHosts: .shared,
            onPrompt: onHostKeyPrompt
        )

        var settings = SSHClientSettings(
            host: profile.host,
            port: profile.port,
            authenticationMethod: { authMethod },
            hostKeyValidator: .custom(validator)
        )
        settings.algorithms = .all
        settings.connectTimeout = .seconds(30)

        let client = try await SSHClient.connect(to: settings)
        self.sshClient = client
        self.scpService = SCPFallbackService(client: client)
        self.tunnelManager = TunnelManager(client: client)

        client.onDisconnect { [weak self] in
            self?.log(.warning, "SSH connection closed by remote host.")
            self?.onDisconnect?()
        }

        log(.info, "SSH authentication succeeded for \(profile.username)@\(profile.host).")

        // Initialize file transfer subsystem based on profile protocol
        switch profile.protocolType {
        case .sftp:
            let sftpClient = try await client.openSFTP()
            self.sftpService = SFTPService(sftp: sftpClient)
            self.activeFileProtocol = .sftp
            log(.info, "SFTP v3 subsystem initialized.")

        case .sftpWithSCPFallback:
            do {
                let sftpClient = try await client.openSFTP()
                self.sftpService = SFTPService(sftp: sftpClient)
                self.activeFileProtocol = .sftp
                log(.info, "SFTP v3 subsystem initialized.")
            } catch {
                self.activeFileProtocol = .scp
                log(.warning, "SFTP subsystem unavailable (\(error.localizedDescription)); automatically falling back to SCP.")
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
                log(.error, "Failed to start tunnel \(tunnel.summary): \(error.localizedDescription)")
            }
        }

        // Start SSH keepalive loop if enabled
        if profile.keepaliveIntervalSeconds > 0 {
            startKeepalive(intervalSeconds: profile.keepaliveIntervalSeconds)
        }
    }

    public func disconnect() async {
        keepaliveTask?.cancel()
        keepaliveTask = nil
        await tunnelManager?.stopAll()
        await sftpService?.close()
        try? await sshClient?.close()
        sftpService = nil
        scpService = nil
        tunnelManager = nil
        sshClient = nil
        log(.info, "Disconnected from \(profile.host).")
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

    // MARK: - Native PuTTY Terminal Spawning

    public func openInteractiveShell(initialDirectory: String? = nil) throws -> InteractiveShellSession {
        guard let sshClient else {
            throw CitadelError.channelCreationFailed
        }
        log(.info, "Opening interactive PuTTY PTY terminal (\(profile.terminalSettings.terminalType))...")
        return InteractiveShellSession(
            client: sshClient,
            terminalSettings: profile.terminalSettings,
            initialDirectory: initialDirectory
        )
    }

    // MARK: - Keepalive

    private func startKeepalive(intervalSeconds: Int) {
        keepaliveTask?.cancel()
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(intervalSeconds) * 1_000_000_000)
                guard let self, let client = self.sshClient, client.isConnected else { break }
                // Lightweight no-op ping on exec channel
                _ = try? await client.executeCommand(":")
            }
        }
    }

    private func log(_ level: SessionLogEntry.Level, _ message: String) {
        onLog?(SessionLogEntry(level: level, message: message))
    }
}
