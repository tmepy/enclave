import Foundation

/// A host file or folder to copy into a VM.
public struct SendItem: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var source: String
    public var destination: String   // directory inside the guest; "~" = guest home
    public init(source: String, destination: String = "~/Desktop") {
        self.source = source; self.destination = destination
    }
}

public struct SandboxRequest: Sendable {
    public var base: String
    public var readOnlyFolders: [String] = []
    public var send: [SendItem] = []
    public var network: NetworkMode = .nat
    public var clipboard = false
    public var audio = false
    public var graphics = true
    /// UI hint: open a shell in the Mac's terminal once it boots.
    public var openTerminal = false
    /// Stop automatically after this many minutes (agents use this).
    public var ttlMinutes: Int?
    public var label: String?
    public var cpu: Int?
    public var memoryMB: Int?
    public var extraRunArgs: [String] = []
    public init(base: String) { self.base = base }
}

public enum Softnet {
    public static func locate() -> String? {
        var c = ["/opt/homebrew/bin/softnet", "/usr/local/bin/softnet",
                 Paths.toolsDir.appendingPathComponent("softnet").path]
        if let t = Tart.locate() {
            c.append(URL(fileURLWithPath: t).resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("softnet").path)
        }
        if let w = Shell.which("softnet") { c.append(w) }
        return c.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Softnet must be setuid root to run without an interactive sudo prompt.
    public static var isReady: Bool {
        guard let p = locate() else { return false }
        let real = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
        var st = stat()
        guard stat(real, &st) == 0 else { return false }
        return st.st_uid == 0 && (st.st_mode & S_ISUID) != 0
    }

    /// Without setuid, tart asks for sudo on the terminal, which only works
    /// when there is one (not from the app, not detached).
    public static func check(_ network: NetworkMode, interactive: Bool = isatty(STDIN_FILENO) == 1) throws {
        guard network.needsSoftnet else { return }
        if locate() == nil { throw EnclaveError("'\(network.title)' needs softnet: brew install openai/tools/softnet") }
        if !isReady && !interactive {
            throw EnclaveError("'\(network.title)' needs Softnet to be enabled once (admin password). Use Enable Softnet in Enclave, or run a sandbox with -n softnet from a terminal.")
        }
    }

    /// Asks for an administrator password and marks softnet setuid root —
    /// the same thing tart does interactively in a terminal.
    public static func enable() throws {
        guard let p = locate() else { throw EnclaveError("softnet is not installed (brew install openai/tools/softnet).") }
        let real = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
        try Shell.runAsAdmin("chown root:wheel \(Shell.quote(real)) && chmod u+s \(Shell.quote(real))")
    }
}

/// Copies host files into a running VM through the Tart Guest Agent
/// (`tart exec -i … tar -x`). Data only flows host → guest.
public enum Transfer {
    /// $1 = destination dir, $2 = top-level name being extracted.
    /// If the agent runs as root (Linux images), "~" means the first normal
    /// user's home (uid 1000, "admin" on Cirrus images) and files are
    /// chowned to that user.
    static let guestScript = """
    d="$1"; n="$2"; u=""
    [ -n "$HOME" ] || HOME="$(cd ~ 2>/dev/null && pwd)"
    h="$HOME"
    if [ "$(id -u)" = 0 ] && command -v getent >/dev/null 2>&1; then
      e="$(getent passwd 1000)"
      if [ -n "$e" ]; then h="$(echo "$e" | cut -d: -f6)"; u="$(echo "$e" | cut -d: -f1)"; fi
    fi
    case "$d" in "~") d="$h" ;; "~/"*) d="$h/${d#\\~/}" ;; esac
    mkdir -p "$d" && tar -xf - -C "$d" || exit 1
    if [ -n "$u" ]; then chown -R "$u" "$d/$n"; case "$1" in "~"*) chown "$u" "$d" ;; esac; fi
    """

    /// Mount all `--dir` shares inside a Linux guest at /mnt/shared.
    static let linuxMountScript = """
    mkdir -p /mnt/shared && (mountpoint -q /mnt/shared || mount -t virtiofs com.apple.virtio-fs.automount /mnt/shared)
    """

    public static func mountLinuxShares(_ vm: String, tart: Tart) throws {
        var r = try tart.exec(vm, ["/bin/sh", "-c", linuxMountScript])
        if !r.ok { r = try tart.exec(vm, ["sudo", "-n", "/bin/sh", "-c", linuxMountScript]) }
        if !r.ok { throw EnclaveError("Could not mount shared folders in the Linux guest: \(r.combinedError)") }
    }

