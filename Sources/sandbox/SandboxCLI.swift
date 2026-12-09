import Foundation
import EnclaveCore

// sandbox — command-line front end for Enclave.
// Running `sandbox` with no subcommand behaves like the original zsh
// function: clone the default base, boot it, destroy it on shutdown.

let help = """
sandbox — disposable & persistent macOS VMs (Enclave CLI)
ALPHA: not fully tested or stable yet. Report issues at https://github.com/tmepy/enclave/issues

DISPOSABLE SANDBOX (deleted completely when it shuts down)
  sandbox [run] [options]
  sandbox mac [options]      macOS sandbox from the default macOS base
  sandbox linux [options]    Linux sandbox from the default Linux base
    -b, --base NAME          base image to clone (default: see `sandbox config`)
        --os mac|linux       use that OS's default base
    -r, --ro PATH            share a host folder READ-ONLY (repeatable)
                             (macOS: /Volumes/My Shared Files, Linux: /mnt/shared)
    -s, --send SRC[:DEST]    copy a file/folder in (default DEST ~/Desktop on macOS, ~ on Linux)
        --offline            no network at all
        --full-network       internet + your LAN + this Mac
                             (default: internet only, LAN and other VMs blocked)
    -n, --net MODE           internet | offline | full
        --clipboard          allow clipboard sharing (off by default)
        --audio              allow audio (off by default)
        --cpu N, --memory MB override resources for this run
        --headless           no window (use `sandbox ps` / `tart ip`)
        --shell              no window: open a shell in THIS terminal instead, and
                             destroy the sandbox when you exit the shell
                             (recommended for Linux server images)
  sandbox ps                       list running sandboxes and VMs
  sandbox shell [VM]               shell inside a running sandbox/VM, in this terminal
  sandbox terminal [VM]            same, in a new Terminal window
  sandbox send VM SRC [DEST]       copy into a running sandbox/VM
  sandbox stop VM                  stop (sandboxes are then destroyed)

BASE IMAGES (what sandboxes are cloned from)
  sandbox base [list]
  sandbox base add NAME [--default]               mark an existing VM as a base
  sandbox base create NAME --from IMAGE [--default]
                                                  IMAGE: ghcr.io/…:tag, a local VM, or ipsw:latest
  sandbox base default NAME                       (per OS when defaults are split)
  sandbox base edit NAME                          boot a copy, then apply or discard changes
  sandbox base apply|discard NAME
  sandbox base set NAME [--cpu N] [--memory MB] [--disk GB] [--display WxH]
  sandbox base rm NAME [--delete]

PERSISTENT VMS (kept between runs)
  sandbox vm [list]
  sandbox vm create NAME [--from BASE|IMAGE]
  sandbox vm adopt NAME
  sandbox vm start NAME [--headless] [--wait]
  sandbox vm stop NAME
  sandbox vm share NAME PATH [--rw]     grant folder access (next boot)
  sandbox vm unshare NAME PATH          revoke folder access (next boot)
  sandbox vm net NAME internet|offline|full
  sandbox vm clipboard NAME on|off
  sandbox vm info NAME | ip NAME | rm NAME

SETTINGS
  sandbox config                                 show settings
  sandbox config bases single|split              one default base, or separate macOS/Linux defaults
  sandbox config terminal mac|linux              what plain `sandbox` launches when split
  sandbox config network internet|offline|full   default sandbox network
  sandbox config notifications on|off            app notifications

IMAGES & STORAGE
  sandbox images [--refresh] [--all-tags]
                                   downloadable images with download sizes (live from the registry)
  sandbox pull IMAGE               download an image into tart's cache
  sandbox storage                  disk usage
  sandbox prune [--older-than DAYS | --budget GB] [--tmp] [-y]
                                   clear tart's download caches (VMs are untouched)
  sandbox reap                     delete leftover sandboxes from crashes
  sandbox doctor                   check installation
  sandbox app                      open the Enclave app

AI AGENTS
  sandbox mcp                      run the MCP server on stdio (agents launch this; see Enclave → AI Agents)
  sandbox mcp tools                print the MCP tool definitions
  sandbox agents                   which agent apps are installed / connected
  sandbox agents connect claude|codex|opencode|antigravity|all
  sandbox agents disconnect claude|codex|opencode|antigravity|all
"""

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("sandbox: \(msg)\n".utf8))
    exit(1)
}

func say(_ s: String) { print(s); fflush(stdout) }

func confirm(_ q: String) -> Bool {
    print("\(q) [y/N] ", terminator: ""); fflush(stdout)
    return (readLine() ?? "").lowercased().hasPrefix("y")
}

