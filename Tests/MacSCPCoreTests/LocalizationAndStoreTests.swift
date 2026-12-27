import XCTest
import CryptoKit
@testable import MacSCPCore

final class LocalizationAndStoreTests: XCTestCase {

    func testEnglishAndGermanLocalizationCompleteParity() {
        for key in L10nKey.allCases {
            let en = StringsEN.table[key]
            let de = StringsDE.table[key]
            XCTAssertNotNil(en, "Missing EN translation for \(key.rawValue)")
            XCTAssertNotNil(de, "Missing DE translation for \(key.rawValue)")
            XCTAssertFalse((en ?? "").isEmpty, "Empty EN translation for \(key.rawValue)")
            XCTAssertFalse((de ?? "").isEmpty, "Empty DE translation for \(key.rawValue)")
        }
    }

    func testSessionStorePersistenceAndExport() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("macscp-store-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = SessionStore(storageURL: tmp)
        let profile = SessionProfile(
            name: "Prod DB",
            folder: "Production",
            protocolType: .sftpWithSCPFallback,
            host: "db.example.com",
            port: 2222,
            username: "admin",
            authMethod: .privateKey,
            privateKeyPath: "/Users/test/.ssh/prod.ppk",
            tunnels: [TunnelConfig(name: "PG", type: .local, sourcePort: 5432, destinationHost: "127.0.0.1", destinationPort: 5432)]
        )
        store.upsert(profile)
        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertTrue(store.folders.contains("Production"))

        // Reload from disk
        let reloaded = SessionStore(storageURL: tmp)
        XCTAssertEqual(reloaded.sessions.count, 1)
        XCTAssertEqual(reloaded.sessions[0].host, "db.example.com")
        XCTAssertEqual(reloaded.sessions[0].tunnels.count, 1)

        // Export & import JSON
        let jsonData = try reloaded.exportJSON()
        let added = try reloaded.importJSON(jsonData)
        XCTAssertEqual(added, 1)
        XCTAssertEqual(reloaded.sessions.count, 2)

        // Delete all saved sessions & folders
        reloaded.deleteAllSessions()
        XCTAssertTrue(reloaded.sessions.isEmpty)
        XCTAssertTrue(reloaded.folders.isEmpty)

        let afterDeleteReload = SessionStore(storageURL: tmp)
        XCTAssertTrue(afterDeleteReload.sessions.isEmpty)
        XCTAssertTrue(afterDeleteReload.folders.isEmpty)
    }

    func testKnownHostsVerificationPlainHashedAndMismatch() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("macscp-known-hosts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mgr = KnownHostsManager(fileURL: tmp)
        let key1 = try SSHKeyPair.generate(algorithm: .ed25519)
        let key2 = try SSHKeyPair.generate(algorithm: .ed25519)

        // Initially unknown
        let res1 = mgr.verify(host: "srv.example.com", port: 2222, algorithm: "ssh-ed25519", publicKeyBlob: key1.publicKeyBlob)
        if case .unknownHost = res1 {} else { XCTFail("Expected unknownHost, got \(res1)") }

        // Save and re-verify
        try mgr.trustAndSave(host: "srv.example.com", port: 2222, algorithm: "ssh-ed25519", publicKeyBlob: key1.publicKeyBlob)
        let res2 = mgr.verify(host: "srv.example.com", port: 2222, algorithm: "ssh-ed25519", publicKeyBlob: key1.publicKeyBlob)
        XCTAssertEqual(res2, .trusted)

        // Different key for same host -> mismatch
        let res3 = mgr.verify(host: "srv.example.com", port: 2222, algorithm: "ssh-ed25519", publicKeyBlob: key2.publicKeyBlob)
        if case .hostKeyMismatch = res3 {} else { XCTFail("Expected hostKeyMismatch, got \(res3)") }

        // Hashed host entry |1|<salt>|<hmac-sha1>
        let salt = Data([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20])
        let mac = Data(HMAC<Insecure.SHA1>.authenticationCode(for: Data("hashed.local".utf8), using: SymmetricKey(data: salt)))
        let hashedLine = "|1|\(salt.base64EncodedString())|\(mac.base64EncodedString()) ssh-ed25519 \(key2.publicKeyBlob.base64EncodedString())\n"
        try hashedLine.write(to: tmp, atomically: true, encoding: .utf8)

        let res4 = mgr.verify(host: "hashed.local", port: 22, algorithm: "ssh-ed25519", publicKeyBlob: key2.publicKeyBlob)
        XCTAssertEqual(res4, .trusted)
    }
}
