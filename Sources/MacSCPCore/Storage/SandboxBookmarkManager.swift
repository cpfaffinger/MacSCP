import Foundation

/// Persists and restores macOS Security-Scoped Bookmarks (`com.apple.security.files.bookmarks.app-scope`)
/// so user-selected folders (local working directories, SSH key folders) and `.ppk`/OpenSSH key files
/// remain accessible across app launches inside the Mac App Store App Sandbox.
public final class SandboxBookmarkManager: @unchecked Sendable {
    public static let shared = SandboxBookmarkManager()

    private let storageURL: URL
    private let lock = NSLock()
    /// Maps standardized path -> Base64-encoded security-scoped bookmark data.
    private var bookmarks: [String: Data] = [:]
    /// Currently active security-scoped URLs whose `startAccessingSecurityScopedResource()` succeeded.
    private var activeURLs: [String: URL] = [:]

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = appSupport.appendingPathComponent("MacSCP", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.storageURL = dir.appendingPathComponent("bookmarks.json")
        }
        loadFromDisk()
    }

    /// Persists a security-scoped bookmark for a URL just chosen via `NSOpenPanel` / `NSSavePanel`
    /// and immediately starts accessing it.
    @discardableResult
    public func saveBookmark(for url: URL) -> Bool {
        let standardized = url.standardizedFileURL
        let key = standardized.path

        // Try creating a security-scoped bookmark first; fall back to standard bookmark outside sandbox.
        let bookmarkData: Data
        if let scoped = try? standardized.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            bookmarkData = scoped
        } else if let plain = try? standardized.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            bookmarkData = plain
        } else {
            return false
        }

        lock.lock()
        bookmarks[key] = bookmarkData
        if standardized.startAccessingSecurityScopedResource() {
            activeURLs[key] = standardized
        }
        let snapshot = bookmarks
        lock.unlock()

        persist(snapshot)
        return true
    }

    /// Restores and activates all saved security-scoped bookmarks at app startup.
    @discardableResult
    public func restoreAllBookmarks() -> Int {
        lock.lock()
        let saved = bookmarks
        lock.unlock()

        var restoredCount = 0
        var updatedBookmarks = saved
        var changed = false

        for (path, data) in saved {
            var isStale = false
            guard let resolved = try? URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) else {
                continue
            }

            if resolved.startAccessingSecurityScopedResource() {
                lock.withLock {
                    activeURLs[resolved.standardizedFileURL.path] = resolved
                }
                restoredCount += 1
            }

            if isStale, let refreshed = try? resolved.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                updatedBookmarks[path] = refreshed
                changed = true
            }
        }

        if changed {
            lock.withLock { bookmarks = updatedBookmarks }
            persist(updatedBookmarks)
        }
        return restoredCount
    }

    /// Ensures security-scoped access is active for `path` (or its nearest bookmarked ancestor folder).
    /// Returns true if a matching bookmark was activated or already active.
    @discardableResult
    public func ensureAccess(forPath path: String) -> Bool {
        let expanded = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path

        lock.lock()
        if activeURLs.keys.contains(where: { Self.path($0, covers: expanded) }) {
            lock.unlock()
            return true
        }
        // Find the most specific matching saved bookmark (exact match or ancestor directory)
        let candidate = bookmarks
            .filter { Self.path($0.key, covers: expanded) }
            .max(by: { $0.key.count < $1.key.count })
        lock.unlock()

        guard let (key, data) = candidate else { return false }

        var isStale = false
        guard let resolved = try? URL(
            resolvingBookmarkData: data,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return false
        }

        let started = resolved.startAccessingSecurityScopedResource()
        if started {
            lock.withLock {
                activeURLs[resolved.standardizedFileURL.path] = resolved
            }
        }
        if isStale, let refreshed = try? resolved.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            lock.lock()
            bookmarks[key] = refreshed
            let snapshot = bookmarks
            lock.unlock()
            persist(snapshot)
        }
        return started
    }

    public func stopAccessingAll() {
        let urls = lock.withLock { () -> [URL] in
            let all = Array(activeURLs.values)
            activeURLs.removeAll()
            return all
        }
        for url in urls {
            url.stopAccessingSecurityScopedResource()
        }
    }

    public var bookmarkedPaths: [String] {
        lock.withLock { Array(bookmarks.keys).sorted() }
    }

    public func removeAllBookmarks() {
        stopAccessingAll()
        lock.withLock { bookmarks.removeAll() }
        persist([:])
    }

    // MARK: - Helpers

    public static func path(_ root: String, covers target: String) -> Bool {
        if root == target { return true }
        if root == "/" { return target.hasPrefix("/") }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return target.hasPrefix(prefix)
    }

    private func loadFromDisk() {
        guard FileManager.default.fileExists(atPath: storageURL.path),
              let raw = try? Data(contentsOf: storageURL),
              let dict = try? JSONDecoder().decode([String: Data].self, from: raw) else {
            return
        }
        lock.withLock { bookmarks = dict }
    }

    private func persist(_ dict: [String: Data]) {
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let raw = try? JSONEncoder().encode(dict) {
            try? raw.write(to: storageURL, options: .atomic)
        }
    }
}
