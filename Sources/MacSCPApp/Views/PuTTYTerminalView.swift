import SwiftUI
import AppKit
import SwiftTerm
import MacSCPCore

/// PuTTY-faithful color palette definitions (foreground, background, cursor, 16 ANSI colors).
struct PuTTYPalette {
    let foreground: NSColor
    let background: NSColor
    let cursor: NSColor
    let ansi: [SwiftTerm.Color]

    static func forTheme(_ theme: PuTTYColorTheme) -> PuTTYPalette {
        switch theme {
        case .puttyClassic:
            return PuTTYPalette(
                foreground: nsColor(0xBB, 0xBB, 0xBB),
                background: nsColor(0x00, 0x00, 0x00),
                cursor: nsColor(0x00, 0xFF, 0x00),
                ansi: [
                    stColor(0x00, 0x00, 0x00), stColor(0xBB, 0x00, 0x00), stColor(0x00, 0xBB, 0x00), stColor(0xBB, 0xBB, 0x00),
                    stColor(0x00, 0x00, 0xBB), stColor(0xBB, 0x00, 0xBB), stColor(0x00, 0xBB, 0xBB), stColor(0xBB, 0xBB, 0xBB),
                    stColor(0x55, 0x55, 0x55), stColor(0xFF, 0x55, 0x55), stColor(0x55, 0xFF, 0x55), stColor(0xFF, 0xFF, 0x55),
                    stColor(0x55, 0x55, 0xFF), stColor(0xFF, 0x55, 0xFF), stColor(0x55, 0xFF, 0xFF), stColor(0xFF, 0xFF, 0xFF)
                ]
            )
        case .dracula:
            return PuTTYPalette(
                foreground: nsColor(0xF8, 0xF8, 0xF2),
                background: nsColor(0x28, 0x2A, 0x36),
                cursor: nsColor(0xF8, 0xF8, 0xF2),
                ansi: [
                    stColor(0x21, 0x22, 0x2C), stColor(0xFF, 0x55, 0x55), stColor(0x50, 0xFA, 0x7B), stColor(0xF1, 0xFA, 0x8C),
                    stColor(0xBD, 0x93, 0xF9), stColor(0xFF, 0x79, 0xC6), stColor(0x8B, 0xE9, 0xFD), stColor(0xF8, 0xF8, 0xF2),
                    stColor(0x62, 0x72, 0xA4), stColor(0xFF, 0x6E, 0x6E), stColor(0x69, 0xFF, 0x94), stColor(0xFF, 0xFF, 0xA5),
                    stColor(0xD6, 0xAC, 0xFF), stColor(0xFF, 0x92, 0xDF), stColor(0xA4, 0xFF, 0xFF), stColor(0xFF, 0xFF, 0xFF)
                ]
            )
        case .solarizedDark:
            return PuTTYPalette(
                foreground: nsColor(0x83, 0x94, 0x96),
                background: nsColor(0x00, 0x2B, 0x36),
                cursor: nsColor(0x93, 0xA1, 0xA1),
                ansi: [
                    stColor(0x07, 0x36, 0x42), stColor(0xDC, 0x32, 0x2F), stColor(0x85, 0x99, 0x00), stColor(0xB5, 0x89, 0x00),
                    stColor(0x26, 0x8B, 0xD2), stColor(0xD3, 0x36, 0x82), stColor(0x2A, 0xA1, 0x98), stColor(0xEE, 0xE8, 0xD5),
                    stColor(0x00, 0x2B, 0x36), stColor(0xCB, 0x4B, 0x16), stColor(0x58, 0x6E, 0x75), stColor(0x65, 0x7B, 0x83),
                    stColor(0x83, 0x94, 0x96), stColor(0x6C, 0x71, 0xC4), stColor(0x93, 0xA1, 0xA1), stColor(0xFD, 0xF6, 0xE3)
                ]
            )
        case .solarizedLight:
            return PuTTYPalette(
                foreground: nsColor(0x65, 0x7B, 0x83),
                background: nsColor(0xFD, 0xF6, 0xE3),
                cursor: nsColor(0x58, 0x6E, 0x75),
                ansi: [
                    stColor(0x07, 0x36, 0x42), stColor(0xDC, 0x32, 0x2F), stColor(0x85, 0x99, 0x00), stColor(0xB5, 0x89, 0x00),
                    stColor(0x26, 0x8B, 0xD2), stColor(0xD3, 0x36, 0x82), stColor(0x2A, 0xA1, 0x98), stColor(0xEE, 0xE8, 0xD5),
                    stColor(0x00, 0x2B, 0x36), stColor(0xCB, 0x4B, 0x16), stColor(0x58, 0x6E, 0x75), stColor(0x65, 0x7B, 0x83),
                    stColor(0x83, 0x94, 0x96), stColor(0x6C, 0x71, 0xC4), stColor(0x93, 0xA1, 0xA1), stColor(0xFD, 0xF6, 0xE3)
                ]
            )
        case .nord:
            return PuTTYPalette(
                foreground: nsColor(0xD8, 0xDE, 0xE9),
                background: nsColor(0x2E, 0x34, 0x40),
                cursor: nsColor(0xD8, 0xDE, 0xE9),
                ansi: [
                    stColor(0x3B, 0x42, 0x52), stColor(0xBF, 0x61, 0x6A), stColor(0xA3, 0xBE, 0x8C), stColor(0xEB, 0xCB, 0x8B),
                    stColor(0x81, 0xA1, 0xC1), stColor(0xB4, 0x8E, 0xAD), stColor(0x88, 0xC0, 0xD0), stColor(0xE5, 0xE9, 0xF0),
                    stColor(0x4C, 0x56, 0x6A), stColor(0xBF, 0x61, 0x6A), stColor(0xA3, 0xBE, 0x8C), stColor(0xEB, 0xCB, 0x8B),
                    stColor(0x81, 0xA1, 0xC1), stColor(0xB4, 0x8E, 0xAD), stColor(0x8F, 0xBC, 0xBB), stColor(0xEC, 0xEF, 0xF4)
                ]
            )
        case .oneDark:
            return PuTTYPalette(
                foreground: nsColor(0xAB, 0xB2, 0xBF),
                background: nsColor(0x28, 0x2C, 0x34),
                cursor: nsColor(0x52, 0x8B, 0xFF),
                ansi: [
                    stColor(0x28, 0x2C, 0x34), stColor(0xE0, 0x6C, 0x75), stColor(0x98, 0xC3, 0x79), stColor(0xE5, 0xC0, 0x7B),
                    stColor(0x61, 0xAF, 0xEF), stColor(0xC6, 0x78, 0xDD), stColor(0x56, 0xB6, 0xC2), stColor(0xAB, 0xB2, 0xBF),
                    stColor(0x5C, 0x63, 0x70), stColor(0xE0, 0x6C, 0x75), stColor(0x98, 0xC3, 0x79), stColor(0xE5, 0xC0, 0x7B),
                    stColor(0x61, 0xAF, 0xEF), stColor(0xC6, 0x78, 0xDD), stColor(0x56, 0xB6, 0xC2), stColor(0xFF, 0xFF, 0xFF)
                ]
            )
        case .gruvboxDark:
            return PuTTYPalette(
                foreground: nsColor(0xEB, 0xDB, 0xB2),
                background: nsColor(0x28, 0x28, 0x28),
                cursor: nsColor(0xEB, 0xDB, 0xB2),
                ansi: [
                    stColor(0x28, 0x28, 0x28), stColor(0xCC, 0x24, 0x1D), stColor(0x98, 0x97, 0x1A), stColor(0xD7, 0x99, 0x21),
                    stColor(0x45, 0x85, 0x88), stColor(0xB1, 0x62, 0x86), stColor(0x68, 0x9D, 0x6A), stColor(0xA8, 0x99, 0x84),
                    stColor(0x92, 0x83, 0x74), stColor(0xFB, 0x49, 0x34), stColor(0xB8, 0xBB, 0x26), stColor(0xFA, 0xBD, 0x2F),
                    stColor(0x83, 0xA5, 0x98), stColor(0xD3, 0x86, 0x9B), stColor(0x8E, 0xC0, 0x7C), stColor(0xEB, 0xDB, 0xB2)
                ]
            )
        }
    }

