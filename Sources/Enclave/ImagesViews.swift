import SwiftUI
import EnclaveCore

struct LibraryView: View {
    @EnvironmentObject var m: AppModel
    @State private var confirmPrune = false
    @State private var deleting: TartVM?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader(title: "Installed & Storage",
                           subtitle: "Everything tart keeps on disk, and what you can safely clear.") {
                    Button { m.loadStorage() } label: { Label("Recalculate", systemImage: "arrow.clockwise") }
                        .disabled(m.storageLoading)
                }
                storageCard
                Card {
                    Text("Images & VMs").font(.title3.bold())
                    Text("Clones share data with what they were cloned from (APFS copy-on-write), so these sizes overlap and add up to more than the real total above. A clone only uses new space for what changes inside it.")
                        .font(.caption).foregroundStyle(.secondary)
                    Table(m.vms) {
                        TableColumn("Name") { v in
                            Text(v.name).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        }
                        TableColumn("Role") { v in roleTag(Manager.role(of: v, state: m.state)) }.width(170)
                        TableColumn("State") { v in StatePill(running: v.running, label: v.isLocal ? nil : "Cached") }.width(100)
                        TableColumn("Size") { v in
                            let real = m.storage?.perVM[v.name]
                            Text(real.map(Storage.format) ?? gb(v.sizeGB)).monospacedDigit()
                        }.width(80)
                        TableColumn("") { v in
                            Button(role: .destructive) { deleting = v } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless).disabled(v.running)
                        }.width(30)
                    }
                    .frame(minHeight: 260)
                }
            }
            .padding(28)
        }
        .onAppear { if m.storage == nil { m.loadStorage() } }
        .confirmationDialog("Delete \(deleting?.name ?? "")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete", role: .destructive) { if let d = deleting { delete(d) } }
        } message: {
            Text(deleting?.isLocal == true ? "This VM and all its data will be removed permanently." : "The downloaded image is removed from the cache. VMs created from it keep working.")
        }
    }

    func roleTag(_ r: String) -> some View {
        let color: Color = r.hasPrefix("Base") ? .blue : r.hasPrefix("Persistent") ? .purple : r.hasPrefix("Sandbox") ? .orange : r.hasPrefix("Download") ? .teal : .secondary
        return Tag(text: r, color: color)
    }

    func delete(_ v: TartVM) {
        guard let t = m.tart else { return }
        let name = v.name
        m.job("Delete \(name)") { _ in
            try t.delete(name)
            Store.mutate { s in
                s.forget(base: name)
                s.persistent.removeAll { $0.name == name }
            }
        } then: { m.loadStorage() }
    }

    var storageCard: some View {
        Card {
            HStack {
                Text("Disk usage").font(.title3.bold())
                if m.storageLoading { ProgressView().controlSize(.small) }
                Spacer()
                if let s = m.storage { Text("\(Storage.format(s.freeBytes)) free").foregroundStyle(.secondary) }
            }
            if let s = m.storage {
                let parts: [(String, Int64, Color)] = [("VMs", s.vmsBytes, .blue), ("Download cache", s.ociCacheBytes, .teal),
                                                       ("Apple IPSWs", s.ipswCacheBytes, .indigo), ("Temporary", s.tmpBytes + s.stagingBytes, .orange)]
                GeometryReader { g in
                    HStack(spacing: 2) {
                        ForEach(parts, id: \.0) { p in
                            if p.1 > 0 { Rectangle().fill(p.2.gradient).frame(width: max(3, g.size.width * CGFloat(p.1) / CGFloat(max(s.total, 1)))) }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                }
                .frame(height: 14)
                HStack(spacing: 18) {
                    ForEach(parts, id: \.0) { p in
                        HStack(spacing: 6) {
                            Circle().fill(p.2).frame(width: 8, height: 8)
                            Text(p.0).foregroundStyle(.secondary)
                            Text(Storage.format(p.1)).monospacedDigit()
                        }.font(.callout)
                    }
                }
            }
            Divider()
            HStack(spacing: 10) {
                Menu {
                    Button("Clear entire download cache…") { confirmPrune = true }
                    Button("Remove downloads unused for 7 days") { prune(.olderThan(days: 7)) }
                    Button("Remove downloads unused for 30 days") { prune(.olderThan(days: 30)) }
                    Button("Shrink cache to 50 GB") { prune(.budget(gb: 50)) }
                } label: { Label("Prune Images", systemImage: "scissors") } primaryAction: { confirmPrune = true }
                .fixedSize()
                Button { cleanup() } label: { Label("Clean Up Leftovers", systemImage: "sparkles") }
                    .help("Deletes orphaned sandboxes, stale temp files and staging copies")
                Spacer()
                Text("Pruning removes downloaded images only. Your VMs and base images stay. Bases cloned from a download share its data, so pruning often frees less than shown.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .confirmationDialog("Clear tart's entire download cache?", isPresented: $confirmPrune) {
            Button("Clear Cache", role: .destructive) { prune(.all) }
        } message: { Text("You'll need to download images again to create new bases from them. Existing VMs aren't affected.") }
    }

    func prune(_ mode: Tart.PruneMode) {
        guard let t = m.tart else { return }
        let before = m.storage?.total ?? 0
        m.job("Prune image cache") { _ in try t.pruneCaches(mode) } then: {
            Task.detached {
                let r = Storage.report()
                await MainActor.run { m.storage = r; m.flash("Freed \(Storage.format(max(0, before - r.total)))") }
            }
        }
    }

    func cleanup() {
        guard let t = m.tart else { return }
        m.job("Clean up leftovers") { p in
            let removed = Cleanup.reap(tart: t)
            let tmp = Cleanup.clearTartTmp()
            p(nil, "Removed \(removed.count) sandbox(es), \(tmp) temp item(s)")
        } then: { m.loadStorage() }
    }
}

// MARK: - Catalog

struct CatalogView: View {
    @EnvironmentObject var m: AppModel
    @State private var filter = "macOS"
    @State private var creating: (repo: CatalogRepo, tag: String, asBase: Bool)?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader(title: "Download Images",
                           subtitle: "Pulled live from the image registry, so new macOS releases appear here on their own.") {
                    HStack {
                        if let c = m.catalog {
                            Text("Updated \(c.fetched.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary)
                        }
                        Button { m.loadCatalog(force: true) } label: { Label("Check for New Images", systemImage: "arrow.clockwise") }
                            .disabled(m.catalogLoading)
                    }
                }
                Picker("", selection: $filter) {
                    Text("macOS").tag("macOS"); Text("Linux (ARM, native)").tag("Linux"); Text("Apple restore images").tag("ipsw")
                }.pickerStyle(.segmented).labelsHidden().frame(width: 420)

                if m.catalogLoading && m.catalog == nil {
                    ProgressView("Fetching catalog…").frame(maxWidth: .infinity, minHeight: 200)
                }
                if let c = m.catalog {
                    ForEach(c.errors, id: \.self) { e in Label(e, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption) }
                    if filter == "ipsw" { ipswList(c) } else { repoGrid(filter == "macOS" ? c.macOS : c.linux) }
                }
            }
            .padding(28)
        }
        .onAppear { m.loadCatalog() }
        .sheet(isPresented: Binding(get: { creating != nil }, set: { if !$0 { creating = nil } })) {
            if let c = creating { CreateFromImageSheet(repo: c.repo, tag: c.tag, asBase: c.asBase).environmentObject(m) }
        }
    }

    func repoGrid(_ repos: [CatalogRepo]) -> some View {
        let groups = Dictionary(grouping: repos, by: \.release)
        let order = repos.map(\.release).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        return VStack(alignment: .leading, spacing: 22) {
            ForEach(order, id: \.self) { rel in
                VStack(alignment: .leading, spacing: 10) {
                    Text(groups[rel]?.first?.title ?? rel).font(.title2.bold())
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 14)], spacing: 14) {
                        ForEach(groups[rel] ?? []) { r in RepoCard(repo: r, onCreate: { tag, base in creating = (r, tag, base) }) }
                    }
                }
            }
        }
    }

    func ipswList(_ c: Catalog) -> some View {
        Card {
            Text("Official macOS restore images from Apple. Installing one gives a completely vanilla macOS. You then finish Setup Assistant in the VM window.")
                .font(.callout).foregroundStyle(.secondary)
            ForEach(c.ipsws) { i in
                HStack {
                    Image(systemName: "apple.logo")
                    VStack(alignment: .leading) {
                        Text("macOS \(i.version)").font(.headline)
                        Text("\(i.build) · \(Storage.format(i.sizeBytes)) · released \(i.released)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Create Base Image") { createIPSW(i) }
                }
                Divider()
            }
        }
    }

    func createIPSW(_ i: IPSWEntry) {
        guard let t = m.tart else { return }
        let name = "macos-\(i.version.replacingOccurrences(of: ".", with: "-"))-vanilla"
        let url = i.url
        m.job("Install macOS \(i.version) → \(name)") { p in try Manager.createBase(name: name, from: "ipsw:\(url)", tart: t, makeDefault: false, onProgress: p) }
        m.flash("Downloading macOS \(i.version). Follow progress in Activity.")
    }
}

