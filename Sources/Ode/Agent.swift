import Foundation

/// Which coding agent CLI Ode uses for cleanup and style tuning. Both run on the user's own subscription.
enum CleanupAgent: String, CaseIterable {
    case claude, codex

    /// The product name, for the setup screen and menus.
    var title: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        }
    }

    /// What the cleanup is "done by", in sentences ("Clean up with Claude").
    var shortName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        }
    }

    /// Pinned to a full model ID rather than an alias, so cleanup behaves the same for everyone
    /// regardless of what the user's CLI maps the alias to.
    var cleanupModel: String {
        switch self {
        case .claude: "claude-haiku-5-5"
        case .codex: "gpt-6-luna"
        }
    }

    /// The cleanup model's name, for the tuning agent's instructions.
    var cleanupModelName: String {
        switch self {
        case .claude: "Claude Haiku"
        case .codex: "GPT-6 Luna"
        }
    }

    /// How long cleanup of a short dictation may take before the raw transcript is pasted instead.
    /// Codex goes through its app server and a reasoning model: on short test lines it took 1.2-3.5s,
    /// so it gets more headroom.
    var cleanupBudget: Duration {
        switch self {
        case .claude: .milliseconds(2500)
        case .codex: .milliseconds(6000)
        }
    }

    var installCommand: String {
        switch self {
        case .claude: "curl -fsSL https://claude.ai/install.sh | bash"
        case .codex: "npm install -g @openai/codex"
        }
    }

    var subscription: String {
        switch self {
        case .claude: "Claude"
        case .codex: "ChatGPT"
        }
    }

    private static let defaultsKey = "cleanupAgent"

    /// The user's choice. Until they make one, Claude Code if it's installed, else Codex if that is.
    static var current: CleanupAgent {
        get {
            if let saved = UserDefaults.standard.string(forKey: defaultsKey), let agent = CleanupAgent(rawValue: saved) {
                return agent
            }
            if claude.locateCLI() == nil, codex.locateCLI() != nil { return .codex }
            return .claude
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }

    /// GUI apps don't inherit the shell PATH, so look in the usual install spots.
    func locateCLI() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates: [String?]
        switch self {
        case .claude:
            candidates = [
                UserDefaults.standard.string(forKey: "claudePath"),
                "\(home)/.local/bin/claude",
                "\(home)/.claude/local/claude",
                "/opt/homebrew/bin/claude",
                "/usr/local/bin/claude",
            ]
        case .codex:
            candidates = [
                UserDefaults.standard.string(forKey: "codexPath"),
                "\(home)/.local/bin/codex",
                "/opt/homebrew/bin/codex",
                "/usr/local/bin/codex",
                "\(home)/.npm-global/bin/codex",
                "\(home)/.volta/bin/codex",
                "\(home)/.bun/bin/codex",
            ]
            // npm under nvm installs per Node version: prefer the newest.
            let nvm = "\(home)/.nvm/versions/node"
            let versions = (try? FileManager.default.contentsOfDirectory(atPath: nvm)) ?? []
            candidates += versions.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                .map { "\(nvm)/\($0)/bin/codex" }
        }
        return candidates.compactMap { $0 }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map(URL.init(fileURLWithPath:))
    }

    /// The environment to run the CLI in. npm installs Codex as a Node script, so the folder it's in
    /// (where `node` usually is too) goes first on the PATH.
    static func environment(for executable: URL) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["PATH"] = [
            executable.deletingLastPathComponent().path,
            "\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", env["PATH"] ?? "",
        ].joined(separator: ":")
        return env
    }
}

/// What the setup screen knows about the chosen agent's install.
enum AgentStatus: Equatable {
    case checking
    case notInstalled
    case loggedOut
    case ready(email: String?, plan: String?)

    static func check(_ agent: CleanupAgent) async -> AgentStatus {
        guard let cli = agent.locateCLI() else { return .notInstalled }
        switch agent {
        case .claude: return await checkClaude(cli)
        case .codex: return await checkCodex(cli)
        }
    }