    /// Public resolvers for Internet-only guests: the softnet gateway (this
    /// Mac) is blocked and serves no DNS anyway. The original settings are
    /// kept so `restoreDNS` can undo this before a base image is saved.
    static let publicDNS = ["1.1.1.1", "9.9.9.9"]
    static let linuxDNSScript = """
    f=/etc/resolv.conf; b=/etc/resolv.conf.enclave-orig
    if [ ! -e "$b" ] && [ ! -L "$b" ]; then mv "$f" "$b" 2>/dev/null || true; else rm -f "$f"; fi
    printf '# Written by Enclave (Internet-only network)\\n' > "$f"
    for s in \(publicDNS.joined(separator: " ")); do echo "nameserver $s" >> "$f"; done
    """
    static let linuxRestoreDNSScript = """
    b=/etc/resolv.conf.enclave-orig
    if [ -e "$b" ] || [ -L "$b" ]; then rm -f /etc/resolv.conf && mv "$b" /etc/resolv.conf; fi
    """
    static func macDNSScript(_ servers: String) -> String { """
    networksetup -listallnetworkservices | tail -n +2 | sed 's/^\\*//' | while IFS= read -r s; do
      networksetup -setdnsservers "$s" \(servers) || exit 1
    done
    """ }

    /// Run a root script in the guest: directly if the agent is root, else via sudo -n.
    static func execRoot(_ vm: String, tart: Tart, _ script: String) throws -> ShellResult {
        let r = try tart.exec(vm, ["/bin/sh", "-c", "[ \"$(id -u)\" = 0 ] || exit 77; " + script])
        return r.status == 77 ? try tart.exec(vm, ["sudo", "-n", "/bin/sh", "-c", script]) : r
    }

    public static func usePublicDNS(_ vm: String, tart: Tart, guestIsMac: Bool) throws {
        let r = try execRoot(vm, tart: tart, guestIsMac ? macDNSScript(publicDNS.joined(separator: " ")) : linuxDNSScript)
        if !r.ok { throw EnclaveError("Could not set public DNS in \(vm) (internet works by IP only): \(r.combinedError)") }
    }

    public static func restoreDNS(_ vm: String, tart: Tart, guestIsMac: Bool) throws {
        let r = try execRoot(vm, tart: tart, guestIsMac ? macDNSScript("Empty") : linuxRestoreDNSScript)
        if !r.ok { throw EnclaveError("Could not restore DNS settings in \(vm): \(r.combinedError)") }
    }

    public static func send(_ item: SendItem, to vm: String, tart: Tart, guestIsMac: Bool = true, exclude: [String] = []) throws {
        let src = URL(fileURLWithPath: item.source.expandingTilde).standardizedFileURL
        guard FileManager.default.fileExists(atPath: src.path) else { throw EnclaveError("No such file: \(src.path)") }

        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = (guestIsMac ? [] : ["--no-mac-metadata", "--no-xattrs"])
            + exclude.flatMap { ["--exclude", $0] }
            + ["-cf", "-", "-C", src.deletingLastPathComponent().path, src.lastPathComponent]
        var env = Shell.environment
        if !guestIsMac { env["COPYFILE_DISABLE"] = "1" }   // no AppleDouble files on Linux
        tar.environment = env
        let pipe = Pipe()
        tar.standardOutput = pipe
        tar.standardError = FileHandle.nullDevice

        let ex = Process()
        ex.executableURL = URL(fileURLWithPath: tart.path)
        ex.arguments = ["exec", "-i", vm, "/bin/sh", "-c", guestScript, "sh", item.destination, src.lastPathComponent]
        ex.environment = Shell.environment
        ex.standardInput = pipe
        let err = Pipe()
        ex.standardError = err
        ex.standardOutput = FileHandle.nullDevice

        try ex.run()
        try tar.run()
        tar.waitUntilExit()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        ex.waitUntilExit()
        if tar.terminationStatus != 0 { throw EnclaveError("Packing \(src.lastPathComponent) failed") }
        if ex.terminationStatus != 0 {
            let msg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw EnclaveError("Copy into VM failed: \(msg.isEmpty ? "exit \(ex.terminationStatus)" : msg)")
        }
    }

