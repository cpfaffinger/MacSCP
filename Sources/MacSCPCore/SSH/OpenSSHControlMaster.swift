import Foundation
import Darwin

/// Manages a multiplexed OpenSSH ControlMaster connection using macOS built-in `/usr/bin/ssh` (OpenSSH 9+/10+).
/// Provides 100% compatibility with RSA-SHA2-256/512, Ed25519, ECDSA, ChaCha20-Poly1305, AES-CTR/GCM,
/// PPK v2/v3 keys (decrypted via `PPKCodec`), Password/Keyboard-Interactive (`SSH_ASKPASS`),
/// macOS & built-in Pageant SSH Agents, live `-O forward`/`-O cancel` tunnels, SFTP v3, SCP, and PTY shells.
public final class OpenSSHControlMaster: @unchecked Sendable {
    public let profile: SessionProfile
    public let controlSocketPath: String

    private let tempDir: URL
    private var tempKeyPath: String?
    private var askPassPath: String?
    private var masterProcess: Process?
    private var trustOnceOnly = false

    private let lock = NSLock()
    private var masterStderr = Data()
    private var _isConnected = false

    public var onLog: (@Sendable (SessionLogEntry) -> Void)?
    public var onDisconnect: (@Sendable () -> Void)?

    public init(profile: SessionProfile) {
        self.profile = profile
        let shortID = UUID().uuidString.prefix(10)
        self.controlSocketPath = "/tmp/mscp-\(shortID).sock"
        self.tempDir = URL(fileURLWithPath: "/tmp/mscp-session-\(shortID)", isDirectory: true)
    }

    deinit {
        disconnectSync()
    }

    public var isConnected: Bool {
        lock.withLock { _isConnected } && (masterProcess?.isRunning ?? false)
    }

    // MARK: - Connect & Host Key Verification

    public func connect(
        password: String?,
        passphrase: String?,
        onHostKeyPrompt: (@Sendable (HostKeyChallenge) async -> HostKeyPromptDecision)? = nil
    ) async throws {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tempDir.path)

        // 1. Prepare decrypted ephemeral OpenSSH private key if using PPK or OpenSSH key file
        if profile.authMethod == .privateKey, let rawPath = profile.privateKeyPath, !rawPath.isEmpty {
            let expanded = (rawPath as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: expanded) else {
                throw SSHTransportError.keyFileNotFound(path: expanded)
            }
            let keyPair = try OpenSSHKeyCodec.loadAnyPrivateKey(fromFileAt: expanded, passphrase: passphrase)
            let openSSHText = try OpenSSHKeyCodec.serializeOpenSSH(keyPair: keyPair, passphrase: nil)
            let ephemeralKeyURL = tempDir.appendingPathComponent("identity")
            try openSSHText.write(to: ephemeralKeyURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ephemeralKeyURL.path)
            self.tempKeyPath = ephemeralKeyURL.path
            onLog?(SessionLogEntry(level: .info, message: "Loaded \(keyPair.algorithm.displayName) key (\(keyPair.fingerprintSHA256))"))
        }

        // 2. Prepare SSH_ASKPASS helper if password provided
        var env = ProcessInfo.processInfo.environment
        if let pwd = password, !pwd.isEmpty {
            let askURL = tempDir.appendingPathComponent("askpass.sh")
            let script = "#!/bin/sh\nprintf '%s\\n' \"$MACSCP_ASKPASS_SECRET\"\n"
            try script.write(to: askURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: askURL.path)
            self.askPassPath = askURL.path
            env["SSH_ASKPASS"] = askURL.path
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env["DISPLAY"] = env["DISPLAY"] ?? ":0"
            env["MACSCP_ASKPASS_SECRET"] = pwd
        }

        // 3. Wire built-in MacSCP Key Agent socket if running
        if MacSCPKeyAgent.shared.isRunning {
            env["SSH_AUTH_SOCK"] = MacSCPKeyAgent.shared.socketPath
        }

        // 4. Pre-flight host key verification against ~/.ssh/known_hosts
        try await verifyHostKeyIfPossible(onHostKeyPrompt: onHostKeyPrompt)

        // 5. Launch OpenSSH ControlMaster (-M -N)
        unlink(controlSocketPath)
        var args: [String] = [
            "-M", "-N",
            "-o", "ControlMaster=yes",
            "-o", "ControlPath=\(controlSocketPath)",
            "-o", "ControlPersist=no",
            "-o", "ConnectTimeout=15",
            "-o", "ServerAliveInterval=\(max(0, profile.keepaliveIntervalSeconds))",
            "-o", "ServerAliveCountMax=3",
            "-o", "ExitOnForwardFailure=no",
            "-p", "\(profile.port)"
        ]

        if trustOnceOnly {
            args.append(contentsOf: ["-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null"])
        } else {
            args.append(contentsOf: ["-o", "StrictHostKeyChecking=accept-new"])
        }