    private static func checkClaude(_ claude: URL) async -> AgentStatus {
        await withCheckedContinuation { cont in
            let process = Process()
            let pipe = Pipe()
            process.executableURL = claude
            process.arguments = ["auth", "status", "--json"]
            process.environment = CleanupAgent.environment(for: claude)
            process.standardOutput = pipe
            process.standardError = Pipe()
            process.terminationHandler = { _ in
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      json["loggedIn"] as? Bool == true
                else { cont.resume(returning: .loggedOut); return }
                cont.resume(returning: .ready(
                    email: json["email"] as? String,
                    plan: json["subscriptionType"] as? String
                ))
            }
            do { try process.run() } catch { cont.resume(returning: .notInstalled) }
        }
    }

    /// `codex login status` says "Logged in" even when the saved token can no longer be refreshed, so ask
    /// the app server for the account instead: it refreshes the token, and reports no account if that fails.
    private static func checkCodex(_ codex: URL) async -> AgentStatus {
        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        process.executableURL = codex
        process.arguments = ["app-server"] + CodexProcess.quietConfig
        process.environment = CodexProcess.environment(for: codex)
        process.currentDirectoryURL = AppPaths.workDir
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return .notInstalled }
        defer { if process.isRunning { process.terminate() } }

        let requests: [[String: Any]] = [
            ["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "ode", "version": "1"]]],
            ["method": "initialized"],
            ["id": 2, "method": "account/read", "params": ["refreshToken": true]],
        ]
        for request in requests {
            guard var data = try? JSONSerialization.data(withJSONObject: request) else { return .loggedOut }
            data.append(0x0A)
            try? stdin.fileHandleForWriting.write(contentsOf: data)
        }
        let reply: [String: Any]? = await withCheckedContinuation { cont in
            let reader = JSONLineReader { obj in
                guard (obj["id"] as? Int) == 2 else { return false }
                cont.resume(returning: obj)
                return true
            }
            stdout.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty || reader.consume(data) {
                    handle.readabilityHandler = nil
                    if data.isEmpty { reader.finish { cont.resume(returning: nil) } }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
                reader.finish { cont.resume(returning: nil) }
                if process.isRunning { process.terminate() }
            }
        }
        if reply == nil {
            // It quit without answering: a broken install (e.g. npm's native binary missing), so
            // reinstalling is the fix, not signing in. Stdout can close just before the exit lands.
            // A check that timed out was killed by us, which says nothing about the install.
            for _ in 0..<20 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            if !process.isRunning, process.terminationReason == .exit, process.terminationStatus != 0 {
                return .notInstalled
            }
        }
        guard let result = reply?["result"] as? [String: Any],
              let account = result["account"] as? [String: Any]
        else { return .loggedOut }
        if account["type"] as? String == "apiKey" { return .ready(email: nil, plan: "API key") }
        return .ready(email: account["email"] as? String, plan: account["planType"] as? String)
    }
}

/// Splits stdout into JSON lines and hands each object to `handle` until it returns true. Thread-safe,
/// and calls exactly one of `handle` (returning true) or `finish`'s fallback.
final class JSONLineReader: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var done = false
    private let handle: ([String: Any]) -> Bool

    init(handle: @escaping ([String: Any]) -> Bool) { self.handle = handle }

    /// Returns true once `handle` has accepted an object.
    @discardableResult
    func consume(_ data: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !done else { return true }
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any], handle(obj) {
                done = true
                return true
            }
        }
        return false
    }

    /// Runs `fallback` unless an object was already accepted (or `finish` already ran).
    func finish(_ fallback: () -> Void) {
        lock.lock()
        let wasDone = done
        done = true
        lock.unlock()
        if !wasDone { fallback() }
    }
}

/// A warm process that cleans up one transcript, then is thrown away.
protocol CleanupProcess: AnyObject {
    var isAlive: Bool { get }
    var age: TimeInterval { get }
    /// Why the last `send` returned nil, when the process knows better than "it stopped".
    var failure: String? { get }
    func isStale(styleStamp: Date?) -> Bool
    /// Send one message and wait for the final reply text (nil on error/termination).
    func send(_ content: String) async -> String?
    func terminate()
}

