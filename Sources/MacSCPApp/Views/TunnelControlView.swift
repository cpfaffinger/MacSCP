import SwiftUI
import MacSCPCore

struct TunnelControlView: View {
    let connection: SSHConnectionSession
    @ObservedObject var l10n = LocalizationManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var tunnels: [TunnelConfig]
    @State private var states: [UUID: TunnelRuntimeState] = [:]
    @State private var newType: TunnelType = .local
    @State private var newBind: String = "127.0.0.1"
    @State private var newSourcePort: Int = 8080
    @State private var newDestHost: String = "127.0.0.1"
    @State private var newDestPort: Int = 80
    @State private var errorMessage: String?

    init(connection: SSHConnectionSession) {
        self.connection = connection
        _tunnels = State(initialValue: connection.profile.tunnels)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(l10n.text(.tunnelTitle), systemImage: "network")
                    .font(.title3.bold())
                Spacer()
                Button(l10n.text(.close)) { dismiss() }
            }
            .padding(14)

            Divider()

            // Add new tunnel live
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Picker(l10n.text(.tunnelType), selection: $newType) {
                        ForEach(TunnelType.allCases) { t in
                            Text(l10n.text(t.localizationKey)).tag(t)
                        }
                    }
                    .frame(width: 210)

                    TextField(l10n.text(.bindAddress), text: $newBind)
                        .frame(width: 110)
                    TextField(l10n.text(.sourcePort), value: $newSourcePort, format: .number)
                        .frame(width: 70)

                    if newType != .dynamicSOCKS5 {
                        Text("→")
                        TextField(l10n.text(.destinationHost), text: $newDestHost)
                        TextField(l10n.text(.destinationPort), value: $newDestPort, format: .number)
                            .frame(width: 70)
                    }

                    Button {
                        addAndStartTunnel()
                    } label: {
                        Label(l10n.text(.addTunnel), systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                }

                if let err = errorMessage {
                    Text(err).font(.caption).foregroundStyle(.red)
                }
            }
            .padding(12)

            Divider()

            // Active Tunnels List
            List {
                ForEach(tunnels) { tunnel in
                    let state = states[tunnel.id] ?? connection.tunnelManager?.state(for: tunnel.id) ?? .stopped
                    HStack(spacing: 12) {
                        Circle()
                            .fill(state == .running ? Color.green : Color.gray)
                            .frame(width: 9, height: 9)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(tunnel.summary)
                                .font(.system(.body, design: .monospaced))
                            Text(state == .running ? l10n.text(.tunnelRunning) : l10n.text(.tunnelStopped))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        if state == .running {
                            Button(l10n.text(.stopTunnel)) {
                                Task {
                                    await connection.tunnelManager?.stop(tunnelID: tunnel.id)
                                    refreshStates()
                                }
                            }
                            .controlSize(.small)
                        } else {
                            Button(l10n.text(.startTunnel)) {
                                Task { await startTunnel(tunnel) }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }

                        Button(role: .destructive) {
                            Task {
                                await connection.tunnelManager?.stop(tunnelID: tunnel.id)
                                tunnels.removeAll { $0.id == tunnel.id }
                            }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(width: 720, height: 420)
        .onAppear { refreshStates() }
    }

    private func addAndStartTunnel() {
        let cfg = TunnelConfig(
            name: "Live Tunnel",
            type: newType,
            bindAddress: newBind,
            sourcePort: newSourcePort,
            destinationHost: newDestHost,
            destinationPort: newDestPort,
            autoStart: true
        )
        tunnels.append(cfg)
        Task { await startTunnel(cfg) }
    }

    private func startTunnel(_ cfg: TunnelConfig) async {
        errorMessage = nil
        do {
            try await connection.tunnelManager?.start(tunnel: cfg)
            refreshStates()
        } catch {
            errorMessage = error.localizedDescription
            refreshStates()
        }
    }

    private func refreshStates() {
        guard let mgr = connection.tunnelManager else { return }
        for t in tunnels {
            states[t.id] = mgr.state(for: t.id)
        }
    }
}
