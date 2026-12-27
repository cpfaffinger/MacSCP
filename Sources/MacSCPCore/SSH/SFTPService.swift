import Foundation
import CSSH2

/// High-level in-process SFTP v3 service backed directly by embedded `libssh2` (`CSSH2`).
/// Serializes all SFTP channel operations on a dedicated queue so transfers and directory listings
/// are completely thread-safe with zero external CLI processes.
public final class SFTPService: RemoteFileOperations, @unchecked Sendable {
    private let client: EmbeddedSSHClient
    private let queue = DispatchQueue(label: "com.macscp.libssh2.sftp", qos: .userInitiated)
    private var sftpHandle: OpaquePointer?
    private let chunkSize: Int = 64 * 1024

    public init(client: EmbeddedSSHClient) throws {
        self.client = client
        let handle: OpaquePointer = try client.withLockedSession { sess in
            guard let sftp = libssh2_sftp_init(sess) else {
                let code = libssh2_session_last_errno(sess)
                let msg = EmbeddedSSHClient.sessionErrorMessage(sess, fallbackCode: code)
                throw SSHTransportError.sftpSubsystemFailed(details: "\(msg) (code \(code))")
            }
            return sftp
        }
        self.sftpHandle = handle
    }

    deinit {
        closeSync()
    }