/// One `codex app-server` speaking JSON-RPC over stdin/stdout, with an ephemeral thread started and
/// waiting, so a dictation only pays for the model's reply.
final class CodexProcess: CleanupProcess, @unchecked Sendable {
    /// Turns off everything a text filter doesn't need: the user's hooks, plugins, apps, skills and
    /// memories, the shell tool, and Codex's own permission, environment and project-doc preambles.
    /// Without these each turn runs the user's hooks and carries ~20 KB of extra instructions.
    static let quietConfig: [String] = [
        "features.hooks=false",
        "features.apps=false",
        "features.plugins=false",
        "features.memories=false",
        "features.shell_tool=false",
        "features.image_generation=false",
        "features.multi_agent=false",
        "features.tool_suggest=false",
        "include_permissions_instructions=false",
        "include_apps_instructions=false",
        "include_environment_context=false",
        "skills.include_instructions=false",
        "project_doc_max_bytes=0",
    ].flatMap { ["-c", $0] }

    static func environment(for executable: URL) -> [String: String] {
        var env = CleanupAgent.environment(for: executable)
        env["NO_COLOR"] = "1"
        env["RUST_LOG"] = "error"
        return env
    }

    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let lock = NSLock()
    private var lineBuffer = Data()
    private var continuation: CheckedContinuation<String?, Never>?
    private let spawnedAt = Date()
    private let styleStamp: Date?
    private let model: String
    private let systemPrompt: String

    private var threadID: String?
    /// A message sent before the thread was ready, sent as soon as it is.
    private var pending: String?
    private var reply: String?
    private var failureReason: String?

    var failure: String? {
        lock.lock()
        defer { lock.unlock() }
        return failureReason
    }

    /// Called if it dies or fails to start straight away. Passed in before launch so it can't be missed.
    private let onEarlyExit: () -> Void

    var isAlive: Bool { process.isRunning }
    var age: TimeInterval { Date().timeIntervalSince(spawnedAt) }

    func isStale(styleStamp current: Date?) -> Bool { current != styleStamp }

    private enum RequestID: Int { case initialize = 1, threadStart, turnStart }

