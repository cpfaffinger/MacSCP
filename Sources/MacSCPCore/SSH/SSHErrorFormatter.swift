import Foundation

public enum SSHTransportError: Error, LocalizedError, Sendable {
    case authenticationFailed(details: String)
    case connectionFailed(details: String)
    case keyFileNotFound(path: String)
    case hostKeyRejected(details: String)
    case sftpSubsystemFailed(details: String)
    case libssh2Error(code: Int32, message: String)
    case sftpStatusError(code: UInt32, message: String)
    case protocolError(details: String)
    case disconnected

    public var errorDescription: String? {
        switch self {
        case .authenticationFailed(let d): return "Authentication failed: \(d)"
        case .connectionFailed(let d): return "SSH connection failed: \(d)"
        case .keyFileNotFound(let p): return "Private key file not found at path: \(p)"
        case .hostKeyRejected(let d): return "Host key verification failed: \(d)"
        case .sftpSubsystemFailed(let d): return "SFTP subsystem failed: \(d)"
        case .libssh2Error(let code, let message):
            let clean = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? "Embedded SSH engine error (\(code))." : "SSH error (\(code)): \(clean)"
        case .sftpStatusError(let code, let message):
            return "SFTP error (\(code)): \(message)"
        case .protocolError(let d): return "SSH/SFTP protocol error: \(d)"
        case .disconnected: return "SSH session is not connected."
        }
    }
}

/// Formats any SSH/SFTP/libssh2 error into a readable summary AND a full copyable diagnostic report.
public enum SSHErrorFormatter {
    public static func shortDescription(_ error: Error) -> String {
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
        recentLogs: [SessionLogEntry],
        stackTrace: [String] = Thread.callStackSymbols
    ) -> String {
        let iso = ISO8601DateFormatter().string(from: Date())
        var lines: [String] = [
            "=== SCP for Mac Connection Error Report ===",
            "Timestamp: \(iso)",
            "App Version: \(MacSCPVersion.current)",
            "Distribution: \(AppDistribution.channelDescription)",
            "SSH Engine: \(EmbeddedSSHClient.engineDescription)",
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
        if !stackTrace.isEmpty {
            lines.append("")
            lines.append("--- Stack Trace ---")
            for frame in stackTrace.prefix(35) {
                lines.append(frame)
            }
        }
        return lines.joined(separator: "\n")
    }
}