struct Args {
    var items: [String]
    init(_ a: [String]) { items = a }
    var isEmpty: Bool { items.isEmpty }
    mutating func next() -> String? { items.isEmpty ? nil : items.removeFirst() }
    mutating func flag(_ names: String...) -> Bool {
        if let i = items.firstIndex(where: { names.contains($0) }) { items.remove(at: i); return true }
        return false
    }
    mutating func value(_ names: String...) -> String? {
        for (i, a) in items.enumerated() {
            for n in names {
                if a == n, i + 1 < items.count { let v = items[i + 1]; items.removeSubrange(i...i + 1); return v }
                if a.hasPrefix(n + "=") { items.remove(at: i); return String(a.dropFirst(n.count + 1)) }
            }
        }
        return nil
    }
    mutating func values(_ names: String...) -> [String] {
        var out: [String] = []
        while true {
            var found: String?
            for n in names { if let v = value(n) { found = v; break } }
            guard let v = found else { return out }
            out.append(v)
        }
    }
}

let tart: Tart = {
    do { return try Tart.shared() } catch { fail("\(error)") }
}()

func table(_ rows: [[String]]) {
    guard let first = rows.first else { return }
    var widths = Array(repeating: 0, count: first.count)
    for r in rows { for (i, c) in r.enumerated() where i < widths.count { widths[i] = max(widths[i], c.count) } }
    for r in rows {
        say(r.enumerated().map { i, c in i == r.count - 1 ? c : c.padding(toLength: widths[i] + 2, withPad: " ", startingAt: 0) }.joined())
    }
}

func parseSend(_ s: String, defaultDest: String) -> SendItem {
    // SRC:DEST where DEST starts with ~ or /
    for marker in [":~", ":/"] {
        if let r = s.range(of: marker, options: .backwards) {
            return SendItem(source: String(s[..<r.lowerBound]), destination: String(s[s.index(after: r.lowerBound)...]))
        }
    }
    return SendItem(source: s, destination: defaultDest)
}

func absolute(_ p: String) -> String {
    let e = p.expandingTilde
    return e.hasPrefix("/") ? e : FileManager.default.currentDirectoryPath + "/" + e
}

// MARK: - run

