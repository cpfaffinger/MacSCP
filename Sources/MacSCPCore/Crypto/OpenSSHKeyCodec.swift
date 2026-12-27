import Foundation
import CryptoKit
import Security

/// OpenSSH private key (`-----BEGIN OPENSSH PRIVATE KEY-----`) and PEM RSA private key codec.
/// Supports unencrypted and `bcrypt` + `aes256-ctr` / `aes256-cbc` encrypted OpenSSH keys,
/// plus unified auto-detection loader for both PPK and OpenSSH files.
public enum OpenSSHKeyCodec {
    private static let authMagic = Data("openssh-key-v1\0".utf8)

    public static func isOpenSSHPrivateKey(text: String) -> Bool {
        text.contains("-----BEGIN OPENSSH PRIVATE KEY-----")
    }

    public static func isPKCS1RSAPEM(text: String) -> Bool {
        text.contains("-----BEGIN RSA PRIVATE KEY-----")
    }

    /// Auto-detects PPK v2/v3, OpenSSH Private Key, or PKCS#1 RSA PEM and parses into `SSHKeyPair`.
    public static func loadAnyPrivateKey(fromFileAt path: String, passphrase: String? = nil) throws -> SSHKeyPair {
        let expanded = (path as NSString).expandingTildeInPath
        let text = try String(contentsOfFile: expanded, encoding: .utf8)
        return try loadAnyPrivateKey(text: text, passphrase: passphrase)
    }

    public static func loadAnyPrivateKey(text: String, passphrase: String? = nil) throws -> SSHKeyPair {
        if PPKCodec.isPPK(text: text) {
            return try PPKCodec.parse(text: text, passphrase: passphrase)
        }
        if isOpenSSHPrivateKey(text: text) {
            return try parseOpenSSH(text: text, passphrase: passphrase)
        }
        if isPKCS1RSAPEM(text: text) {
            return try parsePKCS1RSAPEM(text: text)
        }
        throw SSHKeyError.invalidKeyData("Unrecognized private key format (expected .ppk, OpenSSH, or PEM RSA).")
    }

    public static func isEncryptedKey(text: String) -> Bool {
        if PPKCodec.isPPK(text: text) {
            return PPKCodec.isEncrypted(text: text)
        }
        if isOpenSSHPrivateKey(text: text) {
            guard let body = extractPEMBody(text, begin: "-----BEGIN OPENSSH PRIVATE KEY-----", end: "-----END OPENSSH PRIVATE KEY-----"),
                  let data = Data(base64Encoded: body),
                  data.starts(with: authMagic) else {
                return false
            }
            var r = SSHWireReader(data: data.dropFirst(authMagic.count))
            if let cipher = try? r.readString() {
                return cipher != "none"
            }
        }
        return text.contains("ENCRYPTED")
    }

    // MARK: - OpenSSH Parsing

