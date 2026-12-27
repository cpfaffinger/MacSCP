import Foundation
import CryptoKit
import NIO
import NIOSSH
import Citadel
import Crypto

/// Raw SSH public key wrapper for agent-backed and custom-signed authentication.
public final class MacSCPRawPublicKey: NIOSSHPublicKeyProtocol, @unchecked Sendable {
    public static var publicKeyPrefix: String { "ssh-ed25519" }
    public static var keyExchangeAlgorithms: [String] { [] }

    public let algorithm: String
    public let bodyWithoutAlgorithm: Data
    public var rawRepresentation: Data { bodyWithoutAlgorithm }

    public init(fullSSHBlob: Data) throws {
        var r = SSHWireReader(data: fullSSHBlob)
        self.algorithm = try r.readString()
        self.bodyWithoutAlgorithm = r.readRemaining()
    }

    public func isValidSignature<D>(_ signature: NIOSSHSignatureProtocol, for data: D) -> Bool where D: DataProtocol {
        true
    }

    public func write(to buffer: inout ByteBuffer) -> Int {
        buffer.writeBytes(bodyWithoutAlgorithm)
    }

    public static func read(from buffer: inout ByteBuffer) throws -> MacSCPRawPublicKey {
        throw SSHKeyError.unsupportedAlgorithm("read not supported on raw wrapper")
    }
}

/// Raw SSH signature wrapper returned by `SSHKeyPair` or `MacSCPKeyAgent`.
public struct MacSCPRawSignature: NIOSSHSignatureProtocol {
    public static var signaturePrefix: String { "ssh-rsa" }
    public let rawSignatureBody: Data
    public var rawRepresentation: Data { rawSignatureBody }

    public init(rawSignatureBody: Data) {
        self.rawSignatureBody = rawSignatureBody
    }

    public func write(to buffer: inout ByteBuffer) -> Int {
        buffer.writeInteger(UInt32(rawSignatureBody.count)) + buffer.writeBytes(rawSignatureBody)
    }

    public static func read(from buffer: inout ByteBuffer) throws -> MacSCPRawSignature {
        guard let len = buffer.readInteger(as: UInt32.self),
              let bytes = buffer.readBytes(length: Int(len)) else {
            throw SSHKeyError.invalidKeyData("Truncated signature")
        }
        return MacSCPRawSignature(rawSignatureBody: Data(bytes))
    }
}

/// Raw SSH RSA public key wrapper with proper `ssh-rsa` prefix.
public final class MacSCPRSAPublicKey: NIOSSHPublicKeyProtocol, @unchecked Sendable {
    public static var publicKeyPrefix: String { "ssh-rsa" }
    public static var keyExchangeAlgorithms: [String] { [] }

    public let algorithm: String
    public let bodyWithoutAlgorithm: Data
    public var rawRepresentation: Data { bodyWithoutAlgorithm }

    public init(fullSSHBlob: Data) throws {
        var r = SSHWireReader(data: fullSSHBlob)
        self.algorithm = try r.readString()
        self.bodyWithoutAlgorithm = r.readRemaining()
    }

    public func isValidSignature<D>(_ signature: NIOSSHSignatureProtocol, for data: D) -> Bool where D: DataProtocol {
        true
    }

    public func write(to buffer: inout ByteBuffer) -> Int {
        buffer.writeBytes(bodyWithoutAlgorithm)
    }

    public static func read(from buffer: inout ByteBuffer) throws -> MacSCPRSAPublicKey {
        throw SSHKeyError.unsupportedAlgorithm("read not supported on raw RSA wrapper")
    }
}

/// Custom RSA private key conforming to `NIOSSHPrivateKeyProtocol`.
public final class MacSCPRSAPrivateKey: NIOSSHPrivateKeyProtocol, @unchecked Sendable {
    public static var keyPrefix: String { "ssh-rsa" }

    private let keyPair: SSHKeyPair
    private let _publicKey: MacSCPRSAPublicKey

    public var publicKey: NIOSSHPublicKeyProtocol { _publicKey }

    public init(keyPair: SSHKeyPair) throws {
        guard keyPair.algorithm == .rsa else {
            throw SSHKeyError.unsupportedAlgorithm(keyPair.algorithm.rawValue)
        }
        self.keyPair = keyPair
        self._publicKey = try MacSCPRSAPublicKey(fullSSHBlob: keyPair.publicKeyBlob)
    }

    public func signature<D>(for data: D) throws -> NIOSSHSignatureProtocol where D: DataProtocol {
        let sigBlob = try keyPair.signSSH(data: Data(data), agentFlags: 0)
        var r = SSHWireReader(data: sigBlob)
        _ = try r.readString() // algorithm name
        let sigBytes = try r.readData()
        return MacSCPRawSignature(rawSignatureBody: sigBytes)
    }
}

