import Foundation
import CSSH2

public enum SCPError: Error, LocalizedError {
    case remoteError(String)
    case protocolError(String)
    case unexpectedEOF

    public var errorDescription: String? {
        switch self {
        case .remoteError(let msg): return "SCP remote error: \(msg)"
        case .protocolError(let msg): return "SCP protocol error: \(msg)"
        case .unexpectedEOF: return "SCP stream ended unexpectedly."
        }
    }
}

/// 100% embedded SCP protocol & shell fallback service running in-process over `EmbeddedSSHClient` (`libssh2`).
/// Activated automatically when SFTP subsystem is unavailable on a server or when SCP protocol is chosen explicitly.
public final class SCPFallbackService: RemoteFileOperations, @unchecked Sendable {
    private let client: EmbeddedSSHClient

    public init(client: EmbeddedSSHClient) {
        self.client = client
    }

    public func realPath(_ path: String) async throws -> String {
        let target = path.isEmpty ? "." : path
        let cmd = "cd \(Self.shellQuote(target)) && pwd"
        let out = try await client.executeCommand(cmd)
        return String(data: out, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "/"
    }

    public func listDirectory(at remotePath: String) async throws -> [RemoteFile] {
        let path = remotePath.isEmpty ? "." : remotePath
        let canonical = (try? await realPath(path)) ?? path
        let cmd = "LC_ALL=C ls -la --time-style=full-iso \(Self.shellQuote(canonical)) 2>/dev/null || LC_ALL=C ls -la \(Self.shellQuote(canonical))"
        let out = try await client.executeCommand(cmd)
        let text = String(data: out, encoding: .utf8) ?? ""
        return Self.parseUnixLsOutput(text, baseDirectory: canonical)
    }

    public func createDirectory(at remotePath: String) async throws {
        _ = try await client.executeCommand("mkdir -p \(Self.shellQuote(remotePath))")
    }

    public func deleteFile(at remotePath: String) async throws {
        _ = try await client.executeCommand("rm -f \(Self.shellQuote(remotePath))")
    }

    public func deleteDirectory(at remotePath: String) async throws {
        _ = try await client.executeCommand("rm -rf \(Self.shellQuote(remotePath))")
    }

    public func rename(from oldPath: String, to newPath: String) async throws {
        _ = try await client.executeCommand("mv \(Self.shellQuote(oldPath)) \(Self.shellQuote(newPath))")
    }

    public func setPermissions(at remotePath: String, permissions: UInt32) async throws {
        let octal = String(format: "%o", permissions & 0o7777)
        _ = try await client.executeCommand("chmod \(octal) \(Self.shellQuote(remotePath))")
    }

    /// Uploads a file via embedded `libssh2_scp_send64`.
    public func uploadFile(
        localPath: String,
        remotePath: String,
        progress: (@Sendable (UInt64, UInt64) -> Void)?
    ) async throws {
        let localURL = URL(fileURLWithPath: localPath)
        let attrs = try FileManager.default.attributesOfItem(atPath: localPath)
        let totalSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mode = Int32(((attrs[.posixPermissions] as? NSNumber)?.uint32Value ?? 0o644) & 0o7777)
        let mtime = time_t((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try self.client.withLockedSession { sess in
                        let fileHandle = try FileHandle(forReadingFrom: localURL)
                        defer { try? fileHandle.close() }

                        guard let channel = remotePath.withCString({ cPath in
                            libssh2_scp_send64(sess, cPath, mode, Int64(totalSize), mtime, mtime)
                        }) else {
                            let code = libssh2_session_last_errno(sess)
                            throw SCPError.remoteError(EmbeddedSSHClient.sessionErrorMessage(sess, fallbackCode: code))
                        }
                        defer {
                            _ = libssh2_channel_free(channel)
                        }

                        var sent: UInt64 = 0
                        while true {
                            guard let chunk = try fileHandle.read(upToCount: 32_768), !chunk.isEmpty else { break }
                            try chunk.withUnsafeBytes { rawBuf in
                                guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                                var written = 0
                                while written < chunk.count {
                                    let n = libssh2_channel_write_ex(channel, 0, base.advanced(by: written), chunk.count - written)
                                    if n < 0 {
                                        let code = Int32(n)
                                        throw SCPError.remoteError(EmbeddedSSHClient.sessionErrorMessage(sess, fallbackCode: code))
                                    }
                                    if n == 0 {
                                        throw SCPError.unexpectedEOF
                                    }
                                    written += n
                                }
                            }
                            sent += UInt64(chunk.count)
                            progress?(sent, totalSize)
                        }

                        if totalSize == 0 {
                            progress?(0, 0)
                        }

                        _ = libssh2_channel_send_eof(channel)
                        _ = libssh2_channel_wait_eof(channel)
                        _ = libssh2_channel_wait_closed(channel)
                    }
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Downloads a file via embedded `libssh2_scp_recv2`.
    public func downloadFile(
        remotePath: String,
        localPath: String,
        progress: (@Sendable (UInt64, UInt64) -> Void)?
    ) async throws {
        let localURL = URL(fileURLWithPath: localPath)
        try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: localPath, contents: nil)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try self.client.withLockedSession { sess in
                        let outHandle = try FileHandle(forWritingTo: localURL)
                        defer { try? outHandle.close() }

                        var fileStat = libssh2_struct_stat()
                        guard let channel = remotePath.withCString({ cPath in
                            libssh2_scp_recv2(sess, cPath, &fileStat)
                        }) else {
                            let code = libssh2_session_last_errno(sess)
                            throw SCPError.remoteError(EmbeddedSSHClient.sessionErrorMessage(sess, fallbackCode: code))
                        }
                        defer {
                            _ = libssh2_channel_close(channel)
                            _ = libssh2_channel_free(channel)
                        }

                        let totalSize = UInt64(max(0, fileStat.st_size))
                        var received: UInt64 = 0
                        var buf = [CChar](repeating: 0, count: 32_768)

                        while received < totalSize {
                            let toRead = Int(min(UInt64(buf.count), totalSize - received))
                            let n = libssh2_channel_read_ex(channel, 0, &buf, toRead)
                            if n <= 0 {
                                throw SCPError.unexpectedEOF
                            }
                            let data = buf.withUnsafeBytes { raw in
                                Data(bytes: raw.baseAddress!, count: n)
                            }
                            try outHandle.write(contentsOf: data)
                            received += UInt64(n)
                            progress?(received, totalSize)
                        }

                        if totalSize == 0 {
                            progress?(0, 0)
                        }
                    }
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Protocol Parsers (Public for unit tests)

    public static func parseSCPFileHeader(_ line: String) -> (mode: UInt32, size: UInt64, filename: String)? {
        let trimmed = line.trimmingCharacters(in: .newlines)
        guard trimmed.hasPrefix("C") else { return nil }
        let parts = trimmed.dropFirst().split(separator: " ", maxSplits: 2)
        guard parts.count == 3,
              let mode = UInt32(parts[0], radix: 8),
              let size = UInt64(parts[1]) else {
            return nil
        }
        return (mode, size, String(parts[2]))
    }

    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func parseUnixLsOutput(_ output: String, baseDirectory: String) -> [RemoteFile] {
        var result: [RemoteFile] = []
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime, .withSpaceBetweenDateAndTime]

        for line in lines {
            if line.hasPrefix("total ") || line.isEmpty { continue }
            let cols = line.split(separator: " ", omittingEmptySubsequences: true)
            guard cols.count >= 8 else { continue }

            let permStr = String(cols[0])
            guard permStr.count >= 10 else { continue }

            let firstChar = permStr.first!
            let isDir = firstChar == "d"
            let isSymlink = firstChar == "l"
            let permissions = parseSymbolicPermissions(permStr)
            let owner = String(cols[2])
            let group = String(cols[3])
            let size = UInt64(cols[4]) ?? 0

            let nameStartIndex: Int
            var modDate: Date? = nil
            if cols.count >= 9, cols[5].contains("-"), cols[6].contains(":") {
                nameStartIndex = 8
                let dateStr = "\(cols[5]) \(String(cols[6].prefix(8)))"
                modDate = isoFormatter.date(from: dateStr)
            } else if cols.count >= 9 {
                nameStartIndex = 8
            } else {
                continue
            }

            let rawName = cols[nameStartIndex...].joined(separator: " ")
            let name: String
            let symlinkTarget: String?
            if isSymlink, let arrow = rawName.range(of: " -> ") {
                name = String(rawName[..<arrow.lowerBound])
                symlinkTarget = String(rawName[arrow.upperBound...])
            } else {
                name = rawName
                symlinkTarget = nil
            }

            if name == "." || name == ".." { continue }
            let fullPath = baseDirectory == "/" ? "/\(name)" : "\(baseDirectory)/\(name)"

            result.append(RemoteFile(
                name: name,
                fullPath: fullPath,
                isDirectory: isDir,
                isSymlink: isSymlink,
                symlinkTarget: symlinkTarget,
                size: size,
                permissions: permissions,
                owner: owner,
                group: group,
                modifiedAt: modDate
            ))
        }
        return result.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    public static func parseSymbolicPermissions(_ permStr: String) -> UInt32 {
        let chars = Array(permStr)
        guard chars.count >= 10 else { return 0o644 }
        var mode: UInt32 = 0
        if chars[1] == "r" { mode |= 0o400 }
        if chars[2] == "w" { mode |= 0o200 }
        if chars[3] == "x" || chars[3] == "s" { mode |= 0o100 }
        if chars[4] == "r" { mode |= 0o040 }
        if chars[5] == "w" { mode |= 0o020 }
        if chars[6] == "x" || chars[6] == "s" { mode |= 0o010 }
        if chars[7] == "r" { mode |= 0o004 }
        if chars[8] == "w" { mode |= 0o002 }
        if chars[9] == "x" || chars[9] == "t" { mode |= 0o001 }
        return mode
    }
}