func runSandbox(_ a: inout Args, os forcedOS: GuestOS? = nil) -> Never {
    let state = Store.read()
    let defaults = state.sandbox
    var os = forcedOS
    if let o = a.value("--os") {
        guard let g = GuestOS.parse(o) else { fail("--os must be mac or linux") }
        os = g
    }
    let explicitBase = a.value("-b", "--base")
    guard let base = explicitBase ?? state.defaultBase(for: os) else {
        if let os { fail("No \(os.title) base image yet. See `sandbox images` and `sandbox base create`.") }
        if state.baseMode == .perOS {
            fail("Plain `sandbox` is set to launch \(state.terminalOS.title), but there's no \(state.terminalOS.title) base image. Add one, or run `sandbox config terminal \(state.terminalOS == .macOS ? "linux" : "mac")`.")
        }
        fail("No base image yet. Run `sandbox base create <name> --from ghcr.io/cirruslabs/macos-tahoe-base:latest --default` or open Enclave.")
    }
    let guest = state.base(base)?.guest ?? tart.guestOS(base) ?? .macOS
    let defaultDest = defaults.sendDestination == "~/Desktop" ? guest.defaultDestination : defaults.sendDestination
    var req = SandboxRequest(base: base)
    req.readOnlyFolders = a.values("-r", "--ro").map(absolute)
    // Legacy --dir=name:path:ro flags from the zsh function. Read-only is enforced.
    for d in a.values("--dir") {
        var parts = d.split(separator: ":").map(String.init)
        if parts.last == "ro" { parts.removeLast() } else { say("note: --dir \(d) forced to read-only") }
        req.readOnlyFolders.append(absolute(parts.last ?? d))
    }
    req.send = a.values("-s", "--send").map { var i = parseSend($0, defaultDest: defaultDest); i.source = absolute(i.source); return i }
    req.network = defaults.network
    let offline = a.flag("--offline"), full = a.flag("--full-network", "--full")
    if offline && full { fail("--offline and --full-network can't be used together") }
    if offline { req.network = .offline }
    if full { req.network = .nat }
    if let n = a.value("-n", "--net") {
        guard let m = NetworkMode.parse(n) else { fail("--net must be internet, offline or full") }
        req.network = m
    }
    if a.flag("--net-softnet") { req.network = .softnet }
    req.clipboard = a.flag("--clipboard") || defaults.clipboard
    req.audio = a.flag("--audio") || defaults.audio
    let shellMode = a.flag("--shell", "--terminal")
    req.graphics = !a.flag("--headless", "--no-graphics") && !shellMode
    req.cpu = a.value("--cpu").flatMap(Int.init)
    req.memoryMB = a.value("--memory").flatMap(Int.init)
    if let i = a.items.firstIndex(of: "--") {
        req.extraRunArgs = Array(a.items[(i + 1)...])
        a.items.removeSubrange(i...)
    }
    if !a.isEmpty { fail("unknown arguments: \(a.items.joined(separator: " ")) (see sandbox help)") }
    ensureSoftnet(req.network)

    Cleanup.reap(tart: tart)
    let runner = SandboxRunner(request: req, tart: tart) { ev in
        switch ev {
        case .status(let s): say("• \(s)")
        case .started(let vm): say("Started disposable \(guest.title) sandbox: \(vm) [\(req.network.title)]  (shut it down to destroy it)")
        case .transferred(let s): say("✓ copied \(s)")
        case .warning(let s): say("! \(s)")
        case .destroyed(let vm): say("Sandbox \(vm) destroyed.")
        }
    }

    // Ctrl-C reaches tart directly (same process group) and it shuts down;
    // we must survive it to clean up. Hang-up / terminate → stop the VM.
    signal(SIGINT, SIG_IGN)
    var sources: [DispatchSourceSignal] = []
    for sig in [SIGHUP, SIGTERM, SIGQUIT] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
        src.setEventHandler { runner.stop() }
        src.resume()
        sources.append(src)
    }

    do { try runner.start() } catch { fail("\(error)") }
    if shellMode {
        say("• Waiting for the guest agent…")
        if Transfer.waitForAgent(runner.vmName, tart: tart, timeout: 300, alive: { runner.isRunning }) {
            say("Connected. Type `exit` to leave; the sandbox is destroyed when you do.\n")
            TerminalLauncher.attach(vm: runner.vmName, os: guest, tart: tart)
        } else {
            say("! The guest agent didn't respond; shutting the sandbox down.")
        }
        runner.stop()
    }
    let code = runner.waitAndDestroy()
    _ = sources
    exit(code == 0 ? 0 : 1)
}

/// "Internet only" and "Offline" need Softnet to be setuid root. Ask once,
/// then let macOS show its standard password dialog.
func ensureSoftnet(_ mode: NetworkMode) {
    guard mode.needsSoftnet, !Softnet.isReady, Softnet.locate() != nil else { return }
    guard isatty(STDIN_FILENO) == 1 else { return }   // non-interactive: preflight explains what to do
    say("\(mode.title) needs Softnet network isolation, which isn't enabled yet.")
    say("Enabling it makes softnet setuid root (the same thing tart does on first use). macOS will ask for your password.")
    if confirm("Enable Softnet now?") {
        do { try Softnet.enable(); say("Softnet enabled.") } catch { fail("\(error)") }
    } else {
        fail("Not enabled. Use --full-network to launch without isolation, or enable it later in Enclave.")
    }
}

// MARK: - commands

func ps() {
    let state = Store.read()
    let vms = (try? tart.localVMs()) ?? []
    var rows = [["NAME", "ROLE", "STATE", "DETAIL"]]
    for vm in vms where vm.running || state.sessions.contains(where: { $0.vmName == vm.name }) {
        var detail = ""
        if let s = state.sessions.first(where: { $0.vmName == vm.name }) {
            detail = "from \(s.base), started \(RelativeDateTimeFormatter().localizedString(for: s.started, relativeTo: Date()))"
        }
        rows.append([vm.name, Manager.role(of: vm, state: state), vm.state, detail])
    }
    if rows.count == 1 { say("Nothing running.") } else { table(rows) }
}

