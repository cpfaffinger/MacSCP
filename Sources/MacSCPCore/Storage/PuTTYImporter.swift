import Foundation

/// Imports PuTTY sessions (including SSH tunnels, terminal fonts, scrollback, agent forwarding, and PPK paths)
/// from Windows `.reg` exports (`HKEY_CURRENT_USER\Software\SimonTatham\PuTTY\Sessions\...`).
public enum PuTTYImporter {
    public static func parse(regText: String) -> [SessionProfile] {
        let normalized = regText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\\\n", with: "")

        let lines = normalized.components(separatedBy: "\n")

        var currentSessionEncoded: String?
        var currentValues: [String: String] = [:]
        var entries: [(name: String, values: [String: String])] = []

        func flush() {
            if let name = currentSessionEncoded {
                entries.append((name, currentValues))
            }
            currentSessionEncoded = nil
            currentValues = [:]
        }

        let sessionPrefix = "\\PuTTY\\Sessions\\"

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix(";") { continue }

            if line.hasPrefix("[") && line.hasSuffix("]") {
                flush()
                let header = String(line.dropFirst().dropLast())
                if let range = header.range(of: sessionPrefix, options: .caseInsensitive) {
                    let tail = String(header[range.upperBound...])
                    if !tail.isEmpty {
                        currentSessionEncoded = tail
                    }
                }
            } else if currentSessionEncoded != nil, let eq = line.firstIndex(of: "=") {
                let rawKey = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
                let rawVal = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                let key = unquoteRegString(rawKey)
                currentValues[key] = rawVal
            }
        }
        flush()

        var profiles: [SessionProfile] = []
        for (encodedName, values) in entries {
            let decodedName = WinSCPImporter.urlDecode(encodedName)
            if decodedName.lowercased() == "default settings" { continue }

            let host = unquoteRegString(values["HostName"] ?? "")
            guard !host.isEmpty else { continue }

            let port = parseRegDword(values["PortNumber"]) ?? 22
            let username = unquoteRegString(values["UserName"] ?? "")
            let keyFileRaw = unquoteRegString(values["PublicKeyFile"] ?? "")
            let keyFile = keyFileRaw.isEmpty ? nil : keyFileRaw
            let tryAgent = (parseRegDword(values["TryAgent"]) ?? 1) != 0
            let agentFwd = (parseRegDword(values["AgentFwd"]) ?? 0) != 0
            let keepalive = parseRegDword(values["PingIntervalSecs"]) ?? 30
            let scrollback = parseRegDword(values["ScrollbackLines"]) ?? 10_000
            let fontName = unquoteRegString(values["Font"] ?? "")
            let fontSize = Double(parseRegDword(values["FontHeight"]) ?? 13)
            let termType = unquoteRegString(values["TerminalType"] ?? "xterm-256color")
            let portForwardingsRaw = unquoteRegString(values["PortForwardings"] ?? "")
            let tunnels = parsePuTTYPortForwardings(portForwardingsRaw)

            let authMethod: AuthMethodType
            if keyFile != nil {
                authMethod = .privateKey
            } else if tryAgent {
                authMethod = .sshAgent
            } else {
                authMethod = .password
            }

            let termSettings = PuTTYTerminalSettings(
                terminalType: termType.isEmpty ? "xterm-256color" : termType,
                fontName: mapPuTTYFontToMac(fontName),
                fontSize: max(9, min(32, fontSize == 0 ? 13 : fontSize)),
                colorTheme: .puttyClassic,
                scrollbackLines: max(500, scrollback),
                rightClickPastes: true,
                copyOnSelect: true
            )

            let profile = SessionProfile(
                name: decodedName,
                folder: "PuTTY Import",
                protocolType: .sftpWithSCPFallback,
                host: host,
                port: port,
                username: username,
                authMethod: authMethod,
                privateKeyPath: keyFile,
                saveCredentialsInKeychain: true,
                enableAgentForwarding: agentFwd,
                keepaliveIntervalSeconds: keepalive,
                tunnels: tunnels,
                terminalSettings: termSettings,
                notes: "Imported from PuTTY .reg"
            )
            profiles.append(profile)
        }