/// Agent-backed Ed25519 private key that delegates signing to `MacSCPKeyAgent` or macOS `ssh-agent`.
public final class AgentBackedPrivateKey: NIOSSHPrivateKeyProtocol, @unchecked Sendable {
    public static var keyPrefix: String { "ssh-ed25519" }

    private let identity: SSHAgentIdentity
    private let agent: MacSCPKeyAgent
    private let _publicKey: MacSCPRawPublicKey

    public var publicKey: NIOSSHPublicKeyProtocol { _publicKey }

    public init(identity: SSHAgentIdentity, agent: MacSCPKeyAgent = .shared) throws {
        self.identity = identity
        self.agent = agent
        self._publicKey = try MacSCPRawPublicKey(fullSSHBlob: identity.publicKeyBlob)
    }

    public func signature<D>(for data: D) throws -> NIOSSHSignatureProtocol where D: DataProtocol {
        let sigBlob = try agent.sign(publicKeyBlob: identity.publicKeyBlob, data: Data(data), flags: 0)
        var r = SSHWireReader(data: sigBlob)
        _ = try r.readString()
        let sigBytes = try r.readData()
        return MacSCPRawSignature(rawSignatureBody: sigBytes)
    }
}

/// Multi-offer authentication delegate supporting Password, PPK/OpenSSH Private Key, and Built-in + macOS SSH Agent.
public final class MacSCPAuthDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private let username: String
    private var offers: [NIOSSHUserAuthenticationOffer.Offer]

    public init(username: String, offers: [NIOSSHUserAuthenticationOffer.Offer]) {
        self.username = username
        self.offers = offers
    }

    public func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        while !offers.isEmpty {
            let next = offers.removeFirst()
            switch next {
            case .password:
                if availableMethods.contains(.password) {
                    nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(username: username, serviceName: "", offer: next))
                    return
                }
            case .privateKey:
                if availableMethods.contains(.publicKey) {
                    nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(username: username, serviceName: "", offer: next))
                    return
                }
            default:
                nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(username: username, serviceName: "", offer: next))
                return
            }
        }
        nextChallengePromise.succeed(nil)
    }

    /// Builds a `Citadel.SSHAuthenticationMethod` from a `SessionProfile` + credentials.
    public static func buildAuthMethod(
        profile: SessionProfile,
        password: String?,
        passphrase: String?,
        agent: MacSCPKeyAgent = .shared
    ) throws -> SSHAuthenticationMethod {
        var offers: [NIOSSHUserAuthenticationOffer.Offer] = []

        switch profile.authMethod {
        case .privateKey:
            if let keyPath = profile.privateKeyPath, !keyPath.isEmpty {
                let keyPair = try OpenSSHKeyCodec.loadAnyPrivateKey(fromFileAt: keyPath, passphrase: passphrase)
                let nioKey = try convertToNIOSSHPrivateKey(keyPair)
                offers.append(.privateKey(.init(privateKey: nioKey)))
            }
            // Also try loaded agent keys as fallback
            offers.append(contentsOf: agentOffers(agent: agent))
            if let pwd = password, !pwd.isEmpty {
                offers.append(.password(.init(password: pwd)))
            }

        case .sshAgent:
            offers.append(contentsOf: agentOffers(agent: agent))
            if let keyPath = profile.privateKeyPath, !keyPath.isEmpty,
               let keyPair = try? OpenSSHKeyCodec.loadAnyPrivateKey(fromFileAt: keyPath, passphrase: passphrase),
               let nioKey = try? convertToNIOSSHPrivateKey(keyPair) {
                offers.append(.privateKey(.init(privateKey: nioKey)))
            }
            if let pwd = password, !pwd.isEmpty {
                offers.append(.password(.init(password: pwd)))
            }

        case .password, .keyboardInteractive:
            if let pwd = password {
                offers.append(.password(.init(password: pwd)))
            }
        }

        let delegate = MacSCPAuthDelegate(username: profile.username, offers: offers)
        return .custom(delegate)
    }

    public static func convertToNIOSSHPrivateKey(_ keyPair: SSHKeyPair) throws -> NIOSSHPrivateKey {
        switch keyPair.material {
        case .ed25519(let seed, _):
            let key = try Crypto.Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            return NIOSSHPrivateKey(ed25519Key: key)
        case .ecdsaP256(let scalar, _):
            let key = try Crypto.P256.Signing.PrivateKey(rawRepresentation: scalar)
            return NIOSSHPrivateKey(p256Key: key)
        case .ecdsaP384(let scalar, _):
            let key = try Crypto.P384.Signing.PrivateKey(rawRepresentation: scalar)
            return NIOSSHPrivateKey(p384Key: key)
        case .ecdsaP521(let scalar, _):
            let key = try Crypto.P521.Signing.PrivateKey(rawRepresentation: scalar)
            return NIOSSHPrivateKey(p521Key: key)
        case .rsa:
            let customRSA = try MacSCPRSAPrivateKey(keyPair: keyPair)
            return NIOSSHPrivateKey(custom: customRSA)
        }
    }

    private static func agentOffers(agent: MacSCPKeyAgent) -> [NIOSSHUserAuthenticationOffer.Offer] {
        var result: [NIOSSHUserAuthenticationOffer.Offer] = []
        // Prefer built-in keys directly when available for native CryptoKit signing speed
        for key in agent.builtinKeys() {
            if let nioKey = try? convertToNIOSSHPrivateKey(key) {
                result.append(.privateKey(.init(privateKey: nioKey)))
            }
        }
        // Add system ssh-agent keys via agent signing proxy
        for sysId in agent.systemIdentities() {
            if sysId.algorithm == "ssh-ed25519",
               let agentKey = try? AgentBackedPrivateKey(identity: sysId, agent: agent) {
                result.append(.privateKey(.init(privateKey: NIOSSHPrivateKey(custom: agentKey))))
            }
        }
        return result
    }
}

