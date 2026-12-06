import Foundation

public struct CatalogRepo: Codable, Hashable, Identifiable, Sendable {
    public var repo: String          // e.g. "cirruslabs/macos-tahoe-base"
    public var os: String            // "macOS" | "Linux"
    public var release: String       // "tahoe", "ubuntu"...
    public var flavor: String        // "vanilla" | "base" | "xcode" | "linux"
    public var version: String?      // e.g. "26" for macOS codenames
    public var tags: [String]
    public var id: String { repo }
    public var registry: String { "ghcr.io" }
    public func ref(_ tag: String) -> String { "\(registry)/\(repo):\(tag)" }

    public var title: String {
        if os == "Linux" { return release.capitalized }
        let name = release.split(separator: "-").map { $0.capitalized }.joined(separator: " ")
        return "macOS \(name)" + (version.map { " (\($0))" } ?? "")
    }
    public var summary: String {
        switch flavor {
        case "vanilla": return "Clean macOS with only SSH enabled. No guest agent, so no file copying into it."
        case "base": return "macOS with Homebrew, common CLI tools and the Tart guest agent. Recommended for sandboxes."
        case "xcode": return "Base + Xcode and simulators. Large (100 GB+)."
        default: return "ARM64 server image with the guest agent. No desktop: use Open in Terminal. Shared folders mount at /mnt/shared."
        }
    }
    public var credentials: String { os == "Linux" ? "admin / admin" : "admin / admin" }
}

/// Size of an image before downloading it, from its registry manifest.
public struct ImageSize: Codable, Hashable, Sendable {
    public var downloadBytes: Int64     // compressed layers: what actually comes over the network
    public var diskBytes: Int64?        // virtual disk size once unpacked (sparse; real usage is lower)
    public var fetched: Date
    public var summary: String {
        var s = "\(Storage.format(downloadBytes)) download"
        if let d = diskBytes, d > 0 { s += " · \(Storage.format(d)) disk" }
        return s
    }
}

public struct IPSWEntry: Codable, Hashable, Identifiable, Sendable {
    public var version: String
    public var build: String
    public var url: String
    public var sizeBytes: Int64
    public var released: String
    public var id: String { build }
}

public struct Catalog: Codable, Sendable {
    public var fetched: Date
    public var repos: [CatalogRepo]
    public var ipsws: [IPSWEntry]
    public var errors: [String] = []

    public var macOS: [CatalogRepo] { repos.filter { $0.os == "macOS" } }
    public var linux: [CatalogRepo] { repos.filter { $0.os == "Linux" } }
}

/// Discovers downloadable images from the web, so new macOS releases show up
/// without an app update:
///  * macOS codenames come from cirruslabs/macos-image-templates (vanilla-*.pkr.hcl)
///  * tags for each image come from the ghcr.io registry API
///  * raw Apple restore images (IPSW) come from ipsw.me
public enum CatalogService {
    static let knownVersions = ["monterey": "12", "ventura": "13", "sonoma": "14", "sequoia": "15", "tahoe": "26", "golden-gate": "27"]
    static let fallbackCodenames = ["golden-gate", "tahoe", "sequoia", "sonoma"]
    static let linuxRepos = ["ubuntu", "debian", "fedora"]
    static let maxAge: TimeInterval = 6 * 3600

    public static func cached() -> Catalog? {
        guard let d = try? Data(contentsOf: Paths.catalogFile) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(Catalog.self, from: d)
    }

    public static func load(forceRefresh: Bool = false) async -> Catalog {
        if !forceRefresh, let c = cached(), Date().timeIntervalSince(c.fetched) < maxAge, !c.repos.isEmpty { return c }
        let fresh = await fetch()
        if fresh.repos.isEmpty, let c = cached() { var c2 = c; c2.errors = fresh.errors; return c2 }
        Paths.ensure()
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = .prettyPrinted
        try? enc.encode(fresh).write(to: Paths.catalogFile)
        return fresh
    }