    private static func nsColor(_ r: Int, _ g: Int, _ b: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(r) / 255.0, green: CGFloat(g) / 255.0, blue: CGFloat(b) / 255.0, alpha: 1.0)
    }

    private static func stColor(_ r: Int, _ g: Int, _ b: Int) -> SwiftTerm.Color {
        SwiftTerm.Color(red: UInt16(r) * 257, green: UInt16(g) * 257, blue: UInt16(b) * 257)
    }
}

/// Custom SwiftTerm TerminalView subclass implementing 1:1 PuTTY mouse behavior (right-click paste).
final class PuTTYTerminalNSView: TerminalView {
    var rightClickPastes: Bool = true

    override func rightMouseDown(with event: NSEvent) {
        if rightClickPastes {
            if let str = NSPasteboard.general.string(forType: .string), !str.isEmpty {
                pasteText(str)
            }
            return
        }
        super.rightMouseDown(with: event)
    }
}

struct SwiftTermRepresentable: NSViewRepresentable {
    @ObservedObject var viewModel: TerminalViewModel

    func makeCoordinator() -> Coordinator {
        Coordinator(viewModel: viewModel)
    }

    func makeNSView(context: Context) -> PuTTYTerminalNSView {
        let termView = PuTTYTerminalNSView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
        termView.terminalDelegate = context.coordinator
        context.coordinator.terminalView = termView
        applySettings(to: termView)

        viewModel.onDataReceived = { [weak termView] data in
            guard let termView else { return }
            let bytes = [UInt8](data)
            termView.feed(byteArray: bytes[...])
        }
        viewModel.onClearScrollback = { [weak termView] in
            // ESC[3J clears scrollback + ESC[2J clears screen + ESC[H homes cursor
            let seq = Array("\u{1B}[3J\u{1B}[2J\u{1B}[H".utf8)
            termView?.feed(byteArray: seq[...])
        }
        viewModel.onResetTerminal = { [weak termView] in
            let seq = Array("\u{1B}c".utf8)
            termView?.feed(byteArray: seq[...])
        }

        DispatchQueue.main.async {
            termView.window?.makeFirstResponder(termView)
        }
        return termView
    }

