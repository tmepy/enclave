import SwiftUI
import UniformTypeIdentifiers
import EnclaveCore

/// Sandbox launcher. `os == nil` is the unified page (single base mode);
/// otherwise it's the macOS or Linux page (split mode).
struct SandboxesView: View {
    @EnvironmentObject var m: AppModel
    let os: GuestOS?

    @State private var base = ""
    @State private var readOnly: [FolderShare] = []
    @State private var send: [SendItem] = []
    @State private var network: NetworkMode = .softnet
    @State private var clipboard = false
    @State private var audio = false
    @State private var customResources = false
    @State private var cpu = 4
    @State private var memoryGB = 8
    @State private var loaded = false
    @State private var useTerminal = false
    @State private var showWindow = true

    var bases: [BaseImage] { os.map { m.state.bases(for: $0) } ?? m.state.bases }
    var guest: GuestOS { os ?? m.guest(of: base) }
    var live: [LiveSandbox] { m.sandboxes.filter { os == nil || $0.runner.guest == os } }
    var external: [LiveSession] { m.externalSandboxes.filter { os == nil || m.guest(of: $0.base) == os } }
    var macLimitHit: Bool { guest == .macOS && m.runningMacCount >= 2 }

    var title: String { os.map { "\($0.title) Sandboxes" } ?? "Sandboxes" }
    var subtitle: String {
        switch os {
        case .macOS?: return "Disposable macOS. Cloned from a base image in about a second, deleted completely when you shut it down."
        case .linux?: return "Disposable ARM Linux at native speed. Same rules: nothing survives shutdown."
        case nil: return "Disposable macOS or ARM Linux. Cloned from a base image in about a second, deleted completely when you shut it down."
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                PageHeader(title: title, subtitle: subtitle)

                if !live.isEmpty || !external.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Running").font(.title3.bold())
                        ForEach(live) { LiveSandboxRow(s: $0) }
                        ForEach(external) { ExternalSandboxRow(s: $0) }
                    }
                }

