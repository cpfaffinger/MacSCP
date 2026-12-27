import Foundation
import Darwin
import CSSH2

/// Per-session context passed through `libssh2_session_init_ex`'s `abstract` pointer
/// for C callbacks such as `keyboard-interactive` authentication.
private final class LibSSH2AuthContext {
    var kbdIntPassword: String?
}

/// C-compatible `keyboard-interactive` callback for `libssh2_userauth_keyboard_interactive_ex`.
private func macscpKbdIntCallback(
    name: UnsafePointer<CChar>?,
    nameLen: Int32,
    instruction: UnsafePointer<CChar>?,
    instructionLen: Int32,
    numPrompts: Int32,
    prompts: UnsafePointer<LIBSSH2_USERAUTH_KBDINT_PROMPT>?,
    responses: UnsafeMutablePointer<LIBSSH2_USERAUTH_KBDINT_RESPONSE>?,
    abstract: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) {
    guard numPrompts > 0, let responses, let abstractPtr = abstract?.pointee else { return }
    let ctx = Unmanaged<LibSSH2AuthContext>.fromOpaque(abstractPtr).takeUnretainedValue()
    let answer = ctx.kbdIntPassword ?? ""
    for i in 0..<Int(numPrompts) {
        if let dup = strdup(answer) {
            responses[i].text = dup
            responses[i].length = UInt32(strlen(dup))
        }
    }
}

/// One-time thread-safe libssh2 initialization wrapper.
private enum LibSSH2Runtime {
    static let isReady: Bool = {
        libssh2_init(0) == 0
    }()
}

/// 100% embedded, in-process SSH2 client backed by `libssh2` + OpenSSL 3.6 (`CSSH2`).
/// Zero external `/usr/bin/ssh` processes, zero temporary private key files on disk,
/// full support for `rsa-sha2-512`/`rsa-sha2-256`/`ssh-ed25519`/`ecdsa-sha2-*`,
/// `.ppk` v2/v3 & OpenSSH keys, Pageant + macOS `ssh-agent`, SFTP, SCP, PTY, and Tunnels.
public final class EmbeddedSSHClient: @unchecked Sendable {
    public let profile: SessionProfile

    private let lock = NSLock()
    private var socketFD: Int32 = -1
    private var session: OpaquePointer?
    private var authContextUnmanaged: Unmanaged<LibSSH2AuthContext>?
    private var connected: Bool = false

    public private(set) var verifiedHostKeyBlob: Data?
    public private(set) var verifiedHostKeyAlgorithm: String?
    public private(set) var negotiatedSummary: String = ""

    public var onLog: (@Sendable (SessionLogEntry) -> Void)?
    public var onDisconnect: (@Sendable () -> Void)?

    public init(profile: SessionProfile) {
        self.profile = profile
    }

    deinit {
        disconnectSync()
    }

    /// Human-readable description of the embedded SSH2 & crypto engine.
    public static var engineDescription: String {
        _ = LibSSH2Runtime.isReady
        let ver = libssh2_version(0).map { String(cString: $0) } ?? "unknown"
        let crypto: String
        switch libssh2_crypto_engine() {
        case libssh2_openssl: crypto = "OpenSSL"
        case libssh2_gcrypt: crypto = "libgcrypt"
        case libssh2_mbedtls: crypto = "mbedTLS"
        case libssh2_wincng: crypto = "WinCNG"
        default: crypto = "built-in"
        }
        return "Embedded libssh2 \(ver) (\(crypto))"
    }

    public var isConnected: Bool {
        lock.withLock { connected && session != nil && socketFD >= 0 }
    }

    public var rawSocketFD: Int32 {
        lock.withLock { socketFD }
    }

    public var rawSession: OpaquePointer? {
        lock.withLock { session }
    }

    // MARK: - Connect, Handshake, Host Key Verification & Auth