func baseCmd(_ a: inout Args) {
    let sub = a.next() ?? "list"
    switch sub {
    case "list", "ls":
        let s = Store.read()
        let vms = Dictionary(((try? tart.localVMs()) ?? []).map { ($0.name, $0) }, uniquingKeysWith: { x, _ in x })
        if s.bases.isEmpty { say("No base images. Try: sandbox base add <existing-vm> --default"); return }
        var rows = [["", "NAME", "OS", "STATE", "SIZE", "ORIGIN"]]
        for b in s.bases.sorted(by: { ($0.guest.rawValue, $0.name) < ($1.guest.rawValue, $1.name) }) {
            let vm = vms[b.name]
            rows.append([s.isDefault(b.name) ? "*" : "", b.name, b.guest.title, vm?.state ?? "missing",
                         vm.map { String(format: "%.0f GB", $0.sizeGB) } ?? "-", b.origin])
        }
        table(rows)
        if s.baseMode == .perOS {
            say("\nDefaults are split by OS. Plain `sandbox` launches: \(s.terminalOS.title) (\(s.defaultBase(for: nil) ?? "none"))")
        }
        for e in Manager.pendingEdits(tart: tart) { say("pending edit: \(e.vmName) → run `sandbox base apply \(e.base)` or `discard`") }
    case "add":
        guard let n = a.next() else { fail("usage: sandbox base add NAME [--default]") }
        do { try Manager.adoptBase(n, tart: tart, makeDefault: a.flag("--default")); say("\(n) is now a base image.") } catch { fail("\(error)") }
    case "create":
        guard let n = a.next(), let from = a.value("--from") else { fail("usage: sandbox base create NAME --from IMAGE [--default]") }
        let def = a.flag("--default")
        do {
            var last = -1
            try Manager.createBase(name: n, from: from, tart: tart, makeDefault: def) { p, line in
                if let p { let pct = Int(p * 100); if pct != last { last = pct; print("\r\(pct)% ", terminator: ""); fflush(stdout) } }
                else { say(line) }
            }
            say("\nBase image \(n) ready.")
        } catch { fail("\(error)") }
    case "default":
        guard let n = a.next() else { fail("usage: sandbox base default NAME") }
        do {
            try Manager.setDefaultBase(n)
            let st = Store.read()
            say(st.baseMode == .perOS ? "Default \(st.base(n)?.guest.title ?? "") base: \(n)" : "Default base: \(n)")
        } catch { fail("\(error)") }
    case "edit":
        guard let n = a.next() ?? Manager.defaultBase() else { fail("usage: sandbox base edit NAME") }
        guard Store.read().base(n) != nil else { fail("'\(n)' is not a base image") }
        do {
            say("Booting a copy of \(n) (\(Manager.editName(for: n))). Make your changes, then shut it down.")
            let p = try Manager.beginEdit(base: n, tart: tart)
            p.waitUntilExit()
            if confirm("Apply changes to \(n)? (No keeps the edit pending)") {
                try Manager.applyEdit(base: n, tart: tart); say("Applied. Future sandboxes use the updated \(n).")
            } else if confirm("Discard the edit?") {
                try Manager.discardEdit(base: n, tart: tart); say("Discarded.")
            } else { say("Edit kept. Resume with `sandbox base edit \(n)` or `sandbox base apply \(n)`.") }
        } catch { fail("\(error)") }
    case "apply":
        guard let n = a.next() else { fail("usage: sandbox base apply NAME") }
        do { try Manager.applyEdit(base: n, tart: tart); say("Applied.") } catch { fail("\(error)") }
    case "discard":
        guard let n = a.next() else { fail("usage: sandbox base discard NAME") }
        do { try Manager.discardEdit(base: n, tart: tart); say("Discarded.") } catch { fail("\(error)") }
    case "set":
        guard let n = a.next() else { fail("usage: sandbox base set NAME [--cpu N] [--memory MB] [--disk GB] [--display WxH]") }
        let s = Tart.Settings(cpu: a.value("--cpu").flatMap(Int.init), memoryMB: a.value("--memory").flatMap(Int.init),
                              diskGB: a.value("--disk").flatMap(Int.init), display: a.value("--display"))
        do { try tart.set(n, s); say("Updated \(n).") } catch { fail("\(error)") }
    case "rm", "remove":
        guard let n = a.next() else { fail("usage: sandbox base rm NAME [--delete]") }
        let del = a.flag("--delete")
        if del && !a.flag("-y") && !confirm("Permanently delete VM \(n)?") { return }
        do { try Manager.removeBase(n, deleteVM: del, tart: tart); say(del ? "Deleted \(n)." : "\(n) is no longer a base image (VM kept).") } catch { fail("\(error)") }
    default: fail("unknown base command '\(sub)'")
    }
}

