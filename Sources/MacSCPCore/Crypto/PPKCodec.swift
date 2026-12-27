import Foundation
import CryptoKit

public enum PPKFormatVersion: Int, Sendable {
    case v2 = 2
    case v3 = 3
}

/// Complete PuTTY Private Key (.ppk) v2 & v3 parser and serializer.
/// Supports unencrypted and AES-256-CBC encrypted keys (SHA-1 for v2, Argon2d/i/id for v3)
/// across Ed25519, ECDSA (P-256, P-384, P-521), and RSA.
public enum PPKCodec {
    public static func isPPK(text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("PuTTY-User-Key-File-2:") || trimmed.hasPrefix("PuTTY-User-Key-File-3:")
    }

    public static func isEncrypted(text: String) -> Bool {
        for line in text.split(whereSeparator: \.isNewline) {
            let s = line.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("Encryption:") {
                let enc = s.dropFirst("Encryption:".count).trimmingCharacters(in: .whitespaces)
                return enc.lowercased() != "none"
            }
        }
        return false
    }

    public static func parse(text: String, passphrase: String? = nil) throws -> SSHKeyPair {
        let rawLines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var idx = 0
        func nextNonEmpty() -> String? {
            while idx < rawLines.count {
                let line = rawLines[idx]
                idx += 1
                if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                    return line
                }
            }
            return nil
        }

        guard let headerLine = nextNonEmpty() else {
            throw SSHKeyError.invalidKeyData("Empty PPK file")
        }

        let version: PPKFormatVersion
        let algName: String
        if headerLine.hasPrefix("PuTTY-User-Key-File-3:") {
            version = .v3
            algName = headerLine.dropFirst("PuTTY-User-Key-File-3:".count).trimmingCharacters(in: .whitespaces)
        } else if headerLine.hasPrefix("PuTTY-User-Key-File-2:") {
            version = .v2
            algName = headerLine.dropFirst("PuTTY-User-Key-File-2:".count).trimmingCharacters(in: .whitespaces)
        } else {
            throw SSHKeyError.invalidKeyData("Unrecognized PPK header: \(headerLine)")
        }

        guard let algorithm = SSHKeyAlgorithm(rawValue: algName) else {
            throw SSHKeyError.unsupportedAlgorithm(algName)
        }

        func readHeaderField(_ prefix: String) throws -> String {
            guard let line = nextNonEmpty(), line.hasPrefix(prefix) else {
                throw SSHKeyError.invalidKeyData("Expected PPK field '\(prefix)'")
            }
            return String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }

        let encryption = try readHeaderField("Encryption:")
        let comment = try readHeaderField("Comment:")
        let pubLinesCountStr = try readHeaderField("Public-Lines:")
        guard let pubLinesCount = Int(pubLinesCountStr), pubLinesCount > 0 else {
            throw SSHKeyError.invalidKeyData("Invalid Public-Lines count")
        }

        var pubB64 = ""
        for _ in 0..<pubLinesCount {
            guard idx < rawLines.count else { throw SSHKeyError.invalidKeyData("Truncated PPK public key") }
            pubB64 += rawLines[idx].trimmingCharacters(in: .whitespaces)
            idx += 1
        }
        guard let publicBlob = Data(base64Encoded: pubB64) else {
            throw SSHKeyError.invalidKeyData("Invalid base64 in PPK public blob")
        }

        // Optional PPK v3 KDF headers when encrypted
        var kdfVariant: Argon2.Variant = .argon2id
        var argonMemory: UInt32 = 8192
        var argonPasses: UInt32 = 13
        var argonParallelism: UInt32 = 1
        var argonSalt = Data()

        if version == .v3 && encryption != "none" {
            let kdfName = try readHeaderField("Key-Derivation:")
            guard let v = Argon2.Variant(ppkName: kdfName) else {
                throw SSHKeyError.invalidKeyData("Unsupported PPK v3 KDF: \(kdfName)")
            }
            kdfVariant = v
            argonMemory = UInt32(try readHeaderField("Argon2-Memory:")) ?? 0
            argonPasses = UInt32(try readHeaderField("Argon2-Passes:")) ?? 0
            argonParallelism = UInt32(try readHeaderField("Argon2-Parallelism:")) ?? 0
            let saltHex = try readHeaderField("Argon2-Salt:")
            argonSalt = try hexToData(saltHex)
        }

