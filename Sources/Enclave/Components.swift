import SwiftUI
import EnclaveCore

struct PageHeader<Trailing: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.largeTitle.bold())
                Text(subtitle).foregroundStyle(.secondary)
            }
            Spacer()
            trailing
        }
    }
}

extension PageHeader where Trailing == EmptyView {
    init(title: String, subtitle: String) { self.init(title: title, subtitle: subtitle) { EmptyView() } }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator.opacity(0.6)))
    }
}

struct StatePill: View {
    let running: Bool
    var label: String? = nil
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(running ? Color.green : Color.secondary.opacity(0.5)).frame(width: 7, height: 7)
            Text(label ?? (running ? "Running" : "Stopped")).font(.caption.weight(.medium))
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(.quaternary.opacity(0.6), in: Capsule())
    }
}

struct Tag: View {
    let text: String
    var color: Color = .accentColor
    var body: some View {
        Text(text).font(.caption2.weight(.semibold))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }
}

/// Marks sandboxes, VMs and base images an AI agent created through the MCP server.
struct AgentTag: View {
    var body: some View {
        Label("AI AGENT", systemImage: "sparkles")
            .labelStyle(.titleAndIcon)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Color.purple.opacity(0.15), in: Capsule())
            .foregroundStyle(Color.purple)
            .help("Created by an AI agent through Enclave's MCP server")
    }
}

struct EmptyState: View {
    let icon: String, title: String, message: String
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 34, weight: .light)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(message).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 28)
    }
}

/// Editable list of host folders with read-only / read-write and on/off.
struct ShareList: View {
    @Binding var shares: [FolderShare]
    var allowReadWrite: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if shares.isEmpty {
                Text("No folders shared. The VM can't see anything on your Mac.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach($shares) { $s in
                HStack {
                    Toggle("", isOn: $s.enabled).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    Image(systemName: "folder.fill").foregroundStyle(.blue)
                    Text(s.path.abbreviatingHome).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(s.enabled ? .primary : .secondary)
                    Spacer()
                    if allowReadWrite {
                        Picker("", selection: $s.readOnly) {
                            Text("Read only").tag(true)
                            Text("Read & write").tag(false)
                        }
                        .labelsHidden().frame(width: 130)
                    } else {
                        Tag(text: "READ ONLY", color: .green)
                    }
                    Button(role: .destructive) { shares.removeAll { $0.id == s.id } } label: { Image(systemName: "minus.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.red)
                }
            }
            Button {
                for u in Panels.pick(folders: true, files: false, prompt: "Share") where !shares.contains(where: { $0.path == u.path }) {
                    shares.append(FolderShare(path: u.path, readOnly: true))
                }
            } label: { Label("Add folder…", systemImage: "plus") }
        }
    }
}

/// Internet-only by default; two mutually exclusive checkboxes widen or
/// remove access. Checking one unchecks the other.
struct NetworkPicker: View {
    @EnvironmentObject var m: AppModel
    @Binding var mode: NetworkMode

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: mode == .offline ? "wifi.slash" : mode == .nat ? "network" : "globe")
                    .foregroundStyle(mode == .nat ? .orange : mode == .offline ? .secondary : .green)
                Text(mode.title).font(.callout.weight(.semibold))
                if mode == .softnet { Text("(default)").font(.caption).foregroundStyle(.secondary) }
            }
            Text(mode.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle(isOn: Binding(get: { mode == .offline }, set: { mode = $0 ? .offline : .softnet })) {
                Text("Offline: no network at all")
            }
            Toggle(isOn: Binding(get: { mode == .nat }, set: { mode = $0 ? .nat : .softnet })) {
                Text("Full network access: home network (LAN) and this Mac")
            }
            if mode.needsSoftnet && !m.softnetReady {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Isolation needs a one-time approval (your Mac password).").font(.caption)
                    Button("Enable…") { m.enableSoftnet() }.controlSize(.small)
                }
            }
        }
    }
}

/// "macOS" / "Linux" capsule.
struct OSBadge: View {
    let os: GuestOS
    var body: some View {
        Label(os.title, systemImage: os.icon).font(.caption2.weight(.semibold)).labelStyle(.titleAndIcon)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background((os == .macOS ? Color.blue : Color.orange).opacity(0.15), in: Capsule())
            .foregroundStyle(os == .macOS ? Color.blue : Color.orange)
    }
}

/// Fetches and shows an image's download size from the registry.
struct ImageSizeLabel: View {
    let repo: String
    let tag: String
    @State private var size: ImageSize?
    @State private var failed = false

    var body: some View {
        Group {
            if let size {
                Label(size.summary, systemImage: "arrow.down.circle").foregroundStyle(.secondary)
            } else if failed {
                Label("Size unavailable", systemImage: "questionmark.circle").foregroundStyle(.tertiary)
            } else {
                HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Checking size…").foregroundStyle(.tertiary) }
            }
        }
        .font(.caption)
        .task(id: "\(repo):\(tag)") {
            size = CatalogService.cachedSize(repo: repo, tag: tag); failed = false
            if size == nil {
                do { size = try await CatalogService.size(repo: repo, tag: tag) } catch { failed = true }
            }
        }
    }
}
