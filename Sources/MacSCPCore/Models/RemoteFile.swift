import Foundation

public struct RemoteFile: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { fullPath }
    public let name: String
    public let fullPath: String
    public let isDirectory: Bool
    public let isSymlink: Bool
    public let symlinkTarget: String?
    public let size: UInt64
    public let permissions: UInt32
    public let owner: String
    public let group: String
    public let modifiedAt: Date?
    public let isParentEntry: Bool

    public init(
        name: String,
        fullPath: String,
        isDirectory: Bool,
        isSymlink: Bool = false,
        symlinkTarget: String? = nil,
        size: UInt64 = 0,
        permissions: UInt32 = 0o644,
        owner: String = "",
        group: String = "",
        modifiedAt: Date? = nil,
        isParentEntry: Bool = false
    ) {
        self.name = name
        self.fullPath = fullPath
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.symlinkTarget = symlinkTarget
        self.size = size
        self.permissions = permissions
        self.owner = owner
        self.group = group
        self.modifiedAt = modifiedAt
        self.isParentEntry = isParentEntry
    }

    public var isHidden: Bool {
        !isParentEntry && name.hasPrefix(".")
    }

    public var permissionsOctalString: String {
        String(format: "%04o", permissions & 0o7777)
    }

    public var permissionsSymbolicString: String {
        let mode = permissions & 0o777
        let prefix: String
        if isSymlink {
            prefix = "l"
        } else if isDirectory {
            prefix = "d"
        } else {
            prefix = "-"
        }
        let bits: [(UInt32, String)] = [
            (0o400, "r"), (0o200, "w"), (0o100, "x"),
            (0o040, "r"), (0o020, "w"), (0o010, "x"),
            (0o004, "r"), (0o002, "w"), (0o001, "x")
        ]
        return prefix + bits.map { (mode & $0.0) != 0 ? $0.1 : "-" }.joined()
    }

    public var formattedSize: String {
        if isDirectory || isParentEntry { return "" }
        return ByteCountFormatter.string(fromByteCount: Int64(min(size, UInt64(Int64.max))), countStyle: .file)
    }
}
