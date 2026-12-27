import SwiftUI
import AppKit
import MacSCPCore

@main
struct MacSCPApplication: App {
    @StateObject private var appState = AppState.shared
    @StateObject private var l10n = LocalizationManager.shared

    var body: some Scene {
        WindowGroup("SCP for Mac") {
            MainWorkspaceView(appState: appState)
                .frame(minWidth: 1080, minHeight: 680)
        }
        .commands {
            if AppDistribution.supportsSelfUpdater {
                CommandGroup(after: .appInfo) {
                    Button(l10n.text(.checkForUpdates)) {
                        appState.showUpdates = true
                    }
                }
            }

            CommandGroup(replacing: .newItem) {
                Button(l10n.text(.siteManager)) {
                    appState.showSiteManager = true
                }
                .keyboardShortcut("n", modifiers: [.command])

                Divider()

                Button(l10n.text(.closeTab)) {
                    appState.closeActiveTab()
                }
                .keyboardShortcut("w", modifiers: [.command])
                .disabled(appState.activeTabID == nil)
            }

            CommandMenu(l10n.text(.sessionMenu)) {
                Button(l10n.text(.restartSession)) {
                    appState.restartActiveTab()
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(appState.activeTabID == nil)

                Button(l10n.text(.duplicateSession)) {
                    appState.duplicateActiveTab()
                }
                .keyboardShortcut("d", modifiers: [.command])
                .disabled(appState.activeTabID == nil)

                Button(l10n.text(.openInTerminal)) {
                    appState.openTerminalForActiveCommander()
                }
                .keyboardShortcut("p", modifiers: [.command])
                .disabled(!appState.canOpenTerminalForActiveTab)

                Divider()

                Button(l10n.text(.closeTab)) {
                    appState.closeActiveTab()
                }
                .disabled(appState.activeTabID == nil)
            }

            CommandMenu("Tools") {
                Button(l10n.text(.puttyGen)) {
                    appState.showPuTTYgen = true
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])

                Button(l10n.text(.keyAgent)) {
                    appState.showKeyAgent = true
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])

                Divider()

                Menu(l10n.text(.settingsLanguage)) {
                    ForEach(AppLanguage.allCases) { lang in
                        Button {
                            l10n.language = lang
                        } label: {
                            HStack {
                                Text(lang.displayName)
                                if l10n.language == lang {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
        }

        Settings {
            SettingsView(appState: appState)
        }
    }
}
