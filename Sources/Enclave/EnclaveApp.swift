import SwiftUI
import AppKit
import EnclaveCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if let dir = ProcessInfo.processInfo.environment["ENCLAVE_SNAPSHOT"] { Snapshot.run(to: dir) }
    }

    /// Keep running in the menu bar so notifications and cleanup continue.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Disposable means disposable: quitting destroys app-owned sandboxes.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let runners = MainActor.assumeIsolated { AppModel.shared.sandboxes.map(\.runner) }
        guard !runners.isEmpty else { return .terminateNow }
        let a = NSAlert()
        a.messageText = "Destroy \(runners.count) running sandbox\(runners.count == 1 ? "" : "es")?"
        a.informativeText = "Sandboxes are deleted completely when Enclave quits. Persistent VMs keep running."
        a.addButton(withTitle: "Destroy & Quit")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        DispatchQueue.global().async {
            AppModel.destroyAllSandboxesBlocking(runners)
            DispatchQueue.main.async { NSApp.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }
}

@main
struct EnclaveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        WindowGroup("Enclave", id: "main") {
            RootView()
                .environmentObject(model)
                .frame(minWidth: 1000, minHeight: 660)
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .newItem) {
                Button("New macOS Sandbox") { model.quickSandbox(os: .macOS) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Button("New Linux Sandbox") { model.quickSandbox(os: .linux) }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                Divider()
                Button("Run Setup Assistant…") { model.showOnboarding = true }
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { model.platform = .native; model.section = .settings }
                    .keyboardShortcut(",", modifiers: .command)
            }
        }

        MenuBarExtra("Enclave", systemImage: "shield.lefthalf.filled") {
            MenuBarContent().environmentObject(model)
        }
    }
}

struct MenuBarContent: View {
    @EnvironmentObject var m: AppModel
    @Environment(\.openWindow) var openWindow

    var body: some View {
        if m.state.baseMode == .single {
            if let base = m.defaultBase { Button("Quick Sandbox (\(base))") { m.quickSandbox(os: nil) } }
        } else {
            ForEach(GuestOS.allCases) { os in
                if let base = m.defaultBase(for: os) { Button("Quick \(os.title) Sandbox (\(base))") { m.quickSandbox(os: os) } }
            }
        }
        if !m.sandboxes.isEmpty {
            Divider()
            ForEach(m.sandboxes) { s in
                Button("Destroy \(s.vmName.isEmpty ? "sandbox" : s.vmName)") { m.destroySandbox(s) }
            }
        }
        let agentBoxes = m.externalSandboxes.filter { $0.createdByAgent && m.vm($0.vmName)?.running == true }
        if !agentBoxes.isEmpty {
            Divider()
            Text("Created by AI agents")
            ForEach(agentBoxes) { s in
                Button("Destroy \(s.vmName)" + (s.purpose.map { " (\($0))" } ?? "")) { m.stopExternalSandbox(s) }
            }
        }
        let running = m.state.persistent.filter { m.vm($0.name)?.running == true }
        if !running.isEmpty {
            Divider()
            ForEach(running) { v in Button("Stop \(v.name)") { m.stopVM(v.name) } }
        }
        Divider()
        Button("Open Enclave") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
            .onAppear { let open = openWindow; m.openMainWindow = { open(id: "main") } }
        Button("Quit") { NSApp.terminate(nil) }
    }
}

/// Shown once per app version until the user acknowledges it.
enum AlphaNotice {
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev" }
    static var key: String { "alphaNoticeAcknowledged-\(version)" }
    static var shouldShow: Bool {
        ProcessInfo.processInfo.environment["ENCLAVE_SNAPSHOT"] == nil && !UserDefaults.standard.bool(forKey: key)
    }
    static func acknowledge() { UserDefaults.standard.set(true, forKey: key) }
    static let issuesURL = URL(string: "https://github.com/tmepy/enclave/issues")!
}

