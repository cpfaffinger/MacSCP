import Foundation
import Darwin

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

/// Pure-Swift SCP protocol & shell fallback service running over `OpenSSHControlMaster`.
/// Activated automatically when SFTP subsystem is unavailable on a server or when SCP protocol is chosen explicitly.
public final class SCPFallbackService: RemoteFileOperations, @unchecked Sendable {
    private let controlMaster: OpenSSHControlMaster

    public init(controlMaster: OpenSSHControlMaster) {
        self.controlMaster = controlMaster
    }

    public func realPath(_ path: String) async throws -> String {
        let target = path.isEmpty ? "." : path
        let cmd = "cd \(Self.shellQuote(target)) && pwd"
        let out = try await controlMaster.executeCommand(cmd)
        return String(data: out, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "/"
    }

    public func listDirectory(at remotePath: String) async throws -> [RemoteFile] {
        let path = remotePath.isEmpty ? "." : remotePath
        let canonical = (try? await realPath(path)) ?? path
        let cmd = "LC_ALL=C ls -la --time-style=full-iso \(Self.shellQuote(canonical)) 2>/dev/null || LC_ALL=C ls -la \(Self.shellQuote(canonical))"
        let out = try await controlMaster.executeCommand(cmd)
        let text = String(data: out, encoding: .utf8) ?? ""
        return Self.parseUnixLsOutput(text, baseDirectory: canonical)
    }

    public func createDirectory(at remotePath: String) async throws {
        _ = try await controlMaster.executeCommand("mkdir -p \(Self.shellQuote(remotePath))")
    }

    public func deleteFile(at remotePath: String) async throws {
        _ = try await controlMaster.executeCommand("rm -f \(Self.shellQuote(remotePath))")
    }

    public func deleteDirectory(at remotePath: String) async throws {
        _ = try await controlMaster.executeCommand("rm -rf \(Self.shellQuote(remotePath))")
    }

    public func rename(from oldPath: String, to newPath: String) async throws {
        _ = try await controlMaster.executeCommand("mv \(Self.shellQuote(oldPath)) \(Self.shellQuote(newPath))")
    }

    public func setPermissions(at remotePath: String, permissions: UInt32) async throws {
        let octal = String(format: "%o", permissions & 0o7777)
        _ = try await controlMaster.executeCommand("chmod \(octal) \(Self.shellQuote(remotePath))")
    }

    /// Uploads a file via native SCP sink mode (`scp -t <remoteDir>`).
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

        let (proc, inPipe, outPipe, errPipe) = try controlMaster.spawnExecPipes("scp -t \(Self.shellQuote(remoteDir))")
        let inFD = inPipe.fileHandleForWriting.fileDescriptor
        let outFD = outPipe.fileHandleForReading.fileDescriptor

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                defer {
                    try? inPipe.fileHandleForWriting.close()
                    try? outPipe.fileHandleForReading.close()
                    if proc.isRunning { proc.terminate() }
                }
                do {
                    let fileHandle = try FileHandle(forReadingFrom: localURL)
                    defer { try? fileHandle.close() }

                    try Self.expectAckFD(outFD)
                    let header = String(format: "C%04o %llu %@\n", mode & 0o7777, totalSize, fileName)
                    try Self.writeAllFD(inFD, Data(header.utf8))
                    try Self.expectAckFD(outFD)

                    var sent: UInt64 = 0
                    while true {
                        guard let chunk = try fileHandle.read(upToCount: 32_768), !chunk.isEmpty else { break }
                        try Self.writeAllFD(inFD, chunk)
                        sent += UInt64(chunk.count)
                        progress?(sent, totalSize)
                    }

                    try Self.writeAllFD(inFD, Data([0x00]))
                    try Self.expectAckFD(outFD)
                    cont.resume()
                } catch {
                    let errStr = String(data: errPipe.fileHandleForReading.availableData, encoding: .utf8) ?? ""
                    if !errStr.isEmpty {
                        cont.resume(throwing: SCPError.remoteError(errStr.trimmingCharacters(in: .whitespacesAndNewlines)))
                    } else {
                        cont.resume(throwing: error)
                    }
                }
            }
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

        let (proc, inPipe, outPipe, errPipe) = try controlMaster.spawnExecPipes("scp -f \(Self.shellQuote(remotePath))")
        let inFD = inPipe.fileHandleForWriting.fileDescriptor
        let outFD = outPipe.fileHandleForReading.fileDescriptor

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                defer {
                    try? inPipe.fileHandleForWriting.close()
                    try? outPipe.fileHandleForReading.close()
                    if proc.isRunning { proc.terminate() }
                }
                do {
                    let outHandle = try FileHandle(forWritingTo: localURL)
                    defer { try? outHandle.close() }

                    try Self.writeAllFD(inFD, Data([0x00]))
                    let headerLine = try Self.readLineFD(outFD)
                    guard let parsed = Self.parseSCPFileHeader(headerLine) else {
                        throw SCPError.protocolError("Unexpected SCP header: \(headerLine)")
                    }
                    try Self.writeAllFD(inFD, Data([0x00]))

                    var received: UInt64 = 0
                    var buf = [UInt8](repeating: 0, count: 32_768)
                    while received < parsed.size {
                        let toRead = Int(min(UInt64(buf.count), parsed.size - received))
                        let n = Darwin.read(outFD, &buf, toRead)
                        if n <= 0 { throw SCPError.unexpectedEOF }
                        try outHandle.write(contentsOf: Data(buf[0..<n]))
                        received += UInt64(n)
                        progress?(received, parsed.size)
                    }

                    try Self.expectAckFD(outFD)
                    try Self.writeAllFD(inFD, Data([0x00]))
                    cont.resume()
                } catch {
                    let errStr = String(data: errPipe.fileHandleForReading.availableData, encoding: .utf8) ?? ""
                    if !errStr.isEmpty {
                        cont.resume(throwing: SCPError.remoteError(errStr.trimmingCharacters(in: .whitespacesAndNewlines)))
                    } else {
                        cont.resume(throwing: error)
                    }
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

    // MARK: - Low-level FD Helpers

    private static func writeAllFD(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n <= 0 { throw SCPError.unexpectedEOF }
                offset += n
            }
        }
    }

    private static func expectAckFD(_ fd: Int32) throws {
        var byte: UInt8 = 0
        let n = Darwin.read(fd, &byte, 1)
        if n <= 0 { throw SCPError.unexpectedEOF }
        if byte == 0x00 { return }
        let msg = (try? readLineFD(fd)) ?? "SCP error code \(byte)"
        throw SCPError.remoteError(msg)
    }

    private static func readLineFD(_ fd: Int32) throws -> String {
        var bytes: [UInt8] = []
        var b: UInt8 = 0
        while true {
            let n = Darwin.read(fd, &b, 1)
            if n <= 0 { throw SCPError.unexpectedEOF }
            if b == 0x0A { break }
            bytes.append(b)
        }
        return String(bytes: bytes, encoding: .utf8) ?? ""
    }
}
