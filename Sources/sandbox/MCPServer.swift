import Foundation
import EnclaveCore

// MCP (Model Context Protocol) server for Enclave, started by agent harnesses
// as `sandbox mcp`. JSON-RPC 2.0, one message per line over stdin/stdout.
// Nothing but protocol messages may be written to stdout; logs go to stderr.

typealias JSON = [String: Any]

// MARK: - jobs (long operations the agent can poll)

final class AgentJob: @unchecked Sendable {
    let id: String
    let title: String
    let started = Date()
    private let lock = NSLock()
    private(set) var status = "running"      // running | succeeded | failed
    private(set) var progress: Double?
    private(set) var detail = ""
    private(set) var result: String?
    private(set) var error: String?
    private let done = DispatchSemaphore(value: 0)
    var onUpdate: ((AgentJob) -> Void)?

    init(title: String) { self.id = "job-" + String(UUID().uuidString.prefix(8)).lowercased(); self.title = title }

    func update(_ p: Double?, _ line: String) {
        lock.lock()
        if let p { progress = p }
        let t = line.replacingOccurrences(of: #"^\d{1,3}%\s*"#, with: "", options: .regularExpression)
        if !t.isEmpty { detail = t }
        lock.unlock()
        onUpdate?(self)
    }
    func finish(result: String) { lock.lock(); status = "succeeded"; self.result = result; progress = 1; lock.unlock(); done.signal() }
    func fail(_ e: String) { lock.lock(); status = "failed"; error = e; lock.unlock(); done.signal() }
    /// True if finished within the timeout.
    func wait(_ seconds: TimeInterval) -> Bool {
        if done.wait(timeout: .now() + seconds) == .success { done.signal(); return true }
        return false
    }
    var snapshot: JSON {
        lock.lock(); defer { lock.unlock() }
        var j: JSON = ["job_id": id, "title": title, "status": status,
                       "elapsed_seconds": Int(Date().timeIntervalSince(started))]
        if let progress { j["progress_percent"] = Int(progress * 100) }
        if !detail.isEmpty { j["detail"] = detail }
        if let result { j["result"] = result }
        if let error { j["error"] = error }
        return j
    }
}

struct ToolError: Error { let message: String; init(_ m: String) { message = m } }

// MARK: - server

final class MCPServer: @unchecked Sendable {
    static let version = "0.2.0"
    static let supportedProtocols = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    let tart: Tart
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var runners: [String: SandboxRunner] = [:]
    private var jobs: [String: AgentJob] = [:]
    private let workQueue = DispatchQueue(label: "enclave.mcp.work", attributes: .concurrent)

    init(tart: Tart) { self.tart = tart }

    // MARK: transport

