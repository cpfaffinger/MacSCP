import Foundation
import Darwin
import CSSH2

public enum TunnelRuntimeState: Equatable, Sendable {
    case stopped
    case running
    case failed(String)
}

/// 100% embedded, in-process SSH port forwarding manager supporting:
/// - Local forwarding (`-L`): `libssh2_channel_direct_tcpip_ex`
/// - Dynamic SOCKS5 proxy (`-D`): RFC 1928 SOCKS5 + `libssh2_channel_direct_tcpip_ex`
/// - Remote forwarding (`-R`): `libssh2_channel_forward_listen_ex` / `libssh2_channel_forward_accept`
/// Zero external `/usr/bin/ssh` processes!
public final class TunnelManager: @unchecked Sendable {
    private let makeClient: @Sendable () async throws -> EmbeddedSSHClient
    private let lock = NSLock()
    private var workers: [UUID: TunnelWorker] = [:]
    private var states: [UUID: TunnelRuntimeState] = [:]

    public var onStateChanged: (@Sendable (UUID, TunnelRuntimeState) -> Void)?

    public init(makeClient: @escaping @Sendable () async throws -> EmbeddedSSHClient) {
        self.makeClient = makeClient
    }

    public func state(for id: UUID) -> TunnelRuntimeState {
        lock.withLock { states[id] ?? .stopped }
    }

    public func start(tunnel: TunnelConfig) async throws {
        await stop(tunnelID: tunnel.id)

        let worker = TunnelWorker(config: tunnel, makeClient: makeClient)
        do {
            try await worker.start()
            lock.withLock { workers[tunnel.id] = worker }
            setState(.running, for: tunnel.id)
        } catch {
            let msg = SSHErrorFormatter.shortDescription(error)
            setState(.failed(msg), for: tunnel.id)
            throw error
        }
    }

    public func stop(tunnelID: UUID) async {
        let worker = lock.withLock { workers.removeValue(forKey: tunnelID) }
        worker?.stop()
        setState(.stopped, for: tunnelID)
    }

    public func stopAll() async {
        let allWorkers = lock.withLock { () -> [UUID: TunnelWorker] in
            let copy = workers
            workers.removeAll()
            return copy
        }
        for (id, worker) in allWorkers {
            worker.stop()
            setState(.stopped, for: id)
        }
    }

    private func setState(_ state: TunnelRuntimeState, for id: UUID) {
        let cb = lock.withLock { () -> (@Sendable (UUID, TunnelRuntimeState) -> Void)? in
            states[id] = state
            return onStateChanged
        }
        cb?(id, state)
    }
}

// MARK: - Embedded Tunnel Worker (Local / SOCKS5 / Remote)

private final class TunnelWorker: @unchecked Sendable {
    let config: TunnelConfig
    let makeClient: @Sendable () async throws -> EmbeddedSSHClient

    private let lock = NSLock()
    private var stopped = false
    private var listenFD: Int32 = -1
    private var activeRelays: [RelayControl] = []
    private var remoteClient: EmbeddedSSHClient?

    init(config: TunnelConfig, makeClient: @escaping @Sendable () async throws -> EmbeddedSSHClient) {
        self.config = config
        self.makeClient = makeClient
    }

