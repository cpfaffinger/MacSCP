import Foundation
import NIO
import NIOSSH
import Citadel

public enum TunnelRuntimeState: Equatable, Sendable {
    case stopped
    case running
    case failed(String)
}

/// Manages Local (-L), Remote (-R), and Dynamic SOCKS5 (-D) SSH port forwarding tunnels on an active `SSHClient`.
public final class TunnelManager: @unchecked Sendable {
    private let client: SSHClient
    private let lock = NSLock()
    private var localServers: [UUID: Channel] = [:]
    private var remoteTasks: [UUID: Task<Void, Never>] = [:]
    private var states: [UUID: TunnelRuntimeState] = [:]

    public var onStateChanged: (@Sendable (UUID, TunnelRuntimeState) -> Void)?

    public init(client: SSHClient) {
        self.client = client
    }

    public func state(for id: UUID) -> TunnelRuntimeState {
        lock.lock()
        defer { lock.unlock() }
        return states[id] ?? .stopped
    }

    public func start(tunnel: TunnelConfig) async throws {
        switch tunnel.type {
        case .local:
            try await startLocalForward(tunnel)
        case .remote:
            try await startRemoteForward(tunnel)
        case .dynamicSOCKS5:
            try await startDynamicSOCKS5(tunnel)
        }
        setState(.running, for: tunnel.id)
    }

    public func stop(tunnelID: UUID) async {
        let (server, remoteTask): (Channel?, Task<Void, Never>?) = lock.withLock {
            (localServers.removeValue(forKey: tunnelID), remoteTasks.removeValue(forKey: tunnelID))
        }

        if let server {
            try? await server.close()
        }
        remoteTask?.cancel()
        setState(.stopped, for: tunnelID)
    }

    public func stopAll() async {
        let ids: [UUID] = lock.withLock {
            Array(Set(localServers.keys).union(remoteTasks.keys))
        }
        for id in ids {
            await stop(tunnelID: id)
        }
    }

    private func setState(_ state: TunnelRuntimeState, for id: UUID) {
        lock.lock()
        states[id] = state
        let cb = onStateChanged
        lock.unlock()
        cb?(id, state)
    }

    // MARK: - Local Port Forwarding (-L)

    private func startLocalForward(_ tunnel: TunnelConfig) async throws {
        let sshClient = self.client
        let targetHost = tunnel.destinationHost
        let targetPort = tunnel.destinationPort

        let bootstrap = ServerBootstrap(group: sshClient.eventLoop)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { localChannel in
                let originator = localChannel.remoteAddress ?? (try! SocketAddress(ipAddress: "127.0.0.1", port: 0))
                let directSettings = SSHChannelType.DirectTCPIP(
                    targetHost: targetHost,
                    targetPort: targetPort,
                    originatorAddress: originator
                )
                let promise = localChannel.eventLoop.makePromise(of: Void.self)
                Task {
                    do {
                        let sshChannel = try await sshClient.createDirectTCPIPChannel(using: directSettings) { channel in
                            channel.eventLoop.makeSucceededVoidFuture()
                        }
                        try await Self.bridgeBidirectional(localChannel: localChannel, remoteChannel: sshChannel)
                        promise.succeed(())
                    } catch {
                        localChannel.close(promise: nil)
                        promise.fail(error)
                    }
                }
                return promise.futureResult
            }

        let serverChannel = try await bootstrap.bind(host: tunnel.bindAddress, port: tunnel.sourcePort).get()
        lock.withLock {
            localServers[tunnel.id] = serverChannel
        }
    }

    // MARK: - Remote Port Forwarding (-R)

    private func startRemoteForward(_ tunnel: TunnelConfig) async throws {
        let targetHost = tunnel.destinationHost
        let targetPort = tunnel.destinationPort
        let bindHost = tunnel.bindAddress.isEmpty ? "127.0.0.1" : tunnel.bindAddress
        let sourcePort = tunnel.sourcePort
        let tunnelID = tunnel.id
        let sshClient = self.client

        let opened = AsyncStream<Result<Void, Error>>.makeStream()
        let task = Task { [weak self] in
            do {
                try await sshClient.runRemotePortForward(
                    host: bindHost,
                    port: sourcePort,
                    forwardingTo: targetHost,
                    port: targetPort
                ) { _ in
                    opened.continuation.yield(.success(()))
                    opened.continuation.finish()
                }
                self?.setState(.stopped, for: tunnelID)
            } catch {
                opened.continuation.yield(.failure(error))
                opened.continuation.finish()
                if !(error is CancellationError) {
                    self?.setState(.failed(error.localizedDescription), for: tunnelID)
                }
            }
        }

        lock.withLock {
            remoteTasks[tunnelID] = task
        }

        for await result in opened.stream {
            if case .failure(let err) = result {
                lock.withLock { _ = remoteTasks.removeValue(forKey: tunnelID) }
                throw err
            }
            break
        }
    }

    // MARK: - Dynamic SOCKS5 Proxy (-D)

    private func startDynamicSOCKS5(_ tunnel: TunnelConfig) async throws {
        let sshClient = self.client

        let bootstrap = ServerBootstrap(group: sshClient.eventLoop)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { localChannel in
                localChannel.pipeline.addHandler(SOCKS5TunnelHandler(sshClient: sshClient))
            }

        let serverChannel = try await bootstrap.bind(host: tunnel.bindAddress, port: tunnel.sourcePort).get()
        lock.withLock {
            localServers[tunnel.id] = serverChannel
        }
    }

