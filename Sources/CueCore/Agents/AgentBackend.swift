import Foundation

public enum AgentRole: String, Sendable {
    case preCallBrief
    case fastCoach
    case researchWorker
    case preemptor
    case postCallSummary
    case postCallSync
    case memoryConsolidation
}

public struct AgentRunRequest: Sendable {
    public let role: AgentRole
    public let prompt: String
    public let systemPrompt: String
    public let allowTools: Bool
    public let readOnly: Bool
    public let allowWebSearch: Bool
    public let model: String?
    public let effort: String?
    public let workingDirectory: String
    public let timeoutSeconds: Double
    /// Optional hard cap on agentic turns (`--max-turns`). `nil` leaves the CLI default.
    public let maxTurns: Int?
    /// Controls extended thinking (`MAX_THINKING_TOKENS=0` + `alwaysThinkingEnabled=false`).
    /// When `nil`, automatically disables thinking for pure-reasoning (`!allowTools`) low-effort turns.
    public let disableThinking: Bool?
    /// When `false` on tool-enabled turns, passes `--strict-mcp-config` and restricts built-in tools
    /// via `--tools` for minimal startup latency, small prompts, and direct `WebSearch` (no `ToolSearch`).
    /// Defaults to `true` so users who rely on configured MCP servers keep full MCP access.
    public let includeMCPServers: Bool
    /// When `false` (and `includeMCPServers` is `true`), sets `ENABLE_CLAUDEAI_MCP_SERVERS=false`
    /// to skip remote cloud MCP connectors while keeping local user MCP servers connected.
    public let includeCloudMCPServers: Bool
    /// When `false` on tool-enabled turns, omits `Skill` and passes `--disable-slash-commands`
    /// to avoid injecting installed skill/command listings into the prompt.
    public let includeUserSkills: Bool

    public init(
        role: AgentRole,
        prompt: String,
        systemPrompt: String,
        allowTools: Bool,
        readOnly: Bool = true,
        allowWebSearch: Bool = true,
        model: String? = nil,
        effort: String? = nil,
        workingDirectory: String,
        timeoutSeconds: Double = 60,
        maxTurns: Int? = nil,
        disableThinking: Bool? = nil,
        includeMCPServers: Bool = true,
        includeCloudMCPServers: Bool = true,
        includeUserSkills: Bool = true
    ) {
        self.role = role
        self.prompt = prompt
        self.systemPrompt = systemPrompt
        self.allowTools = allowTools
        self.readOnly = readOnly
        self.allowWebSearch = allowWebSearch
        self.model = model
        self.effort = effort
        self.workingDirectory = workingDirectory
        self.timeoutSeconds = timeoutSeconds
        self.maxTurns = maxTurns
        self.disableThinking = disableThinking
        self.includeMCPServers = includeMCPServers
        self.includeCloudMCPServers = includeCloudMCPServers
        self.includeUserSkills = includeUserSkills
    }
}

public struct AgentTelemetry: Sendable, Equatable {
    public let apiMs: Int?
    public let ttftMs: Int?
    public let numTurns: Int
    public let inputTokens: Int
    public let cacheReadTokens: Int
    public let cacheCreationTokens: Int
    public let outputTokens: Int
    public let permissionDenials: [String]
    public let toolErrors: [String]
    public let modelName: String?
    public var resultSubtype: String?

    public var hitMaxTurns: Bool {
        resultSubtype == "error_max_turns"
    }

    public init(
        apiMs: Int? = nil,
        ttftMs: Int? = nil,
        numTurns: Int = 0,
        inputTokens: Int = 0,
        cacheReadTokens: Int = 0,
        cacheCreationTokens: Int = 0,
        outputTokens: Int = 0,
        permissionDenials: [String] = [],
        toolErrors: [String] = [],
        modelName: String? = nil,
        resultSubtype: String? = nil
    ) {
        self.apiMs = apiMs
        self.ttftMs = ttftMs
        self.numTurns = numTurns
        self.inputTokens = inputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheCreationTokens = cacheCreationTokens
        self.outputTokens = outputTokens
        self.permissionDenials = permissionDenials
        self.toolErrors = toolErrors
        self.modelName = modelName
        self.resultSubtype = resultSubtype
    }

