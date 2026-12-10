import Foundation

/// CLI arguments and environment overrides computed for launching `claude`.
public struct ClaudeCLILaunchSpec: Sendable, Equatable {
    public let arguments: [String]
    public let environmentOverrides: [String: String]

    public init(arguments: [String], environmentOverrides: [String: String] = [:]) {
        self.arguments = arguments
        self.environmentOverrides = environmentOverrides
    }
}

extension ClaudeCLIBackend {
    /// Built-in Claude Code orchestration/cron/worktree/review tools that live-call workers should
    /// never invoke (e.g. `ReportFindings` causes a redundant +5-6s trailing synthesis turn).
    public static let disallowedOrchestrationTools: [String] = [
        "ReportFindings",
        "Task",
        "TaskOutput",
        "TaskStop",
        "CronCreate",
        "CronDelete",
        "CronList",
        "ScheduleWakeup",
        "EnterWorktree",
        "ExitWorktree",
        "DesignSync",
        "ListAgents",
        "Monitor",
        "PushNotification",
        "RemoteTrigger",
        "SendMessage",
        "Workflow"
    ]

    internal static func supportsEffort(model: String?) -> Bool {
        guard let normalized = model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return true
        }
        return normalized != "haiku" && !normalized.hasPrefix("claude-haiku-4-5")
    }

    /// Builds deterministic `claude` CLI arguments and environment overrides for both one-shot and
    /// persistent `stream-json` sessions.
    public static func buildLaunchSpec(
        persistent: Bool,
        model: String?,
        effort: String?,
        systemPrompt: String,
        prompt: String? = nil,
        allowTools: Bool,
        readOnly: Bool,
        allowWebSearch: Bool,
        maxTurns: Int? = nil,
        disableThinking: Bool? = nil,
        includeMCPServers: Bool = true,
        includeCloudMCPServers: Bool = true,
        includeUserSkills: Bool = true,
        speed: ClaudeSpeed = .cliDefault,
        thinkingLevel: ClaudeThinkingLevel = .cueDefault
    ) -> ClaudeCLILaunchSpec {
        var args = persistent
            ? [
                "-p",
                "--input-format", "stream-json",
                "--output-format", "stream-json",
                "--verbose",
                "--no-session-persistence"
            ]
            : [
                "-p",
                "--output-format", "stream-json",
                "--verbose",
                "--no-session-persistence"
            ]
        var envOverrides: [String: String] = [:]
        var sessionSettings: [String: Bool] = [:]

        let model = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let model, !model.isEmpty {
            args += ["--model", model]
        }
        let supportsEffort = Self.supportsEffort(model: model)
        let selectedThinking = supportsEffort || thinkingLevel == .cliDefault ? thinkingLevel : .cueDefault
        switch selectedThinking {
        case .cueDefault:
            if let effort, !effort.isEmpty {
                args += ["--effort", effort]
            }
            let effectiveDisableThinking = disableThinking ?? (!allowTools && (effort == nil || effort == "low"))
            if effectiveDisableThinking {
                sessionSettings["alwaysThinkingEnabled"] = false
                envOverrides["MAX_THINKING_TOKENS"] = "0"
            }
        case .cliDefault:
            break
        case .low, .medium, .high, .xhigh, .max:
            args += ["--effort", selectedThinking.rawValue]
            envOverrides["CLAUDE_CODE_EFFORT_LEVEL"] = selectedThinking.rawValue
            sessionSettings["alwaysThinkingEnabled"] = true
        }
        if let maxTurns, maxTurns > 0 {
            args += ["--max-turns", String(maxTurns)]
        }

        if speed != .cliDefault {
            sessionSettings["fastMode"] = speed == .fast && ClaudeSpeed.supportsFastMode(model: model)
        }
        if !sessionSettings.isEmpty,
           let data = try? JSONSerialization.data(withJSONObject: sessionSettings, options: .sortedKeys) {
            args += ["--settings", String(decoding: data, as: UTF8.self)]
        }

        if !allowTools {
            // Pure reasoning mode: strip all built-in tools, MCPs, slash/skill listings, and
            // coding-agent workspace settings while keeping OAuth subscription auth intact.
            args += [
                "--tools", "",
                "--strict-mcp-config",
                "--permission-mode", "plan",
                "--disable-slash-commands",
                "--setting-sources", ""
            ]
            if !systemPrompt.isEmpty {
                args += ["--system-prompt", systemPrompt]
            }
        } else {
            if !includeMCPServers {
                // Fast local CLI + file + web mode: skip MCP startup/schemas and restrict built-ins
                // via `--tools` so `ReportFindings` and deferred `ToolSearch` are never loaded and
                // `WebSearch` executes directly on Turn 1.
                var builtInTools = ["Bash", "Read", "Grep", "Glob"]
                if !readOnly {
                    builtInTools += ["Edit", "Write"]
                }
                if includeUserSkills {
                    builtInTools += ["Skill"]
                }
                if allowWebSearch {
                    builtInTools += ["WebSearch", "WebFetch"]
                }
                let joined = builtInTools.joined(separator: ",")
                args += [
                    "--tools", joined,
                    "--strict-mcp-config",
                    "--permission-mode", "dontAsk",
                    "--allowedTools", joined
                ]
                if !includeUserSkills {
                    args += ["--disable-slash-commands"]
                }
            } else {
                // MCP-preserving mode: do NOT pass `--tools` here because removing `ToolSearch`
                // while MCP servers are connected disables deferred tool loading and dumps every
                // MCP schema eagerly into the prompt. Instead block non-research built-in tools
                // via `--disallowedTools`.
                var allowed = ["Bash", "Read", "Grep", "Glob", "ListMcpResourcesTool", "ReadMcpResourceTool", "mcp__*"]
                var disallowed = Self.disallowedOrchestrationTools
                if readOnly {
                    disallowed += ["Edit", "Write", "NotebookEdit"]
                } else {
                    allowed += ["Edit", "Write"]
                }
                if includeUserSkills {
                    allowed += ["Skill"]
                } else {
                    disallowed += ["Skill"]
                    args += ["--disable-slash-commands"]
                }
                if allowWebSearch {
                    allowed += ["WebSearch", "WebFetch"]
                } else {
                    disallowed += ["WebSearch", "WebFetch"]
                }
                args += [
                    "--permission-mode", "dontAsk",
                    "--allowedTools", allowed.joined(separator: ","),
                    "--disallowedTools", disallowed.joined(separator: ",")
                ]
                if !includeCloudMCPServers {
                    envOverrides["ENABLE_CLAUDEAI_MCP_SERVERS"] = "false"
                }
            }

            if !systemPrompt.isEmpty {
                args += ["--append-system-prompt", systemPrompt]
            }
        }

        if !persistent, let prompt {
            args.append("--")
            args.append(prompt)
        }

        return ClaudeCLILaunchSpec(arguments: args, environmentOverrides: envOverrides)
    }
}
