# SCP for Mac (MacSCP)

**SCP for Mac** (open-source repository: **MacSCP**) is a native macOS desktop application combining the classic **WinSCP Commander** experience, a **1:1 PuTTY Terminal** port, **PuTTYgen** key management, and a **Pageant** SSH Key Agent into one fast SwiftUI + AppKit app.

Built natively in Swift for Apple Silicon & macOS — **100% embedded in-process SSH2/SFTP/SCP/PTY/Tunnel engine (`libssh2` + OpenSSL 3.6)** — **no Electron, no external `/usr/bin/ssh` CLI dependency, and no macOS Terminal.app wrapper**.

![SCP for Mac — Dual-Pane SFTP/SCP Commander](docs/screenshots/main-window-commander.png)

![SCP for Mac — Saved Sessions & Quick Connect](docs/screenshots/main-window-dashboard.png)

---

## Features

### 100% Embedded SSH2 Engine (`libssh2` + OpenSSL 3.6)
- **Zero External SSH Binary**: All SSH2 handshakes, SFTP v3, SCP fallback, interactive PTY channels, and port forwarding tunnels run completely in-process inside MacSCP (App Sandbox–ready).
- **Modern Cryptography**: Full support for `rsa-sha2-512`, `rsa-sha2-256`, `ssh-ed25519`, `ecdsa-sha2-nistp256/384/521`, `curve25519-sha256`, `aes256-gcm`, `chacha20-poly1305`, and `aes256-ctr`.
- **In-Memory Private Key Auth**: Decrypted `.ppk` v2/v3 and OpenSSH keys are authenticated directly from RAM (`libssh2_userauth_publickey_frommemory`) and wiped immediately — never written to temporary files on disk.

### WinSCP Commander (Dual-Pane SFTP & SCP)
- **Classic Commander Layout**: Local macOS filesystem on the left, remote SSH server on the right, with a WinSCP-style collapsible transfer queue drawer (auto-shown on active transfers).
- **SFTP v3 with Automatic SCP Fallback**: Uses embedded `libssh2` SFTP v3 and automatically falls back to embedded `libssh2` SCP when SFTP is unavailable on minimal or embedded hosts.
- **Full File Management**: Drag & Drop uploads from Finder, recursive folder uploads/downloads, rename, delete, mkdir, `chmod` permissions dialog (symbolic + octal), hidden file toggle, copyable error diagnostics, and live Transfer Queue & Session Log.
- **Edit Remote Files Locally**: Open any remote file in your preferred macOS editor — MacSCP watches for saves and uploads changes automatically.
- **Directory Synchronization**: Local → Remote, Remote → Local, and Bidirectional sync with size/timestamp comparison, orphan deletion option, exclusion globs, and interactive diff preview before executing.

### Native 1:1 PuTTY Terminal for macOS
- **Built-in Terminal Emulator**: Powered directly by `SwiftTerm` + embedded non-blocking `libssh2` PTY channels (full `xterm-256color`, alternate screen for `vim`/`htop`/`tmux`, scrollback, dynamic PTY resizing).
- **1-Click & `⌘P` Integration**: Press `⌘P` (or click **PuTTY**) from any connected Commander session to open a PuTTY terminal tab right in your current remote directory, or toggle an embedded split-pane terminal.
- **PuTTY Behavior & Themes**: Classic PuTTY right-click paste, copy-on-select, configurable fonts & sizes, session output logging to file, and color palettes (**PuTTY Classic**, Dracula, Solarized Dark/Light, Nord, One Dark, Gruvbox Dark).

### PPK v2/v3, OpenSSH Keys & PuTTYgen
- **Native `.ppk` Support**: Pure-Swift parser and serializer for **PuTTY `.ppk` v3** (Argon2d/Argon2i/Argon2id + AES-256-CBC + HMAC-SHA256) and **`.ppk` v2** (SHA-1 + AES-256-CBC + HMAC-SHA1).
- **OpenSSH & PEM Support**: Parses and writes unencrypted and `bcrypt` + `aes256-ctr`/`aes256-cbc` encrypted OpenSSH private keys (`Ed25519`, `ECDSA P-256/P-384/P-521`, `RSA`).
- **Built-in Key Generator (PuTTYgen)**: Generate new key pairs, inspect SHA-256 / MD5 fingerprints & `authorized_keys` lines, and convert bidirectionally between `.ppk` v2/v3 and OpenSSH.

### SSH Key Agent (Pageant) & macOS `ssh-agent`
- **Built-in Key Agent**: Load `.ppk` and OpenSSH keys into memory and serve them over a local OpenSSH-compatible Unix domain socket (`agent.sock`).
- **Native macOS `ssh-agent` Integration**: Reads identities from `SSH_AUTH_SOCK` and delegates signing transparently.
- **SSH Agent Forwarding** toggle per session.

### SSH Tunneling & Port Forwarding
- **Local Port Forwarding (`-L`)**
- **Remote Port Forwarding (`-R`)**
- **Dynamic SOCKS5 Proxy (`-D`)**
- Configure per-session auto-start tunnels or start/stop tunnels live during an active session.

### Session Management, Keychain & Importers
- **Site Manager**: Organize hosts in folders with macOS **Keychain** credential storage and `~/.ssh/known_hosts` host-key verification (including hashed `|1|...` entries and interactive Trust-on-First-Use prompts).
- **WinSCP `.ini` Importer**: Imports folder hierarchies, hosts, ports, protocols, PPK paths, and keepalive settings.
- **PuTTY `.reg` Importer**: Imports saved sessions, terminal fonts/scrollback, PPK paths, and `PortForwardings` (`L`/`R`/`D` tunnels).

