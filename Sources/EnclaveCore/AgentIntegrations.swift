import Foundation

/// Agent harnesses Enclave can register its MCP server with in one click.
public enum Harness: String, CaseIterable, Identifiable, Sendable {
    case claudeCode, codex, opencode, antigravity
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .opencode: return "OpenCode"
        case .antigravity: return "Antigravity"
        }
    }
    public var maker: String {
        switch self {
        case .claudeCode: return "Anthropic"
        case .codex: return "OpenAI"
        case .opencode: return "SST"
        case .antigravity: return "Google"
        }
    }
    /// The harness's own CLI, used to register servers the supported way.
    public var cliName: String {
        switch self {
        case .claudeCode: return "claude"
        case .codex: return "codex"
        case .opencode: return "opencode"
        case .antigravity: return "agy"
        }
    }

    /// Honour $HOME like the harness CLIs do (so overrides and tests stay consistent).
    static var home: URL { URL(fileURLWithPath: env("HOME") ?? FileManager.default.homeDirectoryForCurrentUser.path) }
    static func env(_ k: String) -> String? { ProcessInfo.processInfo.environment[k].flatMap { $0.isEmpty ? nil : $0 } }

    /// Where the harness keeps its user-level MCP configuration.
    public var configURL: URL {
        switch self {
        case .claudeCode:
            if let d = Self.env("CLAUDE_CONFIG_DIR") { return URL(fileURLWithPath: d).appendingPathComponent(".claude.json") }
            return Self.home.appendingPathComponent(".claude.json")
        case .codex:
            return URL(fileURLWithPath: Self.env("CODEX_HOME") ?? Self.home.appendingPathComponent(".codex").path).appendingPathComponent("config.toml")
        case .opencode:
            let dir = URL(fileURLWithPath: Self.env("XDG_CONFIG_HOME") ?? Self.home.appendingPathComponent(".config").path).appendingPathComponent("opencode")
            let jsonc = dir.appendingPathComponent("opencode.jsonc")
            return FileManager.default.fileExists(atPath: jsonc.path) ? jsonc : dir.appendingPathComponent("opencode.json")
        case .antigravity:
            return Self.home.appendingPathComponent(".gemini/config/mcp_config.json")
        }
    }

    /// Long-running tools (customizing a base, big test runs) need more than
    /// some harnesses' default per-call timeout.
    public var timeoutNote: String {
        switch self {
        case .codex: return "Sets tool_timeout_sec = 900 (Codex defaults to 60 s)."
        case .antigravity: return "Sets timeoutSeconds = 900 (Antigravity defaults to 180 s)."
        case .claudeCode: return "Added at user scope, so it's available in every project."
        case .opencode: return "Added to the global config."
        }
    }
}

public enum AgentIntegrations {
    public static let serverName = "enclave"

    public static func cli(_ h: Harness) -> String? { Shell.which(h.cliName) }

    public static func isInstalled(_ h: Harness) -> Bool {
        if cli(h) != nil { return true }
        switch h {
        case .antigravity: return FileManager.default.fileExists(atPath: "/Applications/Antigravity.app")
        default: return FileManager.default.fileExists(atPath: h.configURL.deletingLastPathComponent().path)
        }
    }

    // MARK: status

    static func readJSON(_ url: URL) -> [String: Any]? {
        guard let d = try? Data(contentsOf: url), !d.isEmpty else { return nil }
        return (try? JSONSerialization.jsonObject(with: d, options: [.json5Allowed])) as? [String: Any]
    }

    public static func isConnected(_ h: Harness) -> Bool {
        switch h {
        case .claudeCode:
            return ((readJSON(h.configURL)?["mcpServers"] as? [String: Any])?[serverName]) != nil
        case .antigravity:
            return ((readJSON(h.configURL)?["mcpServers"] as? [String: Any])?[serverName]) != nil
        case .opencode:
            guard let mcp = readJSON(h.configURL)?["mcp"] as? [String: Any] else { return false }
            return (mcp["servers"] as? [String: Any])?[serverName] != nil || mcp[serverName] != nil
        case .codex:
            guard let t = try? String(contentsOf: h.configURL, encoding: .utf8) else { return false }
            return t.components(separatedBy: .newlines).contains { $0.trimmingCharacters(in: .whitespaces) == "[mcp_servers.\(serverName)]" }
        }
    }

