import SwiftUI
import MacSCPCore

struct HostKeyPromptView: View {
    let challenge: HostKeyChallenge
    let onDecision: (HostKeyPromptDecision) -> Void
    @ObservedObject var l10n = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: challenge.isMismatch ? "exclamationmark.octagon.fill" : "shield.lefthalf.filled")
                    .font(.largeTitle)
                    .foregroundStyle(challenge.isMismatch ? .red : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(challenge.isMismatch ? l10n.text(.hostKeyChangedTitle) : l10n.text(.hostKeyUnknownTitle))
                        .font(.headline)
                    Text("\(challenge.host):\(challenge.port) (\(challenge.algorithm))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Text(challenge.isMismatch ? l10n.text(.hostKeyChangedMessage) : l10n.text(.hostKeyUnknownMessage))
                .font(.callout)

            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Received Fingerprint:")
                        .font(.caption.bold())
                    Text(challenge.fingerprintSHA256)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)

                    if let expected = challenge.expectedFingerprintSHA256 {
                        Divider()
                        Text("Previously Stored Fingerprint:")
                            .font(.caption.bold())
                            .foregroundStyle(.red)
                        Text(expected)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                }
                .padding(6)
            }

            HStack {
                Button(l10n.text(.hostKeyReject), role: .cancel) {
                    onDecision(.reject)
                }
                Spacer()
                Button(l10n.text(.hostKeyAcceptOnce)) {
                    onDecision(.acceptOnce)
                }
                Button(l10n.text(.hostKeyAcceptAndSave)) {
                    onDecision(.acceptAndSave)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