    /// Poll until the guest agent answers, the VM process dies, or timeout.
    public static func waitForAgent(_ vm: String, tart: Tart, timeout: TimeInterval = 300,
                                    alive: () -> Bool = { true }) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !alive() { return false }
            if tart.agentReady(vm) { return true }
            Thread.sleep(forTimeInterval: 2)
        }
        return false
    }
}

/// Lifecycle of one disposable sandbox:
///   register → clone (APFS copy-on-write) → harden → run → copy files in →
///   wait → stop → delete VM + staging → verify gone → unregister.
public final class SandboxRunner: @unchecked Sendable {
    public enum Event: Sendable {
        case status(String)
        case started(vm: String)
        case transferred(String)
        case warning(String)
        case destroyed(vm: String)
    }

    public let request: SandboxRequest
    public let tart: Tart
    public private(set) var vmName = ""
    public private(set) var process: Process?
    public private(set) var guest: GuestOS = .macOS
    private var stagingDir: URL?
    private var destroyed = false
    private let lock = NSLock()
    private let bootWork = DispatchGroup()
    public private(set) var warnings: [String] = []
    private let eventSink: (Event) -> Void

    public init(request: SandboxRequest, tart: Tart, onEvent: @escaping (Event) -> Void = { _ in }) {
        self.request = request; self.tart = tart; self.eventSink = onEvent
    }

    private func onEvent(_ e: Event) {
        if case .warning(let w) = e { lock.lock(); warnings.append(w); lock.unlock() }
        eventSink(e)
    }

    public var isRunning: Bool { process?.isRunning ?? false }

    /// Checks that would otherwise make tart fail in confusing ways.
    public static func preflight(base: String, tart: Tart, network: NetworkMode) throws {
        let vms = try tart.localVMs()
        guard let b = vms.first(where: { $0.name == base }) else {
            throw EnclaveError("Base image '\(base)' does not exist. Create one in Enclave or with `sandbox base create`.")
        }
        if b.running { throw EnclaveError("Base image '\(base)' is running. Stop it before cloning sandboxes from it.") }
        if (try? tart.get(base))?.isMacOS ?? true {
            let runningMac = vms.filter { $0.running }.filter { (try? tart.get($0.name))?.isMacOS ?? true }
            if runningMac.count >= 2 {
                throw EnclaveError("macOS allows at most 2 macOS VMs at once, and \(runningMac.count) are running (\(runningMac.map(\.name).joined(separator: ", "))).")
            }
        }
        try Softnet.check(network)
    }

    static func freshName(tart: Tart) -> String {
        let existing = Set(((try? tart.localVMs()) ?? []).map(\.name))
        let base = "sandbox-\(Int(Date().timeIntervalSince1970))"
        var n = base; var i = 2
        while existing.contains(n) { n = "\(base)-\(i)"; i += 1 }
        return n
    }

    /// Clone and boot. Returns once `tart run` is spawned; file copies happen
    /// in the background.
    public func start() throws {
        try Self.preflight(base: request.base, tart: tart, network: request.network)
        for f in request.readOnlyFolders {
            var d: ObjCBool = false
            guard FileManager.default.fileExists(atPath: f.expandingTilde, isDirectory: &d), d.boolValue else {
                throw EnclaveError("Not a folder: \(f)")
            }
        }
        for s in request.send where !FileManager.default.fileExists(atPath: s.source.expandingTilde) {
            throw EnclaveError("No such file: \(s.source)")
        }

        guest = tart.guestOS(request.base) ?? .macOS
        vmName = Self.freshName(tart: tart)
        let staging = request.send.isEmpty ? nil : Paths.staging.appendingPathComponent(vmName)
        stagingDir = staging
        // Register *before* cloning so a crash at any point is reaped later.
        let expires = request.ttlMinutes.map { Date().addingTimeInterval(TimeInterval($0 * 60)) }
        Store.mutate { $0.sessions.append(LiveSession(vmName: vmName, kind: .sandbox, base: request.base,
                                                      ownerPID: getpid(), staging: staging?.path,
                                                      expires: expires, label: request.label,
                                                      network: request.network)) }
        do {
            onEvent(.status("Cloning \(request.base) → \(vmName)"))
            try tart.clone(request.base, vmName)
            try tart.set(vmName, .init(cpu: request.cpu, memoryMB: request.memoryMB, randomMAC: true))

            var args: [String] = []
            if !request.clipboard { args.append("--no-clipboard") }
            if !request.audio { args.append("--no-audio") }
            // Note: tart's --no-usb-accessories removes the *virtual* USB keyboard
            // and mouse (it never passes through physical USB devices). Linux
            // guests have no other input device, so it must not be used for them;
            // macOS guests keep Apple's built-in keyboard and trackpad either way,
            // so there's nothing to gain there either. Leave it off.
            if !request.graphics { args.append("--no-graphics") }
            args += request.network.tartArgs
            args += try VMNames.dirArgs(request.readOnlyFolders.map { FolderShare(path: $0, readOnly: true) })
            if let staging {
                // Fallback inbox: if the guest has no agent, files are still
                // reachable read-only in the shared-folders location.
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                for item in request.send {
                    let src = URL(fileURLWithPath: item.source.expandingTilde)
                    try FileManager.default.copyItem(at: src, to: staging.appendingPathComponent(src.lastPathComponent))  // APFS clone, no extra space
                }
                args.append("--dir=enclave-inbox:\(staging.path):ro")
            }
            args += request.extraRunArgs

            onEvent(.status("Booting \(vmName)"))
            process = try tart.spawnRun(vmName, args: args, logURL: Paths.logs.appendingPathComponent("\(vmName).log"))
            onEvent(.started(vm: vmName))
        } catch {
            destroy()
            throw error
        }
        let needsMount = guest == .linux && (!request.readOnlyFolders.isEmpty || staging != nil)
        let needsDNS = request.network == .softnet
        if !request.send.isEmpty || needsMount || needsDNS {
            bootWork.enter()
            DispatchQueue.global().async { [self] in afterBoot(mount: needsMount, dns: needsDNS, items: request.send); bootWork.leave() }
        }
    }

