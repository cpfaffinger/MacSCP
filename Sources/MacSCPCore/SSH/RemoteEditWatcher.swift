import Foundation

/// Watches locally opened copies of remote files (WinSCP-style "Edit") and triggers auto-upload on save.
public final class RemoteEditWatcher: @unchecked Sendable {
    public struct WatchedItem: Identifiable, Sendable {
        public let id: UUID
        public let localURL: URL
        public let remotePath: String
        public var lastModified: Date
    }

    private let lock = NSLock()
    private var items: [UUID: WatchedItem] = [:]
    private var callbacks: [UUID: @Sendable (URL, String) -> Void] = [:]
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.macscp.remoteedit.watcher")

    public init() {}

    deinit {
        stopAll()
    }

    public func watch(
        localURL: URL,
        remotePath: String,
        onSave: @escaping @Sendable (URL, String) -> Void
    ) -> UUID {
        let mtime = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.modificationDate] as? Date) ?? Date()
        let id = UUID()
        let item = WatchedItem(id: id, localURL: localURL, remotePath: remotePath, lastModified: mtime)

        lock.lock()
        items[id] = item
        callbacks[id] = onSave
        ensureTimerLocked()
        lock.unlock()

        return id
    }

    public func stopWatching(id: UUID) {
        lock.lock()
        items.removeValue(forKey: id)
        callbacks.removeValue(forKey: id)
        if items.isEmpty {
            timer?.cancel()
            timer = nil
        }
        lock.unlock()
    }

    public func stopAll() {
        lock.lock()
        items.removeAll()
        callbacks.removeAll()
        timer?.cancel()
        timer = nil
        lock.unlock()
    }

    private func ensureTimerLocked() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1.0, repeating: 1.0)
        t.setEventHandler { [weak self] in
            self?.pollModifications()
        }
        t.resume()
        timer = t
    }

    private func pollModifications() {
        var triggered: [(URL, String, @Sendable (URL, String) -> Void)] = []

        lock.lock()
        for (id, var item) in items {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: item.localURL.path),
               let mtime = attrs[.modificationDate] as? Date,
               mtime > item.lastModified {
                item.lastModified = mtime
                items[id] = item
                if let cb = callbacks[id] {
                    triggered.append((item.localURL, item.remotePath, cb))
                }
            }
        }
        lock.unlock()

        for (url, remotePath, cb) in triggered {
            cb(url, remotePath)
        }
    }
}
