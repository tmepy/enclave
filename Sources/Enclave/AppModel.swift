import SwiftUI
import AppKit
import UserNotifications
import EnclaveCore

/// A long-running operation shown in the Activity popover.
final class Job: ObservableObject, Identifiable {
    let id = UUID()
    let title: String
    let started = Date()
    @Published var progress: Double?
    @Published var detail = ""
    @Published var finished = false
    @Published var error: String?
    /// Compressed download size, from tart's "pulling disk (3.1 GB compressed)" line.
    @Published var totalBytes: Int64?
    /// Smoothed transfer rate in bytes per second.
    @Published var speed: Double = 0
    /// When `progress` last changed; the bar extrapolates from here.
    private(set) var progressChangedAt = Date()
    private var lastSample: (p: Double, t: Date)?

    init(title: String) { self.title = title }

    var isDownloading: Bool { !finished && totalBytes != nil && (progress ?? 0) < 1 }

    /// Feed one line of tool output (plus parsed percentage, if any).
    func ingest(_ p: Double?, _ line: String) {
        if let b = Job.compressedSize(in: line) { totalBytes = b }
        let text = line.replacingOccurrences(of: #"^\d{1,3}%\s*"#, with: "", options: .regularExpression)
        if !text.isEmpty { detail = text }
        guard let p else { return }
        let now = Date()
        if let last = lastSample, p > last.p, let total = totalBytes {
            let dt = now.timeIntervalSince(last.t)
            if dt >= 0.25 {
                let rate = (p - last.p) * Double(total) / dt
                speed = speed == 0 ? rate : speed * 0.75 + rate * 0.25   // exponential smoothing
                lastSample = (p, now)
            }
        } else if lastSample == nil || p < (lastSample?.p ?? 0) {
            lastSample = (p, now)
        }
        if progress != p { progress = p; progressChangedAt = now }
    }

    /// Progress to draw at `date`: the last reported value, advanced by the
    /// measured speed, but never past the next whole percent (tart reports
    /// whole percents), so the bar glides without ever jumping backwards.
    func displayedProgress(at date: Date) -> Double? {
        guard let p = progress else { return nil }
        guard isDownloading, speed > 0, let total = totalBytes, total > 0 else { return p }
        let ahead = speed * date.timeIntervalSince(progressChangedAt) / Double(total)
        return min(p + min(ahead, 0.0099), 1)
    }

    static func compressedSize(in line: String) -> Int64? {
        guard let r = line.range(of: #"\(([\d.]+)\s*(KB|MB|GB|TB)\s+compressed\)"#, options: .regularExpression) else { return nil }
        let parts = line[r].dropFirst().split(separator: " ")
        guard parts.count >= 2, let v = Double(parts[0]) else { return nil }
        let mult: Double = ["KB": 1e3, "MB": 1e6, "GB": 1e9, "TB": 1e12][String(parts[1])] ?? 1
        return Int64(v * mult)
    }
}

/// A disposable sandbox launched from the app.
final class LiveSandbox: ObservableObject, Identifiable {
    let id = UUID()
    let runner: SandboxRunner
    @Published var vmName = ""
    @Published var log: [String] = []
    @Published var phase = "Preparing"
    @Published var ended = false
    init(runner: SandboxRunner) { self.runner = runner }
}

enum Section: String, CaseIterable, Identifiable {
    case sandboxes, macSandboxes, linuxSandboxes, bases, persistent, library, catalog, agents, tools, cli, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .sandboxes: return "Sandboxes"
        case .macSandboxes: return "macOS Sandboxes"
        case .linuxSandboxes: return "Linux Sandboxes"
        case .bases: return "Base Images"
        case .persistent: return "Persistent VMs"
        case .library: return "Installed & Storage"
        case .catalog: return "Download Images"
        case .agents: return "AI Agents"
        case .tools: return "Virtualization Tools"
        case .cli: return "Command Line"
        case .settings: return "Settings"
        }
    }
    var icon: String {
        switch self {
        case .sandboxes: return "shield.lefthalf.filled"
        case .macSandboxes: return "apple.logo"
        case .linuxSandboxes: return "terminal"
        case .bases: return "square.stack.3d.up"
        case .persistent: return "desktopcomputer"
        case .library: return "internaldrive"
        case .catalog: return "icloud.and.arrow.down"
        case .agents: return "sparkles"
        case .tools: return "wrench.and.screwdriver"
        case .cli: return "apple.terminal"
        case .settings: return "gearshape"
        }
    }
    /// OS filter for sandbox pages.
    var guest: GuestOS? { self == .macSandboxes ? .macOS : self == .linuxSandboxes ? .linux : nil }
    var isSandboxPage: Bool { self == .sandboxes || self == .macSandboxes || self == .linuxSandboxes }
}