struct RepoCard: View {
    @EnvironmentObject var m: AppModel
    let repo: CatalogRepo
    var onCreate: (String, Bool) -> Void
    @State private var tag = "latest"
    @State private var confirmRedownload = false

    var ref: String { repo.ref(tag) }
    var downloaded: Bool { m.vms.contains { !$0.isLocal && $0.name == ref } }
    var users: [String] { Manager.users(of: ref, state: m.state) }

    var body: some View {
        Card {
            HStack {
                Text(repo.flavor.capitalized).font(.headline)
                if repo.flavor == "base" { Tag(text: "RECOMMENDED", color: .green) }
                Spacer()
                if downloaded { Tag(text: "ALREADY DOWNLOADED", color: .teal) }
                else if !users.isEmpty { Tag(text: "IN USE", color: .blue) }
            }
            Text(repo.summary).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Picker("Version", selection: $tag) { ForEach(repo.tags, id: \.self) { Text($0).tag($0) } }
            Text(ref).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            if downloaded || !users.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    if downloaded {
                        Label("This image is already on your Mac. Creating a base image or VM from it reuses your download, so it takes almost no extra space.",
                              systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.teal)
                    }
                    if !users.isEmpty {
                        Label("Used by: \(users.joined(separator: ", "))", systemImage: "square.stack.3d.up").foregroundStyle(.secondary)
                    }
                }
                .font(.caption).fixedSize(horizontal: false, vertical: true)
            } else {
                ImageSizeLabel(repo: repo.repo, tag: tag)
            }
            HStack {
                if downloaded {
                    Button { confirmRedownload = true } label: { Label("Download Again", systemImage: "arrow.clockwise") }
                        .help("Only fetches data if a newer version of this tag was published")
                } else {
                    Button { pull() } label: { Label("Download", systemImage: "arrow.down.circle") }
                }
                Spacer()
                Menu(downloaded || !users.isEmpty ? "Create Copy…" : "Create…") {
                    Button("Base Image (for sandboxes)") { onCreate(tag, true) }
                    Button("Persistent VM") { onCreate(tag, false) }
                }.fixedSize()
            }
        }
        .confirmationDialog("Download \(ref) again?", isPresented: $confirmRedownload) {
            Button("Download Again") { pull() }
        } message: {
            Text("You already have this image. Downloading again only fetches data if a newer version of \"\(tag)\" was published, and that new data takes extra space. To get another VM from it, use Create Copy instead: it costs almost nothing.")
        }
    }

    func pull() {
        guard let t = m.tart else { return }
        let r = ref
        m.job("Download \(r)") { p in try t.pull(r, onProgress: p) }
    }
}

