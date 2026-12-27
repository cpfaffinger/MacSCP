import Foundation

public enum TunnelRuntimeState: Equatable, Sendable {
    case stopped
    case running
    case failed(String)
}

/// Manages Local (-L), Remote (-R), and Dynamic SOCKS5 (-D) SSH port forwarding tunnels
/// dynamically on an active `OpenSSHControlMaster` using native OpenSSH `-O forward` / `-O cancel`.
public final class TunnelManager: @unchecked Sendable {
    private let controlMaster: OpenSSHControlMaster
    private let lock = NSLock()
    private var activeConfigs: [UUID: TunnelConfig] = [:]
    private var states: [UUID: TunnelRuntimeState] = [:]

    public var onStateChanged: (@Sendable (UUID, TunnelRuntimeState) -> Void)?

    public init(controlMaster: OpenSSHControlMaster) {
        self.controlMaster = controlMaster
    }

    public func state(for id: UUID) -> TunnelRuntimeState {
        lock.withLock { states[id] ?? .stopped }
    }

    public func start(tunnel: TunnelConfig) async throws {
        do {
            try await controlMaster.controlTunnel(add: true, tunnel: tunnel)
            lock.withLock { activeConfigs[tunnel.id] = tunnel }
            setState(.running, for: tunnel.id)
        } catch {
            let msg = SSHErrorFormatter.shortDescription(error)
            setState(.failed(msg), for: tunnel.id)
            throw error
        }
    }

    public func stop(tunnelID: UUID) async {
        let cfg = lock.withLock { activeConfigs.removeValue(forKey: tunnelID) }
        if let cfg {
            try? await controlMaster.controlTunnel(add: false, tunnel: cfg)
        }
        setState(.stopped, for: tunnelID)
    }

    public func stopAll() async {
        let ids = lock.withLock { Array(activeConfigs.keys) }
        for id in ids {
            await stop(tunnelID: id)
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
