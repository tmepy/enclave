import Foundation

public enum Paths {
    public static var support: URL {
        if let o = ProcessInfo.processInfo.environment["ENCLAVE_HOME"], !o.isEmpty {
            return URL(fileURLWithPath: o.expandingTilde)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Enclave")
    }
    public static var stateFile: URL { support.appendingPathComponent("state.json") }
    public static var lockFile: URL { support.appendingPathComponent("state.lock") }
    public static var catalogFile: URL { support.appendingPathComponent("catalog.json") }
    public static var staging: URL { support.appendingPathComponent("staging") }
    public static var toolsDir: URL { support.appendingPathComponent("tools") }
    public static var logs: URL { support.appendingPathComponent("logs") }

    public static func ensure() {
        for d in [support, staging, toolsDir, logs] {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
    }
}

/// Network modes. Raw values are kept stable for older state files.
///  * softnet → "Internet only" (the default for sandboxes)
///  * nat     → "Full network" (LAN + this Mac)
///  * offline → no network
public enum NetworkMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case softnet, offline, nat
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .softnet: return "Internet only"
        case .offline: return "Offline"
        case .nat: return "Full network access"
        }
    }
    public var cliName: String {
        switch self { case .softnet: return "internet"; case .offline: return "offline"; case .nat: return "full" }
    }
    public static func parse(_ s: String) -> NetworkMode? {
        switch s.lowercased() {
        case "internet", "softnet", "isolated", "default": return .softnet
        case "offline", "none", "off": return .offline
        case "full", "nat", "lan", "shared": return .nat
        default: return nil
        }
    }
    public var detail: String {
        switch self {
        case .softnet: return "Can reach the internet. Your home network, other VMs and this Mac (including the VM gateway) are blocked. DNS uses public resolvers."
        case .offline: return "No network at all. Nothing gets in or out."
        case .nat: return "The internet, your home network (router, printers, NAS) and any service on this Mac listening on all interfaces."
        }
    }
    public var tartArgs: [String] {
        switch self {
        case .nat: return []
        // Plain --net-softnet blocks private ranges but leaves the vmnet
        // gateway reachable, and the gateway is this Mac's bridge interface:
        // every host service listening on *:port would be exposed to the
        // guest. Block it outright. The gateway serves no DNS, so guests get
        // public resolvers after boot (Transfer.usePublicDNS). DHCP still works.
        case .softnet: return ["--net-softnet", "--net-softnet-block=@host"]
        case .offline: return ["--net-softnet", "--net-softnet-block=0.0.0.0/0"]
        }
    }
    public var needsSoftnet: Bool { self != .nat }
}

public enum GuestOS: String, Codable, CaseIterable, Identifiable, Sendable {
    case macOS = "darwin", linux
    public var id: String { rawValue }
    public var title: String { self == .macOS ? "macOS" : "Linux" }
    public var icon: String { self == .macOS ? "apple.logo" : "terminal" }
    public static func parse(_ s: String) -> GuestOS? {
        switch s.lowercased() {
        case "mac", "macos", "darwin", "osx": return .macOS
        case "linux", "lin": return .linux
        default: return nil
        }
    }
    /// Where `--dir` shares show up inside the guest.
    public var sharesPath: String { self == .macOS ? "/Volumes/My Shared Files" : "/mnt/shared" }
    public var defaultDestination: String { self == .macOS ? "~/Desktop" : "~" }
}

/// One default base for everything, or separate macOS and Linux defaults.
public enum BaseMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case single, perOS
    public var id: String { rawValue }
}

extension KeyedDecodingContainer {
    func v<T: Decodable>(_ k: Key, _ d: T) -> T { ((try? decodeIfPresent(T.self, forKey: k)) ?? nil) ?? d }
}

public struct BaseImage: Codable, Hashable, Identifiable, Sendable {
    public var name: String          // tart VM name
    public var note: String = ""
    public var origin: String = ""   // where it came from, e.g. ghcr.io/... or "adopted"
    public var added = Date()
    public var os: GuestOS?
    public var id: String { name }
    public var guest: GuestOS { os ?? .macOS }
    public init(name: String, note: String = "", origin: String = "", os: GuestOS? = nil) {
        self.name = name; self.note = note; self.origin = origin; self.os = os
    }
    enum CodingKeys: String, CodingKey { case name, note, origin, added, os }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        note = c.v(.note, ""); origin = c.v(.origin, ""); added = c.v(.added, Date())
        os = c.v(.os, nil as GuestOS?)
    }
}

public struct FolderShare: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var path: String
    public var readOnly: Bool = true
    public var enabled: Bool = true
    public init(path: String, readOnly: Bool = true, enabled: Bool = true) {
        self.path = path; self.readOnly = readOnly; self.enabled = enabled
    }
}

