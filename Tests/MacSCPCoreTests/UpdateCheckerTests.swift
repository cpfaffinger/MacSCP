import XCTest
@testable import MacSCPCore

final class UpdateCheckerTests: XCTestCase {

    func testSemanticVersionComparison() {
        let v100 = SemanticVersion(string: "1.0.0")!
        let v101 = SemanticVersion(string: "v1.0.1")!
        let v110 = SemanticVersion(string: "v1.1.0")!
        let v200 = SemanticVersion(string: "2.0")!

        XCTAssertTrue(v100 < v101)
        XCTAssertTrue(v101 < v110)
        XCTAssertTrue(v110 < v200)
        XCTAssertEqual(SemanticVersion(string: "v1.0.0-beta.1"), v100)
        XCTAssertNil(SemanticVersion(string: "not-a-version"))
    }

    func testParseGitHubReleaseAndChecksums() throws {
        let json = """
        {
          "tag_name": "v1.2.0",
          "name": "MacSCP 1.2.0",
          "body": "Added new features.",
          "html_url": "https://github.com/cpfaffinger/MacSCP/releases/tag/v1.2.0",
          "published_at": "2026-12-27T10:00:00Z",
          "assets": [
            {
              "name": "MacSCP-1.2.0-arm64.dmg",
              "browser_download_url": "https://github.com/cpfaffinger/MacSCP/releases/download/v1.2.0/MacSCP-1.2.0-arm64.dmg"
            },
            {
              "name": "MacSCP-1.2.0-arm64.pkg",
              "browser_download_url": "https://github.com/cpfaffinger/MacSCP/releases/download/v1.2.0/MacSCP-1.2.0-arm64.pkg"
            },
            {
              "name": "MacSCP-1.2.0-arm64.zip",
              "browser_download_url": "https://github.com/cpfaffinger/MacSCP/releases/download/v1.2.0/MacSCP-1.2.0-arm64.zip"
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://github.com/cpfaffinger/MacSCP/releases/download/v1.2.0/SHA256SUMS.txt"
            }
          ]
        }
        """

        let info = try UpdateChecker.parseReleaseJSON(Data(json.utf8))
        XCTAssertEqual(info.version, SemanticVersion(major: 1, minor: 2, patch: 0))
        XCTAssertEqual(info.title, "MacSCP 1.2.0")
        XCTAssertEqual(info.dmgDownloadURL?.lastPathComponent, "MacSCP-1.2.0-arm64.dmg")
        XCTAssertEqual(info.pkgDownloadURL?.lastPathComponent, "MacSCP-1.2.0-arm64.pkg")
        XCTAssertEqual(info.zipDownloadURL?.lastPathComponent, "MacSCP-1.2.0-arm64.zip")
        XCTAssertEqual(info.checksumsURL?.lastPathComponent, "SHA256SUMS.txt")

        let sums = """
        aaaa1111bbbb2222  MacSCP-1.2.0-arm64.dmg
        cccc3333dddd4444  MacSCP-1.2.0-arm64.zip
        """
        XCTAssertEqual(UpdateChecker.parseChecksum(named: "MacSCP-1.2.0-arm64.zip", from: sums), "cccc3333dddd4444")
        XCTAssertNil(UpdateChecker.parseChecksum(named: "other.zip", from: sums))
    }
}
