import Foundation
import CryptoKit
import Security
import _CryptoExtras

public enum SSHKeyAlgorithm: String, CaseIterable, Codable, Identifiable, Sendable {
    case ed25519 = "ssh-ed25519"
    case ecdsaP256 = "ecdsa-sha2-nistp256"
    case ecdsaP384 = "ecdsa-sha2-nistp384"
    case ecdsaP521 = "ecdsa-sha2-nistp521"
    case rsa = "ssh-rsa"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .ed25519: return "Ed25519"
        case .ecdsaP256: return "ECDSA (NIST P-256)"
        case .ecdsaP384: return "ECDSA (NIST P-384)"
        case .ecdsaP521: return "ECDSA (NIST P-521)"
        case .rsa: return "RSA"
        }
    }

    public var curveName: String? {
        switch self {
        case .ecdsaP256: return "nistp256"
        case .ecdsaP384: return "nistp384"
        case .ecdsaP521: return "nistp521"
        default: return nil
        }
    }
}

public struct RSAPrivateComponents: Equatable, Sendable {
    public let n: Data      // modulus
    public let e: Data      // public exponent
    public let d: Data      // private exponent
    public let p: Data      // prime1
    public let q: Data      // prime2
    public let dp: Data     // d mod (p - 1)
    public let dq: Data     // d mod (q - 1)
    public let iqmp: Data   // q^-1 mod p (note: PuTTY stores p^-1 mod q, converted in PPKCodec!)

    public init(n: Data, e: Data, d: Data, p: Data, q: Data, dp: Data, dq: Data, iqmp: Data) {
        self.n = n
        self.e = e
        self.d = d
        self.p = p
        self.q = q
        self.dp = dp
        self.dq = dq
        self.iqmp = iqmp
    }

    public var bitSize: Int {
        var bytes = [UInt8](n)
        while bytes.first == 0 && bytes.count > 1 { bytes.removeFirst() }
        guard let first = bytes.first else { return 0 }
        let leadingZeros = first.leadingZeroBitCount
        return bytes.count * 8 - leadingZeros
    }
}

public enum SSHKeyMaterial: Equatable, Sendable {
    case ed25519(seed: Data, publicKey: Data)
    case ecdsaP256(privateScalar: Data, publicPointX963: Data)
    case ecdsaP384(privateScalar: Data, publicPointX963: Data)
    case ecdsaP521(privateScalar: Data, publicPointX963: Data)
    case rsa(RSAPrivateComponents)
}

public enum SSHKeyError: Error, LocalizedError {
    case unsupportedAlgorithm(String)
    case keyGenerationFailed(String)
    case invalidKeyData(String)
    case signingFailed(String)
    case passphraseRequired
    case wrongPassphrase

    public var errorDescription: String? {
        switch self {
        case .unsupportedAlgorithm(let alg): return "Unsupported SSH key algorithm: \(alg)"
        case .keyGenerationFailed(let msg): return "Failed to generate SSH key: \(msg)"
        case .invalidKeyData(let msg): return "Invalid SSH key data: \(msg)"
        case .signingFailed(let msg): return "SSH signature failed: \(msg)"
        case .passphraseRequired: return "Passphrase required to decrypt private key."
        case .wrongPassphrase: return "Incorrect passphrase or corrupted private key."
        }
    }
}