    static func getJSON(_ url: String, headers: [String: String] = [:]) async throws -> Any {
        var req = URLRequest(url: URL(string: url)!)
        req.timeoutInterval = 20
        req.setValue("Enclave", forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            throw EnclaveError("\(url) → HTTP \(h.statusCode)")
        }
        return try JSONSerialization.jsonObject(with: data)
    }

    static func ghcrToken(_ repo: String) async throws -> String {
        let tok = try await getJSON("https://ghcr.io/token?scope=repository:\(repo):pull") as? [String: Any]
        guard let token = tok?["token"] as? String else { throw EnclaveError("No registry token for \(repo)") }
        return token
    }

    // MARK: sizes

    static let sizeLock = NSLock()
    nonisolated(unsafe) static var sizeCache: [String: ImageSize] = {
        guard let d = try? Data(contentsOf: Paths.support.appendingPathComponent("sizes.json")) else { return [:] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([String: ImageSize].self, from: d)) ?? [:]
    }()

    public static func cachedSize(repo: String, tag: String) -> ImageSize? {
        sizeLock.lock(); defer { sizeLock.unlock() }
        guard let s = sizeCache["\(repo):\(tag)"], Date().timeIntervalSince(s.fetched) < maxAge else { return nil }
        return s
    }

    /// Sum of layer sizes in the manifest = bytes `tart pull` downloads.
    public static func size(repo: String, tag: String) async throws -> ImageSize {
        if let c = cachedSize(repo: repo, tag: tag) { return c }
        let token = try await ghcrToken(repo)
        let accept = "application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.v2+json"
        var m = try await getJSON("https://ghcr.io/v2/\(repo)/manifests/\(tag)", headers: ["Authorization": "Bearer \(token)", "Accept": accept]) as? [String: Any]
        if let manifests = m?["manifests"] as? [[String: Any]] {   // multi-platform index: take arm64 (or first)
            let pick = manifests.first { (($0["platform"] as? [String: Any])?["architecture"] as? String) == "arm64" } ?? manifests.first
            if let digest = pick?["digest"] as? String {
                m = try await getJSON("https://ghcr.io/v2/\(repo)/manifests/\(digest)", headers: ["Authorization": "Bearer \(token)", "Accept": accept]) as? [String: Any]
            }
        }
        let layers = m?["layers"] as? [[String: Any]] ?? []
        guard !layers.isEmpty else { throw EnclaveError("No layers in manifest for \(repo):\(tag)") }
        let download = layers.reduce(Int64(0)) { $0 + ((($1["size"] as? NSNumber)?.int64Value) ?? 0) }
        let ann = m?["annotations"] as? [String: Any]
        let disk = (ann?["org.cirruslabs.tart.uncompressed-disk-size"] as? String).flatMap(Int64.init)
        let size = ImageSize(downloadBytes: download, diskBytes: disk, fetched: Date())
        sizeLock.lock()
        sizeCache["\(repo):\(tag)"] = size
        let snapshot = sizeCache
        sizeLock.unlock()
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        Paths.ensure()
        try? enc.encode(snapshot).write(to: Paths.support.appendingPathComponent("sizes.json"))
        return size
    }

    public static func ghcrTags(_ repo: String) async throws -> [String] {
        let token = try await ghcrToken(repo)
        let j = try await getJSON("https://ghcr.io/v2/\(repo)/tags/list?n=1000", headers: ["Authorization": "Bearer \(token)"]) as? [String: Any]
        return sortTags((j?["tags"] as? [String]) ?? [])
    }

    /// "latest" first, then newest version first; betas/RCs after releases.
    public static func sortTags(_ tags: [String]) -> [String] {
        func key(_ t: String) -> ([Int], Int) {
            let prefix = t.prefix { $0.isNumber || $0 == "." }
            let nums = prefix.split(separator: ".").compactMap { Int($0) }
            let pre = t.contains("beta") || t.contains("rc") ? 0 : 1
            return (nums, pre)
        }
        return tags.sorted { a, b in
            if a == "latest" { return true }
            if b == "latest" { return false }
            let ka = key(a), kb = key(b)
            if ka.0.isEmpty != kb.0.isEmpty { return !ka.0.isEmpty }
            if ka.0 != kb.0 { return kb.0.lexicographicallyPrecedes(ka.0) }
            if ka.1 != kb.1 { return ka.1 > kb.1 }
            return a > b
        }
    }

