import Foundation

/// Pure-Swift RFC draft-ietf-secsh-filexfer-02 (SFTP v3) binary protocol client
/// communicating over an SSH `-s sftp` subsystem subprocess (`stdin`/`stdout` pipes).
public final class BinarySFTPClient: RemoteFileOperations, @unchecked Sendable {
    private enum PacketType: UInt8 {
        case initMsg = 1
        case version = 2
        case open = 3
        case close = 4
        case read = 5
        case write = 6
        case lstat = 7
        case fstat = 8
        case setstat = 9
        case opendir = 11
        case readdir = 12
        case remove = 13
        case mkdir = 14
        case rmdir = 15
        case realpath = 16
        case stat = 17
        case rename = 18
        case status = 101
        case handle = 102
        case data = 103
        case name = 104
        case attrs = 105
    }

    private enum StatusCode: UInt32 {
        case ok = 0
        case eof = 1
        case noSuchFile = 2
        case permissionDenied = 3
        case failure = 4
        case badMessage = 5
        case noConnection = 6
        case connectionLost = 7
        case opUnsupported = 8
    }

    private struct AttrFlags {
        static let size: UInt32 = 0x00000001
        static let uidgid: UInt32 = 0x00000002
        static let permissions: UInt32 = 0x00000004
        static let acmodtime: UInt32 = 0x00000008
        static let extended: UInt32 = 0x80000000
    }

    private struct OpenFlags {
        static let read: UInt32 = 0x00000001
        static let write: UInt32 = 0x00000002
        static let creat: UInt32 = 0x00000008
        static let trunc: UInt32 = 0x00000010
    }

    private struct ParsedAttrs {
        var size: UInt64 = 0
        var uid: UInt32?
        var gid: UInt32?
        var permissions: UInt32 = 0
        var mtime: Date?
    }

    private let process: Process
    private let stdinPipe: Pipe
    private let stdoutPipe: Pipe
    private let stderrPipe: Pipe

    private let ioQueue = DispatchQueue(label: "com.macscp.sftp.io")
    private let stateLock = NSLock()
    private var nextReqID: UInt32 = 1
    private var stderrBuffer = Data()
    private var isClosed = false
    private let chunkSize = 64 * 1024

    public private(set) var serverVersion: UInt32 = 3

    public init(process: Process, stdinPipe: Pipe, stdoutPipe: Pipe, stderrPipe: Pipe) throws {
        self.process = process
        self.stdinPipe = stdinPipe
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe

        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            guard !data.isEmpty else { return }
            self?.stateLock.withLock {
                self?.stderrBuffer.append(data)
            }
        }