func vmCmd(_ a: inout Args) {
    let sub = a.next() ?? "list"
    func name() -> String { a.next() ?? { fail("missing VM name") }() }
    do {
        switch sub {
        case "list", "ls":
            let s = Store.read()
            let vms = Dictionary(((try? tart.localVMs()) ?? []).map { ($0.name, $0) }, uniquingKeysWith: { x, _ in x })
            if s.persistent.isEmpty { say("No persistent VMs. Try: sandbox vm create dev --from \(s.defaultBase ?? "<base>")"); return }
            var rows = [["NAME", "OS", "STATE", "NETWORK", "SHARED FOLDERS"]]
            for v in s.persistent {
                let shares = v.shares.filter(\.enabled).map { "\($0.path)\($0.readOnly ? " (ro)" : " (rw)")" }.joined(separator: ", ")
                rows.append([v.name, v.guest.title, vms[v.name]?.state ?? "missing", v.network.cliName, shares.isEmpty ? "-" : shares])
            }
            table(rows)
        case "create":
            let n = name()
            guard let from = a.value("--from") ?? Manager.defaultBase() else { fail("--from is required") }
            try Manager.createVM(name: n, from: from, tart: tart) { p, line in if p == nil { say(line) } }
            say("Created persistent VM \(n). Start it with `sandbox vm start \(n)`.")
        case "adopt":
            let n = name(); try Manager.adoptVM(n, tart: tart); say("Enclave now manages \(n).")
        case "start", "run":
            let n = name()
            let headless = a.flag("--headless"); let wait = a.flag("--wait") || sub == "run"
            if let v = Store.read().vm(n) { ensureSoftnet(v.network) }
            let p = try Manager.startVM(n, tart: tart, graphics: !headless)
            say("Started \(n).")
            if let v = Store.read().vm(n), (v.guest == .linux && v.shares.contains(where: \.enabled)) || v.network == .softnet {
                say("Waiting for the guest agent (DNS / shared folders)…")
                do { try Manager.mountSharesAfterBoot(n, tart: tart, process: p); say("Ready.") } catch { say("! \(error)") }
            }
            if wait { signal(SIGINT, SIG_IGN); p.waitUntilExit(); say("\(n) stopped.") }
        case "stop":
            let n = name(); tart.stop(n); say("Stopped \(n).")
        case "share":
            let n = name(); guard let path = a.next() else { fail("usage: sandbox vm share NAME PATH [--rw]") }
            let rw = a.flag("--rw"); let p = absolute(path)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else { fail("not a folder: \(p)") }
            try Manager.updateVM(n) { vm in
                vm.shares.removeAll { $0.path == p }
                vm.shares.append(FolderShare(path: p, readOnly: !rw))
            }
            say("\(n) can \(rw ? "read and write" : "read") \(p)" + (tart.isRunning(n) ? " after its next restart." : "."))
        case "unshare":
            let n = name(); guard let path = a.next() else { fail("usage: sandbox vm unshare NAME PATH") }
            let p = absolute(path)
            try Manager.updateVM(n) { $0.shares.removeAll { $0.path == p } }
            say("Removed \(p) from \(n)" + (tart.isRunning(n) ? " (takes effect after restart; stop it now to revoke immediately)." : "."))
        case "net":
            let n = name(); guard let m = a.next().flatMap(NetworkMode.parse) else { fail("usage: sandbox vm net NAME internet|offline|full") }
            try Manager.updateVM(n) { $0.network = m }; say("\(n) network: \(m.title)")
        case "clipboard":
            let n = name(); let on = a.next() == "on"
            try Manager.updateVM(n) { $0.clipboard = on }; say("\(n) clipboard: \(on ? "on" : "off")")
        case "info":
            let n = name()
            let cfg = try tart.get(n)
            say("\(n): \(cfg.os), \(cfg.cpu) CPU, \(cfg.memoryMB) MB, \(cfg.diskGB) GB disk, \(cfg.state)")
            if let v = Store.read().vm(n) {
                say("network: \(v.network.title), clipboard: \(v.clipboard ? "on" : "off")")
                for s in v.shares { say("  \(s.enabled ? "✓" : "–") \(s.path) \(s.readOnly ? "(read-only)" : "(read-write)")") }
            }
        case "ip":
            let n = name(); say(tart.ip(n, wait: 30) ?? "no IP yet")
        case "rm", "delete":
            let n = name()
            if !a.flag("-y") && !confirm("Permanently delete VM \(n) and everything in it?") { return }
            try Manager.deleteVM(n, tart: tart); say("Deleted \(n).")
        default: fail("unknown vm command '\(sub)'")
        }
    } catch { fail("\(error)") }
}

