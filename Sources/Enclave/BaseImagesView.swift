import SwiftUI
import EnclaveCore

struct BaseImagesView: View {
    @EnvironmentObject var m: AppModel
    @State private var showAdd = false
    @State private var settingsFor: String?
    @State private var removing: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader(title: "Base Images",
                           subtitle: "Templates that sandboxes are cloned from. Install your tools once here and every new sandbox has them.") {
                    Button { showAdd = true } label: { Label("Add Base Image", systemImage: "plus") }
                        .buttonStyle(.borderedProminent)
                }

                ForEach(m.pendingEdits) { e in
                    if m.editing[e.base] == nil { pendingEditBanner(e.base) }
                }

                if m.state.bases.isEmpty {
                    Card { EmptyState(icon: "square.stack.3d.up", title: "No base images",
                                      message: "Adopt a VM you already have, or download one from the image catalog.") }
                }
                ForEach(GuestOS.allCases) { os in
                    let list = m.state.bases(for: os)
                    if !list.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: os.icon)
                            Text(os.title).font(.title3.bold())
                            if m.state.baseMode == .perOS, let d = m.state.defaultBase(for: os) {
                                Text("default: \(d)").font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.top, 6)
                        ForEach(list) { b in baseCard(b) }
                    }
                }
                if m.state.bases(for: .linux).isEmpty && !m.state.bases.isEmpty {
                    Card {
                        HStack {
                            Image(systemName: "terminal").font(.title2).foregroundStyle(.orange)
                            VStack(alignment: .leading) {
                                Text("Add a Linux base image").font(.headline)
                                Text("ARM Linux runs at native speed. Ubuntu is about a 3 GB download.").font(.callout).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Browse Linux Images") { m.section = .catalog }
                        }
                    }
                }
            }
            .padding(28)
        }
        .sheet(isPresented: $showAdd) { AddBaseSheet().environmentObject(m) }
        .sheet(item: Binding(get: { settingsFor.map { IDString(id: $0) } }, set: { settingsFor = $0?.id })) { s in
            VMSettingsSheet(name: s.id).environmentObject(m)
        }
        .confirmationDialog("Remove base image \(removing ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Stop using as base (keep VM)") { if let r = removing { remove(r, delete: false) } }
            Button("Delete VM from disk", role: .destructive) { if let r = removing { remove(r, delete: true) } }
        } message: { Text("Sandboxes and persistent VMs already cloned from it are not affected.") }
    }

    func remove(_ name: String, delete: Bool) {
        guard let t = m.tart else { return }
        m.job(delete ? "Delete \(name)" : "Unmark \(name)") { _ in try Manager.removeBase(name, deleteVM: delete, tart: t) }
    }

    func pendingEditBanner(_ base: String) -> some View {
        Card {
            HStack {
                Image(systemName: "pencil.and.list.clipboard").font(.title2).foregroundStyle(.orange)
                VStack(alignment: .leading) {
                    Text("Unapplied changes to \(base)").font(.headline)
                    Text("The edited copy has shut down. Apply it so future sandboxes use it, or throw it away.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Resume Editing") { m.beginEdit(base) }
                Button("Discard", role: .destructive) { m.discardEdit(base) }
                Button("Apply Changes") { m.applyEdit(base) }.buttonStyle(.borderedProminent)
            }
        }
    }

    func baseCard(_ b: BaseImage) -> some View {
        let vm = m.vm(b.name)
        let cfg = m.configs[b.name]
        let isDefault = m.state.isDefault(b.name)
        let editing = m.editing[b.name] != nil
        return Card {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: cfg?.isMacOS == false ? "server.rack" : "macwindow")
                    .font(.system(size: 30)).foregroundStyle(.tint).frame(width: 40)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(b.name).font(.title3.bold())
                        if isDefault { Tag(text: "DEFAULT") }
                        if m.state.isAgentCreated(b.name) { AgentTag() }
                        if vm == nil { Tag(text: "MISSING", color: .red) }
                        if editing { Tag(text: "EDITING", color: .orange) }
                    }
                    Text(b.origin.isEmpty ? "—" : b.origin).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    if let cfg {
                        Text("\(cfg.cpu) CPU · \(cfg.memoryMB / 1024) GB RAM · \(cfg.diskGB) GB disk · \(cfg.display) · \(gb(vm?.sizeGB ?? 0)) used")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                StatePill(running: vm?.running == true || editing, label: editing ? "Editing" : nil)
            }
            HStack {
                if editing {
                    Label("A copy is booted in its own window. Make your changes and shut it down, then choose Apply.", systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Button { m.beginEdit(b.name) } label: { Label("Boot & Edit", systemImage: "pencil") }
                        .help("Boots a copy of this image. Your changes only replace the base when you apply them.")
                        .disabled(vm == nil || (b.guest == .macOS && m.runningMacCount >= 2))
                    Button { m.section = m.sandboxSection(for: b.guest) } label: { Label("New Sandbox", systemImage: "play") }.disabled(vm == nil)
                }
                Spacer()
                Menu {
                    Button(m.state.baseMode == .perOS ? "Make Default \(b.guest.title) Base" : "Make Default") { try? Manager.setDefaultBase(b.name); m.reloadState() }.disabled(isDefault)
                    Button("Settings (CPU, memory, disk)…") { settingsFor = b.name }
                    Button("Duplicate as New Base…") { duplicate(b.name) }
                    Button("Create Persistent VM from This") { m.section = .persistent }
                    Divider()
                    Button("Remove…", role: .destructive) { removing = b.name }
                } label: { Label("More", systemImage: "ellipsis.circle") }
                .menuStyle(.borderlessButton).frame(width: 90)
                .disabled(editing)
            }
        }
    }

    func duplicate(_ name: String) {
        guard let t = m.tart else { return }
        let alert = NSAlert()
        alert.messageText = "Duplicate \(name)"
        alert.informativeText = "Name for the new base image:"
        let tf = NSTextField(string: "\(name)-copy"); tf.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = tf
        alert.addButton(withTitle: "Duplicate"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let new = tf.stringValue
        m.job("Duplicate \(name) → \(new)") { p in try Manager.createBase(name: new, from: name, tart: t, makeDefault: false, onProgress: p) }
    }
}

