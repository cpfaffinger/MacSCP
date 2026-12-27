import XCTest
@testable import MacSCPCore

final class ImporterTests: XCTestCase {

    func testWinSCPIniImport() {
        let ini = """
        [Sessions\\Default%20Settings]
        HostName=ignored.example.com

        [Sessions\\Production%2FEU%2FWeb%20Server%2001]
        HostName=web01.example.com
        PortNumber=2222
        UserName=deploy
        FSProtocol=5
        PublicKeyFile=C:\\Users\\admin\\.ssh\\prod.ppk
        RemoteDirectory=/var/www/html
        LocalDirectory=C:\\Projects\\site
        AgentFwd=1
        PingIntervalSecs=45

        [Sessions\\Legacy%20Router]
        HostName=192.168.1.1
        UserName=root
        FSProtocol=0
        TryAgent=0
        """

        let imported = WinSCPImporter.parse(iniText: ini)
        XCTAssertEqual(imported.count, 2)

        let web = imported[0]
        XCTAssertEqual(web.name, "Web Server 01")
        XCTAssertEqual(web.folder, "Production/EU")
        XCTAssertEqual(web.host, "web01.example.com")
        XCTAssertEqual(web.port, 2222)
        XCTAssertEqual(web.username, "deploy")
        XCTAssertEqual(web.authMethod, .privateKey)
        XCTAssertEqual(web.privateKeyPath, "C:\\Users\\admin\\.ssh\\prod.ppk")
        XCTAssertEqual(web.remoteStartDirectory, "/var/www/html")
        XCTAssertTrue(web.enableAgentForwarding)
        XCTAssertEqual(web.keepaliveIntervalSeconds, 45)

        let router = imported[1]
        XCTAssertEqual(router.name, "Legacy Router")
        XCTAssertEqual(router.protocolType, .scp)
        XCTAssertEqual(router.port, 22)
        XCTAssertEqual(router.authMethod, .password)
    }

    func testWinSCPIniExportRoundTrip() {
        let sessions = [
            SessionProfile(
                name: "Web Server 01",
                folder: "Production/EU",
                protocolType: .sftpWithSCPFallback,
                host: "web01.example.com",
                port: 2222,
                username: "deploy",
                authMethod: .privateKey,
                privateKeyPath: "/Users/test/OneDrive/SSH Keys/prod.ppk",
                enableAgentForwarding: true,
                keepaliveIntervalSeconds: 45,
                remoteStartDirectory: "/var/www/my site",
                localStartDirectory: "/Users/test/Projects"
            ),
            SessionProfile(
                name: "Legacy Switch",
                folder: "",
                protocolType: .scp,
                host: "10.0.0.1",
                port: 22,
                username: "admin",
                authMethod: .password,
                keepaliveIntervalSeconds: 0
            )
        ]

        let exportedINI = WinSCPImporter.exportINI(sessions: sessions)
        XCTAssertTrue(exportedINI.contains("[Sessions\\Production%2FEU%2FWeb%20Server%2001]"))
        XCTAssertTrue(exportedINI.contains("[Sessions\\Legacy%20Switch]"))

        let reimported = WinSCPImporter.parse(iniText: exportedINI)
        XCTAssertEqual(reimported.count, 2)

        let web = reimported.first(where: { $0.name == "Web Server 01" })
        XCTAssertEqual(web?.folder, "Production/EU")
        XCTAssertEqual(web?.host, "web01.example.com")
        XCTAssertEqual(web?.port, 2222)
        XCTAssertEqual(web?.username, "deploy")
        XCTAssertEqual(web?.privateKeyPath, "/Users/test/OneDrive/SSH Keys/prod.ppk")
        XCTAssertEqual(web?.enableAgentForwarding, true)
        XCTAssertEqual(web?.keepaliveIntervalSeconds, 45)
        XCTAssertEqual(web?.remoteStartDirectory, "/var/www/my site")
        XCTAssertEqual(web?.localStartDirectory, "/Users/test/Projects")

        let legacy = reimported.first(where: { $0.name == "Legacy Switch" })
        XCTAssertEqual(legacy?.folder, "")
        XCTAssertEqual(legacy?.protocolType, .scp)
        XCTAssertEqual(legacy?.authMethod, .password)
    }

