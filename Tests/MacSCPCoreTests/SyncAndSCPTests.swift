import XCTest
@testable import MacSCPCore

final class SyncAndSCPTests: XCTestCase {

    func testDirectorySyncDiffDirections() {
        let tOld = Date(timeIntervalSince1970: 1_700_000_000)
        let tNew = Date(timeIntervalSince1970: 1_700_000_500)

        let local: [String: SyncTreeEntry] = [
            "only_local.txt": SyncTreeEntry(relativePath: "only_local.txt", isDirectory: false, size: 100, modifiedAt: tNew),
            "newer_local.txt": SyncTreeEntry(relativePath: "newer_local.txt", isDirectory: false, size: 200, modifiedAt: tNew),
            "newer_remote.txt": SyncTreeEntry(relativePath: "newer_remote.txt", isDirectory: false, size: 300, modifiedAt: tOld),
            "same.txt": SyncTreeEntry(relativePath: "same.txt", isDirectory: false, size: 50, modifiedAt: tOld),
            ".DS_Store": SyncTreeEntry(relativePath: ".DS_Store", isDirectory: false, size: 12, modifiedAt: tNew)
        ]

        let remote: [String: SyncTreeEntry] = [
            "only_remote.txt": SyncTreeEntry(relativePath: "only_remote.txt", isDirectory: false, size: 150, modifiedAt: tNew),
            "newer_local.txt": SyncTreeEntry(relativePath: "newer_local.txt", isDirectory: false, size: 200, modifiedAt: tOld),
            "newer_remote.txt": SyncTreeEntry(relativePath: "newer_remote.txt", isDirectory: false, size: 300, modifiedAt: tNew),
            "same.txt": SyncTreeEntry(relativePath: "same.txt", isDirectory: false, size: 50, modifiedAt: tOld)
        ]

        // Local -> Remote with deleteOrphans
        let l2rConfig = SyncConfiguration(localRoot: "/tmp/l", remoteRoot: "/r", direction: .localToRemote, deleteOrphans: true)
        let l2r = DirectorySyncEngine.computeDiff(localEntries: local, remoteEntries: remote, config: l2rConfig)
        XCTAssertEqual(l2r.first(where: { $0.relativePath == "only_local.txt" })?.action, .upload)
        XCTAssertEqual(l2r.first(where: { $0.relativePath == "newer_local.txt" })?.action, .upload)
        XCTAssertEqual(l2r.first(where: { $0.relativePath == "only_remote.txt" })?.action, .deleteRemote)
        XCTAssertNil(l2r.first(where: { $0.relativePath == "same.txt" }))
        XCTAssertNil(l2r.first(where: { $0.relativePath == ".DS_Store" }))

        // Bidirectional
        let bothConfig = SyncConfiguration(localRoot: "/tmp/l", remoteRoot: "/r", direction: .both, deleteOrphans: false)
        let both = DirectorySyncEngine.computeDiff(localEntries: local, remoteEntries: remote, config: bothConfig)
        XCTAssertEqual(both.first(where: { $0.relativePath == "only_local.txt" })?.action, .upload)
        XCTAssertEqual(both.first(where: { $0.relativePath == "only_remote.txt" })?.action, .download)
        XCTAssertEqual(both.first(where: { $0.relativePath == "newer_local.txt" })?.action, .upload)
        XCTAssertEqual(both.first(where: { $0.relativePath == "newer_remote.txt" })?.action, .download)
    }