    public static func parseOpenSSH(text: String, passphrase: String? = nil) throws -> SSHKeyPair {
        guard let body = extractPEMBody(
            text,
            begin: "-----BEGIN OPENSSH PRIVATE KEY-----",
            end: "-----END OPENSSH PRIVATE KEY-----"
        ), let raw = Data(base64Encoded: body) else {
            throw SSHKeyError.invalidKeyData("Invalid OpenSSH PEM armor")
        }

        guard raw.starts(with: authMagic) else {
            throw SSHKeyError.invalidKeyData("Invalid OpenSSH magic header")
        }

        var r = SSHWireReader(data: Data(raw.dropFirst(authMagic.count)))
        let cipherName = try r.readString()
        let kdfName = try r.readString()
        let kdfOptions = try r.readData()
        let numKeys = try r.readUInt32()
        guard numKeys >= 1 else {
            throw SSHKeyError.invalidKeyData("OpenSSH file contains zero keys")
        }
        _ = try r.readData() // public key blob
        let encryptedPrivate = try r.readData()

        let decryptedPrivate: Data
        if cipherName == "none" {
            decryptedPrivate = encryptedPrivate
        } else {
            guard let passphrase else {
                throw SSHKeyError.passphraseRequired
            }
            guard kdfName == "bcrypt" else {
                throw SSHKeyError.invalidKeyData("Unsupported OpenSSH KDF: \(kdfName)")
            }
            var kdfR = SSHWireReader(data: kdfOptions)
            let salt = try kdfR.readData()
            let rounds = Int(try kdfR.readUInt32())

            let keyLen: Int
            let ivLen: Int = 16
            switch cipherName {
            case "aes256-ctr", "aes256-cbc":
                keyLen = 32
            case "aes128-ctr", "aes128-cbc":
                keyLen = 16
            case "aes192-ctr", "aes192-cbc":
                keyLen = 24
            default:
                throw SSHKeyError.invalidKeyData("Unsupported OpenSSH cipher: \(cipherName)")
            }

            let derived = BcryptPBKDF.deriveKey(
                password: Data(passphrase.utf8),
                salt: salt,
                rounds: rounds,
                keyLength: keyLen + ivLen
            )
            let key = derived.subdata(in: 0..<keyLen)
            let iv = derived.subdata(in: keyLen..<(keyLen + ivLen))

            if cipherName.hasSuffix("-ctr") {
                decryptedPrivate = try AESCipher.cryptCTR(data: encryptedPrivate, key: key, iv: iv)
            } else {
                decryptedPrivate = try AESCipher.cryptCBC(data: encryptedPrivate, key: key, iv: iv, encrypt: false)
            }
        }

        var pr = SSHWireReader(data: decryptedPrivate)
        let check1 = try pr.readUInt32()
        let check2 = try pr.readUInt32()
        guard check1 == check2 else {
            throw SSHKeyError.wrongPassphrase
        }

        let algStr = try pr.readString()
        guard let algorithm = SSHKeyAlgorithm(rawValue: algStr) else {
            throw SSHKeyError.unsupportedAlgorithm(algStr)
        }

        let material: SSHKeyMaterial
        switch algorithm {
        case .ed25519:
            let pub = try pr.readData()
            let privAndPub = try pr.readData()
            guard pub.count == 32, privAndPub.count >= 32 else {
                throw SSHKeyError.invalidKeyData("Invalid OpenSSH Ed25519 key length")
            }
            material = .ed25519(seed: Data(privAndPub.prefix(32)), publicKey: pub)

        case .ecdsaP256:
            _ = try pr.readString() // nistp256
            let pub = try pr.readData()
            let d = leftPad(try pr.readMPIntUnsigned(), to: 32)
            material = .ecdsaP256(privateScalar: d, publicPointX963: pub)

        case .ecdsaP384:
            _ = try pr.readString() // nistp384
            let pub = try pr.readData()
            let d = leftPad(try pr.readMPIntUnsigned(), to: 48)
            material = .ecdsaP384(privateScalar: d, publicPointX963: pub)

        case .ecdsaP521:
            _ = try pr.readString() // nistp521
            let pub = try pr.readData()
            let d = leftPad(try pr.readMPIntUnsigned(), to: 66)
            material = .ecdsaP521(privateScalar: d, publicPointX963: pub)

        case .rsa:
            let n = try pr.readMPIntUnsigned()
            let e = try pr.readMPIntUnsigned()
            let d = try pr.readMPIntUnsigned()
            let iqmp = try pr.readMPIntUnsigned()
            let p = try pr.readMPIntUnsigned()
            let q = try pr.readMPIntUnsigned()
            let dp = BigUnsigned.mod(d, BigUnsigned.subtractOne(p))
            let dq = BigUnsigned.mod(d, BigUnsigned.subtractOne(q))
            material = .rsa(RSAPrivateComponents(n: n, e: e, d: d, p: p, q: q, dp: dp, dq: dq, iqmp: iqmp))
        }

        let comment = try pr.readString()
        return SSHKeyPair(algorithm: algorithm, material: material, comment: comment)
    }

    // MARK: - OpenSSH Serialization

