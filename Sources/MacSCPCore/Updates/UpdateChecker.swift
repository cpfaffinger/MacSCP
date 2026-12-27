import Foundation
import CryptoKit

public struct SemanticVersion: Comparable, Equatable, Hashable, CustomStringConvertible, Sendable {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public init?(string: String) {
        var cleaned = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("v") || cleaned.hasPrefix("V") {
            cleaned.removeFirst()
        }
        // Strip optional pre-release/build suffix (e.g. -beta.1)
        if let dash = cleaned.firstIndex(of: "-") {
            cleaned = String(cleaned[..<dash])
        }
        let parts = cleaned.split(separator: ".").compactMap { Int($0) }
        guard parts.count >= 2 && parts.count <= 3 else { return nil }
        self.major = parts[0]
        self.minor = parts[1]
        self.patch = parts.count == 3 ? parts[2] : 0
    }

    public var description: String {
        "\(major).\(minor).\(patch)"
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

public struct GitHubReleaseInfo: Equatable, Sendable {
    public let tagName: String
    public let version: SemanticVersion
    public let title: String
    public let releaseNotes: String
    public let htmlURL: URL
    public let dmgDownloadURL: URL?
    public let pkgDownloadURL: URL?
    public let zipDownloadURL: URL?
    public let checksumsURL: URL?
    public let publishedAt: String?

    public init(
        tagName: String,
        version: SemanticVersion,
        title: String,
        releaseNotes: String,
        htmlURL: URL,
        dmgDownloadURL: URL?,
        pkgDownloadURL: URL?,
        zipDownloadURL: URL?,
        checksumsURL: URL?,
        publishedAt: String?
    ) {
        self.tagName = tagName
        self.version = version
        self.title = title
        self.releaseNotes = releaseNotes
        self.htmlURL = htmlURL
        self.dmgDownloadURL = dmgDownloadURL
        self.pkgDownloadURL = pkgDownloadURL
        self.zipDownloadURL = zipDownloadURL
        self.checksumsURL = checksumsURL
        self.publishedAt = publishedAt
    }
}

public enum UpdateCheckStatus: Equatable, Sendable {
    case upToDate(current: SemanticVersion)
    case updateAvailable(current: SemanticVersion, latest: GitHubReleaseInfo)
}

public enum UpdateError: Error, LocalizedError {
    case invalidResponse
    case noReleasesFound
    case missingDownloadAsset
    case checksumMismatch(expected: String, actual: String)
    case extractionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse: return "Invalid response from GitHub Releases API."
        case .noReleasesFound: return "No published releases found on GitHub."
        case .missingDownloadAsset: return "Release does not contain a downloadable macOS archive."
        case .checksumMismatch(let exp, let act): return "SHA-256 verification failed (expected \(exp), got \(act))."
        case .extractionFailed(let msg): return "Failed to unpack update archive: \(msg)"
        }
    }
}

/// Checks GitHub Releases (`cpfaffinger/MacSCP`) and performs verified in-place macOS `.app` updates.
public enum UpdateChecker {
    public static let defaultRepo = "cpfaffinger/MacSCP"

    private struct RawGitHubRelease: Decodable {
        let tag_name: String
        let name: String?
        let body: String?
        let html_url: String
        let published_at: String?
        let assets: [RawAsset]

        struct RawAsset: Decodable {
            let name: String
            let browser_download_url: String
        }
    }

    public static func parseReleaseJSON(_ data: Data) throws -> GitHubReleaseInfo {
        let raw = try JSONDecoder().decode(RawGitHubRelease.self, from: data)
        guard let version = SemanticVersion(string: raw.tag_name),
              let htmlURL = URL(string: raw.html_url) else {
            throw UpdateError.invalidResponse
        }

        var dmg: URL?
        var pkg: URL?
        var zip: URL?
        var sums: URL?

        for asset in raw.assets {
            let lower = asset.name.lowercased()
            let url = URL(string: asset.browser_download_url)
            if lower.hasSuffix(".dmg") {
                dmg = url
            } else if lower.hasSuffix(".pkg") {
                pkg = url
            } else if lower.hasSuffix(".zip") {
                zip = url
            } else if lower == "sha256sums.txt" {
                sums = url
            }
        }

        return GitHubReleaseInfo(
            tagName: raw.tag_name,
            version: version,
            title: (raw.name?.isEmpty == false ? raw.name! : raw.tag_name),
            releaseNotes: raw.body ?? "",
            htmlURL: htmlURL,
            dmgDownloadURL: dmg,
            pkgDownloadURL: pkg,
            zipDownloadURL: zip,
            checksumsURL: sums,
            publishedAt: raw.published_at
        )
    }