    func testSCPProtocolParsers() {
        let header = SCPFallbackService.parseSCPFileHeader("C0644 4096 report.pdf\n")
        XCTAssertEqual(header?.mode, 0o644)
        XCTAssertEqual(header?.size, 4096)
        XCTAssertEqual(header?.filename, "report.pdf")
        XCTAssertNil(SCPFallbackService.parseSCPFileHeader("E\n"))

        XCTAssertEqual(SCPFallbackService.shellQuote("/tmp/it's a file.txt"), "'/tmp/it'\\''s a file.txt'")

        let lsOutput = """
        total 24
        drwxr-xr-x 2 root wheel 4096 2026-01-15 10:20:30.000000000 +0000 app
        -rw-r--r-- 1 deploy staff 12345 2026-01-15 11:00:00.000000000 +0000 config.yaml
        lrwxrwxrwx 1 root root 11 2026-01-15 11:05:00.000000000 +0000 current -> /srv/v2
        """
        let files = SCPFallbackService.parseUnixLsOutput(lsOutput, baseDirectory: "/srv")
        XCTAssertEqual(files.count, 3)
        XCTAssertEqual(files[0].name, "app")
        XCTAssertTrue(files[0].isDirectory)
        XCTAssertEqual(files[0].permissions, 0o755)

        let cfg = files.first(where: { $0.name == "config.yaml" })
        XCTAssertEqual(cfg?.size, 12345)
        XCTAssertEqual(cfg?.permissions, 0o644)

        let link = files.first(where: { $0.name == "current" })
        XCTAssertEqual(link?.isSymlink, true)
        XCTAssertEqual(link?.symlinkTarget, "/srv/v2")
    }

    func testDirectorySyncEndToEndExecutionWithMockRemote() async throws {
        let localDir = FileManager.default.temporaryDirectory.appendingPathComponent("macscp-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: localDir) }

        let localFile = localDir.appendingPathComponent("hello.txt")
        try Data("Hello MacSCP".utf8).write(to: localFile)

        let mockRemote = MockRemoteFS()
        mockRemote.files["/remote/from_server.txt"] = Data("Server Content".utf8)

        let config = SyncConfiguration(
            localRoot: localDir.path,
            remoteRoot: "/remote",
            direction: .both,
            deleteOrphans: false
        )

        let diff = try await DirectorySyncEngine.previewSync(config: config, remote: mockRemote)
        XCTAssertEqual(diff.count, 2)

        let result = await DirectorySyncEngine.executeSync(items: diff, config: config, remote: mockRemote)
        XCTAssertEqual(result.uploadedCount, 1)
        XCTAssertEqual(result.downloadedCount, 1)
        XCTAssertTrue(result.failedItems.isEmpty)

        XCTAssertEqual(mockRemote.files["/remote/hello.txt"], Data("Hello MacSCP".utf8))
        let downloaded = try Data(contentsOf: localDir.appendingPathComponent("from_server.txt"))
        XCTAssertEqual(downloaded, Data("Server Content".utf8))
    }
}

private final class MockRemoteFS: RemoteFileOperations, @unchecked Sendable {
    var files: [String: Data] = [:]
    var dirs: Set<String> = ["/remote"]

    func listDirectory(at remotePath: String) async throws -> [RemoteFile] {
        let prefix = remotePath.hasSuffix("/") ? remotePath : remotePath + "/"
        var result: [RemoteFile] = []
        for (path, data) in files {
            guard path.hasPrefix(prefix) else { continue }
            let rest = String(path.dropFirst(prefix.count))
            if !rest.contains("/") {
                result.append(RemoteFile(name: rest, fullPath: path, isDirectory: false, size: UInt64(data.count), modifiedAt: Date()))
            }
        }
        return result
    }

    func createDirectory(at remotePath: String) async throws {
        dirs.insert(remotePath)
    }

    func deleteFile(at remotePath: String) async throws {
        files.removeValue(forKey: remotePath)
    }

    func deleteDirectory(at remotePath: String) async throws {
        dirs.remove(remotePath)
    }

    func uploadFile(localPath: String, remotePath: String, progress: (@Sendable (UInt64, UInt64) -> Void)?) async throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: localPath))
        files[remotePath] = data
        progress?(UInt64(data.count), UInt64(data.count))
    }

    func downloadFile(remotePath: String, localPath: String, progress: (@Sendable (UInt64, UInt64) -> Void)?) async throws {
        guard let data = files[remotePath] else { throw SCPError.remoteError("Not found") }
        try data.write(to: URL(fileURLWithPath: localPath))
        progress?(UInt64(data.count), UInt64(data.count))
    }
}
