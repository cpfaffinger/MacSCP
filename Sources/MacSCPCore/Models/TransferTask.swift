import Foundation

public enum TransferDirection: String, Codable, Sendable {
    case upload
    case download
}

public enum TransferStatus: String, Codable, Sendable, Equatable {
    case pending
    case running
    case completed
    case failed
    case cancelled
}

public struct TransferTask: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let sessionID: UUID
    public let direction: TransferDirection
    public let localPath: String
    public let remotePath: String
    public let fileName: String
    public var totalBytes: UInt64
    public var transferredBytes: UInt64
    public var status: TransferStatus
    public var errorMessage: String?
    public let createdAt: Date
    public var startedAt: Date?
    public var finishedAt: Date?
    public var usedProtocol: String

    public init(
        id: UUID = UUID(),
        sessionID: UUID,
        direction: TransferDirection,
        localPath: String,
        remotePath: String,
        totalBytes: UInt64 = 0,
        transferredBytes: UInt64 = 0,
        status: TransferStatus = .pending,
        errorMessage: String? = nil,
        usedProtocol: String = "SFTP"
    ) {
        self.id = id
        self.sessionID = sessionID
        self.direction = direction
        self.localPath = localPath
        self.remotePath = remotePath
        self.fileName = URL(fileURLWithPath: direction == .upload ? localPath : remotePath).lastPathComponent
        self.totalBytes = totalBytes
        self.transferredBytes = transferredBytes
        self.status = status
        self.errorMessage = errorMessage
        self.createdAt = Date()
        self.usedProtocol = usedProtocol
    }

    public var progress: Double {
        guard totalBytes > 0 else { return status == .completed ? 1.0 : 0.0 }
        return min(1.0, Double(transferredBytes) / Double(totalBytes))
    }

    public var bytesPerSecond: Double {
        guard let startedAt else { return 0 }
        let end = finishedAt ?? Date()
        let elapsed = max(0.05, end.timeIntervalSince(startedAt))
        return Double(transferredBytes) / elapsed
    }
}
