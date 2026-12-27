import Foundation

/// Protocol abstracting remote file operations so DirectorySyncEngine works with both SFTP and SCP fallback
/// and can be thoroughly unit-tested with mock remote filesystems.
public protocol RemoteFileOperations: Sendable {
    func listDirectory(at remotePath: String) async throws -> [RemoteFile]
    func createDirectory(at remotePath: String) async throws
    func deleteFile(at remotePath: String) async throws
    func deleteDirectory(at remotePath: String) async throws
    func uploadFile(localPath: String, remotePath: String, progress: (@Sendable (UInt64, UInt64) -> Void)?) async throws
    func downloadFile(remotePath: String, localPath: String, progress: (@Sendable (UInt64, UInt64) -> Void)?) async throws
}

public struct SyncTreeEntry: Equatable, Sendable {
    public let relativePath: String
    public let isDirectory: Bool
    public let size: UInt64
    public let modifiedAt: Date?

    public init(relativePath: String, isDirectory: Bool, size: UInt64, modifiedAt: Date?) {
        self.relativePath = relativePath
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedAt = modifiedAt
    }
}

/// Computes and executes directory synchronization plans between local macOS directories and remote SSH servers.
public enum DirectorySyncEngine {
    /// Pure diff computation — fully deterministic and unit-testable.
    public static func computeDiff(
        localEntries: [String: SyncTreeEntry],
        remoteEntries: [String: SyncTreeEntry],
        config: SyncConfiguration
    ) -> [SyncDiffItem] {
        let allPaths = Set(localEntries.keys).union(remoteEntries.keys).sorted()
        var items: [SyncDiffItem] = []

        for relPath in allPaths {
            if shouldExclude(relativePath: relPath, config: config) {
                continue
            }

            let local = localEntries[relPath]
            let remote = remoteEntries[relPath]

            switch (local, remote) {
            case (let l?, nil):
                switch config.direction {
                case .localToRemote, .both:
                    items.append(SyncDiffItem(
                        relativePath: relPath,
                        isDirectory: l.isDirectory,
                        localSize: l.size,
                        remoteSize: nil,
                        localModified: l.modifiedAt,
                        remoteModified: nil,
                        action: l.isDirectory ? .createRemoteDir : .upload,
                        reason: "Missing on remote"
                    ))
                case .remoteToLocal:
                    if config.deleteOrphans {
                        items.append(SyncDiffItem(
                            relativePath: relPath,
                            isDirectory: l.isDirectory,
                            localSize: l.size,
                            remoteSize: nil,
                            localModified: l.modifiedAt,
                            remoteModified: nil,
                            action: .deleteLocal,
                            reason: "Not present on remote"
                        ))
                    }
                }

            case (nil, let r?):
                switch config.direction {
                case .remoteToLocal, .both:
                    items.append(SyncDiffItem(
                        relativePath: relPath,
                        isDirectory: r.isDirectory,
                        localSize: nil,
                        remoteSize: r.size,
                        localModified: nil,
                        remoteModified: r.modifiedAt,
                        action: r.isDirectory ? .createLocalDir : .download,
                        reason: "Missing locally"
                    ))
                case .localToRemote:
                    if config.deleteOrphans {
                        items.append(SyncDiffItem(
                            relativePath: relPath,
                            isDirectory: r.isDirectory,
                            localSize: nil,
                            remoteSize: r.size,
                            localModified: nil,
                            remoteModified: r.modifiedAt,
                            action: .deleteRemote,
                            reason: "Not present locally"
                        ))
                    }
                }

            case (let l?, let r?):
                if l.isDirectory && r.isDirectory {
                    continue
                }
                let sizeDiffers = config.compareSize && (l.size != r.size)
                let (localNewer, remoteNewer) = compareDates(
                    local: l.modifiedAt,
                    remote: r.modifiedAt,
                    tolerance: config.timestampToleranceSeconds
                )

                switch config.direction {
                case .localToRemote:
                    if (config.compareTimestamp && localNewer) || sizeDiffers {
                        items.append(SyncDiffItem(
                            relativePath: relPath,
                            isDirectory: false,
                            localSize: l.size,
                            remoteSize: r.size,
                            localModified: l.modifiedAt,
                            remoteModified: r.modifiedAt,
                            action: .upload,
                            reason: localNewer ? "Local file is newer" : "File size differs"
                        ))
                    }
                case .remoteToLocal:
                    if (config.compareTimestamp && remoteNewer) || sizeDiffers {
                        items.append(SyncDiffItem(
                            relativePath: relPath,
                            isDirectory: false,
                            localSize: l.size,
                            remoteSize: r.size,
                            localModified: l.modifiedAt,
                            remoteModified: r.modifiedAt,
                            action: .download,
                            reason: remoteNewer ? "Remote file is newer" : "File size differs"
                        ))
                    }
                case .both:
                    if localNewer {
                        items.append(SyncDiffItem(
                            relativePath: relPath,
                            isDirectory: false,
                            localSize: l.size,
                            remoteSize: r.size,
                            localModified: l.modifiedAt,
                            remoteModified: r.modifiedAt,
                            action: .upload,
                            reason: "Local file is newer"
                        ))
                    } else if remoteNewer {
                        items.append(SyncDiffItem(
                            relativePath: relPath,
                            isDirectory: false,
                            localSize: l.size,
                            remoteSize: r.size,
                            localModified: l.modifiedAt,
                            remoteModified: r.modifiedAt,
                            action: .download,
                            reason: "Remote file is newer"
                        ))
                    } else if sizeDiffers {
                        items.append(SyncDiffItem(
                            relativePath: relPath,
                            isDirectory: false,
                            localSize: l.size,
                            remoteSize: r.size,
                            localModified: l.modifiedAt,
                            remoteModified: r.modifiedAt,
                            action: .upload,
                            reason: "Size differs (same timestamp)"
                        ))
                    }
                }

            case (nil, nil):
                break
            }
        }

        // Order: create dirs first (shallowest first), then uploads/downloads, then deletions (deepest first)
        return items.sorted { a, b in
            let pa = sortPriority(a.action)
            let pb = sortPriority(b.action)
            if pa != pb { return pa < pb }
            if a.action == .deleteLocal || a.action == .deleteRemote {
                return a.relativePath.count > b.relativePath.count
            }
            return a.relativePath < b.relativePath
        }
    }