                if bases.isEmpty { noBase } else { launcher }
            }
            .padding(28)
        }
        .onAppear(perform: load)
    }

    var noBase: some View {
        Card {
            EmptyState(icon: os?.icon ?? "square.stack.3d.up.slash",
                       title: "No \(os?.title ?? "") base image yet",
                       message: os == .linux
                           ? "Download an ARM Linux image (Ubuntu, Debian, Fedora) and make it a base image. Ubuntu is about 3 GB."
                           : "Sandboxes are cloned from a base image. Create or adopt one first.")
            HStack {
                Spacer()
                Button("Download Images") { m.section = .catalog }.buttonStyle(.borderedProminent)
                Button("Base Images") { m.section = .bases }
                Spacer()
            }
        }
    }

    func load() {
        guard !loaded else { return }
        loaded = true
        base = m.defaultBase(for: os) ?? bases.first?.name ?? ""
        network = m.state.sandbox.network
        clipboard = m.state.sandbox.clipboard
        audio = m.state.sandbox.audio
        applyAccessDefaults()
    }

    /// Linux server images have no desktop: a Mac terminal beats the VM console.
    func applyAccessDefaults() {
        useTerminal = guest == .linux
        showWindow = guest == .macOS
    }

    var defaultDestination: String {
        m.state.sandbox.sendDestination == "~/Desktop" ? guest.defaultDestination : m.state.sandbox.sendDestination
    }

    var launcher: some View {
        Card {
            HStack {
                Text("New sandbox").font(.title3.bold())
                if os == nil, !base.isEmpty { OSBadge(os: guest) }
                Spacer()
                Picker("Clone from", selection: $base) {
                    if os == nil {
                        ForEach(GuestOS.allCases) { g in
                            let list = m.state.bases(for: g)
                            if !list.isEmpty {
                                SwiftUI.Section(g.title) {
                                    ForEach(list) { b in Text(b.name + (m.state.isDefault(b.name) ? " (default)" : "")).tag(b.name) }
                                }
                            }
                        }
                    } else {
                        ForEach(bases) { b in Text(b.name + (m.state.isDefault(b.name) ? " (default)" : "")).tag(b.name) }
                    }
                }
                .frame(width: 320)
            }
            Divider()

            Grid(alignment: .topLeading, horizontalSpacing: 24, verticalSpacing: 18) {
                GridRow {
                    label("Read-only folders", "eye", "Appear at \(guest.sharesPath). The sandbox can read them but can't change them.")
                    ShareList(shares: $readOnly, allowReadWrite: false)
                }
                GridRow {
                    label("Copy in", "doc.on.doc", "Copied into the sandbox once it boots. Your originals are never exposed.")
                    sendList
                }
                GridRow {
                    label("Open with", "macwindow.and.cursorarrow", "How you get into the sandbox once it boots.")
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("Shell in Mac Terminal", isOn: $useTerminal)
                        Toggle("VM window", isOn: $showWindow)
                        Text(guest == .linux
                             ? "Recommended for Linux: Terminal only. Server images have no desktop, and Terminal gives you copy/paste, scrollback and no login (via the guest agent)."
                             : "The window shows the macOS desktop. Terminal opens a shell as admin without logging in.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if !useTerminal && !showWindow {
                            Text("Neither is selected: the sandbox runs in the background. Use Open in Terminal on it later.")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
                GridRow {
                    label("Network", "network", "")
                    NetworkPicker(mode: $network)
                }
                GridRow {
                    label("Host links", "link", "Each one is a channel between the sandbox and your Mac. All are off by default.")
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("Shared clipboard", isOn: $clipboard)
                        Toggle("Audio", isOn: $audio)
                        Text("Physical USB devices from your Mac are never passed through to VMs.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                GridRow {
                    label("Resources", "cpu", "")
                    VStack(alignment: .leading) {
                        Toggle("Override base image resources", isOn: $customResources)
                        if customResources {
                            Stepper("CPUs: \(cpu)", value: $cpu, in: 1...ProcessInfo.processInfo.processorCount)
                            Stepper("Memory: \(memoryGB) GB", value: $memoryGB, in: 1...max(2, Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824) - 4))
                        }
                    }
                }
            }

            Divider()
            HStack {
                if macLimitHit {
                    Label("macOS allows only 2 macOS VMs at once. Stop one first.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).font(.callout)
                }
                Spacer()
                Button("Save as defaults") {
                    Store.mutate { $0.sandbox.network = network; $0.sandbox.clipboard = clipboard; $0.sandbox.audio = audio }
                    m.reloadState(); m.flash("Sandbox defaults saved")
                }
                Button { launch() } label: {
                    Label("Launch \(guest.title) Sandbox", systemImage: "play.fill").padding(.horizontal, 8)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(base.isEmpty || macLimitHit || m.editing[base] != nil)
            }
        }
    }

    var sendList: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach($send) { $item in
                HStack {
                    Image(systemName: "doc.fill").foregroundStyle(.secondary)
                    Text(URL(fileURLWithPath: item.source).lastPathComponent).lineLimit(1)
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    TextField("Destination in sandbox", text: $item.destination).frame(width: 180)
                    Spacer()
                    Button { send.removeAll { $0.id == item.id } } label: { Image(systemName: "minus.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.red)
                }
            }
            Button {
                for u in Panels.pick(folders: true, files: true, prompt: "Copy In") {
                    send.append(SendItem(source: u.path, destination: defaultDestination))
                }
            } label: { Label("Add files or folders…", systemImage: "plus") }
            Text("Uses the Tart guest agent (included in Cirrus Labs base, Xcode and Linux images). Without it, files appear read-only in \(guest.sharesPath)/enclave-inbox.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            let dest = defaultDestination
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { Task { @MainActor in send.append(SendItem(source: url.path, destination: dest)) } }
                }
            }
            return true
        }
        .onChange(of: guest) { _, _ in applyAccessDefaults() }
        .onChange(of: base) { _, _ in
            // Keep untouched destinations sensible when switching between macOS and Linux bases.
            for i in send.indices where ["~/Desktop", "~"].contains(send[i].destination) { send[i].destination = defaultDestination }
        }
    }

    func label(_ t: String, _ icon: String, _ help: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(t, systemImage: icon).font(.headline)
            if !help.isEmpty { Text(help).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(width: 200, alignment: .leading)
    }

    func launch() {
        var r = SandboxRequest(base: base)
        r.readOnlyFolders = readOnly.filter(\.enabled).map(\.path)
        r.send = send
        r.network = network
        r.clipboard = clipboard
        r.audio = audio
        if customResources { r.cpu = cpu; r.memoryMB = memoryGB * 1024 }
        r.openTerminal = useTerminal
        r.graphics = showWindow
        m.requestLaunch(r)
        if m.pendingLaunch == nil { send = [] }   // keep the list if the Softnet prompt is still open
    }
}

/// A sandbox started outside this app: by an AI agent through the MCP
/// server, or from the `sandbox` CLI.
struct ExternalSandboxRow: View {
    @EnvironmentObject var m: AppModel
    let s: LiveSession
    @State private var confirmStop = false

    var running: Bool { m.vm(s.vmName)?.running == true }
    var details: String {
        var parts = ["from \(s.base)"]
        if let n = s.network { parts.append(n.title) }
        if let e = s.expires { parts.append("auto-destroys \(e.formatted(date: .omitted, time: .shortened))") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Card {
            HStack(spacing: 12) {
                Image(systemName: m.guest(of: s.base).icon).font(.title2).foregroundStyle(.tint).frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(s.vmName).font(.headline)
                        if s.createdByAgent { AgentTag() } else { Tag(text: "CLI", color: .secondary) }
                    }
                    if s.createdByAgent, let p = s.purpose {
                        Text("“\(p)”").font(.callout).lineLimit(1).truncationMode(.tail)
                    }
                    Text(details).font(.caption).foregroundStyle(.secondary)
                }
                StatePill(running: running, label: running ? "Running" : "Stopping")
                Spacer()
                Button { m.openTerminal(s.vmName) } label: { Label("Open in Terminal", systemImage: "apple.terminal") }
                    .disabled(!running)
                    .help("Opens a shell inside the sandbox as admin, without logging in")
                Button(role: .destructive) { confirmStop = true } label: { Label("Shut Down & Destroy", systemImage: "trash") }
                    .buttonStyle(.borderedProminent).tint(.red).disabled(!running)
            }
        }
        .confirmationDialog("Shut down and destroy \(s.vmName)?", isPresented: $confirmStop) {
            Button("Shut Down & Destroy", role: .destructive) { m.stopExternalSandbox(s) }
        } message: {
            Text(s.createdByAgent ? "An AI agent created this sandbox and may still be using it. Everything inside it is deleted."
                                  : "Everything inside it is deleted.")
        }
    }
}

struct LiveSandboxRow: View {
    @EnvironmentObject var m: AppModel
    @ObservedObject var s: LiveSandbox
    @State private var targeted = false
    @State private var showLog = false

    var dest: String {
        m.state.sandbox.sendDestination == "~/Desktop" ? s.runner.guest.defaultDestination : m.state.sandbox.sendDestination
    }

    var body: some View {
        Card {
            HStack(spacing: 12) {
                Image(systemName: s.runner.guest.icon).font(.title2).foregroundStyle(.tint).frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(s.vmName.isEmpty ? "Starting…" : s.vmName).font(.headline)
                    Text("from \(s.runner.request.base) · \(s.runner.request.network.title)").font(.caption).foregroundStyle(.secondary)
                }
                StatePill(running: s.phase == "Running", label: s.phase)
                Spacer()
                Button { showLog.toggle() } label: { Image(systemName: "text.alignleft") }.help("Log")
                    .popover(isPresented: $showLog) {
                        ScrollView { Text(s.log.joined(separator: "\n")).font(.caption.monospaced()).textSelection(.enabled).padding() }
                            .frame(width: 420, height: 240)
                    }
                Button { m.openTerminal(s.vmName) } label: { Label("Open in Terminal", systemImage: "apple.terminal") }
                    .disabled(s.vmName.isEmpty)
                    .help("Opens a shell inside the sandbox as admin, without logging in")
                Button("Send Files…") {
                    let urls = Panels.pick(folders: true, files: true, prompt: "Send")
                    if !urls.isEmpty { m.send(urls, to: s.vmName, destination: dest, live: s) }
                }
                .disabled(s.vmName.isEmpty)
                Button(role: .destructive) { m.destroySandbox(s) } label: { Label("Shut Down & Destroy", systemImage: "trash") }
                    .buttonStyle(.borderedProminent).tint(.red)
            }
            Text("Drop files here to copy them to \(dest) in the sandbox.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: targeted ? 2 : 0))
        .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
            let d = dest
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { Task { @MainActor in m.send([url], to: s.vmName, destination: d, live: s) } }
                }
            }
            return true
        }
    }
}