    public static func serializeOpenSSH(
        keyPair: SSHKeyPair,
        passphrase: String? = nil,
        bcryptRounds: Int = 16
    ) throws -> String {
        let isEncrypted = !(passphrase ?? "").isEmpty
        let cipherName = isEncrypted ? "aes256-ctr" : "none"
        let kdfName = isEncrypted ? "bcrypt" : "none"
        let blockSize = isEncrypted ? 16 : 8

        var checkBytes = [UInt8](repeating: 0, count: 4)
        _ = SecRandomCopyBytes(kSecRandomDefault, 4, &checkBytes)
        let checkInt = (UInt32(checkBytes[0]) << 24) | (UInt32(checkBytes[1]) << 16) | (UInt32(checkBytes[2]) << 8) | UInt32(checkBytes[3])

        var priv = SSHWireWriter()
        priv.writeUInt32(checkInt)
        priv.writeUInt32(checkInt)
        priv.writeString(keyPair.algorithm.rawValue)

        switch keyPair.material {
        case .ed25519(let seed, let pub):
            priv.writeData(pub)
            var combined = Data()
            combined.append(seed)
            combined.append(pub)
            priv.writeData(combined)
        case .ecdsaP256(let d, let pub):
            priv.writeString("nistp256")
            priv.writeData(pub)
            priv.writeMPInt(d)
        case .ecdsaP384(let d, let pub):
            priv.writeString("nistp384")
            priv.writeData(pub)
            priv.writeMPInt(d)
        case .ecdsaP521(let d, let pub):
            priv.writeString("nistp521")
            priv.writeData(pub)
            priv.writeMPInt(d)
        case .rsa(let c):
            priv.writeMPInt(c.n)
            priv.writeMPInt(c.e)
            priv.writeMPInt(c.d)
            priv.writeMPInt(c.iqmp)
            priv.writeMPInt(c.p)
            priv.writeMPInt(c.q)
        }

        priv.writeString(keyPair.comment)

        // OpenSSH deterministic padding: 1, 2, 3, ... up to blockSize boundary
        var padByte: UInt8 = 1
        while priv.data.count % blockSize != 0 {
            priv.writeByte(padByte)
            padByte &+= 1
        }

        var kdfOptionsData = Data()
        let finalPrivateBytes: Data

        if isEncrypted, let passphrase {
            var saltBytes = [UInt8](repeating: 0, count: 16)
            _ = SecRandomCopyBytes(kSecRandomDefault, 16, &saltBytes)
            let salt = Data(saltBytes)

            var kdfW = SSHWireWriter()
            kdfW.writeData(salt)
            kdfW.writeUInt32(UInt32(bcryptRounds))
            kdfOptionsData = kdfW.data

            let derived = BcryptPBKDF.deriveKey(
                password: Data(passphrase.utf8),
                salt: salt,
                rounds: bcryptRounds,
                keyLength: 32 + 16
            )
            let key = derived.subdata(in: 0..<32)
            let iv = derived.subdata(in: 32..<48)
            finalPrivateBytes = try AESCipher.cryptCTR(data: priv.data, key: key, iv: iv)
        } else {
            finalPrivateBytes = priv.data
        }

        var outer = SSHWireWriter()
        outer.writeRaw(authMagic)
        outer.writeString(cipherName)
        outer.writeString(kdfName)
        outer.writeData(kdfOptionsData)
        outer.writeUInt32(1)
        outer.writeData(keyPair.publicKeyBlob)
        outer.writeData(finalPrivateBytes)

        let b64 = outer.data.base64EncodedString()
        var lines = ["-----BEGIN OPENSSH PRIVATE KEY-----"]
        var start = b64.startIndex
        while start < b64.endIndex {
            let end = b64.index(start, offsetBy: 70, limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append(String(b64[start..<end]))
            start = end
        }
        lines.append("-----END OPENSSH PRIVATE KEY-----")
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - PKCS#1 RSA PEM

    public static func parsePKCS1RSAPEM(text: String) throws -> SSHKeyPair {
        guard let body = extractPEMBody(
            text,
            begin: "-----BEGIN RSA PRIVATE KEY-----",
            end: "-----END RSA PRIVATE KEY-----"
        ), let der = Data(base64Encoded: body) else {
            throw SSHKeyError.invalidKeyData("Invalid PKCS#1 RSA PEM")
        }
        let comps = try ASN1PKCS1.parseRSAPrivateKeyDER(der)
        return SSHKeyPair(algorithm: .rsa, material: .rsa(comps), comment: "imported-rsa")
    }

    private static func extractPEMBody(_ text: String, begin: String, end: String) -> String? {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard let startRange = normalized.range(of: begin),
              let endRange = normalized.range(of: end, range: startRange.upperBound..<normalized.endIndex) else {
            return nil
        }
        let middle = normalized[startRange.upperBound..<endRange.lowerBound]
        return middle
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.contains(":") && !$0.isEmpty }
            .joined()
    }

    private static func leftPad(_ data: Data, to length: Int) -> Data {
        if data.count >= length { return data.suffix(length) }
        return Data(repeating: 0, count: length - data.count) + data
    }
}