        let privLinesCountStr = try readHeaderField("Private-Lines:")
        guard let privLinesCount = Int(privLinesCountStr), privLinesCount > 0 else {
            throw SSHKeyError.invalidKeyData("Invalid Private-Lines count")
        }

        var privB64 = ""
        for _ in 0..<privLinesCount {
            guard idx < rawLines.count else { throw SSHKeyError.invalidKeyData("Truncated PPK private key") }
            privB64 += rawLines[idx].trimmingCharacters(in: .whitespaces)
            idx += 1
        }
        guard let encryptedPrivateBlob = Data(base64Encoded: privB64) else {
            throw SSHKeyError.invalidKeyData("Invalid base64 in PPK private blob")
        }

        let storedMacHex = try readHeaderField("Private-MAC:")
        let storedMac = try hexToData(storedMacHex)

        // Decrypt private blob and compute MAC key
        let privateBlob: Data
        let macKey: Data

        if encryption == "none" {
            privateBlob = encryptedPrivateBlob
            if version == .v3 {
                macKey = Data() // Empty key for unencrypted PPK v3
            } else {
                macKey = Data(Insecure.SHA1.hash(data: Data("putty-private-key-file-mac-key".utf8)))
            }
        } else if encryption == "aes256-cbc" {
            guard let passphrase else {
                throw SSHKeyError.passphraseRequired
            }
            let passData = Data(passphrase.utf8)

            if version == .v3 {
                let derived = try Argon2.deriveKey(
                    variant: kdfVariant,
                    password: passData,
                    salt: argonSalt,
                    memoryKiB: argonMemory,
                    passes: argonPasses,
                    parallelism: argonParallelism,
                    tagLength: 80
                )
                let cipherKey = derived.subdata(in: 0..<32)
                let cipherIV = derived.subdata(in: 32..<48)
                macKey = derived.subdata(in: 48..<80)
                privateBlob = try AESCipher.cryptCBC(data: encryptedPrivateBlob, key: cipherKey, iv: cipherIV, encrypt: false)
            } else {
                // PPK v2: key = SHA1(0x00000000 || pass) || SHA1(0x00000001 || pass) truncated to 32 bytes, IV = 16 zero bytes
                var h1In = Data([0, 0, 0, 0])
                h1In.append(passData)
                var h2In = Data([0, 0, 0, 1])
                h2In.append(passData)
                var keyBytes = Data(Insecure.SHA1.hash(data: h1In))
                keyBytes.append(contentsOf: Insecure.SHA1.hash(data: h2In))
                let cipherKey = keyBytes.prefix(32)
                let cipherIV = Data(repeating: 0, count: 16)
                privateBlob = try AESCipher.cryptCBC(data: encryptedPrivateBlob, key: cipherKey, iv: cipherIV, encrypt: false)

                var macSeed = Data("putty-private-key-file-mac-key".utf8)
                macSeed.append(passData)
                macKey = Data(Insecure.SHA1.hash(data: macSeed))
            }
        } else {
            throw SSHKeyError.invalidKeyData("Unsupported PPK encryption cipher: \(encryption)")
        }

        // Verify Private-MAC
        var macPayload = SSHWireWriter()
        macPayload.writeString(algorithm.rawValue)
        macPayload.writeString(encryption)
        macPayload.writeString(comment)
        macPayload.writeData(publicBlob)
        macPayload.writeData(privateBlob)

        let computedMac: Data
        if version == .v3 {
            let mac = HMAC<SHA256>.authenticationCode(for: macPayload.data, using: SymmetricKey(data: macKey))
            computedMac = Data(mac)
        } else {
            let mac = HMAC<Insecure.SHA1>.authenticationCode(for: macPayload.data, using: SymmetricKey(data: macKey))
            computedMac = Data(mac)
        }

        guard computedMac == storedMac else {
            throw encryption == "none" ? SSHKeyError.invalidKeyData("PPK MAC verification failed") : SSHKeyError.wrongPassphrase
        }

