import Foundation
import NIO
import Citadel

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

/// Pure-Swift SCP protocol & shell fallback service over SSH exec channels.
/// Activated automatically when SFTP is unavailable on a server or when SCP protocol is chosen explicitly.
public final class SCPFallbackService: RemoteFileOperations, @unchecked Sendable {
    private let client: SSHClient

    public init(client: SSHClient) {
        self.client = client
    }

    public func realPath(_ path: String) async throws -> String {
        let target = path.isEmpty ? "." : path
        let cmd = "cd \(Self.shellQuote(target)) && pwd"
        let out = try await client.executeCommand(cmd)
        return String(buffer: out).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func listDirectory(at remotePath: String) async throws -> [RemoteFile] {
        let path = remotePath.isEmpty ? "." : remotePath
        let canonical = (try? await realPath(path)) ?? path
        let cmd = "LC_ALL=C ls -la --time-style=full-iso \(Self.shellQuote(canonical)) 2>/dev/null || LC_ALL=C ls -la \(Self.shellQuote(canonical))"
        let out = try await client.executeCommand(cmd)
        let text = String(buffer: out)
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

    /// Uploads a file via native SCP sink mode (`scp -t <remotePath>`).
    public func uploadFile(
        localPath: String,
        remotePath: String,
        progress: (@Sendable (UInt64, UInt64) -> Void)?
    ) async throws {
        let localURL = URL(fileURLWithPath: localPath)
        let attrs = try FileManager.default.attributesOfItem(atPath: localPath)
        let totalSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mode = (attrs[.posixPermissions] as? NSNumber)?.uint32Value ?? 0o644
        let fileName = URL(fileURLWithPath: remotePath).lastPathComponent
        let remoteDir = URL(fileURLWithPath: remotePath).deletingLastPathComponent().path

        let fileHandle = try FileHandle(forReadingFrom: localURL)
        defer { try? fileHandle.close() }

        let command = "scp -t \(Self.shellQuote(remoteDir))"
        try await client.withExec(command) { inbound, outbound in
            var iterator = inbound.makeAsyncIterator()
            var buffer = Data()

            try await Self.expectSCPAck(&iterator, buffer: &buffer)

            let header = String(format: "C%04o %llu %@\n", mode & 0o7777, totalSize, fileName)
            try await outbound.write(ByteBuffer(string: header))
            try await Self.expectSCPAck(&iterator, buffer: &buffer)

            var sent: UInt64 = 0
            while true {
                guard let chunk = try fileHandle.read(upToCount: 32_768), !chunk.isEmpty else {
                    break
                }
                var buf = ByteBufferAllocator().buffer(capacity: chunk.count)
                buf.writeBytes(chunk)
                try await outbound.write(buf)
                sent += UInt64(chunk.count)
                progress?(sent, totalSize)
            }

            // Send final NUL byte and expect remote ACK
            try await outbound.write(ByteBuffer(bytes: [0x00]))
            try await Self.expectSCPAck(&iterator, buffer: &buffer)
        }
    }

    /// Downloads a file via native SCP source mode (`scp -f <remotePath>`).
    public func downloadFile(
        remotePath: String,
        localPath: String,
        progress: (@Sendable (UInt64, UInt64) -> Void)?
    ) async throws {
        let localURL = URL(fileURLWithPath: localPath)
        try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: localPath, contents: nil)
        let outHandle = try FileHandle(forWritingTo: localURL)
        defer { try? outHandle.close() }

        let command = "scp -f \(Self.shellQuote(remotePath))"
        try await client.withExec(command) { inbound, outbound in
            var iterator = inbound.makeAsyncIterator()
            var buffer = Data()

            // Initial ready byte
            try await outbound.write(ByteBuffer(bytes: [0x00]))

            // Read header line (e.g. "C0644 1234 filename\n")
            let headerLine = try await Self.readLine(&iterator, buffer: &buffer)
            guard let parsed = Self.parseSCPFileHeader(headerLine) else {
                throw SCPError.protocolError("Unexpected SCP header: \(headerLine)")
            }

            // Acknowledge header
            try await outbound.write(ByteBuffer(bytes: [0x00]))

            // Read exact byte count
            var received: UInt64 = 0
            while received < parsed.size {
                if buffer.isEmpty {
                    guard let chunk = try await Self.readNextStdout(&iterator) else {
                        throw SCPError.unexpectedEOF
                    }
                    buffer.append(chunk)
                }
                let remaining = Int(min(UInt64(buffer.count), parsed.size - received))
                let slice = buffer.prefix(remaining)
                try outHandle.write(contentsOf: slice)
                buffer.removeFirst(remaining)
                received += UInt64(remaining)
                progress?(received, parsed.size)
            }

            // Read trailing NUL from remote & send final ACK
            try await Self.expectSCPAck(&iterator, buffer: &buffer)
            try await outbound.write(ByteBuffer(bytes: [0x00]))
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

            // Handle both GNU full-iso (`YYYY-MM-DD HH:MM:SS.nnn +ZZZZ name`) and standard (`Mon DD HH:MM name`)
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

    // MARK: - Stream Helpers

    private static func readNextStdout(_ iterator: inout TTYOutput.AsyncIterator) async throws -> Data? {
        while let event = try await iterator.next() {
            switch event {
            case .stdout(let buf):
                return Data(buf.readableBytesView)
            case .stderr(let errBuf):
                let msg = String(buffer: errBuf).trimmingCharacters(in: .whitespacesAndNewlines)
                if !msg.isEmpty {
                    throw SCPError.remoteError(msg)
                }
            }
        }
        return nil
    }

    private static func expectSCPAck(_ iterator: inout TTYOutput.AsyncIterator, buffer: inout Data) async throws {
        while buffer.isEmpty {
            guard let chunk = try await readNextStdout(&iterator) else {
                throw SCPError.unexpectedEOF
            }
            buffer.append(chunk)
        }
        let code = buffer.removeFirst()
        if code == 0x00 {
            return
        }
        let msg = (try? await readLine(&iterator, buffer: &buffer)) ?? "Unknown SCP error (code \(code))"
        throw SCPError.remoteError(msg)
    }

    private static func readLine(_ iterator: inout TTYOutput.AsyncIterator, buffer: inout Data) async throws -> String {
        while true {
            if let nlIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[..<nlIndex]
                buffer.removeSubrange(...nlIndex)
                return String(data: lineData, encoding: .utf8) ?? ""
            }
            guard let chunk = try await readNextStdout(&iterator) else {
                throw SCPError.unexpectedEOF
            }
            buffer.append(chunk)
        }
    }
}