    public var compactLogSummary: String {
        var parts: [String] = []
        if let modelName, !modelName.isEmpty { parts.append("model=\(modelName)") }
        if let ttftMs { parts.append("ttft=\(ttftMs)ms") }
        if let apiMs { parts.append("api=\(apiMs)ms") }
        if numTurns > 0 { parts.append("turns=\(numTurns)") }
        if cacheReadTokens > 0 || cacheCreationTokens > 0 || inputTokens > 0 {
            parts.append("tok(in=\(inputTokens),cacheR=\(cacheReadTokens),cacheW=\(cacheCreationTokens),out=\(outputTokens))")
        }
        if !permissionDenials.isEmpty {
            parts.append("DENIALS=\(permissionDenials.count)[\(permissionDenials.prefix(2).joined(separator: "; "))]")
        }
        if !toolErrors.isEmpty {
            parts.append("TOOL_ERRS=\(toolErrors.count)")
        }
        if hitMaxTurns {
            parts.append("MAX_TURNS")
        }
        return parts.joined(separator: " ")
    }
}

public struct AgentRunResponse: Sendable {
    public let text: String
    public let sessionID: String?
    public let toolActivity: [String]
    public let durationMs: Int
    public let backendName: String
    public let telemetry: AgentTelemetry

    public init(
        text: String,
        sessionID: String? = nil,
        toolActivity: [String] = [],
        durationMs: Int = 0,
        backendName: String,
        telemetry: AgentTelemetry = AgentTelemetry()
    ) {
        self.text = text
        self.sessionID = sessionID
        self.toolActivity = toolActivity
        self.durationMs = durationMs
        self.backendName = backendName
        self.telemetry = telemetry
    }
}

public enum AgentBackendError: LocalizedError, Sendable {
    case cliNotFound(String)
    case authenticationRequired(provider: String, loginCommand: String)
    case processLaunchFailed(String)
    case resultError(String)
    case nonZeroExit(Int32, String)
    case timedOut(Double)
    case emptyOutput

    public var errorDescription: String? {
        switch self {
        case .cliNotFound(let name):
            return "Could not find the `\(name)` CLI on your PATH. Install `\(name)` or set its explicit path in Cue Settings."
        case .authenticationRequired(let provider, let loginCommand):
            return "\(provider) authentication failed. Run `\(loginCommand)` in Terminal or check the credentials for your configured provider."
        case .processLaunchFailed(let detail):
            return "Failed to launch CLI process: \(detail)"
        case .resultError(let detail):
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return "Agent returned an error result. Verify your CLI session and try again."
            }
            let maxLen = 400
            let preview = trimmed.count > maxLen ? "\(trimmed.prefix(maxLen))…" : trimmed
            return "Agent returned an error: \(preview)"
        case .nonZeroExit(let code, let stderr):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return "CLI exited with status \(code). Verify the CLI is signed in and try again."
            }
            let maxLen = 400
            let preview = trimmed.count > maxLen ? "\(trimmed.prefix(maxLen))…" : trimmed
            return "CLI exited with status \(code): \(preview)"
        case .timedOut(let seconds):
            return "Agent turn timed out after \(Int(seconds))s. Check your connection or select a faster model in Cue Settings."
        case .emptyOutput:
            return "Agent returned an empty response. Verify that your CLI is authenticated and try again."
        }
    }
}

public protocol AgentBackend: Sendable {
    var name: String { get }
    func run(
        _ request: AgentRunRequest,
        onStatus: (@Sendable (String) -> Void)?
    ) async throws -> AgentRunResponse
}

/// Snapshot of detected agent CLI binaries on the current machine.
public struct CLIInstallationStatus: Sendable, Equatable {
    public let claudePath: String?
    public let codexPath: String?

    public init(claudePath: String?, codexPath: String?) {
        self.claudePath = claudePath
        self.codexPath = codexPath
    }

    public var hasClaude: Bool { claudePath != nil }
    public var hasCodex: Bool { codexPath != nil }
    public var hasAnyCLI: Bool { hasClaude || hasCodex }

    /// Returns whether all CLIs required by the chosen backend mode are available.
    public func isReady(for choice: AgentBackendChoice) -> Bool {
        switch choice {
        case .claudeOnly:
            return hasClaude
        case .codexOnly:
            return hasCodex
        case .hybridClaudeCodex:
            return hasClaude && hasCodex
        }
    }