    public func close() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async {
                self.closeSync()
                cont.resume()
            }
        }
    }

    private func closeSync() {
        guard let sftp = sftpHandle else { return }
        sftpHandle = nil
        _ = try? client.withLockedSession { _ in
            _ = libssh2_sftp_shutdown(sftp)
        }
    }

    // MARK: - RemoteFileOperations

    public func realPath(_ path: String) async throws -> String {
        let target = path.isEmpty ? "." : path
        return try await runSFTP { sftp, sess in
            var buf = [CChar](repeating: 0, count: 4096)
            let rc = target.withCString { cPath in
                libssh2_sftp_symlink_ex(
                    sftp,
                    cPath,
                    UInt32(target.utf8.count),
                    &buf,
                    UInt32(buf.count - 1),
                    LIBSSH2_SFTP_REALPATH
                )
            }
            guard rc >= 0 else {
                throw Self.makeSFTPError(sftp: sftp, sess: sess, rc: rc, context: "realpath \(target)")
            }
            return String(cString: buf)
        }
    }

    public func listDirectory(at remotePath: String) async throws -> [RemoteFile] {
        let normalized = remotePath.isEmpty ? "." : remotePath
        let canonical = (try? await realPath(normalized)) ?? normalized

        return try await runSFTP { sftp, sess in
            guard let dirHandle = canonical.withCString({ cPath in
                libssh2_sftp_open_ex(
                    sftp,
                    cPath,
                    UInt32(canonical.utf8.count),
                    0,
                    0,
                    LIBSSH2_SFTP_OPENDIR
                )
            }) else {
                let rc = libssh2_session_last_errno(sess)
                throw Self.makeSFTPError(sftp: sftp, sess: sess, rc: rc, context: "opendir \(canonical)")
            }
            defer { _ = libssh2_sftp_close_handle(dirHandle) }

            var files: [RemoteFile] = []
            var nameBuf = [CChar](repeating: 0, count: 4096)
            var longBuf = [CChar](repeating: 0, count: 4096)
            var attrs = LIBSSH2_SFTP_ATTRIBUTES()

            while true {
                attrs = LIBSSH2_SFTP_ATTRIBUTES()
                let rc = libssh2_sftp_readdir_ex(
                    dirHandle,
                    &nameBuf,
                    nameBuf.count - 1,
                    &longBuf,
                    longBuf.count - 1,
                    &attrs
                )
                if rc == 0 { break }
                if rc < 0 {
                    throw Self.makeSFTPError(sftp: sftp, sess: sess, rc: rc, context: "readdir \(canonical)")
                }

                let name = Self.decodeCBuffer(nameBuf, length: Int(rc))
                if name == "." || name == ".." { continue }

                let longentry = String(cString: longBuf)
                let hasPerms = (attrs.flags & UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS)) != 0
                let rawPerm = hasPerms ? UInt32(attrs.permissions) : 0
                let fileTypeMask = rawPerm & 0o170000
                let isSymlink = (fileTypeMask == 0o120000) || longentry.hasPrefix("l")
                let isDir = (fileTypeMask == 0o040000) || longentry.hasPrefix("d")

                let (owner, group) = Self.parseOwnerGroup(fromLongname: longentry, attrs: attrs)
                let size = (attrs.flags & UInt(LIBSSH2_SFTP_ATTR_SIZE)) != 0 ? UInt64(attrs.filesize) : 0
                let modDate: Date? = (attrs.flags & UInt(LIBSSH2_SFTP_ATTR_ACMODTIME)) != 0
                    ? Date(timeIntervalSince1970: TimeInterval(attrs.mtime))
                    : nil

                files.append(RemoteFile(
                    name: name,
                    fullPath: Self.joinPath(canonical, name),
                    isDirectory: isDir,
                    isSymlink: isSymlink,
                    symlinkTarget: Self.parseSymlinkTarget(fromLongname: longentry),
                    size: size,
                    permissions: rawPerm & 0o7777,
                    owner: owner,
                    group: group,
                    modifiedAt: modDate
                ))
            }

            return files.sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
        }
    }

    public func createDirectory(at remotePath: String) async throws {
        try await runSFTP { sftp, sess in
            let rc = remotePath.withCString { cPath in
                libssh2_sftp_mkdir_ex(sftp, cPath, UInt32(remotePath.utf8.count), 0o755)
            }
            guard rc == 0 else {
                throw Self.makeSFTPError(sftp: sftp, sess: sess, rc: rc, context: "mkdir \(remotePath)")
            }
        }
    }

    public func deleteFile(at remotePath: String) async throws {
        try await runSFTP { sftp, sess in
            let rc = remotePath.withCString { cPath in
                libssh2_sftp_unlink_ex(sftp, cPath, UInt32(remotePath.utf8.count))
            }
            guard rc == 0 else {
                throw Self.makeSFTPError(sftp: sftp, sess: sess, rc: rc, context: "unlink \(remotePath)")
            }
        }
    }

    public func deleteDirectory(at remotePath: String) async throws {
        try await runSFTP { sftp, sess in
            let rc = remotePath.withCString { cPath in
                libssh2_sftp_rmdir_ex(sftp, cPath, UInt32(remotePath.utf8.count))
            }
            guard rc == 0 else {
                throw Self.makeSFTPError(sftp: sftp, sess: sess, rc: rc, context: "rmdir \(remotePath)")
            }
        }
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
        try await runSFTP { sftp, sess in
            let posixRC = oldPath.withCString { cOld in
                newPath.withCString { cNew in
                    libssh2_sftp_posix_rename_ex(
                        sftp,
                        cOld,
                        oldPath.utf8.count,
                        cNew,
                        newPath.utf8.count
                    )
                }
            }
            if posixRC == 0 { return }

            let flags = Int(LIBSSH2_SFTP_RENAME_OVERWRITE | LIBSSH2_SFTP_RENAME_ATOMIC | LIBSSH2_SFTP_RENAME_NATIVE)
            let rc = oldPath.withCString { cOld in
                newPath.withCString { cNew in
                    libssh2_sftp_rename_ex(
                        sftp,
                        cOld,
                        UInt32(oldPath.utf8.count),
                        cNew,
                        UInt32(newPath.utf8.count),
                        flags
                    )
                }
            }
            guard rc == 0 else {
                throw Self.makeSFTPError(sftp: sftp, sess: sess, rc: rc, context: "rename \(oldPath) -> \(newPath)")
            }
        }
    }

    public func setPermissions(at remotePath: String, permissions: UInt32) async throws {
        try await runSFTP { sftp, sess in
            var attrs = LIBSSH2_SFTP_ATTRIBUTES()
            attrs.flags = UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS)
            attrs.permissions = UInt(permissions & 0o7777)

            let rc = remotePath.withCString { cPath in
                libssh2_sftp_stat_ex(
                    sftp,
                    cPath,
                    UInt32(remotePath.utf8.count),
                    LIBSSH2_SFTP_SETSTAT,
                    &attrs
                )
            }
            guard rc == 0 else {
                throw Self.makeSFTPError(sftp: sftp, sess: sess, rc: rc, context: "chmod \(remotePath)")
            }
        }
    }

    public func uploadFile(
        localPath: String,
        remotePath: String,
        progress: (@Sendable (UInt64, UInt64) -> Void)?
    ) async throws {
        let localURL = URL(fileURLWithPath: localPath)
        let localAttrs = try FileManager.default.attributesOfItem(atPath: localPath)
        let totalBytes = (localAttrs[.size] as? NSNumber)?.uint64Value ?? 0
        let localMode = (localAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
        let createMode = (localMode & 0o777) == 0 ? 0o644 : (localMode & 0o777)

        try await runSFTP { sftp, sess in
            let fileHandle = try FileHandle(forReadingFrom: localURL)
            defer { try? fileHandle.close() }

            let openFlags = UInt(LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT | LIBSSH2_FXF_TRUNC)
            guard let remoteHandle = remotePath.withCString({ cPath in
                libssh2_sftp_open_ex(
                    sftp,
                    cPath,
                    UInt32(remotePath.utf8.count),
                    openFlags,
                    createMode,
                    LIBSSH2_SFTP_OPENFILE
                )
            }) else {
                let rc = libssh2_session_last_errno(sess)
                throw Self.makeSFTPError(sftp: sftp, sess: sess, rc: rc, context: "open for write \(remotePath)")
            }
            defer { _ = libssh2_sftp_close_handle(remoteHandle) }

            var offset: UInt64 = 0
            while true {
                guard let chunk = try fileHandle.read(upToCount: self.chunkSize), !chunk.isEmpty else {
                    break
                }
                try chunk.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                    var written = 0
                    while written < chunk.count {
                        let n = libssh2_sftp_write(remoteHandle, base.advanced(by: written), chunk.count - written)
                        if n < 0 {
                            throw Self.makeSFTPError(sftp: sftp, sess: sess, rc: Int32(n), context: "write \(remotePath)")
                        }
                        if n == 0 {
                            throw SSHTransportError.protocolError(details: "SFTP write returned 0 bytes for \(remotePath).")
                        }
                        written += n
                    }
                }
                offset += UInt64(chunk.count)
                progress?(offset, totalBytes)
            }

            if totalBytes == 0 {
                progress?(0, 0)
            }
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

        try await runSFTP { sftp, sess in
            let localHandle = try FileHandle(forWritingTo: localURL)
            defer { try? localHandle.close() }

            guard let remoteHandle = remotePath.withCString({ cPath in
                libssh2_sftp_open_ex(
                    sftp,
                    cPath,
                    UInt32(remotePath.utf8.count),
                    UInt(LIBSSH2_FXF_READ),
                    0,
                    LIBSSH2_SFTP_OPENFILE
                )
            }) else {
                let rc = libssh2_session_last_errno(sess)
                throw Self.makeSFTPError(sftp: sftp, sess: sess, rc: rc, context: "open for read \(remotePath)")
            }
            defer { _ = libssh2_sftp_close_handle(remoteHandle) }

            var attrs = LIBSSH2_SFTP_ATTRIBUTES()
            let totalBytes: UInt64
            if libssh2_sftp_fstat_ex(remoteHandle, &attrs, 0) == 0,
               (attrs.flags & UInt(LIBSSH2_SFTP_ATTR_SIZE)) != 0 {
                totalBytes = UInt64(attrs.filesize)
            } else {
                totalBytes = 0
            }

            var buf = [CChar](repeating: 0, count: self.chunkSize)
            var offset: UInt64 = 0
            while true {
                let n = libssh2_sftp_read(remoteHandle, &buf, buf.count)
                if n == 0 { break }
                if n < 0 {
                    throw Self.makeSFTPError(sftp: sftp, sess: sess, rc: Int32(n), context: "read \(remotePath)")
                }
                let data = buf.withUnsafeBytes { raw in
                    Data(bytes: raw.baseAddress!, count: n)
                }
                try localHandle.write(contentsOf: data)
                offset += UInt64(n)
                progress?(offset, max(totalBytes, offset))
            }

            if totalBytes == 0 && offset == 0 {
                progress?(0, 0)
            }
        }
    }

    // MARK: - Execution & Helpers

    private func runSFTP<T: Sendable>(_ work: @escaping @Sendable (OpaquePointer, OpaquePointer) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do {
                    guard let sftp = self.sftpHandle else {
                        throw SSHTransportError.disconnected
                    }
                    let result = try self.client.withLockedSession { sess in
                        try work(sftp, sess)
                    }
                    cont.resume(returning: result)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private static func makeSFTPError(sftp: OpaquePointer, sess: OpaquePointer, rc: Int32, context: String) -> Error {
        if rc == LIBSSH2_ERROR_SFTP_PROTOCOL || libssh2_session_last_errno(sess) == LIBSSH2_ERROR_SFTP_PROTOCOL {
            let fx = libssh2_sftp_last_error(sftp)
            return SSHTransportError.sftpStatusError(code: UInt32(fx), message: "\(sftpStatusMessage(fx)) (\(context))")
        }
        let msg = EmbeddedSSHClient.sessionErrorMessage(sess, fallbackCode: rc)
        return SSHTransportError.libssh2Error(code: rc, message: "\(msg) (\(context))")
    }

    private static func sftpStatusMessage(_ code: UInt) -> String {
        switch code {
        case UInt(LIBSSH2_FX_OK): return "OK"
        case UInt(LIBSSH2_FX_EOF): return "End of file"
        case UInt(LIBSSH2_FX_NO_SUCH_FILE): return "No such file or directory"
        case UInt(LIBSSH2_FX_PERMISSION_DENIED): return "Permission denied"
        case UInt(LIBSSH2_FX_FAILURE): return "Server reported general SFTP failure"
        case UInt(LIBSSH2_FX_BAD_MESSAGE): return "Bad SFTP message"
        case UInt(LIBSSH2_FX_NO_CONNECTION): return "No SFTP connection"
        case UInt(LIBSSH2_FX_CONNECTION_LOST): return "SFTP connection lost"
        case UInt(LIBSSH2_FX_OP_UNSUPPORTED): return "Operation unsupported by server"
        case UInt(LIBSSH2_FX_INVALID_HANDLE): return "Invalid file handle"
        case UInt(LIBSSH2_FX_NO_SUCH_PATH): return "No such path"
        case UInt(LIBSSH2_FX_FILE_ALREADY_EXISTS): return "File already exists"
        case UInt(LIBSSH2_FX_WRITE_PROTECT): return "Filesystem is write-protected"
        case UInt(LIBSSH2_FX_NO_SPACE_ON_FILESYSTEM): return "No space left on remote filesystem"
        case UInt(LIBSSH2_FX_QUOTA_EXCEEDED): return "Disk quota exceeded"
        case UInt(LIBSSH2_FX_DIR_NOT_EMPTY): return "Directory not empty"
        case UInt(LIBSSH2_FX_NOT_A_DIRECTORY): return "Not a directory"
        case UInt(LIBSSH2_FX_INVALID_FILENAME): return "Invalid filename"
        case UInt(LIBSSH2_FX_LINK_LOOP): return "Too many levels of symbolic links"
        default: return "SFTP status \(code)"
        }
    }

    private static func decodeCBuffer(_ buf: [CChar], length: Int) -> String {
        guard length > 0 else { return "" }
        return buf.withUnsafeBytes { raw in
            let bytes = raw.prefix(length)
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    private static func joinPath(_ base: String, _ name: String) -> String {
        if base == "/" { return "/\(name)" }
        return base.hasSuffix("/") ? "\(base)\(name)" : "\(base)/\(name)"
    }

    private static func parseOwnerGroup(fromLongname longname: String, attrs: LIBSSH2_SFTP_ATTRIBUTES) -> (String, String) {
        let cols = longname.split(separator: " ", omittingEmptySubsequences: true)
        if cols.count >= 4 {
            return (String(cols[2]), String(cols[3]))
        }
        if (attrs.flags & UInt(LIBSSH2_SFTP_ATTR_UIDGID)) != 0 {
            return ("\(attrs.uid)", "\(attrs.gid)")
        }
        return ("", "")
    }

    private static func parseSymlinkTarget(fromLongname longname: String) -> String? {
        guard let range = longname.range(of: " -> ") else { return nil }
        return String(longname[range.upperBound...])
    }
}