### Multilingual UI
- **English** (default) and **German (Deutsch)**, switchable live in the toolbar or Settings with zero restart required.

---

## Installation & Updates

### Option 1: One-Line Installer / Updater (Recommended)

Install or update MacSCP directly to `/Applications/MacSCP.app` (with automatic SHA-256 verification):

```bash
curl -fsSL https://raw.githubusercontent.com/cpfaffinger/MacSCP/main/scripts/install.sh | bash
```

### Option 2: macOS Installer Packages (GitHub Releases)

Download the latest release from [GitHub Releases](https://github.com/cpfaffinger/MacSCP/releases/latest):

- **`.dmg` Disk Image** (`MacSCP-<version>-arm64.dmg`): Open and drag **MacSCP.app** into **Applications**.
- **`.pkg` macOS Installer** (`MacSCP-<version>-arm64.pkg`): Double-click to install or upgrade in `/Applications`.

> **macOS Gatekeeper Notice (Unsigned Open-Source Releases):**
> Because community builds distributed on GitHub are currently ad-hoc signed (unless signed & notarized with an Apple Developer ID certificate), macOS Gatekeeper may display *"Apple could not verify MacSCP is free of malware"* when opening a downloaded `.pkg` or `.dmg`.
>
> - **Easiest (no warning):** Use the one-line installer above (`install.sh`), which downloads directly via `curl`, verifies `SHA256SUMS.txt`, and clears the quarantine flag automatically.
> - **For `.pkg`:** After the warning appears, open **System Settings → Privacy & Security → Open Anyway**, or run:
>   ```bash
>   xattr -d com.apple.quarantine ~/Downloads/MacSCP-*.pkg && open ~/Downloads/MacSCP-*.pkg
>   ```
> - **For `.dmg`:** Drag `MacSCP.app` into `/Applications`, then run:
>   ```bash
>   xattr -dr com.apple.quarantine /Applications/MacSCP.app
>   ```

### Option 3: Built-in In-App Auto-Updater

Open **MacSCP → Check for Updates…** from the menu bar (or click the green version badge in the toolbar when a new release is detected). MacSCP checks GitHub Releases, verifies the `SHA256SUMS.txt` digest, swaps the app bundle, and relaunches automatically.

---

## Requirements

- macOS 15.0 or later
- Xcode 16+ / Swift 6.0+ (only required when building from source)

---

## Building from Source & Packaging Releases

Build outside the repository directory (recommended if stored in cloud-synced folders such as OneDrive):

```bash
# Build & package MacSCP.app
chmod +x scripts/build_app.sh
./scripts/build_app.sh release

# Launch the desktop app
open dist/MacSCP.app
```

Open the Xcode project with `open MacSCP.xcodeproj`. The shared **MacSCP** scheme has an **AppStore** archive configuration that uses the App Store entitlements and the `MacSCP App Store` provisioning profile. To regenerate the project from its checked-in XcodeGen spec, run `xcodegen generate`.

Or run directly with Swift Package Manager:

```bash
swift build --scratch-path /tmp/MacSCP-build
```

## Running Tests

```bash
swift test --scratch-path /tmp/MacSCP-build
```

The test suite verifies:
- RFC 7693 BLAKE2b and RFC 9106 Argon2d / Argon2i / Argon2id test vectors
- PuTTY `.ppk` v2 & v3 encryption, decryption, MAC validation, and OpenSSH `ssh-keygen` interoperability
- Live POSIX `AF_UNIX` SSH Agent protocol listing and cryptographic signing
- WinSCP `.ini` and PuTTY `.reg` (including tunnel forwarding) imports
- Directory synchronization diffing and SCP protocol / `ls` output parsing
- `known_hosts` verification (plain, custom ports, hashed entries, mismatch detection)
- 100% English/German localization key parity

---

## Project Structure

```text
MacSCP/
├── Package.swift
├── Resources/Info.plist
├── scripts/build_app.sh
├── Sources/
│   ├── MacSCPCore/
│   │   ├── Agent/          # Built-in Pageant socket server & macOS ssh-agent client
│   │   ├── Crypto/         # BLAKE2b, Argon2, bcrypt-pbkdf, AES, PPK v2/v3, OpenSSH codecs
│   │   ├── Localization/   # Runtime EN / DE string catalogs
│   │   ├── Models/         # SessionProfile, RemoteFile, TransferTask, Sync, Tunnels
│   │   ├── SSH/            # SSH auth, KnownHosts, SFTP, SCP fallback, Sync, Tunnels, PTY shell
│   │   └── Storage/        # Keychain, SessionStore, WinSCP.ini & PuTTY.reg importers
│   └── MacSCPApp/
│       ├── MacSCPApp.swift
│       ├── AppState.swift
│       └── Views/          # Commander, PuTTY Terminal, Site Manager, Sync, Tunnels, PuTTYgen, Agent
└── Tests/MacSCPCoreTests/
```

## License & Privacy

- MIT License — see [LICENSE](LICENSE).
- Privacy Policy (zero tracking, zero telemetry) — see [PRIVACY.md](PRIVACY.md).
- Mac App Store & Developer ID Notarization Guide — see [docs/APP_STORE_SUBMISSION.md](docs/APP_STORE_SUBMISSION.md).