    /// Names of missing CLI executables required for the chosen backend mode.
    public func missingCLIs(for choice: AgentBackendChoice) -> [String] {
        switch choice {
        case .claudeOnly:
            return hasClaude ? [] : ["claude"]
        case .codexOnly:
            return hasCodex ? [] : ["codex"]
        case .hybridClaudeCodex:
            var missing: [String] = []
            if !hasClaude { missing.append("claude") }
            if !hasCodex { missing.append("codex") }
            return missing
        }
    }
}

/// Resolves local developer CLI executables and builds a GUI-safe PATH environment
/// (macOS Finder-launched apps do not inherit shell PATH from ~/.zshrc).
public enum CLIEnvironment {
    public static func enrichedEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var extraPaths = [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.cargo/bin",
            "\(home)/.bun/bin",
            "\(home)/bin"
        ]

        // Include active NVM node bin directories if present
        let nvmVersions = "\(home)/.nvm/versions/node"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvmVersions) {
            for version in versions.sorted().reversed() {
                extraPaths.append("\(nvmVersions)/\(version)/bin")
            }
        }

        let existing = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let combined = (extraPaths + existing.split(separator: ":").map(String.init))
            .reduce(into: [String]()) { acc, item in
                if !item.isEmpty && !acc.contains(item) {
                    acc.append(item)
                }
            }
        env["PATH"] = combined.joined(separator: ":")
        return env
    }

    public static func resolveExecutable(named name: String, overridePath: String = "") -> String? {
        let trimmed = overridePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let expanded = (trimmed as NSString).expandingTildeInPath
            if FileManager.default.isExecutableFile(atPath: expanded) {
                return expanded
            }
        }

        let env = enrichedEnvironment()
        let searchPaths = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in searchPaths {
            let candidate = (dir as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Synchronously resolves installed `claude` and `codex` CLI paths.
    public static func detectInstalledCLIs(
        claudeOverride: String = "",
        codexOverride: String = ""
    ) -> CLIInstallationStatus {
        let claude = resolveExecutable(named: "claude", overridePath: claudeOverride)
        let codex = resolveExecutable(named: "codex", overridePath: codexOverride)
        return CLIInstallationStatus(claudePath: claude, codexPath: codex)
    }

    /// Non-blocking check for installed `claude` and `codex` CLIs suitable for UI status views.
    public static func checkInstalledCLIs(
        claudeOverride: String = "",
        codexOverride: String = ""
    ) async -> CLIInstallationStatus {
        await Task.detached(priority: .userInitiated) {
            detectInstalledCLIs(claudeOverride: claudeOverride, codexOverride: codexOverride)
        }.value
    }

    /// Non-blocking preflight check using configured `AppSettings` CLI overrides.
    public static func preflightCheck(settings: AppSettings) async -> CLIInstallationStatus {
        await checkInstalledCLIs(
            claudeOverride: settings.claudeCLIPath,
            codexOverride: settings.codexCLIPath
        )
    }
}

// MARK: - Internal Subprocess & Pipe Hygiene Helpers

enum SubprocessLimits {
    static let maxStdoutBytes = 16 * 1024 * 1024
    static let maxStderrBytes = 4 * 1024 * 1024
    static let maxSingleLineBytes = 4 * 1024 * 1024
}

/// Synchronized wrapper around a `FileHandle` ensuring readability callbacks and close operations
/// never race and the underlying descriptor is closed deterministically at most once.
final class ManagedPipeHandle: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private var isClosed = false

    init(_ handle: FileHandle) {
        self.handle = handle
    }

    func readAvailableData() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { return nil }
        return handle.availableData
    }

    func clearReadabilityHandler() {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { return }
        handle.readabilityHandler = nil
    }

    func drainAndClose(maxBytes: Int) -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { return Data() }
        handle.readabilityHandler = nil

        var collected = Data()
        if maxBytes > 0 {
            let chunkSize = 65_536
            while collected.count < maxBytes {
                let toRead = min(chunkSize, maxBytes - collected.count)
                guard let chunk = try? handle.read(upToCount: toRead), !chunk.isEmpty else {
                    break
                }
                collected.append(chunk)
            }
        }

        try? handle.close()
        isClosed = true
        return collected
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { return }
        handle.readabilityHandler = nil
        try? handle.close()
        isClosed = true
    }
}

struct SubprocessResult: Sendable {
    let exitCode: Int32
    let stdoutLines: [String]
    let stderr: String
    let stdoutTruncated: Bool
    let stderrTruncated: Bool
}