    func serve() -> Never {
        Paths.ensure()
        Store.migrateLegacy(tart: tart)
        installSignalHandlers()
        // TTL watchdog for sandboxes this server owns.
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in self?.enforceExpiry() }
        timer.resume()

        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            guard let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) else {
                send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
                continue
            }
            if let batch = obj as? [JSON] { batch.forEach(dispatch) } else if let msg = obj as? JSON { dispatch(msg) }
        }
        shutdown()
    }

    private func dispatch(_ msg: JSON) {
        guard let method = msg["method"] as? String else { return }   // responses to us: ignore
        let id = msg["id"]
        if id == nil {                       // notification
            return                           // initialized / cancelled / roots changed: nothing to do
        }
        workQueue.async { [self] in
            let params = msg["params"] as? JSON ?? [:]
            do {
                let result = try handle(method: method, params: params)
                send(["jsonrpc": "2.0", "id": id!, "result": result])
            } catch let e as RPCError {
                send(["jsonrpc": "2.0", "id": id!, "error": ["code": e.code, "message": e.message]])
            } catch {
                send(["jsonrpc": "2.0", "id": id!, "error": ["code": -32603, "message": "\(error)"]])
            }
        }
    }

    struct RPCError: Error { let code: Int; let message: String }

    func send(_ obj: JSON) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else { return }
        writeLock.lock(); defer { writeLock.unlock() }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0A]))
    }

    static func log(_ s: String) { FileHandle.standardError.write(Data("[enclave-mcp] \(s)\n".utf8)) }

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            src.setEventHandler { [weak self] in self?.shutdown() }
            src.resume()
            signalSources.append(src)
        }
    }
    private var signalSources: [DispatchSourceSignal] = []

    /// The session ended: sandboxes are disposable, so destroy the ones we own.
    func shutdown() -> Never {
        stateLock.lock(); let owned = Array(runners.values); stateLock.unlock()
        let g = DispatchGroup()
        for r in owned { g.enter(); DispatchQueue.global().async { r.destroy(); g.leave() } }
        _ = g.wait(timeout: .now() + 90)
        exit(0)
    }

    private func enforceExpiry() {
        let st = Store.read()
        stateLock.lock(); let owned = runners; stateLock.unlock()
        for (name, r) in owned {
            if let exp = st.sessions.first(where: { $0.vmName == name })?.expires, exp < Date() {
                Self.log("sandbox \(name) reached its time limit; destroying")
                DispatchQueue.global().async { r.stop() }
            }
        }
    }

    // MARK: protocol

    func handle(method: String, params: JSON) throws -> JSON {
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            return [
                "protocolVersion": Self.supportedProtocols.contains(requested) ? requested : Self.supportedProtocols[0],
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "enclave", "title": "Enclave VMs & Sandboxes", "version": Self.version],
                "instructions": Self.instructions,
            ]
        case "ping": return [:]
        case "tools/list": return ["tools": Tools.definitions]
        case "tools/call":
            guard let name = params["name"] as? String else { throw RPCError(code: -32602, message: "Missing tool name") }
            guard Tools.definitions.contains(where: { $0["name"] as? String == name }) else {
                throw RPCError(code: -32602, message: "Unknown tool: \(name)")
            }
            let args = params["arguments"] as? JSON ?? [:]
            let token = (params["_meta"] as? JSON)?["progressToken"]
            do {
                let text = try call(name, args, progressToken: token)
                return ["content": [["type": "text", "text": text]], "isError": false]
            } catch let e as ToolError {
                return ["content": [["type": "text", "text": e.message]], "isError": true]
            } catch {
                return ["content": [["type": "text", "text": "\(error)"]], "isError": true]
            }
        case "resources/list": return ["resources": []]
        case "prompts/list": return ["prompts": []]
        default: throw RPCError(code: -32601, message: "Method not found: \(method)")
        }
    }

    static let instructions = """
    Enclave runs disposable sandboxes and persistent VMs (macOS and ARM64 Linux) on this Mac via Tart.
    Typical flows:
    - Run code for another OS: run_ephemeral (one call: boot, copy files, run, collect output, destroy).
    - Interactive work: create_sandbox, then run_command / write_file / read_file / copy_to_vm, then destroy_sandbox.
    - Build something lasting for the user: create_vm (persistent) or customize_base_image (changes future sandboxes).
    Start with get_status to see base images, defaults and limits. Rules: at most 2 macOS VMs may run at once
    (Apple licence); Linux has no such limit and boots in ~15 s versus ~60 s for macOS. Sandboxes are deleted when
    stopped, when their time limit passes, or when this MCP session ends. Default network is internet-only
    (no LAN, no access to this Mac). Commands run as the guest user 'admin' (password admin, passwordless sudo
    on Cirrus Labs images); use as_root for root. Files can only be copied INTO VMs; read results with read_file
    or command output. Long operations (downloads, base customization) return a job_id: poll get_job.
    Prefer Linux sandboxes for anything that doesn't need macOS. Clones share disk space with their base.
    """

    // MARK: helpers

    func policy() throws -> AgentPolicy {
        let p = Store.read().agent
        if !p.enabled { throw ToolError("Agent access is turned off in Enclave (Settings → AI Agents).") }
        return p
    }

    func blocked(_ what: String) -> ToolError {
        ToolError("Not allowed by Enclave's agent settings: \(what). The user can change this in Enclave → AI Agents → Permissions.")
    }

    func markAgentCreated(_ name: String) { Store.mutate { if !$0.agentCreated.contains(name) { $0.agentCreated.append(name) } } }
    func unmarkAgentCreated(_ name: String) { Store.mutate { $0.agentCreated.removeAll { $0 == name } } }
    /// Mark *before* creating, so the app never sees the new VM without its
    /// agent tag (it would announce and show it as the user's own). Undone on failure.
    func asAgentCreated(_ name: String, _ body: () throws -> Void) throws {
        markAgentCreated(name)
        do { try body() } catch { unmarkAgentCreated(name); throw error }
    }
    func isAgentItem(_ name: String) -> Bool {
        let s = Store.read()
        if s.agentCreated.contains(name) { return true }
        if let sess = s.sessions.first(where: { $0.vmName == name }), sess.label?.hasPrefix("agent") == true { return true }
        stateLock.lock(); defer { stateLock.unlock() }
        return runners[name] != nil
    }

    func requireRunning(_ vm: String) throws {
        guard let v = try tart.localVMs().first(where: { $0.name == vm }) else { throw ToolError("No VM named '\(vm)'. Use list_vms.") }
        if !v.running { throw ToolError("'\(vm)' isn't running. Start it with start_vm (persistent VMs) or create a sandbox.") }
    }

    func requireAccess(_ vm: String) throws {
        let p = try policy()
        if !isAgentItem(vm) && !p.allowUserVMAccess { throw blocked("working inside VMs the agent didn't create ('\(vm)')") }
    }

    func network(_ args: JSON, default def: NetworkMode) throws -> NetworkMode {
        guard let s = args["network"] as? String else { return def }
        guard let m = NetworkMode.parse(s) else { throw ToolError("network must be internet, offline or full") }
        let pol = try policy()
        if m == .nat && !pol.allowFullNetwork { throw blocked("full network access (LAN + this Mac)") }
        if m.needsSoftnet && !Softnet.isReady {
            throw ToolError("Network isolation (Softnet) isn't enabled on this Mac yet, so '\(m.cliName)' can't be used. Ask the user to click Enable in Enclave, or use network \"full\" if they allow it.")
        }
        return m
    }

    /// Internet-only when Softnet is ready. Never silently widen to full
    /// network: only if the user allows full network for agents.
    func defaultNetwork() throws -> NetworkMode {
        if Softnet.isReady { return .softnet }
        if try policy().allowFullNetwork { return .nat }
        throw ToolError("Network isolation (Softnet) isn't enabled on this Mac, and agents aren't allowed full network access. Ask the user to click Enable (network isolation) in Enclave, or to allow full network for agents in Enclave → AI Agents.")
    }

    func resolveBase(_ args: JSON) throws -> String {
        let st = Store.read()
        if let b = args["base"] as? String, !b.isEmpty {
            guard tart.exists(b) || tart.isCached(b) else { throw ToolError("No base image or VM named '\(b)'. See get_status.") }
            return b
        }
        let os = (args["os"] as? String).flatMap(GuestOS.parse)
        if let b = st.defaultBase(for: os) { return b }
        throw ToolError(os == nil ? "No base images exist. Create one with create_base_image."
                                  : "No \(os!.title) base image exists. Create one with create_base_image (e.g. from ghcr.io/cirruslabs/ubuntu:latest).")
    }

    func json(_ obj: Any) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "\(obj)" }
        return String(decoding: d, as: UTF8.self)
    }

    static func clip(_ s: String, _ limit: Int = 40_000) -> String {
        guard s.count > limit else { return s }
        let head = s.prefix(limit / 4), tail = s.suffix(limit * 3 / 4)
        return head + "\n…[\(s.count - limit) characters omitted]…\n" + tail
    }

    func guestOS(_ vm: String) -> GuestOS { tart.guestOS(vm) ?? .macOS }

    /// Start a job; wait for it if asked (sending progress notifications), else return its id.
    func runJob(_ title: String, wait: Bool, maxWait: TimeInterval = 840, progressToken: Any?,
                _ work: @escaping (AgentJob) throws -> String) -> String {
        let job = AgentJob(title: title)
        stateLock.lock(); jobs[job.id] = job; stateLock.unlock()
        if let token = progressToken, wait {
            var last = Date.distantPast
            job.onUpdate = { [weak self] j in
                guard Date().timeIntervalSince(last) > 1 else { return }
                last = Date()
                let snap = j.snapshot
                var params: JSON = ["progressToken": token, "progress": snap["progress_percent"] as? Int ?? 0, "total": 100]
                if let d = snap["detail"] as? String { params["message"] = d }
                self?.send(["jsonrpc": "2.0", "method": "notifications/progress", "params": params])
            }
        }
        DispatchQueue.global().async {
            do { job.finish(result: try work(job)) } catch let e as ToolError { job.fail(e.message) } catch { job.fail("\(error)") }
        }
        if wait && job.wait(maxWait) {
            if let e = job.snapshot["error"] as? String { return "FAILED: \(e)" }
            return job.snapshot["result"] as? String ?? "done"
        }
        return json(["job_id": job.id, "status": "running", "title": title,
                     "note": "Still running in the background. Poll get_job with this job_id."])
    }

    // MARK: guest operations

    static let execScript = """
    cwd="$1"; cmd="$2"; root="$3"; shift 3
    h="$HOME"; [ -n "$h" ] || h="$(cd ~ 2>/dev/null && pwd)"
    case "$cwd" in ""|"~") cwd="$h" ;; "~/"*) cwd="$h/${cwd#\\~/}" ;; esac
    cd "$cwd" 2>/dev/null || { echo "enclave: no such directory: $cwd" >&2; exit 125; }
    if [ "$(uname)" = Darwin ]; then s=zsh; elif command -v bash >/dev/null 2>&1; then s=bash; else s=sh; fi
    export TERM=dumb LANG="${LANG:-C.UTF-8}" DEBIAN_FRONTEND=noninteractive
    if [ "$root" = 1 ]; then exec sudo -n env "$@" "$s" -lc "$cmd"; else exec env "$@" "$s" -lc "$cmd"; fi
    """

    struct ExecResult { let code: Int32; let stdout: String; let stderr: String; let timedOut: Bool; let seconds: Double }

    func exec(_ vm: String, _ command: String, cwd: String = "~", env: [String: String] = [:], root: Bool = false,
              stdin: String? = nil, timeout: TimeInterval = 300) throws -> ExecResult {
        var args = ["exec"] + (stdin != nil ? ["-i"] : []) + [vm, "/bin/sh", "-c", Self.execScript, "sh", cwd, command, root ? "1" : "0"]
        args += env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        let t0 = Date()
        let (r, timedOut) = try Shell.runLimited(tart.path, args, stdinData: stdin.map { Data($0.utf8) }, timeout: timeout)
        return ExecResult(code: timedOut ? 124 : r.status, stdout: r.stdout, stderr: r.stderr, timedOut: timedOut,
                          seconds: Date().timeIntervalSince(t0))
    }

    func describe(_ r: ExecResult, command: String) -> String {
        var s = "$ \(command)\nexit_code: \(r.code)\(r.timedOut ? " (timed out)" : "")  ·  \(String(format: "%.1f", r.seconds)) s\n"
        if !r.stdout.isEmpty { s += "--- stdout ---\n" + Self.clip(r.stdout) + (r.stdout.hasSuffix("\n") ? "" : "\n") }
        if !r.stderr.isEmpty { s += "--- stderr ---\n" + Self.clip(r.stderr, 15_000) + (r.stderr.hasSuffix("\n") ? "" : "\n") }
        if r.stdout.isEmpty && r.stderr.isEmpty { s += "(no output)\n" }
        return s
    }

    static let pathScript = """
    p="$1"; h="$HOME"; [ -n "$h" ] || h="$(cd ~ 2>/dev/null && pwd)"
    case "$p" in "~") p="$h" ;; "~/"*) p="$h/${p#\\~/}" ;; /*) ;; *) p="$h/$p" ;; esac

    """

    // MARK: sandbox creation

    func startSandbox(_ args: JSON, label: String, defaultTTL: Int? = nil) throws -> SandboxRunner {
        let p = try policy()
        let st = Store.read()
        let liveAgent = st.sessions.filter { $0.kind == .sandbox && $0.label?.hasPrefix("agent") == true }
        let running = Set(((try? tart.localVMs()) ?? []).filter(\.running).map(\.name))
        if liveAgent.filter({ running.contains($0.vmName) }).count >= p.maxSandboxes {
            throw ToolError("Agent sandbox limit reached (\(p.maxSandboxes) running). Destroy one with destroy_sandbox first.")
        }
        var req = SandboxRequest(base: try resolveBase(args))
        req.network = try network(args, default: try defaultNetwork())
        req.graphics = args["window"] as? Bool ?? false
        req.clipboard = false
        req.audio = false
        req.label = "agent: " + label
        req.ttlMinutes = (args["ttl_minutes"] as? Int).map { min(max($0, 5), 24 * 60) } ?? defaultTTL ?? p.sandboxTTLMinutes
        if let c = args["cpu"] as? Int { req.cpu = c }
        if let m = args["memory_gb"] as? Int { req.memoryMB = m * 1024 }
        req.readOnlyFolders = (args["readonly_folders"] as? [String] ?? []).map { $0.expandingTilde }
        let runner = SandboxRunner(request: req, tart: tart) { ev in
            if case .warning(let w) = ev { MCPServer.log(w) }
        }
        try runner.start()
        stateLock.lock(); runners[runner.vmName] = runner; stateLock.unlock()
        Thread.detachNewThread { [weak self] in
            runner.waitAndDestroy()
            self?.stateLock.lock(); self?.runners[runner.vmName] = nil; self?.stateLock.unlock()
        }
        return runner
    }

    func copyIn(_ vm: String, _ items: [JSON], os: GuestOS) throws -> [String] {
        var done: [String] = []
        for it in items {
            guard let src = it["source"] as? String else { throw ToolError("Each copy item needs a 'source' path on this Mac.") }
            let dest = it["destination"] as? String ?? os.defaultDestination
            let excl = it["exclude"] as? [String] ?? []
            let path = src.expandingTilde
            guard FileManager.default.fileExists(atPath: path) else { throw ToolError("No such file on this Mac: \(path)") }
            try Transfer.send(SendItem(source: path, destination: dest), to: vm, tart: tart, guestIsMac: os == .macOS, exclude: excl)
            done.append("\(URL(fileURLWithPath: path).lastPathComponent) → \(dest)")
        }
        return done
    }

    // MARK: tool dispatch

    func call(_ name: String, _ a: JSON, progressToken: Any?) throws -> String {
        _ = try policy()
        switch name {
        case "get_status": return try toolStatus()
        case "list_vms": return try toolListVMs()
        case "list_images": return try toolListImages(a)
        case "download_image": return try toolDownload(a, progressToken)
        case "get_job": return toolGetJob(a)
        case "create_sandbox": return try toolCreateSandbox(a)
        case "destroy_sandbox": return try toolDestroySandbox(a)
        case "run_command": return try toolRun(a)
        case "write_file": return try toolWriteFile(a)
        case "read_file": return try toolReadFile(a)
        case "copy_to_vm": return try toolCopy(a)
        case "run_ephemeral": return try toolEphemeral(a, progressToken)
        case "create_vm": return try toolCreateVM(a, progressToken)
        case "start_vm": return try toolStartVM(a)
        case "stop_vm": return try toolStopVM(a)
        case "configure_vm": return try toolConfigureVM(a)
        case "delete_vm": return try toolDeleteVM(a)
        case "create_base_image": return try toolCreateBase(a, progressToken)
        case "customize_base_image": return try toolCustomizeBase(a, progressToken)
        case "set_default_base": return try toolSetDefault(a)
        case "delete_base_image": return try toolDeleteBase(a)
        case "storage_report": return toolStorage()
        case "prune_cache": return try toolPrune(a)
        case "open_terminal": return try toolOpenTerminal(a)
        default: throw ToolError("Unknown tool \(name)")
        }
    }

    // MARK: tools — status & discovery

    func toolStatus() throws -> String {
        let st = Store.read()
        let vms = (try? tart.localVMs()) ?? []
        let running = vms.filter(\.running)
        let runningMac = running.filter { (tart.guestOS($0.name) ?? .macOS) == .macOS }.count
        let r = Storage.report(perVM: false)
        var bases: [JSON] = []
        for b in st.bases {
            var j: JSON = ["name": b.name, "os": b.guest.title, "origin": b.origin, "exists": vms.contains { $0.name == b.name }]
            if st.isDefault(b.name) { j["default"] = true }
            bases.append(j)
        }
        let p = st.agent
        let out: JSON = [
            "tart": ["path": tart.path, "version": tart.version() ?? "?"],
            "network_isolation_ready": Softnet.isReady,
            "default_network": (Softnet.isReady ? NetworkMode.softnet : NetworkMode.nat).cliName,
            "base_images": bases,
            "defaults": ["mode": st.baseMode == .single ? "single" : "per-os",
                         "default": (st.defaultBase(for: nil) as Any?) ?? NSNull(),
                         "macos": (st.defaultBase(for: .macOS) as Any?) ?? NSNull(),
                         "linux": (st.defaultBase(for: .linux) as Any?) ?? NSNull()],
            "running_vms": running.map(\.name),
            "macos_vms_running": "\(runningMac) of 2 allowed",
            "persistent_vms": st.persistent.map(\.name),
            "disk_free": Storage.format(r.freeBytes),
            "agent_permissions": [
                "persistent_vms": p.allowPersistentVMs, "base_changes": p.allowBaseChanges, "downloads": p.allowDownloads,
                "full_network": p.allowFullNetwork, "read_write_shares": p.allowReadWriteShares,
                "user_vm_access": p.allowUserVMAccess, "delete_user_items": p.allowDeletingUserItems,
                "max_sandboxes": p.maxSandboxes, "sandbox_ttl_minutes": p.sandboxTTLMinutes,
            ],
        ]
        return json(out)
    }

    func toolListVMs() throws -> String {
        let st = Store.read()
        let rows: [JSON] = try tart.localVMs().map { v in
            var j: JSON = ["name": v.name, "role": Manager.role(of: v, state: st), "state": v.state,
                           "os": (tart.guestOS(v.name) ?? .macOS).title, "disk_gb_logical": v.sizeGB]
            if st.agentCreated.contains(v.name) || isAgentItem(v.name) { j["created_by_agent"] = true }
            if let s = st.sessions.first(where: { $0.vmName == v.name }) {
                if let e = s.expires { j["expires_in_minutes"] = max(0, Int(e.timeIntervalSinceNow / 60)) }
                if let l = s.label { j["label"] = l }
            }
            if let pv = st.vm(v.name) {
                j["network"] = pv.network.cliName
                j["shared_folders"] = pv.shares.filter(\.enabled).map { ["path": $0.path, "read_only": $0.readOnly] }
            }
            return j
        }
        let cached = try tart.list().filter { !$0.isLocal && !$0.name.contains("@sha256") }.map(\.name)
        return json(["vms": rows, "downloaded_images": cached,
                     "note": "Sizes are logical; clones share blocks with their source."])
    }

    func toolListImages(_ a: JSON) throws -> String {
        let filter = (a["os"] as? String)?.lowercased() ?? "all"
        let sem = DispatchSemaphore(value: 0)
        var catalog: Catalog?
        Task { catalog = await CatalogService.load(forceRefresh: a["refresh"] as? Bool ?? false); sem.signal() }
        sem.wait()
        guard let c = catalog else { throw ToolError("Couldn't load the image catalog.") }
        let repos = c.repos.filter { filter == "all" || (filter.hasPrefix("mac") ? $0.os == "macOS" : $0.os == "Linux") }
        var sizes: [String: ImageSize] = [:]
        let lock = NSLock(); let g = DispatchGroup()
        for r in repos {
            g.enter()
            Task {
                if let s = try? await CatalogService.size(repo: r.repo, tag: "latest") { lock.lock(); sizes[r.repo] = s; lock.unlock() }
                g.leave()
            }
        }
        _ = g.wait(timeout: .now() + 30)
        let cached = Set(try tart.list().filter { !$0.isLocal }.map(\.name))
        let rows: [JSON] = repos.map { r in
            var j: JSON = ["image": r.ref("latest"), "os": r.os, "release": r.title, "flavor": r.flavor,
                           "tags": Array(r.tags.prefix(8)), "summary": r.summary, "login": r.credentials,
                           "already_downloaded": cached.contains(r.ref("latest"))]
            if let s = sizes[r.repo] { j["download_size"] = Storage.format(s.downloadBytes) }
            return j
        }
        return json(["images": rows, "note": "Use any tag as ghcr.io/<repo>:<tag>. Already-downloaded images clone for ~0 extra disk."])
    }

    func toolDownload(_ a: JSON, _ token: Any?) throws -> String {
        guard try policy().allowDownloads else { throw blocked("downloading images") }
        guard let ref = a["image"] as? String, ref.contains("/") else { throw ToolError("image must be a registry reference, e.g. ghcr.io/cirruslabs/ubuntu:latest") }
        if tart.isCached(ref) && !(a["refresh"] as? Bool ?? false) { return "Already downloaded: \(ref). Create from it with create_base_image or create_vm (no extra space)." }
        let t = tart
        return runJob("Download \(ref)", wait: a["wait"] as? Bool ?? false, progressToken: token) { job in
            try t.pull(ref) { p, line in job.update(p, line) }
            return "Downloaded \(ref)."
        }
    }

    func toolGetJob(_ a: JSON) -> String {
        stateLock.lock(); let all = jobs; stateLock.unlock()
        if let id = a["job_id"] as? String {
            guard let j = all[id] else { return "No job \(id) in this session." }
            if let w = a["wait_seconds"] as? Int, w > 0 { _ = j.wait(TimeInterval(min(w, 600))) }
            return json(j.snapshot)
        }
        return json(["jobs": all.values.sorted { $0.started > $1.started }.map(\.snapshot)])
    }

    // MARK: tools — sandboxes

    func toolCreateSandbox(_ a: JSON) throws -> String {
        let runner = try startSandbox(a, label: a["purpose"] as? String ?? "sandbox")
        let os = runner.guest
        var out: JSON = ["name": runner.vmName, "os": os.title, "base": runner.request.base,
                         "network": runner.request.network.cliName, "window": runner.request.graphics,
                         "expires_in_minutes": runner.request.ttlMinutes ?? 0]
        if !runner.request.readOnlyFolders.isEmpty { out["readonly_folders_at"] = os.sharesPath }
        if a["wait_ready"] as? Bool ?? true {
            guard runner.waitUntilReady(timeout: os == .macOS ? 240 : 150) else {
                runner.stop()
                throw ToolError("Sandbox \(runner.vmName) didn't become ready (no guest agent answered). It was shut down. Vanilla macOS images don't include the agent; use a 'base' flavor image.")
            }
            out["ready"] = true
            if let items = a["copy_in"] as? [JSON], !items.isEmpty { out["copied"] = try copyIn(runner.vmName, items, os: os) }
        } else {
            out["ready"] = false
            out["note"] = "Booting. run_command will fail until the guest agent answers (≈15 s Linux, ≈60 s macOS)."
        }
        out["warnings"] = runner.warnings
        return json(out)
    }

    func toolDestroySandbox(_ a: JSON) throws -> String {
        guard let vm = a["name"] as? String else { throw ToolError("name is required") }
        guard VMNames.isDisposable(vm) else { throw ToolError("'\(vm)' isn't a sandbox. Persistent VMs are removed with delete_vm.") }
        let pol = try policy()
        if !isAgentItem(vm) && !pol.allowDeletingUserItems { throw blocked("destroying sandboxes the user started") }
        stateLock.lock(); let r = runners[vm]; stateLock.unlock()
        if let r { r.stop(); r.destroy(); return "Destroyed \(vm)." }
        tart.stop(vm, timeout: 10)
        let s = Store.read().sessions.first { $0.vmName == vm }
        Cleanup.destroyVM(vm, tart: tart, staging: s?.staging)
        return "Destroyed \(vm)."
    }

    func toolRun(_ a: JSON) throws -> String {
        guard let vm = a["vm"] as? String, let cmd = a["command"] as? String else { throw ToolError("vm and command are required") }
        try requireAccess(vm); try requireRunning(vm)
        let r = try exec(vm, cmd, cwd: a["cwd"] as? String ?? "~", env: a["env"] as? [String: String] ?? [:],
                         root: a["as_root"] as? Bool ?? false, stdin: a["stdin"] as? String,
                         timeout: TimeInterval(min(max(a["timeout_seconds"] as? Int ?? 300, 1), 3600)))
        return describe(r, command: cmd)
    }

    func toolWriteFile(_ a: JSON) throws -> String {
        guard let vm = a["vm"] as? String, let path = a["path"] as? String, let content = a["content"] as? String else {
            throw ToolError("vm, path and content are required")
        }
        try requireAccess(vm); try requireRunning(vm)
        let data: Data
        if a["base64"] as? Bool ?? false {
            guard let d = Data(base64Encoded: content) else { throw ToolError("content isn't valid base64") }
            data = d
        } else { data = Data(content.utf8) }
        let mode = a["mode"] as? String ?? ""
        let script = Self.pathScript + """
        mkdir -p "$(dirname "$p")" && cat > "$p" || exit 1
        [ -n "$2" ] && chmod "$2" "$p"
        echo "$p"
        """
        let (r, to) = try Shell.runLimited(tart.path, ["exec", "-i", vm, "/bin/sh", "-c", script, "sh", path, mode], stdinData: data, timeout: 120)
        if to || !r.ok { throw ToolError("Writing \(path) failed: \(r.combinedError)") }
        return "Wrote \(data.count) bytes to \(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) in \(vm)."
    }

    func toolReadFile(_ a: JSON) throws -> String {
        guard let vm = a["vm"] as? String, let path = a["path"] as? String else { throw ToolError("vm and path are required") }
        try requireAccess(vm); try requireRunning(vm)
        let maxBytes = min(max(a["max_bytes"] as? Int ?? 100_000, 1), 2_000_000)
        let script = Self.pathScript + """
        [ -f "$p" ] || { echo "not a file: $p" >&2; exit 2; }
        wc -c < "$p" >&2; head -c "$2" "$p"
        """
        let (r, to) = try Shell.runLimited(tart.path, ["exec", vm, "/bin/sh", "-c", script, "sh", path, String(maxBytes)], timeout: 60)
        if to || !r.ok { throw ToolError("Reading \(path) failed: \(r.combinedError)") }
        let total = Int(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)) ?? r.stdout.utf8.count
        let truncated = total > maxBytes ? " (first \(maxBytes) of \(total) bytes)" : ""
        if r.stdout.contains("\u{FFFD}") || r.stdout.contains("\u{0}") {
            let (b, _) = try Shell.runLimited(tart.path, ["exec", vm, "/bin/sh", "-c", Self.pathScript + "head -c \"$2\" \"$p\" | base64", "sh", path, String(maxBytes)], timeout: 60)
            return "\(path)\(truncated), binary, base64:\n" + b.stdout
        }
        return "\(path)\(truncated):\n" + r.stdout
    }

    func toolCopy(_ a: JSON) throws -> String {
        guard let vm = a["vm"] as? String else { throw ToolError("vm is required") }
        try requireAccess(vm); try requireRunning(vm)
        guard Transfer.waitForAgent(vm, tart: tart, timeout: 60) else { throw ToolError("\(vm) has no guest agent; files can't be copied.") }
        var items = a["items"] as? [JSON] ?? []
        if let s = a["source"] as? String { items.append(["source": s, "destination": a["destination"] ?? guestOS(vm).defaultDestination, "exclude": a["exclude"] ?? []]) }
        guard !items.isEmpty else { throw ToolError("Give source (and destination), or items[]") }
        return "Copied into \(vm):\n" + (try copyIn(vm, items, os: guestOS(vm))).joined(separator: "\n")
    }

    func toolEphemeral(_ a: JSON, _ token: Any?) throws -> String {
        guard let cmd = a["command"] as? String else { throw ToolError("command is required") }
        let timeout = min(max(a["timeout_seconds"] as? Int ?? 600, 10), 3600)
        let keep = a["keep"] as? Bool ?? false
        // Fail fast on argument problems before booting anything.
        _ = try resolveBase(a); _ = try network(a, default: try defaultNetwork())
        let ttl = timeout / 60 + 15
        return runJob("Run in a fresh sandbox: \(cmd.prefix(60))", wait: a["wait"] as? Bool ?? true, maxWait: TimeInterval(timeout + 300),
                      progressToken: token) { [self] job in
            job.update(0.05, "Booting sandbox")
            let runner = try startSandbox(a, label: a["purpose"] as? String ?? "run_ephemeral", defaultTTL: ttl)
            defer { if !keep { runner.stop(); runner.destroy() } }
            let os = runner.guest
            guard runner.waitUntilReady(timeout: os == .macOS ? 240 : 150) else { throw ToolError("Sandbox didn't become ready (no guest agent).") }
            var report = "sandbox: \(runner.vmName) (\(os.title), base \(runner.request.base), network \(runner.request.network.cliName))\n"
            if let items = a["copy_in"] as? [JSON], !items.isEmpty {
                job.update(0.25, "Copying files")
                report += "copied: " + (try copyIn(runner.vmName, items, os: os)).joined(separator: ", ") + "\n"
            }
            let cwd = a["cwd"] as? String ?? "~"
            let env = a["env"] as? [String: String] ?? [:]
            for (i, s) in (a["setup"] as? [String] ?? []).enumerated() {
                job.update(0.3, "Setup \(i + 1): \(s.prefix(60))")
                let r = try exec(runner.vmName, s, cwd: cwd, env: env, root: a["as_root"] as? Bool ?? false, timeout: TimeInterval(timeout))
                report += "\n[setup \(i + 1)] " + describe(r, command: s)
                if r.code != 0 { report += "\nSetup failed; main command not run."; return report + (keep ? "\nSandbox kept: \(runner.vmName)" : "") }
            }
            job.update(0.6, "Running command")
            let r = try exec(runner.vmName, cmd, cwd: cwd, env: env, root: a["as_root"] as? Bool ?? false,
                             stdin: a["stdin"] as? String, timeout: TimeInterval(timeout))
            report += "\n" + describe(r, command: cmd)
            if let outs = a["collect_files"] as? [String] {
                for path in outs.prefix(10) {
                    if let txt = try? toolReadFile(["vm": runner.vmName, "path": path, "max_bytes": 50_000]) { report += "\n--- \(txt)\n" }
                }
            }
            report += keep ? "\nSandbox kept running: \(runner.vmName) (destroy_sandbox when done)." : "\nSandbox destroyed."
            return report
        }
    }

    // MARK: tools — persistent VMs

    func toolCreateVM(_ a: JSON, _ token: Any?) throws -> String {
        let p = try policy()
        guard p.allowPersistentVMs else { throw blocked("creating persistent VMs") }
        guard let name = a["name"] as? String else { throw ToolError("name is required") }
        try VMNames.validate(name)
        if tart.exists(name) { throw ToolError("A VM named '\(name)' already exists.") }
        let source: String
        if let f = a["from"] as? String { source = f } else { source = try resolveBase(a) }
        if source.contains("/") && !tart.isCached(source) && !p.allowDownloads { throw blocked("downloading images") }
        let net = try network(a, default: try defaultNetwork())
        var shares: [FolderShare] = []
        for s in a["shared_folders"] as? [JSON] ?? [] {
            guard let path = (s["path"] as? String)?.expandingTilde else { continue }
            let ro = s["read_only"] as? Bool ?? true
            if !ro && !p.allowReadWriteShares { throw blocked("read-write folder sharing") }
            shares.append(FolderShare(path: path, readOnly: ro))
        }
        _ = try VMNames.dirArgs(shares)   // validates paths now
        let settings = Tart.Settings(cpu: a["cpu"] as? Int, memoryMB: (a["memory_gb"] as? Int).map { $0 * 1024 },
                                     diskGB: a["disk_gb"] as? Int)
        let start = a["start"] as? Bool ?? false
        let t = tart
        return runJob("Create VM \(name) from \(source)", wait: a["wait"] as? Bool ?? true, progressToken: token) { [self] job in
            try asAgentCreated(name) {
                try Manager.createVM(name: name, from: source, tart: t, settings: settings) { pr, l in job.update(pr, l) }
            }
            try Manager.updateVM(name) { $0.network = net; $0.shares = shares; $0.clipboard = false }
            var msg = "Created persistent VM \(name) from \(source) (network \(net.cliName))."
            if start { msg += "\n" + (try toolStartVM(["name": name, "window": a["window"] ?? false])) }
            return msg
        }
    }

    func toolStartVM(_ a: JSON) throws -> String {
        guard let name = a["name"] as? String else { throw ToolError("name is required") }
        try requireAccess(name)
        guard Store.read().vm(name) != nil else { throw ToolError("'\(name)' isn't a persistent VM. Sandboxes are made with create_sandbox.") }
        if tart.isRunning(name) { return "\(name) is already running." }
        let proc = try Manager.startVM(name, tart: tart, graphics: a["window"] as? Bool ?? false)
        guard a["wait_ready"] as? Bool ?? true else { return "Starting \(name)." }
        let os = guestOS(name)
        guard Transfer.waitForAgent(name, tart: tart, timeout: os == .macOS ? 240 : 150, alive: { proc.isRunning }) else {
            return "Started \(name), but its guest agent didn't answer, so run_command won't work. It may still be booting."
        }
        var msg = "\(name) is running and ready."
        do { try Manager.mountSharesAfterBoot(name, tart: tart, process: proc) } catch { msg += " Warning: \(error)" }
        if let v = Store.read().vm(name), !v.shares.filter(\.enabled).isEmpty { msg += " Shared folders are at \(os.sharesPath)." }
        return msg
    }

    func toolStopVM(_ a: JSON) throws -> String {
        guard let name = a["name"] as? String else { throw ToolError("name is required") }
        try requireAccess(name)
        let pol = try policy()
        if VMNames.isDisposable(name) && !isAgentItem(name) && !pol.allowDeletingUserItems {
            throw blocked("stopping (and so deleting) sandboxes the user started")
        }
        tart.stop(name, timeout: (a["force"] as? Bool ?? false) ? 2 : 30)
        return VMNames.isDisposable(name) ? "Stopped \(name); sandboxes are deleted when stopped." : "Stopped \(name)."
    }

    func toolConfigureVM(_ a: JSON) throws -> String {
        let p = try policy()
        guard let name = a["name"] as? String else { throw ToolError("name is required") }
        try requireAccess(name)
        if Store.read().base(name) != nil && !p.allowBaseChanges { throw blocked("changing base images") }
        var changes: [String] = []
        let s = Tart.Settings(cpu: a["cpu"] as? Int, memoryMB: (a["memory_gb"] as? Int).map { $0 * 1024 },
                              diskGB: a["disk_gb"] as? Int, display: a["display"] as? String)
        if s.cpu != nil || s.memoryMB != nil || s.diskGB != nil || s.display != nil {
            if tart.isRunning(name) { throw ToolError("Stop \(name) before changing CPU, memory, disk or display.") }
            try tart.set(name, s); changes.append("hardware updated")
        }
        if Store.read().vm(name) != nil {
            let net = a["network"] != nil ? try network(a, default: .softnet) : nil
            var adds: [FolderShare] = []
            for sh in a["add_shared_folders"] as? [JSON] ?? [] {
                guard let path = (sh["path"] as? String)?.expandingTilde else { continue }
                let ro = sh["read_only"] as? Bool ?? true
                if !ro && !p.allowReadWriteShares { throw blocked("read-write folder sharing") }
                adds.append(FolderShare(path: path, readOnly: ro))
            }
            _ = try VMNames.dirArgs(adds)
            let removes = Set((a["remove_shared_folders"] as? [String] ?? []).map { $0.expandingTilde })
            try Manager.updateVM(name) { vm in
                if let net { vm.network = net }
                if let c = a["clipboard"] as? Bool { vm.clipboard = c }
                vm.shares.removeAll { removes.contains($0.path) }
                for x in adds { vm.shares.removeAll { $0.path == x.path }; vm.shares.append(x) }
            }
            if net != nil { changes.append("network \(net!.cliName)") }
            if !adds.isEmpty { changes.append("shared \(adds.map(\.path).joined(separator: ", "))") }
            if !removes.isEmpty { changes.append("unshared \(removes.joined(separator: ", "))") }
            if tart.isRunning(name) && (net != nil || !adds.isEmpty || !removes.isEmpty) {
                changes.append("network and folder changes apply after a restart (stop_vm, start_vm)")
            }
        } else if a["network"] != nil || a["add_shared_folders"] != nil {
            throw ToolError("Network and folder settings are for persistent VMs; base images get them per sandbox.")
        }
        return changes.isEmpty ? "Nothing to change." : "\(name): " + changes.joined(separator: "; ") + "."
    }

    func toolDeleteVM(_ a: JSON) throws -> String {
        guard let name = a["name"] as? String else { throw ToolError("name is required") }
        guard a["confirm"] as? Bool == true else { throw ToolError("Deleting \(name) is permanent. Ask the user, then call again with confirm: true.") }
        let st = Store.read()
        if st.base(name) != nil { throw ToolError("'\(name)' is a base image; use delete_base_image.") }
        let pol = try policy()
        if !st.agentCreated.contains(name) && !pol.allowDeletingUserItems { throw blocked("deleting VMs the user created ('\(name)')") }
        try Manager.deleteVM(name, tart: tart)
        unmarkAgentCreated(name)
        return "Deleted \(name)."
    }

    // MARK: tools — base images

    func toolCreateBase(_ a: JSON, _ token: Any?) throws -> String {
        let p = try policy()
        guard p.allowBaseChanges else { throw blocked("creating or changing base images") }
        guard let name = a["name"] as? String, let from = a["from"] as? String else { throw ToolError("name and from are required") }
        try VMNames.validate(name)
        if from.contains("/") && !tart.isCached(from) && !p.allowDownloads { throw blocked("downloading images") }
        let def = a["make_default"] as? Bool ?? false
        let t = tart
        return runJob("Base image \(name) from \(from)", wait: a["wait"] as? Bool ?? false, progressToken: token) { [self] job in
            try asAgentCreated(name) {
                try Manager.createBase(name: name, from: from, tart: t, makeDefault: def) { pr, l in job.update(pr, l) }
            }
            let os = Store.read().base(name)?.guest.title ?? "?"
            return "Base image \(name) (\(os)) is ready" + (def ? " and is now the default." : ".")
        }
    }

    func toolCustomizeBase(_ a: JSON, _ token: Any?) throws -> String {
        let p = try policy()
        guard p.allowBaseChanges else { throw blocked("creating or changing base images") }
        guard let base = a["base"] as? String, Store.read().base(base) != nil else { throw ToolError("base must be an existing base image (see get_status).") }
        guard let cmds = a["commands"] as? [String], !cmds.isEmpty else { throw ToolError("commands is required (shell commands run in order)") }
        let newName = a["new_name"] as? String
        if let n = newName { try VMNames.validate(n); if tart.exists(n) { throw ToolError("'\(n)' already exists.") } }
        let apply = a["apply"] as? Bool ?? true
        let net = try network(a, default: try defaultNetwork())
        let perCmd = TimeInterval(min(max(a["timeout_seconds"] as? Int ?? 1800, 30), 7200))
        let t = tart
        return runJob("Customize \(newName ?? base)", wait: a["wait"] as? Bool ?? false, progressToken: token) { [self] job in
            // Work on a copy: either the new base, or "<base>-editing" swapped in on success.
            let target: String
            if let n = newName {
                job.update(0.02, "Cloning \(base) → \(n)")
                try asAgentCreated(n) { try Manager.createBase(name: n, from: base, tart: t, makeDefault: false) }
                target = n
            } else {
                if Manager.pendingEdits(tart: t).contains(where: { $0.base == base }) {
                    throw ToolError("\(base) already has an unapplied edit. Ask the user to apply or discard it in Enclave first.")
                }
                target = Manager.editName(for: base)
            }
            job.update(0.05, "Booting \(target)")
            let proc: Process
            if newName != nil {
                proc = try t.spawnRun(target, args: ["--no-graphics"] + net.tartArgs, logURL: Paths.logs.appendingPathComponent("\(target).log"), detached: true)
            } else {
                proc = try Manager.beginEdit(base: base, tart: t, graphics: false, extraArgs: net.tartArgs)
            }
            func cleanupFailure() {
                t.stop(target, timeout: 30); proc.waitUntilExit()
                if newName != nil { try? Manager.removeBase(target, deleteVM: true, tart: t); unmarkAgentCreated(target) }
                else { try? Manager.discardEdit(base: base, tart: t) }
            }
            guard Transfer.waitForAgent(target, tart: t, timeout: 300, alive: { proc.isRunning }) else {
                cleanupFailure(); throw ToolError("\(target) booted without a guest agent; can't run commands. Nothing was changed.")
            }
            let isMac = guestOS(target) == .macOS
            var log = ""
            if net == .softnet {
                // Temporary: restored below so the saved base keeps its own DNS settings.
                do { try Transfer.usePublicDNS(target, tart: t, guestIsMac: isMac) }
                catch { log += "\nWarning: \(error)" }
            }
            for (i, c) in cmds.enumerated() {
                job.update(0.1 + 0.8 * Double(i) / Double(cmds.count), "Step \(i + 1)/\(cmds.count): \(c.prefix(60))")
                let r = try exec(target, c, root: a["as_root"] as? Bool ?? false, timeout: perCmd)
                log += "\n[\(i + 1)] " + describe(r, command: c)
                if r.code != 0 {
                    cleanupFailure()
                    return "Step \(i + 1) failed, so nothing was changed (the copy was discarded).\n" + log
                }
            }
            job.update(0.92, "Shutting down cleanly")
            if net == .softnet {
                do { try Transfer.restoreDNS(target, tart: t, guestIsMac: isMac) }
                catch { cleanupFailure(); throw ToolError("All steps succeeded, but \(error), so nothing was saved (the copy was discarded).\n" + log) }
            }
            _ = try? exec(target, "sync", timeout: 60)
            t.stop(target, timeout: 60); proc.waitUntilExit()
            if let n = newName {
                if a["make_default"] as? Bool ?? false { try Manager.setDefaultBase(n) }
                return "New base image \(n) created from \(base) with all \(cmds.count) steps applied. \(base) is unchanged.\n" + log
            }
            if apply {
                try Manager.applyEdit(base: base, tart: t)
                return "Applied all \(cmds.count) steps to \(base). New sandboxes use the updated image; existing VMs are unchanged.\n" + log
            }
            return "All steps succeeded. The edit is waiting for the user to Apply or Discard in Enclave → Base Images.\n" + log
        }
    }

    func toolSetDefault(_ a: JSON) throws -> String {
        guard try policy().allowBaseChanges else { throw blocked("changing default base images") }
        guard let name = a["name"] as? String else { throw ToolError("name is required") }
        try Manager.setDefaultBase(name)
        let st = Store.read()
        return st.baseMode == .perOS ? "\(name) is now the default \(st.base(name)?.guest.title ?? "") base." : "\(name) is now the default base."
    }

    func toolDeleteBase(_ a: JSON) throws -> String {
        guard try policy().allowBaseChanges else { throw blocked("changing base images") }
        guard let name = a["name"] as? String else { throw ToolError("name is required") }
        guard a["confirm"] as? Bool == true else { throw ToolError("Deleting base image \(name) is permanent. Ask the user, then call again with confirm: true.") }
        let pol = try policy()
        if !Store.read().agentCreated.contains(name) && !pol.allowDeletingUserItems { throw blocked("deleting base images the user created ('\(name)')") }
        try Manager.removeBase(name, deleteVM: a["keep_vm"] as? Bool != true, tart: tart)
        unmarkAgentCreated(name)
        return "Removed base image \(name)."
    }

    // MARK: tools — storage & misc

    func toolStorage() -> String {
        let r = Storage.report()
        return json(["vms": Storage.format(r.vmsBytes), "download_cache": Storage.format(r.ociCacheBytes),
                     "ipsw_cache": Storage.format(r.ipswCacheBytes), "temporary": Storage.format(r.tmpBytes + r.stagingBytes),
                     "free": Storage.format(r.freeBytes),
                     "per_vm_logical": r.perVM.mapValues { Storage.format($0) },
                     "note": "Clones share blocks (APFS copy-on-write), so per-VM sizes overlap and overstate real use."])
    }

    func toolPrune(_ a: JSON) throws -> String {
        guard a["confirm"] as? Bool == true else { throw ToolError("Pruning deletes downloaded images. Ask the user, then call again with confirm: true.") }
        if !(try policy()).allowDeletingUserItems { throw blocked("pruning the download cache") }
        let mode: Tart.PruneMode = (a["older_than_days"] as? Int).map { .olderThan(days: $0) } ?? (a["budget_gb"] as? Int).map { .budget(gb: $0) } ?? .all
        let before = Storage.report(perVM: false).total
        try tart.pruneCaches(mode)
        let removed = Cleanup.reap(tart: tart)
        let after = Storage.report(perVM: false).total
        return "Pruned. Freed \(Storage.format(max(0, before - after)))" + (removed.isEmpty ? "." : "; also removed leftover sandboxes \(removed.joined(separator: ", ")).")
    }

    func toolOpenTerminal(_ a: JSON) throws -> String {
        guard let vm = a["vm"] as? String else { throw ToolError("vm is required") }
        try requireRunning(vm)
        try TerminalLauncher.open(vm: vm, os: guestOS(vm), tart: tart)
        return "Opened a Terminal window on the user's Mac with a shell inside \(vm)."
    }
}