    func updateNSView(_ nsView: PuTTYTerminalNSView, context: Context) {
        applySettings(to: nsView)
    }

    private func applySettings(to termView: PuTTYTerminalNSView) {
        let s = viewModel.terminalSettings
        let palette = PuTTYPalette.forTheme(s.colorTheme)
        termView.font = NSFont(name: s.fontName, size: CGFloat(s.fontSize))
            ?? NSFont.monospacedSystemFont(ofSize: CGFloat(s.fontSize), weight: .regular)
        termView.nativeForegroundColor = palette.foreground
        termView.nativeBackgroundColor = palette.background
        termView.caretColor = palette.cursor
        termView.installColors(palette.ansi)
        termView.rightClickPastes = s.rightClickPastes
        termView.optionAsMetaKey = true
    }

    final class Coordinator: NSObject, TerminalViewDelegate {
        let viewModel: TerminalViewModel
        weak var terminalView: PuTTYTerminalNSView?

        init(viewModel: TerminalViewModel) {
            self.viewModel = viewModel
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            Task { @MainActor in
                viewModel.resize(cols: newCols, rows: newRows)
            }
        }

        func setTerminalTitle(source: TerminalView, title: String) {
            Task { @MainActor in
                if !title.isEmpty {
                    viewModel.windowTitle = title
                }
            }
        }

        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            let payload = Data(data)
            Task { @MainActor in
                viewModel.sendToRemote(payload)
            }
        }

        func scrolled(source: TerminalView, position: Double) {}

        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            if let url = URL(string: link) {
                NSWorkspace.shared.open(url)
            }
        }

        func bell(source: TerminalView) {
            Task { @MainActor in
                if viewModel.terminalSettings.bellMode == .systemBeep {
                    NSSound.beep()
                }
            }
        }

        func clipboardCopy(source: TerminalView, content: Data) {
            if let str = String(data: content, encoding: .utf8) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(str, forType: .string)
            }
        }

        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

        func selectionFinished(source: TerminalView) {
            Task { @MainActor in
                guard viewModel.terminalSettings.copyOnSelect,
                      let selected = source.getSelection(),
                      !selected.isEmpty else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(selected, forType: .string)
            }
        }
    }
}

