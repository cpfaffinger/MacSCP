# Mac App Store Submission & Direct Notarization Guide

MacSCP is architected to pass **Mac App Store Review** cleanly out of the box using `-DAPP_STORE` + macOS App Sandbox, while also supporting notarized Direct Distribution builds for GitHub Releases.

---

## Why MacSCP Passes Mac App Store Review

- **100% Embedded SSH2/SFTP/SCP/PTY/Tunnel Engine (`libssh2` + OpenSSL 3.6)**: Zero external `/usr/bin/ssh` or `Terminal.app` calls.
- **Full App Sandbox Compliance (`Resources/MacSCP-AppStore.entitlements`)**:
  - `com.apple.security.app-sandbox = true`
  - `com.apple.security.network.client = true` (outgoing SSH/SFTP/SCP connections)
  - `com.apple.security.network.server = true` (local `-L` & dynamic SOCKS5 `-D` tunnels)
  - `com.apple.security.files.user-selected.read-write = true` (`NSOpenPanel` / `NSSavePanel`)
  - `com.apple.security.files.bookmarks.app-scope = true` (persistent Security-Scoped Bookmarks for local folders & `.ppk` key directories)
- **Guideline 2.5.2 Compliance**: Compiling with `-DAPP_STORE` disables the GitHub self-updater completely; updates are delivered exclusively via the Mac App Store.
- **Container-Safe `known_hosts`**: Stored inside `Application Support/MacSCP/known_hosts` when sandboxed.
- **Built-in In-Memory Key Agent**: Works 100% inside the App Sandbox without requiring external Unix domain sockets.
- **Privacy Manifest (`Resources/PrivacyInfo.xcprivacy`)** & **Export Compliance (`ITSAppUsesNonExemptEncryption = false`)** included.
- **Public Privacy Policy**: `https://github.com/cpfaffinger/MacSCP/blob/main/PRIVACY.md`

---

## Step-by-Step: Submitting to the Mac App Store

### 1. Create Certificates & App ID in Apple Developer Portal
1. Open [developer.apple.com/account](https://developer.apple.com/account) → **Identifiers** → register App ID `com.cpfaffinger.MacSCP` (macOS).
2. Under **Certificates**, ensure you have:
   - **Apple Distribution** (installed in your Login Keychain)
   - **Mac Installer Distribution** (`3rd Party Mac Developer Installer`, installed in your Login Keychain)
3. Under **Profiles**, create a **Mac App Store Connect** provisioning profile for `com.cpfaffinger.MacSCP` and download it (e.g., `~/Downloads/MacSCP_AppStore.provisionprofile`).
4. In [App Store Connect](https://appstoreconnect.apple.com) → **My Apps → New App** (macOS, Bundle ID `com.cpfaffinger.MacSCP`, Primary Language English, Privacy Policy URL `https://github.com/cpfaffinger/MacSCP/blob/main/PRIVACY.md`).

### 2. List Your Installed Signing Identities
```bash
security find-identity -v
```

### 3. Build & Sign the Mac App Store `.pkg`
```bash
chmod +x scripts/build_appstore.sh

APPLE_DISTRIBUTION_CERT="Apple Distribution: YOUR NAME (YOUR_TEAM_ID)" \
MAC_INSTALLER_CERT="3rd Party Mac Developer Installer: YOUR NAME (YOUR_TEAM_ID)" \
PROVISIONING_PROFILE="$HOME/Downloads/MacSCP_AppStore.provisionprofile" \
./scripts/build_appstore.sh
```

This outputs `/tmp/MacSCP-appstore-dist/MacSCP-<version>-AppStore.pkg`.

### 4. Upload to App Store Connect
Open Apple's **Transporter** app (from the Mac App Store), drag `MacSCP-<version>-AppStore.pkg` in, and click **Deliver** — or upload via CLI:
```bash
xcrun altool --upload-package "/tmp/MacSCP-appstore-dist/MacSCP-<version>-AppStore.pkg" \
    --type macos \
    --apple-id "YOUR_APPLE_ID" \
    --password "@keychain:AC_PASSWORD"
```

### 5. Recommended App Review Notes
Paste this into **App Review Information → Notes** in App Store Connect:
> MacSCP is a native SFTP/SCP file manager and SSH terminal client using an embedded libssh2 + OpenSSL engine.
> - **Network Server Entitlement (`com.apple.security.network.server`)**: Used solely for user-initiated local SSH port forwarding (`-L`) and local SOCKS5 proxy (`-D`) tunnels bound to `127.0.0.1`.
> - **Security-Scoped Bookmarks (`com.apple.security.files.bookmarks.app-scope`)**: Used to retain read/write access to user-chosen local directories in the dual-pane file browser and user-chosen SSH private key (`.ppk`/OpenSSH) directories across app launches.
> - **Encryption**: Uses only standard SSH2/TLS protocols for authentication and encrypted transport (exempt under EAR).

---

## Bonus: Gatekeeper-Free Direct Distribution (GitHub Releases)

To distribute signed & notarized `.dmg`/`.pkg`/`.zip` builds on GitHub with **zero macOS Gatekeeper warnings**:
```bash
xcrun notarytool store-credentials "MacSCP-Notary" \
    --apple-id "YOUR_APPLE_ID" \
    --team-id "YOUR_TEAM_ID" \
    --password "YOUR_APP_SPECIFIC_PASSWORD"

DEVELOPER_ID_APP="Developer ID Application: YOUR NAME (YOUR_TEAM_ID)" \
DEVELOPER_ID_INSTALLER="Developer ID Installer: YOUR NAME (YOUR_TEAM_ID)" \
NOTARY_PROFILE="MacSCP-Notary" \
./scripts/notarize_direct.sh
```
