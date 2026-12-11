import Foundation

public struct CodexModelOption: Decodable, Equatable, Identifiable, Sendable {
    public let slug: String
    public let displayName: String
    fileprivate let visibility: String
    private let serviceTiers: [ServiceTier]?
    private let supportedReasoningLevels: [ReasoningLevel]?

    private struct ServiceTier: Decodable, Equatable, Sendable {
        let id: String
    }

    private struct ReasoningLevel: Decodable, Equatable, Sendable {
        let effort: String
    }

    public var id: String { slug }
    public var thinkingLevels: [CodexThinkingLevel] {
        supportedReasoningLevels?.compactMap { CodexThinkingLevel(rawValue: $0.effort) } ?? []
    }

    public var supportsUltrafast: Bool {
        // These models support Ultrafast even when the bundled catalog omits the tier.
        slug == "gpt-6.2-sol" || slug == "gpt-6.2-astra"
            || serviceTiers?.contains { $0.id == CodexSpeed.ultrafast.rawValue } == true
    }
}

public enum CodexModelDiscoveryResult: Equatable, Sendable {
    case loaded([CodexModelOption])
    case failed
}

/// Runs OpenAI Codex CLI (`codex exec --json`) using the user's existing logged-in Codex subscription.
/// Uses `--sandbox read-only` during live calls and can enable live web search.
public final class CodexCLIBackend: AgentBackend, @unchecked Sendable {
    private static let minimumStandardSpeedVersion = SemanticVersion(major: 0, minor: 131, patch: 0)
    public static let standardSpeedUpgradeMessage =
        "Standard speed requires Codex CLI \(minimumStandardSpeedVersion) or later."

    public let name = "Codex CLI"
    private let cliPathOverride: String
    private let speed: CodexSpeed
    private let thinkingLevel: CodexThinkingLevel

    public init(
        cliPathOverride: String = "",
        speed: CodexSpeed = .cliDefault,
        thinkingLevel: CodexThinkingLevel = .cliDefault
    ) {
        self.cliPathOverride = cliPathOverride
        self.speed = speed
        self.thinkingLevel = thinkingLevel
    }

    public static func supportsStandardSpeed(executable: String) async -> Bool? {
        guard let output = try? await SubprocessRunner.run(
            executable: executable,
            arguments: ["--version"],
            workingDirectory: FileManager.default.homeDirectoryForCurrentUser.path,
            timeoutSeconds: 3,
            onLine: { _ in }
        ), output.exitCode == 0 else { return nil }

        let prefix = "codex-cli "
        guard let line = output.stdoutLines.first(where: { $0.hasPrefix(prefix) }),
              let version = SemanticVersion(String(line.dropFirst(prefix.count))) else { return nil }
        return version >= minimumStandardSpeedVersion
    }

    public static func discoverModels(executable: String) async -> CodexModelDiscoveryResult {
        struct Catalog: Decodable {
            let models: [CodexModelOption]
        }

        guard let output = try? await SubprocessRunner.run(
            executable: executable,
            arguments: ["debug", "models"],
            workingDirectory: FileManager.default.homeDirectoryForCurrentUser.path,
            timeoutSeconds: 6,
            onLine: { _ in }
        ), output.exitCode == 0, !output.stdoutTruncated else { return .failed }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let data = Data(output.stdoutLines.joined(separator: "\n").utf8)
        guard let catalog = try? decoder.decode(Catalog.self, from: data) else { return .failed }
        return .loaded(catalog.models.filter { $0.visibility == "list" })
    }

    public static func availableModels(executable: String) async -> [CodexModelOption] {
        switch await discoverModels(executable: executable) {
        case .loaded(let models):
            return models
        case .failed:
            return []
        }
    }

