import Foundation

public enum TunnelType: String, CaseIterable, Codable, Identifiable, Sendable {
    case local = "L"
    case remote = "R"
    case dynamicSOCKS5 = "D"

    public var id: String { rawValue }

    public var localizationKey: L10nKey {
        switch self {
        case .local: return .tunnelLocal
        case .remote: return .tunnelRemote
        case .dynamicSOCKS5: return .tunnelDynamicSOCKS
        }
    }
}

public struct TunnelConfig: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var type: TunnelType
    public var bindAddress: String
    public var sourcePort: Int
    public var destinationHost: String
    public var destinationPort: Int
    public var autoStart: Bool

    public init(
        id: UUID = UUID(),
        name: String = "",
        type: TunnelType = .local,
        bindAddress: String = "127.0.0.1",
        sourcePort: Int = 8080,
        destinationHost: String = "127.0.0.1",
        destinationPort: Int = 80,
        autoStart: Bool = true
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.bindAddress = bindAddress
        self.sourcePort = sourcePort
        self.destinationHost = destinationHost
        self.destinationPort = destinationPort
        self.autoStart = autoStart
    }

    public var summary: String {
        switch type {
        case .local:
            return "L \(bindAddress):\(sourcePort) → \(destinationHost):\(destinationPort)"
        case .remote:
            return "R \(bindAddress):\(sourcePort) → \(destinationHost):\(destinationPort)"
        case .dynamicSOCKS5:
            return "D \(bindAddress):\(sourcePort) (SOCKS5)"
        }
    }
}