    func start() async throws {
        switch config.type {
        case .local, .dynamicSOCKS5:
            let fd = try Self.createListeningSocket(bindAddress: config.bindAddress, port: config.sourcePort)
            lock.withLock { listenFD = fd }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.acceptLoop(listenFD: fd)
            }

        case .remote:
            let client = try await makeClient()
            lock.withLock { remoteClient = client }
            try await startRemoteForward(client: client)
        }
    }

    func stop() {
        let (lfd, relays, rClient) = lock.withLock { () -> (Int32, [RelayControl], EmbeddedSSHClient?) in
            stopped = true
            let f = listenFD
            listenFD = -1
            let r = activeRelays
            activeRelays.removeAll()
            let rc = remoteClient
            remoteClient = nil
            return (f, r, rc)
        }
        if lfd >= 0 {
            Darwin.shutdown(lfd, SHUT_RDWR)
            Darwin.close(lfd)
        }
        for relay in relays {
            relay.cancel()
        }
        rClient?.disconnectSync()
    }

    // MARK: - Local (-L) & Dynamic SOCKS5 (-D) Accept Loop

    private func acceptLoop(listenFD: Int32) {
        while !lock.withLock({ stopped }) {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let prc = Darwin.poll(&pfd, 1, 500)
            if prc <= 0 { continue }

            var addr = sockaddr_storage()
            var addrLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &addrLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                break
            }

            var yes: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))

            let control = RelayControl(localFD: clientFD)
            lock.withLock { activeRelays.append(control) }

            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else {
                    Darwin.close(clientFD)
                    return
                }
                defer {
                    self.lock.withLock {
                        self.activeRelays.removeAll { $0 === control }
                    }
                }
                await self.handleLocalOrSocksConnection(clientFD: clientFD, control: control)
            }
        }
    }

    private func handleLocalOrSocksConnection(clientFD: Int32, control: RelayControl) async {
        defer { Darwin.close(clientFD) }

        let targetHost: String
        let targetPort: Int

        if config.type == .dynamicSOCKS5 {
            guard let parsed = Self.performSOCKS5Handshake(fd: clientFD) else {
                return
            }
            targetHost = parsed.host
            targetPort = parsed.port
        } else {
            targetHost = config.destinationHost
            targetPort = config.destinationPort
        }

        do {
            let sshClient = try await makeClient()
            defer { sshClient.disconnectSync() }

            guard let sess = sshClient.rawSession else { return }
            let sshFD = sshClient.rawSocketFD
            guard sshFD >= 0 else { return }

            libssh2_session_set_blocking(sess, 1)
            guard let channel = targetHost.withCString({ cDest in
                "127.0.0.1".withCString { cSrc in
                    libssh2_channel_direct_tcpip_ex(sess, cDest, Int32(targetPort), cSrc, Int32(config.sourcePort))
                }
            }) else {
                if config.type == .dynamicSOCKS5 {
                    Self.sendSOCKS5Reply(fd: clientFD, status: 0x05) // Connection refused
                }
                return
            }
            defer {
                libssh2_session_set_blocking(sess, 1)
                libssh2_session_set_timeout(sess, 1_000)
                _ = libssh2_channel_close(channel)
                _ = libssh2_channel_free(channel)
            }

            if config.type == .dynamicSOCKS5 {
                Self.sendSOCKS5Reply(fd: clientFD, status: 0x00) // Succeeded
            }

            Self.relayBidirectional(localFD: clientFD, sess: sess, sshFD: sshFD, channel: channel, control: control)
        } catch {
            if config.type == .dynamicSOCKS5 {
                Self.sendSOCKS5Reply(fd: clientFD, status: 0x01) // General failure
            }
        }
    }

    // MARK: - Remote Forwarding (-R)

    private func startRemoteForward(client: EmbeddedSSHClient) async throws {
        let wrappedListener: SendableOpaquePointer = try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let sess = client.rawSession else {
                    cont.resume(throwing: SSHTransportError.disconnected)
                    return
                }
                libssh2_session_set_blocking(sess, 1)
                var boundPort: Int32 = 0
                let bindHost = self.config.bindAddress.isEmpty ? "127.0.0.1" : self.config.bindAddress
                guard let l = bindHost.withCString({ cHost in
                    libssh2_channel_forward_listen_ex(sess, cHost, Int32(self.config.sourcePort), &boundPort, 16)
                }) else {
                    let code = libssh2_session_last_errno(sess)
                    cont.resume(throwing: SSHTransportError.libssh2Error(
                        code: code,
                        message: "Remote forward listen failed: \(EmbeddedSSHClient.sessionErrorMessage(sess, fallbackCode: code))"
                    ))
                    return
                }
                cont.resume(returning: SendableOpaquePointer(pointer: l))
            }
        }

        // Run remote accept loop on a dedicated background thread
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.remoteAcceptLoop(client: client, listener: wrappedListener.pointer)
        }
    }

    private func remoteAcceptLoop(client: EmbeddedSSHClient, listener: OpaquePointer) {
        guard let sess = client.rawSession else { return }
        let sshFD = client.rawSocketFD
        libssh2_session_set_blocking(sess, 0)

        defer {
            libssh2_session_set_blocking(sess, 1)
            libssh2_session_set_timeout(sess, 1_000)
            _ = libssh2_channel_forward_cancel(listener)
        }

        while !lock.withLock({ stopped }) {
            if let channel = libssh2_channel_forward_accept(listener) {
                if let localFD = try? EmbeddedSSHClient.openTCPSocket(
                    host: config.destinationHost,
                    port: config.destinationPort,
                    timeoutMs: 10_000
                ) {
                    let control = RelayControl(localFD: localFD)
                    lock.withLock { activeRelays.append(control) }
                    Self.relayBidirectional(localFD: localFD, sess: sess, sshFD: sshFD, channel: channel, control: control)
                    lock.withLock { activeRelays.removeAll { $0 === control } }
                    Darwin.close(localFD)
                }
                libssh2_session_set_blocking(sess, 1)
                libssh2_session_set_timeout(sess, 1_000)
                _ = libssh2_channel_close(channel)
                _ = libssh2_channel_free(channel)
                libssh2_session_set_blocking(sess, 0)
            } else {
                let err = libssh2_session_last_errno(sess)
                if err != LIBSSH2_ERROR_EAGAIN {
                    break
                }
                var pfd = pollfd(fd: sshFD, events: Int16(POLLIN), revents: 0)
                _ = Darwin.poll(&pfd, 1, 250)
            }
        }
    }

    // MARK: - Bidirectional Non-Blocking Poll Relay

    private static func relayBidirectional(
        localFD: Int32,
        sess: OpaquePointer,
        sshFD: Int32,
        channel: OpaquePointer,
        control: RelayControl
    ) {
        let origLocalFlags = fcntl(localFD, F_GETFL, 0)
        _ = fcntl(localFD, F_SETFL, origLocalFlags | O_NONBLOCK)
        libssh2_session_set_blocking(sess, 0)

        var toRemote = Data()
        var toLocal = Data()
        var localBuf = [UInt8](repeating: 0, count: 16_384)
        var sshBuf = [CChar](repeating: 0, count: 16_384)
        var localEOF = false
        var remoteEOF = false

        while !control.isCancelled {
            // 1. Read from local TCP socket into toRemote
            if !localEOF && toRemote.count < 131_072 {
                let n = Darwin.read(localFD, &localBuf, localBuf.count)
                if n > 0 {
                    toRemote.append(contentsOf: localBuf[0..<n])
                } else if n == 0 {
                    localEOF = true
                    _ = libssh2_channel_send_eof(channel)
                } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                    break
                }
            }

            // 2. Write toRemote into SSH channel
            if !toRemote.isEmpty {
                var written = 0
                var fatal = false
                toRemote.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                    while written < toRemote.count {
                        let n = libssh2_channel_write_ex(channel, 0, base.advanced(by: written), toRemote.count - written)
                        if n > 0 {
                            written += n
                        } else if Int32(n) == LIBSSH2_ERROR_EAGAIN {
                            break
                        } else {
                            fatal = true
                            break
                        }
                    }
                }
                if fatal { break }
                if written > 0 {
                    toRemote.removeFirst(written)
                }
            }

            // 3. Read from SSH channel into toLocal
            if !remoteEOF && toLocal.count < 131_072 {
                let n = libssh2_channel_read_ex(channel, 0, &sshBuf, sshBuf.count)
                if n > 0 {
                    sshBuf.withUnsafeBytes { raw in
                        if let base = raw.baseAddress {
                            toLocal.append(base.assumingMemoryBound(to: UInt8.self), count: n)
                        }
                    }
                } else if n == 0 {
                    if libssh2_channel_eof(channel) != 0 {
                        remoteEOF = true
                    }
                } else if Int32(n) != LIBSSH2_ERROR_EAGAIN {
                    break
                }
            }

            // 4. Write toLocal to local TCP socket
            if !toLocal.isEmpty {
                var written = 0
                var fatal = false
                toLocal.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    while written < toLocal.count {
                        let n = Darwin.write(localFD, base.advanced(by: written), toLocal.count - written)
                        if n > 0 {
                            written += n
                        } else if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                            break
                        } else {
                            fatal = true
                            break
                        }
                    }
                }
                if fatal { break }
                if written > 0 {
                    toLocal.removeFirst(written)
                }
            }

            if remoteEOF && toLocal.isEmpty {
                break
            }
            if localEOF && toRemote.isEmpty && remoteEOF {
                break
            }

            var localEvents: Int16 = localEOF ? 0 : Int16(POLLIN)
            if !toLocal.isEmpty { localEvents |= Int16(POLLOUT) }

            var sshEvents: Int16 = Int16(POLLIN)
            let dirs = libssh2_session_block_directions(sess)
            if (dirs & LIBSSH2_SESSION_BLOCK_OUTBOUND) != 0 || !toRemote.isEmpty {
                sshEvents |= Int16(POLLOUT)
            }

            var pfds = [
                pollfd(fd: localFD, events: localEvents, revents: 0),
                pollfd(fd: sshFD, events: sshEvents, revents: 0)
            ]
            let prc = Darwin.poll(&pfds, 2, 250)
            if prc < 0 && errno != EINTR {
                break
            }
        }
    }

    // MARK: - RFC 1928 SOCKS5 Handshake

    private static func performSOCKS5Handshake(fd: Int32) -> (host: String, port: Int)? {
        // 1. Greeting: VER(1) NMETHODS(1) METHODS(NMETHODS)
        guard let head = readExact(fd: fd, count: 2), head[0] == 0x05 else { return nil }
        let nMethods = Int(head[1])
        guard nMethods > 0, readExact(fd: fd, count: nMethods) != nil else { return nil }

        // Reply: VER=5, METHOD=0 (no authentication)
        _ = writeAll(fd: fd, bytes: [0x05, 0x00])

        // 2. Request: VER(1) CMD(1) RSV(1) ATYP(1)
        guard let req = readExact(fd: fd, count: 4), req[0] == 0x05, req[1] == 0x01 else {
            sendSOCKS5Reply(fd: fd, status: 0x07) // Command not supported
            return nil
        }

        let atyp = req[3]
        let host: String
        switch atyp {
        case 0x01: // IPv4
            guard let addr = readExact(fd: fd, count: 4) else { return nil }
            host = "\(addr[0]).\(addr[1]).\(addr[2]).\(addr[3])"
        case 0x03: // Domain name
            guard let lenByte = readExact(fd: fd, count: 1),
                  let domainBytes = readExact(fd: fd, count: Int(lenByte[0])),
                  let domain = String(bytes: domainBytes, encoding: .utf8) else { return nil }
            host = domain
        case 0x04: // IPv6
            guard let addr = readExact(fd: fd, count: 16) else { return nil }
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let ok = addr.withUnsafeBytes { raw in
                inet_ntop(AF_INET6, raw.baseAddress, &buf, socklen_t(buf.count)) != nil
            }
            guard ok else { return nil }
            host = String(cString: buf)
        default:
            sendSOCKS5Reply(fd: fd, status: 0x08) // Address type not supported
            return nil
        }

        guard let portBytes = readExact(fd: fd, count: 2) else { return nil }
        let port = (Int(portBytes[0]) << 8) | Int(portBytes[1])
        return (host, port)
    }

    private static func sendSOCKS5Reply(fd: Int32, status: UInt8) {
        _ = writeAll(fd: fd, bytes: [0x05, status, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
    }

    private static func readExact(fd: Int32, count: Int) -> [UInt8]? {
        var result = [UInt8](repeating: 0, count: count)
        var readSoFar = 0
        while readSoFar < count {
            let n = result.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!.advanced(by: readSoFar), count - readSoFar)
            }
            if n <= 0 { return nil }
            readSoFar += n
        }
        return result
    }

    private static func writeAll(fd: Int32, bytes: [UInt8]) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let n = bytes.withUnsafeBytes { raw in
                Darwin.write(fd, raw.baseAddress!.advanced(by: offset), bytes.count - offset)
            }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }

    // MARK: - Listening Socket

    private static func createListeningSocket(bindAddress: String, port: Int) throws -> Int32 {
        let host = bindAddress.isEmpty ? "127.0.0.1" : bindAddress
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = AI_PASSIVE

        var res: UnsafeMutablePointer<addrinfo>? = nil
        let gai = host.withCString { cHost in
            "\(port)".withCString { cPort in
                getaddrinfo(cHost, cPort, &hints, &res)
            }
        }
        guard gai == 0, let first = res else {
            throw SSHTransportError.connectionFailed(details: "Failed to resolve bind address \(host):\(port)")
        }
        defer { freeaddrinfo(first) }

        var lastErr: Int32 = 0
        var ptr: UnsafeMutablePointer<addrinfo>? = first
        while let addr = ptr {
            let fd = Darwin.socket(addr.pointee.ai_family, addr.pointee.ai_socktype, addr.pointee.ai_protocol)
            if fd < 0 {
                lastErr = errno
                ptr = addr.pointee.ai_next
                continue
            }
            var yes: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

            if Darwin.bind(fd, addr.pointee.ai_addr, addr.pointee.ai_addrlen) == 0 &&
               Darwin.listen(fd, 32) == 0 {
                return fd
            }
            lastErr = errno
            Darwin.close(fd)
            ptr = addr.pointee.ai_next
        }

        throw SSHTransportError.connectionFailed(
            details: "Cannot listen on \(host):\(port): \(String(cString: strerror(lastErr)))"
        )
    }
}

private struct SendableOpaquePointer: @unchecked Sendable {
    let pointer: OpaquePointer
}

private final class RelayControl: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let localFD: Int32

    init(localFD: Int32) {
        self.localFD = localFD
    }

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func cancel() {
        lock.withLock { cancelled = true }
        Darwin.shutdown(localFD, SHUT_RDWR)
    }
}