public struct SSHKeyPair: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let algorithm: SSHKeyAlgorithm
    public let material: SSHKeyMaterial
    public var comment: String

    public init(id: UUID = UUID(), algorithm: SSHKeyAlgorithm, material: SSHKeyMaterial, comment: String = "") {
        self.id = id
        self.algorithm = algorithm
        self.material = material
        self.comment = comment
    }

    /// Standard SSH wire-encoded public key blob (RFC 4253 / RFC 5656 / RFC 8709).
    public var publicKeyBlob: Data {
        var w = SSHWireWriter()
        w.writeString(algorithm.rawValue)
        switch material {
        case .ed25519(_, let pub):
            w.writeData(pub)
        case .ecdsaP256(_, let x963):
            w.writeString("nistp256")
            w.writeData(x963)
        case .ecdsaP384(_, let x963):
            w.writeString("nistp384")
            w.writeData(x963)
        case .ecdsaP521(_, let x963):
            w.writeString("nistp521")
            w.writeData(x963)
        case .rsa(let comps):
            w.writeMPInt(comps.e)
            w.writeMPInt(comps.n)
        }
        return w.data
    }

    /// OpenSSH `authorized_keys` line: `<alg> <base64> <comment>`
    public var authorizedKeysLine: String {
        let b64 = publicKeyBlob.base64EncodedString()
        if comment.isEmpty {
            return "\(algorithm.rawValue) \(b64)"
        }
        return "\(algorithm.rawValue) \(b64) \(comment)"
    }

    /// SHA-256 fingerprint in OpenSSH format (`SHA256:<base64 without padding>`).
    public var fingerprintSHA256: String {
        let digest = Data(SHA256.hash(data: publicKeyBlob))
        let b64 = digest.base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:\(b64)"
    }

    /// Legacy MD5 fingerprint (`xx:xx:...`).
    public var fingerprintMD5: String {
        let digest = Insecure.MD5.hash(data: publicKeyBlob)
        return digest.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    public var bitSize: Int {
        switch material {
        case .ed25519: return 256
        case .ecdsaP256: return 256
        case .ecdsaP384: return 384
        case .ecdsaP521: return 521
        case .rsa(let c): return c.bitSize
        }
    }

    // MARK: - Key Generation (PuTTYgen)

    public static func generate(
        algorithm: SSHKeyAlgorithm,
        rsaBits: Int = 4096,
        comment: String = "scp-for-mac-key"
    ) throws -> SSHKeyPair {
        switch algorithm {
        case .ed25519:
            let key = Curve25519.Signing.PrivateKey()
            return SSHKeyPair(
                algorithm: .ed25519,
                material: .ed25519(seed: key.rawRepresentation, publicKey: key.publicKey.rawRepresentation),
                comment: comment
            )
        case .ecdsaP256:
            let key = P256.Signing.PrivateKey()
            return SSHKeyPair(
                algorithm: .ecdsaP256,
                material: .ecdsaP256(privateScalar: key.rawRepresentation, publicPointX963: key.publicKey.x963Representation),
                comment: comment
            )
        case .ecdsaP384:
            let key = P384.Signing.PrivateKey()
            return SSHKeyPair(
                algorithm: .ecdsaP384,
                material: .ecdsaP384(privateScalar: key.rawRepresentation, publicPointX963: key.publicKey.x963Representation),
                comment: comment
            )
        case .ecdsaP521:
            let key = P521.Signing.PrivateKey()
            return SSHKeyPair(
                algorithm: .ecdsaP521,
                material: .ecdsaP521(privateScalar: key.rawRepresentation, publicPointX963: key.publicKey.x963Representation),
                comment: comment
            )
        case .rsa:
            let bits = max(2048, min(4096, rsaBits))
            let rsaKey = try _RSA.Signing.PrivateKey(keySize: .init(bitCount: bits))
            let comps = try ASN1PKCS1.parseRSAPrivateKeyDER(rsaKey.derRepresentation)
            return SSHKeyPair(algorithm: .rsa, material: .rsa(comps), comment: comment)
        }
    }

    // MARK: - SSH Wire Signing (for SSH Agent & Auth)

    /// Produces an SSH wire-format signature blob (`string sig_alg || string sig_bytes`).
    /// `flags` follows SSH agent flags: bit 2 = rsa-sha2-256, bit 4 = rsa-sha2-512.
    public func signSSH(data: Data, agentFlags: UInt32 = 0) throws -> Data {
        switch material {
        case .ed25519(let seed, _):
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            let sig = try key.signature(for: data)
            var w = SSHWireWriter()
            w.writeString("ssh-ed25519")
            w.writeData(sig)
            return w.data

        case .ecdsaP256(let scalar, _):
            let key = try P256.Signing.PrivateKey(rawRepresentation: scalar)
            let rawSig = try key.signature(for: data).rawRepresentation
            return encodeECDSASignature(algorithm: "ecdsa-sha2-nistp256", rawRS: rawSig, componentSize: 32)

        case .ecdsaP384(let scalar, _):
            let key = try P384.Signing.PrivateKey(rawRepresentation: scalar)
            let rawSig = try key.signature(for: data).rawRepresentation
            return encodeECDSASignature(algorithm: "ecdsa-sha2-nistp384", rawRS: rawSig, componentSize: 48)

        case .ecdsaP521(let scalar, _):
            let key = try P521.Signing.PrivateKey(rawRepresentation: scalar)
            let rawSig = try key.signature(for: data).rawRepresentation
            return encodeECDSASignature(algorithm: "ecdsa-sha2-nistp521", rawRS: rawSig, componentSize: 66)

        case .rsa(let comps):
            let der = ASN1PKCS1.encodeRSAPrivateKeyDER(comps)
            let rsaKey = try _RSA.Signing.PrivateKey(derRepresentation: der)

            let sigBytes: Data
            let sshAlgName: String
            if (agentFlags & 0x04) != 0 {
                let digest = SHA512.hash(data: data)
                sigBytes = try rsaKey.signature(for: digest, padding: .insecurePKCS1v1_5).rawRepresentation
                sshAlgName = "rsa-sha2-512"
            } else if (agentFlags & 0x02) != 0 {
                let digest = SHA256.hash(data: data)
                sigBytes = try rsaKey.signature(for: digest, padding: .insecurePKCS1v1_5).rawRepresentation
                sshAlgName = "rsa-sha2-256"
            } else {
                let digest = Insecure.SHA1.hash(data: data)
                sigBytes = try rsaKey.signature(for: digest, padding: .insecurePKCS1v1_5).rawRepresentation
                sshAlgName = "ssh-rsa"
            }

            var w = SSHWireWriter()
            w.writeString(sshAlgName)
            w.writeData(sigBytes)
            return w.data
        }
    }

    private func encodeECDSASignature(algorithm: String, rawRS: Data, componentSize: Int) -> Data {
        let r = rawRS.prefix(componentSize)
        let s = rawRS.suffix(componentSize)
        var inner = SSHWireWriter()
        inner.writeMPInt(r)
        inner.writeMPInt(s)
        var outer = SSHWireWriter()
        outer.writeString(algorithm)
        outer.writeData(inner.data)
        return outer.data
    }

    /// Exports PKCS#1 DER for RSA keys (also used to bridge with PEM / Citadel).
    public func exportRSAPKCS1DER() throws -> Data {
        guard case .rsa(let comps) = material else {
            throw SSHKeyError.unsupportedAlgorithm(algorithm.rawValue)
        }
        return ASN1PKCS1.encodeRSAPrivateKeyDER(comps)
    }
}

