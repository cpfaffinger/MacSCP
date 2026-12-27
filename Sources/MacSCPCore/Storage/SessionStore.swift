import Foundation

public struct MacSCPSettings: Codable, Equatable, Sendable {
    public var defaultTerminalSettings: PuTTYTerminalSettings
    public var maxConcurrentTransfers: Int
    public var externalEditorAppPath: String
    public var autoStartBuiltinAgent: Bool
    public var includeSystemSSHAgent: Bool

    public init(
        defaultTerminalSettings: PuTTYTerminalSettings = PuTTYTerminalSettings(),
        maxConcurrentTransfers: Int = 3,
        externalEditorAppPath: String = "/System/Applications/TextEdit.app",
        autoStartBuiltinAgent: Bool = true,
        includeSystemSSHAgent: Bool = true
    ) {
        self.defaultTerminalSettings = defaultTerminalSettings
        self.maxConcurrentTransfers = maxConcurrentTransfers
        self.externalEditorAppPath = externalEditorAppPath
        self.autoStartBuiltinAgent = autoStartBuiltinAgent
        self.includeSystemSSHAgent = includeSystemSSHAgent
    }
}

public struct SessionStorePayload: Codable, Sendable {
    public var version: Int
    public var sessions: [SessionProfile]
    public var folders: [String]
    public var settings: MacSCPSettings

    public init(
        version: Int = 1,
        sessions: [SessionProfile] = [],
        folders: [String] = [],
        settings: MacSCPSettings = MacSCPSettings()
    ) {
        self.version = version
        self.sessions = sessions
        self.folders = folders
        self.settings = settings
    }
}

public final class SessionStore: @unchecked Sendable {
    private let fileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public private(set) var sessions: [SessionProfile] = []
    public private(set) var folders: [String] = []
    public var settings: MacSCPSettings = MacSCPSettings()

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.fileURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = appSupport.appendingPathComponent("MacSCP", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.fileURL = dir.appendingPathComponent("sessions.json")
        }

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec

        load()
    }

    public func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let payload = try? decoder.decode(SessionStorePayload.self, from: data) else {
            return
        }
        self.sessions = payload.sessions
        self.folders = payload.folders
        self.settings = payload.settings
    }

    public func save() throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = SessionStorePayload(sessions: sessions, folders: folders, settings: settings)
        let data = try encoder.encode(payload)
        try data.write(to: fileURL, options: .atomic)
    }

    public func upsert(_ session: SessionProfile) {
        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[idx] = session
        } else {
            sessions.append(session)
        }
        if !session.folder.isEmpty && !folders.contains(session.folder) {
            folders.append(session.folder)
            folders.sort()
        }
        try? save()
    }

    public func delete(id: UUID) {
        sessions.removeAll { $0.id == id }
        KeychainService.shared.deleteSecrets(for: id)
        try? save()
    }

    public func deleteAllSessions() {
        for session in sessions {
            KeychainService.shared.deleteSecrets(for: session.id)
        }
        sessions.removeAll()
        folders.removeAll()
        try? save()
    }

    @discardableResult
    public func duplicate(id: UUID) -> SessionProfile? {
        guard var copy = sessions.first(where: { $0.id == id }) else { return nil }
        copy.id = UUID()
        copy.name = "\(copy.name) Copy"
        copy.createdAt = Date()
        copy.lastConnectedAt = nil
        sessions.append(copy)
        try? save()
        return copy
    }

    public func addFolder(_ folderName: String) {
        let cleaned = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !folders.contains(cleaned) else { return }
        folders.append(cleaned)
        folders.sort()
        try? save()
    }

    public func importSessions(_ imported: [SessionProfile]) -> Int {
        var added = 0
        for var profile in imported {
            profile.id = UUID()
            if !profile.folder.isEmpty && !folders.contains(profile.folder) {
                folders.append(profile.folder)
            }
            sessions.append(profile)
            added += 1
        }
        folders.sort()
        try? save()
        return added
    }

    public func exportJSON() throws -> Data {
        let payload = SessionStorePayload(sessions: sessions, folders: folders, settings: settings)
        return try encoder.encode(payload)
    }

    public func importJSON(_ data: Data) throws -> Int {
        let payload = try decoder.decode(SessionStorePayload.self, from: data)
        return importSessions(payload.sessions)
    }
}
