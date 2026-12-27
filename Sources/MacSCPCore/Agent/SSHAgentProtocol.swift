import Foundation
import CryptoKit

public enum SSHAgentMessageType: UInt8, Sendable {
    case failure = 5
    case success = 6
    case requestIdentities = 11
    case identitiesAnswer = 12
    case signRequest = 13
    case signResponse = 14
    case addIdentity = 17
    case removeIdentity = 18
    case removeAllIdentities = 19
}

public enum SSHAgentSource: String, Sendable {
    case builtin
    case system
}

public struct SSHAgentIdentity: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { fingerprintSHA256 + ":" + source.rawValue }
    public let publicKeyBlob: Data
    public let comment: String
    public let algorithm: String
    public let fingerprintSHA256: String
    public let source: SSHAgentSource

    public init(publicKeyBlob: Data, comment: String, source: SSHAgentSource) {
        self.publicKeyBlob = publicKeyBlob
        self.comment = comment
        self.source = source
        var r = SSHWireReader(data: publicKeyBlob)
        self.algorithm = (try? r.readString()) ?? "unknown"
        let digest = Data(SHA256.hash(data: publicKeyBlob))
        self.fingerprintSHA256 = "SHA256:" + digest.base64EncodedString().replacingOccurrences(of: "=", with: "")
    }
}

public enum SSHAgentError: Error, LocalizedError {
    case socketUnavailable(String)
    case connectionFailed(String)
    case ioError(String)
    case protocolError(String)
    case agentRefused
    case keyNotFound

    public var errorDescription: String? {
        switch self {
        case .socketUnavailable(let msg): return "SSH agent socket unavailable: \(msg)"
        case .connectionFailed(let msg): return "Failed to connect to SSH agent: \(msg)"
        case .ioError(let msg): return "SSH agent I/O error: \(msg)"
        case .protocolError(let msg): return "SSH agent protocol error: \(msg)"
        case .agentRefused: return "SSH agent refused the operation."
        case .keyNotFound: return "Requested key not found in SSH agent."
        }
    }
}

/// Wire framing helpers for RFC draft-miller-ssh-agent.
public enum SSHAgentWire {
    public static func encodePacket(type: SSHAgentMessageType, payload: Data = Data()) -> Data {
        var frame = Data()
        var lengthBE = UInt32(1 + payload.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { frame.append(contentsOf: $0) }
        frame.append(type.rawValue)
        frame.append(payload)
        return frame
    }

    public static func encodeRequestIdentities() -> Data {
        encodePacket(type: .requestIdentities)
    }

    public static func encodeIdentitiesAnswer(_ identities: [SSHAgentIdentity]) -> Data {
        var w = SSHWireWriter()
        w.writeUInt32(UInt32(identities.count))
        for item in identities {
            w.writeData(item.publicKeyBlob)
            w.writeString(item.comment)
        }
        return encodePacket(type: .identitiesAnswer, payload: w.data)
    }

    public static func encodeSignRequest(publicKeyBlob: Data, data: Data, flags: UInt32 = 0) -> Data {
        var w = SSHWireWriter()
        w.writeData(publicKeyBlob)
        w.writeData(data)
        w.writeUInt32(flags)
        return encodePacket(type: .signRequest, payload: w.data)
    }

    public static func encodeSignResponse(signatureBlob: Data) -> Data {
        var w = SSHWireWriter()
        w.writeData(signatureBlob)
        return encodePacket(type: .signResponse, payload: w.data)
    }

    public static func decodeIdentitiesAnswer(payload: Data, source: SSHAgentSource) throws -> [SSHAgentIdentity] {
        var r = SSHWireReader(data: payload)
        let count = Int(try r.readUInt32())
        var result: [SSHAgentIdentity] = []
        result.reserveCapacity(count)
        for _ in 0..<count {
            let blob = try r.readData()
            let comment = try r.readString()
            result.append(SSHAgentIdentity(publicKeyBlob: blob, comment: comment, source: source))
        }
        return result
    }

    public static func decodeSignResponse(payload: Data) throws -> Data {
        var r = SSHWireReader(data: payload)
        return try r.readData()
    }
}