func images(_ a: inout Args) async {
    let c = await CatalogService.load(forceRefresh: a.flag("--refresh"))
    let allTags = a.flag("--all-tags")
    let local = Set(((try? tart.list()) ?? []).filter { !$0.isLocal }.map(\.name))
    let sizes = await withTaskGroup(of: (String, ImageSize?).self) { g in
        for r in c.repos { g.addTask { (r.repo, try? await CatalogService.size(repo: r.repo, tag: "latest")) } }
        var out: [String: ImageSize] = [:]
        for await (k, v) in g { if let v { out[k] = v } }
        return out
    }
    say("Updated \(RelativeDateTimeFormatter().localizedString(for: c.fetched, relativeTo: Date())). Login for Cirrus Labs images: admin / admin")
    say("Sizes are for the latest tag: what gets downloaded, and the VM disk once unpacked.\n")
    var rows = [["IMAGE", "FLAVOR", "DOWNLOAD", "DISK", "REFERENCE", "TAGS"]]
    for r in c.repos {
        let tags = (allTags ? r.tags : Array(r.tags.prefix(5))).map { local.contains(r.ref($0)) ? "\($0)✓" : $0 }.joined(separator: " ")
        let sz = sizes[r.repo]
        rows.append([r.title, r.flavor, sz.map { Storage.format($0.downloadBytes) } ?? "?",
                     sz?.diskBytes.map(Storage.format) ?? "-", "ghcr.io/\(r.repo)", tags])
    }
    table(rows)
    if !c.ipsws.isEmpty {
        say("\nApple restore images (vanilla macOS install; use ipsw:<url> or ipsw:latest):")
        for i in c.ipsws.prefix(5) { say("  macOS \(i.version) (\(i.build))  \(Storage.format(i.sizeBytes)) download  \(i.released)") }
    }
    for e in c.errors { say("! \(e)") }
}

func config(_ a: inout Args) {
    let key = a.next()
    let val = a.next()
    switch key {
    case nil:
        let s = Store.read()
        say("bases:          \(s.baseMode == .single ? "single (one default for everything)" : "split (separate macOS and Linux defaults)")")
        if s.baseMode == .single {
            say("default base:   \(s.defaultBase(for: nil) ?? "none")")
        } else {
            say("macOS default:  \(s.defaultBase(for: .macOS) ?? "none")")
            say("Linux default:  \(s.defaultBase(for: .linux) ?? "none")")
            say("terminal:       plain `sandbox` launches \(s.terminalOS.title)")
        }
        say("network:        \(s.sandbox.network.cliName) (\(s.sandbox.network.title))")
        say("notifications:  \(s.notifications ? "on" : "off")")
    case "bases", "mode":
        guard let v = val, ["single", "split", "perOS"].contains(v) else { fail("usage: sandbox config bases single|split") }
        Store.mutate { s in
            s.baseMode = v == "single" ? .single : .perOS
            for os in GuestOS.allCases {   // seed per-OS slots so split mode works right away
                if os == .macOS, s.defaultMacBase == nil { s.defaultMacBase = s.defaultBase(for: .macOS) }
                if os == .linux, s.defaultLinuxBase == nil { s.defaultLinuxBase = s.defaultBase(for: .linux) }
            }
        }
        say("Base defaults: \(v)")
    case "terminal", "terminal-os":
        guard let o = val.flatMap(GuestOS.parse) else { fail("usage: sandbox config terminal mac|linux") }
        Store.mutate { $0.terminalOS = o }
        let s = Store.read()
        say("Plain `sandbox` launches \(o.title)" + (s.baseMode == .single ? " (takes effect with `sandbox config bases split`)" : ""))
    case "network", "net":
        guard let m = val.flatMap(NetworkMode.parse) else { fail("usage: sandbox config network internet|offline|full") }
        Store.mutate { $0.sandbox.network = m }
        say("Default sandbox network: \(m.title)")
    case "notifications":
        guard let v = val, ["on", "off"].contains(v) else { fail("usage: sandbox config notifications on|off") }
        Store.mutate { $0.notifications = v == "on" }
        say("Notifications \(v)")
    default: fail("unknown setting '\(key!)'. See `sandbox help`.")
    }
}

func storage() {
    let r = Storage.report()
    let s = Store.read()
    table([["WHAT", "SIZE"],
           ["VMs (~/.tart/vms)", Storage.format(r.vmsBytes)],
           ["Download cache (OCI)", Storage.format(r.ociCacheBytes)],
           ["Apple IPSW cache", Storage.format(r.ipswCacheBytes)],
           ["Temporary (~/.tart/tmp)", Storage.format(r.tmpBytes)],
           ["Enclave staging", Storage.format(r.stagingBytes)],
           ["Free on disk", Storage.format(r.freeBytes)]])
    say("")
    let vms = (try? tart.localVMs()) ?? []
    var rows = [["VM", "ROLE", "ON DISK"]]
    for vm in vms { rows.append([vm.name, Manager.role(of: vm, state: s), Storage.format(r.perVM[vm.name] ?? 0)]) }
    table(rows)
    say("\nNote: clones share blocks with their source (APFS copy-on-write), so per-VM sizes can overlap.")
}

