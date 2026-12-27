import Foundation
import Darwin

/// Built-in Pageant-equivalent SSH Key Agent for macOS.
/// Holds decrypted `.ppk` and OpenSSH private keys in memory, can bridge to macOS system `ssh-agent`,
/// and optionally serves an OpenSSH-compatible Unix domain socket (`agent.sock`) for agent forwarding
/// and external CLI tools.
public final class MacSCPKeyAgent: @unchecked Sendable {
    public static let shared = MacSCPKeyAgent()

    private let lock = NSLock()
    private var loadedKeys: [SSHKeyPair] = []
    private var serverSocketFD: Int32 = -1
    private var acceptQueue = DispatchQueue(label: "com.macscp.keyagent.accept", qos: .userInitiated)
    private var isServerRunning: Bool = false

    public private(set) var socketPath: String
    public var includeSystemAgent: Bool = true
    public var onChange: (@Sendable () -> Void)?

    public init(socketPath: String? = nil) {
        if let socketPath {
            self.socketPath = socketPath
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = appSupport.appendingPathComponent("MacSCP", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.socketPath = dir.appendingPathComponent("agent.sock").path
        }
    }

    deinit {
        stopSocketServer()
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isServerRunning
    }

    // MARK: - Key Management

    @discardableResult
    public func addKey(_ keyPair: SSHKeyPair) -> SSHAgentIdentity {
        lock.lock()
        if !loadedKeys.contains(where: { $0.publicKeyBlob == keyPair.publicKeyBlob }) {
            loadedKeys.append(keyPair)
        }
        let cb = onChange
        lock.unlock()
        cb?()
        return SSHAgentIdentity(publicKeyBlob: keyPair.publicKeyBlob, comment: keyPair.comment, source: .builtin)
    }

    @discardableResult
    public func addKeyFile(at path: String, passphrase: String? = nil) throws -> SSHAgentIdentity {
        let keyPair = try OpenSSHKeyCodec.loadAnyPrivateKey(fromFileAt: path, passphrase: passphrase)
        return addKey(keyPair)
    }

    public func removeKey(publicKeyBlob: Data) {
        lock.lock()
        loadedKeys.removeAll { $0.publicKeyBlob == publicKeyBlob }
        let cb = onChange
        lock.unlock()
        cb?()
    }

    public func removeKey(id: UUID) {
        lock.lock()
        loadedKeys.removeAll { $0.id == id }
        let cb = onChange
        lock.unlock()
        cb?()
    }

    public func removeAllKeys() {
        lock.lock()
        loadedKeys.removeAll()
        let cb = onChange
        lock.unlock()
        cb?()
    }

    public func builtinKeys() -> [SSHKeyPair] {
        lock.lock()
        defer { lock.unlock() }
        return loadedKeys
    }

    public func builtinIdentities() -> [SSHAgentIdentity] {
        builtinKeys().map {
            SSHAgentIdentity(publicKeyBlob: $0.publicKeyBlob, comment: $0.comment, source: .builtin)
        }
    }

    public func systemIdentities() -> [SSHAgentIdentity] {
        let sys = SystemSSHAgentClient()
        guard sys.isAvailable, sys.socketPath != socketPath else { return [] }
        return (try? sys.requestIdentities()) ?? []
    }

    public func allIdentities() -> [SSHAgentIdentity] {
        var result = builtinIdentities()
        if includeSystemAgent {
            let existing = Set(result.map(\.publicKeyBlob))
            for sysId in systemIdentities() where !existing.contains(sysId.publicKeyBlob) {
                result.append(sysId)
            }
        }
        return result
    }

    public func sign(publicKeyBlob: Data, data: Data, flags: UInt32 = 0) throws -> Data {
        lock.lock()
        let match = loadedKeys.first { $0.publicKeyBlob == publicKeyBlob }
        lock.unlock()

        if let match {
            return try match.signSSH(data: data, agentFlags: flags)
        }

        if includeSystemAgent {
            let sys = SystemSSHAgentClient()
            if sys.isAvailable && sys.socketPath != socketPath {
                return try sys.sign(publicKeyBlob: publicKeyBlob, data: data, flags: flags)
            }
        }

        throw SSHAgentError.keyNotFound
    }

    // MARK: - Protocol Request Handler (used by both socket server & SSH agent forwarding)

    public func handleRawRequest(typeByte: UInt8, payload: Data) -> Data {
        guard let msgType = SSHAgentMessageType(rawValue: typeByte) else {
            return SSHAgentWire.encodePacket(type: .failure)
        }

        switch msgType {
        case .requestIdentities:
            return SSHAgentWire.encodeIdentitiesAnswer(allIdentities())

        case .signRequest:
            do {
                var r = SSHWireReader(data: payload)
                let pubBlob = try r.readData()
                let dataToSign = try r.readData()
                let flags = r.remainingCount >= 4 ? try r.readUInt32() : 0
                let sig = try sign(publicKeyBlob: pubBlob, data: dataToSign, flags: flags)
                return SSHAgentWire.encodeSignResponse(signatureBlob: sig)
            } catch {
                return SSHAgentWire.encodePacket(type: .failure)
            }

        case .removeIdentity:
            do {
                var r = SSHWireReader(data: payload)
                let pubBlob = try r.readData()
                removeKey(publicKeyBlob: pubBlob)
                return SSHAgentWire.encodePacket(type: .success)
            } catch {
                return SSHAgentWire.encodePacket(type: .failure)
            }

        case .removeAllIdentities:
            removeAllKeys()
            return SSHAgentWire.encodePacket(type: .success)

        default:
            return SSHAgentWire.encodePacket(type: .failure)
        }
    }

    // MARK: - Local Unix Socket Server (Pageant Daemon)

    public func startSocketServer() throws {
        lock.lock()
        if isServerRunning {
            lock.unlock()
            return
        }
        lock.unlock()

        let dir = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw SSHAgentError.connectionFailed(String(cString: strerror(errno)))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathUTF8 = Array(socketPath.utf8)
        guard pathUTF8.count < maxLen else {
            close(fd)
            throw SSHAgentError.socketUnavailable("Agent socket path exceeds sun_path limit")
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { dst in
                for i in 0..<pathUTF8.count { dst[i] = pathUTF8[i] }
                dst[pathUTF8.count] = 0
            }
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            let err = String(cString: strerror(errno))
            close(fd)
            throw SSHAgentError.connectionFailed("bind failed: \(err)")
        }

        chmod(socketPath, 0o600)

        guard listen(fd, 16) == 0 else {
            let err = String(cString: strerror(errno))
            close(fd)
            unlink(socketPath)
            throw SSHAgentError.connectionFailed("listen failed: \(err)")
        }

        lock.lock()
        serverSocketFD = fd
        isServerRunning = true
        let cb = onChange
        lock.unlock()
        cb?()

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    public func stopSocketServer() {
        lock.lock()
        let fd = serverSocketFD
        serverSocketFD = -1
        isServerRunning = false
        let cb = onChange
        lock.unlock()

        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            close(fd)
            unlink(socketPath)
        }
        cb?()
    }

    private func acceptLoop(listenFD: Int32) {
        while isRunning {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if !isRunning { break }
                continue
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.serveClient(fd: clientFD)
            }
        }
    }

    private func serveClient(fd: Int32) {
        defer { close(fd) }
        while true {
            guard let header = readExact(fd: fd, count: 4) else { break }
            let length = header.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
            guard length >= 1 && length < 4 * 1024 * 1024 else { break }
            guard let body = readExact(fd: fd, count: Int(length)) else { break }

            let typeByte = body[0]
            let payload = Data(body.dropFirst(1))
            let response = handleRawRequest(typeByte: typeByte, payload: payload)
            if !writeAll(fd: fd, data: response) { break }
        }
    }

    private func readExact(fd: Int32, count: Int) -> Data? {
        var buf = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let n = Darwin.read(fd, &buf[offset], count - offset)
            if n <= 0 { return nil }
            offset += n
        }
        return Data(buf)
    }

    private func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return true }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }
}
