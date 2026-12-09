import SwiftUI
import EnclaveCore

struct PersistentVMsView: View {
    @EnvironmentObject var m: AppModel
    @State private var selected: String?
    @State private var showCreate = false

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Persistent VMs").font(.title2.bold())
                    Spacer()
                    Button { showCreate = true } label: { Image(systemName: "plus") }.help("New persistent VM")
                }
                .padding(16)
                List(selection: $selected) {
                    ForEach(m.state.persistent) { v in
                        HStack {
                            Image(systemName: v.guest.icon).frame(width: 18)
                            VStack(alignment: .leading) {
                                HStack(spacing: 6) {
                                    Text(v.name).font(.headline)
                                    if m.state.isAgentCreated(v.name) { AgentTag() }
                                }
                                Text("\(v.shares.filter(\.enabled).count) shared folder(s)").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Circle().fill(m.vm(v.name)?.running == true ? .green : .secondary.opacity(0.4)).frame(width: 8, height: 8)
                        }
                        .tag(v.name)
                        .padding(.vertical, 3)
                    }
                }
                if m.state.persistent.isEmpty {
                    EmptyState(icon: "desktopcomputer", title: "No persistent VMs",
                               message: "Unlike sandboxes, these keep their data across restarts.")
                    Button("Create VM") { showCreate = true }.buttonStyle(.borderedProminent).frame(maxWidth: .infinity)
                    Spacer()
                }
            }
            .frame(minWidth: 240, idealWidth: 270, maxWidth: 340)

            Group {
                if let s = selected, m.state.vm(s) != nil {
                    VMDetail(name: s).id(s)
                } else {
                    EmptyState(icon: "sidebar.left", title: "Select a VM", message: "Pick a VM to manage its folders, network and lifecycle.")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(isPresented: $showCreate) { CreateVMSheet(onCreated: { selected = $0 }).environmentObject(m) }
        .onAppear { if selected == nil { selected = m.state.persistent.first?.name } }
    }
}

struct VMDetail: View {
    @EnvironmentObject var m: AppModel
    let name: String
    @State private var draft = PersistentVM(name: "")
    @State private var loaded = false
    @State private var confirmDelete = false
    @State private var ip: String?
    @State private var showSettings = false

    var running: Bool { m.vm(name)?.running == true }
    var dirty: Bool { loaded && draft != m.state.vm(name) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack { Text(name).font(.largeTitle.bold()); StatePill(running: running) }
                        if let c = m.configs[name] {
                            Text("\(c.os == "darwin" ? "macOS" : c.os.capitalized) · \(c.cpu) CPU · \(c.memoryMB / 1024) GB RAM · \(c.diskGB) GB disk")
                                .foregroundStyle(.secondary)
                        }
                        Text(draft.origin.isEmpty ? "" : "from \(draft.origin)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if running {
                        Button { m.openTerminal(name) } label: { Label("Open in Terminal", systemImage: "apple.terminal") }.controlSize(.large)
                        Button { m.stopVM(name) } label: { Label("Shut Down", systemImage: "stop.fill") }.controlSize(.large)
                    } else {
                        let linux = draft.guest == .linux
                        Menu {
                            if linux {
                                Button("Start with VM window (console)") { saveIfNeeded(); m.startVM(name) }
                            } else {
                                Button("Start in Terminal only (no window)") { saveIfNeeded(); m.startVM(name, graphics: false, terminal: true) }
                            }
                            Button("Start in background (no window, no terminal)") { saveIfNeeded(); m.startVM(name, graphics: false) }
                        } label: { Label(linux ? "Start in Terminal" : "Start", systemImage: "play.fill") } primaryAction: {
                            saveIfNeeded()
                            if linux { m.startVM(name, graphics: false, terminal: true) } else { m.startVM(name) }
                        }
                        .menuStyle(.button).buttonStyle(.borderedProminent).controlSize(.large).fixedSize()
                        .disabled(m.runningMacCount >= 2 && (m.configs[name]?.isMacOS ?? true))
                        .help(draft.network.needsSoftnet && !m.softnetReady ? "Enable network isolation first (sidebar), or choose Full network access." : "")
                    }
                }

                Card {
                    HStack {
                        Label("Folder access", systemImage: "folder.badge.person.crop").font(.headline)
                        Spacer()
                        if running && dirty { Tag(text: "APPLIES ON NEXT BOOT", color: .orange) }
                    }
                    Text(draft.guest == .macOS
                         ? "Only the folders listed here are visible to the VM, at /Volumes/My Shared Files/<folder>."
                         : "Only the folders listed here are visible to the VM. Enclave mounts them at /mnt/shared/<folder> after boot.")
                        .font(.caption).foregroundStyle(.secondary)
                    ShareList(shares: $draft.shares, allowReadWrite: true)
                    if running && dirty {
                        HStack {
                            Text("Folders are attached when the VM boots. To revoke access immediately, restart the VM.").font(.caption)
                            Spacer()
                            Button("Save & Restart") { save(); restart() }
                        }
                    }
                }

                Card {
                    Label("Isolation", systemImage: "lock.shield").font(.headline)
                    NetworkPicker(mode: $draft.network)
                    Toggle("Shared clipboard", isOn: $draft.clipboard)
                    Toggle("Audio", isOn: $draft.audio)
                }