func prune(_ a: inout Args) {
    let mode: Tart.PruneMode
    if let d = a.value("--older-than").flatMap(Int.init) { mode = .olderThan(days: d) }
    else if let g = a.value("--budget").flatMap(Int.init) { mode = .budget(gb: g) }
    else { mode = .all }
    let tmp = a.flag("--tmp"); let yes = a.flag("-y", "--yes")
    let before = Storage.report(perVM: false)
    if case .all = mode, !yes, !confirm("Delete all downloaded images in tart's cache (\(Storage.format(before.ociCacheBytes + before.ipswCacheBytes)))? Local VMs are not affected.") { return }
    do { try tart.pruneCaches(mode) } catch { fail("\(error)") }
    if tmp { say("Removed \(Cleanup.clearTartTmp()) stale temp entries.") }
    let reaped = Cleanup.reap(tart: tart)
    if !reaped.isEmpty { say("Removed leftover sandboxes: \(reaped.joined(separator: ", "))") }
    let after = Storage.report(perVM: false)
    say("Freed \(Storage.format(max(0, before.total - after.total))).")
}

func doctor() {
    say("tart:      \(tart.path) (\(tart.version() ?? "?"))")
    say("softnet:   \(Softnet.locate() ?? "not installed") \(Softnet.isReady ? "(ready)" : "(needs one-time setup)")")
    if Installer.brewPath != nil {
        let u = Installer.untrustedFormulae()
        say("homebrew:  " + (u.isEmpty ? "openai/tools formulae trusted" : "untrusted: \(u.joined(separator: ", ")). Fix: \(Installer.trustCommand)"))
    }
    say("state:     \(Paths.stateFile.path)")
    say("tart home: \(Tart.home.path)")
    let s = Store.read()
    say("bases:     \(s.bases.map { "\($0.name) (\($0.guest.title))" + (s.isDefault($0.name) ? "*" : "") }.joined(separator: ", "))")
    for b in s.bases where !tart.exists(b.name) { say("! base \(b.name) is missing from tart") }
    for v in s.persistent where !tart.exists(v.name) { say("! VM \(v.name) is missing from tart") }
}

// MARK: - agents