    public func connect(
        password: String?,
        passphrase: String?,
        expectedHostKeyBlob: Data? = nil,
        onHostKeyPrompt: (@Sendable (HostKeyChallenge) async -> HostKeyPromptDecision)? = nil
    ) async throws {
        guard LibSSH2Runtime.isReady else {
            throw SSHTransportError.connectionFailed(details: "Failed to initialize embedded libssh2 crypto engine.")
        }

        // 1. Open TCP socket + SSH2 handshake on a background thread (non-blocking for Swift concurrency)
        let handshakeResult: (fd: Int32, session: OpaquePointer, ctx: Unmanaged<LibSSH2AuthContext>, hostBlob: Data, hostAlg: String, summary: String) =
            try await withCheckedThrowingContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let fd = try Self.openTCPSocket(host: self.profile.host, port: self.profile.port, timeoutMs: 15_000)

                        let authCtx = LibSSH2AuthContext()
                        let unmanaged = Unmanaged.passRetained(authCtx)

                        guard let sess = libssh2_session_init_ex(nil, nil, nil, unmanaged.toOpaque()) else {
                            unmanaged.release()
                            Darwin.close(fd)
                            throw SSHTransportError.connectionFailed(details: "libssh2_session_init_ex returned NULL.")
                        }

                        _ = libssh2_session_flag(sess, LIBSSH2_FLAG_SIGPIPE, 1)
                        libssh2_session_set_blocking(sess, 1)
                        libssh2_session_set_timeout(sess, 20_000)
                        // IMPORTANT: Never call libssh2_keepalive_config() before libssh2_session_handshake()!
                        // OpenSSH 9.6+/10.0 strict-kex (Terrapin CVE-2023-48795) aborts the handshake (-8)
                        // if any keepalive packet is sent prior to NEWKEYS. Keepalive is enabled after auth.

                        let rc = libssh2_session_handshake(sess, fd)
                        guard rc == 0 else {
                            let msg = Self.sessionErrorMessage(sess, fallbackCode: rc)
                            let kex = libssh2_session_methods(sess, LIBSSH2_METHOD_KEX).map { String(cString: $0) } ?? "?"
                            let hk = libssh2_session_methods(sess, LIBSSH2_METHOD_HOSTKEY).map { String(cString: $0) } ?? "?"
                            let cipher = libssh2_session_methods(sess, LIBSSH2_METHOD_CRYPT_CS).map { String(cString: $0) } ?? "?"
                            let mac = libssh2_session_methods(sess, LIBSSH2_METHOD_MAC_CS).map { String(cString: $0) } ?? "?"
                            libssh2_session_free(sess)
                            unmanaged.release()
                            Darwin.close(fd)
                            throw SSHTransportError.connectionFailed(
                                details: "SSH handshake failed (\(rc)): \(msg) [KEX=\(kex), HostKey=\(hk), Cipher=\(cipher), MAC=\(mac)]"
                            )
                        }

                        // Extract server host key
                        var keyLen: Int = 0
                        var keyType: Int32 = LIBSSH2_HOSTKEY_TYPE_UNKNOWN
                        guard let keyPtr = libssh2_session_hostkey(sess, &keyLen, &keyType), keyLen > 0 else {
                            libssh2_session_disconnect_ex(sess, SSH_DISCONNECT_HOST_KEY_NOT_VERIFIABLE, "Missing host key", "")
                            libssh2_session_free(sess)
                            unmanaged.release()
                            Darwin.close(fd)
                            throw SSHTransportError.hostKeyRejected(details: "Server did not provide a valid SSH host key.")
                        }

                        let hostBlob = Data(bytes: keyPtr, count: keyLen)
                        let hostAlg = Self.hostKeyAlgorithmName(type: keyType, blob: hostBlob)

                        let kex = libssh2_session_methods(sess, LIBSSH2_METHOD_KEX).map { String(cString: $0) } ?? "?"
                        let cipher = libssh2_session_methods(sess, LIBSSH2_METHOD_CRYPT_CS).map { String(cString: $0) } ?? "?"
                        let summary = "KEX=\(kex), HostKey=\(hostAlg), Cipher=\(cipher)"

                        cont.resume(returning: (fd, sess, unmanaged, hostBlob, hostAlg, summary))
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }

        // Store handle immediately so disconnect cleans up on any error below
        lock.withLock {
            self.socketFD = handshakeResult.fd
            self.session = handshakeResult.session
            self.authContextUnmanaged = handshakeResult.ctx
            self.verifiedHostKeyBlob = handshakeResult.hostBlob
            self.verifiedHostKeyAlgorithm = handshakeResult.hostAlg
            self.negotiatedSummary = handshakeResult.summary
        }

        log(.info, "\(Self.engineDescription) handshake OK (\(handshakeResult.summary))")

        // 2. Verify host key (against expected blob for secondary PTY/tunnel channels, or KnownHostsManager + prompt)
        do {
            try await verifyHostKey(
                blob: handshakeResult.hostBlob,
                algorithm: handshakeResult.hostAlg,
                expectedHostKeyBlob: expectedHostKeyBlob,
                onHostKeyPrompt: onHostKeyPrompt
            )
        } catch {
            disconnectSync()
            throw error
        }

        // 3. Perform authentication on background thread
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try self.authenticateSync(password: password, passphrase: passphrase)
                        // Enable SSH keepalive safely AFTER handshake & authentication (strict-kex compliant)
                        if self.profile.keepaliveIntervalSeconds > 0,
                           let sess = self.lock.withLock({ self.session }) {
                            libssh2_keepalive_config(sess, 1, UInt32(self.profile.keepaliveIntervalSeconds))
                        }
                        cont.resume()
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
            lock.withLock { self.connected = true }
        } catch {
            disconnectSync()
            throw error
        }
    }

    private func verifyHostKey(
        blob: Data,
        algorithm: String,
        expectedHostKeyBlob: Data?,
        onHostKeyPrompt: (@Sendable (HostKeyChallenge) async -> HostKeyPromptDecision)?
    ) async throws {
        // Fast & strict verification for secondary PTY/tunnel channels of an already approved session
        if let expected = expectedHostKeyBlob {
            if expected == blob {
                return
            }
            throw SSHTransportError.hostKeyRejected(
                details: "Host key changed during session for \(profile.host):\(profile.port)."
            )
        }

        let result = KnownHostsManager.shared.verify(
            host: profile.host,
            port: profile.port,
            algorithm: algorithm,
            publicKeyBlob: blob
        )

        switch result {
        case .trusted:
            return

        case .unknownHost(let fp, let alg):
            guard let onHostKeyPrompt else {
                try? KnownHostsManager.shared.trustAndSave(
                    host: profile.host,
                    port: profile.port,
                    algorithm: alg,
                    publicKeyBlob: blob
                )
                return
            }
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
                try? KnownHostsManager.shared.trustAndSave(
                    host: profile.host,
                    port: profile.port,
                    algorithm: alg,
                    publicKeyBlob: blob
                )
            case .acceptOnce:
                break
            case .reject:
                throw SSHTransportError.hostKeyRejected(details: "Unknown host key rejected by user.")
            }

        case .hostKeyMismatch(let expected, let actual, let alg):
            guard let onHostKeyPrompt else {
                throw SSHTransportError.hostKeyRejected(
                    details: "Host key mismatch for \(profile.host):\(profile.port) (expected \(expected), got \(actual))."
                )
            }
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
                try? KnownHostsManager.shared.trustAndSave(
                    host: profile.host,
                    port: profile.port,
                    algorithm: alg,
                    publicKeyBlob: blob
                )
            case .acceptOnce:
                break
            case .reject:
                throw SSHTransportError.hostKeyRejected(details: "Host key mismatch rejected by user.")
            }
        }
    }

    // MARK: - In-Memory Authentication (PPK, OpenSSH, Agent, Password, Keyboard-Interactive)

    private func authenticateSync(password: String?, passphrase: String?) throws {
        guard let sess = lock.withLock({ self.session }) else {
            throw SSHTransportError.disconnected
        }

        let username = profile.username
        let userBytes = Array(username.utf8)

        // Query server-advertised userauth methods (also checks if 'none' succeeds)
        let methodsPtr = username.withCString { cUser in
            libssh2_userauth_list(sess, cUser, UInt32(userBytes.count))
        }
        if libssh2_userauth_authenticated(sess) != 0 {
            return
        }
        let methodsStr = methodsPtr.map { String(cString: $0) } ?? ""
        let methods = Set(methodsStr.split(separator: ",").map(String.init))
        if !methodsStr.isEmpty {
            log(.info, "Server auth methods: \(methodsStr)")
        }

        var lastFailureReason = "No supported authentication method succeeded."

        switch profile.authMethod {
        case .privateKey:
            // 1. Primary configured key file (.ppk v2/v3, OpenSSH, PKCS#1 PEM) loaded in RAM
            if let keyPath = profile.privateKeyPath, !keyPath.isEmpty {
                let expanded = (keyPath as NSString).expandingTildeInPath
                SandboxBookmarkManager.shared.ensureAccess(forPath: expanded)
                guard FileManager.default.fileExists(atPath: expanded) else {
                    throw SSHTransportError.keyFileNotFound(path: expanded)
                }
                let keyPair = try OpenSSHKeyCodec.loadAnyPrivateKey(fromFileAt: expanded, passphrase: passphrase)
                let rc = try authenticateWithKeyPair(sess: sess, username: username, keyPair: keyPair)
                if rc == 0 {
                    log(.info, "Authenticated via private key (\(keyPair.algorithm.displayName), in-memory).")
                    return
                }
                lastFailureReason = "Private key rejected by server (\(Self.sessionErrorMessage(sess, fallbackCode: rc)))."
            }

            // 2. Fallback: Built-in MacSCP Key Agent + system ssh-agent (when permitted outside sandbox)
            if tryAuthenticateBuiltinAgent(sess: sess, username: username) { return }
            if AppDistribution.supportsSystemSSHAgent && tryAuthenticateSystemAgent(sess: sess, username: username) { return }

            // 3. Fallback: Password if provided
            if let pwd = password, !pwd.isEmpty {
                if tryAuthenticatePasswordOrKbdInt(sess: sess, username: username, password: pwd, methods: methods, preferKbdInt: false, lastError: &lastFailureReason) {
                    return
                }
            }

        case .sshAgent:
            // 1. Built-in MacSCP Key Agent (in-memory PPK/OpenSSH keys)
            if tryAuthenticateBuiltinAgent(sess: sess, username: username) { return }

            // 2. System macOS ssh-agent via libssh2_agent API (Direct builds only)
            if AppDistribution.supportsSystemSSHAgent && tryAuthenticateSystemAgent(sess: sess, username: username) { return }

            // 3. Optional fallback key file if configured
            if let keyPath = profile.privateKeyPath, !keyPath.isEmpty {
                let expanded = (keyPath as NSString).expandingTildeInPath
                SandboxBookmarkManager.shared.ensureAccess(forPath: expanded)
                if FileManager.default.fileExists(atPath: expanded),
                   let keyPair = try? OpenSSHKeyCodec.loadAnyPrivateKey(fromFileAt: expanded, passphrase: passphrase) {
                    let rc = try authenticateWithKeyPair(sess: sess, username: username, keyPair: keyPair)
                    if rc == 0 {
                        log(.info, "Authenticated via fallback private key (\(keyPair.algorithm.displayName)).")
                        return
                    }
                }
            }

            // 4. Optional fallback password
            if let pwd = password, !pwd.isEmpty {
                if tryAuthenticatePasswordOrKbdInt(sess: sess, username: username, password: pwd, methods: methods, preferKbdInt: false, lastError: &lastFailureReason) {
                    return
                }
            }
            lastFailureReason = "No key in SCP for Mac Key Agent or system ssh-agent was accepted by the server."

        case .password:
            guard let pwd = password, !pwd.isEmpty else {
                throw SSHTransportError.authenticationFailed(details: "No password provided.")
            }
            if tryAuthenticatePasswordOrKbdInt(sess: sess, username: username, password: pwd, methods: methods, preferKbdInt: false, lastError: &lastFailureReason) {
                return
            }

        case .keyboardInteractive:
            guard let pwd = password, !pwd.isEmpty else {
                throw SSHTransportError.authenticationFailed(details: "No password/response provided for keyboard-interactive auth.")
            }
            if tryAuthenticatePasswordOrKbdInt(sess: sess, username: username, password: pwd, methods: methods, preferKbdInt: true, lastError: &lastFailureReason) {
                return
            }
        }

        throw SSHTransportError.authenticationFailed(details: lastFailureReason)
    }

    private func authenticateWithKeyPair(sess: OpaquePointer, username: String, keyPair: SSHKeyPair) throws -> Int32 {
        // Convert PPK / OpenSSH / PEM key pair into unencrypted OpenSSH PEM string purely in memory
        let openSSHString = try OpenSSHKeyCodec.serializeOpenSSH(keyPair: keyPair, passphrase: nil)
        var privBytes = Array(openSSHString.utf8)
        defer {
            // Wipe decrypted key bytes from memory immediately
            for i in privBytes.indices { privBytes[i] = 0 }
        }

        let userBytes = Array(username.utf8)
        return username.withCString { cUser in
            privBytes.withUnsafeBufferPointer { buf in
                let cPriv = UnsafeRawPointer(buf.baseAddress)?.assumingMemoryBound(to: CChar.self)
                return libssh2_userauth_publickey_frommemory(
                    sess,
                    cUser,
                    userBytes.count,
                    nil,
                    0,
                    cPriv,
                    privBytes.count,
                    nil
                )
            }
        }
    }

    private func tryAuthenticateBuiltinAgent(sess: OpaquePointer, username: String) -> Bool {
        for key in MacSCPKeyAgent.shared.builtinKeys() {
            if let rc = try? authenticateWithKeyPair(sess: sess, username: username, keyPair: key), rc == 0 {
                log(.info, "Authenticated via SCP for Mac built-in Key Agent (\(key.comment.isEmpty ? key.algorithm.displayName : key.comment)).")
                return true
            }
        }
        return false
    }

    private func tryAuthenticateSystemAgent(sess: OpaquePointer, username: String) -> Bool {
        guard let agent = libssh2_agent_init(sess) else { return false }
        defer {
            _ = libssh2_agent_disconnect(agent)
            libssh2_agent_free(agent)
        }

        guard libssh2_agent_connect(agent) == 0 else { return false }
        guard libssh2_agent_list_identities(agent) == 0 else { return false }

        var prev: UnsafeMutablePointer<libssh2_agent_publickey>? = nil
        var identity: UnsafeMutablePointer<libssh2_agent_publickey>? = nil

        while true {
            let rc = libssh2_agent_get_identity(agent, &identity, prev)
            if rc == 1 { break } // end of identities
            if rc < 0 { break }
            guard let id = identity else { break }

            let authRC = username.withCString { cUser in
                libssh2_agent_userauth(agent, cUser, id)
            }
            if authRC == 0 {
                let comment = id.pointee.comment.map { String(cString: $0) } ?? "ssh-agent key"
                log(.info, "Authenticated via macOS ssh-agent (\(comment)).")
                return true
            }
            prev = id
        }
        return false
    }

    private func tryAuthenticatePasswordOrKbdInt(
        sess: OpaquePointer,
        username: String,
        password: String,
        methods: Set<String>,
        preferKbdInt: Bool,
        lastError: inout String
    ) -> Bool {
        func tryPassword() -> (Bool, String?) {
            let userLen = UInt32(username.utf8.count)
            let passLen = UInt32(password.utf8.count)
            let rc = username.withCString { cUser in
                password.withCString { cPass in
                    libssh2_userauth_password_ex(sess, cUser, userLen, cPass, passLen, nil)
                }
            }
            if rc == 0 {
                self.log(.info, "Authenticated via password.")
                return (true, nil)
            }
            return (false, Self.sessionErrorMessage(sess, fallbackCode: rc))
        }

        func tryKbdInt() -> (Bool, String?) {
            guard let ctx = self.lock.withLock({ self.authContextUnmanaged?.takeUnretainedValue() }) else {
                return (false, nil)
            }
            ctx.kbdIntPassword = password
            defer { ctx.kbdIntPassword = nil }
            let userLen = UInt32(username.utf8.count)
            let rc = username.withCString { cUser in
                libssh2_userauth_keyboard_interactive_ex(sess, cUser, userLen, macscpKbdIntCallback)
            }
            if rc == 0 {
                self.log(.info, "Authenticated via keyboard-interactive.")
                return (true, nil)
            }
            return (false, Self.sessionErrorMessage(sess, fallbackCode: rc))
        }

        if preferKbdInt {
            if methods.isEmpty || methods.contains("keyboard-interactive") {
                let (ok, err) = tryKbdInt()
                if ok { return true }
                if let err { lastError = err }
            }
            if methods.isEmpty || methods.contains("password") {
                let (ok, err) = tryPassword()
                if ok { return true }
                if let err { lastError = err }
            }
        } else {
            if methods.isEmpty || methods.contains("password") {
                let (ok, err) = tryPassword()
                if ok { return true }
                if let err { lastError = err }
            }
            if methods.isEmpty || methods.contains("keyboard-interactive") {
                let (ok, err) = tryKbdInt()
                if ok { return true }
                if let err { lastError = err }
            }
        }
        return false
    }

    // MARK: - Serialized Session Access & Remote Exec

    public func withLockedSession<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard let sess = session, connected else {
            throw SSHTransportError.disconnected
        }
        return try body(sess)
    }

    public func executeCommand(_ command: String) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try self.executeCommandSync(command)
                    cont.resume(returning: result)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private func executeCommandSync(_ command: String) throws -> Data {
        try withLockedSession { sess in
            let chanType = "session"
            guard let channel = chanType.withCString({ cType in
                libssh2_channel_open_ex(
                    sess,
                    cType,
                    UInt32(chanType.utf8.count),
                    UInt32(2 * 1024 * 1024),
                    UInt32(LIBSSH2_CHANNEL_PACKET_DEFAULT),
                    nil,
                    0
                )
            }) else {
                let code = libssh2_session_last_errno(sess)
                throw SSHTransportError.libssh2Error(code: code, message: Self.sessionErrorMessage(sess, fallbackCode: code))
            }
            defer {
                _ = libssh2_channel_close(channel)
                _ = libssh2_channel_free(channel)
            }

            let req = "exec"
            let execRC = req.withCString { cReq in
                command.withCString { cCmd in
                    libssh2_channel_process_startup(
                        channel,
                        cReq,
                        UInt32(req.utf8.count),
                        cCmd,
                        UInt32(command.utf8.count)
                    )
                }
            }
            guard execRC == 0 else {
                throw SSHTransportError.libssh2Error(code: execRC, message: Self.sessionErrorMessage(sess, fallbackCode: execRC))
            }

            var stdoutData = Data()
            var stderrData = Data()
            var buffer = [CChar](repeating: 0, count: 16_384)

            while true {
                let n = libssh2_channel_read_ex(channel, 0, &buffer, buffer.count)
                if n > 0 {
                    buffer.withUnsafeBytes { raw in
                        if let base = raw.baseAddress {
                            stdoutData.append(base.assumingMemoryBound(to: UInt8.self), count: Int(n))
                        }
                    }
                } else if n == 0 {
                    break
                } else if Int32(n) == LIBSSH2_ERROR_EAGAIN {
                    continue
                } else {
                    break
                }
            }

            while true {
                let n = libssh2_channel_read_ex(channel, SSH_EXTENDED_DATA_STDERR, &buffer, buffer.count)
                if n > 0 {
                    buffer.withUnsafeBytes { raw in
                        if let base = raw.baseAddress {
                            stderrData.append(base.assumingMemoryBound(to: UInt8.self), count: Int(n))
                        }
                    }
                } else {
                    break
                }
            }

            _ = libssh2_channel_wait_eof(channel)
            _ = libssh2_channel_close(channel)
            _ = libssh2_channel_wait_closed(channel)

            let exitStatus = libssh2_channel_get_exit_status(channel)
            if exitStatus != 0 {
                let errText = String(data: stderrData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw SSHTransportError.protocolError(
                    details: errText.isEmpty ? "Remote command exited with status \(exitStatus)." : errText
                )
            }
            return stdoutData
        }
    }

    // MARK: - Disconnect

    public func disconnect() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                self.disconnectSync()
                cont.resume()
            }
        }
    }

    public func disconnectSync() {
        let (sess, fd, ctx) = lock.withLock { () -> (OpaquePointer?, Int32, Unmanaged<LibSSH2AuthContext>?) in
            let s = self.session
            let f = self.socketFD
            let c = self.authContextUnmanaged
            self.session = nil
            self.socketFD = -1
            self.authContextUnmanaged = nil
            self.connected = false
            return (s, f, c)
        }

        if let sess {
            libssh2_session_set_blocking(sess, 1)
            libssh2_session_set_timeout(sess, 2_000)
            _ = libssh2_session_disconnect_ex(sess, SSH_DISCONNECT_BY_APPLICATION, "SCP for Mac disconnect", "")
            _ = libssh2_session_free(sess)
        }
        ctx?.release()
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    // MARK: - Static Helpers

    public static func sessionErrorMessage(_ session: OpaquePointer, fallbackCode: Int32) -> String {
        var errmsg: UnsafeMutablePointer<CChar>? = nil
        var len: Int32 = 0
        let code = libssh2_session_last_error(session, &errmsg, &len, 0)
        if let errmsg, len > 0 {
            let msg = String(cString: errmsg)
            if !msg.isEmpty { return msg }
        }
        let effective = code != 0 ? code : fallbackCode
        return libssh2ErrorDescription(effective)
    }

    public static func libssh2ErrorDescription(_ code: Int32) -> String {
        switch code {
        case LIBSSH2_ERROR_NONE: return "No error"
        case LIBSSH2_ERROR_BANNER_RECV: return "Failed to receive SSH banner from server"
        case LIBSSH2_ERROR_BANNER_SEND: return "Failed to send SSH banner"
        case LIBSSH2_ERROR_KEX_FAILURE, LIBSSH2_ERROR_KEY_EXCHANGE_FAILURE: return "SSH key exchange failed"
        case LIBSSH2_ERROR_TIMEOUT, LIBSSH2_ERROR_SOCKET_TIMEOUT: return "Connection timed out"
        case LIBSSH2_ERROR_SOCKET_DISCONNECT: return "Remote host closed the connection"
        case LIBSSH2_ERROR_AUTHENTICATION_FAILED: return "Authentication failed"
        case LIBSSH2_ERROR_PUBLICKEY_UNVERIFIED: return "Public key authentication failed"
        case LIBSSH2_ERROR_KEYFILE_AUTH_FAILED: return "Private key file authentication failed"
        case LIBSSH2_ERROR_SFTP_PROTOCOL: return "SFTP protocol error"
        case LIBSSH2_ERROR_SCP_PROTOCOL: return "SCP protocol error"
        case LIBSSH2_ERROR_CHANNEL_FAILURE: return "SSH channel failure"
        case LIBSSH2_ERROR_CHANNEL_REQUEST_DENIED: return "SSH channel request denied"
        case LIBSSH2_ERROR_REQUEST_DENIED: return "SSH request denied by server"
        case LIBSSH2_ERROR_SOCKET_SEND, LIBSSH2_ERROR_SOCKET_RECV: return "Socket I/O error"
        default: return "libssh2 error code \(code)"
        }
    }

    private static func hostKeyAlgorithmName(type: Int32, blob: Data) -> String {
        // Parse exact wire algorithm identifier from the SSH host key blob first
        var reader = SSHWireReader(data: blob)
        if let alg = try? reader.readString(), !alg.isEmpty {
            return alg
        }
        switch type {
        case LIBSSH2_HOSTKEY_TYPE_RSA: return "ssh-rsa"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_256: return "ecdsa-sha2-nistp256"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_384: return "ecdsa-sha2-nistp384"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_521: return "ecdsa-sha2-nistp521"
        case LIBSSH2_HOSTKEY_TYPE_ED25519: return "ssh-ed25519"
        default: return "unknown"
        }
    }

    /// Opens a TCP socket (IPv4 or IPv6) with connect timeout and returns a blocking FD with `SO_NOSIGPIPE` & `TCP_NODELAY`.
    public static func openTCPSocket(host: String, port: Int, timeoutMs: Int32 = 15_000) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var res: UnsafeMutablePointer<addrinfo>? = nil
        let portStr = "\(port)"
        let gai = host.withCString { cHost in
            portStr.withCString { cPort in
                getaddrinfo(cHost, cPort, &hints, &res)
            }
        }
        guard gai == 0, let firstAddr = res else {
            let msg = String(cString: gai_strerror(gai))
            throw SSHTransportError.connectionFailed(details: "DNS lookup failed for \(host): \(msg)")
        }
        defer { freeaddrinfo(firstAddr) }

        var lastErr: Int32 = 0
        var ptr: UnsafeMutablePointer<addrinfo>? = firstAddr
        while let addr = ptr {
            let fd = Darwin.socket(addr.pointee.ai_family, addr.pointee.ai_socktype, addr.pointee.ai_protocol)
            if fd < 0 {
                lastErr = errno
                ptr = addr.pointee.ai_next
                continue
            }

            // Prevent SIGPIPE crashes on macOS
            var yes: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &yes, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))

            // Non-blocking connect with poll timeout
            let origFlags = fcntl(fd, F_GETFL, 0)
            _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)

            let rc = Darwin.connect(fd, addr.pointee.ai_addr, addr.pointee.ai_addrlen)
            var ok = false
            if rc == 0 {
                ok = true
            } else if errno == EINPROGRESS {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let pollRC = Darwin.poll(&pfd, 1, timeoutMs)
                if pollRC > 0 {
                    var sockErr: Int32 = 0
                    var errLen = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(fd, SOL_SOCKET, SO_ERROR, &sockErr, &errLen) == 0 && sockErr == 0 {
                        ok = true
                    } else {
                        lastErr = sockErr != 0 ? sockErr : ECONNREFUSED
                    }
                } else if pollRC == 0 {
                    lastErr = ETIMEDOUT
                } else {
                    lastErr = errno
                }
            } else {
                lastErr = errno
            }

            if ok {
                // Restore blocking mode for libssh2 handshake
                _ = fcntl(fd, F_SETFL, origFlags & ~O_NONBLOCK)
                return fd
            }

            Darwin.close(fd)
            ptr = addr.pointee.ai_next
        }

        let errDesc = lastErr != 0 ? String(cString: strerror(lastErr)) : "Connection refused"
        throw SSHTransportError.connectionFailed(details: "Could not connect to \(host):\(port): \(errDesc)")
    }

    private func log(_ level: SessionLogEntry.Level, _ message: String) {
        onLog?(SessionLogEntry(level: level, message: message))
    }
}
