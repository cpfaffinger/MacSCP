import Foundation

/// Imports saved sites and folder hierarchy from WinSCP `.ini` configuration files.
public enum WinSCPImporter {
    public static func parse(iniText: String) -> [SessionProfile] {
        let lines = iniText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var currentSection: String?
        var sections: [(name: String, values: [String: String])] = []
        var currentValues: [String: String] = [:]

        func flush() {
            if let sec = currentSection {
                sections.append((sec, currentValues))
            }
            currentSection = nil
            currentValues = [:]
        }

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix(";") || line.hasPrefix("#") {
                continue
            }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                flush()
                currentSection = String(line.dropFirst().dropLast())
            } else if let eq = line.firstIndex(of: "=") {
                let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
                let val = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                currentValues[key] = val
            }
        }
        flush()

        var profiles: [SessionProfile] = []
        for (sectionName, values) in sections {
            guard sectionName.hasPrefix("Sessions\\") else { continue }
            let encodedPath = String(sectionName.dropFirst("Sessions\\".count))
            // Skip WinSCP default settings entry
            if encodedPath.lowercased() == "default%20settings" || encodedPath.lowercased() == "default settings" {
                continue
            }
            guard let host = values["HostName"].map(urlDecode), !host.isEmpty else {
                continue
            }

            let decodedPath = urlDecode(encodedPath)
            let parts = decodedPath.split(separator: "/").map(String.init)
            let sessionName = parts.last ?? host
            let folder = parts.count > 1 ? parts.dropLast().joined(separator: "/") : ""

            let port = Int(values["PortNumber"] ?? "") ?? 22
            let username = urlDecode(values["UserName"] ?? "")
            let keyFileRaw = urlDecode(values["PublicKeyFile"] ?? "")
            let keyFile = keyFileRaw.isEmpty ? nil : keyFileRaw

            // WinSCP FSProtocol: 0 = SCP, 2 = SFTP (SCP fallback), 5 = SFTP
            let fsProto = Int(values["FSProtocol"] ?? "5") ?? 5
            let protocolType: FileProtocolType
            switch fsProto {
            case 0: protocolType = .scp
            case 2: protocolType = .sftpWithSCPFallback
            default: protocolType = .sftpWithSCPFallback
            }

            let tryAgent = (values["TryAgent"] ?? "1") == "1"
            let agentFwd = (values["AgentFwd"] ?? "0") == "1"
            let keepalive = Int(values["PingIntervalSecs"] ?? "30") ?? 30
            let remoteDir = urlDecode(values["RemoteDirectory"] ?? "")
            let localDir = urlDecode(values["LocalDirectory"] ?? "")

            let authMethod: AuthMethodType
            if keyFile != nil {
                authMethod = .privateKey
            } else if tryAgent && (values["Password"] ?? "").isEmpty {
                authMethod = .sshAgent
            } else {
                authMethod = .password
            }

            let profile = SessionProfile(
                name: sessionName,
                folder: folder,
                protocolType: protocolType,
                host: host,
                port: port,
                username: username,
                authMethod: authMethod,
                privateKeyPath: keyFile,
                saveCredentialsInKeychain: true,
                enableAgentForwarding: agentFwd,
                keepaliveIntervalSeconds: keepalive,
                remoteStartDirectory: remoteDir,
                localStartDirectory: localDir,
                notes: "Imported from WinSCP.ini"
            )
            profiles.append(profile)
        }
        return profiles
    }

    public static func importFile(at url: URL) throws -> [SessionProfile] {
        let data = try Data(contentsOf: url)
        let text = decodeTextAuto(data)
        return parse(iniText: text)
    }

    // MARK: - WinSCP .ini Export

    /// Exports saved sessions (including nested folder hierarchy, key paths, protocols, keepalive,
    /// and start directories) into a standard WinSCP `.ini` file format.
    public static func exportINI(sessions: [SessionProfile]) -> String {
        var lines: [String] = [
            "; Exported by SCP for Mac v\(MacSCPVersion.current)",
            "[Configuration\\Interface]",
            "RandomSeedFile=.\\winscp.rnd",
            ""
        ]

        let sorted = sessions.sorted { a, b in
            if a.folder != b.folder {
                return a.folder.localizedCaseInsensitiveCompare(b.folder) == .orderedAscending
            }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        var usedSectionKeys = Set<String>()

        for session in sorted {
            let trimmedFolder = session.folder.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            let baseName = session.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? session.host
                : session.name.trimmingCharacters(in: .whitespacesAndNewlines)

            var rawPath = trimmedFolder.isEmpty ? baseName : "\(trimmedFolder)/\(baseName)"
            var suffix = 2
            while usedSectionKeys.contains(rawPath.lowercased()) {
                rawPath = trimmedFolder.isEmpty ? "\(baseName) (\(suffix))" : "\(trimmedFolder)/\(baseName) (\(suffix))"
                suffix += 1
            }
            usedSectionKeys.insert(rawPath.lowercased())

            let encodedSection = urlEncodeSectionPath(rawPath)
            lines.append("[Sessions\\\(encodedSection)]")
            lines.append("HostName=\(urlEncodeValue(session.host))")
            lines.append("PortNumber=\(session.port)")
            if !session.username.isEmpty {
                lines.append("UserName=\(urlEncodeValue(session.username))")
            }

            let fsProto: Int
            switch session.protocolType {
            case .scp: fsProto = 0
            case .sftpWithSCPFallback: fsProto = 2
            case .sftp, .sshOnly: fsProto = 5
            }
            lines.append("FSProtocol=\(fsProto)")

            if let keyPath = session.privateKeyPath, !keyPath.isEmpty {
                lines.append("PublicKeyFile=\(urlEncodeValue(keyPath))")
            }

            lines.append("TryAgent=\(session.authMethod == .sshAgent ? 1 : 0)")
            lines.append("AgentFwd=\(session.enableAgentForwarding ? 1 : 0)")
            lines.append("PingIntervalSecs=\(session.keepaliveIntervalSeconds)")

            if !session.remoteStartDirectory.isEmpty {
                lines.append("RemoteDirectory=\(urlEncodeValue(session.remoteStartDirectory))")
            }
            if !session.localStartDirectory.isEmpty {
                lines.append("LocalDirectory=\(urlEncodeValue(session.localStartDirectory))")
            }
            lines.append("")
        }

        return lines.joined(separator: "\r\n")
    }

    public static func exportFile(sessions: [SessionProfile], to url: URL) throws {
        let ini = exportINI(sessions: sessions)
        try Data(ini.utf8).write(to: url, options: .atomic)
    }

    internal static func urlDecode(_ str: String) -> String {
        str.removingPercentEncoding ?? str
    }

    /// Percent-encodes WinSCP INI section path characters (preserving `/` as `%2F` just like WinSCP).
    internal static func urlEncodeSectionPath(_ str: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~@")
        return str.addingPercentEncoding(withAllowedCharacters: allowed) ?? str
    }

    /// Percent-encodes WinSCP INI property values while keeping typical path characters readable.
    internal static func urlEncodeValue(_ str: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~/:\\@")
        return str.addingPercentEncoding(withAllowedCharacters: allowed) ?? str
    }

    internal static func decodeTextAuto(_ data: Data) -> String {
        if data.starts(with: [0xFF, 0xFE]), let s = String(data: data, encoding: .utf16LittleEndian) {
            return s
        }
        if data.starts(with: [0xFE, 0xFF]), let s = String(data: data, encoding: .utf16BigEndian) {
            return s
        }
        if let s = String(data: data, encoding: .utf8) {
            return s
        }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }
}