    init(executable: URL, model: String, systemPrompt: String, styleStamp: Date?,
         onEarlyExit: @escaping () -> Void) throws {
        self.styleStamp = styleStamp
        self.onEarlyExit = onEarlyExit
        self.model = model
        self.systemPrompt = systemPrompt
        process.executableURL = executable
        process.arguments = ["app-server"] + Self.quietConfig
        process.environment = Self.environment(for: executable)
        process.currentDirectoryURL = AppPaths.workDir
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            self?.consume(data)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            if let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                Log.info("codex stderr: \(s.prefix(500))")
            }
        }
        process.terminationHandler = { [weak self] proc in
            guard let self else { return }
            if self.age < 5, proc.terminationReason == .exit, proc.terminationStatus != 0 {
                Log.error("codex exited early with status \(proc.terminationStatus)")
                self.onEarlyExit()
            }
            self.resume(nil)
        }
        try process.run()
        write([
            "id": RequestID.initialize.rawValue, "method": "initialize",
            "params": ["clientInfo": ["name": "ode", "title": "Ode", "version": "1"]],
        ])
    }

    func send(_ content: String) async -> String? {
        await withCheckedContinuation { cont in
            lock.lock()
            continuation = cont
            let thread = threadID
            if thread == nil { pending = content }
            lock.unlock()
            if let thread { startTurn(thread, content) }
        }
    }

    func terminate() {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
        resume(nil)
    }

    private func startTurn(_ thread: String, _ content: String) {
        write([
            "id": RequestID.turnStart.rawValue, "method": "turn/start",
            "params": [
                "threadId": thread,
                "input": [["type": "text", "text": content]],
                // The lowest effort the model offers: cleanup needs no thinking, and every token is latency.
                "effort": "low",
                "summary": "none",
            ] as [String: Any],
        ])
    }

    private func write(_ message: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
        data.append(0x0A)
        do {
            try stdinPipe.fileHandleForWriting.write(contentsOf: data)
        } catch {
            Log.error("Failed writing to codex: \(error)")
            resume(nil)
        }
    }

    private func consume(_ data: Data) {
        lock.lock()
        lineBuffer.append(data)
        var lines: [Data] = []
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            lines.append(lineBuffer[lineBuffer.startIndex..<newline])
            lineBuffer.removeSubrange(lineBuffer.startIndex...newline)
        }
        lock.unlock()
        for line in lines {
            if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { handle(obj) }
        }
    }

    private func handle(_ obj: [String: Any]) {
        let method = obj["method"] as? String
        // A request from the server (e.g. an approval): Ode has nothing to approve, so refuse it.
        if let method, let id = obj["id"] {
            Log.error("codex asked for \(method) during cleanup, declining")
            write(["id": id, "error": ["code": -32601, "message": "Ode doesn't support \(method)"]])
            return
        }
        if let method {
            handleNotification(method, obj["params"] as? [String: Any] ?? [:])
            return
        }
        guard let id = (obj["id"] as? Int).flatMap(RequestID.init(rawValue:)) else { return }
        if let error = obj["error"] as? [String: Any] {
            Log.error("codex \(id) failed: \(error["message"] ?? "unknown")")
            if id == .turnStart {
                fail("Codex returned an error")
            } else {
                failToStart()
            }
            return
        }
        let result = obj["result"] as? [String: Any] ?? [:]
        switch id {
        case .initialize:
            write(["method": "initialized"])
            write([
                "id": RequestID.threadStart.rawValue, "method": "thread/start",
                "params": [
                    "model": model,
                    "baseInstructions": systemPrompt,
                    "cwd": AppPaths.workDir.path,
                    "approvalPolicy": "never",
                    "sandbox": "read-only",
                    "ephemeral": true,
                ] as [String: Any],
            ])
        case .threadStart:
            guard let thread = (result["thread"] as? [String: Any])?["id"] as? String else {
                failToStart()
                return
            }
            lock.lock()
            threadID = thread
            let content = pending
            pending = nil
            lock.unlock()
            if let content { startTurn(thread, content) }
        case .turnStart:
            break
        }
    }

    private func handleNotification(_ method: String, _ params: [String: Any]) {
        switch method {
        case "item/completed":
            guard let item = params["item"] as? [String: Any], item["type"] as? String == "agentMessage" else { return }
            lock.lock()
            reply = item["text"] as? String
            lock.unlock()
        case "turn/completed":
            let turn = params["turn"] as? [String: Any] ?? [:]
            if turn["status"] as? String == "completed" {
                lock.lock()
                let text = reply
                lock.unlock()
                resume(text)
            } else {
                let error = turn["error"] as? [String: Any]
                Log.error("codex turn \(turn["status"] ?? "ended"): \(error?["message"] ?? "no reason given")")
                fail(Self.describe(error))
            }
        case "error":
            // Only the final attempt matters; turn/completed follows with the outcome.
            if params["willRetry"] as? Bool == false, let error = params["error"] as? [String: Any] {
                lock.lock()
                failureReason = Self.describe(error)
                lock.unlock()
            }
        default:
            break
        }
    }

    private static func describe(_ error: [String: Any]?) -> String {
        guard let error else { return "Codex stopped unexpectedly" }
        let info = String(describing: error["codexErrorInfo"] ?? "").lowercased()
        if info.contains("unauthorized") { return "Codex isn't signed in" }
        if info.contains("usagelimit") || info.contains("usage_limit") { return "Codex usage limit reached" }
        return "Codex returned an error"
    }

    /// The server or thread didn't come up: stop, so the cleaner backs off before trying again.
    private func failToStart() {
        fail("Codex couldn't start")
        onEarlyExit()
        terminate()
    }

    private func fail(_ reason: String) {
        lock.lock()
        if failureReason == nil { failureReason = reason }
        lock.unlock()
        resume(nil)
    }

    private func resume(_ value: String?) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: value)
    }
}
