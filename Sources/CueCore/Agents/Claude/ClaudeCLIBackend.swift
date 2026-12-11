import Foundation

/// Runs Claude Code CLI (`claude`) headlessly via `--output-format stream-json`
/// using the user's existing logged-in Claude subscription (no API key required).
/// Supports persistent `--input-format stream-json` sessions (`ClaudePersistentSession`) for
/// low-latency cached coaching as well as parallel isolated worker invocations for deep research.
public final class ClaudeCLIBackend: AgentBackend, @unchecked Sendable {
    public let name = "Claude Code"
    private let cliPathOverride: String
    private let speed: ClaudeSpeed
    private let thinkingLevel: ClaudeThinkingLevel

    public init(
        cliPathOverride: String = "",
        speed: ClaudeSpeed = .cliDefault,
        thinkingLevel: ClaudeThinkingLevel = .cueDefault
    ) {
        self.cliPathOverride = cliPathOverride
        self.speed = speed
        self.thinkingLevel = thinkingLevel
    }

    /// Queries `claude auth status` to check whether Claude Code is currently logged in.
    /// Returns `true` when authenticated, `false` when explicitly signed out, and `nil` if
    /// the check timed out, failed to run, or returned unrecognized output.
    public static func isAuthenticated(executable: String) async -> Bool? {
        struct AuthStatus: Decodable {
            let loggedIn: Bool
        }

        guard let output = try? await SubprocessRunner.run(
            executable: executable,
            arguments: ["auth", "status"],
            workingDirectory: FileManager.default.homeDirectoryForCurrentUser.path,
            timeoutSeconds: 3,
            onLine: { _ in }
        ), !output.stdoutTruncated else {
            return nil
        }

        let raw = output.stdoutLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let status = try? JSONDecoder().decode(AuthStatus.self, from: data) else {
            return nil
        }
        return status.loggedIn
    }

