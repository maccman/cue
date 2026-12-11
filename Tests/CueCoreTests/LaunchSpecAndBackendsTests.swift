import Foundation
import Testing
@testable import CueCore

@Suite("Launch Spec, Backends, Process Registry & Logging")
struct LaunchSpecAndBackendsTests {

    @Test("Claude stream-json parser extracts result, session ID, tools, and speed telemetry")
    func claudeStreamParser() {
        let lines = [
            #"{"type":"system","subtype":"init","session_id":"sess-123"}"#,
            #"{"type":"assistant","session_id":"sess-123","message":{"model":"claude-haiku-4-5","content":[{"type":"tool_use","id":"t1","name":"Read"},{"type":"text","text":"Working..."}]}}"#,
            #"{"type":"user","session_id":"sess-123","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","is_error":true,"content":"exitCode 4: missing db"}]}}"#,
            #"{"type":"result","session_id":"sess-123","duration_api_ms":1120,"ttft_ms":430,"num_turns":2,"usage":{"input_tokens":12,"cache_read_input_tokens":8100,"cache_creation_input_tokens":200,"output_tokens":45},"permission_denials":[{"tool_name":"Bash","tool_input":{"command":"cal-cli list"}}],"result":"{\"should_speak\":false,\"tip\":null,\"research_requests\":[]}"}"#
        ]
        let parsed = ClaudeCLIBackend.parseStreamJSONLines(lines)
        #expect(parsed.sessionID == "sess-123")
        #expect(parsed.toolActivity == ["Read"])
        #expect(parsed.finalText.contains("should_speak"))
        #expect(parsed.telemetry.apiMs == 1120)
        #expect(parsed.telemetry.ttftMs == 430)
        #expect(parsed.telemetry.numTurns == 2)
        #expect(parsed.telemetry.cacheReadTokens == 8100)
        #expect(parsed.telemetry.toolErrors.count == 1)
        #expect(parsed.telemetry.permissionDenials.count == 1)
        #expect(parsed.telemetry.resultSubtype == nil)
        #expect(!parsed.telemetry.hitMaxTurns)
        #expect(!parsed.telemetry.compactLogSummary.contains("MAX_TURNS"))
    }

    @Test("Claude stream-json parser detects error_max_turns subtype and flags MAX_TURNS in compactLogSummary")
    func claudeStreamParserMaxTurnsSubtype() {
        let lines = [
            #"{"type":"system","subtype":"init","session_id":"sess-max-1"}"#,
            #"{"type":"assistant","session_id":"sess-max-1","message":{"model":"claude-sonnet-4-5","content":[{"type":"tool_use","id":"t1","name":"Read"}]}}"#,
            #"{"type":"result","subtype":"error_max_turns","session_id":"sess-max-1","duration_api_ms":3420,"ttft_ms":510,"num_turns":10,"usage":{"input_tokens":20,"cache_read_input_tokens":12400,"cache_creation_input_tokens":150,"output_tokens":90}}"#
        ]
        let parsed = ClaudeCLIBackend.parseStreamJSONLines(lines)
        #expect(parsed.sessionID == "sess-max-1")
        #expect(parsed.telemetry.numTurns == 10)
        #expect(parsed.telemetry.resultSubtype == "error_max_turns")
        #expect(parsed.telemetry.hitMaxTurns)
        #expect(parsed.telemetry.compactLogSummary.contains("MAX_TURNS"))
        #expect(parsed.telemetry.compactLogSummary.hasSuffix(" MAX_TURNS"))
    }

    @Test("Codex JSONL parser extracts thread ID, tool activity, and final agent message")
    func codexJSONLParser() {
        let lines = [
            #"{"type":"thread.started","thread_id":"thread-abc"}"#,
            #"{"type":"item.completed","item":{"id":"item_1","type":"command_execution","command":"rg pricing docs/"}}"#,
            #"{"type":"item.completed","item":{"id":"search_1","type":"web_search","query":"private query"}}"#,
            #"{"type":"item.completed","item":{"id":"item_2","type":"agent_message","text":"{\"found\":true,\"title\":\"Pricing\",\"bullets\":[\"$49/mo\"],\"context_fact\":\"Standard tier is $49/mo\"}"}}"#
        ]
        let parsed = CodexCLIBackend.parseCodexJSONL(lines)
        #expect(parsed.threadID == "thread-abc")
        #expect(parsed.toolActivity == ["cmd: rg pricing docs/", "Web search"])
        #expect(parsed.finalText.contains("$49/mo"))
    }

