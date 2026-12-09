import Foundation

/// Base images and persistent VMs.
public enum Manager {

    // MARK: Base images

    public static func editName(for base: String) -> String { "\(base)-editing" }

    public static func adoptBase(_ name: String, tart: Tart, note: String = "", makeDefault: Bool = false) throws {
        guard tart.exists(name) else { throw EnclaveError("No local VM named '\(name)'.") }
        if Store.read().vm(name) != nil { throw EnclaveError("'\(name)' is a persistent VM. Duplicate it instead.") }
        let os = tart.guestOS(name)
        Store.mutate { s in
            if s.base(name) == nil { s.bases.append(BaseImage(name: name, note: note, origin: "adopted", os: os)) }
            if makeDefault { s.setDefault(name) } else { s.adoptDefaults(name) }
        }
    }

    /// Create a base image from a registry image, another base/VM, or an IPSW.
    public static func createBase(name: String, from source: String, tart: Tart, makeDefault: Bool,
                                  onProgress: @escaping (Double?, String) -> Void = { _, _ in }) throws {
        try VMNames.validate(name)
        if tart.exists(name) { throw EnclaveError("A VM named '\(name)' already exists.") }
        try cloneOrCreate(source: source, name: name, tart: tart, onProgress: onProgress)
        let os = tart.guestOS(name)
        Store.mutate { s in
            s.bases.append(BaseImage(name: name, origin: source, os: os))
            if makeDefault { s.setDefault(name) } else { s.adoptDefaults(name) }
        }
    }

    static func cloneOrCreate(source: String, name: String, tart: Tart, onProgress: @escaping (Double?, String) -> Void) throws {
        if source.hasPrefix("ipsw:") {
            let ipsw = String(source.dropFirst(5))
            try tart.createFromIPSW(ipsw, name: name, diskGB: 80, onProgress: onProgress)
        } else if source.contains("/") {
            // Remote image. Disk space first: if it's already downloaded, clone
            // straight from the cache (APFS copy-on-write, ~0 extra bytes)
            // instead of fetching it again. "Download again" refreshes explicitly.
            if tart.isCached(source) {
                onProgress(1, "Using your existing download of \(source)")
            } else {
                try tart.pull(source, onProgress: onProgress)
            }
            onProgress(nil, "Cloning \(source) → \(name)")
            try tart.clone(source, name)
        } else {
            onProgress(nil, "Cloning \(source) → \(name)")
            try tart.clone(source, name)
        }
    }

    public static func setDefaultBase(_ name: String) throws {
        try Store.mutate { s in
            guard s.base(name) != nil else { throw EnclaveError("'\(name)' is not a base image.") }
            s.setDefault(name)
        }
    }

    /// Stop treating a VM as a base. With `deleteVM`, also delete it from disk.
    public static func removeBase(_ name: String, deleteVM: Bool, tart: Tart) throws {
        if deleteVM {
            if tart.isRunning(name) { throw EnclaveError("'\(name)' is running.") }
            try tart.delete(name)
        }
        Store.mutate { $0.forget(base: name) }
    }

    public static func defaultBase(for os: GuestOS? = nil) -> String? { Store.read().defaultBase(for: os) }

    /// Start a safe edit: clone base → "<base>-editing" and boot it with a
    /// window. Changes are applied only when you call `applyEdit`.
    public static func beginEdit(base: String, tart: Tart, shares: [FolderShare] = [], graphics: Bool = true,
                                 extraArgs: [String] = []) throws -> Process {
        let edit = editName(for: base)
        if tart.isRunning(base) { throw EnclaveError("'\(base)' is already running.") }
        if !tart.exists(edit) {
            try tart.clone(base, edit)
        }
        Store.mutate { s in
            if !s.sessions.contains(where: { $0.vmName == edit }) {
                s.sessions.append(LiveSession(vmName: edit, kind: .baseEdit, base: base, ownerPID: getpid()))
            }
        }
        return try tart.spawnRun(edit, args: try VMNames.dirArgs(shares) + (graphics ? [] : ["--no-graphics"]) + extraArgs,
                                 logURL: Paths.logs.appendingPathComponent("\(edit).log"), detached: true)
    }

    /// Replace the base with the edited copy. Existing clones are unaffected.
    public static func applyEdit(base: String, tart: Tart) throws {
        let edit = editName(for: base)
        guard tart.exists(edit) else { throw EnclaveError("No pending edit for '\(base)'.") }
        if tart.isRunning(edit) { throw EnclaveError("Shut down '\(edit)' first.") }
        if tart.isRunning(base) { throw EnclaveError("'\(base)' is running.") }
        let previous = "\(base)-previous-\(Int(Date().timeIntervalSince1970))"
        try tart.rename(base, previous)
        do { try tart.rename(edit, base) } catch {
            try? tart.rename(previous, base)
            throw error
        }
        try? tart.delete(previous)
        Store.mutate { $0.sessions.removeAll { $0.vmName == edit } }
    }

    public static func discardEdit(base: String, tart: Tart) throws {
        let edit = editName(for: base)
        if tart.isRunning(edit) { tart.stop(edit) }
        if tart.exists(edit) { try tart.delete(edit) }
        Store.mutate { $0.sessions.removeAll { $0.vmName == edit } }
    }