    internal static func loginCommandExecutable(resolvedExecutable: String, cliPathOverride: String) -> String {
        guard !cliPathOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "codex"
        }
        guard !resolvedExecutable.isEmpty else {
            return "codex"
        }
        let isShellSafe = resolvedExecutable.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x30...0x39, // 0-9
                 0x41...0x5A, // A-Z
                 0x61...0x7A, // a-z
                 0x2B,        // +
                 0x2C,        // ,
                 0x2D,        // -
                 0x2E,        // .
                 0x2F,        // /
                 0x3A,        // :
                 0x3D,        // =
                 0x40,        // @
                 0x5F:        // _
                return true
            default:
                return false
            }
        }
        if isShellSafe {
            return resolvedExecutable
        }
        let escaped = resolvedExecutable.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    public func run(
        _ request: AgentRunRequest,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> AgentRunResponse {
        guard let executable = CLIEnvironment.resolveExecutable(named: "codex", overridePath: cliPathOverride) else {
            throw AgentBackendError.cliNotFound("codex")
        }

        var args = ["exec", "--json", "--skip-git-repo-check"]

        if request.readOnly {
            args += ["--sandbox", "read-only"]
        } else {
            args += ["--sandbox", "workspace-write"]
        }

        if let model = request.model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            args += ["-m", model]
        }

        if speed != .cliDefault {
            args += ["-c", "service_tier=\"\(speed.rawValue)\""]
        }

        if thinkingLevel != .cliDefault {
            args += ["-c", "model_reasoning_effort=\"\(thinkingLevel.rawValue)\""]
        }

        let webSearchMode = request.allowTools && request.allowWebSearch ? "live" : "disabled"
        args += ["-c", "web_search=\"\(webSearchMode)\""]

        let combinedPrompt: String
        if request.systemPrompt.isEmpty {
            combinedPrompt = request.prompt
        } else {
            combinedPrompt = """
            <SYSTEM_INSTRUCTIONS>
            \(request.systemPrompt)
            </SYSTEM_INSTRUCTIONS>

            \(request.prompt)
            """
        }
        args.append(combinedPrompt)

        let startedAt = Date()
        let output = try await SubprocessRunner.run(
            executable: executable,
            arguments: args,
            workingDirectory: request.workingDirectory,
            timeoutSeconds: request.timeoutSeconds,
            onLine: { line in
                if let status = Self.extractStatus(from: line) {
                    onStatus?(status)
                }
            }
        )

        if output.stdoutTruncated || output.stderrTruncated {
            CueLogger.shared.warn(
                "codex",
                "[\(request.role.rawValue)] Output capped (stdoutTruncated=\(output.stdoutTruncated), stderrTruncated=\(output.stderrTruncated))"
            )
        }

        let parsed = Self.parseRun(output.stdoutLines)
        let durationMs = Int(Date().timeIntervalSince(startedAt) * 1000)

        CueLogger.shared.info(
            "codex",
            "[\(request.role.rawValue)] wall=\(durationMs)ms tools=\(parsed.toolActivity.count)"
        )

        if CueLogger.shared.isLLMTraceEnabled {
            var traceMeta: [String: String] = [
                "exit_code": String(output.exitCode),
                "tools": String(parsed.toolActivity.count)
            ]
            if let tid = parsed.threadID {
                traceMeta["thread_id"] = tid
            }
            if output.exitCode != 0 && !output.stderr.isEmpty {
                traceMeta["stderr"] = String(output.stderr.prefix(1_000))
            }
            CueLogger.shared.recordLLMExchange(
                role: request.role.rawValue,
                backend: "codex",
                model: request.model ?? "",
                systemPrompt: request.systemPrompt,
                prompt: request.prompt,
                response: parsed.finalText,
                durationMs: durationMs,
                metadata: traceMeta
            )
        }

        if parsed.turnFailed || (output.exitCode != 0 && !parsed.turnCompleted) {
            let stderr = output.stderr
            if speed == .standard && parsed.threadID == nil
                && stderr.contains("Error loading config.toml")
                && stderr.contains("unknown variant `default`")
                && stderr.contains("`fast`") {
                let message = Self.standardSpeedUpgradeMessage + " Update Codex CLI or choose CLI Default in Cue Settings."
                CueLogger.shared.error("codex", "[\(request.role.rawValue)] \(message)")
                throw AgentBackendError.nonZeroExit(output.exitCode, message)
            }

            let diagnostic = parsed.failureMessage ?? parsed.lastError ?? Self.stderrDiagnostic(stderr)
            let normalized = diagnostic.lowercased()
            if normalized.contains("401 unauthorized") || normalized.contains("missing bearer or basic authentication")
                || normalized.contains("not logged in") {
                let loginExecutable = Self.loginCommandExecutable(
                    resolvedExecutable: executable,
                    cliPathOverride: cliPathOverride
                )
                let error = AgentBackendError.authenticationRequired(
                    provider: "Codex",
                    loginCommand: "\(loginExecutable) login"
                )
                CueLogger.shared.error("codex", "[\(request.role.rawValue)] \(error.localizedDescription)")
                throw error
            }
            CueLogger.shared.error("codex", "[\(request.role.rawValue)] exit=\(output.exitCode) \(diagnostic.prefix(400))")
            throw AgentBackendError.nonZeroExit(output.exitCode, diagnostic)
        }
        guard !parsed.finalText.isEmpty else {
            throw AgentBackendError.emptyOutput
        }

        return AgentRunResponse(
            text: parsed.finalText,
            sessionID: parsed.threadID,
            toolActivity: parsed.toolActivity,
            durationMs: durationMs,
            backendName: name
        )
    }

    /// Parses `codex exec --json` JSONL events into final agent message text, thread ID, and tool activity.
    public static func parseCodexJSONL(_ lines: [String]) -> (finalText: String, threadID: String?, toolActivity: [String]) {
        let parsed = parseRun(lines)
        return (parsed.finalText, parsed.threadID, parsed.toolActivity)
    }

    private struct ParsedRun {
        var finalText = ""
        var threadID: String?
        var toolActivity: [String] = []
        var lastError: String?
        var failureMessage: String?
        var turnFailed = false
        var turnCompleted = false
    }

    private static func parseRun(_ lines: [String]) -> ParsedRun {
        var parsed = ParsedRun()

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"),
                  let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else {
                continue
            }

            if type == "thread.started", let tid = obj["thread_id"] as? String {
                parsed.threadID = tid
            } else if type == "turn.completed" {
                parsed.turnCompleted = true
            } else if type == "turn.failed" {
                parsed.turnFailed = true
                parsed.failureMessage = (obj["error"] as? [String: Any])?["message"] as? String
            } else if type == "error", let message = obj["message"] as? String {
                parsed.lastError = message
            } else if type == "item.completed", let item = obj["item"] as? [String: Any] {
                let itemType = item["type"] as? String ?? ""
                if itemType == "agent_message", let text = item["text"] as? String, !text.isEmpty {
                    parsed.finalText = text
                } else if itemType == "command_execution", let cmd = item["command"] as? String {
                    parsed.toolActivity.append("cmd: \(cmd.prefix(40))")
                } else if itemType == "web_search" {
                    parsed.toolActivity.append("Web search")
                } else if itemType == "mcp_tool_call", let tool = item["tool"] as? String {
                    parsed.toolActivity.append(tool)
                }
            }
        }

        parsed.finalText = parsed.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        return parsed
    }

    private static func stderrDiagnostic(_ stderr: String) -> String {
        stderr.split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("Reading additional input from stdin") }
            .joined(separator: "\n")
    }

    private static func extractStatus(from line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            return nil
        }

        if type == "error", let message = obj["message"] as? String, message.hasPrefix("Reconnecting...") {
            return "Reconnecting to Codex…"
        }
        guard type == "item.started", let item = obj["item"] as? [String: Any] else { return nil }
        let itemType = item["type"] as? String ?? ""
        if itemType == "command_execution" {
            return "Searching local tools…"
        } else if itemType == "web_search" {
            return "Searching web…"
        } else if itemType == "mcp_tool_call", let tool = item["tool"] as? String {
            return "Using \(tool)…"
        }
        return nil
    }
}
