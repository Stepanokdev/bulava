import Foundation

nonisolated enum CommandEnd: Sendable, Equatable {
    case exited

    case wentQuiet(idle: TimeInterval)

    case hitCeiling(after: TimeInterval)
    case neverStarted
}

struct CommandResult: Sendable {
    let stdout: String
    let stderr: String
    let exitCode: Int32
    let launched: Bool
    var endedBy: CommandEnd = .exited

    var ok: Bool { launched && exitCode == 0 }
    var combined: String {
        if stderr.isEmpty { return stdout }
        if stdout.isEmpty { return stderr }
        return stdout + "\n" + stderr
    }
}

actor ShellEnvironment {
    static let shared = ShellEnvironment()
    private var cached: String?

    func path() -> String {
        if let cached { return cached }
        // The login shell's PATH decides every tool but one: with two Codex installs, the newest
        // answers rather than whichever directory the profile happened to list first.
        let resolved = CodexInstalls.preferNewest(in: Self.probe())
        cached = resolved
        return resolved
    }

    nonisolated private static func probe() -> String {
        let fallback = fallbackPath()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")

        p.arguments = ["-lc", "printf %s \"$PATH\""]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = fallback
        p.environment = env

        let sema = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in sema.signal() }
        do { try p.run() } catch { return fallback }

        if sema.wait(timeout: .now() + 3) == .timedOut {
            p.terminate()
            return fallback
        }
        let data = (try? out.fileHandleForReading.readToEnd()) ?? Data()
        let probed = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return probed.contains("/") ? merge(probed, fallback) : fallback
    }

    nonisolated private static func fallbackPath() -> String {
        let home = NSHomeDirectory()
        var dirs = [
            "\(home)/.local/bin",
            "/opt/homebrew/bin", "/opt/homebrew/sbin",
            "/usr/local/bin",
            "/usr/bin", "/bin", "/usr/sbin", "/sbin",
        ]

        let nvm = "\(home)/.nvm/versions/node"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvm) {
            for v in versions.sorted().reversed() { dirs.append("\(nvm)/\(v)/bin") }
        }
        return dirs.joined(separator: ":")
    }

    nonisolated private static func merge(_ a: String, _ b: String) -> String {
        var seen = Set<String>(); var out = [String]()
        for part in a.split(separator: ":") + b.split(separator: ":") {
            let s = String(part)
            if !s.isEmpty, !seen.contains(s) { seen.insert(s); out.append(s) }
        }
        return out.joined(separator: ":")
    }
}

private nonisolated final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()
    private var finished = false

    func appendOut(_ d: Data) { lock.lock(); out.append(d); lock.unlock() }
    func appendErr(_ d: Data) { lock.lock(); err.append(d); lock.unlock() }

    func take(extraOut: Data, extraErr: Data) -> (String, String)? {
        lock.lock(); defer { lock.unlock() }
        if finished { return nil }
        finished = true
        out.append(extraOut); err.append(extraErr)

        return (String(decoding: out, as: UTF8.self),
                String(decoding: err, as: UTF8.self))
    }
}