        // Parse algorithm-specific public + private blobs
        let material = try parseKeyMaterial(algorithm: algorithm, publicBlob: publicBlob, privateBlob: privateBlob)
        return SSHKeyPair(algorithm: algorithm, material: material, comment: comment)
    }

    public static func serialize(
        keyPair: SSHKeyPair,
        version: PPKFormatVersion = .v3,
        passphrase: String? = nil,
        argon2MemoryKiB: UInt32 = 8192,
        argon2Passes: UInt32 = 13,
        argon2Parallelism: UInt32 = 1
    ) throws -> String {
        let publicBlob = keyPair.publicKeyBlob
        var privateBlob = try serializePrivateBlob(keyPair: keyPair)

        let isEncrypted = !(passphrase ?? "").isEmpty
        let encryption = isEncrypted ? "aes256-cbc" : "none"

        let storedPrivateBlob: Data
        let macKey: Data
        var kdfHeaders: [String] = []

        if isEncrypted, let passphrase {
            // Pad private blob to 16-byte AES block boundary with random bytes (PuTTY convention)
            let rem = privateBlob.count % 16
            if rem != 0 {
                let padLen = 16 - rem
                var pad = [UInt8](repeating: 0, count: padLen)
                _ = SecRandomCopyBytes(kSecRandomDefault, padLen, &pad)
                privateBlob.append(contentsOf: pad)
            }

            let passData = Data(passphrase.utf8)
            if version == .v3 {
                var saltBytes = [UInt8](repeating: 0, count: 16)
                _ = SecRandomCopyBytes(kSecRandomDefault, 16, &saltBytes)
                let salt = Data(saltBytes)

                let derived = try Argon2.deriveKey(
                    variant: .argon2id,
                    password: passData,
                    salt: salt,
                    memoryKiB: argon2MemoryKiB,
                    passes: argon2Passes,
                    parallelism: argon2Parallelism,
                    tagLength: 80
                )
                let cipherKey = derived.subdata(in: 0..<32)
                let cipherIV = derived.subdata(in: 32..<48)
                macKey = derived.subdata(in: 48..<80)
                storedPrivateBlob = try AESCipher.cryptCBC(data: privateBlob, key: cipherKey, iv: cipherIV, encrypt: true)

                kdfHeaders = [
                    "Key-Derivation: Argon2id",
                    "Argon2-Memory: \(argon2MemoryKiB)",
                    "Argon2-Passes: \(argon2Passes)",
                    "Argon2-Parallelism: \(argon2Parallelism)",
                    "Argon2-Salt: \(dataToHex(salt))"
                ]
            } else {
                var h1In = Data([0, 0, 0, 0])
                h1In.append(passData)
                var h2In = Data([0, 0, 0, 1])
                h2In.append(passData)
                var keyBytes = Data(Insecure.SHA1.hash(data: h1In))
                keyBytes.append(contentsOf: Insecure.SHA1.hash(data: h2In))
                let cipherKey = keyBytes.prefix(32)
                let cipherIV = Data(repeating: 0, count: 16)
                storedPrivateBlob = try AESCipher.cryptCBC(data: privateBlob, key: cipherKey, iv: cipherIV, encrypt: true)

                var macSeed = Data("putty-private-key-file-mac-key".utf8)
                macSeed.append(passData)
                macKey = Data(Insecure.SHA1.hash(data: macSeed))
            }
        } else {
            storedPrivateBlob = privateBlob
            if version == .v3 {
                macKey = Data()
            } else {
                macKey = Data(Insecure.SHA1.hash(data: Data("putty-private-key-file-mac-key".utf8)))
            }
        }

        var macPayload = SSHWireWriter()
        macPayload.writeString(keyPair.algorithm.rawValue)
        macPayload.writeString(encryption)
        macPayload.writeString(keyPair.comment)
        macPayload.writeData(publicBlob)
        macPayload.writeData(privateBlob)

        let macBytes: Data
        if version == .v3 {
            macBytes = Data(HMAC<SHA256>.authenticationCode(for: macPayload.data, using: SymmetricKey(data: macKey)))
        } else {
            macBytes = Data(HMAC<Insecure.SHA1>.authenticationCode(for: macPayload.data, using: SymmetricKey(data: macKey)))
        }

        let pubLines = wrapBase64(publicBlob.base64EncodedString(), lineLength: 64)
        let privLines = wrapBase64(storedPrivateBlob.base64EncodedString(), lineLength: 64)

        var lines: [String] = [
            "PuTTY-User-Key-File-\(version.rawValue): \(keyPair.algorithm.rawValue)",
            "Encryption: \(encryption)",
            "Comment: \(keyPair.comment)",
            "Public-Lines: \(pubLines.count)"
        ]
        lines.append(contentsOf: pubLines)
        lines.append(contentsOf: kdfHeaders)
        lines.append("Private-Lines: \(privLines.count)")
        lines.append(contentsOf: privLines)
        lines.append("Private-MAC: \(dataToHex(macBytes))")

        return lines.joined(separator: "\r\n") + "\r\n"
    }

    // MARK: - Algorithm Blobs

    private static func parseKeyMaterial(
        algorithm: SSHKeyAlgorithm,
        publicBlob: Data,
        privateBlob: Data
    ) throws -> SSHKeyMaterial {
        var pubR = SSHWireReader(data: publicBlob)
        let pubAlg = try pubR.readString()
        guard pubAlg == algorithm.rawValue else {
            throw SSHKeyError.invalidKeyData("Algorithm mismatch between header (\(algorithm.rawValue)) and public blob (\(pubAlg))")
        }

        var privR = SSHWireReader(data: privateBlob)
        switch algorithm {
        case .ed25519:
            let pubBytes = try pubR.readData()
            let seedBytes = try privR.readData()
            guard pubBytes.count == 32, seedBytes.count == 32 else {
                throw SSHKeyError.invalidKeyData("Invalid Ed25519 key length in PPK")
            }
            return .ed25519(seed: seedBytes, publicKey: pubBytes)

        case .ecdsaP256:
            _ = try pubR.readString() // nistp256
            let q = try pubR.readData()
            let dRaw = try privR.readMPIntUnsigned()
            let d = leftPad(dRaw, to: 32)
            return .ecdsaP256(privateScalar: d, publicPointX963: q)

        case .ecdsaP384:
            _ = try pubR.readString() // nistp384
            let q = try pubR.readData()
            let dRaw = try privR.readMPIntUnsigned()
            let d = leftPad(dRaw, to: 48)
            return .ecdsaP384(privateScalar: d, publicPointX963: q)

        case .ecdsaP521:
            _ = try pubR.readString() // nistp521
            let q = try pubR.readData()
            let dRaw = try privR.readMPIntUnsigned()
            let d = leftPad(dRaw, to: 66)
            return .ecdsaP521(privateScalar: d, publicPointX963: q)

        case .rsa:
            let e = try pubR.readMPIntUnsigned()
            let n = try pubR.readMPIntUnsigned()
            let d = try privR.readMPIntUnsigned()
            let p = try privR.readMPIntUnsigned()
            let q = try privR.readMPIntUnsigned()
            let iqmp = try privR.readMPIntUnsigned()
            // Compute CRT exponents dp = d mod (p - 1), dq = d mod (q - 1)
            let dp = BigUnsigned.mod(d, BigUnsigned.subtractOne(p))
            let dq = BigUnsigned.mod(d, BigUnsigned.subtractOne(q))
            return .rsa(RSAPrivateComponents(n: n, e: e, d: d, p: p, q: q, dp: dp, dq: dq, iqmp: iqmp))
        }
    }

    private static func serializePrivateBlob(keyPair: SSHKeyPair) throws -> Data {
        var w = SSHWireWriter()
        switch keyPair.material {
        case .ed25519(let seed, _):
            w.writeData(seed)
        case .ecdsaP256(let scalar, _):
            w.writeMPInt(scalar)
        case .ecdsaP384(let scalar, _):
            w.writeMPInt(scalar)
        case .ecdsaP521(let scalar, _):
            w.writeMPInt(scalar)
        case .rsa(let comps):
            w.writeMPInt(comps.d)
            w.writeMPInt(comps.p)
            w.writeMPInt(comps.q)
            w.writeMPInt(comps.iqmp)
        }
        return w.data
    }

    private static func leftPad(_ data: Data, to length: Int) -> Data {
        if data.count >= length {
            return data.suffix(length)
        }
        return Data(repeating: 0, count: length - data.count) + data
    }

    private static func wrapBase64(_ b64: String, lineLength: Int) -> [String] {
        var result: [String] = []
        var start = b64.startIndex
        while start < b64.endIndex {
            let end = b64.index(start, offsetBy: lineLength, limitedBy: b64.endIndex) ?? b64.endIndex
            result.append(String(b64[start..<end]))
            start = end
        }
        return result
    }

    private static func hexToData(_ hex: String) throws -> Data {
        let chars = Array(hex.trimmingCharacters(in: .whitespacesAndNewlines))
        guard chars.count % 2 == 0 else {
            throw SSHKeyError.invalidKeyData("Odd hex length in PPK")
        }
        var data = Data(capacity: chars.count / 2)
        for i in stride(from: 0, to: chars.count, by: 2) {
            let byteStr = String(chars[i...i + 1])
            guard let b = UInt8(byteStr, radix: 16) else {
                throw SSHKeyError.invalidKeyData("Invalid hex characters in PPK")
            }
            data.append(b)
        }
        return data
    }

    private static func dataToHex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

