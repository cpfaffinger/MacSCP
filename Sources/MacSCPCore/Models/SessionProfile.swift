import Foundation

public enum FileProtocolType: String, CaseIterable, Codable, Identifiable, Sendable {
    case sftp = "sftp"
    case sftpWithSCPFallback = "sftp_scp_fallback"
    case scp = "scp"
    case sshOnly = "ssh"

    public var id: String { rawValue }

    public var localizationKey: L10nKey {
        switch self {
        case .sftp: return .protocolSFTP
        case .sftpWithSCPFallback: return .protocolSFTPWithSCPFallback
        case .scp: return .protocolSCP
        case .sshOnly: return .protocolSSHOnly
        }
    }
}

public enum AuthMethodType: String, CaseIterable, Codable, Identifiable, Sendable {
    case password = "password"
    case privateKey = "private_key"
    case sshAgent = "ssh_agent"
    case keyboardInteractive = "keyboard_interactive"

    public var id: String { rawValue }

    public var localizationKey: L10nKey {
        switch self {
        case .password: return .authPassword
        case .privateKey: return .authPrivateKey
        case .sshAgent: return .authSSHAgent
        case .keyboardInteractive: return .authKeyboardInteractive
        }
    }
}

public enum PuTTYColorTheme: String, CaseIterable, Codable, Identifiable, Sendable {
    case puttyClassic = "putty_classic"
    case dracula = "dracula"
    case solarizedDark = "solarized_dark"
    case solarizedLight = "solarized_light"
    case nord = "nord"
    case oneDark = "one_dark"
    case gruvboxDark = "gruvbox_dark"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .puttyClassic: return "PuTTY Classic"
        case .dracula: return "Dracula"
        case .solarizedDark: return "Solarized Dark"
        case .solarizedLight: return "Solarized Light"
        case .nord: return "Nord"
        case .oneDark: return "One Dark"
        case .gruvboxDark: return "Gruvbox Dark"
        }
    }
}

public enum TerminalBellMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case none = "none"
    case visual = "visual"
    case systemBeep = "beep"

    public var id: String { rawValue }
}

public struct PuTTYTerminalSettings: Codable, Equatable, Hashable, Sendable {
    public var terminalType: String
    public var fontName: String
    public var fontSize: Double
    public var colorTheme: PuTTYColorTheme
    public var scrollbackLines: Int
    public var rightClickPastes: Bool
    public var copyOnSelect: Bool
    public var bellMode: TerminalBellMode
    public var autoWrap: Bool
    public var cursorBlink: Bool
    public var logFilePath: String?

    public init(
        terminalType: String = "xterm-256color",
        fontName: String = "Menlo",
        fontSize: Double = 13.0,
        colorTheme: PuTTYColorTheme = .puttyClassic,
        scrollbackLines: Int = 10_000,
        rightClickPastes: Bool = true,
        copyOnSelect: Bool = true,
        bellMode: TerminalBellMode = .visual,
        autoWrap: Bool = true,
        cursorBlink: Bool = true,
        logFilePath: String? = nil
    ) {
        self.terminalType = terminalType
        self.fontName = fontName
        self.fontSize = fontSize
        self.colorTheme = colorTheme
        self.scrollbackLines = scrollbackLines
        self.rightClickPastes = rightClickPastes
        self.copyOnSelect = copyOnSelect
        self.bellMode = bellMode
        self.autoWrap = autoWrap
        self.cursorBlink = cursorBlink
        self.logFilePath = logFilePath
    }
}

public struct SessionProfile: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var folder: String
    public var protocolType: FileProtocolType
    public var host: String
    public var port: Int
    public var username: String
    public var authMethod: AuthMethodType
    public var privateKeyPath: String?
    public var saveCredentialsInKeychain: Bool
    public var enableAgentForwarding: Bool
    public var keepaliveIntervalSeconds: Int
    public var remoteStartDirectory: String
    public var localStartDirectory: String
    public var showHiddenFiles: Bool
    public var tunnels: [TunnelConfig]
    public var terminalSettings: PuTTYTerminalSettings
    public var notes: String
    public var createdAt: Date
    public var lastConnectedAt: Date?

    public init(
        id: UUID = UUID(),
        name: String = "New Session",
        folder: String = "",
        protocolType: FileProtocolType = .sftpWithSCPFallback,
        host: String = "",
        port: Int = 22,
        username: String = "",
        authMethod: AuthMethodType = .privateKey,
        privateKeyPath: String? = nil,
        saveCredentialsInKeychain: Bool = true,
        enableAgentForwarding: Bool = false,
        keepaliveIntervalSeconds: Int = 30,
        remoteStartDirectory: String = "",
        localStartDirectory: String = "",
        showHiddenFiles: Bool = false,
        tunnels: [TunnelConfig] = [],
        terminalSettings: PuTTYTerminalSettings = PuTTYTerminalSettings(),
        notes: String = "",
        createdAt: Date = Date(),
        lastConnectedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.folder = folder
        self.protocolType = protocolType
        self.host = host
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.privateKeyPath = privateKeyPath
        self.saveCredentialsInKeychain = saveCredentialsInKeychain
        self.enableAgentForwarding = enableAgentForwarding
        self.keepaliveIntervalSeconds = keepaliveIntervalSeconds
        self.remoteStartDirectory = remoteStartDirectory
        self.localStartDirectory = localStartDirectory
        self.showHiddenFiles = showHiddenFiles
        self.tunnels = tunnels
        self.terminalSettings = terminalSettings
        self.notes = notes
        self.createdAt = createdAt
        self.lastConnectedAt = lastConnectedAt
    }

    public var displayAddress: String {
        let userPrefix = username.isEmpty ? "" : "\(username)@"
        let portSuffix = port == 22 ? "" : ":\(port)"
        return "\(userPrefix)\(host)\(portSuffix)"
    }
}