struct IDString: Identifiable { let id: String }

struct AddBaseSheet: View {
    @EnvironmentObject var m: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var mode = 0
    @State private var adopt = ""
    @State private var makeDefault = false
    @State private var ipswName = "macos-vanilla"

    var adoptable: [TartVM] {
        m.localVMs.filter { m.state.base($0.name) == nil && m.state.vm($0.name) == nil && !VMNames.isDisposable($0.name) && !$0.name.hasSuffix("-editing") }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Base Image").font(.title2.bold())
            Picker("", selection: $mode) {
                Text("Use a VM I already have").tag(0)
                Text("Download from catalog").tag(1)
                Text("Install fresh from Apple").tag(2)
            }.pickerStyle(.segmented).labelsHidden()

            switch mode {
            case 0:
                if adoptable.isEmpty {
                    Text("No unassigned local VMs found.").foregroundStyle(.secondary)
                } else {
                    Picker("VM", selection: $adopt) {
                        Text("Choose…").tag("")
                        ForEach(adoptable) { Text("\($0.name)  (\(gb($0.sizeGB)))").tag($0.name) }
                    }
                    Text("The VM is used as-is. It's never modified by sandboxes, which run on copy-on-write clones.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            case 1:
                Text("Browse macOS and Linux images, then choose **Create Base Image**.").foregroundStyle(.secondary)
                Button("Open Download Images") { m.section = .catalog; dismiss() }
            default:
                Text("Creates a pristine macOS from Apple's latest restore image (IPSW, ~20 GB). You'll finish Setup Assistant yourself by choosing **Boot & Edit**. These images don't include the guest agent, so files can't be copied in automatically. Read-only folder sharing still works.")
                    .font(.callout).foregroundStyle(.secondary)
                TextField("Name", text: $ipswName)
            }

            Toggle("Make this the default base image", isOn: $makeDefault)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(mode == 0 ? "Add" : "Create") { go() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled((mode == 0 && adopt.isEmpty) || mode == 1)
            }
        }
        .padding(22).frame(width: 520)
    }

    func go() {
        guard let t = m.tart else { return }
        if mode == 0 {
            do { try Manager.adoptBase(adopt, tart: t, makeDefault: makeDefault); m.reloadState() } catch { m.fail(error) }
        } else if mode == 2 {
            let n = ipswName, d = makeDefault
            m.job("Install macOS from Apple → \(n)") { p in try Manager.createBase(name: n, from: "ipsw:latest", tart: t, makeDefault: d, onProgress: p) }
        }
        dismiss()
    }
}

struct VMSettingsSheet: View {
    @EnvironmentObject var m: AppModel
    @Environment(\.dismiss) var dismiss
    let name: String
    @State private var cpu = 4
    @State private var memGB = 8
    @State private var disk = 50
    @State private var minDisk = 50
    @State private var display = "1440x900"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Settings: \(name)").font(.title2.bold())
            Form {
                Stepper("CPUs: \(cpu)", value: $cpu, in: 1...ProcessInfo.processInfo.processorCount)
                Stepper("Memory: \(memGB) GB", value: $memGB, in: 2...max(2, Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824)))
                Stepper("Disk: \(disk) GB", value: $disk, in: minDisk...2000, step: 10)
                TextField("Display (e.g. 1920x1080)", text: $display)
            }
            Text("Disks can only grow. Changes apply the next time the VM boots, and to sandboxes cloned from it.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { save() }.buttonStyle(.borderedProminent).disabled(m.vm(name)?.running == true)
            }
        }
        .padding(22).frame(width: 420)
        .onAppear {
            if let c = m.configs[name] ?? (try? m.tart?.get(name)) {
                cpu = c.cpu; memGB = max(2, c.memoryMB / 1024); disk = c.diskGB; minDisk = c.diskGB; display = c.display
            }
        }
    }

    func save() {
        guard let t = m.tart else { return }
        let s = Tart.Settings(cpu: cpu, memoryMB: memGB * 1024, diskGB: disk > minDisk ? disk : nil, display: display)
        let n = name
        m.job("Update \(n) settings") { _ in try t.set(n, s) } then: { m.configs[n] = nil }
        dismiss()
    }
}