/// Shared one-shot subprocess runner with `ManagedProcessRegistry` tracking, deterministic
/// `FileHandle` cleanup, bounded stdout/stderr accumulation, timeouts, and cancellation.
enum SubprocessRunner {
    private final class ExitCoordinator: @unchecked Sendable {
        private let lock = NSLock()
        private var exitStatus: Int32?
        private var continuation: CheckedContinuation<Int32, Never>?

        func markExited(_ status: Int32) {
            let cont: CheckedContinuation<Int32, Never>? = lock.withLock {
                guard exitStatus == nil else { return nil }
                exitStatus = status
                let pending = continuation
                continuation = nil
                return pending
            }
            cont?.resume(returning: status)
        }

        func waitForExit() async -> Int32 {
            await withCheckedContinuation { cont in
                let alreadyExited: Int32? = lock.withLock {
                    if let status = exitStatus {
                        return status
                    }
                    continuation = cont
                    return nil
                }
                if let status = alreadyExited {
                    cont.resume(returning: status)
                }
            }
        }
    }

    private final class BoundedAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private let maxStdoutBytes: Int
        private let maxStderrBytes: Int
        private var lineBuffer = Data()
        private var droppingOversizedLine = false
        private var lines: [String] = []
        private var stdoutBytesStored = 0
        private var stdoutTruncated = false
        private var stderrData = Data()
        private var stderrTruncated = false
        private var timedOut = false

        init(maxStdoutBytes: Int, maxStderrBytes: Int) {
            self.maxStdoutBytes = maxStdoutBytes
            self.maxStderrBytes = maxStderrBytes
        }

        var remainingStdoutBudget: Int {
            lock.withLock { max(0, maxStdoutBytes - stdoutBytesStored) }
        }

        var remainingStderrBudget: Int {
            lock.withLock { max(0, maxStderrBytes - stderrData.count) }
        }

        func markTimedOut() {
            lock.withLock { timedOut = true }
        }

        func appendStdout(_ chunk: Data) -> [String] {
            var emitted: [String] = []
            lock.lock()
            defer { lock.unlock() }

            guard stdoutBytesStored < maxStdoutBytes else {
                stdoutTruncated = true
                return []
            }

            var cursor = chunk.startIndex
            while cursor < chunk.endIndex {
                if let nl = chunk[cursor...].firstIndex(of: 0x0A) {
                    if !droppingOversizedLine {
                        let slice = chunk[cursor..<nl]
                        if lineBuffer.count + slice.count <= SubprocessLimits.maxSingleLineBytes {
                            lineBuffer.append(slice)
                            if let str = String(data: lineBuffer, encoding: .utf8) {
                                let cost = str.utf8.count + 1
                                if stdoutBytesStored + cost <= maxStdoutBytes {
                                    lines.append(str)
                                    emitted.append(str)
                                    stdoutBytesStored += cost
                                } else {
                                    stdoutTruncated = true
                                }
                            }
                        } else {
                            stdoutTruncated = true
                        }
                    }
                    lineBuffer.removeAll(keepingCapacity: true)
                    droppingOversizedLine = false
                    cursor = chunk.index(after: nl)
                    if stdoutBytesStored >= maxStdoutBytes {
                        stdoutTruncated = true
                        break
                    }
                } else {
                    let tail = chunk[cursor...]
                    if !droppingOversizedLine {
                        if lineBuffer.count + tail.count <= SubprocessLimits.maxSingleLineBytes {
                            lineBuffer.append(tail)
                        } else {
                            lineBuffer.removeAll(keepingCapacity: false)
                            droppingOversizedLine = true
                            stdoutTruncated = true
                        }
                    }
                    break
                }
            }
            return emitted
        }

        func appendStderr(_ chunk: Data) {
            lock.lock()
            defer { lock.unlock() }
            let remaining = maxStderrBytes - stderrData.count
            guard remaining > 0 else {
                stderrTruncated = true
                return
            }
            if chunk.count <= remaining {
                stderrData.append(chunk)
            } else {
                stderrData.append(chunk.prefix(remaining))
                stderrTruncated = true
            }
        }