    public static func parseChecksum(named fileName: String, from sumsText: String) -> String? {
        for rawLine in sumsText.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2 else { continue }
            let hash = String(parts[0]).lowercased()
            let name = String(parts[1]).trimmingCharacters(in: CharacterSet(charactersIn: "*./"))
            if name == fileName || name.hasSuffix("/\(fileName)") {
                return hash
            }
        }
        return nil
    }

    public static func checkForUpdates(
        currentVersionString: String = MacSCPVersion.current,
        repo: String = defaultRepo
    ) async throws -> UpdateCheckStatus {
        guard let current = SemanticVersion(string: currentVersionString),
              let apiURL = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else {
            throw UpdateError.invalidResponse
        }

        var req = URLRequest(url: apiURL)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("MacSCP/\(currentVersionString)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 15

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw UpdateError.invalidResponse
        }
        if http.statusCode == 404 {
            throw UpdateError.noReleasesFound
        }
        guard (200..<300).contains(http.statusCode) else {
            throw UpdateError.invalidResponse
        }

        let latest = try parseReleaseJSON(data)
        if latest.version > current {
            return .updateAvailable(current: current, latest: latest)
        }
        return .upToDate(current: current)
    }

    /// Downloads the release `.zip`, verifies its SHA-256 digest against `SHA256SUMS.txt` (if present),
    /// extracts `MacSCP.app`, and schedules a clean swap + relaunch.
    public static func downloadAndInstall(
        release: GitHubReleaseInfo,
        targetAppURL: URL? = nil
    ) async throws -> URL {
        guard let zipURL = release.zipDownloadURL else {
            throw UpdateError.missingDownloadAsset
        }

        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacSCP-Update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let zipFileURL = stagingDir.appendingPathComponent(zipURL.lastPathComponent)
        let (downloadedTmp, _) = try await URLSession.shared.download(from: zipURL)
        try FileManager.default.moveItem(at: downloadedTmp, to: zipFileURL)

        // Verify SHA-256 if SHA256SUMS.txt exists in release
        if let sumsURL = release.checksumsURL,
           let (sumsData, _) = try? await URLSession.shared.data(from: sumsURL),
           let sumsText = String(data: sumsData, encoding: .utf8),
           let expectedHash = parseChecksum(named: zipURL.lastPathComponent, from: sumsText) {
            let zipBytes = try Data(contentsOf: zipFileURL)
            let actualHash = SHA256.hash(data: zipBytes).map { String(format: "%02x", $0) }.joined()
            guard actualHash == expectedHash else {
                throw UpdateError.checksumMismatch(expected: expectedHash, actual: actualHash)
            }
        }

        // Extract using macOS ditto (preserves code signatures, symlinks, and bundle metadata)
        let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-xk", zipFileURL.path, extractDir.path]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw UpdateError.extractionFailed("ditto exited with status \(proc.terminationStatus)")
        }

        let extractedApp = extractDir.appendingPathComponent("MacSCP.app")
        guard FileManager.default.fileExists(atPath: extractedApp.path) else {
            throw UpdateError.extractionFailed("MacSCP.app not found inside archive.")
        }

        let destination: URL
        if let targetAppURL {
            destination = targetAppURL
        } else if Bundle.main.bundleURL.pathExtension == "app" {
            destination = Bundle.main.bundleURL
        } else {
            destination = URL(fileURLWithPath: "/Applications/MacSCP.app")
        }

        // Launch detached helper to swap app after current process exits, then reopen MacSCP.app
        let pid = ProcessInfo.processInfo.processIdentifier
        let swapScript = """
        #!/bin/bash
        sleep 1
        while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done
        rm -rf "\(destination.path)"
        mv "\(extractedApp.path)" "\(destination.path)"
        xattr -dr com.apple.quarantine "\(destination.path)" 2>/dev/null || true
        open "\(destination.path)"
        rm -rf "\(stagingDir.path)"
        """
        let scriptURL = stagingDir.appendingPathComponent("apply_update.sh")
        try swapScript.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/bash")
        launcher.arguments = [scriptURL.path]
        try launcher.run()

        return destination
    }
}
