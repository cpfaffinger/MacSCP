import Foundation
import NIO
import Citadel

/// High-level SFTP service implementing `RemoteFileOperations` with streaming progress and chmod/stat/rename.
public final class SFTPService: RemoteFileOperations, @unchecked Sendable {
    private let sftp: SFTPClient
    private let chunkSize: Int = 64 * 1024

    public init(sftp: SFTPClient) {
        self.sftp = sftp
    }

    public func close() async {
        try? await sftp.close()
    }

    public func realPath(_ path: String) async throws -> String {
        try await sftp.getRealPath(atPath: path.isEmpty ? "." : path)
    }

    public func listDirectory(at remotePath: String) async throws -> [RemoteFile] {
        let normalized = remotePath.isEmpty ? "." : remotePath
        let canonical = (try? await sftp.getRealPath(atPath: normalized)) ?? normalized
        let batches = try await sftp.listDirectory(atPath: canonical)

        var files: [RemoteFile] = []
        for batch in batches {
            for comp in batch.components {
                if comp.filename == "." || comp.filename == ".." { continue }
                let fullPath = joinPath(canonical, comp.filename)
                let attrs = comp.attributes
                let perm = attrs.permissions ?? 0
                let fileTypeMask = perm & 0o170000
                let isSymlink = (fileTypeMask == 0o120000) || comp.longname.hasPrefix("l")
                let isDir = (fileTypeMask == 0o040000) || comp.longname.hasPrefix("d")

                let (owner, group) = parseOwnerGroup(fromLongname: comp.longname, uidgid: attrs.uidgid)

                files.append(RemoteFile(
                    name: comp.filename,
                    fullPath: fullPath,
                    isDirectory: isDir,
                    isSymlink: isSymlink,
                    symlinkTarget: parseSymlinkTarget(fromLongname: comp.longname),
                    size: attrs.size ?? 0,
                    permissions: perm & 0o7777,
                    owner: owner,
                    group: group,
                    modifiedAt: attrs.accessModificationTime?.modificationTime
                ))
            }
        }
        return files.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    public func createDirectory(at remotePath: String) async throws {
        try await sftp.createDirectory(atPath: remotePath)
    }

    public func deleteFile(at remotePath: String) async throws {
        try await sftp.remove(at: remotePath)
    }

    public func deleteDirectory(at remotePath: String) async throws {
        try await sftp.rmdir(at: remotePath)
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
        try await sftp.rename(at: oldPath, to: newPath)
    }

    public func setPermissions(at remotePath: String, permissions: UInt32) async throws {
        var attrs = SFTPFileAttributes()
        attrs.permissions = permissions
        try await sftp.setAttributes(at: remotePath, to: attrs)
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

        let remoteFile = try await sftp.openFile(
            filePath: remotePath,
            flags: [.write, .create, .truncate]
        )
        do {
            var offset: UInt64 = 0
            while true {
                guard let chunk = try fileHandle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    break
                }
                var buf = ByteBufferAllocator().buffer(capacity: chunk.count)
                buf.writeBytes(chunk)
                try await remoteFile.write(buf, at: offset)
                offset += UInt64(chunk.count)
                progress?(offset, totalBytes)
            }
            if totalBytes == 0 {
                progress?(0, 0)
            }
            try await remoteFile.close()
        } catch {
            try? await remoteFile.close()
            throw error
        }
    }

    public func downloadFile(
        remotePath: String,
        localPath: String,
        progress: (@Sendable (UInt64, UInt64) -> Void)?
    ) async throws {
        let localURL = URL(fileURLWithPath: localPath)
        let parentDir = localURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: localPath, contents: nil)

        let localHandle = try FileHandle(forWritingTo: localURL)
        defer { try? localHandle.close() }

        let remoteFile = try await sftp.openFile(filePath: remotePath, flags: .read)
        do {
            let remoteAttrs = try? await remoteFile.readAttributes()
            let totalBytes = remoteAttrs?.size ?? 0

            var offset: UInt64 = 0
            while true {
                let buf = try await remoteFile.read(from: offset, length: UInt32(chunkSize))
                if buf.readableBytes == 0 {
                    break
                }
                let data = Data(buf.readableBytesView)
                try localHandle.write(contentsOf: data)
                offset += UInt64(data.count)
                progress?(offset, max(totalBytes, offset))
            }
            if totalBytes == 0 && offset == 0 {
                progress?(0, 0)
            }
            try await remoteFile.close()
        } catch {
            try? await remoteFile.close()
            throw error
        }
    }

    // MARK: - Helpers

    private func joinPath(_ base: String, _ name: String) -> String {
        if base == "/" { return "/\(name)" }
        return base.hasSuffix("/") ? "\(base)\(name)" : "\(base)/\(name)"
    }

    private func parseOwnerGroup(fromLongname longname: String, uidgid: SFTPFileAttributes.UserGroupId?) -> (String, String) {
        let cols = longname.split(separator: " ", omittingEmptySubsequences: true)
        if cols.count >= 4 {
            return (String(cols[2]), String(cols[3]))
        }
        if let uidgid {
            return ("\(uidgid.userId)", "\(uidgid.groupId)")
        }
        return ("", "")
    }

    private func parseSymlinkTarget(fromLongname longname: String) -> String? {
        guard let range = longname.range(of: " -> ") else { return nil }
        return String(longname[range.upperBound...])
    }
}
