import SwiftUI
import EnclaveCore

/// First-run setup: works on a Mac that has never had tart installed.
struct OnboardingView: View {
    @EnvironmentObject var m: AppModel
    @State private var step = 0
    @State private var installing = false
    @State private var installLog = ""
    @State private var baseChoice = 0          // 0 adopt existing, 1 download
    @State private var adopt = ""
    @State private var repoID = ""
    @State private var tag = "latest"
    @State private var baseName = ""
    @State private var baseJob: Job?
    @State private var trustNeeded: [String]?

    let steps = ["Welcome", "Engine", "Network", "Base image", "Command line"]

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                Label("Enclave", systemImage: "shield.lefthalf.filled").font(.title2.bold()).padding(.bottom, 20)
                ForEach(steps.indices, id: \.self) { i in
                    HStack {
                        Image(systemName: i < step ? "checkmark.circle.fill" : i == step ? "circle.inset.filled" : "circle")
                            .foregroundStyle(i <= step ? Color.accentColor : .secondary)
                        Text(steps[i]).foregroundStyle(i == step ? .primary : .secondary)
                    }
                }
                Spacer()
                if !m.state.bases.isEmpty && m.tart != nil {
                    Button("Skip setup") { finish() }.buttonStyle(.link)
                }
            }
            .padding(28).frame(width: 220, alignment: .leading)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(.quaternary.opacity(0.3))

            VStack(alignment: .leading, spacing: 18) {
                Group {
                    switch step {
                    case 0: welcome
                    case 1: engine
                    case 2: network
                    case 3: base
                    default: cli
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                HStack {
                    if step > 0 { Button("Back") { step -= 1 } }
                    Spacer()
                    Button(step == steps.count - 1 ? "Finish" : "Continue") {
                        if step == steps.count - 1 { finish() } else { step += 1 }
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(!canContinue)
                }
            }
            .padding(36)
        }
        .onAppear { m.loadCatalog() }
        .onReceive(NotificationCenter.default.publisher(for: .init("snapStep"))) { n in step = n.object as? Int ?? step }
    }

    var canContinue: Bool {
        switch step {
        case 1: return m.tart != nil
        case 3: return !m.state.bases.isEmpty
        default: return true
        }
    }

    func finish() {
        Store.mutate { $0.onboarded = true }
        m.reloadState()
        m.showOnboarding = false
        m.refresh()
    }

    var welcome: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Welcome to Enclave").font(.largeTitle.bold())
            Text("Disposable and persistent virtual machines for your Mac, built on open tooling: Apple's Virtualization.framework, driven by Tart.")
                .font(.title3).foregroundStyle(.secondary)
            feature("shield.lefthalf.filled", "Sandboxes", "Clone a clean macOS in about a second. Everything is deleted when it shuts down.")
            feature("square.stack.3d.up", "Base images", "Install your tools once. Every sandbox starts from that image.")
            feature("desktopcomputer", "Persistent VMs", "Long-lived VMs with per-folder access you control.")
            feature("terminal", "Same thing from the shell", "The `sandbox` command shares everything with this app.")
        }
    }

    func feature(_ icon: String, _ t: String, _ d: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.title2).foregroundStyle(.tint).frame(width: 30)
            VStack(alignment: .leading) { Text(t).font(.headline); Text(d).foregroundStyle(.secondary) }
        }
    }

    var engine: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Install the VM engine").font(.largeTitle.bold())
            if m.tart != nil {
                Label("tart \(m.tartVersion) is installed", systemImage: "checkmark.seal.fill").font(.title3).foregroundStyle(.green)
                Text(m.tart!.path).font(.caption.monospaced()).foregroundStyle(.secondary)
            } else {
                Text("Enclave uses **Tart** (source-available, Fair Source license) to run VMs with Apple's Virtualization.framework, and **Softnet** to isolate their network.")
                HStack {
                    if Installer.brewPath != nil {
                        Button("Install with Homebrew") { installBrew(approved: false) }.buttonStyle(.borderedProminent)
                    }
                    Button("Download from GitHub") { installDirect() }
                }
                .disabled(installing)
                if installing { ProgressView().controlSize(.small) }
                Text(installLog).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(4)
                Text("Homebrew installs both tools from the openai/tools tap. The GitHub download installs tart only, checks it against the release's SHA-256 checksum, and keeps it inside Enclave's own folder.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .alert("Allow Homebrew to trust openai/tools?", isPresented: Binding(get: { trustNeeded != nil }, set: { if !$0 { trustNeeded = nil } })) {
            Button("Trust & Install") { trustNeeded = nil; installBrew(approved: true) }
            Button("Copy Commands to Run Myself") {
                copyToPasteboard(Installer.manualCommands)
                m.flash("Copied. Paste into Terminal, then come back and click Continue")
                trustNeeded = nil
            }
            Button("Cancel", role: .cancel) { trustNeeded = nil }
        } message: {
            Text("""
            Homebrew only installs software from third-party taps you've explicitly trusted. Enclave needs \((trustNeeded ?? []).joined(separator: " and ")), published by the Tart maintainers.

            "Trust & Install" runs:
            \(Installer.trustCommand)
            brew install \(Installer.brewFormulae.joined(separator: " "))

            Only these two formulae are trusted, not the whole tap. Afterwards macOS asks for your password once, to enable Softnet network isolation.
            """)
        }
    }

    func installBrew(approved: Bool) {
        installing = true
        Task.detached {
            var needTrust: [String]?
            do {
                try Installer.installWithBrew(trustApproved: approved) { l in Task { @MainActor in installLog = l } }
            } catch let e as Installer.TrustRequired {
                needTrust = e.formulae
            } catch { await MainActor.run { m.fail(error) } }
            let pending = needTrust
            await MainActor.run {
                installing = false; m.locateTart(); m.refresh()
                if let pending { trustNeeded = pending; installLog = "Waiting for your permission to trust \(pending.joined(separator: ", "))" }
                else if m.tart != nil && Softnet.locate() != nil && !Softnet.isReady {
                    installLog = "Installed. Enabling Softnet (macOS will ask for your password)…"
                    m.enableSoftnet()
                }
            }
        }
    }

    func installDirect() {
        installing = true
        Task {
            do { try await Installer.installDirect { _, l in Task { @MainActor in installLog = l } } } catch { m.fail(error) }
            installing = false; m.locateTart(); m.refresh()
        }
    }

    var network: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Network isolation").font(.largeTitle.bold())
            Text("Sandboxes get **internet only** by default: they can browse and download, but your home network (router, printers, NAS) and other VMs are blocked. Tick a box to go **offline**, or to allow **full network access** when you need it.")
            if m.softnetReady {
                Label("Softnet is ready", systemImage: "checkmark.seal.fill").foregroundStyle(.green).font(.title3)
            } else if Softnet.locate() == nil {
                Text("Softnet isn't installed. It comes with Tart from Homebrew (`brew install openai/tools/softnet`). Until then, sandboxes can only use full network access.")
                    .foregroundStyle(.secondary)
            } else {
                Button("Enable Softnet…") { m.enableSoftnet() }.buttonStyle(.borderedProminent)
                Text("macOS will ask for your password once. This makes softnet setuid root, the same change tart makes on first use in a terminal.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("Default for new sandboxes").font(.headline).padding(.top, 8)
            NetworkPicker(mode: Binding(get: { m.state.sandbox.network },
                                        set: { v in Store.mutate { $0.sandbox.network = v }; m.reloadState() }))
                .frame(maxWidth: 560, alignment: .leading)
        }
    }

    var adoptable: [TartVM] { m.localVMs.filter { !VMNames.isDisposable($0.name) && !$0.name.hasSuffix("-editing") } }
    var selectedRepo: CatalogRepo? { m.catalog?.repos.first { $0.id == repoID } }

    var base: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Choose a base image").font(.largeTitle.bold())
            Text("Sandboxes are cloned from it. Set it up once (developer tools, apps, settings) and every sandbox starts that way.")
                .foregroundStyle(.secondary)
            if !m.state.bases.isEmpty {
                Label("Base image ready: \(m.state.bases.map(\.name).joined(separator: ", "))", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
            }
            Picker("", selection: $baseChoice) {
                Text("Use a VM already on this Mac").tag(0)
                Text("Download a new one").tag(1)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 420)
                .onAppear { if adoptable.isEmpty { baseChoice = 1 } }

            if baseChoice == 0 {
                if adoptable.isEmpty {
                    Text("No VMs found on this Mac.").foregroundStyle(.secondary)
                } else {
                    ForEach(adoptable) { v in
                        HStack {
                            Image(systemName: m.state.base(v.name) != nil ? "checkmark.circle.fill" : "macwindow")
                                .foregroundStyle(m.state.base(v.name) != nil ? .green : .secondary)
                            Text(v.name).font(.headline)
                            Text(gb(v.sizeGB)).foregroundStyle(.secondary)
                            Spacer()
                            if m.state.base(v.name) == nil {
                                Button("Use as Base") {
                                    guard let t = m.tart else { return }
                                    do { try Manager.adoptBase(v.name, tart: t); m.reloadState() } catch { m.fail(error) }
                                }
                            } else if m.state.isDefault(v.name) { Tag(text: "DEFAULT") }
                        }
                    }
                }
            } else {
                if let c = m.catalog {
                    Picker("Image", selection: $repoID) {
                        Text("Choose…").tag("")
                        ForEach(c.repos.filter { $0.flavor != "xcode" }) { r in Text("\(r.title) · \(r.flavor)").tag(r.id) }
                    }.frame(width: 420)
                    .onAppear { if repoID.isEmpty, let r = CatalogService.recommended(c) { repoID = r.id; baseName = "\(r.release)-base" } }
                    .onChange(of: repoID) { _, id in if let r = c.repos.first(where: { $0.id == id }) { baseName = "\(r.release)-\(r.flavor)"; tag = "latest" } }
                    if let r = selectedRepo {
                        Text(r.summary).font(.caption).foregroundStyle(.secondary)
                        HStack(spacing: 16) {
                            Picker("Version", selection: $tag) { ForEach(r.tags, id: \.self) { Text($0).tag($0) } }.frame(width: 260)
                            ImageSizeLabel(repo: r.repo, tag: tag)
                        }
                    }
                    TextField("Base image name", text: $baseName).frame(width: 300)
                    Button("Download & Create") { createBase() }.buttonStyle(.borderedProminent)
                        .disabled(selectedRepo == nil || baseName.isEmpty || (baseJob != nil && baseJob?.finished == false))
                    if let j = baseJob { JobRow(job: j).frame(maxWidth: 480) }
                    Text("Cirrus Labs images log in as admin / admin. macOS images are 25–35 GB.").font(.caption).foregroundStyle(.secondary)
                } else {
                    ProgressView("Loading available images…")
                }
            }
        }
    }

    func createBase() {
        guard let t = m.tart, let r = selectedRepo else { return }
        let n = baseName, ref = r.ref(tag)
        do { try VMNames.validate(n) } catch { m.fail(error); return }
        baseJob = m.job("Base image \(n)") { p in try Manager.createBase(name: n, from: ref, tart: t, makeDefault: true, onProgress: p) }
    }

    var cli: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Command line").font(.largeTitle.bold())
            Text("`sandbox` gives you everything from the terminal: `sandbox` for a disposable VM, `sandbox vm start dev`, `sandbox prune`, and more.")
            Button("Install `sandbox` command") {
                guard let cli = m.bundledCLI else { m.alert = "This build has no bundled CLI. Build with scripts/build-app.sh."; return }
                do { try Installer.installCLI(from: cli); m.flash("Installed /usr/local/bin/sandbox") } catch { m.fail(error) }
            }
            .buttonStyle(.borderedProminent)
            if let p = Installer.cliInstalledPath() { Label("Installed at \(p)", systemImage: "checkmark.seal.fill").foregroundStyle(.green) }
            Text("You can also do this later from the Command Line page.").font(.caption).foregroundStyle(.secondary)
        }
    }
}