    static func codenames() async -> ([String], String?) {
        do {
            let j = try await getJSON("https://api.github.com/repos/cirruslabs/macos-image-templates/contents/templates")
            let names = (j as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
                .filter { $0.hasPrefix("vanilla-") && $0.hasSuffix(".pkr.hcl") }
                .map { String($0.dropFirst("vanilla-".count).dropLast(".pkr.hcl".count)) }
            if !names.isEmpty { return (names, nil) }
            return (fallbackCodenames, "Template list empty; using built-in list")
        } catch {
            return (fallbackCodenames, "Could not list macOS releases (\(error.localizedDescription)); using built-in list")
        }
    }

    public static func fetch() async -> Catalog {
        var errors: [String] = []
        let (names, err) = await codenames()
        if let err { errors.append(err) }

        var jobs: [(os: String, release: String, flavor: String)] = []
        for n in names { for f in ["base", "vanilla", "xcode"] { jobs.append(("macOS", n, f)) } }
        for l in linuxRepos { jobs.append(("Linux", l, "linux")) }

        let repos = await withTaskGroup(of: CatalogRepo?.self) { group in
            for j in jobs {
                group.addTask {
                    let repo = j.os == "Linux" ? "cirruslabs/\(j.release)" : "cirruslabs/macos-\(j.release)-\(j.flavor)"
                    guard let tags = try? await ghcrTags(repo), !tags.isEmpty else { return nil }
                    return CatalogRepo(repo: repo, os: j.os, release: j.release, flavor: j.flavor, version: nil, tags: tags)
                }
            }
            var out: [CatalogRepo] = []
            for await r in group { if let r { out.append(r) } }
            return out
        }

        // Derive the macOS major version for each codename from vanilla tags.
        var versions: [String: String] = knownVersions
        for r in repos where r.flavor == "vanilla" {
            if let v = r.tags.first(where: { $0.first?.isNumber == true }), let major = v.split(separator: ".").first {
                versions[r.release] = String(major)
            }
        }
        let withVersions = repos.map { r -> CatalogRepo in
            var r = r; if r.os == "macOS" { r.version = versions[r.release] }; return r
        }
        let flavorOrder = ["base": 0, "vanilla": 1, "xcode": 2, "linux": 3]
        let sorted = withVersions.sorted { a, b in
            if a.os != b.os { return a.os == "macOS" }
            let va = Int(a.version ?? "") ?? 0, vb = Int(b.version ?? "") ?? 0
            if va != vb { return va > vb }
            if a.release != b.release { return a.release < b.release }
            return (flavorOrder[a.flavor] ?? 9) < (flavorOrder[b.flavor] ?? 9)
        }
        if sorted.isEmpty { errors.append("Could not reach ghcr.io") }

        var ipsws: [IPSWEntry] = []
        do {
            let j = try await getJSON("https://api.ipsw.me/v4/device/VirtualMac2,1?type=ipsw") as? [String: Any]
            for f in (j?["firmwares"] as? [[String: Any]] ?? []).prefix(12) {
                ipsws.append(IPSWEntry(version: f["version"] as? String ?? "?", build: f["buildid"] as? String ?? "?",
                                       url: f["url"] as? String ?? "", sizeBytes: (f["filesize"] as? NSNumber)?.int64Value ?? 0,
                                       released: String((f["releasedate"] as? String ?? "").prefix(10))))
            }
        } catch {
            errors.append("Could not list Apple restore images (\(error.localizedDescription))")
        }
        return Catalog(fetched: Date(), repos: sorted, ipsws: ipsws, errors: errors)
    }

    /// The image the setup assistant suggests: newest macOS "base" image.
    public static func recommended(_ c: Catalog) -> CatalogRepo? {
        c.macOS.first { $0.flavor == "base" }
    }
}