/// Top-level tabs: native Apple Silicon VMs (macOS + ARM Linux) work today;
/// x86 Linux emulation and Windows are planned.
enum HostPlatform: String, CaseIterable, Identifiable {
    case native, x86Linux, windows
    var id: String { rawValue }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var tart: Tart?
    @Published var tartVersion = ""
    @Published var vms: [TartVM] = []
    @Published var configs: [String: TartVMConfig] = [:]
    @Published var state = EnclaveState()
    @Published var catalog: Catalog?
    @Published var catalogLoading = false
    @Published var storage: StorageReport?
    @Published var storageLoading = false
    @Published var sandboxes: [LiveSandbox] = []
    @Published var jobs: [Job] = []
    @Published var alert: String?
    @Published var notice: String?
    @Published var softnetReady = Softnet.isReady
    @Published var showOnboarding = false
    @Published var section: Section = .sandboxes
    @Published var platform: HostPlatform = .native
    /// Base images currently booted for editing (base name → process).
    @Published var editing: [String: Process] = [:]
    @Published var finishedEdits: Set<String> = []

    private var timer: Timer?
    private var refreshing = false

    init() {
        Paths.ensure()
        locateTart()
        state = Store.read()
        showOnboarding = tart == nil || (!state.onboarded && state.bases.isEmpty)
        if let t = tart { Store.migrateLegacy(tart: t); state = Store.read() }
        catalog = CatalogService.cached()
        Notifier.setup()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            Task { @MainActor in AppModel.shared.refresh() }
        }
        refresh()
    }

    func locateTart() {
        if let p = Tart.locate() {
            let t = Tart(path: p)
            tart = t
            tartVersion = t.version() ?? ""
        } else { tart = nil }
        softnetReady = Softnet.isReady
    }

    var defaultBase: String? { state.defaultBase(for: nil) }
    func defaultBase(for os: GuestOS?) -> String? { state.defaultBase(for: os) }
    func guest(of name: String) -> GuestOS {
        if let s = sandboxes.first(where: { $0.vmName == name }) { return s.runner.guest }
        return state.base(name)?.os ?? state.vm(name)?.os ?? configs[name].flatMap { GuestOS(rawValue: $0.os) } ?? .macOS
    }
    /// Sidebar entry for a sandbox of this OS (depends on base mode).
    func sandboxSection(for os: GuestOS) -> Section {
        state.baseMode == .single ? .sandboxes : (os == .macOS ? .macSandboxes : .linuxSandboxes)
    }
    func vm(_ name: String) -> TartVM? { vms.first { $0.name == name && $0.isLocal } }
    var localVMs: [TartVM] { vms.filter(\.isLocal) }
    var runningMacCount: Int { localVMs.filter { $0.running && (configs[$0.name]?.isMacOS ?? true) }.count }
    /// Sandboxes this app didn't start: made by AI agents (MCP) or the
    /// `sandbox` CLI. Shown and manageable in the app; their owner process
    /// destroys them once they stop (or the reaper does, if it's gone).
    var externalSandboxes: [LiveSession] {
        let mine = Set(sandboxes.map(\.vmName))
        return state.sessions
            .filter { $0.kind == .sandbox && !mine.contains($0.vmName) && vm($0.vmName) != nil }
            .sorted { $0.started > $1.started }
    }

    /// Set by a view: SwiftUI's openWindow is only available from the environment.
    var openMainWindow: (() -> Void)?

    func showMainWindow() {
        if let w = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) {
            w.makeKeyAndOrderFront(nil)
        } else {
            openMainWindow?()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func stopExternalSandbox(_ s: LiveSession) {
        guard let tart else { return }
        job("Shut down \(s.vmName)") { _ in tart.stop(s.vmName, timeout: 30) }
    }

    var pendingEdits: [LiveSession] {
        state.sessions.filter { $0.kind == .baseEdit && vm($0.vmName) != nil }
    }

    /// Poll tart + shared state; also reaps orphaned sandboxes.
    func refresh() {
        guard let tart, !refreshing else { return }
        refreshing = true
        Notifier.refreshAuthorization()   // picks up changes made in System Settings
        let known = configs
        Task.detached {
            let vms = (try? tart.list()) ?? []
            Cleanup.reap(tart: tart)
            var cfgs = known
            for v in vms where v.isLocal && cfgs[v.name] == nil { cfgs[v.name] = try? tart.get(v.name) }
            let st = Store.read()
            let finalCfgs = cfgs
            await MainActor.run {
                let m = AppModel.shared
                m.notifyChanges(old: m.lastSeen, new: vms, state: st)
                m.lastSeen = vms
                m.lastState = st
                m.vms = vms; m.configs = finalCfgs; m.state = st; m.refreshing = false
                if st.baseMode == .single, m.section == .macSandboxes || m.section == .linuxSandboxes { m.section = .sandboxes }
                if st.baseMode == .perOS, m.section == .sandboxes { m.section = .macSandboxes }
            }
        }
    }

    func reloadState() { state = Store.read() }

    // MARK: notifications

    private var lastSeen: [TartVM]?
    /// State from the previous refresh: a destroyed sandbox's session (and
    /// its agent label) is already gone from the current one.
    private var lastState: EnclaveState?
    /// False when macOS has notifications turned off for Enclave.
    @Published var notificationsAllowed = true

    /// Diff consecutive `tart list` snapshots, so changes made from the CLI
    /// (or anywhere else) are announced too while the app is running.
    func notifyChanges(old: [TartVM]?, new: [TartVM], state st: EnclaveState) {
        guard let old, st.notifications else { return }
        func noisy(_ n: String) -> Bool { n.hasSuffix("-editing") || n.contains("-previous-") }
        let before = Dictionary(old.filter(\.isLocal).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let after = Dictionary(new.filter(\.isLocal).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        for (n, _) in after where before[n] == nil && !noisy(n) {
            let agent = st.isAgentCreated(n)
            if VMNames.isDisposable(n) {
                let sess = st.sessions.first { $0.vmName == n }
                var body = n + (sess.map { " from \($0.base)" } ?? "")
                if let net = sess?.network { body += " · \(net.title)" }
                if agent, let p = sess?.purpose { body += "\n“\(p)”" }
                if agent, let e = sess?.expires { body += "\nAuto-destroys at \(e.formatted(date: .omitted, time: .shortened))" }
                Notifier.post(agent ? "AI agent created a sandbox" : "Sandbox created", body,
                              section: sandboxSection(for: sess.map { guest(of: $0.base) } ?? .macOS))
            } else if let b = st.base(n) {
                Notifier.post(agent ? "AI agent created a base image" : "Base image created", "\(n) (\(b.guest.title))", section: .bases)
            } else {
                Notifier.post(agent ? "AI agent created a VM" : "VM created", n, section: st.vm(n) != nil ? .persistent : nil)
            }
        }
        for (n, _) in before where after[n] == nil && !noisy(n) {
            let agent = (lastState ?? st).isAgentCreated(n)
            Notifier.post(VMNames.isDisposable(n) ? (agent ? "AI agent's sandbox destroyed" : "Sandbox destroyed") : "VM deleted",
                          VMNames.isDisposable(n) ? "\(n) and everything in it is gone." : n)
        }
        for (n, v) in after where !VMNames.isDisposable(n) && !noisy(n) {
            guard let was = before[n], was.running != v.running else { continue }
            Notifier.post(v.running ? "VM started" : "VM stopped", n)
        }
        let oldCache = Set(old.filter { !$0.isLocal }.map(\.name)), newCache = Set(new.filter { !$0.isLocal }.map(\.name))
        for n in newCache.subtracting(oldCache) where !n.contains("@sha256") { Notifier.post("Image downloaded", n) }
    }

    func fail(_ e: Error) { alert = (e as? EnclaveError)?.message ?? e.localizedDescription }

    func flash(_ s: String) {
        notice = s
        Task { try? await Task.sleep(for: .seconds(4)); if notice == s { notice = nil } }
    }

    // MARK: jobs

    /// Run blocking work off the main thread with a progress entry.
    @discardableResult
    func job(_ title: String, _ work: @escaping (_ progress: @escaping (Double?, String) -> Void) throws -> Void,
             then: (@MainActor () -> Void)? = nil) -> Job {
        let j = Job(title: title)
        jobs.insert(j, at: 0)
        Task.detached {
            let report: (Double?, String) -> Void = { p, line in
                Task { @MainActor in j.ingest(p, line) }
            }
            do {
                try work(report)
                await MainActor.run { j.finished = true; j.progress = 1; then?(); AppModel.shared.reloadState(); AppModel.shared.refresh() }
            } catch {
                await MainActor.run {
                    j.finished = true; j.error = "\(error)"; AppModel.shared.fail(error); AppModel.shared.refresh()
                    if AppModel.shared.state.notifications { Notifier.post("Failed: \(title)", "\(error)") }
                }
            }
        }
        return j
    }

    var activeJobs: Int { jobs.filter { !$0.finished }.count }

    // MARK: sandboxes

    /// Sandbox waiting on the "Softnet isn't enabled" decision.
    @Published var pendingLaunch: SandboxRequest?

    /// Entry point for every launch in the UI: handles the one-time Softnet
    /// approval instead of failing.
    func requestLaunch(_ req: SandboxRequest) {
        softnetReady = Softnet.isReady
        if req.network.needsSoftnet && !softnetReady { pendingLaunch = req; return }
        launchSandbox(req)
    }

    func quickSandbox(os: GuestOS?) {
        guard let base = defaultBase(for: os) else { section = .bases; alert = "No \(os?.title ?? "") base image yet."; return }
        var r = SandboxRequest(base: base)
        r.network = state.sandbox.network
        if m_isLinux(base) { r.graphics = false; r.openTerminal = true }   // server images: terminal is the better console
        r.clipboard = state.sandbox.clipboard
        r.audio = state.sandbox.audio
        requestLaunch(r)
    }

    private func m_isLinux(_ base: String) -> Bool { guest(of: base) == .linux }

    /// Open a shell inside a running VM in the Mac's terminal app.
    func openTerminal(_ vm: String) {
        guard let tart, !vm.isEmpty else { return }
        do { try TerminalLauncher.open(vm: vm, os: guest(of: vm), tart: tart) } catch { fail(error) }
    }

    func launchSandbox(_ req: SandboxRequest) {
        guard let tart else { return }
        var holder: LiveSandbox?
        let runner = SandboxRunner(request: req, tart: tart) { ev in
            Task { @MainActor in
                guard let s = holder else { return }
                switch ev {
                case .status(let m): s.phase = m; s.log.append(m)
                case .started(let vm): s.vmName = vm; s.phase = "Running"; s.log.append("Started \(vm)")
                    if req.openTerminal { AppModel.shared.openTerminal(vm) }
                case .transferred(let m): s.log.append("Copied \(m)")
                case .warning(let m): s.log.append("⚠︎ \(m)")
                    if m.hasPrefix("tart run exited") { AppModel.shared.alert = m }
                case .destroyed(let vm): s.ended = true; s.log.append("Destroyed \(vm)")
                    AppModel.shared.sandboxes.removeAll { $0.id == s.id }
                    AppModel.shared.flash("Sandbox \(vm) destroyed")
                }
            }
        }
        let live = LiveSandbox(runner: runner)
        holder = live
        sandboxes.append(live)
        Thread.detachNewThread {
            do {
                try runner.start()
                runner.waitAndDestroy()
            } catch {
                Task { @MainActor in
                    AppModel.shared.sandboxes.removeAll { $0.id == live.id }
                    AppModel.shared.fail(error)
                }
            }
            Task { @MainActor in AppModel.shared.refresh() }
        }
    }

    func destroySandbox(_ s: LiveSandbox) {
        s.phase = "Shutting down"
        Task.detached { s.runner.stop() }
    }

    func send(_ urls: [URL], to vm: String, destination: String, live: LiveSandbox? = nil) {
        guard let tart else { return }
        for u in urls {
            job("Copy \(u.lastPathComponent) → \(vm)") { p in
                p(nil, "Waiting for guest agent")
                guard Transfer.waitForAgent(vm, tart: tart, timeout: 120) else {
                    throw EnclaveError("The guest agent in \(vm) isn't responding (vanilla images don't include it).")
                }
                let mac = (try? tart.get(vm))?.isMacOS ?? true
                try Transfer.send(SendItem(source: u.path, destination: destination), to: vm, tart: tart, guestIsMac: mac)
            } then: {
                live?.log.append("Copied \(u.lastPathComponent) → \(destination)")
                AppModel.shared.flash("Copied \(u.lastPathComponent) into \(vm)")
            }
        }
    }

    /// Stop and destroy every app-owned sandbox (used on quit).
    nonisolated static func destroyAllSandboxesBlocking(_ list: [SandboxRunner]) {
        let g = DispatchGroup()
        for r in list { g.enter(); DispatchQueue.global().async { r.destroy(); g.leave() } }
        g.wait()
    }

    // MARK: base editing

    func beginEdit(_ base: String) {
        guard let tart else { return }
        do {
            let p = try Manager.beginEdit(base: base, tart: tart)
            editing[base] = p
            finishedEdits.remove(base)
            p.terminationHandler = { _ in
                Task { @MainActor in
                    AppModel.shared.editing[base] = nil
                    AppModel.shared.finishedEdits.insert(base)
                    AppModel.shared.refresh()
                }
            }
            reloadState()
        } catch { fail(error) }
    }

    func applyEdit(_ base: String) {
        guard let tart else { return }
        job("Apply changes to \(base)") { _ in try Manager.applyEdit(base: base, tart: tart) } then: {
            AppModel.shared.finishedEdits.remove(base)
            AppModel.shared.flash("\(base) updated. New sandboxes use the new version.")
        }
    }

    func discardEdit(_ base: String) {
        guard let tart else { return }
        job("Discard edit of \(base)") { _ in try Manager.discardEdit(base: base, tart: tart) } then: {
            AppModel.shared.finishedEdits.remove(base)
        }
    }

    // MARK: persistent VMs

    func startVM(_ name: String, graphics: Bool = true, terminal: Bool = false) {
        guard let tart else { return }
        do {
            let p = try Manager.startVM(name, tart: tart, graphics: graphics)
            flash("Starting \(name)…")
            if terminal { openTerminal(name) }
            if let v = state.vm(name), v.guest == .linux || v.network == .softnet {
                Task.detached {
                    do { try Manager.mountSharesAfterBoot(name, tart: tart, process: p) }
                    catch { await MainActor.run { AppModel.shared.fail(error) } }
                }
            }
        } catch { fail(error) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { AppModel.shared.refresh() }
    }

    func stopVM(_ name: String) {
        guard let tart else { return }
        job("Stop \(name)") { _ in tart.stop(name, timeout: 30) }
    }

    func updateVM(_ name: String, _ body: @escaping (inout PersistentVM) -> Void) {
        do { try Manager.updateVM(name, body); reloadState() } catch { fail(error) }
    }

    // MARK: catalog & storage

    func loadCatalog(force: Bool = false) {
        catalogLoading = true
        Task {
            let c = await CatalogService.load(forceRefresh: force)
            catalog = c; catalogLoading = false
        }
    }

    func loadStorage() {
        storageLoading = true
        Task.detached {
            let r = Storage.report()
            await MainActor.run { AppModel.shared.storage = r; AppModel.shared.storageLoading = false }
        }
    }

    /// macOS asks for an administrator password (standard system dialog).
    func enableSoftnet(then: (@MainActor () -> Void)? = nil) {
        Task.detached {
            do { try Softnet.enable() } catch { await MainActor.run { AppModel.shared.fail(error) } }
            await MainActor.run {
                AppModel.shared.softnetReady = Softnet.isReady
                if Softnet.isReady { AppModel.shared.flash("Softnet enabled: network isolation is ready"); then?() }
            }
        }
    }

    var bundledCLI: String? {
        let p = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/sandbox").path
        if FileManager.default.isExecutableFile(atPath: p) { return p }
        let sibling = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("sandbox").path
        if let sibling, FileManager.default.isExecutableFile(atPath: sibling) { return sibling }
        return nil
    }
}

// MARK: - small helpers

enum Panels {
    @MainActor static func pick(folders: Bool, files: Bool, multiple: Bool = true, prompt: String = "Choose") -> [URL] {
        let p = NSOpenPanel()
        p.canChooseDirectories = folders
        p.canChooseFiles = files
        p.allowsMultipleSelection = multiple
        p.prompt = prompt
        return p.runModal() == .OK ? p.urls : []
    }
}

func copyToPasteboard(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

func gb(_ v: Double) -> String { v < 1 ? "<1 GB" : String(format: "%.0f GB", v) }

extension String {
    var abbreviatingHome: String { (self as NSString).abbreviatingWithTildeInPath }
}