    func testPuTTYRegImportWithPortForwardings() {
        let reg = """
        Windows Registry Editor Version 5.00

        [HKEY_CURRENT_USER\\Software\\SimonTatham\\PuTTY\\Sessions\\Default%20Settings]
        "HostName"=""

        [HKEY_CURRENT_USER\\Software\\SimonTatham\\PuTTY\\Sessions\\Bastion%20Prod]
        "HostName"="bastion.corp.local"
        "PortNumber"=dword:000008ae
        "UserName"="ops"
        "PublicKeyFile"="C:\\\\Keys\\\\bastion.ppk"
        "AgentFwd"=dword:00000001
        "PingIntervalSecs"=dword:0000003c
        "ScrollbackLines"=dword:00004e20
        "Font"="Consolas"
        "FontHeight"=dword:0000000e
        "TerminalType"="xterm-256color"
        "PortForwardings"="L8080=127.0.0.1:80,R9000=localhost:3000,D1080,4L127.0.0.1:5432=db.internal:5432"
        """

        let imported = PuTTYImporter.parse(regText: reg)
        XCTAssertEqual(imported.count, 1)

        let bastion = imported[0]
        XCTAssertEqual(bastion.name, "Bastion Prod")
        XCTAssertEqual(bastion.host, "bastion.corp.local")
        XCTAssertEqual(bastion.port, 2222)
        XCTAssertEqual(bastion.username, "ops")
        XCTAssertEqual(bastion.privateKeyPath, "C:\\Keys\\bastion.ppk")
        XCTAssertTrue(bastion.enableAgentForwarding)
        XCTAssertEqual(bastion.keepaliveIntervalSeconds, 60)
        XCTAssertEqual(bastion.terminalSettings.scrollbackLines, 20000)
        XCTAssertEqual(bastion.terminalSettings.fontName, "Menlo")
        XCTAssertEqual(bastion.terminalSettings.fontSize, 14)

        XCTAssertEqual(bastion.tunnels.count, 4)
        XCTAssertEqual(bastion.tunnels[0].type, .local)
        XCTAssertEqual(bastion.tunnels[0].sourcePort, 8080)
        XCTAssertEqual(bastion.tunnels[0].destinationHost, "127.0.0.1")
        XCTAssertEqual(bastion.tunnels[0].destinationPort, 80)

        XCTAssertEqual(bastion.tunnels[1].type, .remote)
        XCTAssertEqual(bastion.tunnels[1].sourcePort, 9000)
        XCTAssertEqual(bastion.tunnels[1].destinationPort, 3000)

        XCTAssertEqual(bastion.tunnels[2].type, .dynamicSOCKS5)
        XCTAssertEqual(bastion.tunnels[2].sourcePort, 1080)

        XCTAssertEqual(bastion.tunnels[3].type, .local)
        XCTAssertEqual(bastion.tunnels[3].sourcePort, 5432)
        XCTAssertEqual(bastion.tunnels[3].destinationHost, "db.internal")
        XCTAssertEqual(bastion.tunnels[3].destinationPort, 5432)
    }

    func testWindowsPPKPathDetectionAndMigration() {
        let paths = [
            "C:\\Users\\cp\\OneDrive\\SSH Keys\\srv1\\srv1.ppk",
            "C:\\Users\\cp\\OneDrive\\SSH Keys\\srv2\\srv2.ppk",
            "C:\\Users\\cp\\OneDrive\\SSH Keys\\nested\\sub\\srv3.ppk"
        ]
        let detected = PathMigrationEngine.detectCommonBaseFolder(from: paths)
        XCTAssertEqual(detected, "C:\\Users\\cp\\OneDrive\\SSH Keys")

        let migrated = PathMigrationEngine.migratePath(
            "C:\\Users\\cp\\OneDrive\\SSH Keys\\srv1\\srv1.ppk",
            windowsBase: detected ?? "",
            macTarget: "/Users/cpfaffinger/Library/CloudStorage/OneDrive-Persönlich/SSH Keys"
        )
        XCTAssertEqual(migrated, "/Users/cpfaffinger/Library/CloudStorage/OneDrive-Persönlich/SSH Keys/srv1/srv1.ppk")

        let s1 = SessionProfile(
            name: "srv1",
            folder: "backup",
            host: "srv1.example.com",
            username: "root",
            authMethod: .privateKey,
            privateKeyPath: "C:\\Users\\cp\\OneDrive\\SSH Keys\\srv1\\srv1.ppk",
            localStartDirectory: "C:\\Users\\cp\\Documents"
        )
        let migratedSessions = PathMigrationEngine.applyMigration(
            to: [s1],
            keyWindowsBase: "C:\\Users\\cp\\OneDrive\\SSH Keys",
            keyMacTarget: "/Users/test/SSH Keys",
            resetWindowsLocalDirsToHome: true
        )
        XCTAssertEqual(migratedSessions[0].privateKeyPath, "/Users/test/SSH Keys/srv1/srv1.ppk")
        XCTAssertFalse(PathMigrationEngine.isWindowsPath(migratedSessions[0].localStartDirectory))
    }

    func testSSHErrorFormatterIncludesDiagnosticDetails() {
        let err = SSHTransportError.authenticationFailed(details: "Permission denied (publickey).")
        let short = SSHErrorFormatter.shortDescription(err)
        XCTAssertTrue(short.contains("Permission denied"))

        let profile = SessionProfile(name: "Test", host: "example.com", port: 22, username: "root")
        let report = SSHErrorFormatter.fullDiagnosticReport(
            error: err,
            profile: profile,
            recentLogs: [SessionLogEntry(level: .error, message: "Permission denied (publickey).")]
        )
        XCTAssertTrue(report.contains("example.com"))
        XCTAssertTrue(report.contains("Permission denied"))
        XCTAssertTrue(report.contains("SCP for Mac Connection Error Report"))
    }
}
