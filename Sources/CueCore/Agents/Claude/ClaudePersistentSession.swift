import Foundation

/// Long-lived bidirectional `claude -p --input-format stream-json --output-format stream-json` process.
/// Keeps the system prompt, tool/MCP schemas, and prior turns hot in Anthropic's prompt cache
/// for both low-latency pure-reasoning coaching and warm tool-enabled research workers.
public actor ClaudePersistentSession {
    private let cliPathOverride: String
    private let systemPrompt: String
    private let model: String?
    private let effort: String?
    private let allowTools: Bool
    private let readOnly: Bool
    private let allowWebSearch: Bool
    private let workingDirectory: String
    private let maxTurnsBeforeRecycle: Int
    private let maxTurnsPerRequest: Int?
    private let disableThinking: Bool?
    private let includeMCPServers: Bool
    private let includeCloudMCPServers: Bool
    private let includeUserSkills: Bool
    private let speed: ClaudeSpeed
    private let thinkingLevel: ClaudeThinkingLevel

    private var process: Process?
    private var resolvedExecutablePath: String?
    private var activeProcessID: UUID?
    public private(set) var processGeneration: UInt64 = 0
    private var turnsInCurrentProcess: Int = 0
    private var stdinHandle: FileHandle?
    private var stdoutReadHandle: ManagedPipeHandle?
    private var stderrReadHandle: ManagedPipeHandle?
    private var stderrTail: BoundedStderrTailBuffer?
    private var readerTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var inFlightPrewarmTask: Task<Error?, Never>?
    private var inFlightPrewarmID: UUID?
    private var pendingContinuation: CheckedContinuation<String, Error>?
    private var pendingTurnID: UInt64?
    private var turnSequence: UInt64 = 0
    private var assistantFallback: String = ""
    private var activeStatusHandler: (@Sendable (String) -> Void)?
    private var activeTurnLabel: String = "persistent"
    private var activeTurnPrompt: String = ""
    private var activeTurnStartedAt: Date = Date()
    private var toolTracker = ClaudeToolCallTracker(label: "persistent")
    private var isBusy: Bool = false
    private var isWarmed: Bool = false

    public init(
        cliPathOverride: String = "",
        systemPrompt: String,
        model: String? = "claude-haiku-4-5",
        effort: String? = "low",
        allowTools: Bool = false,
        readOnly: Bool = true,
        allowWebSearch: Bool = true,
        maxTurnsBeforeRecycle: Int = 0,
        workingDirectory: String,
        maxTurnsPerRequest: Int? = nil,
        disableThinking: Bool? = nil,
        includeMCPServers: Bool = true,
        includeCloudMCPServers: Bool = true,
        includeUserSkills: Bool = true,
        speed: ClaudeSpeed = .cliDefault,
        thinkingLevel: ClaudeThinkingLevel = .cueDefault
    ) {
        self.cliPathOverride = cliPathOverride
        self.systemPrompt = systemPrompt
        self.model = model
        self.effort = effort
        self.allowTools = allowTools
        self.readOnly = readOnly
        self.allowWebSearch = allowWebSearch
        self.maxTurnsBeforeRecycle = maxTurnsBeforeRecycle
        self.workingDirectory = workingDirectory
        self.maxTurnsPerRequest = maxTurnsPerRequest
        self.disableThinking = disableThinking
        self.includeMCPServers = includeMCPServers
        self.includeCloudMCPServers = includeCloudMCPServers
        self.includeUserSkills = includeUserSkills
        self.speed = speed
        self.thinkingLevel = thinkingLevel
    }

    public func isCurrentlyBusy() -> Bool {
        isBusy || inFlightPrewarmTask != nil
    }

    public func currentGeneration() -> UInt64 {
        processGeneration
    }

    /// Returns `true` when no running subprocess is currently alive (e.g. before initial launch,
    /// after `maxTurnsBeforeRecycle` teardown, or after an unexpected exit), so callers can
    /// re-seed full context before constructing the next turn's prompt.
    public func needsFreshContext() -> Bool {
        process == nil || !(process?.isRunning ?? false)
    }

    /// Starts the persistent subprocess and sends a tiny warm-up ping if not yet warmed,
    /// so turn 1 of the call hits a warm process and cached prompt prefix.
    /// Returns any error encountered during prewarm (for example authentication failures) so callers
    /// can surface it immediately.
    @discardableResult
    public func prewarm() async -> Error? {
        if isWarmed, let proc = process, proc.isRunning {
            return nil
        }
        if let existing = inFlightPrewarmTask {
            return await existing.value
        }
        guard !isBusy else { return nil }

        let prewarmID = UUID()
        inFlightPrewarmID = prewarmID
        let task = Task<Error?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.runPrewarmPing(id: prewarmID)
        }
        inFlightPrewarmTask = task
        return await task.value
    }

    private func runPrewarmPing(id: UUID) async -> Error? {
        defer {
            if inFlightPrewarmID == id {
                inFlightPrewarmTask = nil
                inFlightPrewarmID = nil
            }
        }
        guard !Task.isCancelled, inFlightPrewarmID == id, !isBusy else { return nil }
        let label = allowTools ? "prewarm.research" : "prewarm.coach"
        let started = Date()
        do {
            _ = try await executeTurnLocked(
                #"Reply with JSON: {"warm":true}"#,
                label: label,
                timeoutSeconds: 45,
                onStatus: nil,
                countsTowardRecycle: false
            )
            isWarmed = true
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            CueLogger.shared.info("prewarm", "[\(label)] ready in \(ms)ms (model=\(model ?? "default"))")
            CueLogger.shared.recordMetric(stage: label, durationMs: ms, fields: ["model": model ?? "default"])
            return nil
        } catch {
            isWarmed = false
            CueLogger.shared.warn("prewarm", "[\(label)] failed: \(error.localizedDescription)")
            return error
        }
    }

    public func startIfNeeded() throws {
        if let proc = process, proc.isRunning { return }
        // Tear down any stale subprocess state WITHOUT cancelling an in-flight prewarm task
        // (startIfNeeded is called from inside runPrewarmPing -> executeTurnLocked).
        tearDownProcess()

        guard let executable = CLIEnvironment.resolveExecutable(named: "claude", overridePath: cliPathOverride) else {
            throw AgentBackendError.cliNotFound("claude")
        }

        let spec = ClaudeCLIBackend.buildLaunchSpec(
            persistent: true,
            model: model,
            effort: effort,
            systemPrompt: systemPrompt,
            prompt: nil,
            allowTools: allowTools,
            readOnly: readOnly,
            allowWebSearch: allowWebSearch,
            maxTurns: maxTurnsPerRequest,
            disableThinking: disableThinking,
            includeMCPServers: includeMCPServers,
            includeCloudMCPServers: includeCloudMCPServers,
            includeUserSkills: includeUserSkills,
            speed: speed,
            thinkingLevel: thinkingLevel
        )

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = spec.arguments
        var env = CLIEnvironment.enrichedEnvironment()
        for (key, value) in spec.environmentOverrides {
            env[key] = value
        }
        proc.environment = env
        if FileManager.default.fileExists(atPath: workingDirectory) {
            proc.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
        }

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let outRead = ManagedPipeHandle(outPipe.fileHandleForReading)
        let errRead = ManagedPipeHandle(errPipe.fileHandleForReading)
        let lineBuf = ClaudeStreamLineBuffer()
        let errTail = BoundedStderrTailBuffer()
        let (stream, continuation) = AsyncStream.makeStream(of: String.self)

        outPipe.fileHandleForReading.readabilityHandler = { _ in
            guard let chunk = outRead.readAvailableData() else {
                continuation.finish()
                return
            }
            if chunk.isEmpty {
                outRead.close()
                continuation.finish()
                return
            }
            for line in lineBuf.append(chunk) {
                continuation.yield(line)
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { _ in
            guard let chunk = errRead.readAvailableData() else { return }
            if chunk.isEmpty {
                errRead.close()
                return
            }
            errTail.append(chunk)
        }

        proc.terminationHandler = { terminatedProc in
            ManagedProcessRegistry.shared.unregister(terminatedProc)
            outRead.close()
            errRead.close()
            continuation.finish()
        }

        ManagedProcessRegistry.shared.register(proc)
        do {
            try proc.run()
        } catch {
            ManagedProcessRegistry.shared.unregister(proc)
            proc.terminationHandler = nil
            outRead.close()
            errRead.close()
            try? inPipe.fileHandleForReading.close()
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            continuation.finish()
            throw AgentBackendError.processLaunchFailed(error.localizedDescription)
        }

        let procID = UUID()
        self.process = proc
        self.resolvedExecutablePath = executable
        self.activeProcessID = procID
        self.processGeneration &+= 1
        self.turnsInCurrentProcess = 0
        self.stdinHandle = inPipe.fileHandleForWriting
        self.stdoutReadHandle = outRead
        self.stderrReadHandle = errRead
        self.stderrTail = errTail
        self.readerTask = Task { [weak self] in
            for await line in stream {
                await self?.handleStdoutLine(line, processID: procID)
            }
            await self?.handleStreamEnded(processID: procID)
        }
    }

    private func handleStdoutLine(_ line: String, processID: UUID) {
        guard activeProcessID == processID else { return }
        if let statusText = toolTracker.observeLine(line) {
            activeStatusHandler?(statusText)
        }
        guard let (obj, type) = ClaudeStreamParser.decodeJSONLine(line) else {
            return
        }

        if type == "assistant" {
            let texts = ClaudeStreamParser.extractAssistantTexts(from: obj)
            if !texts.isEmpty {
                assistantFallback = texts.joined(separator: "\n")
            }
        } else if type == "result" {
            let isError = (obj["is_error"] as? Bool) == true
            let errorDetail = isError
                ? ClaudeStreamParser.extractResultErrorDetail(from: obj, stderrFallback: stderrTail?.snapshot() ?? "")
                : ""
            let final = isError
                ? (errorDetail.isEmpty ? assistantFallback : errorDetail)
                : ((obj["result"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? assistantFallback)
            assistantFallback = ""
            let wallMs = Int(Date().timeIntervalSince(activeTurnStartedAt) * 1000)
            let parsed = ClaudeStreamParser.parseStreamJSONResult([line])
            if !parsed.telemetry.permissionDenials.isEmpty {
                CueLogger.shared.warn(
                    "claude",
                    "[\(activeTurnLabel)] Permission denials: \(parsed.telemetry.permissionDenials.joined(separator: " | "))"
                )
            }
            if parsed.telemetry.hitMaxTurns {
                CueLogger.shared.warn(
                    "claude",
                    "[\(activeTurnLabel)] Hit --max-turns limit before emitting final output (turns=\(parsed.telemetry.numTurns))"
                )
            }
            CueLogger.shared.info("claude", "[\(activeTurnLabel)] wall=\(wallMs)ms \(parsed.telemetry.compactLogSummary)")
            var metricFields: [String: String] = [
                "model": parsed.telemetry.modelName ?? (model ?? ""),
                "ttft_ms": parsed.telemetry.ttftMs.map(String.init) ?? "",
                "api_ms": parsed.telemetry.apiMs.map(String.init) ?? "",
                "turns": String(parsed.telemetry.numTurns),
                "cache_read": String(parsed.telemetry.cacheReadTokens),
                "cache_write": String(parsed.telemetry.cacheCreationTokens)
            ]
            if parsed.telemetry.hitMaxTurns {
                metricFields["hit_max_turns"] = "true"
            }
            if isError {
                metricFields["is_error"] = "true"
            }
            CueLogger.shared.recordMetric(
                stage: "claude.\(activeTurnLabel)",
                durationMs: wallMs,
                permissionDenials: parsed.telemetry.permissionDenials.count,
                fields: metricFields
            )
            if CueLogger.shared.isLLMTraceEnabled {
                var traceMeta = metricFields
                traceMeta["persistent"] = "true"
                traceMeta["process_generation"] = String(processGeneration)
                if !parsed.telemetry.permissionDenials.isEmpty {
                    traceMeta["permission_denials"] = parsed.telemetry.permissionDenials.joined(separator: " | ")
                }
                CueLogger.shared.recordLLMExchange(
                    role: activeTurnLabel,
                    backend: "claude-persistent",
                    model: parsed.telemetry.modelName ?? (model ?? ""),
                    systemPrompt: systemPrompt,
                    prompt: activeTurnPrompt,
                    response: final,
                    durationMs: wallMs,
                    toolCalls: toolTracker.snapshotTraceEntries(),
                    metadata: traceMeta
                )
            }
            if let cont = pendingContinuation {
                pendingContinuation = nil
                pendingTurnID = nil
                if isError {
                    let diagnostic = errorDetail.isEmpty ? final : errorDetail
                    if ClaudeStreamParser.isAuthenticationError(diagnostic) {
                        let loginCommand = ClaudeCLIBackend.loginCommand(
                            resolvedExecutable: resolvedExecutablePath ?? "claude",
                            cliPathOverride: cliPathOverride
                        )
                        let authError = AgentBackendError.authenticationRequired(
                            provider: "Claude",
                            loginCommand: loginCommand
                        )
                        CueLogger.shared.error("claude", "[\(activeTurnLabel)] \(authError.localizedDescription)")
                        // Tear down the unauthenticated subprocess so the next turn picks up fresh OAuth credentials.
                        tearDownProcess()
                        cont.resume(throwing: authError)
                    } else {
                        CueLogger.shared.error("claude", "[\(activeTurnLabel)] result error: \(diagnostic.prefix(240))")
                        cont.resume(throwing: AgentBackendError.resultError(diagnostic))
                    }
                } else {
                    cont.resume(returning: final)
                }
            }
        }
    }

    private func handleStreamEnded(processID: UUID) {
        guard activeProcessID == processID else { return }
        let exitedProc = process
        let stderrPreview = stderrTail?.snapshot() ?? ""

        if let proc = exitedProc {
            ManagedProcessRegistry.shared.unregister(proc)
        }
        isWarmed = false
        process = nil
        activeProcessID = nil
        try? stdinHandle?.close()
        stdinHandle = nil
        stdoutReadHandle?.close()
        stdoutReadHandle = nil
        stderrReadHandle?.close()
        stderrReadHandle = nil
        stderrTail = nil
        readerTask = nil

        let fallback = assistantFallback
        assistantFallback = ""
        if let cont = pendingContinuation {
            pendingContinuation = nil
            pendingTurnID = nil
            if !fallback.isEmpty {
                cont.resume(returning: fallback)
            } else if let proc = exitedProc, !proc.isRunning, proc.terminationStatus != 0 {
                cont.resume(throwing: AgentBackendError.nonZeroExit(proc.terminationStatus, stderrPreview))
            } else {
                cont.resume(throwing: AgentBackendError.emptyOutput)
            }
        }
    }

    private func handleTurnTimeout(turnID: UInt64, timeoutSeconds: Double) {
        guard pendingTurnID == turnID, let cont = pendingContinuation else { return }
        pendingContinuation = nil
        pendingTurnID = nil
        tearDownProcess()
        cont.resume(throwing: AgentBackendError.timedOut(timeoutSeconds))
    }

    private func handleTurnCancelled(turnID: UInt64) {
        guard pendingTurnID == turnID, let cont = pendingContinuation else { return }
        pendingContinuation = nil
        pendingTurnID = nil
        tearDownProcess()
        cont.resume(throwing: CancellationError())
    }

    /// Sends a turn, waiting cleanly if an initial `prewarm()` ping is finishing.
    public func sendTurn(
        _ userMessage: String,
        label: String = "persistent.coach",
        timeoutSeconds: Double = 45,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        if let prewarmTask = inFlightPrewarmTask {
            let waitStart = Date()
            _ = await prewarmTask.value
            let waitMs = Int(Date().timeIntervalSince(waitStart) * 1000)
            if waitMs > 50 {
                CueLogger.shared.info("claude", "[\(label)] waited \(waitMs)ms for prewarm to finish")
            }
        }
        guard !isBusy else {
            throw AgentBackendError.processLaunchFailed("Persistent session is currently busy")
        }
        return try await executeTurnLocked(
            userMessage,
            label: label,
            timeoutSeconds: timeoutSeconds,
            onStatus: onStatus,
            countsTowardRecycle: true
        )
    }

    /// Atomically claims the warm persistent session if idle and runs the turn; returns `nil` immediately
    /// if busy or warming so callers can overflow to a parallel subprocess with zero TOCTOU race.
    public func trySendTurnIfIdle(
        _ userMessage: String,
        label: String = "persistent.research",
        timeoutSeconds: Double = 50,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> String? {
        guard !isBusy && inFlightPrewarmTask == nil else {
            return nil
        }
        return try await executeTurnLocked(
            userMessage,
            label: label,
            timeoutSeconds: timeoutSeconds,
            onStatus: onStatus,
            countsTowardRecycle: true
        )
    }

    private func executeTurnLocked(
        _ userMessage: String,
        label: String,
        timeoutSeconds: Double,
        onStatus: (@Sendable (String) -> Void)?,
        countsTowardRecycle: Bool
    ) async throws -> String {
        try Task.checkCancellation()

        isBusy = true
        activeTurnLabel = label
        activeTurnPrompt = userMessage
        activeTurnStartedAt = Date()
        toolTracker = ClaudeToolCallTracker(label: label)
        activeStatusHandler = onStatus
        defer {
            timeoutTask?.cancel()
            timeoutTask = nil
            activeStatusHandler = nil
            activeTurnPrompt = ""
            isBusy = false
            if countsTowardRecycle && maxTurnsBeforeRecycle > 0 && turnsInCurrentProcess >= maxTurnsBeforeRecycle {
                tearDownProcess()
            }
        }

        try startIfNeeded()
        guard let stdinHandle else {
            throw AgentBackendError.processLaunchFailed("stdin unavailable")
        }

        let payload: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": userMessage
            ]
        ]
        var jsonData = try JSONSerialization.data(withJSONObject: payload)
        jsonData.append(0x0A)
        assistantFallback = ""

        do {
            try stdinHandle.write(contentsOf: jsonData)
        } catch {
            tearDownProcess()
            throw error
        }

        turnSequence &+= 1
        let currentTurnID = turnSequence
        let effectiveTimeout = max(5.0, min(timeoutSeconds, 86_400.0))

        timeoutTask?.cancel()
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(effectiveTimeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.handleTurnTimeout(turnID: currentTurnID, timeoutSeconds: effectiveTimeout)
        }

        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.pendingContinuation = continuation
                self.pendingTurnID = currentTurnID
            }
        } onCancel: {
            Task { [weak self] in
                await self?.handleTurnCancelled(turnID: currentTurnID)
            }
        }

        isWarmed = true
        if countsTowardRecycle {
            turnsInCurrentProcess += 1
        }
        return response
    }

    /// External teardown: cancels any in-flight prewarm task and terminates the subprocess.
    public func stop() {
        inFlightPrewarmTask?.cancel()
        inFlightPrewarmTask = nil
        inFlightPrewarmID = nil
        tearDownProcess()
    }

    /// Internal subprocess cleanup used by `startIfNeeded()`, recycle, and turn cancellation/timeout
    /// without cancelling `inFlightPrewarmTask` (which calls into `startIfNeeded()` itself).
    private func tearDownProcess() {
        timeoutTask?.cancel()
        timeoutTask = nil
        readerTask?.cancel()
        readerTask = nil
        activeProcessID = nil
        activeStatusHandler = nil
        isWarmed = false
        turnsInCurrentProcess = 0
        pendingTurnID = nil
        if let cont = pendingContinuation {
            pendingContinuation = nil
            cont.resume(throwing: CancellationError())
        }
        try? stdinHandle?.close()
        stdinHandle = nil
        stdoutReadHandle?.close()
        stdoutReadHandle = nil
        stderrReadHandle?.close()
        stderrReadHandle = nil
        stderrTail = nil
        if let proc = process {
            ManagedProcessRegistry.shared.unregister(proc)
            if proc.isRunning {
                proc.terminate()
            }
        }
        process = nil
    }
}