        return profiles
    }

    public static func importFile(at url: URL) throws -> [SessionProfile] {
        let data = try Data(contentsOf: url)
        let text = WinSCPImporter.decodeTextAuto(data)
        return parse(regText: text)
    }

    /// Parses PuTTY's `PortForwardings` string, e.g. `L8080=127.0.0.1:80,R9000=localhost:9000,D1080,4L127.0.0.1:5432=db:5432`
    public static func parsePuTTYPortForwardings(_ raw: String) -> [TunnelConfig] {
        guard !raw.isEmpty else { return [] }
        var result: [TunnelConfig] = []

        for entry in raw.split(separator: ",").map(String.init) {
            var token = entry.trimmingCharacters(in: .whitespaces)
            if token.isEmpty { continue }

            // Optional IPv4/IPv6 prefix ('4' or '6')
            if token.hasPrefix("4") || token.hasPrefix("6") {
                token.removeFirst()
            }
            guard let typeChar = token.first else { continue }
            token.removeFirst()

            let tunnelType: TunnelType
            switch typeChar {
            case "L", "l": tunnelType = .local
            case "R", "r": tunnelType = .remote
            case "D", "d": tunnelType = .dynamicSOCKS5
            default: continue
            }

            let parts = token.split(separator: "=", maxSplits: 1).map(String.init)
            let srcSpec = parts[0]
            let (bindAddr, srcPort) = parseHostPort(srcSpec, defaultHost: "127.0.0.1")
            guard srcPort > 0 else { continue }

            if tunnelType == .dynamicSOCKS5 {
                result.append(TunnelConfig(
                    name: "SOCKS5 :\(srcPort)",
                    type: .dynamicSOCKS5,
                    bindAddress: bindAddr,
                    sourcePort: srcPort,
                    destinationHost: "",
                    destinationPort: 0,
                    autoStart: true
                ))
            } else if parts.count == 2 {
                let (dstHost, dstPort) = parseHostPort(parts[1], defaultHost: "127.0.0.1")
                guard dstPort > 0 else { continue }
                result.append(TunnelConfig(
                    name: "\(tunnelType.rawValue)\(srcPort) → \(dstHost):\(dstPort)",
                    type: tunnelType,
                    bindAddress: bindAddr,
                    sourcePort: srcPort,
                    destinationHost: dstHost,
                    destinationPort: dstPort,
                    autoStart: true
                ))
            }
        }
        return result
    }

    private static func parseHostPort(_ spec: String, defaultHost: String) -> (String, Int) {
        if let port = Int(spec) {
            return (defaultHost, port)
        }
        if let lastColon = spec.lastIndex(of: ":") {
            let host = String(spec[..<lastColon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            let portStr = String(spec[spec.index(after: lastColon)...])
            return (host.isEmpty ? defaultHost : host, Int(portStr) ?? 0)
        }
        return (defaultHost, 0)
    }

    private static func unquoteRegString(_ s: String) -> String {
        var out = s
        if out.hasPrefix("\"") && out.hasSuffix("\"") && out.count >= 2 {
            out = String(out.dropFirst().dropLast())
        }
        out = out.replacingOccurrences(of: "\\\\", with: "\\")
        out = out.replacingOccurrences(of: "\\\"", with: "\"")
        return out
    }

    private static func parseRegDword(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        let lower = raw.lowercased()
        if lower.hasPrefix("dword:") {
            return Int(lower.dropFirst("dword:".count), radix: 16)
        }
        return Int(raw)
    }

    private static func mapPuTTYFontToMac(_ font: String) -> String {
        switch font.lowercased() {
        case "consolas", "courier new", "lucida console", "":
            return "Menlo"
        case "fira code":
            return "Menlo"
        default:
            return font
        }
    }
}