// MARK: - Minimal ASN.1 DER Codec for PKCS#1 RSA Private Keys

public enum ASN1PKCS1 {
    public static func encodeRSAPrivateKeyDER(_ c: RSAPrivateComponents) -> Data {
        var body = Data()
        body.append(encodeInteger(Data([0x00]))) // version = 0
        body.append(encodeInteger(c.n))
        body.append(encodeInteger(c.e))
        body.append(encodeInteger(c.d))
        body.append(encodeInteger(c.p))
        body.append(encodeInteger(c.q))
        body.append(encodeInteger(c.dp))
        body.append(encodeInteger(c.dq))
        body.append(encodeInteger(c.iqmp))
        return encodeSequence(body)
    }

    public static func parseRSAPrivateKeyDER(_ der: Data) throws -> RSAPrivateComponents {
        let bytes = [UInt8](der)
        var idx = 0
        guard idx < bytes.count, bytes[idx] == 0x30 else {
            throw SSHKeyError.invalidKeyData("Expected ASN.1 SEQUENCE for PKCS#1 RSA key")
        }
        idx += 1
        _ = try readLength(bytes, &idx)
        _ = try readInteger(bytes, &idx) // version
        let n = try readInteger(bytes, &idx)
        let e = try readInteger(bytes, &idx)
        let d = try readInteger(bytes, &idx)
        let p = try readInteger(bytes, &idx)
        let q = try readInteger(bytes, &idx)
        let dp = try readInteger(bytes, &idx)
        let dq = try readInteger(bytes, &idx)
        let iqmp = try readInteger(bytes, &idx)
        return RSAPrivateComponents(n: n, e: e, d: d, p: p, q: q, dp: dp, dq: dq, iqmp: iqmp)
    }

    private static func encodeSequence(_ body: Data) -> Data {
        var out = Data([0x30])
        out.append(encodeLength(body.count))
        out.append(body)
        return out
    }

    private static func encodeInteger(_ unsignedBigEndian: Data) -> Data {
        var bytes = [UInt8](unsignedBigEndian)
        while bytes.count > 1 && bytes.first == 0 {
            bytes.removeFirst()
        }
        if bytes.isEmpty { bytes = [0x00] }
        if (bytes[0] & 0x80) != 0 {
            bytes.insert(0x00, at: 0)
        }
        var out = Data([0x02])
        out.append(encodeLength(bytes.count))
        out.append(contentsOf: bytes)
        return out
    }

    private static func encodeLength(_ len: Int) -> Data {
        if len < 0x80 {
            return Data([UInt8(len)])
        }
        var tmp = len
        var lenBytes: [UInt8] = []
        while tmp > 0 {
            lenBytes.insert(UInt8(tmp & 0xff), at: 0)
            tmp >>= 8
        }
        var out = Data([UInt8(0x80 | lenBytes.count)])
        out.append(contentsOf: lenBytes)
        return out
    }

    private static func readLength(_ bytes: [UInt8], _ idx: inout Int) throws -> Int {
        guard idx < bytes.count else { throw SSHKeyError.invalidKeyData("Truncated ASN.1 length") }
        let first = bytes[idx]
        idx += 1
        if (first & 0x80) == 0 {
            return Int(first)
        }
        let count = Int(first & 0x7f)
        guard count > 0, count <= 4, idx + count <= bytes.count else {
            throw SSHKeyError.invalidKeyData("Invalid ASN.1 length encoding")
        }
        var len = 0
        for _ in 0..<count {
            len = (len << 8) | Int(bytes[idx])
            idx += 1
        }
        return len
    }

    private static func readInteger(_ bytes: [UInt8], _ idx: inout Int) throws -> Data {
        guard idx < bytes.count, bytes[idx] == 0x02 else {
            throw SSHKeyError.invalidKeyData("Expected ASN.1 INTEGER")
        }
        idx += 1
        let len = try readLength(bytes, &idx)
        guard idx + len <= bytes.count else {
            throw SSHKeyError.invalidKeyData("Truncated ASN.1 INTEGER")
        }
        var slice = Array(bytes[idx..<(idx + len)])
        idx += len
        while slice.count > 1 && slice.first == 0 {
            slice.removeFirst()
        }
        return Data(slice)
    }
}
