import Foundation

public struct PathMigrationRule: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public var windowsBasePath: String
    public var macTargetPath: String

    public init(windowsBasePath: String, macTargetPath: String) {
        self.windowsBasePath = windowsBasePath
        self.macTargetPath = macTargetPath
    }
}

public struct KeyPathVerification: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let sessionName: String
    public let folder: String
    public let originalPath: String
    public let migratedPath: String
    public let existsOnDisk: Bool

    public init(
        id: UUID,
        sessionName: String,
        folder: String,
        originalPath: String,
        migratedPath: String,
        existsOnDisk: Bool
    ) {
        self.id = id
        self.sessionName = sessionName
        self.folder = folder
        self.originalPath = originalPath
        self.migratedPath = migratedPath
        self.existsOnDisk = existsOnDisk
    }
}

/// Detects common Windows base directories in imported WinSCP/PuTTY sessions and migrates
/// PPK/OpenSSH key paths and local directories to macOS paths with live file verification.
public enum PathMigrationEngine {

    /// Detects the longest common parent directory across a list of Windows or POSIX paths.
    public static func detectCommonBaseFolder(from paths: [String]) -> String? {
        let dirComponentsList: [[String]] = paths.compactMap { raw in
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return nil }
            let normalized = cleaned.replacingOccurrences(of: "\\", with: "/")
            var comps = normalized.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard comps.count >= 2 else { return nil }
            // Drop the filename itself to keep directory components
            comps.removeLast()
            return comps
        }

        guard let first = dirComponentsList.first else { return nil }
        var common = first

        for comps in dirComponentsList.dropFirst() {
            var matched: [String] = []
            for (a, b) in zip(common, comps) {
                if a.lowercased() == b.lowercased() {
                    matched.append(a)
                } else {
                    break
                }
            }
            common = matched
            if common.isEmpty { break }
        }