private nonisolated final class ProcessRunner: @unchecked Sendable {
    private let process = Process()
    private let outPipe = Pipe()
    private let errPipe = Pipe()
    private let collector = OutputCollector()
    private let completion: (CommandResult) -> Void
    private let lock = NSLock()
    /// Held while a chunk is read off a pipe and stored, and while the end collects what is left.
    /// Without it a chunk read at the moment the process ended was stored after the result had
    /// been taken — `git rev-list --count` printed "1" and the caller got "".
    private let readLock = NSLock()
    private var emitted = false
    private var selfRetain: ProcessRunner?
    private var timeoutItem: DispatchWorkItem?
    private var idleItem: DispatchWorkItem?
    private var idleBudget: TimeInterval?
    private var endedBy: CommandEnd = .exited
    private var onChunk: (@Sendable (String) -> Void)?

    init(completion: @escaping (CommandResult) -> Void) { self.completion = completion }

    func terminateIfRunning() { if process.isRunning { process.terminate() } }
    func cancelTimeout() {
        lock.lock(); let idle = idleItem; idleItem = nil; lock.unlock()
        timeoutItem?.cancel(); idle?.cancel()
    }

    private func bumpIdle() {
        guard let budget = idleBudget else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.endedBy = .wentQuiet(idle: budget); self.lock.unlock()
            self.terminateIfRunning()
        }
        lock.lock(); let previous = idleItem; idleItem = item; lock.unlock()
        previous?.cancel()
        DispatchQueue.global().asyncAfter(deadline: .now() + budget, execute: item)
    }

    func start(script: String, args: [String], cwd: URL?, path: String,
               extraEnv: [String: String], timeout: TimeInterval,
               idle: TimeInterval? = nil,
               stdin: Data? = nil,
               onChunk: (@Sendable (String) -> Void)? = nil) {
        idleBudget = idle
        self.onChunk = onChunk
        selfRetain = self

        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", script, "ns"] + args
        if let cwd { process.currentDirectoryURL = cwd }
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = path
        for (k, v) in extraEnv { env[k] = v }
        process.environment = env
        process.standardOutput = outPipe
        process.standardError = errPipe
        // Something only the started process may read — a secret it is handed — goes through a
        // pipe, never the environment: everything a script starts inherits its environment, and
        // a script starts something (dirname, readlink) before it could unset a variable.
        let inPipe: Pipe? = stdin == nil ? nil : Pipe()
        if let inPipe { process.standardInput = inPipe }

        let collector = self.collector
        let readLock = self.readLock
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            readLock.lock()
            let d = h.availableData
            if !d.isEmpty { collector.appendOut(d) }
            // Nothing read is the end of the pipe, and the handler is called again and again at
            // its end until it is taken off: a command that closed its output and went on running
            // kept a core busy here for as long as it ran (a sample of the app at rest, 24 Dec).
            if d.isEmpty { h.readabilityHandler = nil }
            readLock.unlock()
            guard !d.isEmpty else { return }
            self?.bumpIdle()
            if let onChunk = self?.onChunk { onChunk(String(decoding: d, as: UTF8.self)) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            readLock.lock()
            let d = h.availableData
            if !d.isEmpty { collector.appendErr(d) }
            if d.isEmpty { h.readabilityHandler = nil }
            readLock.unlock()
            guard !d.isEmpty else { return }
            self?.bumpIdle()
        }

        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.endedBy = .hitCeiling(after: timeout); self.lock.unlock()
            self.terminateIfRunning()
        }
        timeoutItem = item
        bumpIdle()
        process.terminationHandler = { [weak self] proc in
            self?.cancelTimeout()
            self?.finish(code: proc.terminationStatus, launched: true)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: item)

        do {
            try process.run()
            if let inPipe, let stdin {
                inPipe.fileHandleForWriting.write(stdin)
                try? inPipe.fileHandleForWriting.close()
            }
        } catch {
            cancelTimeout()
            emit(CommandResult(stdout: "", stderr: "failed to launch: \(error.localizedDescription)",
                               exitCode: -1, launched: false, endedBy: .neverStarted))
        }
    }

    private func finish(code: Int32, launched: Bool) {
        // A reader already past `availableData` finishes storing its chunk before the rest is read
        // and the result taken; one that starts after finds the pipe drained and stores nothing.
        readLock.lock()
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        let restOut = ((try? outPipe.fileHandleForReading.readToEnd()) ?? nil) ?? Data()
        let restErr = ((try? errPipe.fileHandleForReading.readToEnd()) ?? nil) ?? Data()
        let taken = collector.take(extraOut: restOut, extraErr: restErr)
        readLock.unlock()
        guard let (o, e) = taken else { return }
        lock.lock(); let how = endedBy; lock.unlock()
        emit(CommandResult(stdout: o.trimmedTail, stderr: e.trimmedTail,
                           exitCode: code, launched: launched, endedBy: how))
    }

    private func emit(_ r: CommandResult) {
        lock.lock()
        if emitted { lock.unlock(); return }
        emitted = true
        lock.unlock()
        completion(r)

        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil
        onChunk = nil
        selfRetain = nil
    }
}

/// Off the main thread, always. The app's default isolation made this a main-actor type, so every
/// command the app ran — git for the week, the engine's status, a check — set up its pipes and
/// spawned its process on the main thread, and a window being scrolled stood still for it
/// (7 Dec, a call-stack sample of the scroll).
nonisolated enum Shell {

    private static let isolatedProcessTreeWrapper = #"""
    leader=""
    cleanup_group() {
      [ -n "$leader" ] || return 0
      /bin/kill -TERM -"$leader" 2>/dev/null || true
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        /bin/kill -0 -"$leader" 2>/dev/null || return 0
        /bin/sleep 0.02
      done
      /bin/kill -KILL -"$leader" 2>/dev/null || true
    }
    trap 'cleanup_group; exit 143' TERM INT HUP
    trap cleanup_group EXIT
    /usr/bin/perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' /bin/zsh -c "$1" ns "${@:2}" &
    leader=$!
    wait "$leader"
    exit_code=$?
    cleanup_group
    trap - EXIT TERM INT HUP
    exit "$exit_code"
    """#

    @discardableResult
    @concurrent
    static func run(_ script: String,
                    args: [String] = [],
                    cwd: URL? = nil,
                    extraEnv: [String: String] = [:],
                    timeout: TimeInterval = 60,
                    idle: TimeInterval? = nil,
                    isolatingProcessTree: Bool = false,
                    stdin: Data? = nil,
                    onChunk: (@Sendable (String) -> Void)? = nil) async -> CommandResult {
        let path = await ShellEnvironment.shared.path()
        return await withCheckedContinuation { (cont: CheckedContinuation<CommandResult, Never>) in
            let runner = ProcessRunner { result in cont.resume(returning: result) }
            let launchedScript = isolatingProcessTree ? isolatedProcessTreeWrapper : script
            let launchedArgs = isolatingProcessTree ? [script] + args : args
            runner.start(script: launchedScript, args: launchedArgs, cwd: cwd, path: path,
                         extraEnv: extraEnv, timeout: timeout, idle: idle, stdin: stdin, onChunk: onChunk)
        }
    }
}

extension String {

    nonisolated var trimmedTail: String {
        var s = self[...]
        while let last = s.last, last == "\n" || last == "\r" { s = s.dropLast() }
        return String(s)
    }
}