struct RootView: View {
    @EnvironmentObject var m: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var showAlpha = AlphaNotice.shouldShow
    var body: some View {
        Group {
            if m.showOnboarding { OnboardingView() } else { MainView() }
        }
        .onAppear { let open = openWindow; m.openMainWindow = { open(id: "main") } }
        .alert("Enclave is in alpha", isPresented: $showAlpha) {
            Button("I Understand") { AlphaNotice.acknowledge() }
            Button("Report an Issue") { AlphaNotice.acknowledge(); NSWorkspace.shared.open(AlphaNotice.issuesURL) }
        } message: {
            Text("This is an early version (\(AlphaNotice.version)) that hasn't been fully tested and isn't stable yet. Expect bugs: VMs may fail to start or clean up, and features and settings may change between versions.\n\nDon't keep important data only inside Enclave VMs, and back up anything you can't lose.")
        }
        .alert("Something went wrong", isPresented: Binding(get: { m.alert != nil }, set: { if !$0 { m.alert = nil } })) {
            Button("OK") { m.alert = nil }
        } message: { Text(m.alert ?? "") }
        .alert("Network isolation isn't enabled yet",
               isPresented: Binding(get: { m.pendingLaunch != nil }, set: { if !$0 { m.pendingLaunch = nil } })) {
            Button("Enable & Launch") {
                let req = m.pendingLaunch
                m.pendingLaunch = nil
                m.enableSoftnet { if let req { m.launchSandbox(req) } }
            }
            Button("Launch with Full Network Access") {
                if var req = m.pendingLaunch { req.network = .nat; m.launchSandbox(req) }
                m.pendingLaunch = nil
            }
            Button("Cancel", role: .cancel) { m.pendingLaunch = nil }
        } message: {
            Text("\"\(m.pendingLaunch?.network.title ?? "")\" uses Softnet, which needs a one-time approval. macOS will ask for your password. Otherwise the sandbox can be launched with full network access (internet, your home network and this Mac).")
        }
        .overlay(alignment: .bottom) {
            if let n = m.notice {
                Text(n)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(radius: 6)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.3), value: m.notice)
    }
}

struct MainView: View {
    @EnvironmentObject var m: AppModel
    @State private var showActivity = false