    // MARK: connect / disconnect

    static func runCLI(_ h: Harness, _ args: [String]) throws -> String {
        guard let c = cli(h) else { throw EnclaveError("\(h.cliName) not found") }
        let r = try Shell.run(c, args)
        if !r.ok { throw EnclaveError("\(h.cliName) \(args.prefix(3).joined(separator: " ")) failed: \(r.combinedError)") }
        return (r.stdout + r.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Register `command mcp` with the harness. Uses the harness's own CLI
    /// when available (the supported path), otherwise edits its config file
    /// after taking a backup.
    @discardableResult
    public static func connect(_ h: Harness, command: String) throws -> String {
        if isConnected(h) { try? disconnect(h) }
        var log: [String] = []
        switch h {
        case .claudeCode:
            if cli(h) != nil {
                log.append(try runCLI(h, ["mcp", "add", "--scope", "user", serverName, "--", command, "mcp"]))
            } else {
                try editJSON(h.configURL) { j in
                    var servers = j["mcpServers"] as? [String: Any] ?? [:]
                    servers[serverName] = ["type": "stdio", "command": command, "args": ["mcp"], "env": [String: String]()]
                    j["mcpServers"] = servers
                }
            }
        case .codex:
            if cli(h) != nil {
                log.append(try runCLI(h, ["mcp", "add", serverName, "--", command, "mcp"]))
            } else {
                try appendText(h.configURL, "\n[mcp_servers.\(serverName)]\ncommand = \(tomlString(command))\nargs = [\"mcp\"]\n")
            }
            try setCodexTimeout(h.configURL)
        case .opencode:
            if cli(h) != nil {
                log.append(try runCLI(h, ["mcp", "add", "--global", serverName, "--", command, "mcp"]))
            } else {
                try editJSON(h.configURL) { j in
                    if j["$schema"] == nil { j["$schema"] = "https://opencode.ai/config.json" }
                    var mcp = j["mcp"] as? [String: Any] ?? [:]
                    var servers = mcp["servers"] as? [String: Any] ?? [:]
                    servers[serverName] = ["type": "local", "command": [command, "mcp"]]
                    mcp["servers"] = servers
                    j["mcp"] = mcp
                }
            }
        case .antigravity:
            if cli(h) != nil {
                log.append(try runCLI(h, ["mcp", "add", serverName, command, "mcp"]))
            }
            try editJSON(h.configURL) { j in
                var servers = j["mcpServers"] as? [String: Any] ?? [:]
                var entry = servers[serverName] as? [String: Any] ?? ["command": command, "args": ["mcp"]]
                entry["timeoutSeconds"] = 900
                servers[serverName] = entry
                j["mcpServers"] = servers
            }
        }
        guard isConnected(h) else { throw EnclaveError("\(h.title) didn't record the server. Add it manually (see the instructions below).") }
        if h == .opencode { reloadOpenCode() }
        return log.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    public static func disconnect(_ h: Harness) throws {
        switch h {
        case .claudeCode:
            if cli(h) != nil { _ = try runCLI(h, ["mcp", "remove", "--scope", "user", serverName]) }
            else { try editJSON(h.configURL) { j in var s = j["mcpServers"] as? [String: Any] ?? [:]; s[serverName] = nil; j["mcpServers"] = s } }
        case .codex:
            if cli(h) != nil { _ = try runCLI(h, ["mcp", "remove", serverName]) }
            else { try removeTOMLTable(h.configURL, "mcp_servers.\(serverName)") }
        case .antigravity:
            if cli(h) != nil { _ = try runCLI(h, ["mcp", "remove", serverName]) }
            else { try editJSON(h.configURL) { j in var s = j["mcpServers"] as? [String: Any] ?? [:]; s[serverName] = nil; j["mcpServers"] = s } }
        case .opencode:
            // OpenCode has no `mcp remove`; edit the config (comments in .jsonc are not preserved).
            try editJSON(h.configURL) { j in
                guard var mcp = j["mcp"] as? [String: Any] else { return }
                if var servers = mcp["servers"] as? [String: Any] { servers[serverName] = nil; mcp["servers"] = servers }
                mcp[serverName] = nil
                j["mcp"] = mcp
            }
            reloadOpenCode()
        }
    }

    /// OpenCode keeps a background service with the config loaded; ask it to
    /// re-read (best effort: if no service is running, nothing to do).
    static func reloadOpenCode() {
        guard let c = cli(.opencode) else { return }
        _ = try? Shell.runLimited(c, ["reload"], timeout: 20)
    }

    // MARK: file helpers

    static func backup(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let b = url.appendingPathExtension("enclave-backup")
        try? FileManager.default.removeItem(at: b)
        try? FileManager.default.copyItem(at: url, to: b)
    }

    static func editJSON(_ url: URL, _ body: (inout [String: Any]) -> Void) throws {
        var j: [String: Any] = [:]
        if let d = try? Data(contentsOf: url), !d.isEmpty {
            guard let parsed = try? JSONSerialization.jsonObject(with: d, options: [.json5Allowed]) as? [String: Any] else {
                throw EnclaveError("Couldn't parse \(url.path); edit it by hand.")
            }
            j = parsed
        }
        backup(url)
        body(&j)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }

    static func appendText(_ url: URL, _ text: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        backup(url)
        let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try (old + text).write(to: url, atomically: true, encoding: .utf8)
    }

    static func tomlString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Insert/replace `tool_timeout_sec` inside [mcp_servers.enclave].
    static func setCodexTimeout(_ url: URL) throws {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        var lines = text.components(separatedBy: "\n")
        let header = "[mcp_servers.\(serverName)]"
        guard let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == header }) else { return }
        func sectionEnd() -> Int {
            for i in (start + 1)..<lines.count where lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("[") { return i }
            return lines.count
        }
        for i in stride(from: sectionEnd() - 1, through: start + 1, by: -1)
        where lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("tool_timeout_sec") { lines.remove(at: i) }
        var at = sectionEnd()
        while at > start + 1 && lines[at - 1].trimmingCharacters(in: .whitespaces).isEmpty { at -= 1 }
        lines.insert("tool_timeout_sec = 900", at: at)
        backup(url)
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    static func removeTOMLTable(_ url: URL, _ table: String) throws {
        guard var lines = try? String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n") else { return }
        guard let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "[\(table)]" }) else { return }
        var end = lines.count
        for i in (start + 1)..<lines.count {
            let t = lines[i].trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("[") && !t.hasPrefix("[\(table).") { end = i; break }
        }
        lines.removeSubrange(start..<end)
        backup(url)
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: instructions for other harnesses

    public struct ManualSetup: Identifiable, Sendable {
        public var id: String { name }
        public let name: String
        public let location: String
        public let snippet: String
    }

    public static func manualSetups(command: String) -> [ManualSetup] {
        let q = command.replacingOccurrences(of: "\"", with: "\\\"")
        let std = """
        {
          "mcpServers": {
            "enclave": {
              "command": "\(q)",
              "args": ["mcp"]
            }
          }
        }
        """
        return [
            ManualSetup(name: "Claude Desktop", location: "~/Library/Application Support/Claude/claude_desktop_config.json (Settings → Developer → Edit Config)", snippet: std),
            ManualSetup(name: "Cursor", location: "~/.cursor/mcp.json (global) or .cursor/mcp.json in a project", snippet: std),
            ManualSetup(name: "Windsurf", location: "~/.codeium/windsurf/mcp_config.json", snippet: std),
            ManualSetup(name: "Gemini CLI", location: "~/.gemini/settings.json (merge into the existing file)", snippet: std),
            ManualSetup(name: "VS Code (Copilot agent mode)", location: ".vscode/mcp.json in a workspace, or MCP: Add Server… in the command palette", snippet: """
            {
              "servers": {
                "enclave": {
                  "type": "stdio",
                  "command": "\(q)",
                  "args": ["mcp"]
                }
              }
            }
            """),
            ManualSetup(name: "Zed", location: "~/.config/zed/settings.json", snippet: """
            {
              "context_servers": {
                "enclave": {
                  "command": "\(q)",
                  "args": ["mcp"]
                }
              }
            }
            """),
            ManualSetup(name: "Any other MCP client", location: "Launch over stdio (no network port, no API key)", snippet: "\(command) mcp"),
        ]
    }
}