struct CreateFromImageSheet: View {
    @EnvironmentObject var m: AppModel
    @Environment(\.dismiss) var dismiss
    let repo: CatalogRepo, tag: String, asBase: Bool
    @State private var name = ""
    @State private var makeDefault = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(asBase ? "New Base Image" : "New Persistent VM").font(.title2.bold())
            Text(repo.ref(tag)).font(.callout.monospaced()).foregroundStyle(.secondary)
            if m.vms.contains(where: { !$0.isLocal && $0.name == repo.ref(tag) }) {
                Label("Already downloaded: this copy is cloned from it and uses almost no extra space.", systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(.teal)
            } else {
                ImageSizeLabel(repo: repo.repo, tag: tag)
            }
            TextField("Name", text: $name)
            if asBase { Toggle("Make default for new sandboxes", isOn: $makeDefault) }
            Text("Login: \(repo.credentials). Large images take a while to download. Progress is shown under Activity.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") { create() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(name.isEmpty)
            }
        }
        .padding(22).frame(width: 460)
        .onAppear {
            name = repo.os == "Linux" ? "\(repo.release)-\(tag == "latest" ? "base" : tag)" : "\(repo.release)-\(repo.flavor)" + (tag == "latest" ? "" : "-\(tag)")
            makeDefault = m.state.bases.isEmpty
        }
    }

    func create() {
        guard let t = m.tart else { return }
        do { try VMNames.validate(name) } catch { m.fail(error); return }
        let n = name, ref = repo.ref(tag), d = makeDefault, base = asBase
        m.job("\(base ? "Base" : "VM") \(n) from \(ref)") { p in
            if base { try Manager.createBase(name: n, from: ref, tart: t, makeDefault: d, onProgress: p) }
            else { try Manager.createVM(name: n, from: ref, tart: t, onProgress: p) }
        } then: { m.section = base ? .bases : .persistent }
        dismiss()
    }
}

// MARK: - Tools & CLI