    var sandboxRows: [Section] { m.state.baseMode == .single ? [.sandboxes] : [.macSandboxes, .linuxSandboxes] }

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { m.section }, set: { if let s = $0 { m.section = s } })) {
                if m.platform == .native {
                    SwiftUI.Section("Sandboxes") { ForEach(sandboxRows) { sidebarRow($0) } }
                    SwiftUI.Section("Virtual Machines") { ForEach([Section.bases, .persistent]) { sidebarRow($0) } }
                    SwiftUI.Section("Images") { ForEach([Section.catalog, .library]) { sidebarRow($0) } }
                    SwiftUI.Section("Enclave") { ForEach([Section.agents, .tools, .cli, .settings]) { sidebarRow($0) } }
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 240)
            .safeAreaInset(edge: .bottom) { EngineStatus().padding(10) }
        } detail: {
            Group {
                switch m.platform {
                case .native: detail
                case .x86Linux:
                    ComingSoonView(title: "x86 Linux", icon: "cpu",
                                   blurb: "Run Intel (x86-64) Linux distros and binaries on Apple Silicon through emulation (QEMU, with Rosetta where possible). Native ARM Linux already works under the Native tab.")
                case .windows:
                    ComingSoonView(title: "Windows", icon: "pc",
                                   blurb: "Windows 11 on ARM sandboxes and persistent VMs, with the same base-image workflow.")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Platform", selection: $m.platform) {
                    Text("Native (Apple Silicon)").tag(HostPlatform.native)
                    Text("x86 Linux · Soon").tag(HostPlatform.x86Linux)
                    Text("Windows · Soon").tag(HostPlatform.windows)
                }
                .pickerStyle(.segmented)
                .frame(width: 420)
                .help("Native runs macOS and ARM Linux at full speed. x86 Linux and Windows are coming.")
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showActivity.toggle() } label: {
                    Label("Activity", systemImage: m.activeJobs > 0 ? "arrow.down.circle.dotted" : "list.bullet.rectangle")
                        .symbolEffect(.pulse, isActive: m.activeJobs > 0)
                }
                .help("Downloads and background tasks")
                .popover(isPresented: $showActivity, arrowEdge: .bottom) { ActivityView().environmentObject(m) }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { m.refresh(); m.loadStorage() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
            }
        }
    }

    func sidebarRow(_ s: Section) -> some View {
        Label {
            HStack {
                Text(s.title)
                Spacer()
                let live = m.sandboxes.filter { s.guest == nil || $0.runner.guest == s.guest }.count
                if s.isSandboxPage, live > 0 { badge("\(live)") }
                if s == .bases, !m.pendingEdits.isEmpty { badge("edit") }
                if s == .persistent {
                    let n = m.state.persistent.filter { m.vm($0.name)?.running == true }.count
                    if n > 0 { badge("\(n)") }
                }
                if s == .catalog, m.activeJobs > 0 { ProgressView().controlSize(.mini) }
            }
        } icon: { Image(systemName: s.icon) }
        .tag(s)
    }

    func badge(_ t: String) -> some View {
        Text(t).font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 1)
            .background(Color.accentColor.opacity(0.2), in: Capsule())
    }

    @ViewBuilder var detail: some View {
        switch m.section {
        case .sandboxes: SandboxesView(os: nil).id("all")
        case .macSandboxes: SandboxesView(os: .macOS).id("mac")
        case .linuxSandboxes: SandboxesView(os: .linux).id("linux")
        case .bases: BaseImagesView()
        case .persistent: PersistentVMsView()
        case .library: LibraryView()
        case .catalog: CatalogView()
        case .tools: ToolsView()
        case .agents: AgentsView()
        case .cli: CLIView()
        case .settings: SettingsView()
        }
    }
}

struct EngineStatus: View {
    @EnvironmentObject var m: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("ALPHA").font(.caption2.weight(.bold)).padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Color.orange.opacity(0.2), in: Capsule()).foregroundStyle(.orange)
                Text("Enclave \(AlphaNotice.version) · not fully tested").font(.caption2).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Circle().fill(m.tart == nil ? .red : .green).frame(width: 8, height: 8)
                Text(m.tart == nil ? "tart not installed" : "tart \(m.tartVersion)").font(.caption)
                Spacer()
            }
            HStack(spacing: 8) {
                Circle().fill(m.softnetReady ? .green : .orange).frame(width: 8, height: 8)
                Text(m.softnetReady ? "Network isolation ready" : "Network isolation off").font(.caption)
                Spacer()
                if !m.softnetReady { Button("Enable") { m.enableSoftnet() }.controlSize(.mini) }
            }
            Text("\(m.runningMacCount)/2 macOS VMs running").font(.caption2).foregroundStyle(.secondary)
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct ActivityView: View {
    @EnvironmentObject var m: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Activity").font(.headline)
                Spacer()
                Button("Clear finished") { m.jobs.removeAll { $0.finished } }.disabled(!m.jobs.contains { $0.finished })
            }
            if m.jobs.isEmpty {
                Text("No downloads or tasks yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 60)
            } else {
                ScrollView { VStack(spacing: 8) { ForEach(m.jobs) { JobRow(job: $0) } } }.frame(maxHeight: 360)
            }
        }
        .padding(14).frame(width: 380)
    }
}