    @Test("Codex reports the terminal JSON error and rejects unfinished replies", arguments: [true, false])
    func codexFailedTurn(authFailure: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let executable = directory.appendingPathComponent("codex")
        let failure = authFailure
            ? "unexpected status 401 Unauthorized: Missing bearer or basic authentication in header"
            : "Responses connection closed before completion"
        let script = """
        #!/bin/sh
        printf '%s\\n' "$@" > arguments.txt
        echo 'Reading additional input from stdin...' >&2
        echo '{"type":"thread.started","thread_id":"thread-test"}'
        echo '{"type":"item.completed","item":{"type":"agent_message","text":"Partial response"}}'
        echo '{"type":"error","message":"Reconnecting... 1/5"}'
        echo '{"type":"turn.failed","error":{"message":"\(failure)"}}'
        exit 1
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let backend = CodexCLIBackend(cliPathOverride: executable.path)
        let request = AgentRunRequest(
            role: .fastCoach,
            prompt: "Coach",
            systemPrompt: "",
            allowTools: false,
            workingDirectory: directory.path
        )
        do {
            _ = try await backend.run(request)
            Issue.record("Expected the failed turn to throw.")
        } catch {
            let diagnostic = error.localizedDescription
            #expect(diagnostic.contains(authFailure ? "codex login" : failure))
            #expect(!diagnostic.contains("Reading additional input"))
        }
        let arguments = try String(contentsOf: directory.appendingPathComponent("arguments.txt"), encoding: .utf8)
        #expect(arguments.contains(#"web_search="disabled""#))
    }

    @Test(
        "Codex and Hybrid pass the configured model, speed, and thinking level to Codex exec",
        arguments: [AgentBackendChoice.codexOnly, .hybridClaudeCodex], CodexSpeed.allCases
    )
    @MainActor
    func codexLaunchSettings(choice: AgentBackendChoice, speed: CodexSpeed) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let executable = directory.appendingPathComponent("codex")
        let script = #"""
        #!/bin/sh
        if [ "$1" = '--version' ]; then
            echo 'codex-cli 0.131.0'
            exit 0
        fi
        if [ "$1 $2" = 'debug models' ]; then
            cat <<'JSON'
        {"models":[
            {"slug":"gpt-6.2-sol","display_name":"GPT-6.2 Sol","visibility":"list",
             "service_tiers":[{"id":"priority"}],"supported_reasoning_levels":[{"effort":"low"},{"effort":"xhigh"}]},
            {"slug":"gpt-6.2-astra","display_name":"GPT-6.2 Astra","visibility":"list",
             "supported_reasoning_levels":[{"effort":"low"},{"effort":"ultra"},{"effort":"unknown"}]},
            {"slug":"new-model","display_name":"New Model","visibility":"list","service_tiers":[{"id":"ultrafast"}]},
            {"slug":"older-model","display_name":"Older Model","visibility":"list"},
            {"slug":"hidden-model","display_name":"Hidden Model","visibility":"hide"}
        ]}
        JSON
            exit 0
        fi
        printf '%s\n' "$@" > arguments.txt
        echo '{"type":"item.completed","item":{"type":"agent_message","text":"Brief ready"}}'
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let suiteName = "com.cueapp.tests.codex-launch.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SettingsStore(userDefaults: defaults)
        store.settings.backendChoice = choice
        store.settings.codexCLIPath = executable.path
        let ultrafastModel = choice == .codexOnly ? "gpt-6.2-sol" : "gpt-6.2-astra"
        let ultrafastThinking: CodexThinkingLevel = choice == .codexOnly ? .xhigh : .ultra
        switch speed {
        case .cliDefault:
            store.settings.codexModel = " "
        case .standard, .fast:
            store.settings.codexModel = " test-model "
        case .ultrafast:
            store.settings.codexModel = ultrafastModel
            store.settings.codexThinkingLevel = ultrafastThinking
            let models = await CodexCLIBackend.availableModels(executable: executable.path)
            #expect(models.map(\.slug) == ["gpt-6.2-sol", "gpt-6.2-astra", "new-model", "older-model"])
            #expect(models.filter(\.supportsUltrafast).map(\.displayName) == ["GPT-6.2 Sol", "GPT-6.2 Astra", "New Model"])
            #expect(models.map(\.thinkingLevels) == [[.low, .xhigh], [.low, .ultra], [], []])
        }
        store.settings.codexSpeed = speed

        let orchestrator = CallOrchestrator(settingsStore: store)
        let role: AgentRole = choice == .codexOnly ? .preCallBrief : .researchWorker
        let backend = try #require(orchestrator.makeBackend(for: role, settings: store.settings) as? CodexCLIBackend)
        let request = AgentRunRequest(
            role: role,
            prompt: "Brief",
            systemPrompt: "",
            allowTools: true,
            allowWebSearch: true,
            model: orchestrator.modelForRole(role, settings: store.settings),
            workingDirectory: directory.path
        )
        let response = try await backend.run(request)
        #expect(response.text == "Brief ready")

        let arguments = try String(contentsOf: directory.appendingPathComponent("arguments.txt"), encoding: .utf8)
        var expected = ["exec", "--json", "--skip-git-repo-check", "--sandbox", "read-only"]
        switch speed {
        case .cliDefault:
            break
        case .standard:
            expected += ["-m", "test-model", "-c", #"service_tier="default""#]
        case .fast:
            expected += ["-m", "test-model", "-c", #"service_tier="fast""#]
        case .ultrafast:
            expected += ["-m", ultrafastModel, "-c", #"service_tier="ultrafast""#]
            let effort = choice == .codexOnly ? "xhigh" : "ultra"
            expected += ["-c", "model_reasoning_effort=\"\(effort)\""]
        }
        expected += ["-c", #"web_search="live""#, "Brief"]
        #expect(arguments.split(separator: "\n").map(String.init) == expected)
        #expect(await CodexCLIBackend.supportsStandardSpeed(executable: executable.path) == true)
    }

    @Test("Older Codex CLIs get an upgrade message for Standard speed")
    func codexLegacyStandardSpeed() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let executable = directory.appendingPathComponent("codex")
        let script = #"""
        #!/bin/sh
        if [ "$1" = '--version' ]; then
            echo 'codex-cli 0.130.0'
            exit 0
        fi
        echo 'Error loading config.toml: unknown variant `default`, expected `fast` or `flex`' >&2
        exit 1
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        #expect(await CodexCLIBackend.supportsStandardSpeed(executable: executable.path) == false)
        let backend = CodexCLIBackend(cliPathOverride: executable.path, speed: .standard)
        let request = AgentRunRequest(
            role: .preCallBrief,
            prompt: "Brief",
            systemPrompt: "",
            allowTools: true,
            workingDirectory: directory.path
        )
        do {
            _ = try await backend.run(request)
            Issue.record("Expected the old CLI to reject Standard speed.")
        } catch {
            #expect(error.localizedDescription.contains(CodexCLIBackend.standardSpeedUpgradeMessage))
        }
    }

    @Test("CodexCLIBackend.discoverModels distinguishes failure from an empty catalog and visible models")
    func codexDiscoverModelsFailureVsEmptyCatalog() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        // 1. Missing executable -> .failed
        let missingPath = directory.appendingPathComponent("missing-codex").path
        #expect(await CodexCLIBackend.discoverModels(executable: missingPath) == .failed)
        #expect(await CodexCLIBackend.availableModels(executable: missingPath).isEmpty)

        func makeScript(named name: String, body: String) throws -> String {
            let url = directory.appendingPathComponent(name)
            try body.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return url.path
        }

        // 2. Non-zero exit -> .failed
        let nonZero = try makeScript(
            named: "codex-nonzero",
            body: """
            #!/bin/sh
            echo '{"models":[]}'
            exit 1
            """
        )
        #expect(await CodexCLIBackend.discoverModels(executable: nonZero) == .failed)

        // 3. Invalid JSON -> .failed
        let invalidJSON = try makeScript(
            named: "codex-invalid-json",
            body: """
            #!/bin/sh
            echo 'not valid json'
            exit 0
            """
        )
        #expect(await CodexCLIBackend.discoverModels(executable: invalidJSON) == .failed)

        // 4. Exit 0 with empty catalog -> .loaded([])
        let emptyCatalog = try makeScript(
            named: "codex-empty",
            body: """
            #!/bin/sh
            echo '{"models":[]}'
            exit 0
            """
        )
        #expect(await CodexCLIBackend.discoverModels(executable: emptyCatalog) == .loaded([]))

        // 5. Exit 0 with visible and hidden models -> .loaded([visible])
        let populated = try makeScript(
            named: "codex-populated",
            body: #"""
            #!/bin/sh
            echo '{"models":[{"slug":"visible-model","display_name":"Visible Model","visibility":"list"},{"slug":"hidden-model","display_name":"Hidden Model","visibility":"hide"}]}'
            exit 0
            """#
        )
        let result = await CodexCLIBackend.discoverModels(executable: populated)
        guard case .loaded(let models) = result else {
            Issue.record("Expected .loaded result for valid catalog, got \(result)")
            return
        }
        #expect(models.map(\.slug) == ["visible-model"])
        #expect(models.map(\.displayName) == ["Visible Model"])
    }

    @Test("CodexCLIBackend.loginCommandExecutable quotes custom paths safely and AgentBackendError formats login instructions")
    func codexLoginCommandExecutableAndAuthError() async throws {
        // Empty or whitespace override falls back to "codex".
        #expect(
            CodexCLIBackend.loginCommandExecutable(
                resolvedExecutable: "/opt/homebrew/bin/codex",
                cliPathOverride: ""
            ) == "codex"
        )
        #expect(
            CodexCLIBackend.loginCommandExecutable(
                resolvedExecutable: "/opt/homebrew/bin/codex",
                cliPathOverride: "   \t\n "
            ) == "codex"
        )

        // Safe custom path stays unquoted.
        #expect(
            CodexCLIBackend.loginCommandExecutable(
                resolvedExecutable: "/opt/homebrew/bin/codex",
                cliPathOverride: "/opt/homebrew/bin/codex"
            ) == "/opt/homebrew/bin/codex"
        )

        // Paths with spaces, single quotes, or shell metacharacters are POSIX single-quoted.
        #expect(
            CodexCLIBackend.loginCommandExecutable(
                resolvedExecutable: "/opt/test user/bin/codex",
                cliPathOverride: "/opt/test user/bin/codex"
            ) == "'/opt/test user/bin/codex'"
        )
        #expect(
            CodexCLIBackend.loginCommandExecutable(
                resolvedExecutable: "/opt/it's a path/codex",
                cliPathOverride: "/opt/it's a path/codex"
            ) == "'/opt/it'\\''s a path/codex'"
        )
        #expect(
            CodexCLIBackend.loginCommandExecutable(
                resolvedExecutable: "/opt/bin/codex(1)",
                cliPathOverride: "/opt/bin/codex(1)"
            ) == "'/opt/bin/codex(1)'"
        )

        // AgentBackendError.authenticationRequired produces clean login instructions.
        #expect(
            AgentBackendError.authenticationRequired(provider: "Codex", loginCommand: "codex login").localizedDescription
                .contains("Run `codex login`")
        )
        #expect(
            AgentBackendError.authenticationRequired(provider: "Codex", loginCommand: "/opt/homebrew/bin/codex login").localizedDescription
                .contains("Run `/opt/homebrew/bin/codex login`")
        )
        #expect(
            AgentBackendError.authenticationRequired(provider: "Codex", loginCommand: "'/opt/test user/bin/codex' login").localizedDescription
                .contains("Run `'/opt/test user/bin/codex' login`")
        )
        #expect(
            AgentBackendError.authenticationRequired(provider: "Claude", loginCommand: "claude auth login").localizedDescription
                .contains("Claude authentication failed. Run `claude auth login`")
        )

        // End-to-end: a 401 failure with a custom Codex path containing a space quotes the resolved path in the error.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex path \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let executable = directory.appendingPathComponent("codex")
        let script = """
        #!/bin/sh
        echo '{"type":"turn.failed","error":{"message":"401 Unauthorized: not logged in"}}'
        exit 1
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let backend = CodexCLIBackend(cliPathOverride: executable.path)
        let request = AgentRunRequest(
            role: .fastCoach,
            prompt: "Coach",
            systemPrompt: "",
            allowTools: false,
            workingDirectory: directory.path
        )
        do {
            _ = try await backend.run(request)
            Issue.record("Expected authenticationRequired error.")
        } catch let error as AgentBackendError {
            guard case .authenticationRequired(let provider, let loginCommand) = error else {
                Issue.record("Expected authenticationRequired, got \(error)")
                return
            }
            #expect(provider == "Codex")
            #expect(loginCommand == "'\(executable.path)' login")
            #expect(error.localizedDescription.contains("Run `'\(executable.path)' login`"))
        }
    }

    @Test("Claude one-shot backend throws authenticationRequired and nonZeroExit on is_error results")
    func claudeOneShotErrorAndAuthDetection() async throws {
        // Stream parser captures is_error and classifies Claude auth error signatures.
        let authLine = #"{"type":"result","subtype":"success","is_error":true,"result":"Failed to authenticate: OAuth session expired and could not be refreshed"}"#
        let parsedAuth = ClaudeStreamParser.parseStreamJSONResult([authLine])
        #expect(parsedAuth.isError)
        #expect(ClaudeStreamParser.isAuthenticationError(parsedAuth.finalText))
        #expect(ClaudeStreamParser.isAuthenticationError("Not logged in · Please run /login"))
        #expect(ClaudeStreamParser.isAuthenticationError("Invalid API key"))
        #expect(!ClaudeStreamParser.isAuthenticationError(#"{"should_speak":false}"#))
        #expect(ClaudeStreamParser.loginCommand(resolvedExecutable: "/opt/homebrew/bin/claude", cliPathOverride: "") == "claude auth login")
        #expect(ClaudeStreamParser.loginCommand(resolvedExecutable: "/opt/bin/claude", cliPathOverride: "/opt/bin/claude") == "/opt/bin/claude auth login")
        #expect(ClaudeStreamParser.loginCommand(resolvedExecutable: "/opt/my bin/claude", cliPathOverride: "/opt/my bin/claude") == "'/opt/my bin/claude' auth login")

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude auth test \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // 1. Auth failure with non-empty result text + exit 1 must throw authenticationRequired (never silent success).
        let authScript = directory.appendingPathComponent("claude-auth-fail")
        try """
        #!/bin/sh
        echo '{"type":"result","subtype":"success","is_error":true,"result":"Failed to authenticate: OAuth session expired and could not be refreshed"}'
        exit 1
        """.write(to: authScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: authScript.path)

        let authBackend = ClaudeCLIBackend(cliPathOverride: authScript.path)
        let req = AgentRunRequest(
            role: .preCallBrief,
            prompt: "Brief",
            systemPrompt: "",
            allowTools: false,
            workingDirectory: directory.path
        )
        do {
            _ = try await authBackend.run(req)
            Issue.record("Expected authenticationRequired error.")
        } catch let error as AgentBackendError {
            guard case .authenticationRequired(let provider, let loginCommand) = error else {
                Issue.record("Expected authenticationRequired, got \(error)")
                return
            }
            #expect(provider == "Claude")
            #expect(loginCommand == "'\(authScript.path)' auth login")
            #expect(error.localizedDescription.contains("Claude authentication failed"))
        }

        // 2. Non-auth is_error=true result with exit 0 throws resultError (even if stderr has an unrelated MCP 401).
        let genericErrScript = directory.appendingPathComponent("claude-generic-err")
        try """
        #!/bin/sh
        echo 'MCP server warning: 401 Unauthorized' >&2
        echo '{"type":"result","subtype":"error","is_error":true,"result":"Rate limit exceeded"}'
        exit 0
        """.write(to: genericErrScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: genericErrScript.path)

        let genericBackend = ClaudeCLIBackend(cliPathOverride: genericErrScript.path)
        do {
            _ = try await genericBackend.run(req)
            Issue.record("Expected resultError on is_error=true with exit 0.")
        } catch let error as AgentBackendError {
            guard case .resultError(let detail) = error else {
                Issue.record("Expected resultError, got \(error)")
                return
            }
            #expect(detail.contains("Rate limit exceeded"))
        }

        // 3. Valid terminal result (is_error=false) is preserved even if a CLI wrapper exits nonzero on cleanup.
        let wrapperExitScript = directory.appendingPathComponent("claude-wrapper-exit")
        try """
        #!/bin/sh
        echo '{"type":"result","subtype":"success","is_error":false,"result":"{\\"meetingTitle\\":\\"Sync\\"}"}'
        exit 1
        """.write(to: wrapperExitScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapperExitScript.path)

        let wrapperBackend = ClaudeCLIBackend(cliPathOverride: wrapperExitScript.path)
        let wrapperResponse = try await wrapperBackend.run(req)
        #expect(wrapperResponse.text == #"{"meetingTitle":"Sync"}"#)
    }

    @Test("ClaudeCLIBackend.isAuthenticated parses auth status JSON safely")
    func claudeAuthStatusParsing() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-status-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let loggedInScript = directory.appendingPathComponent("claude-in")
        try """
        #!/bin/sh
        echo '{"loggedIn":true,"authMethod":"oauth"}'
        """.write(to: loggedInScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: loggedInScript.path)

        let loggedOutScript = directory.appendingPathComponent("claude-out")
        try """
        #!/bin/sh
        echo '{"loggedIn":false,"authMethod":"none"}'
        """.write(to: loggedOutScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: loggedOutScript.path)

        let invalidScript = directory.appendingPathComponent("claude-invalid")
        try """
        #!/bin/sh
        echo 'unknown subcommand'
        exit 1
        """.write(to: invalidScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: invalidScript.path)

        #expect(await ClaudeCLIBackend.isAuthenticated(executable: loggedInScript.path) == true)
        #expect(await ClaudeCLIBackend.isAuthenticated(executable: loggedOutScript.path) == false)
        #expect(await ClaudeCLIBackend.isAuthenticated(executable: invalidScript.path) == nil)
        #expect(await ClaudeCLIBackend.isAuthenticated(executable: directory.appendingPathComponent("missing").path) == nil)
    }

    @Test("ClaudePersistentSession surfaces is_error auth failure, tears down stale process, and recovers on next turn")
    func claudePersistentSessionAuthFailureAndRecovery() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-persistent-auth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let markerFile = directory.appendingPathComponent("authenticated")
        let script = directory.appendingPathComponent("claude-persistent-mock")
        // First run (no marker): emit is_error auth failure inside `errors` (omitting `result`); second run: valid response.
        try """
        #!/bin/sh
        while IFS= read -r line; do
          if [ -f "\(markerFile.path)" ]; then
            echo '{"type":"result","subtype":"success","is_error":false,"result":"{\\"should_speak\\":false}"}'
          else
            echo '{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["Failed to authenticate: OAuth session expired and could not be refreshed"]}'
          fi
        done
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let session = ClaudePersistentSession(
            cliPathOverride: script.path,
            systemPrompt: "Test",
            workingDirectory: directory.path
        )

        // 1. prewarm() returns authenticationRequired and tears down the unauthenticated subprocess.
        let prewarmError = await session.prewarm()
        guard let authError = prewarmError as? AgentBackendError,
              case .authenticationRequired(let provider, _) = authError else {
            Issue.record("Expected authenticationRequired from prewarm, got \(String(describing: prewarmError))")
            return
        }
        #expect(provider == "Claude")
        #expect(await session.needsFreshContext() == true)

        // 2. Simulate the user running `claude auth login` -> next turn spawns fresh process and succeeds.
        try "ok".write(to: markerFile, atomically: true, encoding: .utf8)
        let recovered = try await session.sendTurn("Hello", label: "coach")
        #expect(recovered == #"{"should_speak":false}"#)
        await session.stop()
    }

    @Test("Claude speed and thinking choices apply to both launch formats", arguments: [false, true])
    func claudeSettingsLaunchSpec(persistent: Bool) {
        func spec(model: String, speed: ClaudeSpeed, thinking: ClaudeThinkingLevel) -> ClaudeCLILaunchSpec {
            ClaudeCLIBackend.buildLaunchSpec(
                persistent: persistent,
                model: model,
                effort: "low",
                systemPrompt: "",
                allowTools: false,
                readOnly: true,
                allowWebSearch: false,
                disableThinking: true,
                speed: speed,
                thinkingLevel: thinking
            )
        }

        let fast = spec(model: "claude-opus-5-5", speed: .fast, thinking: .xhigh)
        #expect(fast.arguments.contains(#"{"alwaysThinkingEnabled":true,"fastMode":true}"#))
        #expect(fast.arguments.contains("xhigh"))
        #expect(fast.environmentOverrides["CLAUDE_CODE_EFFORT_LEVEL"] == "xhigh")
        #expect(fast.environmentOverrides["MAX_THINKING_TOKENS"] == nil)

        let standard = spec(model: "opus", speed: .standard, thinking: .cliDefault)
        #expect(standard.arguments.contains(#"{"fastMode":false}"#))
        #expect(!standard.arguments.contains("--effort"))
        #expect(standard.environmentOverrides["MAX_THINKING_TOKENS"] == nil)

        let haiku = spec(model: "claude-haiku-4-5", speed: .fast, thinking: .xhigh)
        #expect(haiku.arguments.contains(#"{"alwaysThinkingEnabled":false,"fastMode":false}"#))
        #expect(haiku.arguments.contains("low"))
        #expect(haiku.environmentOverrides["MAX_THINKING_TOKENS"] == "0")
    }

    @Test("ClaudeCLIBackend.supportsEffort rejects haiku aliases and claude-haiku-4-5, and buildLaunchSpec omits effort/thinking for haiku")
    func claudeHaikuAliasEffortGuard() {
        for unsupported in ["haiku", "HAIKU", " haiku ", "claude-haiku-4-5", "claude-haiku-4-5-20251001"] {
            #expect(!ClaudeCLIBackend.supportsEffort(model: unsupported), "Expected supportsEffort == false for \(unsupported)")
        }
        for supported in ["sonnet", "opus", "default", ""] as [String?] + [nil] {
            #expect(ClaudeCLIBackend.supportsEffort(model: supported), "Expected supportsEffort == true for \(String(describing: supported))")
        }

        for thinking in [ClaudeThinkingLevel.max, .xhigh] {
            for persistent in [false, true] {
                let spec = ClaudeCLIBackend.buildLaunchSpec(
                    persistent: persistent,
                    model: "haiku",
                    effort: nil,
                    systemPrompt: "",
                    allowTools: true,
                    readOnly: true,
                    allowWebSearch: false,
                    disableThinking: false,
                    speed: .fast,
                    thinkingLevel: thinking
                )
                #expect(!spec.arguments.contains("--effort"))
                #expect(spec.environmentOverrides["CLAUDE_CODE_EFFORT_LEVEL"] == nil)
                #expect(!spec.arguments.contains { $0.contains(#""alwaysThinkingEnabled":true"#) })
                #expect(spec.arguments.contains(#"{"fastMode":false}"#))

                // Even when disableThinking is true (e.g. coach config), haiku must not enable thinking or export effort env.
                let coachSpec = ClaudeCLIBackend.buildLaunchSpec(
                    persistent: persistent,
                    model: " haiku ",
                    effort: nil,
                    systemPrompt: "",
                    allowTools: false,
                    readOnly: true,
                    allowWebSearch: false,
                    disableThinking: true,
                    speed: .cliDefault,
                    thinkingLevel: thinking
                )
                #expect(!coachSpec.arguments.contains("--effort"))
                #expect(coachSpec.environmentOverrides["CLAUDE_CODE_EFFORT_LEVEL"] == nil)
                #expect(!coachSpec.arguments.contains { $0.contains(#""alwaysThinkingEnabled":true"#) })
                #expect(coachSpec.arguments.contains(#"{"alwaysThinkingEnabled":false}"#))
                #expect(coachSpec.environmentOverrides["MAX_THINKING_TOKENS"] == "0")
            }
        }
    }

    @Test("ClaudeCLIBackend.buildLaunchSpec configures fast no-tools coach/preemptor, MCP-preserving worker, strict no-MCP worker, and post-call sync")
    func claudeCLILaunchSpecs() {
        func flagValue(_ flag: String, in args: [String]) -> String? {
            guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
            return args[idx + 1]
        }

        // (a) No-tools fast persistent coach / one-shot preemptor
        let coachSpec = ClaudeCLIBackend.buildLaunchSpec(
            persistent: true,
            model: "claude-haiku-4-5",
            effort: "low",
            systemPrompt: "Fast coach system",
            allowTools: false,
            readOnly: true,
            allowWebSearch: false,
            maxTurns: 1,
            disableThinking: true,
            includeMCPServers: false,
            includeCloudMCPServers: false,
            includeUserSkills: false
        )
        #expect(coachSpec.environmentOverrides["MAX_THINKING_TOKENS"] == "0")
        #expect(flagValue("--settings", in: coachSpec.arguments) == #"{"alwaysThinkingEnabled":false}"#)
        #expect(flagValue("--system-prompt", in: coachSpec.arguments) == "Fast coach system")
        #expect(!coachSpec.arguments.contains("--append-system-prompt"))
        #expect(coachSpec.arguments.contains("--disable-slash-commands"))
        #expect(flagValue("--setting-sources", in: coachSpec.arguments) == "")
        #expect(flagValue("--max-turns", in: coachSpec.arguments) == "1")
        #expect(flagValue("--tools", in: coachSpec.arguments) == "")
        #expect(coachSpec.arguments.contains("--strict-mcp-config"))
        #expect(flagValue("--input-format", in: coachSpec.arguments) == "stream-json")
        #expect(!coachSpec.arguments.contains("--"))

        let preemptorSpec = ClaudeCLIBackend.buildLaunchSpec(
            persistent: false,
            model: "claude-haiku-4-5",
            effort: "low",
            systemPrompt: "Preemptor system",
            prompt: "Predict next questions",
            allowTools: false,
            readOnly: true,
            allowWebSearch: false,
            maxTurns: 1,
            disableThinking: true,
            includeMCPServers: false,
            includeCloudMCPServers: false,
            includeUserSkills: false
        )
        #expect(preemptorSpec.environmentOverrides["MAX_THINKING_TOKENS"] == "0")
        #expect(flagValue("--max-turns", in: preemptorSpec.arguments) == "1")
        #expect(preemptorSpec.arguments.suffix(2) == ["--", "Predict next questions"])

        // (b) MCP-preserving research worker (local MCPs kept, cloud MCPs disabled, ReportFindings blocked, NO --tools)
        let mcpWorkerSpec = ClaudeCLIBackend.buildLaunchSpec(
            persistent: false,
            model: "sonnet",
            effort: "low",
            systemPrompt: "Research system",
            prompt: "Look up Northwind pricing",
            allowTools: true,
            readOnly: true,
            allowWebSearch: true,
            maxTurns: 6,
            disableThinking: true,
            includeMCPServers: true,
            includeCloudMCPServers: false,
            includeUserSkills: true
        )
        #expect(mcpWorkerSpec.environmentOverrides["ENABLE_CLAUDEAI_MCP_SERVERS"] == "false")
        #expect(mcpWorkerSpec.environmentOverrides["MAX_THINKING_TOKENS"] == "0")
        #expect(!mcpWorkerSpec.arguments.contains("--tools"))
        #expect(!mcpWorkerSpec.arguments.contains("--strict-mcp-config"))
        #expect(flagValue("--max-turns", in: mcpWorkerSpec.arguments) == "6")
        #expect(flagValue("--append-system-prompt", in: mcpWorkerSpec.arguments) == "Research system")
        let disallowed = flagValue("--disallowedTools", in: mcpWorkerSpec.arguments) ?? ""
        #expect(disallowed.contains("ReportFindings"))
        #expect(disallowed.contains("Edit"))
        #expect(disallowed.contains("Write"))
        let allowed = flagValue("--allowedTools", in: mcpWorkerSpec.arguments) ?? ""
        #expect(allowed.contains("mcp__*"))
        #expect(allowed.contains("Skill"))
        #expect(allowed.contains("WebSearch"))

        // (c) Strict no-MCP research worker
        let strictNoMCPSpec = ClaudeCLIBackend.buildLaunchSpec(
            persistent: false,
            model: "sonnet",
            effort: "low",
            systemPrompt: "Fast local worker",
            prompt: "Search repo",
            allowTools: true,
            readOnly: true,
            allowWebSearch: true,
            maxTurns: 6,
            disableThinking: true,
            includeMCPServers: false,
            includeCloudMCPServers: false,
            includeUserSkills: false
        )
        #expect(strictNoMCPSpec.arguments.contains("--strict-mcp-config"))
        #expect(strictNoMCPSpec.arguments.contains("--disable-slash-commands"))
        #expect(strictNoMCPSpec.environmentOverrides["ENABLE_CLAUDEAI_MCP_SERVERS"] == nil)
        let strictTools = flagValue("--tools", in: strictNoMCPSpec.arguments) ?? ""
        #expect(strictTools == "Bash,Read,Grep,Glob,WebSearch,WebFetch")
        #expect(!strictTools.contains("ReportFindings"))

        // (d) Post-call sync preserves full tools, skills, cloud/local MCPs, and thinking
        let postCallSyncSpec = ClaudeCLIBackend.buildLaunchSpec(
            persistent: false,
            model: "sonnet",
            effort: "medium",
            systemPrompt: "Sync system",
            prompt: "Sync notes",
            allowTools: true,
            readOnly: false,
            allowWebSearch: false,
            disableThinking: false,
            includeMCPServers: true,
            includeCloudMCPServers: true,
            includeUserSkills: true
        )
        #expect(postCallSyncSpec.environmentOverrides.isEmpty)
        #expect(!postCallSyncSpec.arguments.contains("--settings"))
        let syncAllowed = flagValue("--allowedTools", in: postCallSyncSpec.arguments) ?? ""
        #expect(syncAllowed.contains("Edit"))
        #expect(syncAllowed.contains("Write"))
        #expect(syncAllowed.contains("Skill"))
        let syncDisallowed = flagValue("--disallowedTools", in: postCallSyncSpec.arguments) ?? ""
        #expect(syncDisallowed.contains("WebSearch"))
    }

    @Test("ManagedProcessRegistry tracks active count, unregisters cleanly, and terminates running child processes")
    func managedProcessRegistryLifecycle() throws {
        let registry = ManagedProcessRegistry()
        #expect(registry.activeCount == 0)

        // Register & unregister an unlaunched Process
        let idleProc = Process()
        registry.register(idleProc)
        #expect(registry.activeCount == 1)
        // Re-registering the same process is idempotent
        registry.register(idleProc)
        #expect(registry.activeCount == 1)
        registry.unregister(idleProc)
        #expect(registry.activeCount == 0)

        // Launch a real child process and confirm terminateAll() terminates it and clears the registry
        let liveProc = Process()
        liveProc.executableURL = URL(fileURLWithPath: "/bin/sleep")
        liveProc.arguments = ["30"]
        liveProc.standardOutput = Pipe()
        liveProc.standardError = Pipe()
        registry.register(liveProc)
        try liveProc.run()
        defer {
            if liveProc.isRunning {
                liveProc.terminate()
                liveProc.waitUntilExit()
            }
        }

        #expect(liveProc.isRunning)
        #expect(registry.activeCount == 1)

        registry.terminateAll()
        #expect(registry.activeCount == 0)

        liveProc.waitUntilExit()
        #expect(!liveProc.isRunning)
    }

    @Test("CueLogger rotates log files when exceeding maxLogFileBytes and caps archived count")
    func cueLoggerLogRotation() throws {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cue-logger-rotation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logger = CueLogger(
            logsDirectoryURL: tempDir,
            maxLogFileBytes: 120,
            maxArchivedLogs: 2,
            maxSessionFiles: 5
        )

        let payload = String(repeating: "x", count: 90)
        for idx in 1...8 {
            logger.info("test", "entry-\(idx) \(payload)")
        }
        logger.flush()

        let fm = FileManager.default
        let activeLog = tempDir.appendingPathComponent("cue.log")
        let archive1 = tempDir.appendingPathComponent("cue.log.1")
        let archive2 = tempDir.appendingPathComponent("cue.log.2")
        let archive3 = tempDir.appendingPathComponent("cue.log.3")

        #expect(fm.fileExists(atPath: activeLog.path))
        #expect(fm.fileExists(atPath: archive1.path))
        #expect(fm.fileExists(atPath: archive2.path))
        #expect(!fm.fileExists(atPath: archive3.path))

        let activeText = try String(contentsOf: activeLog, encoding: .utf8)
        #expect(activeText.contains("entry-8"))
    }

    @Test("CueLogger prunes oldest session traces while preserving the active session")
    func cueLoggerSessionPruning() throws {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cue-logger-sessions-\(UUID().uuidString)", isDirectory: true)
        let sessionsDir = tempDir.appendingPathComponent("sessions", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fm = FileManager.default
        try fm.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

        // Seed 5 older session files with distinct modification timestamps
        let baseDate = Date().addingTimeInterval(-3600)
        for index in 1...5 {
            let fileURL = sessionsDir.appendingPathComponent("2026-01-0\(index)_00-00-00_seed000\(index).jsonl")
            try Data("{\"stage\":\"seed\",\"n\":\(index)}\n".utf8).write(to: fileURL)
            try fm.setAttributes(
                [.modificationDate: baseDate.addingTimeInterval(Double(index) * 60)],
                ofItemAtPath: fileURL.path
            )
        }

        let logger = CueLogger(
            logsDirectoryURL: tempDir,
            maxLogFileBytes: 1024 * 1024,
            maxArchivedLogs: 2,
            maxSessionFiles: 3
        )
        logger.startSessionTrace(label: "Northwind Planning", backend: "claude")
        logger.recordMetric(stage: "tier1.coach", durationMs: 145)
        logger.flush()

        let remaining = try fm.contentsOfDirectory(atPath: sessionsDir.path)
            .filter { $0.hasSuffix(".jsonl") }
        #expect(remaining.count == 3)
        // Oldest 3 seeded sessions should have been pruned; newest 2 seeds + active session remain
        #expect(!remaining.contains("2026-01-01_00-00-00_seed0001.jsonl"))
        #expect(!remaining.contains("2026-01-02_00-00-00_seed0002.jsonl"))
        #expect(!remaining.contains("2026-01-03_00-00-00_seed0003.jsonl"))
        #expect(remaining.contains("2026-01-04_00-00-00_seed0004.jsonl"))
        #expect(remaining.contains("2026-01-05_00-00-00_seed0005.jsonl"))

        logger.endSessionTrace()
        logger.flush()

        let latestContent = try String(contentsOfFile: logger.latestSessionTracePath, encoding: .utf8)
        #expect(latestContent.contains("Northwind Planning"))
        #expect(latestContent.contains("session.summary"))
    }

    @Test("CueLogger LLM prompt trace is opt-in, deduplicates system prompts, sets 0600 permissions, bounds tool output, and prunes independently")
    func cueLoggerLLMTraceCaptureAndPruning() throws {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cue-logger-llm-\(UUID().uuidString)", isDirectory: true)
        let sessionsDir = tempDir.appendingPathComponent("sessions", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fm = FileManager.default
        try fm.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

        // Seed 3 older LLM traces + 1 regular session trace
        let baseDate = Date().addingTimeInterval(-3600)
        for index in 1...3 {
            let llmSeed = sessionsDir.appendingPathComponent("2026-01-0\(index)_00-00-00_seed000\(index)-llm.jsonl")
            try Data("{\"stage\":\"seed\"}\n".utf8).write(to: llmSeed)
            try fm.setAttributes(
                [.modificationDate: baseDate.addingTimeInterval(Double(index) * 60)],
                ofItemAtPath: llmSeed.path
            )
        }
        let regularSeed = sessionsDir.appendingPathComponent("2026-01-01_00-00-00_reg0001.jsonl")
        try Data("{\"stage\":\"seed\"}\n".utf8).write(to: regularSeed)

        let logger = CueLogger(
            logsDirectoryURL: tempDir,
            maxLogFileBytes: 1024 * 1024,
            maxArchivedLogs: 2,
            maxSessionFiles: 5,
            maxLLMTraceFiles: 2
        )

        // 1. Disabled by default: recording an exchange writes nothing
        #expect(logger.isLLMTraceEnabled == false)
        logger.startSessionTrace(label: "Northwind Q4", backend: "claude")
        logger.recordLLMExchange(
            role: "researchWorker",
            backend: "claude",
            model: "sonnet",
            systemPrompt: "SYS_PROMPT_A",
            prompt: "Should not be written",
            response: "{\"found\":false}",
            durationMs: 120
        )
        logger.flush()
        #expect(!fm.fileExists(atPath: logger.latestLLMTracePath))

        // 2. Enable tracing: system prompt is deduplicated across exchanges, tool output is bounded, permissions are 0600
        logger.setLLMTraceEnabled(true)
        let sharedSystem = "You are a generic call research assistant for Northwind Labs."
        let giantOutput = String(repeating: "x", count: CueLogger.defaultMaxToolOutputChars + 250)
        logger.recordLLMExchange(
            role: "researchWorker",
            backend: "claude",
            model: "sonnet",
            systemPrompt: sharedSystem,
            prompt: "QUERY: Northwind Q4 ARR",
            response: "{\"found\":true,\"title\":\"$4.2M ARR\"}",
            durationMs: 420,
            toolCalls: [
                LLMToolTraceEntry(
                    tool: "Bash",
                    input: "cat metrics.json",
                    output: giantOutput,
                    durationMs: 35,
                    isError: false
                )
            ],
            metadata: ["turns": "2"]
        )
        logger.recordLLMExchange(
            role: "researchWorker",
            backend: "claude",
            model: "sonnet",
            systemPrompt: sharedSystem,
            prompt: "QUERY: Northwind renewal date",
            response: "{\"found\":false}",
            durationMs: 190
        )
        logger.endSessionTrace()

        // 3. Post-call sync after endSessionTrace still appends to the same session's LLM trace
        logger.recordLLMExchange(
            role: "postCallSync",
            backend: "claude",
            model: "sonnet",
            systemPrompt: "Post-call sync system",
            prompt: "Sync Northwind Q4 report",
            response: "Synced cleanly.",
            durationMs: 310
        )
        logger.flush()

        #expect(fm.fileExists(atPath: logger.latestLLMTracePath))
        let attrs = try fm.attributesOfItem(atPath: logger.latestLLMTracePath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        let rawLines = try String(contentsOfFile: logger.latestLLMTracePath, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        let events = rawLines.compactMap { line -> [String: Any]? in
            guard let data = line.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }

        let sysPromptEvents = events.filter { ($0["stage"] as? String) == "llm.system_prompt" }
        let exchangeEvents = events.filter { ($0["stage"] as? String) == "llm.exchange" }
        // Two distinct system prompts (sharedSystem logged once, post-call sync once)
        #expect(sysPromptEvents.count == 2)
        #expect(exchangeEvents.count == 3)

        let expectedHash = CueLogger.sha256Prefix(sharedSystem)
        #expect(exchangeEvents[0]["system_prompt_hash"] as? String == expectedHash)
        #expect(exchangeEvents[1]["system_prompt_hash"] as? String == expectedHash)
        #expect(exchangeEvents[0]["prompt"] as? String == "QUERY: Northwind Q4 ARR")
        #expect(exchangeEvents[2]["role"] as? String == "postCallSync")

        let loggedTools = exchangeEvents[0]["tool_calls"] as? [[String: Any]]
        #expect(loggedTools?.count == 1)
        let loggedOutput = loggedTools?.first?["output"] as? String ?? ""
        #expect(loggedOutput.contains("[truncated 250 chars]"))

        // 4. LLM traces pruned to maxLLMTraceFiles (2) without evicting regular session traces
        let remainingLLM = try fm.contentsOfDirectory(atPath: sessionsDir.path)
            .filter { $0.hasSuffix("-llm.jsonl") }
        let remainingRegular = try fm.contentsOfDirectory(atPath: sessionsDir.path)
            .filter { $0.hasSuffix(".jsonl") && !$0.hasSuffix("-llm.jsonl") }
        #expect(remainingLLM.count == 2)
        #expect(!remainingLLM.contains("2026-01-01_00-00-00_seed0001-llm.jsonl"))
        #expect(!remainingLLM.contains("2026-01-02_00-00-00_seed0002-llm.jsonl"))
        #expect(remainingRegular.contains("2026-01-01_00-00-00_reg0001.jsonl"))
    }
}
