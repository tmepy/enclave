<div align="center">

<img src="docs/icon.png" width="128" height="128" alt="Enclave app icon">

# Enclave

**Disposable sandboxes and persistent virtual machines for macOS and Linux on Apple Silicon.**<br>
A native macOS app, a `sandbox` command line tool, and an MCP server that lets AI coding agents spin up VMs for you.

[![Download DMG](https://img.shields.io/badge/Download-Enclave.dmg-2563eb?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/tmepy/enclave/releases/download/v0.2.1/Enclave.dmg)

![Status: alpha](https://img.shields.io/badge/status-alpha-orange)
[![License: PolyForm Noncommercial](https://img.shields.io/badge/license-PolyForm%20Noncommercial%201.0.0-blue)](LICENSE.md)
![macOS 15+](https://img.shields.io/badge/macOS-15%2B-000000?logo=apple&logoColor=white)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-555555)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)
![SwiftUI](https://img.shields.io/badge/UI-SwiftUI-0A84FF)
![MCP](https://img.shields.io/badge/MCP-server-8A2BE2)
![Powered by Tart](https://img.shields.io/badge/VMs-Tart%20%2B%20Virtualization.framework-34C759)

<sub>Windows Sandbox for the Mac · throwaway macOS VMs · ARM64 Ubuntu, Debian & Fedora · AI agent VM tools</sub>

</div>

---

> [!WARNING]
> **Enclave is in alpha.** It hasn't been fully tested and isn't stable yet. Expect bugs: VMs may fail to start or clean up, and features and settings may change between versions. Don't keep important data only inside Enclave VMs. Please [report issues](https://github.com/tmepy/enclave/issues).

<p align="center">
  <img src="docs/screenshots/sandboxes.png" alt="Enclave sandbox launcher" width="900">
</p>

## Why Enclave?

Opening a sketchy download, testing an installer, trying a Linux tool, or letting an AI agent run code it just wrote. All of these are safer **somewhere that isn't your Mac**.

Enclave gives you that somewhere in about a second. It clones a ready-made VM using APFS copy-on-write (so the clone takes almost no disk space), boots it, and **deletes it completely when you shut it down**. Nothing persists unless you ask it to.

<table>
<tr>
<td width="33%" valign="top">

### 🛡️ Disposable sandboxes
Fresh macOS or Linux in ~1 s. Shut it down and every byte is gone: the VM disk, staging copies, logs. Crash-safe cleanup removes leftovers even if the app or terminal dies.

</td>
<td width="33%" valign="top">

### 🧱 Base images
Install your tools once in a base image and every sandbox starts that way. **Boot & Edit** a safe copy, then **Apply** or **Discard**. Keep several bases, with one default (or one per OS).

</td>
<td width="33%" valign="top">

### 💾 Persistent VMs
Long-lived VMs that keep their data. Give each one access to only the Mac folders you choose, read-only or read-write, and revoke access any time.

</td>
</tr>
<tr>
<td valign="top">

### 🐧 macOS + ARM Linux
Native-speed macOS and ARM64 Ubuntu, Debian and Fedora. Linux shared folders mount automatically at `/mnt/shared`.

</td>
<td valign="top">

### 🌐 Network isolation
Sandboxes get **internet only** by default: your home network and other VMs are blocked. One checkbox for **Offline**, one for **Full network**.

</td>
<td valign="top">

### 🤖 AI agent tools (MCP)
24 MCP tools let Claude Code, Codex, OpenCode, Antigravity and other agents build VMs to your spec and run code on another OS. One-click setup.

</td>
</tr>
<tr>
<td valign="top">

### 📦 Live image catalog
Pulled from the registry, so new macOS releases appear on their own. Shows download size before you download, and reuses images you already have.

</td>
<td valign="top">

### 🧹 Storage control
Real disk usage (not the inflated per-VM sizes), cache pruning, and leftover cleanup. Clones share blocks, so ten VMs from one base cost one base.

</td>
<td valign="top">

### ⌨️ Terminal first-class
`sandbox` does everything the app does. **Open in Terminal** drops you into any VM without logging in, even offline ones.

</td>
</tr>
</table>

## Install

1. **[Download Enclave.dmg](https://github.com/tmepy/enclave/releases/download/v0.2.1/Enclave.dmg)** and drag Enclave to **Applications**.
2. Enclave isn't notarized yet, so macOS blocks it the first time. Clear the quarantine flag once:
   ```bash
   xattr -dr com.apple.quarantine /Applications/Enclave.app
   ```
   <sub>Or try to open it, then go to System Settings → Privacy & Security → **Open Anyway**.</sub>
3. Open Enclave. The setup assistant installs the VM engine ([Tart](https://github.com/openai/tart)) and network isolation ([Softnet](https://github.com/openai/softnet)) through Homebrew, then helps you pick or download a base image. It works on a Mac that has never had any of this installed.

**Requirements:** Apple Silicon Mac, macOS 15 or later, Homebrew (recommended). macOS base images are 25–35 GB to download; Linux images are about 1–3 GB.

## How it works

```mermaid
flowchart LR
    R[(Image registry<br/>ghcr.io)] -->|download once| C[Download cache]
    C -->|clone ~0 bytes| B[Base image<br/>your tools & settings]
    B -->|clone ~1 s| S[Sandbox<br/>deleted on shutdown]
    B -->|clone| P[Persistent VM<br/>keeps its data]
    B -.->|Boot & Edit → Apply| B
    A{{AI agent}} -->|MCP| S
    A -->|MCP| P
```

Every arrow is an APFS copy-on-write clone. A clone only uses new disk space for what changes inside it, and the base image is never modified by its clones.

## Screenshots

<table>
<tr>
<td><img src="docs/screenshots/download-images.png" alt="Image catalog with download sizes"><p align="center"><sub>Live image catalog with sizes</sub></p></td>
<td><img src="docs/screenshots/base-images.png" alt="Base images"><p align="center"><sub>Base images with safe Boot &amp; Edit</sub></p></td>
</tr>
<tr>
<td><img src="docs/screenshots/ai-agents.png" alt="AI agents one-click setup"><p align="center"><sub>One-click MCP setup for agents</sub></p></td>
<td><img src="docs/screenshots/storage.png" alt="Storage and pruning"><p align="center"><sub>Real disk usage and pruning</sub></p></td>
</tr>
</table>

## Features in detail

<details>
<summary><b>🛡️ Sandboxes</b></summary>

- Clone any base image and boot it in about a second.
- **Read-only folders**: share Mac folders the sandbox can read but never change.
- **Copy in**: send files or folders into a chosen folder inside the sandbox (drag and drop onto a running sandbox works too). Files only travel Mac → VM.
- Clipboard and audio are **off by default**. Physical USB devices are never passed through.
- **Open with**: a VM window, a shell in your Mac's Terminal, or both. Linux defaults to Terminal, since server images have no desktop.
- Deleted completely on shutdown, on quit, on Ctrl-C, or when the terminal closes. Orphans from crashes are reaped automatically.
- Respects Apple's limit of 2 macOS VMs running at once; Linux has no such limit.

</details>

<details>
<summary><b>🧱 Base images</b></summary>

- Adopt a VM you already have, download one from the catalog, or install fresh from an Apple restore image (IPSW).
- **Boot & Edit** works on a copy (`<base>-editing`). **Apply** swaps it in; **Discard** throws it away. VMs already cloned from the old version keep working.
- Choose **one default base**, or **separate macOS and Linux defaults** with their own sidebar pages. In separate mode you pick which OS plain `sandbox` launches.
- Adjust CPU, memory, disk size and display resolution.

</details>

<details>
<summary><b>💾 Persistent VMs</b></summary>

- Create from a base, from a registry image, or adopt an existing VM.
- Per-VM folder access: add, remove, enable or disable folders, read-only or read-write. Changes apply on the next boot, with a **Save & Restart** button.
- Per-VM network mode and clipboard and audio settings.
- Start with a window, headless, or straight into Terminal. Copy the IP or SSH command, or send files.

</details>

<details>
<summary><b>🌐 Networking</b></summary>

| Mode | Internet | Home network (LAN) | Other VMs | This Mac |
|---|:---:|:---:|:---:|:---:|
| **Internet only** (default) | ✅ | ❌ | ❌ | ❌ |
| **Offline** | ❌ | ❌ | ❌ | ❌ |
| **Full network** | ✅ | ✅ | ✅ | ✅ |

Isolation is provided by Softnet, a small packet filter from the Tart team that needs a one-time administrator approval. Enclave asks for it with the standard macOS password dialog. `scripts/softnet-cleanup.sh` shows or undoes Softnet's system changes.

In *Internet only* mode the VM's gateway, which is your Mac, is blocked too (`--net-softnet-block=@host`), so services on your Mac aren't reachable from the sandbox. The gateway serves no DNS, so Enclave points the guest at public resolvers (1.1.1.1 and 9.9.9.9) once it boots.

> [!NOTE]
> Versions before 0.2.1 left the gateway reachable in *Internet only* mode. Update, or use **Offline** for code you don't trust at all.

</details>

<details>
<summary><b>📦 Images &amp; storage</b></summary>

- The catalog finds macOS releases from Cirrus Labs' image templates, tags from the ghcr.io registry API, and Apple restore images from ipsw.me. It refreshes automatically.
- Download size and disk size come from each image's manifest, before you download.
- Images you already have show **Already downloaded**. Creating a base or VM from them reuses the download (no extra space).
- Smooth download progress with amount, speed and time left.
- Prune the download cache (everything, older than N days, or down to a size budget), and clean up temp files and orphaned sandboxes.

</details>

<details>
<summary><b>🔔 Notifications &amp; menu bar</b></summary>

- macOS notifications when sandboxes and VMs are created, started, stopped or deleted, and when downloads finish or fail. Changes made from the CLI are included while the app runs.
- A menu bar item for quick sandboxes and stopping running VMs.

</details>

## Command line

The app bundles a `sandbox` CLI that shares the same state. Install it from **Command Line → Install**, or run it from `Enclave.app/Contents/Helpers/sandbox`.

```bash
sandbox                                # disposable sandbox from your default base
sandbox linux --terminal               # Linux sandbox inside this terminal; destroyed on exit
sandbox mac --offline -r ~/Downloads   # macOS, no network, Downloads shared read-only
sandbox -s ./installer.pkg:~/Desktop   # copy a file in
sandbox shell                          # shell in the newest running sandbox

sandbox base edit                      # boot a copy of the default base, then apply or discard
sandbox base create ubuntu --from ghcr.io/cirruslabs/ubuntu:latest --default
sandbox vm create dev && sandbox vm share dev ~/code --rw && sandbox vm start dev

sandbox images                         # live catalog with download sizes
sandbox storage && sandbox prune --older-than 14
sandbox config bases split             # separate macOS / Linux defaults
sandbox agents connect all             # register the MCP server with your AI agents
```

Run `sandbox help` for everything.

## 🤖 AI agents (MCP server)

`sandbox mcp` is a [Model Context Protocol](https://modelcontextprotocol.io) server over stdio: no network port, no API key. Connect it from **Enclave → AI Agents** with one click for **Claude Code**, **Codex**, **OpenCode** and **Antigravity**, or with `sandbox agents connect <name>`. Copy-paste setup is included for Claude Desktop, Cursor, Windsurf, Gemini CLI, VS Code and Zed.

Then just ask:

> *"Make me an Ubuntu VM with Node 22 and share ~/code read-only."*<br>
> *"Run my test suite on Linux and tell me what fails."*<br>
> *"Create a macOS base image with Xcode command line tools installed."*

| Area | Tools |
|---|---|
| Discover | `get_status` · `list_vms` · `list_images` · `storage_report` |
| Run code on another OS | `run_ephemeral`: boot, copy in, set up, run, collect output, destroy, in one call |
| Work in a sandbox | `create_sandbox` · `run_command` · `write_file` · `read_file` · `copy_to_vm` · `destroy_sandbox` · `open_terminal` |
| Persistent VMs | `create_vm` · `start_vm` · `stop_vm` · `configure_vm` · `delete_vm` |
| Images | `download_image` · `create_base_image` · `customize_base_image` · `set_default_base` · `delete_base_image` · `prune_cache` · `get_job` |

**Built to be safe to hand to an agent:**
- 🔐 **Permissions you control.** Full network, read-write folder sharing and deleting your items are off by default.
- 🧯 **Self-cleaning sandboxes.** Agent sandboxes are internet-only, limited in number, auto-destroy after a time limit, and are destroyed when the agent session ends.
- ✋ **Explicit confirmation.** Destructive tools need `confirm: true` and carry MCP `destructiveHint` annotations, so your agent asks first.
- ↪️ **One-way files.** Files go from your Mac into VMs only. Results come back as output.
- ♻️ **All-or-nothing base changes.** `customize_base_image` works on a copy, and any failed step leaves the original untouched.

## Build from source

```bash
git clone https://github.com/tmepy/enclave.git
cd enclave
scripts/build-app.sh --install     # builds Enclave.app into ~/Applications
```

Needs Xcode 16+ / Swift 6. There are no third-party Swift dependencies.

| Path | Contents |
|---|---|
| `Sources/EnclaveCore` | VM engine wrapper, shared state, sandbox lifecycle and cleanup, catalog, storage, installers, agent integrations |
| `Sources/Enclave` | SwiftUI app |
| `Sources/sandbox` | `sandbox` CLI and MCP server |
| `scripts/` | App bundling, icon generation, Softnet cleanup |

## Security model

- VMs run under Apple's Virtualization.framework through Tart, as your user. Enclave itself needs no special privileges.
- Folder sharing uses virtiofs. Read-only shares are enforced by the host, so writes from the guest fail with *Operation not permitted*.
- Each clone gets a random MAC address. Clipboard, audio and USB are off for sandboxes.
- Teardown runs `tart delete`, then checks the VM folder is gone and removes staging copies and logs.
- What Enclave can't erase: macOS DHCP lease records and unified logs. Deleted VM disks become free space; they aren't securely wiped.

## Roadmap

Enclave is under active development. Coming next:

- 🐧 **x86 Linux:** run Intel (x86-64) distros and binaries through emulation, with Rosetta where possible.
- 🪟 **Windows:** Windows 11 on ARM sandboxes and persistent VMs with the same base-image workflow.
- 🖥️ **Linux and Windows hosts:** the same app and CLI on KVM/QEMU and Hyper-V machines.
- ✍️ **Signed and notarized releases**, plus a Homebrew cask (`brew install --cask enclave`).
- 🧩 **Snapshots** for persistent VMs, and one-click "promote this VM to a base image".
- 📊 **Agent activity view** in the app: live jobs and logs for what connected agents are doing.
- 🌍 **Per-sandbox firewall rules** (allow-lists of domains or CIDRs) on top of Softnet.
- 🖼️ **Desktop Linux images** with a graphical session ready out of the box.

## License

Enclave is **source-available** under the [PolyForm Noncommercial License 1.0.0](LICENSE.md).

- ✅ Free to use, study, modify and share for **personal**, hobby, research and educational use, and by non-profits, schools and government bodies.
- ❌ **Commercial use is not allowed** under this licence. For commercial licensing, open an issue to get in touch.

Enclave drives [Tart](https://github.com/openai/tart) and [Softnet](https://github.com/openai/softnet), which you install separately and which have their own licences.

## Acknowledgements

Built on [Tart](https://github.com/openai/tart) and [Softnet](https://github.com/openai/softnet), with VM images from [Cirrus Labs](https://github.com/cirruslabs/macos-image-templates), all running on Apple's Virtualization.framework.

<div align="center"><sub>Made by Srijan Mitra</sub></div>