public struct PersistentVM: Codable, Hashable, Identifiable, Sendable {
    public var name: String
    public var shares: [FolderShare] = []
    public var network: NetworkMode = .nat      // persistent VMs: full network unless you restrict it
    public var clipboard: Bool = true
    public var audio: Bool = true
    public var origin: String = ""
    public var created = Date()
    public var os: GuestOS?
    public var id: String { name }
    public var guest: GuestOS { os ?? .macOS }
    public init(name: String, origin: String = "", os: GuestOS? = nil) { self.name = name; self.origin = origin; self.os = os }
    enum CodingKeys: String, CodingKey { case name, shares, network, clipboard, audio, origin, created, os }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        shares = c.v(.shares, []); network = c.v(.network, .nat); clipboard = c.v(.clipboard, true)
        audio = c.v(.audio, true); origin = c.v(.origin, ""); created = c.v(.created, Date()); os = c.v(.os, nil as GuestOS?)
    }
}

public enum SessionKind: String, Codable, Sendable { case sandbox, baseEdit }

/// A disposable VM that is alive (or was, if its owner crashed).
public struct LiveSession: Codable, Hashable, Identifiable, Sendable {
    public var vmName: String
    public var kind: SessionKind
    public var base: String
    public var ownerPID: Int32
    public var started = Date()
    public var staging: String?
    /// Sandboxes made by agents get a deadline; any reaper stops them after it.
    public var expires: Date?
    /// Who asked for it, e.g. "agent: run tests on Ubuntu".
    public var label: String?
    /// Network mode it was started with (nil for sessions saved by older versions).
    public var network: NetworkMode?
    public var id: String { vmName }
    /// Started through the MCP server by an AI agent.
    public var createdByAgent: Bool { label?.hasPrefix("agent") == true }
    /// The agent's stated purpose, without the "agent: " prefix.
    public var purpose: String? {
        guard let l = label else { return nil }
        let p = l.hasPrefix("agent: ") ? String(l.dropFirst(7)) : l
        return p.isEmpty ? nil : p
    }
}

/// What AI agents connected through the MCP server may do.
public struct AgentPolicy: Codable, Hashable, Sendable {
    public var enabled = true
    public var allowPersistentVMs = true
    public var allowBaseChanges = true          // create/customize bases, change defaults
    public var allowDownloads = true
    public var allowFullNetwork = false         // LAN + this Mac
    public var allowReadWriteShares = false
    public var allowUserVMAccess = true         // run commands in VMs the agent didn't create
    public var allowDeletingUserItems = false   // agents may always delete what they created
    public var maxSandboxes = 3
    public var sandboxTTLMinutes = 60
    public init() {}
    enum CodingKeys: String, CodingKey {
        case enabled, allowPersistentVMs, allowBaseChanges, allowDownloads, allowFullNetwork
        case allowReadWriteShares, allowUserVMAccess, allowDeletingUserItems, maxSandboxes, sandboxTTLMinutes
    }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let x = AgentPolicy()
        enabled = c.v(.enabled, x.enabled); allowPersistentVMs = c.v(.allowPersistentVMs, x.allowPersistentVMs)
        allowBaseChanges = c.v(.allowBaseChanges, x.allowBaseChanges); allowDownloads = c.v(.allowDownloads, x.allowDownloads)
        allowFullNetwork = c.v(.allowFullNetwork, x.allowFullNetwork); allowReadWriteShares = c.v(.allowReadWriteShares, x.allowReadWriteShares)
        allowUserVMAccess = c.v(.allowUserVMAccess, x.allowUserVMAccess); allowDeletingUserItems = c.v(.allowDeletingUserItems, x.allowDeletingUserItems)
        maxSandboxes = c.v(.maxSandboxes, x.maxSandboxes); sandboxTTLMinutes = c.v(.sandboxTTLMinutes, x.sandboxTTLMinutes)
    }
}

public struct SandboxDefaults: Codable, Hashable, Sendable {
    public var network: NetworkMode = .softnet
    public var clipboard = false
    public var audio = false
    public var sendDestination = "~/Desktop"
    public init() {}
    enum CodingKeys: String, CodingKey { case network, clipboard, audio, sendDestination }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        network = c.v(.network, .softnet); clipboard = c.v(.clipboard, false); audio = c.v(.audio, false)
        sendDestination = c.v(.sendDestination, "~/Desktop")
    }
}