// MARK: - tool definitions

enum Tools {
    static func obj(_ props: JSON, required: [String] = []) -> JSON {
        ["type": "object", "properties": props, "required": required, "additionalProperties": false]
    }
    static func s(_ d: String, _ e: [String]? = nil) -> JSON { var j: JSON = ["type": "string", "description": d]; if let e { j["enum"] = e }; return j }
    static func i(_ d: String) -> JSON { ["type": "integer", "description": d] }
    static func b(_ d: String) -> JSON { ["type": "boolean", "description": d] }
    static func arr(_ items: JSON, _ d: String) -> JSON { ["type": "array", "items": items, "description": d] }
    static func ann(_ title: String, readOnly: Bool = false, destructive: Bool = false, idempotent: Bool = false, openWorld: Bool = false) -> JSON {
        ["title": title, "readOnlyHint": readOnly, "destructiveHint": destructive, "idempotentHint": idempotent, "openWorldHint": openWorld]
    }
    static func tool(_ name: String, _ title: String, _ desc: String, _ schema: JSON, _ annotations: JSON) -> JSON {
        ["name": name, "title": title, "description": desc, "inputSchema": schema, "annotations": annotations]
    }

    static let osParam = s("Guest OS when no base is given: uses that OS's default base image.", ["linux", "macos"])
    static let baseParam = s("Base image (or VM, or downloaded image ref) to clone. Default: the default base for `os`.")
    static let netParam = s("internet (default: internet only, LAN and this Mac blocked) | offline (no network) | full (internet + LAN + this Mac; needs user permission)", ["internet", "offline", "full"])
    static let copyItems = arr(obj(["source": s("File or folder on this Mac"),
                                    "destination": s("Directory inside the VM (default ~/Desktop on macOS, ~ on Linux)"),
                                    "exclude": arr(s("tar exclude pattern"), "Patterns to skip, e.g. .git, node_modules")], required: ["source"]),
                               "Files/folders to copy into the VM (one-way, Mac → VM).")
    static let envParam: JSON = ["type": "object", "additionalProperties": ["type": "string"], "description": "Environment variables"]

