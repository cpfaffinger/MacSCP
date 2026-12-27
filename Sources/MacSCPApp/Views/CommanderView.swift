import SwiftUI
import MacSCPCore

struct CommanderView: View {
    @ObservedObject var viewModel: CommanderViewModel
    @ObservedObject var l10n = LocalizationManager.shared

    enum BottomTab: String, CaseIterable, Identifiable {
        case transfers
        case log
        case terminal
        var id: String { rawValue }
    }

    @State private var bottomTab: BottomTab = .transfers
    @State private var showBottomDrawer: Bool = false
    @State private var showErrorDetailsSheet: Bool = false
    @State private var copiedErrorRecently: Bool = false

    private var activeTransferCount: Int {
        viewModel.transfers.filter { $0.status == .running || $0.status == .pending }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            // Session Action Bar (WinSCP Commander Toolbar)
            HStack(spacing: 8) {
                statusBadge

                Divider().frame(height: 18)

                Button {
                    viewModel.uploadSelectedLocal()
                } label: {
                    Label(l10n.text(.upload), systemImage: "arrow.right.circle.fill")
                }
                .disabled(viewModel.selectedLocalIDs.isEmpty || viewModel.connectionState != .connected)

                Button {
                    viewModel.downloadSelectedRemote()
                } label: {
                    Label(l10n.text(.download), systemImage: "arrow.left.circle.fill")
                }
                .disabled(viewModel.selectedRemoteIDs.isEmpty || viewModel.connectionState != .connected)

                Divider().frame(height: 18)

                Button {
                    viewModel.showSyncSheet = true
                } label: {
                    Label(l10n.text(.synchronize), systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(viewModel.connectionState != .connected)

                Button {
                    viewModel.openFullPuTTYTab()
                } label: {
                    Label(l10n.text(.openInTerminal), systemImage: "terminal.fill")
                }
                .help("\(l10n.text(.openInTerminal)) (⌘P)")
                .disabled(viewModel.connectionState != .connected)

                Button {
                    if showBottomDrawer && bottomTab == .terminal {
                        showBottomDrawer = false
                    } else {
                        if viewModel.embeddedTerminalVM == nil {
                            viewModel.showSplitTerminal = false
                            viewModel.toggleSplitTerminal()
                        }
                        bottomTab = .terminal
                        showBottomDrawer = true
                    }
                } label: {
                    Label(l10n.text(.splitTerminal), systemImage: "rectangle.bottomhalf.inset.filled")
                }
                .disabled(viewModel.connectionState != .connected)

                Button {
                    viewModel.showTunnelSheet = true
                } label: {
                    Label(l10n.text(.tunnels), systemImage: "network")
                }
                .disabled(viewModel.connectionState != .connected)

                Spacer()

                Toggle(isOn: $viewModel.showHiddenFiles) {
                    Label(l10n.text(.showHiddenFiles), systemImage: "eye")
                }
                .toggleStyle(.button)
                .controlSize(.small)
                .onChange(of: viewModel.showHiddenFiles) { _, _ in
                    viewModel.refreshLocal()
                    Task { await viewModel.refreshRemote() }
                }

                if viewModel.connectionState == .connected {
                    Button {
                        Task { await viewModel.disconnect() }
                    } label: {
                        Label(l10n.text(.disconnect), systemImage: "eject")
                    }
                    .controlSize(.small)
                } else {
                    Button {
                        Task { await viewModel.reconnect() }
                    } label: {
                        Label(l10n.text(.reconnect), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .windowBackgroundColor))

            if let err = viewModel.statusError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Text(err)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(3)
                    Spacer()
                    Button {
                        let report = viewModel.statusErrorReport ?? err
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(report, forType: .string)
                        copiedErrorRecently = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                            copiedErrorRecently = false
                        }
                    } label: {
                        Label(
                            copiedErrorRecently ? l10n.text(.copied) : l10n.text(.copyError),
                            systemImage: copiedErrorRecently ? "checkmark" : "doc.on.doc"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(l10n.text(.errorDetails)) {
                        showErrorDetailsSheet = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(l10n.text(.close)) {
                        viewModel.statusError = nil
                        viewModel.statusErrorReport = nil
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.red.opacity(0.16))
            }

            Divider()

            // Classic Dual-Pane Commander + Optional Collapsible Bottom Drawer
            Group {
                if showBottomDrawer {
                    VSplitView {
                        dualPaneExplorer
                            .frame(minHeight: 240, maxHeight: .infinity)
                        bottomDrawer
                            .frame(minHeight: 140, idealHeight: 210)
                    }
                } else {
                    dualPaneExplorer
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            Divider()

            // Slim WinSCP-Style Bottom Status & Drawer Toggle Bar
            bottomStatusBar
        }
        .onChange(of: activeTransferCount) { oldCount, newCount in
            if newCount > oldCount {
                bottomTab = .transfers
                showBottomDrawer = true
            }
        }
        .sheet(isPresented: $viewModel.showSyncSheet) {
            SyncDialogView(commander: viewModel)
        }
        .sheet(isPresented: $viewModel.showTunnelSheet) {
            TunnelControlView(connection: viewModel.connection)
        }
        .sheet(isPresented: $showErrorDetailsSheet) {
            ErrorDiagnosticSheet(
                report: viewModel.statusErrorReport ?? viewModel.statusError ?? ""
            )
        }
    }

    private var dualPaneExplorer: some View {
        HSplitView {
            // Left Pane: Local macOS Filesystem
            FilePaneView(
                title: l10n.text(.localPaneTitle),
                isRemote: false,
                currentPath: $viewModel.localPath,
                files: viewModel.localFiles,
                selection: $viewModel.selectedLocalIDs,
                isBusy: false,
                protocolBadge: nil,
                onNavigate: { viewModel.navigateLocal(to: $0) },
                onRefresh: { viewModel.refreshLocal() },
                onPrimaryTransfer: { viewModel.uploadSelectedLocal() },
                onNewFolder: { viewModel.createLocalDirectory(name: $0) },
                onRename: { viewModel.renameLocal(file: $0, newName: $1) },
                onDelete: { viewModel.deleteLocal(file: $0) },
                isAccessDenied: viewModel.localAccessDenied,
                onChooseLocalFolder: { viewModel.chooseLocalFolder() }
            )
            .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)

            // Right Pane: Remote SSH/SFTP/SCP Filesystem
            FilePaneView(
                title: "\(l10n.text(.remotePaneTitle)) (\(viewModel.profile.host))",
                isRemote: true,
                currentPath: $viewModel.remotePath,
                files: viewModel.remoteFiles,
                selection: $viewModel.selectedRemoteIDs,
                isBusy: viewModel.isBusy,
                protocolBadge: viewModel.connectionState == .connected ? viewModel.activeProtocolLabel : nil,
                onNavigate: { path in Task { await viewModel.navigateRemote(to: path) } },
                onRefresh: { Task { await viewModel.refreshRemote() } },
                onPrimaryTransfer: { viewModel.downloadSelectedRemote() },
                onNewFolder: { name in Task { await viewModel.createRemoteDirectory(name: name) } },
                onRename: { file, name in Task { await viewModel.renameRemote(file: file, newName: name) } },
                onDelete: { file in Task { await viewModel.deleteRemote(file: file) } },
                onEditRemote: { file in viewModel.editRemoteFileLocally(file) },
                onChmodRemote: { file, mode in Task { await viewModel.chmodRemote(file: file, permissions: mode) } },
                onDropFileURLs: { urls in
                    for url in urls { viewModel.uploadLocalURL(url) }
                }
            )
            .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var bottomStatusBar: some View {
        HStack(spacing: 8) {
            drawerToggleButton(
                tab: .transfers,
                title: "\(l10n.text(.transferQueue)) (\(viewModel.transfers.count))",
                icon: activeTransferCount > 0 ? "arrow.up.arrow.down.circle.fill" : "arrow.up.arrow.down.circle"
            )
            drawerToggleButton(
                tab: .log,
                title: "\(l10n.text(.sessionLog)) (\(viewModel.logs.count))",
                icon: "doc.plaintext"
            )
            drawerToggleButton(
                tab: .terminal,
                title: l10n.text(.splitTerminal),
                icon: "terminal"
            )

            Spacer()

            if activeTransferCount > 0 {
                ProgressView().controlSize(.mini)
                Text("\(activeTransferCount) active")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Button {
                showBottomDrawer.toggle()
            } label: {
                Image(systemName: showBottomDrawer ? "chevron.down" : "chevron.up")
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func drawerToggleButton(tab: BottomTab, title: String, icon: String) -> some View {
        let isActive = showBottomDrawer && bottomTab == tab
        return Button {
            if isActive {
                showBottomDrawer = false
            } else {
                if tab == .terminal && viewModel.embeddedTerminalVM == nil && viewModel.connectionState == .connected {
                    viewModel.showSplitTerminal = false
                    viewModel.toggleSplitTerminal()
                }
                bottomTab = tab
                showBottomDrawer = true
            }
        } label: {
            Label(title, systemImage: icon)
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(isActive ? Color.accentColor.opacity(0.2) : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
    }

    private var statusBadge: some View {
        HStack(spacing: 6) {
            switch viewModel.connectionState {
            case .connected:
                Circle().fill(.green).frame(width: 8, height: 8)
                Text("\(l10n.text(.statusConnected)) · \(viewModel.profile.displayAddress)")
                    .font(.caption)
            case .connecting:
                ProgressView().controlSize(.mini)
                Text(l10n.text(.statusConnecting)).font(.caption)
            case .disconnected:
                Circle().fill(.gray).frame(width: 8, height: 8)
                Text(l10n.text(.statusDisconnected)).font(.caption)
            case .error:
                Circle().fill(.red).frame(width: 8, height: 8)
                Text(l10n.text(.statusError)).font(.caption)
            }
        }
    }

    private var bottomDrawer: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("", selection: $bottomTab) {
                    Text("\(l10n.text(.transferQueue)) (\(viewModel.transfers.count))").tag(BottomTab.transfers)
                    Text("\(l10n.text(.sessionLog)) (\(viewModel.logs.count))").tag(BottomTab.log)
                    Text(l10n.text(.splitTerminal)).tag(BottomTab.terminal)
                }
                .pickerStyle(.segmented)
                .frame(width: 390)

                Spacer()

                if bottomTab == .transfers && !viewModel.transfers.isEmpty {
                    Button(l10n.text(.clearCompleted)) {
                        viewModel.clearCompletedTransfers()
                    }
                    .controlSize(.small)
                }

                if bottomTab == .log && !viewModel.logs.isEmpty {
                    Button(l10n.text(.clear)) {
                        viewModel.logs.removeAll()
                    }
                    .controlSize(.small)
                }

                Button {
                    showBottomDrawer = false
                } label: {
                    Image(systemName: "chevron.down")
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            switch bottomTab {
            case .transfers:
                transferQueueList
            case .log:
                sessionLogList
            case .terminal:
                if let termVM = viewModel.embeddedTerminalVM {
                    PuTTYTerminalView(viewModel: termVM, isEmbedded: true)
                } else {
                    VStack(spacing: 10) {
                        Text(l10n.text(.terminalTitle)).font(.subheadline).foregroundStyle(.secondary)
                        Button(l10n.text(.openTerminal)) {
                            viewModel.showSplitTerminal = false
                            viewModel.toggleSplitTerminal()
                        }
                        .disabled(viewModel.connectionState != .connected)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private var transferQueueList: some View {
        Group {
            if viewModel.transfers.isEmpty {
                Text(l10n.text(.noActiveTransfers))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(viewModel.transfers) { task in
                    HStack(spacing: 10) {
                        Image(systemName: task.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                            .foregroundStyle(task.direction == .upload ? .blue : .green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(task.fileName).font(.caption.bold())
                            Text("\(task.localPath) \(task.direction == .upload ? "→" : "←") \(task.remotePath)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Text(task.usedProtocol)
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.15))
                            .clipShape(Capsule())
                        ProgressView(value: task.progress)
                            .frame(width: 110)
                        Text(statusText(task.status))
                            .font(.caption2)
                            .foregroundStyle(task.status == .failed ? .red : .secondary)
                            .frame(width: 80, alignment: .trailing)
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private var sessionLogList: some View {
        ScrollViewReader { proxy in
            List(viewModel.logs) { entry in
                HStack(alignment: .top, spacing: 8) {
                    Text(Self.logTimeFormatter.string(from: entry.timestamp))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text("[\(entry.level.rawValue)]")
                        .font(.system(.caption2, design: .monospaced).bold())
                        .foregroundStyle(colorForLog(entry.level))
                        .frame(width: 52, alignment: .leading)
                    Text(entry.message)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
                .id(entry.id)
            }
            .listStyle(.plain)
            .onChange(of: viewModel.logs.count) { _, _ in
                if let last = viewModel.logs.last {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
        }
    }

    private func statusText(_ status: TransferStatus) -> String {
        switch status {
        case .pending: return l10n.text(.transferPending)
        case .running: return l10n.text(.transferRunning)
        case .completed: return l10n.text(.transferCompleted)
        case .failed: return l10n.text(.transferFailed)
        case .cancelled: return l10n.text(.transferCancelled)
        }
    }

    private func colorForLog(_ level: SessionLogEntry.Level) -> Color {
        switch level {
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        case .transfer: return .green
        }
    }

    private static let logTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

struct ErrorDiagnosticSheet: View {
    let report: String
    @ObservedObject var l10n = LocalizationManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(l10n.text(.errorReportTitle), systemImage: "ladybug.fill")
                    .font(.title3.bold())
                    .foregroundStyle(.red)
                Spacer()
                Button(l10n.text(.close)) { dismiss() }
            }

            ScrollView {
                Text(report)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))

            HStack {
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(report, forType: .string)
                    copied = true
                } label: {
                    Label(copied ? l10n.text(.copied) : l10n.text(.copyFullReport), systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(width: 640, height: 420)
    }
}