    /// Runs once the guest agent answers: public DNS (Internet-only), mount
    /// shares (Linux), copy files in.
    private func afterBoot(mount: Bool, dns: Bool, items: [SendItem]) {
        onEvent(.status(!items.isEmpty ? "Waiting for guest agent to copy files…"
                        : mount ? "Waiting for guest agent to mount folders…" : "Waiting for guest agent to set up DNS…"))
        guard Transfer.waitForAgent(vmName, tart: tart, alive: { [weak self] in self?.isRunning ?? false }) else {
            if isRunning {
                onEvent(.warning(guest == .linux
                    ? "Guest agent not reachable. Mount shared folders yourself: sudo mount -t virtiofs com.apple.virtio-fs.automount /mnt/shared"
                    : "Guest agent not reachable; files are available read-only in /Volumes/My Shared Files/enclave-inbox"))
            }
            return
        }
        onEvent(.status("Running"))
        if dns {
            do { try Transfer.usePublicDNS(vmName, tart: tart, guestIsMac: guest == .macOS) }
            catch { onEvent(.warning("\(error)")) }
        }
        if mount {
            do { try Transfer.mountLinuxShares(vmName, tart: tart); onEvent(.transferred("shared folders mounted at /mnt/shared")) }
            catch { onEvent(.warning("\(error)")) }
        }
        let mac = guest == .macOS
        for item in items {
            do {
                try Transfer.send(item, to: vmName, tart: tart, guestIsMac: mac)
                onEvent(.transferred("\(URL(fileURLWithPath: item.source).lastPathComponent) → \(item.destination)"))
            } catch {
                onEvent(.warning("\(error)"))
            }
        }
    }

    /// Block until the guest agent answers and any startup copies/mounts are
    /// done. Returns false if the VM died or the timeout passed.
    public func waitUntilReady(timeout: TimeInterval = 300) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        if bootWork.wait(timeout: .now() + timeout) == .timedOut { return false }
        return Transfer.waitForAgent(vmName, tart: tart, timeout: max(1, deadline.timeIntervalSinceNow), alive: { [weak self] in self?.isRunning ?? false })
    }

    public func send(_ item: SendItem) throws {
        let mac = (try? tart.get(vmName))?.isMacOS ?? true
        try Transfer.send(item, to: vmName, tart: tart, guestIsMac: mac)
    }

    /// Block until the VM process exits, then destroy everything.
    @discardableResult
    public func waitAndDestroy() -> Int32 {
        process?.waitUntilExit()
        let code = process?.terminationStatus ?? 0
        if code != 0, !vmName.isEmpty,
           let log = try? String(contentsOf: Paths.logs.appendingPathComponent("\(vmName).log"), encoding: .utf8) {
            let tail = log.split(separator: "\n").suffix(4).joined(separator: " | ")
            onEvent(.warning("tart run exited with \(code)" + (tail.isEmpty ? "" : ": \(tail)")))
        }
        destroy()
        return code
    }

    public func stop() {
        guard !vmName.isEmpty else { return }
        tart.stop(vmName, timeout: 5)
    }

    /// Idempotent teardown.
    public func destroy() {
        lock.lock(); defer { lock.unlock() }
        if destroyed { return }
        destroyed = true
        guard !vmName.isEmpty else { return }
        if process?.isRunning == true {
            tart.stop(vmName, timeout: 5)
            process?.waitUntilExit()
        }
        onEvent(.status("Destroying \(vmName)"))
        if let err = Cleanup.destroyVM(vmName, tart: tart, staging: stagingDir?.path) {
            onEvent(.warning(err))
        }
        onEvent(.destroyed(vm: vmName))
    }
}