    public static func pendingEdits(tart: Tart) -> [LiveSession] {
        let names = Set(((try? tart.localVMs()) ?? []).map(\.name))
        return Store.read().sessions.filter { $0.kind == .baseEdit && names.contains($0.vmName) }
    }

    // MARK: Persistent VMs

    public static func createVM(name: String, from source: String, tart: Tart,
                                settings: Tart.Settings = .init(),
                                onProgress: @escaping (Double?, String) -> Void = { _, _ in }) throws {
        try VMNames.validate(name)
        if tart.exists(name) { throw EnclaveError("A VM named '\(name)' already exists.") }
        try cloneOrCreate(source: source, name: name, tart: tart, onProgress: onProgress)
        var s2 = settings; s2.randomMAC = true
        try? tart.set(name, s2)
        let os = tart.guestOS(name)
        Store.mutate { $0.persistent.append(PersistentVM(name: name, origin: source, os: os)) }
    }

    public static func adoptVM(_ name: String, tart: Tart) throws {
        guard tart.exists(name) else { throw EnclaveError("No local VM named '\(name)'.") }
        let os = tart.guestOS(name)
        Store.mutate { s in if s.vm(name) == nil { s.persistent.append(PersistentVM(name: name, origin: "adopted", os: os)) } }
    }

    public static func updateVM(_ name: String, _ body: (inout PersistentVM) -> Void) throws {
        try Store.mutate { s in
            guard let i = s.persistent.firstIndex(where: { $0.name == name }) else {
                throw EnclaveError("'\(name)' is not a persistent VM managed by Enclave.")
            }
            body(&s.persistent[i])
        }
    }

    public static func runArgs(for vm: PersistentVM, graphics: Bool = true) throws -> [String] {
        var a: [String] = []
        if !vm.clipboard { a.append("--no-clipboard") }
        if !vm.audio { a.append("--no-audio") }
        if !graphics { a.append("--no-graphics") }
        a += vm.network.tartArgs
        a += try VMNames.dirArgs(vm.shares)
        return a
    }

    public static func startVM(_ name: String, tart: Tart, graphics: Bool = true) throws -> Process {
        guard let vm = Store.read().vm(name) else { throw EnclaveError("'\(name)' is not a persistent VM managed by Enclave.") }
        if tart.isRunning(name) { throw EnclaveError("'\(name)' is already running.") }
        try Softnet.check(vm.network, interactive: false)   // detached: no TTY for sudo
        return try tart.spawnRun(name, args: try runArgs(for: vm, graphics: graphics),
                                 logURL: Paths.logs.appendingPathComponent("\(name).log"), detached: true)
    }

    /// Post-boot setup for a persistent VM: public DNS for Internet-only
    /// (the blocked gateway serves none), and Linux guests don't auto-mount
    /// virtiofs, so mount the VM's folders at /mnt/shared. Blocks; call off
    /// the main thread.
    public static func mountSharesAfterBoot(_ name: String, tart: Tart, process: Process?) throws {
        guard let vm = Store.read().vm(name) else { return }
        let dns = vm.network == .softnet
        let mount = vm.guest == .linux && vm.shares.contains(where: \.enabled)
        guard dns || mount else { return }
        guard Transfer.waitForAgent(name, tart: tart, timeout: 240, alive: { process?.isRunning ?? tart.isRunning(name) }) else {
            throw EnclaveError(mount ? "\(name): guest agent not reachable; mount manually with sudo mount -t virtiofs com.apple.virtio-fs.automount /mnt/shared"
                                     : "\(name): guest agent not reachable; DNS not configured (internet works by IP only)")
        }
        if dns { try Transfer.usePublicDNS(name, tart: tart, guestIsMac: vm.guest == .macOS) }
        if mount { try Transfer.mountLinuxShares(name, tart: tart) }
    }

    public static func deleteVM(_ name: String, tart: Tart) throws {
        if tart.isRunning(name) { tart.stop(name) }
        if tart.exists(name) { try tart.delete(name) }
        Store.mutate { $0.persistent.removeAll { $0.name == name } }
        try? FileManager.default.removeItem(at: Paths.logs.appendingPathComponent("\(name).log"))
    }

    /// Local VMs (bases and persistent VMs) created from a registry image.
    public static func users(of ref: String, state: EnclaveState) -> [String] {
        state.bases.filter { $0.origin == ref }.map(\.name) + state.persistent.filter { $0.origin == ref }.map(\.name)
    }

    /// Classify any tart entry for display.
    public static func role(of vm: TartVM, state: EnclaveState) -> String {
        if !vm.isLocal { return "Download cache" }
        if let b = state.base(vm.name) {
            let os = b.guest.title
            return state.isDefault(vm.name) ? "\(os) base (default)" : "\(os) base"
        }
        if state.vm(vm.name) != nil { return "Persistent VM" }
        if let s = state.sessions.first(where: { $0.vmName == vm.name }) {
            return s.kind == .baseEdit ? "Base edit in progress" : "Sandbox"
        }
        if VMNames.isDisposable(vm.name) { return "Sandbox (untracked)" }
        return "Unmanaged VM"
    }
}