/// Stable path to this CLI for agent configs: prefer the installed app's copy.
func serverCommand() -> String {
    for p in ["\(NSHomeDirectory())/Applications/Enclave.app/Contents/Helpers/sandbox", "/Applications/Enclave.app/Contents/Helpers/sandbox"]
    where FileManager.default.isExecutableFile(atPath: p) { return p }
    let me = URL(fileURLWithPath: CommandLine.arguments[0], relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
    return me.standardizedFileURL.resolvingSymlinksInPath().path
}

func harnesses(_ s: String?) -> [Harness] {
    switch s?.lowercased() {
    case "all": return Harness.allCases.filter { AgentIntegrations.isInstalled($0) }
    case "claude", "claude-code", "claudecode": return [.claudeCode]
    case "codex": return [.codex]
    case "opencode": return [.opencode]
    case "antigravity", "agy": return [.antigravity]
    default: fail("name one of: claude, codex, opencode, antigravity, all")
    }
}

func agentsCmd(_ a: inout Args) {
    let sub = a.next() ?? "list"
    let cmd = serverCommand()
    switch sub {
    case "list", "ls", "status":
        var rows = [["AGENT", "INSTALLED", "CONNECTED", "CONFIG"]]
        for h in Harness.allCases {
            rows.append([h.title, AgentIntegrations.isInstalled(h) ? "yes" : "no", AgentIntegrations.isConnected(h) ? "yes" : "no",
                         h.configURL.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")])
        }
        table(rows)
        say("\nServer command: \(cmd) mcp")
    case "connect", "add", "install":
        for h in harnesses(a.next()) {
            do { let log = try AgentIntegrations.connect(h, command: cmd); say("✓ \(h.title) connected. \(h.timeoutNote)" + (log.isEmpty ? "" : "\n  \(log)")) }
            catch { say("✗ \(h.title): \(error)") }
        }
    case "disconnect", "remove", "uninstall":
        for h in harnesses(a.next()) {
            do { try AgentIntegrations.disconnect(h); say("✓ \(h.title) disconnected.") } catch { say("✗ \(h.title): \(error)") }
        }
    default: fail("usage: sandbox agents [list|connect NAME|disconnect NAME]")
    }
}

// MARK: - main

@main
struct SandboxCLI {
    static func main() async {
        Paths.ensure()
        var a = Args(Array(CommandLine.arguments.dropFirst()))
        Store.migrateLegacy(tart: tart)
        let first = a.items.first
        switch first {
        case nil: runSandbox(&a)
        case let f? where f.hasPrefix("-") && f != "-h" && f != "--help": runSandbox(&a)
        default: break
        }
        let cmd = a.next()!
        switch cmd {
        case "run": runSandbox(&a)
        case "mac", "macos": runSandbox(&a, os: .macOS)
        case "linux": runSandbox(&a, os: .linux)
        case "config", "settings": config(&a)
        case "ps", "list", "ls": ps()
        case "send":
            guard let vm = a.next(), let src = a.next() else { fail("usage: sandbox send VM SRC [DEST]") }
            let item = SendItem(source: absolute(src), destination: a.next() ?? (tart.guestOS(vm) ?? .macOS).defaultDestination)
            do {
                let mac = (try? tart.get(vm))?.isMacOS ?? true
                try Transfer.send(item, to: vm, tart: tart, guestIsMac: mac)
                say("Copied \(src) → \(vm):\(item.destination)")
            } catch { fail("\(error)") }
        case "stop":
            guard let vm = a.next() else { fail("usage: sandbox stop VM") }
            tart.stop(vm); say("Stopped \(vm).")
            let s = Store.read().sessions.first { $0.vmName == vm }
            if let s, s.kind == .sandbox, kill(s.ownerPID, 0) != 0 {
                Cleanup.destroyVM(vm, tart: tart, staging: s.staging); say("Destroyed \(vm).")
            }
        case "shell", "sh", "attach", "terminal":
            let st = Store.read()
            let running = ((try? tart.localVMs()) ?? []).filter(\.running).map(\.name)
            let newest = st.sessions.filter { $0.kind == .sandbox && running.contains($0.vmName) }
                .sorted { $0.started > $1.started }.first?.vmName
            guard let vm = a.next() ?? newest ?? (running.count == 1 ? running.first : nil) else {
                fail(running.isEmpty ? "Nothing is running." : "Several VMs are running; name one: \(running.joined(separator: ", "))")
            }
            guard running.contains(vm) else { fail("\(vm) isn't running.") }
            if cmd == "terminal" {
                do { try TerminalLauncher.open(vm: vm, os: tart.guestOS(vm) ?? .macOS, tart: tart); say("Opened a Terminal window for \(vm).") }
                catch { fail("\(error)") }
                exit(0)
            }
            if !Transfer.waitForAgent(vm, tart: tart, timeout: 120) { fail("\(vm) has no guest agent; try: ssh admin@$(tart ip \(vm))") }
            exit(TerminalLauncher.attach(vm: vm, os: tart.guestOS(vm) ?? .macOS, tart: tart))
        case "base": baseCmd(&a)
        case "vm", "vms": vmCmd(&a)
        case "images", "catalog": await images(&a)
        case "pull":
            guard let ref = a.next() else { fail("usage: sandbox pull IMAGE") }
            do {
                var last = -1
                try tart.pull(ref) { p, line in
                    if let p { let pct = Int(p * 100); if pct != last { last = pct; print("\r\(pct)% ", terminator: ""); fflush(stdout) } } else { say(line) }
                }
                say("\nPulled \(ref)")
            } catch { fail("\(error)") }
        case "storage", "df": storage()
        case "prune": prune(&a)
        case "reap":
            let r = Cleanup.reap(tart: tart)
            say(r.isEmpty ? "Nothing to clean up." : "Removed: \(r.joined(separator: ", "))")
        case "mcp":
            if a.next() == "tools" {   // used by the Enclave app to list the tools
                let d = try! JSONSerialization.data(withJSONObject: Tools.definitions, options: [.prettyPrinted, .sortedKeys])
                FileHandle.standardOutput.write(d); exit(0)
            }
            MCPServer(tart: tart).serve()
        case "agents", "agent": agentsCmd(&a)
        case "doctor": doctor()
        case "app":
            _ = try? Shell.run("/usr/bin/open", ["-b", "dev.enclave.Enclave"])
        case "help", "-h", "--help": say(help)
        default: fail("unknown command '\(cmd)'. See `sandbox help`.")
        }
    }
}
