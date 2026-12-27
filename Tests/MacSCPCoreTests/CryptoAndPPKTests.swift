import XCTest
import CryptoKit
@testable import MacSCPCore

final class CryptoAndPPKTests: XCTestCase {

    // MARK: - RFC 7693 BLAKE2b Vector ("abc")

    func testBlake2bRFC7693Vector() {
        let hash = Blake2b.hash(Data("abc".utf8), digestLength: 64)
        let expected = "ba80a53f981c4d0d6a2797b69f12f6e94c212f14685ac4b74b12bb6fdbffa2d17d87c5392aab792dc252d5de4533cc9518d38aa8dbf1925ab92386edd4009923"
        XCTAssertEqual(hex(hash), expected)
    }

    // MARK: - RFC 9106 Argon2 Official Test Vectors (Section 5)

    func testArgon2dRFC9106Vector() throws {
        let tag = try Argon2.deriveKey(
            variant: .argon2d,
            password: Data(repeating: 0x01, count: 32),
            salt: Data(repeating: 0x02, count: 16),
            memoryKiB: 32,
            passes: 3,
            parallelism: 4,
            tagLength: 32,
            secret: Data(repeating: 0x03, count: 8),
            associatedData: Data(repeating: 0x04, count: 12)
        )
        XCTAssertEqual(hex(tag), "512b391b6f1162975371d30919734294f868e3be3984f3c1a13a4db9fabe4acb")
    }

    func testArgon2iRFC9106Vector() throws {
        let tag = try Argon2.deriveKey(
            variant: .argon2i,
            password: Data(repeating: 0x01, count: 32),
            salt: Data(repeating: 0x02, count: 16),
            memoryKiB: 32,
            passes: 3,
            parallelism: 4,
            tagLength: 32,
            secret: Data(repeating: 0x03, count: 8),
            associatedData: Data(repeating: 0x04, count: 12)
        )
        XCTAssertEqual(hex(tag), "c814d9d1dc7f37aa13f0d77f2494bda1c8de6b016dd388d29952a4c4672b6ce8")
    }

    func testArgon2idRFC9106Vector() throws {
        let tag = try Argon2.deriveKey(
            variant: .argon2id,
            password: Data(repeating: 0x01, count: 32),
            salt: Data(repeating: 0x02, count: 16),
            memoryKiB: 32,
            passes: 3,
            parallelism: 4,
            tagLength: 32,
            secret: Data(repeating: 0x03, count: 8),
            associatedData: Data(repeating: 0x04, count: 12)
        )
        XCTAssertEqual(hex(tag), "0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659")
    }

    // MARK: - Key Generation & PPK v3 / v2 / OpenSSH Round-Trips