/// Minimal arbitrary-precision unsigned integer arithmetic for computing RSA CRT exponents (`d mod (p - 1)`).
internal enum BigUnsigned {
    static func subtractOne(_ bigEndian: Data) -> Data {
        var bytes = [UInt8](bigEndian)
        var i = bytes.count - 1
        while i >= 0 {
            if bytes[i] > 0 {
                bytes[i] -= 1
                break
            } else {
                bytes[i] = 0xFF
                i -= 1
            }
        }
        while bytes.count > 1 && bytes.first == 0 {
            bytes.removeFirst()
        }
        return Data(bytes)
    }

    /// Computes `a mod m` for big-endian unsigned integers using bitwise long division.
    static func mod(_ a: Data, _ m: Data) -> Data {
        let modBytes = stripLeadingZeros([UInt8](m))
        if modBytes.isEmpty || (modBytes.count == 1 && modBytes[0] == 0) {
            return Data([0])
        }
        var rem: [UInt8] = [0]
        for byte in a {
            for bit in (0..<8).reversed() {
                rem = shiftLeftByOne(rem, carry: (byte >> bit) & 1)
                if compare(rem, modBytes) >= 0 {
                    rem = subtract(rem, modBytes)
                }
            }
        }
        return Data(stripLeadingZeros(rem))
    }