        try initializeSubsystem()
    }

    deinit {
        closeSync()
    }

    public func close() async {
        closeSync()
    }

    private func closeSync() {
        let shouldClose = stateLock.withLock { () -> Bool in
            if isClosed { return false }
            isClosed = true
            return true
        }
        guard shouldClose else { return }
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        try? stdinPipe.fileHandleForWriting.close()
        try? stdoutPipe.fileHandleForReading.close()
        if process.isRunning {
            process.terminate()
        }
    }

    private func capturedStderr() -> String {
        let data = stateLock.withLock { stderrBuffer }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    // MARK: - Protocol Handshake & Framing

    private func initializeSubsystem() throws {
        var w = SSHWireWriter()
        w.writeUInt32(3) // SFTP v3
        try sendPacketSync(type: .initMsg, body: w.data)
        let (respType, respBody) = try readPacketSync()
        guard respType == PacketType.version.rawValue else {
            let err = capturedStderr()
            throw SSHTransportError.sftpSubsystemFailed(details: err.isEmpty ? "Unexpected SFTP init reply type \(respType)" : err)
        }
        var r = SSHWireReader(data: respBody)
        serverVersion = try r.readUInt32()
    }

    private func allocateID() -> UInt32 {
        stateLock.withLock {
            let id = nextReqID
            nextReqID &+= 1
            return id
        }
    }

    private func performRequest(type: PacketType, payloadBuilder: (inout SSHWireWriter) -> Void) async throws -> (UInt8, Data) {
        let reqID = allocateID()
        var w = SSHWireWriter()
        w.writeUInt32(reqID)
        payloadBuilder(&w)
        let body = w.data

        return try await withCheckedThrowingContinuation { cont in
            ioQueue.async {
                do {
                    try self.sendPacketSync(type: type, body: body)
                    let (respType, respBody) = try self.readPacketSync()
                    var r = SSHWireReader(data: respBody)
                    let replyID = try r.readUInt32()
                    guard replyID == reqID else {
                        throw SSHTransportError.protocolError(details: "SFTP request ID mismatch (expected \(reqID), got \(replyID))")
                    }
                    cont.resume(returning: (respType, r.readRemaining()))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private func sendPacketSync(type: PacketType, body: Data) throws {
        var frame = Data(capacity: 5 + body.count)
        var lengthBE = UInt32(1 + body.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { frame.append(contentsOf: $0) }
        frame.append(type.rawValue)
        frame.append(body)
        try writeAll(fd: stdinPipe.fileHandleForWriting.fileDescriptor, data: frame)
    }

    private func readPacketSync() throws -> (UInt8, Data) {
        let fd = stdoutPipe.fileHandleForReading.fileDescriptor
        let header = try readExact(fd: fd, count: 4)
        let len = header.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
        guard len >= 1 && len < 16 * 1024 * 1024 else {
            throw SSHTransportError.protocolError(details: "Invalid SFTP packet length: \(len)")
        }
        let payload = try readExact(fd: fd, count: Int(len))
        return (payload[0], Data(payload.dropFirst(1)))
    }

    private func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n <= 0 {
                    let err = capturedStderr()
                    throw SSHTransportError.sftpSubsystemFailed(details: err.isEmpty ? "Broken pipe writing SFTP packet" : err)
                }
                offset += n
            }
        }
    }

    private func readExact(fd: Int32, count: Int) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let n = Darwin.read(fd, &buffer[offset], count - offset)
            if n <= 0 {
                let err = capturedStderr()
                throw SSHTransportError.sftpSubsystemFailed(details: err.isEmpty ? "SFTP stream closed unexpectedly (EOF)" : err)
            }
            offset += n
        }
        return Data(buffer)
    }

    private func checkStatusOK(_ respType: UInt8, _ data: Data) throws {
        guard respType == PacketType.status.rawValue else {
            throw SSHTransportError.protocolError(details: "Expected SFTP_STATUS, got packet \(respType)")
        }
        let (code, msg) = parseStatus(data)
        guard code == StatusCode.ok.rawValue else {
            throw SSHTransportError.protocolError(details: "SFTP error (\(code)): \(msg)")
        }
    }

    private func parseStatus(_ data: Data) -> (UInt32, String) {
        var r = SSHWireReader(data: data)
        let code = (try? r.readUInt32()) ?? StatusCode.failure.rawValue
        let msg = (try? r.readString()) ?? "Unknown SFTP error"
        return (code, msg)
    }

    // MARK: - High-Level SFTP Operations

    public func realPath(_ path: String) async throws -> String {
        let target = path.isEmpty ? "." : path
        let (t, d) = try await performRequest(type: .realpath) { w in
            w.writeString(target)
        }
        guard t == PacketType.name.rawValue else {
            let (code, msg) = parseStatus(d)
            throw SSHTransportError.protocolError(details: "realpath failed (\(code)): \(msg)")
        }
        var r = SSHWireReader(data: d)
        let count = try r.readUInt32()
        guard count >= 1 else { return "/" }
        return try r.readString()
    }

    public func listDirectory(at remotePath: String) async throws -> [RemoteFile] {
        let canonical = (try? await realPath(remotePath)) ?? (remotePath.isEmpty ? "/" : remotePath)

        let (openType, openData) = try await performRequest(type: .opendir) { w in
            w.writeString(canonical)
        }
        guard openType == PacketType.handle.rawValue else {
            let (code, msg) = parseStatus(openData)
            throw SSHTransportError.protocolError(details: "opendir '\(canonical)' failed (\(code)): \(msg)")
        }
        var hr = SSHWireReader(data: openData)
        let handle = try hr.readData()

        defer {
            Task {
                _ = try? await self.performRequest(type: .close) { w in w.writeData(handle) }
            }
        }

        var files: [RemoteFile] = []
        while true {
            let (rt, rd) = try await performRequest(type: .readdir) { w in
                w.writeData(handle)
            }
            if rt == PacketType.status.rawValue {
                let (code, msg) = parseStatus(rd)
                if code == StatusCode.eof.rawValue { break }
                throw SSHTransportError.protocolError(details: "readdir failed (\(code)): \(msg)")
            }
            guard rt == PacketType.name.rawValue else { break }

            var nr = SSHWireReader(data: rd)
            let count = Int(try nr.readUInt32())
            for _ in 0..<count {
                let filename = try nr.readString()
                let longname = try nr.readString()
                let attrs = try parseAttrs(&nr)

                if filename == "." || filename == ".." { continue }
                let fileTypeMask = attrs.permissions & 0o170000
                let isSymlink = (fileTypeMask == 0o120000) || longname.hasPrefix("l")
                let isDir = (fileTypeMask == 0o040000) || longname.hasPrefix("d")
                let (owner, group) = parseOwnerGroup(longname: longname, uid: attrs.uid, gid: attrs.gid)

                files.append(RemoteFile(
                    name: filename,
                    fullPath: joinPath(canonical, filename),
                    isDirectory: isDir,
                    isSymlink: isSymlink,
                    symlinkTarget: parseSymlinkTarget(longname: longname),
                    size: attrs.size,
                    permissions: attrs.permissions & 0o7777,
                    owner: owner,
                    group: group,
                    modifiedAt: attrs.mtime
                ))
            }
        }

        return files.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    public func createDirectory(at remotePath: String) async throws {
        let (t, d) = try await performRequest(type: .mkdir) { w in
            w.writeString(remotePath)
            w.writeUInt32(0) // empty attrs
        }
        try checkStatusOK(t, d)
    }

    public func deleteFile(at remotePath: String) async throws {
        let (t, d) = try await performRequest(type: .remove) { w in
            w.writeString(remotePath)
        }
        try checkStatusOK(t, d)
    }

    public func deleteDirectory(at remotePath: String) async throws {
        let (t, d) = try await performRequest(type: .rmdir) { w in
            w.writeString(remotePath)
        }
        try checkStatusOK(t, d)
    }

    public func deleteRecursively(at remotePath: String, isDirectory: Bool) async throws {
        if !isDirectory {
            try await deleteFile(at: remotePath)
            return
        }
        let children = try await listDirectory(at: remotePath)
        for child in children {
            try await deleteRecursively(at: child.fullPath, isDirectory: child.isDirectory && !child.isSymlink)
        }
        try await deleteDirectory(at: remotePath)
    }

    public func rename(from oldPath: String, to newPath: String) async throws {
        let (t, d) = try await performRequest(type: .rename) { w in
            w.writeString(oldPath)
            w.writeString(newPath)
        }
        try checkStatusOK(t, d)
    }

    public func setPermissions(at remotePath: String, permissions: UInt32) async throws {
        let (t, d) = try await performRequest(type: .setstat) { w in
            w.writeString(remotePath)
            w.writeUInt32(AttrFlags.permissions)
            w.writeUInt32(permissions & 0o7777)
        }
        try checkStatusOK(t, d)
    }

    public func uploadFile(
        localPath: String,
        remotePath: String,
        progress: (@Sendable (UInt64, UInt64) -> Void)?
    ) async throws {
        let localURL = URL(fileURLWithPath: localPath)
        let attrs = try FileManager.default.attributesOfItem(atPath: localPath)
        let totalBytes = (attrs[.size] as? NSNumber)?.uint64Value ?? 0

        let fileHandle = try FileHandle(forReadingFrom: localURL)
        defer { try? fileHandle.close() }

        let (ot, od) = try await performRequest(type: .open) { w in
            w.writeString(remotePath)
            w.writeUInt32(OpenFlags.write | OpenFlags.creat | OpenFlags.trunc)
            w.writeUInt32(0) // empty attrs
        }
        guard ot == PacketType.handle.rawValue else {
            let (code, msg) = parseStatus(od)
            throw SSHTransportError.protocolError(details: "Cannot open remote file '\(remotePath)' for write (\(code)): \(msg)")
        }
        var hr = SSHWireReader(data: od)
        let remoteHandle = try hr.readData()

        do {
            var offset: UInt64 = 0
            while true {
                guard let chunk = try fileHandle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    break
                }
                let (wt, wd) = try await performRequest(type: .write) { w in
                    w.writeData(remoteHandle)
                    w.writeUInt64(offset)
                    w.writeData(chunk)
                }
                try checkStatusOK(wt, wd)
                offset += UInt64(chunk.count)
                progress?(offset, totalBytes)
            }
            if totalBytes == 0 {
                progress?(0, 0)
            }
            _ = try? await performRequest(type: .close) { w in w.writeData(remoteHandle) }
        } catch {
            _ = try? await performRequest(type: .close) { w in w.writeData(remoteHandle) }
            throw error
        }
    }

    public func downloadFile(
        remotePath: String,
        localPath: String,
        progress: (@Sendable (UInt64, UInt64) -> Void)?
    ) async throws {
        let localURL = URL(fileURLWithPath: localPath)
        try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: localPath, contents: nil)
        let localHandle = try FileHandle(forWritingTo: localURL)
        defer { try? localHandle.close() }

        let (ot, od) = try await performRequest(type: .open) { w in
            w.writeString(remotePath)
            w.writeUInt32(OpenFlags.read)
            w.writeUInt32(0)
        }
        guard ot == PacketType.handle.rawValue else {
            let (code, msg) = parseStatus(od)
            throw SSHTransportError.protocolError(details: "Cannot open remote file '\(remotePath)' for read (\(code)): \(msg)")
        }
        var hr = SSHWireReader(data: od)
        let remoteHandle = try hr.readData()

        // Get size via FSTAT
        var totalBytes: UInt64 = 0
        if let (st, sd) = try? await performRequest(type: .fstat, payloadBuilder: { $0.writeData(remoteHandle) }),
           st == PacketType.attrs.rawValue {
            var sr = SSHWireReader(data: sd)
            if let parsed = try? parseAttrs(&sr) {
                totalBytes = parsed.size
            }
        }

        do {
            var offset: UInt64 = 0
            while true {
                let (rt, rd) = try await performRequest(type: .read) { w in
                    w.writeData(remoteHandle)
                    w.writeUInt64(offset)
                    w.writeUInt32(UInt32(chunkSize))
                }
                if rt == PacketType.status.rawValue {
                    let (code, msg) = parseStatus(rd)
                    if code == StatusCode.eof.rawValue { break }
                    throw SSHTransportError.protocolError(details: "SFTP read error (\(code)): \(msg)")
                }
                guard rt == PacketType.data.rawValue else { break }
                var dr = SSHWireReader(data: rd)
                let chunk = try dr.readData()
                if chunk.isEmpty { break }
                try localHandle.write(contentsOf: chunk)
                offset += UInt64(chunk.count)
                progress?(offset, max(totalBytes, offset))
            }
            if totalBytes == 0 && offset == 0 {
                progress?(0, 0)
            }
            _ = try? await performRequest(type: .close) { w in w.writeData(remoteHandle) }
        } catch {
            _ = try? await performRequest(type: .close) { w in w.writeData(remoteHandle) }
            throw error
        }
    }

    // MARK: - Attribute Helpers

    private func parseAttrs(_ r: inout SSHWireReader) throws -> ParsedAttrs {
        let flags = try r.readUInt32()
        var out = ParsedAttrs()
        if (flags & AttrFlags.size) != 0 {
            out.size = try r.readUInt64()
        }
        if (flags & AttrFlags.uidgid) != 0 {
            out.uid = try r.readUInt32()
            out.gid = try r.readUInt32()
        }
        if (flags & AttrFlags.permissions) != 0 {
            out.permissions = try r.readUInt32()
        }
        if (flags & AttrFlags.acmodtime) != 0 {
            _ = try r.readUInt32() // atime
            let mtimeSec = try r.readUInt32()
            out.mtime = Date(timeIntervalSince1970: TimeInterval(mtimeSec))
        }
        if (flags & AttrFlags.extended) != 0 {
            let extCount = Int(try r.readUInt32())
            for _ in 0..<extCount {
                _ = try r.readData()
                _ = try r.readData()
            }
        }
        return out
    }

    private func joinPath(_ base: String, _ name: String) -> String {
        if base == "/" { return "/\(name)" }
        return base.hasSuffix("/") ? "\(base)\(name)" : "\(base)/\(name)"
    }

    private func parseOwnerGroup(longname: String, uid: UInt32?, gid: UInt32?) -> (String, String) {
        let cols = longname.split(separator: " ", omittingEmptySubsequences: true)
        if cols.count >= 4 {
            return (String(cols[2]), String(cols[3]))
        }
        return (uid.map(String.init) ?? "", gid.map(String.init) ?? "")
    }

    private func parseSymlinkTarget(longname: String) -> String? {
        guard let range = longname.range(of: " -> ") else { return nil }
        return String(longname[range.upperBound...])
    }
}