public struct EnclaveState: Codable, Sendable {
    public static let currentSchema = 2
    public var schema = EnclaveState.currentSchema
    public var bases: [BaseImage] = []
    /// Single mode: the one default. Also kept in sync as a fallback.
    public var defaultBase: String?
    public var defaultMacBase: String?
    public var defaultLinuxBase: String?
    public var baseMode: BaseMode = .single
    /// In per-OS mode, which OS plain `sandbox` launches.
    public var terminalOS: GuestOS = .macOS
    public var notifications = true
    public var agent = AgentPolicy()
    /// VMs and bases created by agents (they may delete these freely).
    public var agentCreated: [String] = []
    public var persistent: [PersistentVM] = []
    public var sessions: [LiveSession] = []
    public var sandbox = SandboxDefaults()
    public var onboarded = false
    public init() {}

    enum CodingKeys: String, CodingKey {
        case schema, bases, defaultBase, defaultMacBase, defaultLinuxBase, baseMode, terminalOS, notifications
        case persistent, sessions, sandbox, onboarded, agent, agentCreated
    }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        schema = c.v(.schema, 1)
        bases = c.v(.bases, []); defaultBase = c.v(.defaultBase, nil as String?)
        defaultMacBase = c.v(.defaultMacBase, nil as String?); defaultLinuxBase = c.v(.defaultLinuxBase, nil as String?)
        baseMode = c.v(.baseMode, .single); terminalOS = c.v(.terminalOS, .macOS); notifications = c.v(.notifications, true)
        persistent = c.v(.persistent, []); sessions = c.v(.sessions, []); sandbox = c.v(.sandbox, SandboxDefaults())
        onboarded = c.v(.onboarded, false)
        agent = c.v(.agent, AgentPolicy()); agentCreated = c.v(.agentCreated, [])
    }

    public func base(_ name: String) -> BaseImage? { bases.first { $0.name == name } }
    public func vm(_ name: String) -> PersistentVM? { persistent.first { $0.name == name } }
    /// A sandbox, VM or base image an AI agent created through the MCP server.
    public func isAgentCreated(_ name: String) -> Bool {
        agentCreated.contains(name) || sessions.contains { $0.vmName == name && $0.createdByAgent }
    }
    public func isManaged(_ name: String) -> Bool {
        base(name) != nil || vm(name) != nil || sessions.contains { $0.vmName == name }
    }
    public func bases(for os: GuestOS) -> [BaseImage] { bases.filter { $0.guest == os } }

    /// The base a sandbox uses when none is named.
    ///  * `os == nil` → what plain `sandbox` / the unified view launches.
    public func defaultBase(for os: GuestOS? = nil) -> String? {
        func valid(_ n: String?) -> String? { n.flatMap { base($0) != nil ? $0 : nil } }
        if let os {
            let slot = os == .macOS ? defaultMacBase : defaultLinuxBase
            if let v = valid(slot) { return v }
            if let d = valid(defaultBase), base(d)?.guest == os { return d }
            return bases(for: os).first?.name
        }
        switch baseMode {
        case .single: return valid(defaultBase) ?? bases.first?.name
        case .perOS: return defaultBase(for: terminalOS)   // no silent fallback to the other OS
        }
    }

    public func isDefault(_ name: String) -> Bool {
        guard let b = base(name) else { return false }
        return baseMode == .single ? defaultBase(for: nil) == name : defaultBase(for: b.guest) == name
    }

    /// Mark a base as default (for its OS in per-OS mode, globally otherwise).
    public mutating func setDefault(_ name: String) {
        guard let b = base(name) else { return }
        if b.guest == .macOS { defaultMacBase = name } else { defaultLinuxBase = name }
        if baseMode == .single || defaultBase == nil { defaultBase = name }
    }

    /// A newly added base fills empty default slots without replacing any
    /// existing default.
    public mutating func adoptDefaults(_ name: String) {
        guard let b = base(name) else { return }
        if b.guest == .macOS, defaultMacBase.flatMap(base) == nil { defaultMacBase = name }
        if b.guest == .linux, defaultLinuxBase.flatMap(base) == nil { defaultLinuxBase = name }
        if defaultBase.flatMap(base) == nil { defaultBase = name }
    }

    public mutating func forget(base name: String) {
        bases.removeAll { $0.name == name }
        if defaultBase == name { defaultBase = bases.first?.name }
        if defaultMacBase == name { defaultMacBase = bases(for: .macOS).first?.name }
        if defaultLinuxBase == name { defaultLinuxBase = bases(for: .linux).first?.name }
    }
}