        if let keyPath = tempKeyPath {
            args.append(contentsOf: ["-i", keyPath, "-o", "IdentitiesOnly=yes"])
        }

        if profile.authMethod == .password || profile.authMethod == .keyboardInteractive {
            args.append(contentsOf: ["-o", "PubkeyAuthentication=no"])
        } else if password == nil || password?.isEmpty == true {
            args.append(contentsOf: ["-o", "BatchMode=yes"])
        }

        if profile.enableAgentForwarding {
            args.append("-A")
        }

        let target = profile.username.isEmpty ? profile.host : "\(profile.username)@\(profile.host)"
        args.append(target)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = args
        proc.environment = env

        let errPipe = Pipe()
        let outPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = outPipe
        proc.standardInput = FileHandle.nullDevice

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            guard !data.isEmpty else { return }
            self?.lock.withLock { self?.masterStderr.append(data) }
        }

        proc.terminationHandler = { [weak self] _ in
            guard let self else { return }
            let wasConnected = self.lock.withLock { () -> Bool in
                let prev = self._isConnected
                self._isConnected = false
                return prev
            }
            if wasConnected {
                self.onDisconnect?()
            }
        }

        try proc.run()
        self.masterProcess = proc

        // Wait until ControlPath socket appears or process exits with error
        let deadline = Date().addingTimeInterval(20.0)
        while Date() < deadline {
            if !proc.isRunning {
                let errText = capturedStderr()
                cleanupTempFiles()
                if errText.localizedCaseInsensitiveContains("permission denied") ||
                   errText.localizedCaseInsensitiveContains("authentication failed") {
                    throw SSHTransportError.authenticationFailed(details: errText)
                }
                throw SSHTransportError.connectionFailed(details: errText.isEmpty ? "ssh exited with code \(proc.terminationStatus)" : errText)
            }
            if FileManager.default.fileExists(atPath: controlSocketPath) {
                // Verify master is actually ready via `-O check`
                if checkControlSocketReady() {
                    lock.withLock { _isConnected = true }
                    // Remove askpass secret file once authenticated
                    if let ask = askPassPath {
                        try? FileManager.default.removeItem(atPath: ask)
                        askPassPath = nil
                    }
                    return
                }
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        let errText = capturedStderr()
        disconnectSync()
        throw SSHTransportError.connectionFailed(details: errText.isEmpty ? "Connection timed out after 20 seconds." : errText)
    }

    public func disconnect() async {
        disconnectSync()
    }

    private func disconnectSync() {
        lock.withLock { _isConnected = false }

        if FileManager.default.fileExists(atPath: controlSocketPath) {
            let exitProc = Process()
            exitProc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            exitProc.arguments = ["-S", controlSocketPath, "-O", "exit", profile.host]
            exitProc.standardOutput = FileHandle.nullDevice
            exitProc.standardError = FileHandle.nullDevice
            try? exitProc.run()
            exitProc.waitUntilExit()
        }

        if let proc = masterProcess, proc.isRunning {
            proc.terminate()
        }
        masterProcess = nil
        unlink(controlSocketPath)
        cleanupTempFiles()
    }

    // MARK: - Multiplexed Subsystems (SFTP, Exec, Tunnels, PTY Shell)

    public func baseMuxArgs() -> [String] {
        var args = [
            "-S", controlSocketPath,
            "-o", "ControlMaster=no",
            "-p", "\(profile.port)"
        ]
        if profile.enableAgentForwarding {
            args.append("-A")
        }
        return args
    }

    public var targetSpec: String {
        profile.username.isEmpty ? profile.host : "\(profile.username)@\(profile.host)"
    }

    public func openBinarySFTP() throws -> BinarySFTPClient {
        guard isConnected else { throw SSHTransportError.disconnected }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = baseMuxArgs() + ["-s", targetSpec, "sftp"]

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        try proc.run()
        return try BinarySFTPClient(process: proc, stdinPipe: inPipe, stdoutPipe: outPipe, stderrPipe: errPipe)
    }

    public func executeCommand(_ command: String) async throws -> Data {
        guard isConnected else { throw SSHTransportError.disconnected }
        let args = baseMuxArgs() + [targetSpec, command]

        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                proc.arguments = args
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                proc.standardInput = FileHandle.nullDevice
                do {
                    try proc.run()
                    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    if proc.terminationStatus == 0 {
                        cont.resume(returning: outData)
                    } else {
                        let errStr = String(data: errData, encoding: .utf8) ?? ""
                        cont.resume(throwing: SSHTransportError.processError(code: proc.terminationStatus, stderr: errStr))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    public func spawnExecPipes(_ command: String) throws -> (Process, Pipe, Pipe, Pipe) {
        guard isConnected else { throw SSHTransportError.disconnected }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = baseMuxArgs() + [targetSpec, command]
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        return (proc, inPipe, outPipe, errPipe)
    }

    /// Dynamically adds or cancels a tunnel (`-L`, `-R`, `-D`) on the live ControlMaster socket.
    public func controlTunnel(add: Bool, tunnel: TunnelConfig) async throws {
        guard isConnected else { throw SSHTransportError.disconnected }
        var args = ["-S", controlSocketPath, "-O", add ? "forward" : "cancel"]
        let bind = tunnel.bindAddress.isEmpty ? "127.0.0.1" : tunnel.bindAddress
        switch tunnel.type {
        case .local:
            args.append(contentsOf: ["-L", "\(bind):\(tunnel.sourcePort):\(tunnel.destinationHost):\(tunnel.destinationPort)"])
        case .remote:
            args.append(contentsOf: ["-R", "\(bind):\(tunnel.sourcePort):\(tunnel.destinationHost):\(tunnel.destinationPort)"])
        case .dynamicSOCKS5:
            args.append(contentsOf: ["-D", "\(bind):\(tunnel.sourcePort)"])
        }
        args.append(targetSpec)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                proc.arguments = args
                let errPipe = Pipe()
                proc.standardError = errPipe
                proc.standardOutput = FileHandle.nullDevice
                do {
                    try proc.run()
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    if proc.terminationStatus == 0 {
                        cont.resume()
                    } else {
                        let msg = String(data: errData, encoding: .utf8) ?? ""
                        cont.resume(throwing: SSHTransportError.processError(code: proc.terminationStatus, stderr: msg))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Private Helpers

    private func checkControlSocketReady() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-S", controlSocketPath, "-O", "check", targetSpec]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    private func verifyHostKeyIfPossible(
        onHostKeyPrompt: (@Sendable (HostKeyChallenge) async -> HostKeyPromptDecision)?
    ) async throws {
        guard let onHostKeyPrompt else { return }

        let scanned: [(alg: String, blob: Data)] = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keyscan")
                p.arguments = ["-T", "5", "-p", "\(self.profile.port)", self.profile.host]
                let outPipe = Pipe()
                p.standardOutput = outPipe
                p.standardError = FileHandle.nullDevice
                guard (try? p.run()) != nil else {
                    cont.resume(returning: [])
                    return
                }
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                let text = String(data: data, encoding: .utf8) ?? ""
                var keys: [(String, Data)] = []
                for line in text.split(whereSeparator: \.isNewline) {
                    let s = line.trimmingCharacters(in: .whitespaces)
                    if s.isEmpty || s.hasPrefix("#") { continue }
                    let parts = s.split(separator: " ", omittingEmptySubsequences: true)
                    if parts.count >= 3, let blob = Data(base64Encoded: String(parts[2])) {
                        keys.append((String(parts[1]), blob))
                    }
                }
                cont.resume(returning: keys)
            }
        }

        // Prefer ed25519 > ecdsa > rsa for verification check
        let preferred = scanned.first(where: { $0.alg == "ssh-ed25519" })
            ?? scanned.first(where: { $0.alg.hasPrefix("ecdsa-") })
            ?? scanned.first

        guard let hostKey = preferred else { return }

        let check = KnownHostsManager.shared.verify(
            host: profile.host,
            port: profile.port,
            algorithm: hostKey.alg,
            publicKeyBlob: hostKey.blob
        )

        switch check {
        case .trusted:
            return
        case .unknownHost(let fp, let alg):
            let challenge = HostKeyChallenge(
                host: profile.host,
                port: profile.port,
                algorithm: alg,
                fingerprintSHA256: fp,
                expectedFingerprintSHA256: nil,
                isMismatch: false
            )
            let decision = await onHostKeyPrompt(challenge)
            switch decision {
            case .acceptAndSave:
                for k in scanned {
                    try? KnownHostsManager.shared.trustAndSave(host: profile.host, port: profile.port, algorithm: k.alg, publicKeyBlob: k.blob)
                }
            case .acceptOnce:
                trustOnceOnly = true
            case .reject:
                throw SSHTransportError.hostKeyRejected(details: "User rejected unknown host key \(fp)")
            }
        case .hostKeyMismatch(let expected, let actual, let alg):
            let challenge = HostKeyChallenge(
                host: profile.host,
                port: profile.port,
                algorithm: alg,
                fingerprintSHA256: actual,
                expectedFingerprintSHA256: expected,
                isMismatch: true
            )
            let decision = await onHostKeyPrompt(challenge)
            switch decision {
            case .acceptAndSave:
                try? KnownHostsManager.shared.trustAndSave(host: profile.host, port: profile.port, algorithm: alg, publicKeyBlob: hostKey.blob)
            case .acceptOnce:
                trustOnceOnly = true
            case .reject:
                throw SSHTransportError.hostKeyRejected(details: "Host key mismatch for \(profile.host):\(profile.port)")
            }
        }
    }

    private func capturedStderr() -> String {
        let data = lock.withLock { masterStderr }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func cleanupTempFiles() {
        try? FileManager.default.removeItem(at: tempDir)
        tempKeyPath = nil
        askPassPath = nil
    }
}