/// Complete PuTTY 1:1 macOS Terminal view with toolbar (theme, font size, logging, reset, clear, duplicate, tunnels).
struct PuTTYTerminalView: View {
    @ObservedObject var viewModel: TerminalViewModel
    @ObservedObject var l10n = LocalizationManager.shared
    var isEmbedded: Bool = false

    @State private var showTunnels = false

    var body: some View {
        VStack(spacing: 0) {
            // PuTTY Control Bar
            HStack(spacing: 10) {
                Circle()
                    .fill(viewModel.isConnected ? Color.green : (viewModel.isConnecting ? Color.orange : Color.red))
                    .frame(width: 8, height: 8)
                Text(viewModel.profile.displayAddress)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer()

                Picker("", selection: $viewModel.terminalSettings.colorTheme) {
                    ForEach(PuTTYColorTheme.allCases) { theme in
                        Text(theme.displayName).tag(theme)
                    }
                }
                .labelsHidden()
                .frame(width: 130)

                Stepper(value: $viewModel.terminalSettings.fontSize, in: 9...28, step: 1) {
                    Text("\(Int(viewModel.terminalSettings.fontSize))pt")
                        .font(.caption)
                        .monospacedDigit()
                }
                .frame(width: 92)

                Toggle(isOn: $viewModel.terminalSettings.rightClickPastes) {
                    Image(systemName: "computermouse")
                }
                .toggleStyle(.button)
                .help(l10n.text(.terminalRightClickPaste))

                Button {
                    viewModel.toggleLogging()
                } label: {
                    Label(
                        viewModel.isLogging ? l10n.text(.terminalStopLogging) : l10n.text(.terminalLogSession),
                        systemImage: viewModel.isLogging ? "record.circle.fill" : "doc.text"
                    )
                    .foregroundStyle(viewModel.isLogging ? .red : .primary)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    viewModel.onClearScrollback?()
                } label: {
                    Image(systemName: "eraser")
                }
                .help(l10n.text(.terminalClearScrollback))
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    viewModel.onResetTerminal?()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .help(l10n.text(.terminalReset))
                .buttonStyle(.bordered)
                .controlSize(.small)

                if !isEmbedded {
                    Divider().frame(height: 16)

                    Button {
                        Task { await viewModel.restart() }
                    } label: {
                        if viewModel.isConnected {
                            Image(systemName: "arrow.clockwise")
                        } else {
                            Label(l10n.text(.restartSession), systemImage: "arrow.clockwise")
                        }
                    }
                    .help("\(l10n.text(.restartSession)) (⌘R)")
                    .modifier(TerminalRestartButtonStyle(isProminent: !viewModel.isConnected && !viewModel.isConnecting))
                    .controlSize(.small)
                    .disabled(viewModel.isConnecting)

                    Button {
                        showTunnels = true
                    } label: {
                        Image(systemName: "network")
                    }
                    .help(l10n.text(.tunnels))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!viewModel.isConnected)

                    Button {
                        viewModel.duplicateTerminal()
                    } label: {
                        Image(systemName: "plus.square.on.square")
                    }
                    .help("\(l10n.text(.duplicateSession)) (⌘D)")
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        viewModel.closeTab()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .help("\(l10n.text(.closeTab)) (⌘W)")
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            if let err = viewModel.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Text(err)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(2)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(viewModel.errorReport ?? err, forType: .string)
                    } label: {
                        Label(l10n.text(.copyError), systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button(l10n.text(.close)) {
                        viewModel.errorMessage = nil
                        viewModel.errorReport = nil
                    }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.16))
            }

            SwiftTermRepresentable(viewModel: viewModel)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(isPresented: $showTunnels) {
            if let conn = viewModel.activeConnection {
                TunnelControlView(connection: conn)
            }
        }
    }
}

private struct TerminalRestartButtonStyle: ViewModifier {
    let isProminent: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isProminent {
            content.buttonStyle(.borderedProminent)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}
