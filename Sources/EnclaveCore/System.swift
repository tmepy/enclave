import Foundation
import CryptoKit

public struct StorageReport: Sendable {
    public var vmsBytes: Int64 = 0
    public var ociCacheBytes: Int64 = 0
    public var ipswCacheBytes: Int64 = 0
    public var tmpBytes: Int64 = 0
    public var stagingBytes: Int64 = 0
    public var freeBytes: Int64 = 0
    public var perVM: [String: Int64] = [:]
    public var total: Int64 { vmsBytes + ociCacheBytes + ipswCacheBytes + tmpBytes + stagingBytes }
    public init() {}
}

public enum Storage {
    /// Real on-disk usage via `du` (sparse disks and shared cache blobs make
    /// tart's own size column add up wrong).
    public static func du(_ url: URL) -> Int64 {
        guard FileManager.default.fileExists(atPath: url.path),
              let r = try? Shell.run("/usr/bin/du", ["-sk", url.path]), r.ok,
              let kb = Int64(r.stdout.split(separator: "\t").first ?? "") else { return 0 }
        return kb * 1024
    }

    public static func report(perVM: Bool = true) -> StorageReport {
        var r = StorageReport()
        let h = Tart.home
        r.vmsBytes = du(h.appendingPathComponent("vms"))
        r.ociCacheBytes = du(h.appendingPathComponent("cache/OCIs"))
        r.ipswCacheBytes = du(h.appendingPathComponent("cache/IPSWs"))
        r.tmpBytes = du(h.appendingPathComponent("tmp"))
        r.stagingBytes = du(Paths.staging)
        if let attrs = try? URL(fileURLWithPath: h.path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let free = attrs.volumeAvailableCapacityForImportantUsage {
            r.freeBytes = free
        }
        if perVM, let items = try? FileManager.default.contentsOfDirectory(at: h.appendingPathComponent("vms"), includingPropertiesForKeys: nil) {
            for i in items { r.perVM[i.lastPathComponent] = du(i) }
        }
        return r
    }

    public static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// Installs tart on a Mac that doesn't have it.
public enum Installer {
    public static var brewPath: String? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static let brewTap = "openai/tools"
    public static let brewFormulae = ["openai/tools/tart", "openai/tools/softnet"]
    public static var trustCommand: String { "brew trust --formula " + brewFormulae.joined(separator: " ") }
    public static var manualCommands: String { "brew tap \(brewTap)\n\(trustCommand)\nbrew install \(brewFormulae.joined(separator: " "))" }

    /// Homebrew 5+ refuses to load formulae from taps you haven't trusted.
    public struct TrustRequired: LocalizedError {
        public let formulae: [String]
        public var errorDescription: String? {
            "Homebrew needs your permission to trust \(formulae.joined(separator: ", ")) before installing."
        }
    }

    static var brewEnv: [String: String] {
        var env = Shell.environment
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        env["HOMEBREW_NO_ENV_HINTS"] = "1"
        return env
    }

    /// Formulae Homebrew would currently refuse to load.
    public static func untrustedFormulae() -> [String] {
        guard let brew = brewPath else { return [] }
        return brewFormulae.filter { f in
            guard let r = try? Shell.run(brew, ["info", f], env: brewEnv) else { return false }
            return !r.ok && (r.stderr + r.stdout).lowercased().contains("untrusted")
        }
    }

    /// Trust only the specific formulae Enclave needs (not the whole tap).
    /// This is a per-user Homebrew setting (~/.homebrew/trust.json); it
    /// needs no administrator rights, and Homebrew refuses to run as root.
    public static func trustFormulae(_ formulae: [String] = brewFormulae, onLine: @escaping (String) -> Void = { _ in }) throws {
        guard let brew = brewPath else { throw EnclaveError("Homebrew not found") }
        let code = try Shell.stream(brew, ["trust", "--formula"] + formulae, env: brewEnv, onLine: onLine)
        if code != 0 { throw EnclaveError("brew trust failed (exit \(code)). Run it yourself:\n\(trustCommand)") }
    }

    /// Tap → (trust check) → install. Throws `TrustRequired` instead of
    /// trusting anything on its own; the caller asks the user first.
    public static func installWithBrew(trustApproved: Bool = false, onLine: @escaping (String) -> Void) throws {
        guard let brew = brewPath else { throw EnclaveError("Homebrew not found") }
        onLine("brew tap \(brewTap)")
        var code = try Shell.stream(brew, ["tap", brewTap], env: brewEnv, onLine: onLine)
        if code != 0 { throw EnclaveError("brew tap \(brewTap) failed (exit \(code))") }
        let untrusted = untrustedFormulae()
        if !untrusted.isEmpty {
            guard trustApproved else { throw TrustRequired(formulae: untrusted) }
            onLine(trustCommand)
            try trustFormulae(untrusted, onLine: onLine)
        }
        onLine("brew install \(brewFormulae.joined(separator: " "))")
        code = try Shell.stream(brew, ["install"] + brewFormulae, env: brewEnv, onLine: onLine)
        if code != 0 { throw EnclaveError("brew install failed (exit \(code))") }
    }

    /// Download the latest GitHub release of tart, verify its SHA-256 against
    /// the published checksums file, and unpack tart.app into Enclave's tools dir.
    public static func installDirect(onProgress: @escaping (Double?, String) -> Void) async throws {
        onProgress(nil, "Looking up latest tart release")
        let rel = try await CatalogService.getJSON("https://api.github.com/repos/openai/tart/releases/latest") as? [String: Any]
        let assets = rel?["assets"] as? [[String: Any]] ?? []
        func asset(_ pred: (String) -> Bool) -> URL? {
            (assets.first { pred($0["name"] as? String ?? "") }?["browser_download_url"] as? String).flatMap(URL.init(string:))
        }
        guard let tarURL = asset({ $0 == "tart.tar.gz" }),
              let sumURL = asset({ $0.contains("checksums") }) else { throw EnclaveError("Release assets not found") }

        onProgress(0.1, "Downloading checksums")
        let (sumData, _) = try await URLSession.shared.data(from: sumURL)
        let sums = String(decoding: sumData, as: UTF8.self)
        guard let line = sums.split(separator: "\n").first(where: { $0.hasSuffix("tart.tar.gz") }),
              let expected = line.split(separator: " ").first.map(String.init) else {
            throw EnclaveError("No checksum for tart.tar.gz")
        }

        onProgress(0.2, "Downloading tart.tar.gz")
        let (file, _) = try await URLSession.shared.download(from: tarURL)
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard actual == expected.lowercased() else { throw EnclaveError("Checksum mismatch; refusing to install") }

        onProgress(0.8, "Unpacking")
        Paths.ensure()
        let dest = Paths.toolsDir
        try? FileManager.default.removeItem(at: dest.appendingPathComponent("tart.app"))
        let r = try Shell.run("/usr/bin/tar", ["-xzf", file.path, "-C", dest.path])
        if !r.ok { throw EnclaveError("Unpack failed: \(r.combinedError)") }
        try? FileManager.default.removeItem(at: file)
        guard Tart.locate() != nil else { throw EnclaveError("tart.app not found after unpacking") }
        onProgress(1, "tart installed")
    }

    /// Put the `sandbox` CLI on PATH via a symlink (asks for admin rights if needed).
    public static func installCLI(from binary: String, to dir: String = "/usr/local/bin") throws {
        let link = "\(dir)/sandbox"
        let fm = FileManager.default
        if fm.isWritableFile(atPath: dir) {
            try? fm.removeItem(atPath: link)
            try fm.createSymbolicLink(atPath: link, withDestinationPath: binary)
        } else {
            try Shell.runAsAdmin("mkdir -p \(Shell.quote(dir)) && ln -sf \(Shell.quote(binary)) \(Shell.quote(link))")
        }
    }

    public static func cliInstalledPath() -> String? {
        for p in ["/usr/local/bin/sandbox", "/opt/homebrew/bin/sandbox", "\(NSHomeDirectory())/.local/bin/sandbox"]
        where FileManager.default.fileExists(atPath: p) { return p }
        return nil
    }
}

public struct ExternalTool: Identifiable, Sendable {
    public var id: String { name }
    public var name: String
    public var role: String
    public var license: String
    public var installed: Bool
    public var appPath: String?
    public var cliPath: String?
    public var installCommand: String
    public var homepage: String
}

/// Other virtualization tools Enclave knows how to hand off to.
public enum ExternalTools {
    public static func detect() -> [ExternalTool] {
        func app(_ n: String) -> String? {
            ["/Applications/\(n).app", "\(NSHomeDirectory())/Applications/\(n).app"].first { FileManager.default.fileExists(atPath: $0) }
        }
        let tart = Tart.locate()
        return [
            ExternalTool(name: "Tart", role: "macOS & Linux VMs (Enclave's engine)", license: "Fair Source (FSL-1.1 → Apache 2.0)",
                         installed: tart != nil, appPath: nil, cliPath: tart,
                         installCommand: "brew install openai/tools/tart", homepage: "https://github.com/openai/tart"),
            ExternalTool(name: "Softnet", role: "Network isolation for Tart VMs", license: "Fair Source",
                         installed: Softnet.locate() != nil, appPath: nil, cliPath: Softnet.locate(),
                         installCommand: "brew install openai/tools/softnet", homepage: "https://github.com/openai/softnet"),
            ExternalTool(name: "UTM", role: "GUI VMs, any OS, x86 emulation via QEMU", license: "Apache 2.0",
                         installed: app("UTM") != nil, appPath: app("UTM"), cliPath: Shell.which("utmctl"),
                         installCommand: "brew install --cask utm", homepage: "https://mac.getutm.app"),
            ExternalTool(name: "Apple container", role: "Linux containers, one micro-VM each", license: "Apache 2.0",
                         installed: Shell.which("container") != nil, appPath: nil, cliPath: Shell.which("container"),
                         installCommand: "brew install container", homepage: "https://github.com/apple/container"),
            ExternalTool(name: "Lima", role: "Linux VMs with automatic file sharing (WSL-style)", license: "Apache 2.0",
                         installed: Shell.which("limactl") != nil, appPath: nil, cliPath: Shell.which("limactl"),
                         installCommand: "brew install lima", homepage: "https://lima-vm.io"),
            ExternalTool(name: "OrbStack", role: "Linux machines & Docker", license: "Proprietary",
                         installed: app("OrbStack") != nil, appPath: app("OrbStack"), cliPath: Shell.which("orb"),
                         installCommand: "brew install --cask orbstack", homepage: "https://orbstack.dev"),
            ExternalTool(name: "VMware Fusion", role: "Windows 11 ARM / Linux", license: "Proprietary (free)",
                         installed: app("VMware Fusion") != nil, appPath: app("VMware Fusion"), cliPath: nil,
                         installCommand: "brew install --cask vmware-fusion", homepage: "https://www.vmware.com/products/fusion.html"),
        ]
    }
}