    public static func scanLocalTree(rootPath: String, config: SyncConfiguration) throws -> [String: SyncTreeEntry] {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: rootPath).standardizedFileURL
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
            options: config.includeHiddenFiles ? [] : [.skipsHiddenFiles]
        ) else {
            return [:]
        }

        var result: [String: SyncTreeEntry] = [:]
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"

        for case let fileURL as URL in enumerator {
            let fullPath = fileURL.standardizedFileURL.path
            guard fullPath.hasPrefix(rootPrefix) else { continue }
            let relPath = String(fullPath.dropFirst(rootPrefix.count))
            if shouldExclude(relativePath: relPath, config: config) {
                if (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
            let isDir = values?.isDirectory ?? false
            let size = UInt64(max(0, values?.fileSize ?? 0))
            result[relPath] = SyncTreeEntry(
                relativePath: relPath,
                isDirectory: isDir,
                size: isDir ? 0 : size,
                modifiedAt: values?.contentModificationDate
            )
        }
        return result
    }

    public static func scanRemoteTree(
        rootPath: String,
        remote: RemoteFileOperations,
        config: SyncConfiguration
    ) async throws -> [String: SyncTreeEntry] {
        var result: [String: SyncTreeEntry] = [:]
        let normalizedRoot = normalizeRemotePath(rootPath)

        func walk(currentRemote: String, relPrefix: String) async throws {
            let files = try await remote.listDirectory(at: currentRemote)
            for file in files {
                if file.isParentEntry || file.name == "." || file.name == ".." { continue }
                let relPath = relPrefix.isEmpty ? file.name : "\(relPrefix)/\(file.name)"
                if shouldExclude(relativePath: relPath, config: config) { continue }

                result[relPath] = SyncTreeEntry(
                    relativePath: relPath,
                    isDirectory: file.isDirectory,
                    size: file.isDirectory ? 0 : file.size,
                    modifiedAt: file.modifiedAt
                )
                if file.isDirectory && !file.isSymlink {
                    let nextRemote = joinRemotePath(currentRemote, file.name)
                    try await walk(currentRemote: nextRemote, relPrefix: relPath)
                }
            }
        }

        try await walk(currentRemote: normalizedRoot, relPrefix: "")
        return result
    }

    public static func previewSync(
        config: SyncConfiguration,
        remote: RemoteFileOperations
    ) async throws -> [SyncDiffItem] {
        let localTree = try scanLocalTree(rootPath: config.localRoot, config: config)
        let remoteTree = try await scanRemoteTree(rootPath: config.remoteRoot, remote: remote, config: config)
        return computeDiff(localEntries: localTree, remoteEntries: remoteTree, config: config)
    }

    public static func executeSync(
        items: [SyncDiffItem],
        config: SyncConfiguration,
        remote: RemoteFileOperations,
        onItemProgress: (@Sendable (Int, Int, SyncDiffItem) -> Void)? = nil
    ) async -> SyncResult {
        var result = SyncResult()
        let selectedItems = items.filter { $0.selected && $0.action != .skip }
        let total = selectedItems.count
        let fm = FileManager.default

        for (index, item) in selectedItems.enumerated() {
            onItemProgress?(index + 1, total, item)
            let localPath = URL(fileURLWithPath: config.localRoot).appendingPathComponent(item.relativePath).path
            let remotePath = joinRemotePath(normalizeRemotePath(config.remoteRoot), item.relativePath)

            do {
                switch item.action {
                case .createRemoteDir:
                    try await remote.createDirectory(at: remotePath)
                    result.createdDirectoriesCount += 1

                case .createLocalDir:
                    try fm.createDirectory(atPath: localPath, withIntermediateDirectories: true)
                    result.createdDirectoriesCount += 1

                case .upload:
                    try await remote.uploadFile(localPath: localPath, remotePath: remotePath, progress: nil)
                    result.uploadedCount += 1

                case .download:
                    let parent = URL(fileURLWithPath: localPath).deletingLastPathComponent()
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                    try await remote.downloadFile(remotePath: remotePath, localPath: localPath, progress: nil)
                    result.downloadedCount += 1

                case .deleteLocal:
                    if fm.fileExists(atPath: localPath) {
                        try fm.removeItem(atPath: localPath)
                        result.deletedCount += 1
                    }

                case .deleteRemote:
                    if item.isDirectory {
                        try await remote.deleteDirectory(at: remotePath)
                    } else {
                        try await remote.deleteFile(at: remotePath)
                    }
                    result.deletedCount += 1

                case .skip:
                    break
                }
            } catch {
                result.failedItems.append((path: item.relativePath, error: error.localizedDescription))
            }
        }
        return result
    }

    // MARK: - Helpers

    private static func compareDates(local: Date?, remote: Date?, tolerance: TimeInterval) -> (localNewer: Bool, remoteNewer: Bool) {
        guard let l = local, let r = remote else { return (false, false) }
        let diff = l.timeIntervalSince(r)
        if diff > tolerance { return (true, false) }
        if diff < -tolerance { return (false, true) }
        return (false, false)
    }

    private static func sortPriority(_ action: SyncActionType) -> Int {
        switch action {
        case .createLocalDir, .createRemoteDir: return 0
        case .upload, .download: return 1
        case .deleteLocal, .deleteRemote: return 2
        case .skip: return 3
        }
    }

    private static func shouldExclude(relativePath: String, config: SyncConfiguration) -> Bool {
        let components = relativePath.split(separator: "/").map(String.init)
        if !config.includeHiddenFiles {
            if components.contains(where: { $0.hasPrefix(".") }) {
                return true
            }
        }
        for pattern in config.excludePatterns {
            for comp in components {
                if matchesGlob(comp, pattern: pattern) {
                    return true
                }
            }
        }
        return false
    }

    internal static func matchesGlob(_ text: String, pattern: String) -> Bool {
        if pattern == text { return true }
        if pattern.hasPrefix("*") && pattern.hasSuffix("*") && pattern.count >= 2 {
            let mid = String(pattern.dropFirst().dropLast())
            return text.contains(mid)
        }
        if pattern.hasPrefix("*") {
            return text.hasSuffix(String(pattern.dropFirst()))
        }
        if pattern.hasSuffix("*") {
            return text.hasPrefix(String(pattern.dropLast()))
        }
        return false
    }

    private static func normalizeRemotePath(_ path: String) -> String {
        if path.isEmpty { return "/" }
        return path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
    }

    private static func joinRemotePath(_ base: String, _ rel: String) -> String {
        if base == "/" { return "/\(rel)" }
        return "\(base)/\(rel)"
    }
}
