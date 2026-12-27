import Foundation
import Combine

public enum AppLanguage: String, CaseIterable, Codable, Identifiable, Sendable {
    case english = "en"
    case german = "de"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .english: return "English"
        case .german: return "Deutsch"
        }
    }
}

@MainActor
public final class LocalizationManager: ObservableObject {
    public static let shared = LocalizationManager()

    private static let storageKey = "MacSCP.AppLanguage"

    @Published public var language: AppLanguage {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: Self.storageKey)
        }
    }

    public init(language: AppLanguage? = nil) {
        if let language {
            self.language = language
        } else if let saved = UserDefaults.standard.string(forKey: Self.storageKey),
                  let parsed = AppLanguage(rawValue: saved) {
            self.language = parsed
        } else {
            self.language = .english
        }
    }

    public func text(_ key: L10nKey) -> String {
        Self.string(for: key, language: language)
    }

    public func format(_ key: L10nKey, _ args: CVarArg...) -> String {
        let template = Self.string(for: key, language: language)
        return String(format: template, arguments: args)
    }

    public nonisolated static func string(for key: L10nKey, language: AppLanguage) -> String {
        switch language {
        case .english:
            return StringsEN.table[key] ?? key.rawValue
        case .german:
            return StringsDE.table[key] ?? StringsEN.table[key] ?? key.rawValue
        }
    }
}

public enum L10nKey: String, CaseIterable, Sendable {
    // App & Menu
    case appTitle
    case newSession
    case openTerminal
    case openInTerminal
    case siteManager
    case puttyGen
    case keyAgent
    case tunnels
    case synchronize
    case settings
    case disconnect
    case reconnect
    case connect
    case cancel
    case save
    case delete
    case edit
    case duplicate
    case close
    case ok
    case apply
    case refresh
    case browse
    case copy
    case paste
    case clear
    case importSessions
    case exportSessions

    // Protocols & Auth
    case protocolLabel
    case protocolSFTP
    case protocolSFTPWithSCPFallback
    case protocolSCP
    case protocolSSHOnly
    case hostName
    case port
    case username
    case password
    case authMethod
    case authPassword
    case authPrivateKey
    case authSSHAgent
    case authKeyboardInteractive
    case privateKeyFile
    case passphrase
    case saveCredentialsKeychain
    case useSSHAgentForwarding
    case fallbackToSCP
    case keepaliveSeconds
    case remoteStartDirectory
    case localStartDirectory

    // Site Manager
    case savedSessions
    case newFolder
    case newSite
    case sessionName
    case folderName
    case generalTab
    case authTab
    case terminalTab
    case tunnelsTab
    case advancedTab
    case importWinSCP
    case importPuTTY
    case importSuccessFormat
    case importError
    case noSessionSelected
    case connectCommander
    case connectPuTTY
    case quickConnect
    case searchSessions

    // Commander
    case localPaneTitle
    case remotePaneTitle
    case nameColumn
    case sizeColumn
    case modifiedColumn
    case permissionsColumn
    case ownerColumn
    case upload
    case download
    case newDirectory
    case rename
    case changePermissions
    case editRemoteFile
    case showHiddenFiles
    case parentDirectory
    case transferQueue
    case sessionLog
    case splitTerminal
    case noActiveTransfers
    case statusConnected
    case statusConnecting
    case statusDisconnected
    case statusError
    case itemsCountFormat
    case confirmDeleteTitle
    case confirmDeleteMessageFormat
    case enterNewFolderName
    case enterNewName
    case octalPermissions
    case ownerPermissions
    case groupPermissions
    case otherPermissions
    case readPerm
    case writePerm
    case executePerm
    case applyRecursively

    // Transfer Status
    case transferPending
    case transferRunning
    case transferCompleted
    case transferFailed
    case transferCancelled
    case clearCompleted

