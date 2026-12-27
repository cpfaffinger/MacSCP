# Privacy Policy — SCP for Mac (MacSCP)

**Last updated:** December 2026

SCP for Mac (MacSCP) is a local, open-source macOS SFTP, SCP, and SSH terminal client. Your privacy and security are fundamental to how SCP for Mac is designed.

## Data Collection
- **SCP for Mac does not collect, transmit, sell, or share any personal data, telemetry, analytics, crash logs, or usage statistics.**
- There are **no** third-party advertising, tracking, or analytics SDKs embedded in SCP for Mac.

## Local Storage & Security
- **Saved Sessions & Preferences:** Stored exclusively on your Mac inside macOS Application Support (`sessions.json` and `known_hosts`).
- **Passwords & Key Passphrases:** Stored exclusively in your local **macOS Keychain** using Apple Security Services.
- **Private Keys (`.ppk` / OpenSSH):** Decrypted strictly in RAM during SSH authentication and wiped immediately after use. Private keys are never uploaded or sent anywhere except cryptographic signatures to the SSH server you explicitly connect to.
- **Network Connections:** All SSH, SFTP, SCP, and port forwarding connections are established directly between your Mac and the remote servers you configure.

## Contact
If you have questions about this privacy policy, please open an issue at:
https://github.com/cpfaffinger/MacSCP/issues