/// JSON state shared by the app and the CLI, guarded by flock so both can
/// mutate it concurrently.
public enum Store {
    public static func read() -> EnclaveState {
        guard let d = try? Data(contentsOf: Paths.stateFile) else { return EnclaveState() }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        guard var s = try? dec.decode(EnclaveState.self, from: d) else {
            // Never silently drop a state file we can't parse: keep a copy.
            let keep = Paths.stateFile.appendingPathExtension("unreadable")
            if !FileManager.default.fileExists(atPath: keep.path) { try? FileManager.default.copyItem(at: Paths.stateFile, to: keep) }
            return EnclaveState()
        }
        if s.schema < 2 {
            // v2: sandboxes default to internet-only (Softnet) instead of full network.
            if s.sandbox.network == .nat { s.sandbox.network = .softnet }
            s.schema = EnclaveState.currentSchema
        }
        return s
    }

    @discardableResult
    public static func mutate<T>(_ body: (inout EnclaveState) throws -> T) rethrows -> T {
        Paths.ensure()
        let fd = open(Paths.lockFile.path, O_CREAT | O_RDWR, 0o600)
        if fd >= 0 { flock(fd, LOCK_EX) }
        defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
        var s = read()
        let result = try body(&s)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(s) {
            let tmp = Paths.stateFile.appendingPathExtension("tmp")
            try? data.write(to: tmp, options: .atomic)
            _ = try? FileManager.default.replaceItemAt(Paths.stateFile, withItemAt: tmp)
            if !FileManager.default.fileExists(atPath: Paths.stateFile.path) { try? data.write(to: Paths.stateFile) }
        }
        return result
    }

    /// Adopt the legacy `$SANDBOX_BASE` (from sandbox.zsh) the first time,
    /// and record the guest OS of older entries.
    public static func migrateLegacy(tart: Tart) {
        let s = read()
        if s.bases.contains(where: { $0.os == nil }) || s.persistent.contains(where: { $0.os == nil }) {
            var osOf: [String: GuestOS] = [:]
            for n in s.bases.filter({ $0.os == nil }).map(\.name) + s.persistent.filter({ $0.os == nil }).map(\.name) {
                if let o = tart.guestOS(n) { osOf[n] = o }
            }
            mutate { st in
                for i in st.bases.indices where st.bases[i].os == nil { st.bases[i].os = osOf[st.bases[i].name] }
                for i in st.persistent.indices where st.persistent[i].os == nil { st.persistent[i].os = osOf[st.persistent[i].name] }
                for b in st.bases where b.guest == .macOS && st.defaultMacBase == nil && st.defaultBase == b.name { st.defaultMacBase = b.name }
                for b in st.bases where b.guest == .linux && st.defaultLinuxBase == nil && st.defaultBase == b.name { st.defaultLinuxBase = b.name }
            }
        }
        guard s.bases.isEmpty else { return }
        let env = ProcessInfo.processInfo.environment["SANDBOX_BASE"]
        let candidates = [env, "sandbox-base"].compactMap { $0 }.filter { !$0.isEmpty }
        for c in candidates where tart.exists(c) {
            mutate { st in
                if st.base(c) == nil {
                    st.bases.append(BaseImage(name: c, note: "Adopted from sandbox.zsh", origin: "adopted", os: tart.guestOS(c)))
                }
                st.adoptDefaults(c)
            }
            return
        }
    }
}

public enum VMNames {
    /// Disposable sandboxes (ours and the legacy zsh function's) look like this.
    public static func isDisposable(_ name: String) -> Bool {
        name.range(of: #"^sandbox-\d{9,}(-\d+)?$"#, options: .regularExpression) != nil
    }

    public static func validate(_ name: String) throws {
        guard name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$"#, options: .regularExpression) != nil else {
            throw EnclaveError("Invalid name '\(name)'. Use letters, digits, '.', '_' or '-'.")
        }
        if isDisposable(name) { throw EnclaveError("Names like 'sandbox-<number>' are reserved for disposable sandboxes.") }
    }

    public static func shareTag(for path: String, used: inout Set<String>) -> String {
        var base = URL(fileURLWithPath: path).lastPathComponent
            .replacingOccurrences(of: #"[^A-Za-z0-9._-]"#, with: "_", options: .regularExpression)
        if base.isEmpty || base == "/" { base = "share" }
        var tag = base; var i = 2
        while used.contains(tag) { tag = "\(base)-\(i)"; i += 1 }
        used.insert(tag)
        return tag
    }

    /// `--dir` arguments for a set of host folders.
    public static func dirArgs(_ shares: [FolderShare]) throws -> [String] {
        var used = Set<String>(); var out: [String] = []
        for s in shares where s.enabled {
            let p = s.path.expandingTilde
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else {
                throw EnclaveError("Shared folder does not exist: \(p)")
            }
            if p.contains(":") || p.contains(",") { throw EnclaveError("Folder paths containing ':' or ',' can't be shared: \(p)") }
            let tag = shareTag(for: p, used: &used)
            out.append("--dir=\(tag):\(p)" + (s.readOnly ? ":ro" : ""))
        }
        return out
    }
}