struct JobRow: View {
    @ObservedObject var job: Job
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Image(systemName: job.error != nil ? "xmark.octagon.fill" : job.finished ? "checkmark.circle.fill"
                      : job.isDownloading ? "arrow.down.circle" : "clock")
                    .foregroundStyle(job.error != nil ? .red : job.finished ? .green : .secondary)
                Text(job.title).font(.callout.weight(.medium)).lineLimit(1)
                Spacer()
                if !job.finished, job.progress != nil {
                    TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
                        Text("\(Int(((job.displayedProgress(at: ctx.date) ?? 0) * 100).rounded(.down)))%")
                            .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
            if !job.finished {
                if job.progress != nil {
                    // Redrawn at display rate and extrapolated from the measured speed,
                    // so the bar moves continuously instead of in 1% steps.
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { ctx in
                        ProgressView(value: job.displayedProgress(at: ctx.date) ?? 0)
                    }
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
            if job.error == nil && job.isDownloading {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(transferLine(at: ctx.date)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            } else {
                Text(job.error ?? job.detail).font(.caption).foregroundStyle(job.error != nil ? .red : .secondary).lineLimit(2)
            }
        }
        .padding(8).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }

    /// "1.24 GB of 3.10 GB · 24.6 MB/s · about 1 min left"
    func transferLine(at date: Date) -> String {
        guard let total = job.totalBytes else { return job.detail }
        let fraction = job.displayedProgress(at: date) ?? 0
        let done = Int64(Double(total) * fraction)
        var parts = ["\(Job.bytes(done)) of \(Job.bytes(total))"]
        if job.speed > 0 {
            parts.append("\(Job.bytes(Int64(job.speed)))/s")
            let left = Double(total - done) / job.speed
            parts.append(Job.eta(left))
        } else {
            parts.append("measuring speed…")
        }
        return parts.joined(separator: " · ")
    }
}

extension Job {
    static func bytes(_ b: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .decimal
        f.allowedUnits = b >= 1_000_000_000 ? [.useGB] : [.useMB, .useKB]
        f.zeroPadsFractionDigits = b >= 1_000_000_000
        return f.string(fromByteCount: b)
    }
    static func eta(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "almost done" }
        if seconds < 60 { return "less than a minute left" }
        if seconds < 3600 { return "about \(Int((seconds / 60).rounded())) min left" }
        let h = Int(seconds / 3600), m = Int((seconds.truncatingRemainder(dividingBy: 3600)) / 60)
        return "about \(h) h \(m) min left"
    }
}

struct ComingSoonView: View {
    let title: String, icon: String, blurb: String
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: icon).font(.system(size: 56, weight: .light)).foregroundStyle(.secondary)
            Text(title).font(.largeTitle.bold())
            Text("Coming soon").font(.title3).padding(.horizontal, 12).padding(.vertical, 4)
                .background(Color.accentColor.opacity(0.15), in: Capsule())
            Text(blurb).multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 480)
        }
        .padding(40)
    }
}

/// Debug aid: ENCLAVE_SNAPSHOT=<dir> renders every page to PNG and quits.
@MainActor enum Snapshot {
    static func run(to dir: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let m = AppModel.shared
        var pages: [(String, () -> Void)] = [("onboarding", { m.showOnboarding = true })]
        pages.append(("onboarding-engine", { NotificationCenter.default.post(name: .init("snapStep"), object: 1) }))
        pages.append(("onboarding-base", { NotificationCenter.default.post(name: .init("snapStep"), object: 3) }))
        let sections: [Section] = m.state.baseMode == .single
            ? [.sandboxes, .bases, .persistent, .catalog, .library, .agents, .tools, .cli, .settings]
            : [.macSandboxes, .linuxSandboxes, .bases, .persistent, .catalog, .library, .agents, .settings]
        for s in sections { pages.append((s.rawValue, { m.showOnboarding = false; m.platform = .native; m.section = s })) }
        pages.append(("x86", { m.platform = .x86Linux }))
        func step(_ i: Int) {
            guard i < pages.count else { exit(0) }
            pages[i].1()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                if let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width > 500 }),
                   let v = w.contentView?.superview ?? w.contentView,
                   let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                    v.cacheDisplay(in: v.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(i)-\(pages[i].0).png"))
                }
                step(i + 1)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { step(0) }
    }
}
