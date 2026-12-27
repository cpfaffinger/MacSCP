import Foundation
import Darwin

/// Native POSIX AF_UNIX client for communicating with macOS `ssh-agent` (`SSH_AUTH_SOCK`)
/// or any compatible OpenSSH agent socket (including MacSCP's built-in Pageant socket).
public struct SystemSSHAgentClient: Sendable {
    public let socketPath: String

    public init(socketPath: String? = nil) {
        self.socketPath = socketPath ?? ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] ?? ""
    }

    public var isAvailable: Bool {
        !socketPath.isEmpty && FileManager.default.fileExists(atPath: socketPath)
    }

    public func requestIdentities() throws -> [SSHAgentIdentity] {
        let (msgType, payload) = try sendAndReceive(type: .requestIdentities, payload: Data())
        guard msgType == .identitiesAnswer else {
            throw SSHAgentError.protocolError("Expected identities answer, got \(msgType)")
        }
        return try SSHAgentWire.decodeIdentitiesAnswer(payload: payload, source: .system)
    }

    public func sign(publicKeyBlob: Data, data: Data, flags: UInt32 = 0) throws -> Data {
        var w = SSHWireWriter()
        w.writeData(publicKeyBlob)
        w.writeData(data)
        w.writeUInt32(flags)

        let (msgType, payload) = try sendAndReceive(type: .signRequest, payload: w.data)
        guard msgType == .signResponse else {
            throw SSHAgentError.agentRefused
        }
        return try SSHAgentWire.decodeSignResponse(payload: payload)
    }

    /// Exchanges a raw length-prefixed SSH agent packet directly (used for SSH agent forwarding).
    public func exchangeRawPacket(_ rawRequestFrame: Data) throws -> Data {
        let fd = try openSocket()
        defer { close(fd) }

        try writeAll(fd: fd, data: rawRequestFrame)
        let header = try readExact(fd: fd, count: 4)
        let len = header.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
        guard len > 0 && len < 4 * 1024 * 1024 else {
            throw SSHAgentError.protocolError("Invalid agent response length: \(len)")
        }
        let body = try readExact(fd: fd, count: Int(len))
        var full = Data(capacity: 4 + body.count)
        full.append(header)
        full.append(body)
        return full
    }

    private func sendAndReceive(type: SSHAgentMessageType, payload: Data) throws -> (SSHAgentMessageType, Data) {
        let frame = SSHAgentWire.encodePacket(type: type, payload: payload)
        let responseFrame = try exchangeRawPacket(frame)
        guard responseFrame.count >= 5 else {
            throw SSHAgentError.protocolError("Truncated agent response")
        }
        guard let respType = SSHAgentMessageType(rawValue: responseFrame[4]) else {
            throw SSHAgentError.protocolError("Unknown agent message type \(responseFrame[4])")
        }
        return (respType, Data(responseFrame.dropFirst(5)))
    }

    private func openSocket() throws -> Int32 {
        guard !socketPath.isEmpty else {
            throw SSHAgentError.socketUnavailable("SSH_AUTH_SOCK is not set")
        }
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
            throw SSHAgentError.socketUnavailable("Socket path too long")
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { dst in
                for i in 0..<pathUTF8.count {
                    dst[i] = pathUTF8[i]
                }
                dst[pathUTF8.count] = 0
            }
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard res == 0 else {
            let err = String(cString: strerror(errno))
            close(fd)
            throw SSHAgentError.connectionFailed(err)
        }
        return fd
    }

    private func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n <= 0 {
                    throw SSHAgentError.ioError(String(cString: strerror(errno)))
                }
                written += n
            }
        }
    }

    private func readExact(fd: Int32, count: Int) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let n = Darwin.read(fd, &buffer[offset], count - offset)
            if n <= 0 {
                throw SSHAgentError.ioError(n == 0 ? "EOF from agent" : String(cString: strerror(errno)))
            }
            offset += n
        }
        return Data(buffer)
    }
}
