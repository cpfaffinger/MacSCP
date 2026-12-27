import Foundation

public enum SyncDirection: String, CaseIterable, Codable, Identifiable, Sendable {
    case localToRemote
    case remoteToLocal
    case both

    public var id: String { rawValue }
}

public enum SyncActionType: String, Codable, Sendable, Equatable {
    case upload
    case download
    case createRemoteDir
    case createLocalDir
    case deleteLocal
    case deleteRemote
    case skip
}

public struct SyncConfiguration: Equatable, Sendable {
    public var localRoot: String
    public var remoteRoot: String
    public var direction: SyncDirection
    public var deleteOrphans: Bool
    public var compareSize: Bool
    public var compareTimestamp: Bool
    public var timestampToleranceSeconds: TimeInterval
    public var includeHiddenFiles: Bool
    public var excludePatterns: [String]

    public init(
        localRoot: String,
        remoteRoot: String,
        direction: SyncDirection = .localToRemote,
        deleteOrphans: Bool = false,
        compareSize: Bool = true,
        compareTimestamp: Bool = true,
        timestampToleranceSeconds: TimeInterval = 2.0,
        includeHiddenFiles: Bool = false,
        excludePatterns: [String] = [".DS_Store", "._*", ".git"]
    ) {
        self.localRoot = localRoot
        self.remoteRoot = remoteRoot
        self.direction = direction
        self.deleteOrphans = deleteOrphans
        self.compareSize = compareSize
        self.compareTimestamp = compareTimestamp
        self.timestampToleranceSeconds = timestampToleranceSeconds
        self.includeHiddenFiles = includeHiddenFiles
        self.excludePatterns = excludePatterns
    }
}

public struct SyncDiffItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let relativePath: String
    public let isDirectory: Bool
    public let localSize: UInt64?
    public let remoteSize: UInt64?
    public let localModified: Date?
    public let remoteModified: Date?
    public var action: SyncActionType
    public var selected: Bool
    public let reason: String

    public init(
        id: UUID = UUID(),
        relativePath: String,
        isDirectory: Bool,
        localSize: UInt64? = nil,
        remoteSize: UInt64? = nil,
        localModified: Date? = nil,
        remoteModified: Date? = nil,
        action: SyncActionType,
        selected: Bool = true,
        reason: String
    ) {
        self.id = id
        self.relativePath = relativePath
        self.isDirectory = isDirectory
        self.localSize = localSize
        self.remoteSize = remoteSize
        self.localModified = localModified
        self.remoteModified = remoteModified
        self.action = action
        self.selected = selected
        self.reason = reason
    }
}

public struct SyncResult: Equatable, Sendable {
    public var uploadedCount: Int = 0
    public var downloadedCount: Int = 0
    public var deletedCount: Int = 0
    public var createdDirectoriesCount: Int = 0
    public var failedItems: [(path: String, error: String)] = []

    public init() {}

    public static func == (lhs: SyncResult, rhs: SyncResult) -> Bool {
        lhs.uploadedCount == rhs.uploadedCount &&
        lhs.downloadedCount == rhs.downloadedCount &&
        lhs.deletedCount == rhs.deletedCount &&
        lhs.createdDirectoriesCount == rhs.createdDirectoriesCount &&
        lhs.failedItems.count == rhs.failedItems.count
    }
}