struct ToolsView: View {
    @EnvironmentObject var m: AppModel
    @State private var tools = ExternalTools.detect()
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader(title: "Virtualization Tools",
                           subtitle: "Enclave runs on Tart. These tools cover the rest: x86 emulation, Linux shells and containers.") {
                    Button { tools = ExternalTools.detect(); m.locateTart() } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 14)], spacing: 14) {
                    ForEach(tools) { t in
                        Card {
                            HStack {
                                Text(t.name).font(.headline)
                                Spacer()
                                Tag(text: t.installed ? "INSTALLED" : "NOT INSTALLED", color: t.installed ? .green : .secondary)
                            }
                            Text(t.role).font(.callout)
                            Text(t.license).font(.caption).foregroundStyle(t.license.contains("Proprietary") ? .orange : .secondary)
                            HStack {
                                if let a = t.appPath { Button("Open") { NSWorkspace.shared.open(URL(fileURLWithPath: a)) } }
                                if !t.installed {
                                    Button("Copy Install Command") { copyToPasteboard(t.installCommand); m.flash("Copied: \(t.installCommand)") }
                                }
                                Spacer()
                                Link("Website", destination: URL(string: t.homepage)!).font(.caption)
                            }
                        }
                    }
                }
                Card {
                    Label("Softnet network isolation", systemImage: "network.badge.shield.half.filled").font(.headline)
                    Text(m.softnetReady ? "Ready. Sandboxes default to internet-only, with Offline available, and no password prompts."
                                        : "Sandboxes default to internet-only, which needs Softnet. Enabling it asks for your Mac password once (it makes softnet setuid root, the same thing tart does the first time you use --net-softnet in a terminal).")
                        .font(.callout).foregroundStyle(.secondary)
                    if !m.softnetReady { Button("Enable Softnet…") { m.enableSoftnet() }.disabled(Softnet.locate() == nil) }
                }
            }
            .padding(28)
        }
    }
}

struct CLIView: View {
    @EnvironmentObject var m: AppModel
    @State private var installed = Installer.cliInstalledPath()
    let examples: [(String, String)] = [
        ("sandbox", "Disposable sandbox from your default base (internet only)"),
        ("sandbox linux --shell", "Linux sandbox right in this terminal; destroyed when you exit"),
        ("sandbox shell", "Shell inside the newest running sandbox (no login)"),
        ("sandbox terminal dev", "Open a new Terminal window inside VM \"dev\""),
        ("sandbox mac --offline", "macOS sandbox with no network at all"),
        ("sandbox --full-network", "…with LAN and this Mac reachable too"),
        ("sandbox -r ~/Downloads/suspicious", "…with a folder shared read-only"),
        ("sandbox -s ./installer.pkg:~/Desktop", "…with a file copied in"),
        ("sandbox config bases split && sandbox config terminal linux", "Separate macOS/Linux defaults; plain `sandbox` launches Linux"),
        ("sandbox base edit", "Boot your default base, then apply or discard changes"),
        ("sandbox base create ubuntu --from ghcr.io/cirruslabs/ubuntu:latest", "New Linux base image (~3 GB)"),
        ("sandbox vm create dev && sandbox vm share dev ~/code --rw", "Persistent VM with read-write access to one folder"),
        ("sandbox images", "Live list of downloadable images with sizes"),
        ("sandbox storage && sandbox prune --older-than 14", "Inspect and reclaim disk space"),
    ]
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader(title: "Command Line", subtitle: "Everything in the app is also available from the `sandbox` command. Both share the same state.")
                Card {
                    HStack {
                        Image(systemName: installed != nil ? "checkmark.circle.fill" : "terminal").foregroundStyle(installed != nil ? .green : .secondary).font(.title2)
                        VStack(alignment: .leading) {
                            Text(installed != nil ? "Installed at \(installed!)" : "The sandbox command isn't on your PATH").font(.headline)
                            Text("Installs a link to the CLI bundled inside Enclave.app, so it updates with the app.").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(installed != nil ? "Reinstall" : "Install in /usr/local/bin") {
                            guard let cli = m.bundledCLI else { m.alert = "The CLI isn't bundled in this build. Run scripts/build-app.sh."; return }
                            do { try Installer.installCLI(from: cli); installed = Installer.cliInstalledPath(); m.flash("Installed sandbox command") } catch { m.fail(error) }
                        }
                    }
                    Text("If ~/.zshrc sources sandbox.zsh, that file forwards to this CLI automatically.").font(.caption).foregroundStyle(.secondary)
                }
                Card {
                    Text("Examples").font(.headline)
                    ForEach(examples, id: \.0) { e in
                        HStack(alignment: .firstTextBaseline) {
                            Text(e.0).font(.callout.monospaced()).textSelection(.enabled)
                            Spacer()
                            Text(e.1).font(.caption).foregroundStyle(.secondary)
                            Button { copyToPasteboard(e.0) } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.borderless)
                        }
                        Divider()
                    }
                }
            }
            .padding(28)
        }
    }
}