public struct HostKeyRejectedError: Error, LocalizedError, Sendable {
    public let reason: String
    public init(reason: String = "Host key verification failed or was rejected by user.") {
        self.reason = reason
    }
    public var errorDescription: String? { reason }
}

public enum HostKeyPromptDecision: Sendable {
    case acceptAndSave
    case acceptOnce
    case reject
}

public struct HostKeyChallenge: Sendable {
    public let host: String
    public let port: Int
    public let algorithm: String
    public let fingerprintSHA256: String
    public let expectedFingerprintSHA256: String?
    public let isMismatch: Bool
}

/// Host key validator backed by `~/.ssh/known_hosts` with interactive trust-on-first-use prompt.
public final class MacSCPHostKeyValidator: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let host: String
    private let port: Int
    private let knownHosts: KnownHostsManager
    private let onPrompt: (@Sendable (HostKeyChallenge) async -> HostKeyPromptDecision)?

    public init(
        host: String,
        port: Int,
        knownHosts: KnownHostsManager = .shared,
        onPrompt: (@Sendable (HostKeyChallenge) async -> HostKeyPromptDecision)? = nil
    ) {
        self.host = host
        self.port = port
        self.knownHosts = knownHosts
        self.onPrompt = onPrompt
    }

    public func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let openSSHStr = String(openSSHPublicKey: hostKey)
        let parts = openSSHStr.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else {
            validationCompletePromise.fail(HostKeyRejectedError(reason: "Malformed server host key."))
            return
        }
        let algorithm = String(parts[0])
        let result = knownHosts.verify(host: host, port: port, algorithm: algorithm, publicKeyBlob: blob)

        switch result {
        case .trusted:
            validationCompletePromise.succeed(())

        case .unknownHost(let fp, let alg):
            guard let onPrompt else {
                // Default TOFU if headless
                try? knownHosts.trustAndSave(host: host, port: port, algorithm: alg, publicKeyBlob: blob)
                validationCompletePromise.succeed(())
                return
            }
            let challenge = HostKeyChallenge(
                host: host,
                port: port,
                algorithm: alg,
                fingerprintSHA256: fp,
                expectedFingerprintSHA256: nil,
                isMismatch: false
            )
            Task {
                let decision = await onPrompt(challenge)
                switch decision {
                case .acceptAndSave:
                    try? self.knownHosts.trustAndSave(host: self.host, port: self.port, algorithm: alg, publicKeyBlob: blob)
                    validationCompletePromise.succeed(())
                case .acceptOnce:
                    validationCompletePromise.succeed(())
                case .reject:
                    validationCompletePromise.fail(HostKeyRejectedError())
                }
            }

        case .hostKeyMismatch(let expected, let actual, let alg):
            guard let onPrompt else {
                validationCompletePromise.fail(HostKeyRejectedError(reason: "Host key mismatch for \(host):\(port)."))
                return
            }
            let challenge = HostKeyChallenge(
                host: host,
                port: port,
                algorithm: alg,
                fingerprintSHA256: actual,
                expectedFingerprintSHA256: expected,
                isMismatch: true
            )
            Task {
                let decision = await onPrompt(challenge)
                switch decision {
                case .acceptAndSave:
                    try? self.knownHosts.trustAndSave(host: self.host, port: self.port, algorithm: alg, publicKeyBlob: blob)
                    validationCompletePromise.succeed(())
                case .acceptOnce:
                    validationCompletePromise.succeed(())
                case .reject:
                    validationCompletePromise.fail(HostKeyRejectedError(reason: "Host key mismatch rejected by user."))
                }
            }
        }
    }
}
