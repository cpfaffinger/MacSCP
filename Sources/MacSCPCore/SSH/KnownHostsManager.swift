import Foundation
import CryptoKit

public enum HostKeyVerificationResult: Equatable, Sendable {
    case trusted
    case unknownHost(fingerprintSHA256: String, algorithm: String)
    case hostKeyMismatch(expectedFingerprint: String, actualFingerprint: String, algorithm: String)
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

    public init(
        host: String,
        port: Int,
        algorithm: String,
        fingerprintSHA256: String,
        expectedFingerprintSHA256: String?,
        isMismatch: Bool
    ) {
        self.host = host
        self.port = port
        self.algorithm = algorithm
        self.fingerprintSHA256 = fingerprintSHA256
        self.expectedFingerprintSHA256 = expectedFingerprintSHA256
        self.isMismatch = isMismatch
    }
}

/// Manages OpenSSH `~/.ssh/known_hosts` verification, hashed host matching (`|1|...`), and persistence.
public final class KnownHostsManager: @unchecked Sendable {
    public static let shared = KnownHostsManager()

    private let fileURL: URL
    private let lock = NSLock()

    public var storagePath: String { fileURL.path }

    public static func defaultKnownHostsURL(sandboxed: Bool = AppDistribution.isSandboxed || AppDistribution.isAppStoreBuild) -> URL {
        if sandboxed {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            return appSupport
                .appendingPathComponent("MacSCP", isDirectory: true)
                .appendingPathComponent("known_hosts")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".ssh/known_hosts")
    }

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultKnownHostsURL()
    }

    public static func hostIdentifier(host: String, port: Int) -> String {
        port == 22 ? host.lowercased() : "[\(host.lowercased())]:\(port)"
    }

    public static func fingerprintSHA256(for publicKeyBlob: Data) -> String {
        let digest = Data(SHA256.hash(data: publicKeyBlob))
        return "SHA256:" + digest.base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    public func verify(host: String, port: Int, algorithm: String, publicKeyBlob: Data) -> HostKeyVerificationResult {
        lock.lock()
        defer { lock.unlock() }

        let targetHost = Self.hostIdentifier(host: host, port: port)
        let actualFP = Self.fingerprintSHA256(for: publicKeyBlob)

        guard let contents = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return .unknownHost(fingerprintSHA256: actualFP, algorithm: algorithm)
        }

        var foundMismatchFingerprint: String?

        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("@") { continue }

            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 3 else { continue }

            let hostsField = String(parts[0])
            let storedAlg = String(parts[1])
            let storedB64 = String(parts[2])

            guard matchesHostField(hostsField, target: targetHost) else { continue }
            guard let storedBlob = Data(base64Encoded: storedB64) else { continue }

            if storedBlob == publicKeyBlob {
                return .trusted
            }
            if storedAlg == algorithm {
                foundMismatchFingerprint = Self.fingerprintSHA256(for: storedBlob)
            }
        }

        if let expected = foundMismatchFingerprint {
            return .hostKeyMismatch(expectedFingerprint: expected, actualFingerprint: actualFP, algorithm: algorithm)
        }
        return .unknownHost(fingerprintSHA256: actualFP, algorithm: algorithm)
    }

    public func trustAndSave(host: String, port: Int, algorithm: String, publicKeyBlob: Data) throws {
        lock.lock()
        defer { lock.unlock() }

        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let targetHost = Self.hostIdentifier(host: host, port: port)
        let entry = "\(targetHost) \(algorithm) \(publicKeyBlob.base64EncodedString())\n"

        var existing = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        if !existing.isEmpty && !existing.hasSuffix("\n") {
            existing.append("\n")
        }
        existing.append(entry)
        try existing.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    private func matchesHostField(_ hostsField: String, target: String) -> Bool {
        if hostsField.hasPrefix("|1|") {
            // OpenSSH hashed host entry: |1|<base64_salt>|<base64_hmac_sha1>
            let comps = hostsField.split(separator: "|", omittingEmptySubsequences: true)
            guard comps.count == 3,
                  let salt = Data(base64Encoded: String(comps[1])),
                  let expectedMac = Data(base64Encoded: String(comps[2])) else {
                return false
            }
            let mac = HMAC<Insecure.SHA1>.authenticationCode(
                for: Data(target.utf8),
                using: SymmetricKey(data: salt)
            )
            return Data(mac) == expectedMac
        }

        for item in hostsField.split(separator: ",") {
            if item.lowercased() == target {
                return true
            }
        }
        return false
    }
}
