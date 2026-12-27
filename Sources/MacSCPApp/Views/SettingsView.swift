import SwiftUI
import AppKit
import MacSCPCore

struct SettingsView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var l10n = LocalizationManager.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(l10n.text(.settings), systemImage: "gearshape.fill")
                    .font(.title3.bold())
                Spacer()
                Button(l10n.text(.close)) {
                    appState.saveSettings()
                    dismiss()
                }
            }
            .padding(14)

            Divider()

            TabView {
                // General & Language
                Form {
                    Picker(l10n.text(.settingsLanguage), selection: $l10n.language) {
                        ForEach(AppLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                    Text(l10n.text(.languageRestartHint))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if !AppDistribution.isSandboxed && !AppDistribution.isAppStoreBuild {
                        HStack {
                            TextField(l10n.text(.defaultEditor), text: $appState.settings.externalEditorAppPath)
                            Button(l10n.text(.browse)) {
                                let panel = NSOpenPanel()
                                panel.directoryURL = URL(fileURLWithPath: "/Applications")
                                panel.canChooseFiles = true
                                if panel.runModal() == .OK, let url = panel.url {
                                    appState.settings.externalEditorAppPath = url.path
                                }
                            }
                        }
                    }

                    Stepper(
                        "\(l10n.text(.maxConcurrentTransfers)): \(appState.settings.maxConcurrentTransfers)",
                        value: $appState.settings.maxConcurrentTransfers,
                        in: 1...10
                    )
                }
                .formStyle(.grouped)
                .tabItem { Label(l10n.text(.settingsGeneral), systemImage: "globe") }

                // PuTTY Defaults
                Form {
                    Picker(l10n.text(.terminalTheme), selection: $appState.settings.defaultTerminalSettings.colorTheme) {
                        ForEach(PuTTYColorTheme.allCases) { theme in
                            Text(theme.displayName).tag(theme)
                        }
                    }
                    TextField(l10n.text(.terminalFont), text: $appState.settings.defaultTerminalSettings.fontName)
                    Stepper(
                        "\(l10n.text(.terminalFontSize)): \(Int(appState.settings.defaultTerminalSettings.fontSize)) pt",
                        value: $appState.settings.defaultTerminalSettings.fontSize,
                        in: 9...28,
                        step: 1
                    )
                    TextField(
                        l10n.text(.terminalScrollback),
                        value: $appState.settings.defaultTerminalSettings.scrollbackLines,
                        format: .number
                    )
                    Toggle(l10n.text(.terminalRightClickPaste), isOn: $appState.settings.defaultTerminalSettings.rightClickPastes)
                    Toggle(l10n.text(.terminalCopyOnSelect), isOn: $appState.settings.defaultTerminalSettings.copyOnSelect)
                }
                .formStyle(.grouped)
                .tabItem { Label(l10n.text(.settingsAppearance), systemImage: "terminal") }

                // SSH Agent
                Form {
                    if AppDistribution.supportsExternalAgentSocket {
                        Toggle(l10n.text(.autoStartBuiltinAgent), isOn: $appState.settings.autoStartBuiltinAgent)
                    }
                    if AppDistribution.supportsSystemSSHAgent {
                        Toggle(l10n.text(.systemAgentSection), isOn: $appState.settings.includeSystemSSHAgent)
                    }
                    if !AppDistribution.supportsSystemSSHAgent {
                        Text(l10n.text(.sandboxAgentNotice))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("\(l10n.text(.knownHostsLocationHint)) (\(KnownHostsManager.shared.storagePath))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .formStyle(.grouped)
                .tabItem { Label(l10n.text(.settingsAgent), systemImage: "person.badge.key") }
            }
            .padding(14)
        }
        .frame(width: 560, height: 390)
        .onDisappear { appState.saveSettings() }
    }
}
