import Foundation

/// One row of `tart list --format json`.
public struct TartVM: Codable, Hashable, Identifiable, Sendable {
    public var name: String
    public var source: String        // "local" or "OCI"
    public var state: String
    public var running: Bool
    public var sizeGB: Double
    public var diskGB: Double
    public var accessed: Date?
    public var id: String { source + ":" + name }
    public var isLocal: Bool { source.lowercased() == "local" }

    enum CodingKeys: String, CodingKey {
        case name = "Name", source = "Source", state = "State", running = "Running"
        case sizeGB = "Size", diskGB = "Disk", accessed = "Accessed"
    }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        source = (try? c.decode(String.self, forKey: .source)) ?? "local"
        state = (try? c.decode(String.self, forKey: .state)) ?? "unknown"
        running = (try? c.decode(Bool.self, forKey: .running)) ?? (state == "running")
        sizeGB = Self.lenientDouble(c, .sizeGB)
        diskGB = Self.lenientDouble(c, .diskGB)
        if let s = try? c.decode(String.self, forKey: .accessed) {
            accessed = ISO8601DateFormatter().date(from: s)
        }
    }

    static func lenientDouble(_ c: KeyedDecodingContainer<CodingKeys>, _ k: CodingKeys) -> Double {
        if let v = try? c.decode(Double.self, forKey: k) { return v }
        if let s = try? c.decode(String.self, forKey: k), let v = Double(s) { return v }
        return 0
    }
}

/// `tart get <name> --format json`.
public struct TartVMConfig: Codable, Sendable {
    public var os: String
    public var cpu: Int
    public var memoryMB: Int
    public var diskGB: Int
    public var display: String
    public var running: Bool
    public var state: String

    enum CodingKeys: String, CodingKey {
        case os = "OS", cpu = "CPU", memoryMB = "Memory", diskGB = "Disk", display = "Display"
        case running = "Running", state = "State"
    }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        os = (try? c.decode(String.self, forKey: .os)) ?? "darwin"
        cpu = (try? c.decode(Int.self, forKey: .cpu)) ?? 0
        memoryMB = (try? c.decode(Int.self, forKey: .memoryMB)) ?? 0
        diskGB = (try? c.decode(Int.self, forKey: .diskGB)) ?? 0
        display = (try? c.decode(String.self, forKey: .display)) ?? ""
        running = (try? c.decode(Bool.self, forKey: .running)) ?? false
        state = (try? c.decode(String.self, forKey: .state)) ?? ""
    }
    public var isMacOS: Bool { os == "darwin" }
}

/// Thin wrapper around the `tart` binary.
public final class Tart: @unchecked Sendable {
    public let path: String
    public init(path: String) { self.path = path }