    func testEd25519PPKv3AndOpenSSHRoundTrip() throws {
        let key = try SSHKeyPair.generate(algorithm: .ed25519, comment: "test@macscp")
        XCTAssertTrue(key.authorizedKeysLine.hasPrefix("ssh-ed25519 "))
        XCTAssertTrue(key.fingerprintSHA256.hasPrefix("SHA256:"))

        // PPK v3 unencrypted
        let ppk3Plain = try PPKCodec.serialize(keyPair: key, version: .v3, passphrase: nil)
        XCTAssertTrue(PPKCodec.isPPK(text: ppk3Plain))
        XCTAssertFalse(PPKCodec.isEncrypted(text: ppk3Plain))
        let parsedPlain = try PPKCodec.parse(text: ppk3Plain)
        XCTAssertEqual(parsedPlain.publicKeyBlob, key.publicKeyBlob)
        XCTAssertEqual(parsedPlain.material, key.material)
        XCTAssertEqual(parsedPlain.comment, "test@macscp")

        // PPK v3 encrypted (Argon2id + AES-256-CBC)
        let ppk3Enc = try PPKCodec.serialize(
            keyPair: key,
            version: .v3,
            passphrase: "correct-horse-battery",
            argon2MemoryKiB: 1024,
            argon2Passes: 2
        )
        XCTAssertTrue(PPKCodec.isEncrypted(text: ppk3Enc))
        let parsedEnc = try PPKCodec.parse(text: ppk3Enc, passphrase: "correct-horse-battery")
        XCTAssertEqual(parsedEnc.material, key.material)

        XCTAssertThrowsError(try PPKCodec.parse(text: ppk3Enc, passphrase: "wrong-password"))
        XCTAssertThrowsError(try PPKCodec.parse(text: ppk3Enc, passphrase: nil))

        // PPK v2 encrypted (SHA-1 + AES-256-CBC)
        let ppk2Enc = try PPKCodec.serialize(keyPair: key, version: .v2, passphrase: "legacy-pass")
        let parsedV2 = try PPKCodec.parse(text: ppk2Enc, passphrase: "legacy-pass")
        XCTAssertEqual(parsedV2.material, key.material)
        XCTAssertThrowsError(try PPKCodec.parse(text: ppk2Enc, passphrase: "wrong"))

        // OpenSSH encrypted (bcrypt + aes256-ctr)
        let openSSHEnc = try OpenSSHKeyCodec.serializeOpenSSH(keyPair: key, passphrase: "openssh-secret", bcryptRounds: 4)
        XCTAssertTrue(OpenSSHKeyCodec.isOpenSSHPrivateKey(text: openSSHEnc))
        XCTAssertTrue(OpenSSHKeyCodec.isEncryptedKey(text: openSSHEnc))
        let parsedOpenSSH = try OpenSSHKeyCodec.loadAnyPrivateKey(text: openSSHEnc, passphrase: "openssh-secret")
        XCTAssertEqual(parsedOpenSSH.publicKeyBlob, key.publicKeyBlob)
        XCTAssertEqual(parsedOpenSSH.material, key.material)
        XCTAssertThrowsError(try OpenSSHKeyCodec.loadAnyPrivateKey(text: openSSHEnc, passphrase: "bad"))
    }

    func testECDSAAndRSARoundTrips() throws {
        for alg in [SSHKeyAlgorithm.ecdsaP256, .ecdsaP384, .ecdsaP521, .rsa] {
            let key = try SSHKeyPair.generate(algorithm: alg, rsaBits: 2048, comment: "alg-\(alg.rawValue)")
            let ppk = try PPKCodec.serialize(keyPair: key, version: .v3, passphrase: "pw", argon2MemoryKiB: 512, argon2Passes: 2)
            let reloadedPPK = try PPKCodec.parse(text: ppk, passphrase: "pw")
            XCTAssertEqual(reloadedPPK.publicKeyBlob, key.publicKeyBlob)
            XCTAssertEqual(reloadedPPK.fingerprintSHA256, key.fingerprintSHA256)

            let openSSH = try OpenSSHKeyCodec.serializeOpenSSH(keyPair: reloadedPPK, passphrase: nil)
            let reloadedOpenSSH = try OpenSSHKeyCodec.loadAnyPrivateKey(text: openSSH)
            XCTAssertEqual(reloadedOpenSSH.publicKeyBlob, key.publicKeyBlob)

            // Verify signing works for every algorithm
            let sig = try reloadedOpenSSH.signSSH(data: Data("hello ssh".utf8))
            XCTAssertGreaterThan(sig.count, 16)
        }
    }

    func testRealOpenSSHKeygenInterop() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("macscp-keygen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let keyPath = tmpDir.appendingPathComponent("id_ed25519")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        proc.arguments = ["-t", "ed25519", "-N", "inter0pPass!", "-C", "interop@mac", "-f", keyPath.path]
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)

        let loaded = try OpenSSHKeyCodec.loadAnyPrivateKey(fromFileAt: keyPath.path, passphrase: "inter0pPass!")
        XCTAssertEqual(loaded.algorithm, .ed25519)
        XCTAssertEqual(loaded.comment, "interop@mac")

        let pubOnDisk = try String(contentsOfFile: keyPath.path + ".pub", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(loaded.authorizedKeysLine, pubOnDisk)

        // Convert real ssh-keygen key to PPK v3 and back
        let ppk = try PPKCodec.serialize(keyPair: loaded, version: .v3, passphrase: "ppk-pass", argon2MemoryKiB: 512, argon2Passes: 2)
        let fromPPK = try PPKCodec.parse(text: ppk, passphrase: "ppk-pass")
        XCTAssertEqual(fromPPK.authorizedKeysLine, pubOnDisk)
    }

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