public enum Cleanup {
    /// Delete a disposable VM, its staging copy and its log, then make sure
    /// nothing is left in ~/.tart/vms. Returns an error message if anything
    /// survived.
    @discardableResult
    public static func destroyVM(_ name: String, tart: Tart, staging: String?) -> String? {
        var problems: [String] = []
        for attempt in 0..<3 {
            do { try tart.delete(name); break } catch {
                if attempt == 2 { problems.append("\(error)") }
                Thread.sleep(forTimeInterval: 1)
            }
        }
        let dir = Tart.home.appendingPathComponent("vms").appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.removeItem(at: dir)
            if FileManager.default.fileExists(atPath: dir.path) { problems.append("Could not remove \(dir.path)") }
        }
        if let s = staging { try? FileManager.default.removeItem(atPath: s) }
        try? FileManager.default.removeItem(at: Paths.logs.appendingPathComponent("\(name).log"))
        Store.mutate { $0.sessions.removeAll { $0.vmName == name } }
        return problems.isEmpty ? nil : problems.joined(separator: "; ")
    }

    /// Remove disposable sandboxes whose owner is gone. Running VMs are left
    /// alone until they stop. Base-edit sessions are never auto-deleted.
    @discardableResult
    public static func reap(tart: Tart) -> [String] {
        guard let vms = try? tart.localVMs() else { return [] }
        let byName = Dictionary(vms.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let state = Store.read()
        var removed: [String] = []
        for s in state.sessions where s.kind == .sandbox {
            if let exp = s.expires, exp < Date(), byName[s.vmName]?.running == true {
                tart.stop(s.vmName, timeout: 10)   // owner (or the next reap) deletes it once stopped
            }
            if s.ownerPID == getpid() { continue }   // our own runner handles it
            let ownerAlive = s.ownerPID > 0 && kill(s.ownerPID, 0) == 0
            let stale = Date().timeIntervalSince(s.started) > 600   // guards against PID reuse
            let vm = byName[s.vmName]
            if vm?.running == true { continue }
            if ownerAlive && !(stale && vm != nil) { continue }
            destroyVM(s.vmName, tart: tart, staging: s.staging)
            removed.append(s.vmName)
        }
        // Leftovers from the old zsh function (or anything named like a
        // sandbox) that nobody tracks: stopped, idle for 2+ minutes.
        let tracked = Set(state.sessions.map(\.vmName))
        for vm in vms where VMNames.isDisposable(vm.name) && !vm.running && !tracked.contains(vm.name) && !state.isManaged(vm.name) {
            if let a = vm.accessed, Date().timeIntervalSince(a) < 120 { continue }
            destroyVM(vm.name, tart: tart, staging: nil)
            removed.append(vm.name)
        }
        // Orphaned staging folders.
        let live = Set(Store.read().sessions.compactMap(\.staging))
        if let items = try? FileManager.default.contentsOfDirectory(at: Paths.staging, includingPropertiesForKeys: nil) {
            for i in items where !live.contains(i.path) { try? FileManager.default.removeItem(at: i) }
        }
        return removed
    }

    /// Remove stale entries from ~/.tart/tmp (half-finished pulls/clones).
    public static func clearTartTmp(olderThan seconds: TimeInterval = 3600) -> Int {
        let tmp = Tart.home.appendingPathComponent("tmp")
        guard let items = try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: [.contentModificationDateKey]) else { return 0 }
        var n = 0
        for i in items {
            let m = (try? i.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if Date().timeIntervalSince(m) > seconds, (try? FileManager.default.removeItem(at: i)) != nil { n += 1 }
        }
        return n
    }
}