        guard !common.isEmpty else { return nil }
        // Preserve Windows backslash notation if it starts with a drive letter like "C:"
        if common[0].hasSuffix(":") {
            return common.joined(separator: "\\")
        }
        return "/" + common.joined(separator: "/")
    }

    /// Tries to find a matching macOS folder for a detected Windows base path
    /// (e.g. `C:\Users\cp\OneDrive\SSH Keys` -> `~/Library/CloudStorage/OneDrive-Persönlich/SSH Keys`).
    public static func suggestMacTargetFolder(
        forWindowsBase windowsBase: String,
        sourceFileURL: URL? = nil
    ) -> String {
        let normalized = windowsBase.replacingOccurrences(of: "\\", with: "/")
        let comps = normalized.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let tail1 = comps.last ?? ""
        let tail2 = comps.count >= 2 ? "\(comps[comps.count - 2])/\(tail1)" : tail1

        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        var candidates: [URL] = []

        // 1. Check sibling/ancestor of the imported WinSCP.ini file itself (often both live in OneDrive!)
        if let sourceDir = sourceFileURL?.deletingLastPathComponent() {
            if !tail1.isEmpty {
                candidates.append(sourceDir.appendingPathComponent(tail1))
                candidates.append(sourceDir.deletingLastPathComponent().appendingPathComponent(tail1))
            }
        }

        // 2. Check macOS CloudStorage (OneDrive, iCloud, Dropbox, Google Drive)
        let cloudStorage = home.appendingPathComponent("Library/CloudStorage")
        if let cloudDirs = try? fm.contentsOfDirectory(at: cloudStorage, includingPropertiesForKeys: nil) {
            for dir in cloudDirs {
                if !tail1.isEmpty {
                    candidates.append(dir.appendingPathComponent(tail1))
                    candidates.append(dir.appendingPathComponent("Documents").appendingPathComponent(tail1))
                    candidates.append(dir.appendingPathComponent("Dokumente").appendingPathComponent(tail1))
                }
                if !tail2.isEmpty && tail2 != tail1 {
                    candidates.append(dir.appendingPathComponent(tail2))
                }
            }
        }

        // 3. Check standard macOS home locations
        if !tail1.isEmpty {
            candidates.append(home.appendingPathComponent(tail1))
            candidates.append(home.appendingPathComponent("Documents").appendingPathComponent(tail1))
            candidates.append(home.appendingPathComponent(".ssh").appendingPathComponent(tail1))
        }
        candidates.append(home.appendingPathComponent(".ssh"))

        for candidate in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                return candidate.path
            }
        }

        return home.appendingPathComponent(".ssh").path
    }

    /// Rewrites a single Windows or POSIX path using a base-folder replacement rule.
    public static func migratePath(
        _ original: String,
        windowsBase: String,
        macTarget: String
    ) -> String {
        let trimmedOrig = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOrig.isEmpty else { return "" }

        let normOrig = trimmedOrig.replacingOccurrences(of: "\\", with: "/")
        let normBase = windowsBase
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        let cleanTarget = (macTarget.trimmingCharacters(in: .whitespacesAndNewlines) as NSString)
            .expandingTildeInPath
            .replacingOccurrences(of: "\\", with: "/")

        guard !normBase.isEmpty, !cleanTarget.isEmpty else {
            return normOrig
        }

        let normOrigTrimmed = normOrig.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if normOrigTrimmed.lowercased() == normBase.lowercased() {
            return cleanTarget
        }

        let baseWithSlash = normBase.lowercased() + "/"
        if normOrigTrimmed.lowercased().hasPrefix(baseWithSlash) {
            let rel = String(normOrigTrimmed.dropFirst(baseWithSlash.count))
            let targetTrimmed = cleanTarget.hasSuffix("/") ? String(cleanTarget.dropLast()) : cleanTarget
            return "\(targetTrimmed)/\(rel)"
        }

        // Fallback: if filename directly exists in macTarget
        let fileName = (normOrig as NSString).lastPathComponent
        let targetTrimmed = cleanTarget.hasSuffix("/") ? String(cleanTarget.dropLast()) : cleanTarget
        let directCandidate = "\(targetTrimmed)/\(fileName)"
        if FileManager.default.fileExists(atPath: directCandidate) {
            return directCandidate
        }

        return normOrig
    }

    /// Applies key path and optional local-directory migration across all imported sessions.
    public static func applyMigration(
        to sessions: [SessionProfile],
        keyWindowsBase: String,
        keyMacTarget: String,
        resetWindowsLocalDirsToHome: Bool = true
    ) -> [SessionProfile] {
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        return sessions.map { session in
            var copy = session
            if let keyPath = copy.privateKeyPath, !keyPath.isEmpty {
                copy.privateKeyPath = migratePath(keyPath, windowsBase: keyWindowsBase, macTarget: keyMacTarget)
            }
            if resetWindowsLocalDirsToHome && isWindowsPath(copy.localStartDirectory) {
                copy.localStartDirectory = homePath
            }
            return copy
        }
    }

    public static func verifyKeyPaths(
        originalSessions: [SessionProfile],
        keyWindowsBase: String,
        keyMacTarget: String
    ) -> [KeyPathVerification] {
        let fm = FileManager.default
        return originalSessions.compactMap { session in
            guard let orig = session.privateKeyPath, !orig.isEmpty else { return nil }
            let migrated = migratePath(orig, windowsBase: keyWindowsBase, macTarget: keyMacTarget)
            let exists = fm.fileExists(atPath: (migrated as NSString).expandingTildeInPath)
            return KeyPathVerification(
                id: session.id,
                sessionName: session.name,
                folder: session.folder,
                originalPath: orig,
                migratedPath: migrated,
                existsOnDisk: exists
            )
        }
    }

    public static func isWindowsPath(_ path: String) -> Bool {
        let s = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.contains("\\") { return true }
        if s.count >= 2, s[s.index(s.startIndex, offsetBy: 1)] == ":" { return true }
        return false
    }
}
