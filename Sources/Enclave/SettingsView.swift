import SwiftUI
import EnclaveCore

struct SettingsView: View {
    @EnvironmentObject var m: AppModel

    func set(_ body: @escaping (inout EnclaveState) -> Void) {
        Store.mutate(body)
        m.reloadState()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader(title: "Settings", subtitle: "Shared with the `sandbox` command. Change them here or with `sandbox config`.")

                Card {
                    Label("Base images", systemImage: "square.stack.3d.up").font(.headline)
                    Picker("", selection: Binding(get: { m.state.baseMode }, set: { mode in
                        set { s in
                            s.baseMode = mode
                            if s.defaultMacBase == nil { s.defaultMacBase = s.defaultBase(for: .macOS) }
                            if s.defaultLinuxBase == nil { s.defaultLinuxBase = s.defaultBase(for: .linux) }
                        }
                        m.section = .settings
                    })) {
                        Text("One default base image").tag(BaseMode.single)
                        Text("Separate macOS and Linux defaults").tag(BaseMode.perOS)
                    }
                    .pickerStyle(.radioGroup).labelsHidden()

                    if m.state.baseMode == .single {
                        Text("A single Sandboxes page and a single default. Pick any macOS or Linux base each time you launch.")
                            .font(.caption).foregroundStyle(.secondary)
                        basePicker("Default base", os: nil)
                    } else {
                        Text("Separate macOS Sandboxes and Linux Sandboxes pages, each with its own default.")
                            .font(.caption).foregroundStyle(.secondary)
                        basePicker("Default macOS base", os: .macOS)
                        basePicker("Default Linux base", os: .linux)
                        Divider()
                        Picker("Plain `sandbox` in the terminal launches", selection: Binding(get: { m.state.terminalOS }, set: { v in set { $0.terminalOS = v } })) {
                            ForEach(GuestOS.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented).frame(width: 520)
                        Text("`sandbox mac` and `sandbox linux` always pick that OS's default.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                Card {
                    Label("Default sandbox network", systemImage: "network").font(.headline)
                    NetworkPicker(mode: Binding(get: { m.state.sandbox.network }, set: { v in set { $0.sandbox.network = v } }))
                }

                Card {
                    Label("Sandbox defaults", systemImage: "shield.lefthalf.filled").font(.headline)
                    Toggle("Shared clipboard", isOn: Binding(get: { m.state.sandbox.clipboard }, set: { v in set { $0.sandbox.clipboard = v } }))
                    Toggle("Audio", isOn: Binding(get: { m.state.sandbox.audio }, set: { v in set { $0.sandbox.audio = v } }))
                    HStack {
                        Text("Copy files to (macOS guests)")
                        TextField("~/Desktop", text: Binding(get: { m.state.sandbox.sendDestination },
                                                              set: { v in set { $0.sandbox.sendDestination = v.isEmpty ? "~/Desktop" : v } }))
                            .frame(width: 220)
                    }
                    Text("Linux guests use the home folder unless you change this.").font(.caption).foregroundStyle(.secondary)
                }

                Card {
                    Label("Notifications", systemImage: "bell.badge").font(.headline)
                    Toggle("Notify when VMs and sandboxes are created, started, stopped or deleted, and when downloads finish",
                           isOn: Binding(get: { m.state.notifications }, set: { v in set { $0.notifications = v } }))
                    Text("Changes made from the `sandbox` command are announced too, as long as Enclave is running (it stays in the menu bar when you close the window).")
                        .font(.caption).foregroundStyle(.secondary)
                    if !Notifier.available {
                        Text("Notifications only work when running from Enclave.app.").font(.caption).foregroundStyle(.orange)
                    } else if m.state.notifications && !m.notificationsAllowed {
                        HStack {
                            Label("macOS has notifications turned off for Enclave, so none will appear.", systemImage: "bell.slash")
                                .font(.caption).foregroundStyle(.orange)
                            Button("Open Notification Settings…") { NSWorkspace.shared.open(Notifier.settingsURL) }.controlSize(.small)
                        }
                    }
                }

                Card {
                    Label("Setup", systemImage: "wand.and.stars").font(.headline)
                    HStack {
                        Button("Run Setup Assistant…") { m.showOnboarding = true }
                        Button("Open Data Folder") { NSWorkspace.shared.open(Paths.support) }
                    }
                }
            }
            .padding(28)
        }
    }

    func basePicker(_ title: String, os: GuestOS?) -> some View {
        let list = os.map { m.state.bases(for: $0) } ?? m.state.bases
        return Picker(title, selection: Binding(get: { m.state.defaultBase(for: os) ?? "" }, set: { name in
            set { s in
                if let os { if os == .macOS { s.defaultMacBase = name } else { s.defaultLinuxBase = name } }
                else { s.defaultBase = name; s.setDefault(name) }
            }
        })) {
            if list.isEmpty { Text("None. Add one under Base Images").tag("") }
            ForEach(list) { b in Text("\(b.name)  ·  \(b.guest.title)").tag(b.name) }
        }
        .frame(width: 520)
    }
}