    /// Where tart keeps VMs and caches (honours TART_HOME like tart itself).
    public static var home: URL {
        if let h = ProcessInfo.processInfo.environment["TART_HOME"], !h.isEmpty {
            return URL(fileURLWithPath: h.expandingTilde)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tart")
    }

    /// Candidate locations, in priority order. GUI apps don't inherit the
    /// shell PATH, so look in the usual places explicitly.
    public static var candidatePaths: [String] {
        var c: [String] = []
        if let p = ProcessInfo.processInfo.environment["ENCLAVE_TART"] { c.append(p) }
        c += ["/opt/homebrew/bin/tart", "/usr/local/bin/tart",
              Paths.toolsDir.appendingPathComponent("tart.app/Contents/MacOS/tart").path,
              "/Applications/tart.app/Contents/MacOS/tart",
              FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/tart.app/Contents/MacOS/tart").path]
        if let w = Shell.which("tart") { c.append(w) }
        return c
    }

    public static func locate() -> String? {
        candidatePaths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func shared() throws -> Tart {
        guard let p = locate() else {
            throw EnclaveError("tart is not installed. Open Enclave to install it, or run: brew install openai/tools/tart")
        }
        return Tart(path: p)
    }

    // MARK: basic invocations

    @discardableResult
    public func call(_ args: [String], stdin: FileHandle? = nil) throws -> ShellResult {
        try Shell.run(path, args, stdin: stdin)
    }

    @discardableResult
    public func must(_ args: [String]) throws -> ShellResult {
        let r = try call(args)
        if !r.ok { throw EnclaveError("tart \(args.first ?? "") failed: \(r.combinedError)") }
        return r
    }

    public func version() -> String? {
        (try? call(["--version"]))?.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func list() throws -> [TartVM] {
        let r = try must(["list", "--format", "json"])
        return try JSONDecoder().decode([TartVM].self, from: Data(r.stdout.utf8))
    }

    public func localVMs() throws -> [TartVM] { try list().filter(\.isLocal) }

    public func exists(_ name: String) -> Bool { (try? call(["get", name]))?.ok ?? false }

    public func get(_ name: String) throws -> TartVMConfig {
        let r = try must(["get", name, "--format", "json"])
        return try JSONDecoder().decode(TartVMConfig.self, from: Data(r.stdout.utf8))
    }

    /// True if this registry reference is already in tart's download cache.
    public func isCached(_ ref: String) -> Bool {
        ((try? list()) ?? []).contains { !$0.isLocal && $0.name == ref }
    }

    public func guestOS(_ name: String) -> GuestOS? {
        (try? get(name)).flatMap { GuestOS(rawValue: $0.os) }
    }

    public func isRunning(_ name: String) -> Bool {
        (try? localVMs())?.first { $0.name == name }?.running ?? false
    }

    public func clone(_ source: String, _ dest: String) throws { try must(["clone", source, dest]) }
    public func rename(_ from: String, _ to: String) throws { try must(["rename", from, to]) }

    public func delete(_ name: String) throws {
        let r = try call(["delete", name])
        if !r.ok, exists(name) { throw EnclaveError("tart delete \(name) failed: \(r.combinedError)") }
    }

    public func stop(_ name: String, timeout: Int = 10) {
        _ = try? call(["stop", name, "--timeout", String(timeout)])
    }

    public func ip(_ name: String, wait: Int = 0) -> String? {
        var args = ["ip", name]
        if wait > 0 { args += ["--wait", String(wait)] }
        guard let r = try? call(args), r.ok else { return nil }
        let s = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    public struct Settings: Sendable {
        public var cpu: Int?; public var memoryMB: Int?; public var diskGB: Int?
        public var display: String?; public var randomMAC = false
        public init(cpu: Int? = nil, memoryMB: Int? = nil, diskGB: Int? = nil, display: String? = nil, randomMAC: Bool = false) {
            self.cpu = cpu; self.memoryMB = memoryMB; self.diskGB = diskGB; self.display = display; self.randomMAC = randomMAC
        }
        var isEmpty: Bool { cpu == nil && memoryMB == nil && diskGB == nil && display == nil && !randomMAC }
    }

    public func set(_ name: String, _ s: Settings) throws {
        if s.isEmpty { return }
        var a = ["set", name]
        if let v = s.cpu { a += ["--cpu", String(v)] }
        if let v = s.memoryMB { a += ["--memory", String(v)] }
        if let v = s.diskGB { a += ["--disk-size", String(v)] }
        if let v = s.display, !v.isEmpty { a += ["--display", v] }
        if s.randomMAC { a.append("--random-mac") }
        try must(a)
    }

    /// Pull an OCI image, reporting coarse progress (0...1) parsed from tart's output.
    public func pull(_ ref: String, onProgress: @escaping (Double?, String) -> Void) throws {
        let status = try Shell.stream(path, ["pull", ref]) { line in
            onProgress(Tart.parsePercent(line), line)
        }
        if status != 0 { throw EnclaveError("tart pull \(ref) failed (exit \(status))") }
    }

    /// Clone, streaming output (clone of a remote image pulls it first).
    public func cloneStreaming(_ source: String, _ dest: String, onProgress: @escaping (Double?, String) -> Void) throws {
        let status = try Shell.stream(path, ["clone", source, dest]) { line in
            onProgress(Tart.parsePercent(line), line)
        }
        if status != 0 { throw EnclaveError("tart clone \(source) → \(dest) failed (exit \(status))") }
    }

    public func createFromIPSW(_ ipsw: String, name: String, diskGB: Int, onProgress: @escaping (Double?, String) -> Void) throws {
        let status = try Shell.stream(path, ["create", "--from-ipsw", ipsw, "--disk-size", String(diskGB), name]) { line in
            onProgress(Tart.parsePercent(line), line)
        }
        if status != 0 { throw EnclaveError("tart create from IPSW failed (exit \(status))") }
    }

    public static func parsePercent(_ line: String) -> Double? {
        guard let r = line.range(of: #"(\d{1,3}(\.\d+)?)\s?%"#, options: .regularExpression) else { return nil }
        let num = line[r].replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)
        guard let v = Double(num) else { return nil }
        return min(max(v / 100, 0), 1)
    }

    public enum PruneMode: Sendable {
        case all, olderThan(days: Int), budget(gb: Int)
    }

    /// Prune OCI/IPSW caches. Local VMs are never touched (they are full copies).
    public func pruneCaches(_ mode: PruneMode) throws {
        var a = ["prune", "--entries", "caches"]
        switch mode {
        case .all: a += ["--space-budget", "0"]
        case .olderThan(let d): a += ["--older-than", String(d)]
        case .budget(let g): a += ["--space-budget", String(g)]
        }
        try must(a)
    }

    // MARK: running

    /// Spawn `tart run`. Output goes to a log file so the VM survives the
    /// parent closing its pipes.
    /// `detached` wraps it in nohup so closing the terminal doesn't kill it.
    public func spawnRun(_ name: String, args: [String], logURL: URL?, detached: Bool = false) throws -> Process {
        let p = Process()
        if detached {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
            p.arguments = [path, "run", name] + args
        } else {
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["run", name] + args
        }
        p.environment = Shell.environment
        p.standardInput = FileHandle.nullDevice
        if let logURL {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
            let h = try FileHandle(forWritingTo: logURL)
            p.standardOutput = h; p.standardError = h
        } else {
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        }
        try p.run()
        return p
    }

    /// True once the Tart Guest Agent answers inside the VM.
    public func agentReady(_ name: String) -> Bool {
        (try? call(["exec", name, "/bin/sh", "-c", "true"]))?.ok ?? false
    }

    @discardableResult
    public func exec(_ name: String, _ command: [String]) throws -> ShellResult {
        try call(["exec", name] + command)
    }
}
