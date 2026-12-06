import Foundation

/// Opens a shell inside a VM in the Mac's terminal app.
///
/// Uses the Tart guest agent (`tart exec -it`), so it needs no password, no
/// SSH and no network: it works even for Offline sandboxes. If the guest has
/// no agent (vanilla macOS images), it falls back to SSH as admin.
public enum TerminalLauncher {
    /// `tart exec` doesn't forward the terminal type, so full-screen programs
    /// (htop, vim, less) fail with "Error opening terminal: unknown". Set a
    /// TERM every guest has terminfo for, start in the home folder, then run
    /// a login shell.
    public static func shell(for os: GuestOS) -> [String] {
        let sh = os == .macOS ? "/bin/zsh" : "/bin/bash"
        let script = "cd ~ 2>/dev/null; export TERM=xterm-256color COLORTERM=truecolor; " +
            "[ -n \"$LANG\" ] || export LANG=C.UTF-8; exec \(sh) -l"
        return ["/bin/sh", "-c", script]
    }

    /// The script the terminal runs. It deletes itself once it starts.
    static func script(vm: String, os: GuestOS, tart: String) -> String {
        let q = Shell.quote
        let sh = shell(for: os).map(q).joined(separator: " ")
        return """
        #!/bin/zsh
        rm -f "$0"
        TART=\(q(tart)); VM=\(q(vm))
        printf '\\e]0;%s\\a' "$VM"
        clear
        echo "Enclave · connecting to $VM (\(os.title))…"
        for i in {1..90}; do
          "$TART" exec "$VM" /bin/sh -c true >/dev/null 2>&1 && break
          if ! "$TART" list --format json 2>/dev/null | grep -q "\\"Name\\" : \\"$VM\\""; then echo "$VM no longer exists."; exit 1; fi
          sleep 2
        done
        if "$TART" exec "$VM" /bin/sh -c true >/dev/null 2>&1; then
          clear
          "$TART" exec -it "$VM" \(sh)
          echo; echo "[Disconnected from $VM. The VM keeps running until you shut it down in Enclave.]"
        else
          echo "Guest agent not available; trying SSH (password: admin)…"
          IP="$("$TART" ip "$VM" --wait 60)" && ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null admin@"$IP"
        fi
        """
    }

    /// Writes a self-deleting .command file and opens it with the user's
    /// default terminal app (Terminal, or e.g. iTerm if they set it as default).
    public static func open(vm: String, os: GuestOS, tart: Tart) throws {
        let dir = Paths.support.appendingPathComponent("terminal")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("\(vm)-\(Int(Date().timeIntervalSince1970)).command")
        try script(vm: vm, os: os, tart: tart.path).write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        if let dry = ProcessInfo.processInfo.environment["ENCLAVE_TERMINAL_DRYRUN"] {   // testing: don't open a window
            try? FileManager.default.removeItem(atPath: dry)
            try FileManager.default.moveItem(atPath: file.path, toPath: dry)
            return
        }
        let r = try Shell.run("/usr/bin/open", [file.path])
        if !r.ok { throw EnclaveError("Couldn't open a terminal: \(r.combinedError)") }
    }

    /// Run an interactive shell in the *current* terminal (CLI use).
    ///
    /// Must not use Foundation's `Process`: it starts the child in its own
    /// process group, which is then not the terminal's foreground group, so
    /// tart's first keyboard read fails with EIO and tart aborts. posix_spawn
    /// without SETPGROUP keeps tart in our (foreground) group, and resets
    /// signal handling so Ctrl-C and friends reach it normally.
    @discardableResult
    public static func attach(vm: String, os: GuestOS, tart: Tart) -> Int32 {
        let argv = [tart.path, "exec", "-it", vm] + shell(for: os)
        let envp = Shell.environment.map { "\($0.key)=\($0.value)" }

        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for sig in [SIGINT, SIGQUIT, SIGHUP, SIGTERM, SIGTSTP, SIGTTIN, SIGTTOU, SIGPIPE, SIGWINCH] { sigaddset(&defaults, sig) }
        posix_spawnattr_setsigdefault(&attr, &defaults)
        var noMask = sigset_t()
        sigemptyset(&noMask)
        posix_spawnattr_setsigmask(&attr, &noMask)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        let cArgs = argv.map { strdup($0) } + [nil]
        let cEnv = envp.map { strdup($0) } + [nil]
        defer { cArgs.forEach { free($0) }; cEnv.forEach { free($0) } }

        var pid: pid_t = 0
        guard posix_spawn(&pid, tart.path, nil, &attr, cArgs, cEnv) == 0 else { return 1 }

        // While tart owns the terminal, our own Ctrl-C/Ctrl-\ must not kill us
        // (we still have cleanup to do); tart receives them too and handles them.
        let oldInt = signal(SIGINT, SIG_IGN), oldQuit = signal(SIGQUIT, SIG_IGN)
        defer { signal(SIGINT, oldInt); signal(SIGQUIT, oldQuit) }

        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        if (status & 0x7f) == 0 { return (status >> 8) & 0xff }   // exited normally
        return 128 + (status & 0x7f)                               // killed by a signal
    }
}