        func finalize(remainingStdout: Data, remainingStderr: Data) -> (lines: [String], stderr: String, timedOut: Bool, stdoutTruncated: Bool, stderrTruncated: Bool) {
            if !remainingStdout.isEmpty {
                _ = appendStdout(remainingStdout)
            }
            if !remainingStderr.isEmpty {
                appendStderr(remainingStderr)
            }

            return lock.withLock {
                if !droppingOversizedLine, !lineBuffer.isEmpty, stdoutBytesStored < maxStdoutBytes,
                   let trailing = String(data: lineBuffer, encoding: .utf8) {
                    for part in trailing.components(separatedBy: .newlines) where !part.isEmpty {
                        let cost = part.utf8.count + 1
                        if stdoutBytesStored + cost <= maxStdoutBytes {
                            lines.append(part)
                            stdoutBytesStored += cost
                        } else {
                            stdoutTruncated = true
                            break
                        }
                    }
                }
                lineBuffer.removeAll(keepingCapacity: false)
                let stderrText = String(data: stderrData, encoding: .utf8) ?? ""
                return (lines, stderrText, timedOut, stdoutTruncated, stderrTruncated)
            }
        }
    }

    static func run(
        executable: String,
        arguments: [String],
        environmentOverrides: [String: String] = [:],
        workingDirectory: String,
        timeoutSeconds: Double,
        maxStdoutBytes: Int = SubprocessLimits.maxStdoutBytes,
        maxStderrBytes: Int = SubprocessLimits.maxStderrBytes,
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> SubprocessResult {
        try Task.checkCancellation()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var env = CLIEnvironment.enrichedEnvironment()
        for (key, value) in environmentOverrides {
            env[key] = value
        }
        process.environment = env
        if FileManager.default.fileExists(atPath: workingDirectory) {
            process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        // Close stdin so non-interactive CLIs never block waiting for input.
        process.standardInput = FileHandle.nullDevice

        let stdoutRead = ManagedPipeHandle(stdoutPipe.fileHandleForReading)
        let stderrRead = ManagedPipeHandle(stderrPipe.fileHandleForReading)
        let acc = BoundedAccumulator(maxStdoutBytes: maxStdoutBytes, maxStderrBytes: maxStderrBytes)
        let exitCoordinator = ExitCoordinator()

        stdoutPipe.fileHandleForReading.readabilityHandler = { _ in
            guard let chunk = stdoutRead.readAvailableData() else { return }
            if chunk.isEmpty {
                stdoutRead.clearReadabilityHandler()
                return
            }
            let emitted = acc.appendStdout(chunk)
            for line in emitted {
                onLine(line)
            }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { _ in
            guard let chunk = stderrRead.readAvailableData() else { return }
            if chunk.isEmpty {
                stderrRead.clearReadabilityHandler()
                return
            }
            acc.appendStderr(chunk)
        }

        process.terminationHandler = { proc in
            ManagedProcessRegistry.shared.unregister(proc)
            exitCoordinator.markExited(proc.terminationStatus)
        }

        ManagedProcessRegistry.shared.register(process)
        do {
            try process.run()
        } catch {
            ManagedProcessRegistry.shared.unregister(process)
            process.terminationHandler = nil
            stdoutRead.close()
            stderrRead.close()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            throw AgentBackendError.processLaunchFailed(error.localizedDescription)
        }

        let effectiveTimeout = max(5.0, min(timeoutSeconds, 86_400.0))
        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(effectiveTimeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if process.isRunning {
                acc.markTimedOut()
                process.terminate()
            }
        }

        let exitCode: Int32 = await withTaskCancellationHandler {
            await exitCoordinator.waitForExit()
        } onCancel: {
            if process.isRunning {
                process.terminate()
            }
        }

        timeoutTask.cancel()
        ManagedProcessRegistry.shared.unregister(process)

        let remainingOut = stdoutRead.drainAndClose(maxBytes: acc.remainingStdoutBudget)
        let remainingErr = stderrRead.drainAndClose(maxBytes: acc.remainingStderrBudget)
        let finalized = acc.finalize(remainingStdout: remainingOut, remainingStderr: remainingErr)

        if finalized.timedOut {
            throw AgentBackendError.timedOut(timeoutSeconds)
        }
        try Task.checkCancellation()

        return SubprocessResult(
            exitCode: exitCode,
            stdoutLines: finalized.lines,
            stderr: finalized.stderr,
            stdoutTruncated: finalized.stdoutTruncated,
            stderrTruncated: finalized.stderrTruncated
        )
    }
}