    private static func stripLeadingZeros(_ b: [UInt8]) -> [UInt8] {
        var res = b
        while res.count > 1 && res.first == 0 { res.removeFirst() }
        return res
    }

    private static func shiftLeftByOne(_ a: [UInt8], carry: UInt8) -> [UInt8] {
        var out = a
        var c = carry
        for i in stride(from: out.count - 1, through: 0, by: -1) {
            let nextCarry = (out[i] & 0x80) >> 7
            out[i] = (out[i] << 1) | c
            c = nextCarry
        }
        if c != 0 {
            out.insert(c, at: 0)
        }
        return stripLeadingZeros(out)
    }

    private static func compare(_ a: [UInt8], _ b: [UInt8]) -> Int {
        let x = stripLeadingZeros(a)
        let y = stripLeadingZeros(b)
        if x.count != y.count { return x.count < y.count ? -1 : 1 }
        for i in 0..<x.count {
            if x[i] != y[i] { return x[i] < y[i] ? -1 : 1 }
        }
        return 0
    }

    private static func subtract(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
        var x = a
        let diff = x.count - b.count
        var borrow: Int = 0
        for i in stride(from: x.count - 1, through: 0, by: -1) {
            let bVal = (i - diff >= 0) ? Int(b[i - diff]) : 0
            var sub = Int(x[i]) - bVal - borrow
            if sub < 0 {
                sub += 256
                borrow = 1
            } else {
                borrow = 0
            }
            x[i] = UInt8(sub)
        }
        return stripLeadingZeros(x)
    }
}