                Card {
                    Label("Interact", systemImage: "arrow.left.arrow.right").font(.headline)
                    HStack {
                        Button("Send Files…") {
                            let urls = Panels.pick(folders: true, files: true, prompt: "Send")
                            if !urls.isEmpty { m.send(urls, to: name, destination: draft.guest.defaultDestination) }
                        }.disabled(!running)
                        Button("Copy IP Address") {
                            Task.detached {
                                let v = await MainActor.run { m.tart }?.ip(name, wait: 5)
                                await MainActor.run { ip = v; if let v { copyToPasteboard(v); m.flash("Copied \(v)") } else { m.flash("No IP yet") } }
                            }
                        }.disabled(!running)
                        Button("Copy SSH Command") {
                            if let v = m.tart?.ip(name) { copyToPasteboard("ssh admin@\(v)"); m.flash("Copied ssh admin@\(v)") }
                        }.disabled(!running)
                        Button("Settings…") { showSettings = true }.disabled(running)
                    }
                    Text("Cirrus Labs images log in with admin / admin. Change the password inside the VM if it's reachable on your network.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                HStack {
                    Button("Delete VM…", role: .destructive) { confirmDelete = true }
                    Spacer()
                    Button("Revert") { draft = m.state.vm(name) ?? draft }.disabled(!dirty)
                    Button("Save") { save() }.buttonStyle(.borderedProminent).disabled(!dirty)
                }
            }
            .padding(24)
        }
        .onAppear { if let v = m.state.vm(name) { draft = v; loaded = true } }
        .sheet(isPresented: $showSettings) { VMSettingsSheet(name: name).environmentObject(m) }
        .confirmationDialog("Delete \(name) and everything inside it?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                guard let t = m.tart else { return }
                let n = name
                m.job("Delete \(n)") { _ in try Manager.deleteVM(n, tart: t) }
            }
        } message: { Text("This can't be undone. Your shared Mac folders are not affected.") }
    }

    func save() {
        let d = draft
        m.updateVM(name) { $0 = d }
        m.flash("Saved \(name)")
    }
    func saveIfNeeded() { if dirty { save() } }

    func restart() {
        guard let t = m.tart else { return }
        let n = name
        m.job("Restart \(n)") { _ in
            t.stop(n, timeout: 30)
            for _ in 0..<20 where t.isRunning(n) { Thread.sleep(forTimeInterval: 1) }
            _ = try Manager.startVM(n, tart: t)
        }
    }
}

struct CreateVMSheet: View {
    @EnvironmentObject var m: AppModel
    @Environment(\.dismiss) var dismiss
    var onCreated: (String) -> Void
    @State private var name = "dev"
    @State private var sourceKind = 0
    @State private var base = ""
    @State private var existing = ""
    @State private var image = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Persistent VM").font(.title2.bold())
            TextField("Name", text: $name)
            Picker("Source", selection: $sourceKind) {
                Text("Clone a base image").tag(0)
                Text("Manage an existing VM").tag(1)
                Text("Download an image").tag(2)
            }.pickerStyle(.radioGroup)
            switch sourceKind {
            case 0:
                Picker("Base image", selection: $base) { ForEach(m.state.bases) { Text("\($0.name)  ·  \($0.guest.title)").tag($0.name) } }
                Label("Recommended for disk space: the VM shares its data with \(base.isEmpty ? "the base" : base) and only uses new space for what you change inside it.",
                      systemImage: "internaldrive").font(.caption).foregroundStyle(.secondary)
            case 1:
                Picker("VM", selection: $existing) {
                    Text("Choose…").tag("")
                    ForEach(m.localVMs.filter { m.state.vm($0.name) == nil && m.state.base($0.name) == nil && !VMNames.isDisposable($0.name) }) {
                        Text($0.name).tag($0.name)
                    }
                }
            default:
                Picker("Image", selection: $image) {
                    Text("Choose…").tag("")
                    ForEach(m.catalog?.repos ?? []) { r in Text("\(r.title) – \(r.flavor)").tag(r.ref("latest")) }
                }
                Text("Pick a specific tag in Download Images for more options. If the image is already downloaded it's reused (no extra space). Otherwise it downloads in full.").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") { create() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(sourceKind == 0 ? (name.isEmpty || base.isEmpty) : sourceKind == 1 ? existing.isEmpty : (name.isEmpty || image.isEmpty))
            }
        }
        .padding(22).frame(width: 460)
        .onAppear { base = m.defaultBase ?? ""; if m.catalog == nil { m.loadCatalog() } }
    }

    func create() {
        guard let t = m.tart else { return }
        if sourceKind == 1 {
            do { try Manager.adoptVM(existing, tart: t); m.reloadState(); onCreated(existing) } catch { m.fail(error) }
        } else {
            let n = name, src = sourceKind == 0 ? base : image
            do { try VMNames.validate(n) } catch { m.fail(error); return }
            m.job("Create VM \(n)") { p in try Manager.createVM(name: n, from: src, tart: t, onProgress: p) } then: { onCreated(n) }
        }
        dismiss()
    }
}