    // Sync
    case syncTitle
    case syncDirection
    case syncLocalToRemote
    case syncRemoteToLocal
    case syncBoth
    case syncLocalDir
    case syncRemoteDir
    case syncDeleteOrphans
    case syncCompareSize
    case syncCompareTimestamp
    case syncPreview
    case syncStart
    case syncActionUpload
    case syncActionDownload
    case syncActionDeleteLocal
    case syncActionDeleteRemote
    case syncActionSkip
    case syncSummaryFormat
    case syncNoChanges

    // PuTTY Terminal
    case terminalTitle
    case terminalTheme
    case terminalFont
    case terminalFontSize
    case terminalScrollback
    case terminalRightClickPaste
    case terminalCopyOnSelect
    case terminalBellMode
    case terminalLogSession
    case terminalStopLogging
    case terminalReset
    case terminalClearScrollback
    case terminalDuplicateSession
    case terminalType

    // Tunnels
    case tunnelTitle
    case addTunnel
    case tunnelType
    case tunnelLocal
    case tunnelRemote
    case tunnelDynamicSOCKS
    case bindAddress
    case sourcePort
    case destinationHost
    case destinationPort
    case autoStartTunnel
    case activeTunnels
    case startTunnel
    case stopTunnel
    case tunnelRunning
    case tunnelStopped

    // PuTTYgen
    case puttyGenTitle
    case generateKeyPair
    case loadExistingKey
    case keyType
    case keyBits
    case keyComment
    case keyPassphrase
    case confirmPassphrase
    case publicKeyOpenSSH
    case fingerprintSHA256
    case fingerprintMD5
    case savePPKv3
    case savePPKv2
    case saveOpenSSH
    case copyPublicKey
    case addToKeyAgent
    case keyGeneratedSuccess
    case keyLoadedSuccess
    case keySavedSuccess
    case passphraseMismatch

    // Key Agent (Pageant)
    case keyAgentTitle
    case builtinAgentSection
    case systemAgentSection
    case agentSocketPath
    case startAgentServer
    case stopAgentServer
    case addKeyToAgent
    case removeKey
    case removeAllKeys
    case agentRunning
    case agentStopped
    case noKeysLoaded
    case systemAgentUnavailable

    // Host Key Verification
    case hostKeyUnknownTitle
    case hostKeyChangedTitle
    case hostKeyUnknownMessage
    case hostKeyChangedMessage
    case hostKeyAcceptAndSave
    case hostKeyAcceptOnce
    case hostKeyReject

    // Settings
    case settingsGeneral
    case settingsLanguage
    case settingsAppearance
    case settingsTransfers
    case settingsAgent
    case languageRestartHint
    case defaultEditor
    case maxConcurrentTransfers
    case autoStartBuiltinAgent

    // Updates
    case checkForUpdates
    case updateAvailableTitle
    case upToDateTitle
    case upToDateMessageFormat
    case updateAvailableMessageFormat
    case installUpdateNow
    case openReleasePage
    case downloadingUpdate
    case checkingForUpdates

    // Import Migration & Error Copy
    case importWizardTitle
    case detectedWindowsBase
    case targetMacFolder
    case resetWindowsLocalDirs
    case keysVerifiedFormat
    case importNow
    case keyStatusFound
    case keyStatusMissing
    case copyError
    case copied
    case errorDetails
    case errorReportTitle
    case copyFullReport

    // Tab & Session Controls
    case restartSession
    case duplicateSession
    case closeTab
    case closeOtherTabs
    case sessionMenu

    // Export & Delete All Sessions
    case exportWinSCPINI
    case exportSuccessFormat
    case exportError
    case deleteAllSessions
    case confirmDeleteAllTitle
    case confirmDeleteAllMessageFormat
    case deleteAllSuccess

    // Folder Delete & Import Update Feedback
    case deleteFolder
    case confirmDeleteFolderTitle
    case confirmDeleteFolderMessageFormat
    case importStatsSuccessFormat

    // App Store Sandbox UX
    case chooseLocalFolder
    case grantFolderAccess
    case sandboxFolderAccessHint
    case sandboxAgentNotice
    case knownHostsLocationHint
}
