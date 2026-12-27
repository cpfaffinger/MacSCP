import Foundation
import NIOSSH

public enum SSHTransportError: Error, LocalizedError, Sendable {
    case authenticationFailed(details: String)
    case connectionFailed(details: String)
    case keyFileNotFound(path: String)
    case hostKeyRejected(details: String)
    case sftpSubsystemFailed(details: String)
    case processError(code: Int32, stderr: String)
    case protocolError(details: String)
    case disconnected

    public var errorDescription: String? {
        switch self {
        case .authenticationFailed(let d): return "Authentication failed: \(d)"
        case .connectionFailed(let d): return "SSH connection failed: \(d)"
        case .keyFileNotFound(let p): return "Private key file not found at path: \(p)"
        case .hostKeyRejected(let d): return "Host key verification failed: \(d)"
        case .sftpSubsystemFailed(let d): return "SFTP subsystem failed: \(d)"
        case .processError(let code, let stderr):
            let clean = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? "SSH exited with status \(code)." : "SSH exited with status \(code): \(clean)"
        case .protocolError(let d): return "SSH/SFTP protocol error: \(d)"
        case .disconnected: return "SSH session is not connected."
        }
    }
}

/// Formats any SSH/SFTP/NIOSSH error into a readable summary AND a full copyable diagnostic report.
public enum SSHErrorFormatter {
    public static func shortDescription(_ error: Error) -> String {
        if let nioErr = error as? NIOSSHError {
            return "NIOSSH (\(nioErr.type)): \(String(describing: nioErr))"
        }
        if let localized = error as? LocalizedError, let desc = localized.errorDescription, !desc.isEmpty {
            return desc
        }
        let desc = String(describing: error)
        if !desc.isEmpty { return desc }
        return error.localizedDescription
    }

    public static func fullDiagnosticReport(
        error: Error,
        profile: SessionProfile,
        recentLogs: [SessionLogEntry]
    ) -> String {
        let iso = ISO8601DateFormatter().string(from: Date())
        var lines: [String] = [
            "=== MacSCP Connection Error Report ===",
            "Timestamp: \(iso)",
            "App Version: \(MacSCPVersion.current)",
            "Session: \(profile.name) (\(profile.displayAddress))",
            "Protocol: \(profile.protocolType.rawValue)",
            "Auth Method: \(profile.authMethod.rawValue)",
            "Private Key Path: \(profile.privateKeyPath ?? "<none>")",
            "Error Summary: \(shortDescription(error))",
            "Error Type: \(String(reflecting: type(of: error)))",
            "Raw Description: \(String(describing: error))"
        ]
        if let nsErr = error as NSError? {
            lines.append("NSError Domain/Code: \(nsErr.domain) (\(nsErr.code))")
            if !nsErr.userInfo.isEmpty {
                lines.append("UserInfo: \(nsErr.userInfo)")
            }
        }
        if !recentLogs.isEmpty {
            lines.append("")
            lines.append("--- Recent Session Log ---")
            for entry in recentLogs.suffix(30) {
                lines.append("[\(entry.level.rawValue)] \(entry.message)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