    public func run(
        _ request: AgentRunRequest,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> AgentRunResponse {
        guard let executable = CLIEnvironment.resolveExecutable(named: "claude", overridePath: cliPathOverride) else {
            throw AgentBackendError.cliNotFound("claude")
        }

        let spec = Self.buildLaunchSpec(
            persistent: false,
            model: request.model,
            effort: request.effort,
            systemPrompt: request.systemPrompt,
            prompt: request.prompt,
            allowTools: request.allowTools,
            readOnly: request.readOnly,
            allowWebSearch: request.allowWebSearch,
            maxTurns: request.maxTurns,
            disableThinking: request.disableThinking,
            includeMCPServers: request.includeMCPServers,
            includeCloudMCPServers: request.includeCloudMCPServers,
            includeUserSkills: request.includeUserSkills,
            speed: speed,
            thinkingLevel: thinkingLevel
        )

        let startedAt = Date()
        let toolTracker = ClaudeToolCallTracker(label: request.role.rawValue)
        let output = try await SubprocessRunner.run(
            executable: executable,
            arguments: spec.arguments,
            environmentOverrides: spec.environmentOverrides,
            workingDirectory: request.workingDirectory,
            timeoutSeconds: request.timeoutSeconds,
            onLine: { line in
                if let toolName = toolTracker.observeLine(line) {
                    onStatus?(toolName)
                }
            }
        )

        if output.stdoutTruncated || output.stderrTruncated {
            CueLogger.shared.warn(
                "claude",
                "[\(request.role.rawValue)] Output capped (stdoutTruncated=\(output.stdoutTruncated), stderrTruncated=\(output.stderrTruncated))"
            )
        }

        let parsed = ClaudeStreamParser.parseStreamJSONResult(output.stdoutLines)
        let durationMs = Int(Date().timeIntervalSince(startedAt) * 1000)

        if !parsed.telemetry.permissionDenials.isEmpty {
            CueLogger.shared.warn(
                "claude",
                "[\(request.role.rawValue)] Permission denials: \(parsed.telemetry.permissionDenials.joined(separator: " | "))"
            )
        }
        if parsed.telemetry.hitMaxTurns {
            CueLogger.shared.warn(
                "claude",
                "[\(request.role.rawValue)] Hit --max-turns limit before emitting final output (turns=\(parsed.telemetry.numTurns))"
            )
        }
        CueLogger.shared.info("claude", "[\(request.role.rawValue)] wall=\(durationMs)ms \(parsed.telemetry.compactLogSummary)")
        var metricFields: [String: String] = [
            "model": parsed.telemetry.modelName ?? "",
            "ttft_ms": parsed.telemetry.ttftMs.map(String.init) ?? "",
            "api_ms": parsed.telemetry.apiMs.map(String.init) ?? "",
            "turns": String(parsed.telemetry.numTurns),
            "cache_read": String(parsed.telemetry.cacheReadTokens),
            "cache_write": String(parsed.telemetry.cacheCreationTokens)
        ]
        if parsed.telemetry.hitMaxTurns {
            metricFields["hit_max_turns"] = "true"
        }
        CueLogger.shared.recordMetric(
            stage: "claude.\(request.role.rawValue)",
            durationMs: durationMs,
            toolErrors: parsed.telemetry.toolErrors.count,
            permissionDenials: parsed.telemetry.permissionDenials.count,
            fields: metricFields
        )

        if CueLogger.shared.isLLMTraceEnabled {
            var traceMeta = metricFields
            traceMeta["exit_code"] = String(output.exitCode)
            if !parsed.telemetry.permissionDenials.isEmpty {
                traceMeta["permission_denials"] = parsed.telemetry.permissionDenials.joined(separator: " | ")
            }
            if parsed.isError {
                traceMeta["is_error"] = "true"
            }
            if output.exitCode != 0 && !output.stderr.isEmpty {
                traceMeta["stderr"] = String(output.stderr.prefix(1_000))
            }
            CueLogger.shared.recordLLMExchange(
                role: request.role.rawValue,
                backend: "claude",
                model: parsed.telemetry.modelName ?? (request.model ?? ""),
                systemPrompt: request.systemPrompt,
                prompt: request.prompt,
                response: parsed.finalText,
                durationMs: durationMs,
                toolCalls: toolTracker.snapshotTraceEntries(),
                metadata: traceMeta
            )
        }

        let structuredDiagnostic = parsed.errorDetail ?? (parsed.isError ? parsed.finalText : "")
        let isAuthFailure: Bool = {
            if !structuredDiagnostic.isEmpty {
                return ClaudeStreamParser.isAuthenticationError(structuredDiagnostic)
            }
            if parsed.isError || (output.exitCode != 0 && !parsed.hasTerminalResult) {
                return ClaudeStreamParser.isAuthenticationError(output.stderr)
            }
            return false
        }()

        if isAuthFailure {
            let error = AgentBackendError.authenticationRequired(
                provider: "Claude",
                loginCommand: Self.loginCommand(
                    resolvedExecutable: executable,
                    cliPathOverride: cliPathOverride
                )
            )
            CueLogger.shared.error("claude", "[\(request.role.rawValue)] \(error.localizedDescription)")
            throw error
        }

        if parsed.isError {
            let detail = structuredDiagnostic.isEmpty ? output.stderr : structuredDiagnostic
            CueLogger.shared.error(
                "claude",
                "[\(request.role.rawValue)] result error (exit=\(output.exitCode)): \(detail.prefix(240))"
            )
            if output.exitCode != 0 {
                throw AgentBackendError.nonZeroExit(output.exitCode, detail)
            }
            throw AgentBackendError.resultError(detail)
        }

        // Preserve valid terminal results when a wrapper exits nonzero during cleanup after emitting
        // a non-error terminal result; otherwise fail on nonzero exit with no usable terminal result.
        if output.exitCode != 0 && (!parsed.hasTerminalResult || parsed.finalText.isEmpty) {
            let detail = parsed.finalText.isEmpty ? output.stderr : parsed.finalText
            CueLogger.shared.error("claude", "[\(request.role.rawValue)] exit=\(output.exitCode) stderr=\(detail.prefix(240))")
            throw AgentBackendError.nonZeroExit(output.exitCode, detail)
        }
        guard !parsed.finalText.isEmpty else {
            throw AgentBackendError.emptyOutput
        }

        return AgentRunResponse(
            text: parsed.finalText,
            sessionID: parsed.sessionID,
            toolActivity: parsed.toolActivity,
            durationMs: durationMs,
            backendName: name,
            telemetry: parsed.telemetry
        )
    }
}