    static let definitions: [JSON] = [
        tool("get_status", "Enclave status",
             "Overview: base images and defaults, running VMs, macOS VM limit (2), network isolation, disk free and what the user allows agents to do. Call this first.",
             obj([:]), ann("Enclave status", readOnly: true, idempotent: true)),
        tool("list_vms", "List VMs",
             "All local VMs (base images, persistent VMs, sandboxes) with OS, state, network, shared folders, and which ones the agent created. Also lists downloaded images.",
             obj([:]), ann("List VMs", readOnly: true, idempotent: true)),
        tool("list_images", "List downloadable images",
             "Images available to download (macOS releases, Ubuntu/Debian/Fedora ARM64), with tags, download sizes and whether each is already downloaded.",
             obj(["os": s("Filter", ["all", "macos", "linux"]), "refresh": b("Re-fetch from the registry")]),
             ann("List images", readOnly: true, idempotent: true, openWorld: true)),
        tool("download_image", "Download image",
             "Download a registry image into the local cache (e.g. ghcr.io/cirruslabs/ubuntu:latest). Returns a job_id unless wait=true. Usually unnecessary: create_base_image/create_vm download automatically.",
             obj(["image": s("Registry reference"), "wait": b("Block until done (default false)"), "refresh": b("Re-pull even if cached")], required: ["image"]),
             ann("Download image", openWorld: true)),
        tool("get_job", "Get job status",
             "Status, progress and result of a background job (downloads, customizations, long runs). Omit job_id to list all jobs from this session.",
             obj(["job_id": s("Job id"), "wait_seconds": i("Wait up to this long for it to finish (max 600)")]),
             ann("Get job", readOnly: true)),
        tool("create_sandbox", "Create sandbox",
             "Boot a disposable VM (cloned from a base in ~1 s, ~0 extra disk). Deleted completely when stopped, after ttl_minutes, or when this session ends. Returns its name for run_command etc. Linux boots in ~15 s, macOS ~60 s.",
             obj(["os": osParam, "base": baseParam, "network": netParam,
                  "readonly_folders": arr(s("Folder on this Mac"), "Mac folders to expose read-only (at /Volumes/My Shared Files on macOS, /mnt/shared on Linux)"),
                  "copy_in": copyItems, "cpu": i("CPU cores"), "memory_gb": i("Memory in GB"),
                  "window": b("Show a VM window to the user (default false)"),
                  "ttl_minutes": i("Auto-destroy after this many minutes (default from user settings, 5–1440)"),
                  "purpose": s("Short label shown to the user, e.g. 'run tests on Ubuntu'"),
                  "wait_ready": b("Wait until commands can run (default true)")]),
             ann("Create sandbox")),
        tool("destroy_sandbox", "Destroy sandbox", "Shut down a sandbox and delete it and everything inside it.",
             obj(["name": s("Sandbox name (sandbox-<number>)")], required: ["name"]), ann("Destroy sandbox", destructive: true, idempotent: true)),
        tool("run_command", "Run command in VM",
             "Run a shell command inside a running VM or sandbox (login shell: zsh on macOS, bash on Linux; user 'admin'). Returns exit code, stdout and stderr (large output is trimmed in the middle).",
             obj(["vm": s("VM or sandbox name"), "command": s("Shell command"), "cwd": s("Working directory (default ~)"),
                  "env": envParam, "as_root": b("Run with sudo"), "stdin": s("Text passed on stdin"),
                  "timeout_seconds": i("Kill after this long (default 300, max 3600)")], required: ["vm", "command"]),
             ann("Run command", destructive: true)),
        tool("write_file", "Write file in VM",
             "Create or overwrite a file inside a running VM (parent folders are created). Use for scripts, configs and test files. Nothing is written on the Mac.",
             obj(["vm": s("VM name"), "path": s("Path in the VM; ~ and relative paths are under the user's home"),
                  "content": s("File content"), "base64": b("content is base64 (binary files)"), "mode": s("chmod mode, e.g. 755")],
                 required: ["vm", "path", "content"]),
             ann("Write file", destructive: true)),
        tool("read_file", "Read file from VM", "Read a file from inside a running VM (text, or base64 for binary). The content is returned to you; nothing is written on the Mac.",
             obj(["vm": s("VM name"), "path": s("Path in the VM"), "max_bytes": i("Limit (default 100000)")], required: ["vm", "path"]),
             ann("Read file", readOnly: true, idempotent: true)),
        tool("copy_to_vm", "Copy files into VM", "Copy files or folders from this Mac into a running VM (one-way). Good for sending a project to test.",
             obj(["vm": s("VM name"), "source": s("File or folder on this Mac"), "destination": s("Directory in the VM"),
                  "exclude": arr(s("pattern"), "Skip patterns, e.g. .git, node_modules"), "items": copyItems], required: ["vm"]),
             ann("Copy into VM")),
        tool("run_ephemeral", "Run in a throwaway VM",
             "One call to run something on another OS: boot a fresh sandbox, copy files in, run setup steps, run the command, return output (and optionally files), then destroy the sandbox. Ideal for test scripts, builds or untrusted code.",
             obj(["command": s("Main command"), "os": osParam, "base": baseParam, "network": netParam,
                  "copy_in": copyItems, "setup": arr(s("command"), "Commands to run first, in order; stops on failure"),
                  "cwd": s("Working directory (default ~)"), "env": envParam, "as_root": b("Run with sudo"),
                  "stdin": s("stdin for the main command"),
                  "collect_files": arr(s("path in VM"), "Files to read back after the run (max 10)"),
                  "timeout_seconds": i("Per-command limit (default 600)"), "cpu": i("CPU cores"), "memory_gb": i("Memory in GB"),
                  "keep": b("Keep the sandbox running afterwards (default false)"), "purpose": s("Short label for the user"),
                  "wait": b("Wait for the result (default true); false returns a job_id")], required: ["command"]),
             ann("Run in throwaway VM", destructive: false, openWorld: true)),
        tool("create_vm", "Create persistent VM",
             "Create a VM that keeps its data across restarts, cloned from a base image or a registry image (~0 extra disk when cloned from a base or an already-downloaded image).",
             obj(["name": s("VM name (letters, digits, . _ -)"), "from": s("Base image, VM or registry image ref. Default: default base for `os`"),
                  "os": osParam, "cpu": i("CPU cores"), "memory_gb": i("Memory in GB"), "disk_gb": i("Disk size in GB (can only grow)"),
                  "network": netParam,
                  "shared_folders": arr(obj(["path": s("Folder on this Mac"), "read_only": b("Default true")], required: ["path"]), "Mac folders the VM can see"),
                  "start": b("Start it afterwards"), "window": b("If starting, show a window"),
                  "wait": b("Wait until created (default true); false returns a job_id")], required: ["name"]),
             ann("Create VM")),
        tool("start_vm", "Start VM", "Start a persistent VM (headless unless window=true) and wait until commands can run. Linux shared folders are mounted at /mnt/shared.",
             obj(["name": s("VM name"), "window": b("Show a window to the user"), "wait_ready": b("Default true")], required: ["name"]),
             ann("Start VM", idempotent: true)),
        tool("stop_vm", "Stop VM", "Shut down a VM. Sandboxes are deleted when stopped.",
             obj(["name": s("VM name"), "force": b("Don't wait for a clean shutdown")], required: ["name"]),
             ann("Stop VM", destructive: true, idempotent: true)),
        tool("configure_vm", "Configure VM",
             "Change CPU/memory/disk/display (VM must be stopped), or a persistent VM's network, clipboard and shared folders (applied on next start).",
             obj(["name": s("VM or base image name"), "cpu": i("CPU cores"), "memory_gb": i("Memory GB"), "disk_gb": i("Disk GB (grow only)"),
                  "display": s("e.g. 1920x1080"), "network": netParam, "clipboard": b("Clipboard sharing"),
                  "add_shared_folders": arr(obj(["path": s("Folder on this Mac"), "read_only": b("Default true")], required: ["path"]), "Folders to share"),
                  "remove_shared_folders": arr(s("path"), "Folders to stop sharing")], required: ["name"]),
             ann("Configure VM")),
        tool("delete_vm", "Delete VM", "Permanently delete a persistent VM and its data. Requires confirm=true after the user agrees.",
             obj(["name": s("VM name"), "confirm": b("Must be true")], required: ["name", "confirm"]), ann("Delete VM", destructive: true)),
        tool("create_base_image", "Create base image",
             "Create a base image (template for sandboxes) from a registry image (downloads if needed), another base or a VM. Returns a job_id unless wait=true.",
             obj(["name": s("New base name"), "from": s("e.g. ghcr.io/cirruslabs/ubuntu:latest, or an existing base/VM"),
                  "make_default": b("Make it the default base for its OS"), "wait": b("Block until done (default false)")], required: ["name", "from"]),
             ann("Create base image", openWorld: true)),
        tool("customize_base_image", "Customize base image",
             "Install software or change settings in a base image by running shell commands in a headless copy. All steps must succeed or nothing changes. Either updates the base (apply=true), leaves the change for the user to review (apply=false), or creates a new base (new_name) leaving the original untouched. Returns a job_id unless wait=true.",
             obj(["base": s("Base image to start from"), "commands": arr(s("shell command"), "Run in order, e.g. 'sudo apt-get update', 'sudo apt-get install -y python3-pip'"),
                  "new_name": s("Create a new base with this name instead of changing `base` (recommended)"),
                  "apply": b("When editing in place: apply automatically (default true) or leave for user review"),
                  "make_default": b("With new_name: make the new base the default"), "network": netParam,
                  "as_root": b("Run every command with sudo"), "timeout_seconds": i("Per-command limit (default 1800)"),
                  "wait": b("Block until done (default false)")], required: ["base", "commands"]),
             ann("Customize base image", destructive: true, openWorld: true)),
        tool("set_default_base", "Set default base", "Make a base image the default (per OS when the user uses separate macOS/Linux defaults).",
             obj(["name": s("Base image")], required: ["name"]), ann("Set default base", idempotent: true)),
        tool("delete_base_image", "Delete base image", "Permanently delete a base image. Requires confirm=true after the user agrees. VMs already cloned from it keep working.",
             obj(["name": s("Base image"), "confirm": b("Must be true"), "keep_vm": b("Only unmark it as a base; keep the VM")], required: ["name", "confirm"]),
             ann("Delete base image", destructive: true)),
        tool("storage_report", "Storage report", "Disk used by VMs, the download cache and temp files, and free space.",
             obj([:]), ann("Storage report", readOnly: true, idempotent: true)),
        tool("prune_cache", "Prune download cache", "Delete downloaded images from the cache (VMs are unaffected). Requires confirm=true after the user agrees.",
             obj(["confirm": b("Must be true"), "older_than_days": i("Only images unused this long"), "budget_gb": i("Shrink cache to this size")], required: ["confirm"]),
             ann("Prune cache", destructive: true)),
        tool("open_terminal", "Open Terminal for the user", "Open a Terminal window on the user's Mac with a shell inside a running VM, e.g. to hand a VM over to the user.",
             obj(["vm": s("VM name")], required: ["vm"]), ann("Open terminal")),
    ]
}
