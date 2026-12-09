# Changelog

## 0.2.1 — 2026-12-09

### Security
- **Internet-only sandboxes could reach services on this Mac.** Internet-only mode ran Tart with plain `--net-softnet`, which blocks the LAN but leaves the VM's gateway reachable. The gateway is the Mac's own bridge interface, so any host service listening on all interfaces (AirPlay/Control Center on 5000 and 7000, rapportd, Spotify and so on) was reachable from inside the guest. Internet-only now adds `--net-softnet-block=@host`, which blocks the gateway entirely. This applies to sandboxes, persistent VMs and base-image edits. DHCP, internet access and LAN blocking are unchanged. **Update if you run untrusted code in Internet-only mode.**

### Added
- **AI agent sandboxes appear in the app.** Sandboxes created through the MCP server (or the `sandbox` CLI) now show under *Running* with an **AI AGENT** (or **CLI**) tag, the agent's stated purpose, network mode and auto-destroy time. You can open a terminal in them or shut them down from the app, with a confirmation that warns the agent may still be using them. Agent sandboxes are also listed in the menu bar.
- **AI AGENT tag** on persistent VMs and base images that an agent created.
- **Agent-specific notifications.** For example, "AI agent created a sandbox" with its base, network, purpose and auto-destroy time. Clicking a notification opens Enclave on the relevant page.
- Settings warns when macOS has notifications turned off for Enclave and links to Notification Settings. Before, they failed silently.

### Fixed
- The MCP server marks VMs and base images as agent-created *before* creating them, so the app never shows them untagged.
- **DNS didn't work in Internet-only mode.** The guest was told to use the gateway for DNS, but nothing answers there, so lookups failed and only raw IPs worked. After boot, Enclave now points Internet-only guests at public resolvers (1.1.1.1, 9.9.9.9): `/etc/resolv.conf` on Linux, `networksetup` on macOS. Base-image customization restores the original DNS settings before saving, so bases are not changed.
- Persistent VMs now get the same post-boot DNS setup from the app, the CLI and the MCP server, not only Linux VMs with shared folders.
- The Internet-only description no longer says the gateway stays reachable. The sandbox status line no longer says "mount folders" when it's only setting up DNS.

### Changed
- Local builds are signed with an Apple Development certificate when one is available, so macOS keeps permissions across rebuilds. They fall back to ad-hoc signing otherwise. Public releases are ad-hoc signed (`SIGN_ID=- scripts/build-app.sh`), because a personal-team certificate doesn't satisfy Gatekeeper anyway.
- Release binaries no longer embed the build machine's directory paths (`-file-prefix-map`, `strip -S`).

## 0.2.0 — 2026-12-06

First public (alpha) release.