    // MARK: - Bidirectional Channel Bridge

    internal static func bridgeBidirectional(localChannel: Channel, remoteChannel: Channel) async throws {
        let localToRemote = ChannelRelayHandler(target: remoteChannel)
        let remoteToLocal = ChannelRelayHandler(target: localChannel)
        try await localChannel.pipeline.addHandler(localToRemote).get()
        try await remoteChannel.pipeline.addHandler(remoteToLocal).get()
    }
}

private final class ChannelRelayHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let target: Channel

    init(target: Channel) {
        self.target = target
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buf = unwrapInboundIn(data)
        target.writeAndFlush(buf, promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        target.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
        target.close(promise: nil)
    }
}

/// Minimal RFC 1928 SOCKS5 CONNECT handler forwarding TCP streams over SSH `direct-tcpip`.
private final class SOCKS5TunnelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private enum State {
        case greeting
        case request
        case relaying(Channel)
        case connecting
    }

    private let sshClient: SSHClient
    private var state: State = .greeting
    private var buffer = ByteBuffer()

    init(sshClient: SSHClient) {
        self.sshClient = sshClient
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)

        if case .relaying(let sshChannel) = state {
            sshChannel.writeAndFlush(incoming, promise: nil)
            return
        }

        buffer.writeBuffer(&incoming)

        switch state {
        case .greeting:
            guard buffer.readableBytes >= 2,
                  let ver = buffer.getInteger(at: buffer.readerIndex, as: UInt8.self),
                  let nMethods = buffer.getInteger(at: buffer.readerIndex + 1, as: UInt8.self) else {
                return
            }
            let totalNeeded = 2 + Int(nMethods)
            guard buffer.readableBytes >= totalNeeded else { return }
            guard ver == 0x05 else {
                context.close(promise: nil)
                return
            }
            buffer.moveReaderIndex(forwardBy: totalNeeded)
            state = .request
            var reply = context.channel.allocator.buffer(capacity: 2)
            reply.writeBytes([0x05, 0x00]) // SOCKS5, NO AUTH
            context.writeAndFlush(wrapOutboundOut(reply), promise: nil)

        case .request:
            guard buffer.readableBytes >= 4 else { return }
            let start = buffer.readerIndex
            guard let ver = buffer.getInteger(at: start, as: UInt8.self),
                  let cmd = buffer.getInteger(at: start + 1, as: UInt8.self),
                  let atyp = buffer.getInteger(at: start + 3, as: UInt8.self),
                  ver == 0x05, cmd == 0x01 else {
                context.close(promise: nil)
                return
            }

            let targetHost: String
            let portOffset: Int

            switch atyp {
            case 0x01: // IPv4
                guard buffer.readableBytes >= 10 else { return }
                let b = buffer.getBytes(at: start + 4, length: 4)!
                targetHost = "\(b[0]).\(b[1]).\(b[2]).\(b[3])"
                portOffset = start + 8
            case 0x03: // Domain name
                guard buffer.readableBytes >= 5,
                      let domLen = buffer.getInteger(at: start + 4, as: UInt8.self) else { return }
                guard buffer.readableBytes >= 7 + Int(domLen) else { return }
                targetHost = buffer.getString(at: start + 5, length: Int(domLen)) ?? ""
                portOffset = start + 5 + Int(domLen)
            case 0x04: // IPv6
                guard buffer.readableBytes >= 22 else { return }
                let b = buffer.getBytes(at: start + 4, length: 16)!
                var groups: [String] = []
                for i in stride(from: 0, to: 16, by: 2) {
                    groups.append(String(format: "%02x%02x", b[i], b[i + 1]))
                }
                targetHost = groups.joined(separator: ":")
                portOffset = start + 20
            default:
                context.close(promise: nil)
                return
            }

            guard let targetPort = buffer.getInteger(at: portOffset, as: UInt16.self) else { return }
            let consumed = (portOffset + 2) - start
            buffer.moveReaderIndex(forwardBy: consumed)

            state = .connecting
            let localChannel = context.channel
            let originator = localChannel.remoteAddress ?? (try! SocketAddress(ipAddress: "127.0.0.1", port: 0))
            let direct = SSHChannelType.DirectTCPIP(
                targetHost: targetHost,
                targetPort: Int(targetPort),
                originatorAddress: originator
            )

            Task { [weak self] in
                do {
                    let sshChannel = try await self?.sshClient.createDirectTCPIPChannel(using: direct) { ch in
                        ch.pipeline.addHandler(ChannelRelayHandler(target: localChannel))
                    }
                    guard let sshChannel else {
                        localChannel.close(promise: nil)
                        return
                    }
                    localChannel.eventLoop.execute {
                        self?.state = .relaying(sshChannel)
                        var okReply = localChannel.allocator.buffer(capacity: 10)
                        okReply.writeBytes([0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                        localChannel.writeAndFlush(okReply, promise: nil)
                        if let remaining = self?.buffer, remaining.readableBytes > 0 {
                            sshChannel.writeAndFlush(remaining, promise: nil)
                            self?.buffer.clear()
                        }
                    }
                } catch {
                    localChannel.eventLoop.execute {
                        var errReply = localChannel.allocator.buffer(capacity: 10)
                        errReply.writeBytes([0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                        localChannel.writeAndFlush(errReply).whenComplete { _ in
                            localChannel.close(promise: nil)
                        }
                    }
                }
            }

        case .connecting, .relaying:
            break
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if case .relaying(let sshChannel) = state {
            sshChannel.close(promise: nil)
        }
    }
}
