import Foundation

public struct ShellResult: Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String
    public var ok: Bool { status == 0 }
    public var combinedError: String {
        let e = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return e.isEmpty ? stdout.trimmingCharacters(in: .whitespacesAndNewlines) : e
    }
}

public struct EnclaveError: LocalizedError, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
    public var description: String { message }
}

/// Minimal process helpers. Everything Enclave does to VMs goes through these
/// (and from there through the `tart` binary).
public enum Shell {
    /// PATH used for every child process, so the GUI app (which launches with a
    /// bare PATH) finds the same tools the terminal does.
    public static var searchPath: String {
        let extra = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let current = ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":").map(String.init) ?? []
        var seen = Set<String>(); var out: [String] = []
        for p in current + extra where seen.insert(p).inserted { out.append(p) }
        return out.joined(separator: ":")
    }

    public static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = searchPath
        return env
    }

    public static func which(_ name: String) -> String? {
        for dir in searchPath.split(separator: ":") {
            let p = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    /// Run to completion, capturing stdout/stderr.
    @discardableResult
    public static func run(_ exe: String, _ args: [String], stdin: FileHandle? = nil,
                           env: [String: String]? = nil) throws -> ShellResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = env ?? environment
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = stdin ?? FileHandle.nullDevice
        try p.run()
        var outData = Data(), errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async { outData = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.wait()
        p.waitUntilExit()
        return ShellResult(status: p.terminationStatus,
                           stdout: String(decoding: outData, as: UTF8.self),
                           stderr: String(decoding: errData, as: UTF8.self))
    }

    /// Run with optional stdin bytes and a hard timeout. Output is captured
    /// (and capped) so a chatty command can't exhaust memory.
    public static func runLimited(_ exe: String, _ args: [String], stdinData: Data? = nil,
                                  timeout: TimeInterval, maxBytes: Int = 4_000_000) throws -> (result: ShellResult, timedOut: Bool) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = environment
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out; p.standardError = err
        p.standardInput = stdinData == nil ? FileHandle.nullDevice : inp
        try p.run()
        if let d = stdinData {
            DispatchQueue.global().async { inp.fileHandleForWriting.write(d); try? inp.fileHandleForWriting.close() }
        }
        var timedOut = false
        let killer = DispatchWorkItem { if p.isRunning { timedOut = true; p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        func drain(_ h: FileHandle) -> Data {
            var buf = Data()
            while true {
                let chunk = h.availableData
                if chunk.isEmpty { break }
                if buf.count < maxBytes { buf.append(chunk.prefix(maxBytes - buf.count)) }
            }
            return buf
        }
        var o = Data(), e = Data()
        let g = DispatchGroup()
        g.enter(); DispatchQueue.global().async { o = drain(out.fileHandleForReading); g.leave() }
        g.enter(); DispatchQueue.global().async { e = drain(err.fileHandleForReading); g.leave() }
        p.waitUntilExit()
        killer.cancel()
        _ = g.wait(timeout: .now() + 5)
        return (ShellResult(status: p.terminationStatus, stdout: String(decoding: o, as: UTF8.self),
                            stderr: String(decoding: e, as: UTF8.self)), timedOut)
    }

    /// Run to completion, delivering output line by line (stdout and stderr
    /// merged). Progress output that uses carriage returns is split too.
    @discardableResult
    public static func stream(_ exe: String, _ args: [String], env: [String: String]? = nil,
                              onLine: @escaping (String) -> Void) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = env ?? environment
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        try p.run()
        var buffer = Data()
        let handle = pipe.fileHandleForReading
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let idx = buffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                let line = String(decoding: buffer[buffer.startIndex..<idx], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...idx)
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { onLine(trimmed) }
            }
        }
        if !buffer.isEmpty { onLine(String(decoding: buffer, as: UTF8.self)) }
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// Run a shell snippet with administrator privileges (macOS password dialog).
    public static func runAsAdmin(_ script: String) throws {
        let escaped = script.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let r = try run("/usr/bin/osascript", ["-e", "do shell script \"\(escaped)\" with administrator privileges"])
        if !r.ok { throw EnclaveError("Administrator action failed: \(r.combinedError)") }
    }

    /// Single-quote a string for /bin/sh.
    public static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

public extension String {
    var expandingTilde: String { (self as NSString).expandingTildeInPath }
}
