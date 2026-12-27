import XCTest
import CSSH2
@testable import MacSCPCore

final class EmbeddedSSHEngineTests: XCTestCase {

    func testEmbeddedLibSSH2InitializesWithOpenSSL() {
        let desc = EmbeddedSSHClient.engineDescription
        XCTAssertTrue(desc.contains("libssh2"), "Expected libssh2 engine description, got: \(desc)")
        XCTAssertTrue(desc.contains("OpenSSL"), "Expected OpenSSL crypto backend, got: \(desc)")
    }

    func testEmbeddedLibSSH2SupportsModernAlgorithms() throws {
        XCTAssertEqual(libssh2_init(0), 0)
        guard let sess = libssh2_session_init_ex(nil, nil, nil, nil) else {
            XCTFail("libssh2_session_init_ex returned nil")
            return
        }
        defer { _ = libssh2_session_free(sess) }

        func supportedAlgs(_ methodType: Int32) -> Set<String> {
            var algsPtr: UnsafeMutablePointer<UnsafePointer<CChar>?>? = nil
            let count = libssh2_session_supported_algs(sess, methodType, &algsPtr)
            guard count > 0, let algsPtr else { return [] }
            defer { libssh2_free(sess, algsPtr) }
            var names = Set<String>()
            for i in 0..<Int(count) {
                if let cStr = algsPtr[i] {
                    names.insert(String(cString: cStr))
                }
            }
            return names
        }

        let hostkeys = supportedAlgs(LIBSSH2_METHOD_HOSTKEY)
        XCTAssertTrue(hostkeys.contains("ssh-ed25519"), "Missing ssh-ed25519 in \(hostkeys)")
        XCTAssertTrue(hostkeys.contains("rsa-sha2-256"), "Missing rsa-sha2-256 in \(hostkeys)")
        XCTAssertTrue(hostkeys.contains("rsa-sha2-512"), "Missing rsa-sha2-512 in \(hostkeys)")
        XCTAssertTrue(hostkeys.contains("ecdsa-sha2-nistp256"), "Missing ecdsa-sha2-nistp256 in \(hostkeys)")

        let kex = supportedAlgs(LIBSSH2_METHOD_KEX)
        XCTAssertTrue(kex.contains("curve25519-sha256"), "Missing curve25519-sha256 in \(kex)")

        let ciphers = supportedAlgs(LIBSSH2_METHOD_CRYPT_CS)
        XCTAssertTrue(ciphers.contains("aes256-ctr"), "Missing aes256-ctr in \(ciphers)")
        XCTAssertTrue(ciphers.contains("aes256-gcm@openssh.com") || ciphers.contains("chacha20-poly1305@openssh.com"),
                      "Missing AEAD cipher in \(ciphers)")
    }

    func testDiagnosticReportIncludesEmbeddedEngine() {
        let profile = SessionProfile(name: "Test", host: "example.invalid", port: 22, username: "alice")
        let err = SSHTransportError.authenticationFailed(details: "Key rejected")
        let report = SSHErrorFormatter.fullDiagnosticReport(
            error: err,
            profile: profile,
            recentLogs: [SessionLogEntry(level: .info, message: "Handshake ok")]
        )
        XCTAssertTrue(report.contains("Embedded libssh2"))
        XCTAssertTrue(report.contains("App Version: \(MacSCPVersion.current)"))
        XCTAssertTrue(report.contains("Authentication failed: Key rejected"))
        XCTAssertTrue(report.contains("--- Stack Trace ---"))
    }
}
