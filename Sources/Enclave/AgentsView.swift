import SwiftUI
import EnclaveCore

/// MCP server setup: one-click connect for agent harnesses, permissions,
/// instructions for other clients, and what the agent can do.
struct AgentsView: View {
    @EnvironmentObject var m: AppModel
    @State private var status: [Harness: (installed: Bool, connected: Bool)] = [:]
    @State private var busy: Set<Harness> = []
    @State private var tools: [(name: String, title: String, description: String)] = []
    @State private var showTools = false

    var command: String {
        let installed = "\(NSHomeDirectory())/Applications/Enclave.app/Contents/Helpers/sandbox"
        if FileManager.default.isExecutableFile(atPath: installed) { return installed }
        return m.bundledCLI ?? installed
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader(title: "AI Agents",
                           subtitle: "Let coding agents create sandboxes and VMs, set up images, and run code on macOS or Linux, through Enclave's MCP server.")

                Card {
                    HStack(alignment: .top, spacing: 14) {
                        Image(systemName: "sparkles.rectangle.stack").font(.system(size: 28)).foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("What agents can do").font(.headline)
                            Text("Ask for things like *\"make me an Ubuntu VM with Node 22 and share ~/code read-only\"* or *\"run my test suite on Linux\"*. The agent picks the image, downloads it if needed, configures the VM, and runs commands inside it. Code built for another OS runs in a throwaway sandbox that is deleted when it's done.")
                                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            Text("Runs locally over stdio: no network port and no API key. Every action follows the permissions below, and agents' sandboxes are destroyed when the agent session ends.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                Text("Connect in one click").font(.title3.bold())
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 14)], spacing: 14) {
                    ForEach(Harness.allCases) { harnessCard($0) }
                }
                Text("Restart the agent (or start a new session) after connecting so it picks up the new tools.")
                    .font(.caption).foregroundStyle(.secondary)

                permissions
                otherHarnesses
                toolList
            }
            .padding(28)
        }
        .onAppear { refresh(); loadTools() }
    }

    // MARK: harness cards

    func refresh() {
        Task.detached {
            var s: [Harness: (Bool, Bool)] = [:]
            for h in Harness.allCases { s[h] = (AgentIntegrations.isInstalled(h), AgentIntegrations.isConnected(h)) }
            let snapshot = s
            await MainActor.run { status = snapshot.mapValues { (installed: $0.0, connected: $0.1) } }
        }
    }

    func harnessCard(_ h: Harness) -> some View {
        let st = status[h]
        let installed = st?.installed ?? false, connected = st?.connected ?? false
        return Card {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(h.title).font(.headline)
                    Text(h.maker).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if connected { Tag(text: "CONNECTED", color: .green) }
                else if !installed { Tag(text: "NOT INSTALLED", color: .secondary) }
            }
            Text(h.timeoutNote).font(.caption).foregroundStyle(.secondary)
            Text(h.configURL.path.abbreviatingHome).font(.caption2.monospaced()).foregroundStyle(.tertiary)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            HStack {
                if busy.contains(h) { ProgressView().controlSize(.small) }
                Spacer()
                if connected {
                    Button("Disconnect") { act(h, connect: false) }
                    Button("Reconnect") { act(h, connect: true) }.help("Re-register, e.g. after moving Enclave.app")
                } else {
                    Button(installed ? "Connect" : "Connect Anyway") { act(h, connect: true) }
                        .buttonStyle(.borderedProminent)
                        .help(installed ? "Adds Enclave's MCP server to \(h.title)" : "\(h.title) wasn't detected; this writes its config file anyway")
                }
            }
            .disabled(busy.contains(h))
        }
    }

    func act(_ h: Harness, connect: Bool) {
        busy.insert(h)
        let cmd = command
        Task.detached {
            var err: Error?
            do { if connect { try AgentIntegrations.connect(h, command: cmd) } else { try AgentIntegrations.disconnect(h) } }
            catch { err = error }
            let e = err
            await MainActor.run {
                busy.remove(h)
                if let e { m.fail(e) } else {
                    m.flash(connect ? "\(h.title) connected. Restart it to load Enclave's tools." : "\(h.title) disconnected")
                    if m.state.notifications { Notifier.post(connect ? "\(h.title) connected to Enclave" : "\(h.title) disconnected", connect ? "Restart \(h.title) to load the tools." : "") }
                }
                refresh()
            }
        }
    }

    // MARK: permissions

    func binding<T>(_ kp: WritableKeyPath<AgentPolicy, T>) -> Binding<T> {
        Binding(get: { m.state.agent[keyPath: kp] }, set: { v in Store.mutate { $0.agent[keyPath: kp] = v }; m.reloadState() })
    }

    var permissions: some View {
        Card {
            HStack {
                Label("Permissions", systemImage: "lock.shield").font(.headline)
                Spacer()
                Toggle("Allow agents", isOn: binding(\.enabled)).toggleStyle(.switch)
            }
            Text("Agents can always create, use and delete their own sandboxes. These control everything else. Your agent app may also ask you before each tool call.")
                .font(.caption).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 8) {
                GridRow {
                    Toggle("Create persistent VMs", isOn: binding(\.allowPersistentVMs))
                    Toggle("Download images", isOn: binding(\.allowDownloads))
                }
                GridRow {
                    Toggle("Create and customize base images", isOn: binding(\.allowBaseChanges))
                    Toggle("Work inside VMs you created", isOn: binding(\.allowUserVMAccess))
                }
                GridRow {
                    Toggle("Full network access (LAN + this Mac)", isOn: binding(\.allowFullNetwork))
                    Toggle("Share Mac folders read-write", isOn: binding(\.allowReadWriteShares))
                }
                GridRow {
                    Toggle("Delete your VMs, bases and download cache", isOn: binding(\.allowDeletingUserItems))
                    Color.clear.frame(height: 1)
                }
            }
            .disabled(!m.state.agent.enabled)
            HStack(spacing: 24) {
                Stepper("Max agent sandboxes at once: \(m.state.agent.maxSandboxes)", value: binding(\.maxSandboxes), in: 1...10)
                Stepper("Auto-destroy after \(m.state.agent.sandboxTTLMinutes) min", value: binding(\.sandboxTTLMinutes), in: 5...1440, step: 5)
            }
            .disabled(!m.state.agent.enabled)
            Text("Deleting anything always needs the agent to send an explicit confirmation, which agents are told to get from you first.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: other harnesses

    var otherHarnesses: some View {
        Card {
            Label("Other agents and editors", systemImage: "puzzlepiece.extension").font(.headline)
            Text("Any MCP client can launch Enclave over stdio with this command:").font(.callout).foregroundStyle(.secondary)
            codeBlock("\(command) mcp")
            ForEach(AgentIntegrations.manualSetups(command: command).dropLast()) { s in
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Add to \(s.location):").font(.caption).foregroundStyle(.secondary)
                        codeBlock(s.snippet)
                    }
                    .padding(.top, 4)
                } label: { Text(s.name).font(.callout.weight(.medium)) }
            }
            Text("If a client has a per-tool timeout, set it to 10–15 minutes: customizing a base image or a long test run can take that long. Long tasks also return a job id the agent can poll.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    func codeBlock(_ s: String) -> some View {
        HStack(alignment: .top) {
            Text(s).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Button { copyToPasteboard(s); m.flash("Copied") } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.borderless)
        }
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: tools

    func loadTools() {
        let cli = command
        Task.detached {
            guard let r = try? Shell.run(cli, ["mcp", "tools"]), r.ok,
                  let arr = try? JSONSerialization.jsonObject(with: Data(r.stdout.utf8)) as? [[String: Any]] else { return }
            let list = arr.map { (name: $0["name"] as? String ?? "", title: $0["title"] as? String ?? "", description: $0["description"] as? String ?? "") }
            await MainActor.run { tools = list }
        }
    }

    var toolList: some View {
        Card {
            DisclosureGroup(isExpanded: $showTools) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(tools, id: \.name) { t in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(t.name).font(.callout.monospaced().weight(.medium))
                                Text(t.title).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(t.description).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Divider()
                    }
                }
                .padding(.top, 6)
            } label: {
                Label("\(tools.count) tools available to agents", systemImage: "wrench.and.screwdriver").font(.headline)
            }
        }
    }
}
