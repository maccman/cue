import AppKit
import CueCore
import SwiftUI

struct SettingsView: View {
    @Bindable var settingsStore: SettingsStore
    let releaseUpdater: ReleaseUpdater
    var orchestrator: CallOrchestrator? = nil
    let onStealthChanged: (Bool) -> Void
    var onAutoDetectCallsChanged: (Bool) -> Void = { _ in }
    var onAutoEndCallsChanged: (Bool) -> Void = { _ in }

    @State private var showAdvanced = false
    @State private var isRequestingCalendarAccess = false
    @State private var calendarAccessFeedback: String?
    @State private var memoryStats: MemoryVaultStats?
    @State private var isCompactingMemory = false
    @State private var memoryActionMessage: String?
    @State private var codexSupportsStandardSpeed: Bool?
    @State private var codexModels: [CodexModelOption] = []
    @State private var isLoadingCodexModels = false
    @State private var codexModelDiscoveryFailed = false
    @State private var readiness = SystemReadinessSnapshot(
        microphone: .pending,
        speechRecognition: .pending,
        calendar: .pending,
        claudePath: nil,
        codexPath: nil
    )
    @State private var claudeAuthCheckTask: Task<Void, Never>?

    var body: some View {
        TabView {
            generalTab
                .tabItem { Label("General", systemImage: "gearshape") }

            SpeechModelSettings(selection: binding(\.speechModelID), onModelsChanged: refreshReadiness)
                .tabItem { Label("Transcription", systemImage: "waveform") }

            promptsTab
                .tabItem { Label("Prompts", systemImage: "text.quote") }
        }
        .padding(.top, 10)
        .frame(minWidth: 480, minHeight: 440)
        .onAppear {
            refreshReadiness()
            refreshMemoryStats()
        }
        .onDisappear {
            claudeAuthCheckTask?.cancel()
            claudeAuthCheckTask = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshReadiness()
            refreshMemoryStats()
        }
        .onChange(of: settingsStore.settings.speechModelID) { _, _ in
            refreshReadiness()
        }
        .onChange(of: settingsStore.settings.claudeCLIPath) { _, _ in
            refreshReadiness()
        }
        .onChange(of: settingsStore.settings.codexCLIPath) { _, _ in
            refreshReadiness()
        }
        .task(id: codexSettingsExecutable) {
            codexSupportsStandardSpeed = nil
            codexModels = []
            codexModelDiscoveryFailed = false
            guard let executable = codexSettingsExecutable else {
                isLoadingCodexModels = false
                return
            }
            isLoadingCodexModels = true
            async let supported = CodexCLIBackend.supportsStandardSpeed(executable: executable)
            async let discovery = CodexCLIBackend.discoverModels(executable: executable)
            let (standardSpeed, discoveryResult) = await (supported, discovery)
            guard !Task.isCancelled else { return }
            isLoadingCodexModels = false
            codexSupportsStandardSpeed = standardSpeed
            switch discoveryResult {
            case .loaded(let availableModels):
                codexModels = availableModels
                codexModelDiscoveryFailed = false
            case .failed:
                codexModels = []
                codexModelDiscoveryFailed = true
            }
        }
        .onChange(of: settingsStore.settings.useAppleCalendar) { _, _ in
            calendarAccessFeedback = nil
            refreshReadiness()
        }
        .onChange(of: settingsStore.settings.memoryDirectory) { _, _ in
            memoryActionMessage = nil
            refreshMemoryStats()
        }
        .onChange(of: settingsStore.settings.memoryEnabled) { _, isEnabled in
            if isEnabled {
                refreshMemoryStats()
            }
        }
    }

    // MARK: - General Tab

    private var generalTab: some View {
        Form {
            updatesSection

            assistantSection

            duringCallsSection

            notesAndIdentitySection

            memorySection

            vocabularySection

            Section {
                DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                    folderPickerRow(
                        title: "Working Directory",
                        path: settingsStore.settings.workingDirectory,
                        panelTitle: "Choose Agent Working Directory",
                        createBeforeReveal: false
                    ) { selected in
                        var updated = settingsStore.settings
                        updated.workingDirectory = selected
                        settingsStore.settings = updated
                    }

                    Toggle(isOn: binding(\.useOnDeviceExtractor)) {
                        toggleLabel(
                            title: "On-device question & topic extractor (Apple Foundation Models)",
                            subtitle: "Optional offline Tier-0 pre-filter (off by default — warm Claude Haiku routes faster and more accurately)."
                        )
                    }

                    Toggle(isOn: binding(\.logLLMPrompts)) {
                        toggleLabel(
                            title: "Log full LLM prompts & responses",
                            subtitle: "Saves prompts, contexts, tool outputs, and raw replies to ~/Library/Logs/Cue/sessions/ for debugging (0600, last 15 sessions)."
                        )
                    }

                    Stepper(
                        "Min cooldown: \(Int(settingsStore.settings.coachIntervalSeconds))s",
                        value: binding(\.coachIntervalSeconds),
                        in: 2...15,
                        step: 1
                    )
                    Stepper(
                        "Preemptor interval: \(Int(settingsStore.settings.preemptIntervalSeconds))s",
                        value: binding(\.preemptIntervalSeconds),
                        in: 20...120,
                        step: 5
                    )
                    Stepper(
                        "Max parallel workers: \(settingsStore.settings.maxConcurrentWorkers)",
                        value: binding(\.maxConcurrentWorkers),
                        in: 1...5
                    )
                    Stepper(
                        "Compact memory every \(settingsStore.settings.memoryCompactionIntervalCalls) calls",
                        value: binding(\.memoryCompactionIntervalCalls),
                        in: 3...50,
                        step: 1
                    )

                    TextField("Custom claude path", text: binding(\.claudeCLIPath), prompt: Text("Auto-detect from PATH"))
                    TextField("Custom codex path", text: binding(\.codexCLIPath), prompt: Text("Auto-detect from PATH"))

                    HStack {
                        Spacer()
                        Button("Reset Advanced Defaults") {
                            settingsStore.resetAdvancedToDefaults()
                        }
                        .controlSize(.small)
                    }
                    .padding(.top, 4)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var assistantSection: some View {
        Section("Assistant") {
            Picker("Backend", selection: binding(\.backendChoice)) {
                ForEach(AgentBackendChoice.allCases) { choice in
                    Text(backendLabel(for: choice)).tag(choice)
                }
            }
            .pickerStyle(.segmented)

            if settingsStore.settings.backendChoice != .codexOnly {
                claudeSettingsRows
            }

            if settingsStore.settings.backendChoice != .claudeOnly {
                codexSettingsRows
            }

            LabeledContent("System Readiness") {
                VStack(alignment: .trailing, spacing: 6) {
                    HStack(spacing: 5) {
                        readinessPill(
                            title: "Mic",
                            status: readiness.microphone,
                            helpText: permissionHelpText(name: "Microphone", status: readiness.microphone)
                        )
                        speechReadinessPill
                        readinessPill(
                            title: "Calendar",
                            status: readiness.calendar,
                            helpText: calendarHelpText(status: readiness.calendar)
                        )
                        claudeReadinessPill
                        readinessPill(
                            title: "Codex",
                            status: cliStatus(path: readiness.codexPath, required: settingsStore.settings.backendChoice == .codexOnly),
                            helpText: readiness.codexPath ?? "Codex CLI not found on PATH"
                        )
                    }

                    if readiness.hasDeniedPermission {
                        Button("Open Privacy Settings") {
                            SystemReadinessSnapshot.openPrivacySettings(for: readiness)
                        }
                        .buttonStyle(.link)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private struct ClaudeModelChoice: Identifiable {
        let id: String
        let name: String
    }

    private static let claudeModelChoices: [ClaudeModelChoice] = [
        .init(id: "default", name: "Claude Default"),
        .init(id: "haiku", name: "Haiku"),
        .init(id: "claude-haiku-4-5", name: "Haiku 4.5"),
        .init(id: "sonnet", name: "Sonnet"),
        .init(id: "opus", name: "Opus"),
        .init(id: "claude-opus-5-5", name: "Opus 5.5"),
        .init(id: "claude-opus-5", name: "Opus 5"),
        .init(id: "fable", name: "Fable"),
        .init(id: "claude-fable-5-2", name: "Fable 5.2")
    ]

    private var claudeReadinessPill: some View {
        let required = settingsStore.settings.backendChoice != .codexOnly
        let status: ReadinessStatus
        let helpText: String
        if let claudePath = readiness.claudePath {
            if readiness.claudeAuthenticated == false {
                status = required ? .needsAttention : .pending
                helpText = "Claude CLI is signed out — run '\(readiness.claudeLoginCommand)' in Terminal"
            } else {
                status = .ready
                helpText = claudePath
            }
        } else {
            status = cliStatus(path: nil, required: required)
            helpText = "Claude CLI not found on PATH"
        }
        return readinessPill(title: "Claude", status: status, helpText: helpText)
    }

    @ViewBuilder
    private var speechReadinessPill: some View {
        if settingsStore.settings.speechModelID == SpeechModel.appleID {
            readinessPill(
                title: "Speech",
                status: readiness.speechRecognition,
                helpText: permissionHelpText(name: "Speech Recognition", status: readiness.speechRecognition)
            )
        } else {
            readinessPill(
                title: "Speech",
                status: readiness.isSpeechModelMissing ? .needsAttention : .ready,
                helpText: localSpeechHelpText
            )
        }
    }

    private var localSpeechHelpText: String {
        if let missingModel = readiness.missingSpeechModelName {
            return "\(missingModel) transcription model isn't downloaded — open the Transcription tab to download it"
        }
        let modelName = SpeechModel.catalog.first { $0.id == settingsStore.settings.speechModelID }?.name ?? "Local"
        return "\(modelName) transcription model is downloaded and ready"
    }

    private func claudeModelPicker(
        _ label: String,
        selection: Binding<String>,
        emptyLabel: String,
        includeEmptyOption: Bool = false
    ) -> some View {
        let selected = selection.wrappedValue
        let hasPresetChoice = Self.claudeModelChoices.contains(where: { $0.id == selected })
        return Picker(label, selection: selection) {
            if includeEmptyOption {
                Text(emptyLabel).tag("")
            }
            ForEach(Self.claudeModelChoices) { model in
                Text(model.name).tag(model.id)
            }
            if !hasPresetChoice && (!includeEmptyOption || !selected.isEmpty) {
                Text(selected.isEmpty ? emptyLabel : selected).tag(selected)
            }
        }
        .pickerStyle(.menu)
    }

    @ViewBuilder
    private var claudeSettingsRows: some View {
        claudeModelPicker("Claude Fast Model", selection: binding(\.claudeFastModel), emptyLabel: "Haiku 4.5")
            .help("Used for live coaching, pre-call briefs and likely questions.")
        claudeModelPicker(
            "Claude Deep Model",
            selection: binding(\.claudeDeepModel),
            emptyLabel: "CLI Default",
            includeEmptyOption: true
        )
        .help("Used for deeper tasks that run through Claude Code.")

        let canUseFastMode = [settingsStore.settings.claudeFastModel, settingsStore.settings.claudeDeepModel]
            .contains { ClaudeSpeed.supportsFastMode(model: $0) }
        Picker("Claude Speed", selection: binding(\.claudeSpeed)) {
            Text("CLI Default").tag(ClaudeSpeed.cliDefault)
            Text("Standard").tag(ClaudeSpeed.standard)
            if canUseFastMode {
                Text("Fast").tag(ClaudeSpeed.fast)
            } else if settingsStore.settings.claudeSpeed == .fast {
                Text("Fast (unavailable)").tag(ClaudeSpeed.fast)
            }
        }
        .pickerStyle(.menu)
        .help("Fast uses usage credits on supported models. Fable 5.2 also requires enabling /fast in Claude Code.")

        Picker("Claude Thinking Level", selection: binding(\.claudeThinkingLevel)) {
            ForEach(ClaudeThinkingLevel.allCases, id: \.self) { level in
                Text(level.displayName).tag(level)
            }
        }
        .pickerStyle(.menu)
        .help("Cue Default uses Cue’s settings for each task. Claude Code applies the levels your model supports.")
    }

    private var codexSettingsExecutable: String? {
        settingsStore.settings.backendChoice == .claudeOnly ? nil : readiness.codexPath
    }

    private var selectedCodexModel: String {
        settingsStore.settings.codexModel.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var selectedCodexModelOption: CodexModelOption? {
        codexModels.first { $0.slug == selectedCodexModel }
    }

    private var codexModelSelection: Binding<String> {
        Binding(
            get: { selectedCodexModel },
            set: { model in
                let normalized = model.trimmingCharacters(in: .whitespacesAndNewlines)
                var updated = settingsStore.settings
                updated.codexModel = normalized
                let option = codexModels.first { $0.slug == normalized }
                if updated.codexSpeed == .ultrafast,
                   option?.supportsUltrafast != true {
                    updated.codexSpeed = codexSupportsStandardSpeed == true ? .standard : .cliDefault
                }
                if updated.codexThinkingLevel != .cliDefault,
                   option?.thinkingLevels.contains(updated.codexThinkingLevel) != true {
                    updated.codexThinkingLevel = .cliDefault
                }
                settingsStore.settings = updated
            }
        )
    }

    @ViewBuilder
    private var codexModelRow: some View {
        if codexModelDiscoveryFailed || (!isLoadingCodexModels && codexModels.isEmpty) {
            TextField(
                "Codex Model",
                text: binding(\.codexModel),
                prompt: Text("CLI Default (e.g. gpt-5.4)")
            )
            .help("Enter a Codex model slug manually or leave blank for CLI Default.")

            Text(codexModelFallbackMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            Picker("Codex Model", selection: codexModelSelection) {
                Text("CLI Default").tag("")
                ForEach(codexModels) { model in
                    Text(model.displayName).tag(model.slug)
                }
                if !selectedCodexModel.isEmpty && selectedCodexModelOption == nil {
                    Text(selectedCodexModel).tag(selectedCodexModel)
                }
            }
            .pickerStyle(.menu)
            .help("Model choices come from the Codex CLI.")
        }
    }

    private var codexModelFallbackMessage: String {
        if codexSettingsExecutable == nil {
            return "Codex CLI wasn't found, so available models couldn't be listed. Enter a model slug manually or leave blank for CLI Default."
        }
        if codexModelDiscoveryFailed {
            return "Model discovery from codex debug models failed. Enter a model slug manually or leave blank for CLI Default."
        }
        return "Model discovery from codex debug models returned no models. Enter a model slug manually or leave blank for CLI Default."
    }

    @ViewBuilder
    private var codexSpeedRow: some View {
        Picker("Codex Speed", selection: binding(\.codexSpeed)) {
            Text("CLI Default").tag(CodexSpeed.cliDefault)
            if codexSupportsStandardSpeed == true {
                Text("Standard").tag(CodexSpeed.standard)
            } else if settingsStore.settings.codexSpeed == .standard {
                Text(codexSupportsStandardSpeed == false ? "Standard (requires update)" : "Standard")
                    .tag(CodexSpeed.standard)
            }
            Text("Fast").tag(CodexSpeed.fast)
            if selectedCodexModelOption?.supportsUltrafast == true {
                Text("Ultrafast").tag(CodexSpeed.ultrafast)
            } else if settingsStore.settings.codexSpeed == .ultrafast {
                Text("Ultrafast (unavailable)").tag(CodexSpeed.ultrafast)
            }
        }
        .help("Fast and Ultrafast depend on your model and account and can use more of your Codex allowance.")
        if codexSupportsStandardSpeed == false {
            Text(CodexCLIBackend.standardSpeedUpgradeMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var codexThinkingLevelRow: some View {
        let levels = selectedCodexModelOption?.thinkingLevels ?? []
        let savedLevel = settingsStore.settings.codexThinkingLevel
        Picker("Codex Thinking Level", selection: binding(\.codexThinkingLevel)) {
            Text(CodexThinkingLevel.cliDefault.displayName).tag(CodexThinkingLevel.cliDefault)
            ForEach(levels, id: \.self) { level in
                Text(level.displayName).tag(level)
            }
            if savedLevel != .cliDefault && !levels.contains(savedLevel) {
                Text("\(savedLevel.displayName) (unavailable)").tag(savedLevel)
            }
        }
        .pickerStyle(.menu)
        .help("Choose a Codex model to see the thinking levels it supports.")
    }

    @ViewBuilder
    private var codexSettingsRows: some View {
        codexModelRow
        codexSpeedRow
        codexThinkingLevelRow
    }

    private var duringCallsSection: some View {
        Section("During Calls") {
            Toggle(isOn: autoDetectCallsBinding) {
                toggleLabel(
                    title: "Auto-detect video calls",
                    subtitle: "Prompts when a call app uses your mic & audio; ignores dictation apps."
                )
            }

            Toggle(isOn: autoEndCallsBinding) {
                toggleLabel(
                    title: "Auto-end when call finishes",
                    subtitle: "Stops listening and saves notes automatically after your call app closes or goes quiet."
                )
            }

            Toggle(isOn: stealthBinding) {
                toggleLabel(
                    title: "Stealth mode",
                    subtitle: "Hide HUD from screen shares and screenshots."
                )
            }

            Toggle(isOn: binding(\.allowWebSearch)) {
                toggleLabel(
                    title: "Live web search",
                    subtitle: "Allow read-only web lookups during calls."
                )
            }

            Toggle(isOn: binding(\.useAppleCalendar)) {
                toggleLabel(
                    title: "Apple Calendar",
                    subtitle: "Detect active meetings & attendees natively via macOS Calendar for instant pre-call briefs."
                )
            }

            if settingsStore.settings.useAppleCalendar && readiness.calendar != .ready {
                calendarPermissionRow
            }
        }
    }

    @ViewBuilder
    private var calendarPermissionRow: some View {
        if readiness.calendar == .pending {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "calendar.badge.plus")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Allow macOS Calendar access to match active meetings automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Grant Calendar Access") {
                        guard !isRequestingCalendarAccess else { return }
                        isRequestingCalendarAccess = true
                        calendarAccessFeedback = nil
                        Task {
                            let granted = await CalendarEventProvider.requestAccess()
                            isRequestingCalendarAccess = false
                            refreshReadiness()
                            if !granted && readiness.calendar == .pending {
                                calendarAccessFeedback = "macOS didn't show a Calendar prompt. Enable Cue in System Settings → Privacy & Security → Calendars."
                            }
                        }
                    }
                    .controlSize(.small)
                    .disabled(isRequestingCalendarAccess)
                }

                if let calendarAccessFeedback {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text(calendarAccessFeedback)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Calendar Privacy") {
                            SystemReadinessSnapshot.openCalendarPrivacySettings()
                        }
                        .buttonStyle(.link)
                        .controlSize(.small)
                    }
                }
            }
        } else if readiness.calendar == .needsAttention {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text("Calendar access is denied in macOS Privacy settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Open Calendar Privacy") {
                    SystemReadinessSnapshot.openCalendarPrivacySettings()
                }
                .buttonStyle(.link)
                .controlSize(.small)
            }
        }
    }

    // MARK: - Notes & Identity Section

    private var notesAndIdentitySection: some View {
        Section("Notes & Identity") {
            TextField("Your Name", text: binding(\.userDisplayName), prompt: Text("How Cue refers to you"))

            VStack(alignment: .leading, spacing: 6) {
                Text("About You & Your Company")

                multilineTextEditor(
                    text: binding(\.userContext),
                    placeholder: "e.g. Founder of Acme — B2B analytics platform.",
                    minHeight: 68,
                    maxHeight: 88
                )

                Text("Brief bio & company context. Grounds live cards, anticipated questions, and external vs. internal research from the start of every call.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)

            folderPickerRow(
                title: "Saved Calls",
                path: settingsStore.settings.exportDirectory,
                panelTitle: "Choose Saved Calls Folder",
                createBeforeReveal: true
            ) { selected in
                var updated = settingsStore.settings
                updated.exportDirectory = selected
                settingsStore.settings = updated
            }
        }
    }

    // MARK: - Memory Section

    private var memorySection: some View {
        Section("Memory") {
            Toggle(isOn: binding(\.memoryEnabled)) {
                toggleLabel(
                    title: "Remember across calls",
                    subtitle: "Maintains a local Markdown vault (MEMORY.md, people, orgs, topics, vocabulary) so Cue improves over time."
                )
            }

            if settingsStore.settings.memoryEnabled {
                Toggle(isOn: binding(\.autoUpdateMemory)) {
                    toggleLabel(
                        title: "Auto-update after calls",
                        subtitle: "Extracts durable facts, open commitments, and vocabulary after substantive calls with 1-click Undo."
                    )
                }

                folderPickerRow(
                    title: "Memory Vault",
                    path: settingsStore.settings.memoryDirectory,
                    panelTitle: "Choose Memory Vault Folder",
                    createBeforeReveal: true
                ) { selected in
                    var updated = settingsStore.settings
                    updated.memoryDirectory = selected
                    settingsStore.settings = updated
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "brain.head.profile")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(memoryStatsSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 8) {
                        Button("Open MEMORY.md") {
                            openMemoryMarkdownFile()
                        }
                        .controlSize(.small)

                        Button {
                            runManualCompaction()
                        } label: {
                            if isCompactingMemory || (orchestrator?.isCompactingMemory ?? false) {
                                HStack(spacing: 4) {
                                    ProgressView()
                                        .controlSize(.mini)
                                    Text("Compacting…")
                                }
                            } else {
                                Text("Compact Now")
                            }
                        }
                        .controlSize(.small)
                        .disabled(isCompactButtonDisabled)

                        Spacer(minLength: 4)
                    }

                    if let memoryActionMessage, !memoryActionMessage.isEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Image(systemName: "info.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(memoryActionMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - Vocabulary Section

    private var vocabularySection: some View {
        Section("Vocabulary") {
            VStack(alignment: .leading, spacing: 6) {
                multilineTextEditor(
                    text: binding(\.customVocabulary),
                    placeholder: "Acme Corp, Priya Nair, ARR, SOC 2",
                    minHeight: 68,
                    maxHeight: 84
                )

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Enter terms on separate lines or divide them with commas. Apple Speech uses them during transcription, and Cue shares them with the assistant.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    let termCount = settingsStore.settings.parsedVocabularyTerms().count
                    if termCount > 0 {
                        Text("\(termCount)/\(VocabularyHelper.defaultLimit)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(termCount >= VocabularyHelper.defaultLimit ? .orange : .secondary)
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - Updates Section

    private var updatesSection: some View {
        Section("Updates") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Cue v\(releaseUpdater.currentVersion)")
                                .font(.body.weight(.medium))
                                .monospacedDigit()
                            updateStatusBadge
                        }
                        updateStatusSubtitle
                    }

                    Spacer()

                    Button("Check Now") {
                        Task {
                            await releaseUpdater.checkForUpdates(userInitiated: true)
                        }
                    }
                    .controlSize(.small)
                    .disabled(releaseUpdater.isBusy)
                }

                if case .downloading(let progress) = releaseUpdater.state {
                    HStack(spacing: 8) {
                        ProgressView(value: progress, total: 1.0)
                            .progressViewStyle(.linear)
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 34, alignment: .trailing)
                    }
                }

                if case .available(let release) = releaseUpdater.state {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "arrow.down.circle.fill")
                                .foregroundStyle(Color.accentColor)
                            Text("Version \(release.version.description) is ready to install")
                                .font(.callout.weight(.semibold))
                            Spacer()
                            Button("Release Page") {
                                NSWorkspace.shared.open(release.htmlURL)
                            }
                            .buttonStyle(.link)
                            .controlSize(.small)
                        }

                        let trimmedNotes = release.releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmedNotes.isEmpty {
                            Text(trimmedNotes)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }

                        HStack(spacing: 8) {
                            Button("Install v\(release.version.description) & Relaunch") {
                                Task {
                                    await releaseUpdater.downloadAndInstall(release)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(releaseUpdater.isBusy)

                            Spacer()
                        }
                    }
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.accentColor.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 0.75)
                    )
                }

                if let statusMessage = releaseUpdater.statusMessage {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "info.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.top, 1)
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 2)

            Toggle(isOn: binding(\.autoCheckForUpdates)) {
                toggleLabel(
                    title: "Automatically check for updates",
                    subtitle: "Quietly checks GitHub Releases on launch."
                )
            }
        }
    }

    @ViewBuilder
    private var updateStatusBadge: some View {
        switch releaseUpdater.state {
        case .upToDate:
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .checking, .installing:
            ProgressView()
                .controlSize(.mini)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        case .available:
            Text("Update")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.accentColor.opacity(0.14))
                )
        case .idle, .downloading:
            EmptyView()
        }
    }

    @ViewBuilder
    private var updateStatusSubtitle: some View {
        switch releaseUpdater.state {
        case .idle:
            if let lastCheckedAt = releaseUpdater.lastCheckedAt {
                Text("Last checked \(lastCheckedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Downloads verified releases from GitHub.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .checking:
            Text("Checking GitHub Releases…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .upToDate(let current):
            Text("You're up to date (v\(current)).")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .available(let release):
            Text("Cue v\(release.version.description) is available.")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .downloading:
            Text("Downloading update archive…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .installing:
            Text("Verifying checksum & code signature…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .failed(let message):
            Text(message)
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(2)
        }
    }

    // MARK: - Prompts Tab

    private var promptsTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Live Research & Briefing")
                        .font(.headline)
                    Text("Guides how your CLI agent uses installed skills, MCP tools, notes, and calendar during calls.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                promptEditor(text: binding(\.researchInstructions), minHeight: 150)
            }

            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Post-Call Sync")
                        .font(.headline)
                    Text("Optional prompt run on demand after a call ends to sync the saved Markdown report.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                promptEditor(text: binding(\.postCallSyncPrompt), minHeight: 110)
            }

            HStack {
                Spacer()
                Button("Reset Prompts to Defaults") {
                    settingsStore.resetPromptsToDefaults()
                }
            }
        }
        .padding(18)
    }

    // MARK: - Reusable Components

    private func toggleLabel(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func readinessPill(title: String, status: ReadinessStatus, helpText: String) -> some View {
        let iconName: String
        let tint: Color
        switch status {
        case .ready:
            iconName = "checkmark.circle.fill"
            tint = .green
        case .needsAttention:
            iconName = "exclamationmark.triangle.fill"
            tint = .orange
        case .pending:
            iconName = "circle.dashed"
            tint = .secondary
        }

        return HStack(spacing: 4) {
            Image(systemName: iconName)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(status == .pending ? .secondary : .primary)
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(
            Capsule(style: .continuous)
                .fill(tint.opacity(status == .pending ? 0.10 : 0.14))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(tint.opacity(status == .pending ? 0.20 : 0.30), lineWidth: 0.75)
        )
        .help(helpText)
    }

    private func folderPickerRow(
        title: String,
        path: String,
        panelTitle: String,
        createBeforeReveal: Bool,
        onSelect: @escaping (String) -> Void
    ) -> some View {
        let displayPath = abbreviatedPath(path)
        let expandedPath = (path as NSString).expandingTildeInPath

        return LabeledContent(title) {
            HStack(spacing: 6) {
                Text(displayPath)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(expandedPath)

                Button("Choose…") {
                    if let chosen = chooseDirectory(title: panelTitle, currentPath: path) {
                        onSelect(chosen)
                    }
                }
                .controlSize(.small)

                Button {
                    revealInFinder(path: path, createIfMissing: createBeforeReveal)
                } label: {
                    Image(systemName: "folder")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Reveal in Finder")
            }
        }
    }

    private func multilineTextEditor(
        text: Binding<String>,
        placeholder: String,
        minHeight: CGFloat,
        maxHeight: CGFloat
    ) -> some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: text)
                .font(.system(size: 12.5))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
                .frame(minHeight: minHeight, maxHeight: maxHeight)

            if text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(placeholder)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .allowsHitTesting(false)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
    }

    private func promptEditor(text: Binding<String>, minHeight: CGFloat) -> some View {
        TextEditor(text: text)
            .font(.system(size: 12.5, design: .monospaced))
            .scrollContentBackground(.hidden)
            .padding(6)
            .frame(minHeight: minHeight, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
            )
    }

    // MARK: - Helpers

    private func refreshReadiness() {
        let previous = readiness
        let evaluated = SystemReadinessSnapshot.evaluate(settings: settingsStore.settings)
        let preservedAuth = previous.claudePath == evaluated.claudePath ? previous.claudeAuthenticated : nil
        readiness = evaluated.withClaudeAuthenticated(preservedAuth)
        if readiness.calendar != .pending {
            calendarAccessFeedback = nil
        }

        claudeAuthCheckTask?.cancel()
        guard let claudePath = evaluated.claudePath else {
            claudeAuthCheckTask = nil
            return
        }
        claudeAuthCheckTask = Task {
            let authenticated = await ClaudeCLIBackend.isAuthenticated(executable: claudePath)
            guard !Task.isCancelled else { return }
            if readiness.claudePath == claudePath {
                readiness = readiness.withClaudeAuthenticated(authenticated)
            }
        }
    }

    private var memoryStatsSummary: String {
        guard let stats = memoryStats,
              stats.peopleCount > 0
                || stats.orgsCount > 0
                || stats.topicsCount > 0
                || stats.vocabularyCount > 0
                || stats.totalCallsRecorded > 0 else {
            return "Vault ready — will populate after your first call"
        }

        let people = "\(stats.peopleCount) \(stats.peopleCount == 1 ? "person" : "people")"
        let orgs = "\(stats.orgsCount) \(stats.orgsCount == 1 ? "org" : "orgs")"
        let topics = "\(stats.topicsCount) \(stats.topicsCount == 1 ? "topic" : "topics")"
        let terms = "\(stats.vocabularyCount) learned \(stats.vocabularyCount == 1 ? "term" : "terms")"
        let calls = "\(stats.totalCallsRecorded) \(stats.totalCallsRecorded == 1 ? "call" : "calls")"
        return [people, orgs, topics, terms, calls].joined(separator: " · ")
    }

    private var isCompactButtonDisabled: Bool {
        if isCompactingMemory { return true }
        guard let orchestrator else { return false }
        return orchestrator.state != .idle || orchestrator.isUpdatingMemory || orchestrator.isCompactingMemory
    }

    private func refreshMemoryStats() {
        let directory = settingsStore.settings.memoryDirectory
        let store = MarkdownMemoryStore.shared(for: directory)
        Task {
            let stats = await store.vaultStats()
            if settingsStore.settings.memoryDirectory == directory {
                memoryStats = stats
            }
        }
    }

    private func openMemoryMarkdownFile() {
        let currentSettings = settingsStore.settings
        let store = MarkdownMemoryStore.shared(for: currentSettings.memoryDirectory)
        Task {
            do {
                try await store.ensureVaultInitialized(
                    userDisplayName: currentSettings.userDisplayName,
                    userContext: currentSettings.userContext
                )
                let stats = await store.vaultStats()
                if settingsStore.settings.memoryDirectory == currentSettings.memoryDirectory {
                    memoryStats = stats
                }
                NSWorkspace.shared.open(URL(fileURLWithPath: stats.memoryFilePath))
            } catch {
                if settingsStore.settings.memoryDirectory == currentSettings.memoryDirectory {
                    memoryActionMessage = "Could not open MEMORY.md: \(error.localizedDescription)"
                }
            }
        }
    }

    private func runManualCompaction() {
        guard !isCompactButtonDisabled else { return }
        if let orchestrator, orchestrator.state != .idle {
            memoryActionMessage = "Finish the active call before compacting memory"
            return
        }
        isCompactingMemory = true
        memoryActionMessage = nil
        let directory = settingsStore.settings.memoryDirectory
        let store = MarkdownMemoryStore.shared(for: directory)
        Task {
            defer { isCompactingMemory = false }
            do {
                let result: MemoryCompactionResult?
                if let orchestrator {
                    result = await orchestrator.compactMemoryNow()
                } else {
                    result = try await store.compactDeterministic()
                }
                let stats = await store.vaultStats()
                guard settingsStore.settings.memoryDirectory == directory else { return }
                memoryStats = stats

                guard let result else {
                    if let status = orchestrator?.lastMemoryStatusMessage, !status.isEmpty {
                        memoryActionMessage = status
                    }
                    return
                }
                if result.filesCompacted == 0
                    && result.staleCommitmentsPruned == 0
                    && result.duplicateFactsRemoved == 0 {
                    memoryActionMessage = "Memory is already clean"
                } else {
                    var parts: [String] = []
                    if result.filesCompacted > 0 {
                        parts.append("Compacted \(result.filesCompacted) \(result.filesCompacted == 1 ? "file" : "files")")
                    }
                    if result.staleCommitmentsPruned > 0 {
                        parts.append("pruned \(result.staleCommitmentsPruned) stale \(result.staleCommitmentsPruned == 1 ? "commitment" : "commitments")")
                    }
                    if result.duplicateFactsRemoved > 0 {
                        parts.append("removed \(result.duplicateFactsRemoved) \(result.duplicateFactsRemoved == 1 ? "duplicate" : "duplicates")")
                    }
                    memoryActionMessage = parts.isEmpty ? "Memory is already clean" : parts.joined(separator: ", ")
                }
            } catch {
                if settingsStore.settings.memoryDirectory == directory {
                    memoryActionMessage = "Compaction failed: \(error.localizedDescription)"
                }
            }
        }
    }

    private func cliStatus(path: String?, required: Bool) -> ReadinessStatus {
        if path != nil {
            return .ready
        }
        return required ? .needsAttention : .pending
    }

    private func permissionHelpText(name: String, status: ReadinessStatus) -> String {
        switch status {
        case .ready:
            return "\(name) access granted"
        case .pending:
            return "\(name) will be requested when you start your first call"
        case .needsAttention:
            return "\(name) access denied — enable Cue in System Settings → Privacy & Security"
        }
    }

    private func calendarHelpText(status: ReadinessStatus) -> String {
        guard settingsStore.settings.useAppleCalendar else {
            return "Apple Calendar integration is turned off in Settings"
        }
        switch status {
        case .ready:
            return "Apple Calendar access granted — active meetings and attendees are detected instantly"
        case .pending:
            return "Optional — grant Apple Calendar access for instant meeting detection, attendee vocabulary, and faster pre-call briefs"
        case .needsAttention:
            return "Apple Calendar access denied — enable Cue in System Settings → Privacy & Security → Calendars"
        }
    }

    private var autoDetectCallsBinding: Binding<Bool> {
        Binding(
            get: { settingsStore.settings.autoDetectCalls },
            set: { newValue in
                var updated = settingsStore.settings
                updated.autoDetectCalls = newValue
                settingsStore.settings = updated
                onAutoDetectCallsChanged(newValue)
            }
        )
    }

    private var autoEndCallsBinding: Binding<Bool> {
        Binding(
            get: { settingsStore.settings.autoEndCalls },
            set: { newValue in
                var updated = settingsStore.settings
                updated.autoEndCalls = newValue
                settingsStore.settings = updated
                onAutoEndCallsChanged(newValue)
            }
        )
    }

    private var stealthBinding: Binding<Bool> {
        Binding(
            get: { settingsStore.settings.stealthModeEnabled },
            set: { newValue in
                var updated = settingsStore.settings
                updated.stealthModeEnabled = newValue
                settingsStore.settings = updated
                onStealthChanged(newValue)
            }
        )
    }

    private func backendLabel(for choice: AgentBackendChoice) -> String {
        switch choice {
        case .claudeOnly: return "Claude Code"
        case .codexOnly: return "Codex CLI"
        case .hybridClaudeCodex: return "Hybrid"
        }
    }

    private func abbreviatedPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Not set" }
        return (trimmed as NSString).abbreviatingWithTildeInPath
    }

    private func chooseDirectory(title: String, currentPath: String) -> String? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false

        let expanded = (currentPath as NSString).expandingTildeInPath
        if !expanded.isEmpty, FileManager.default.fileExists(atPath: expanded) {
            panel.directoryURL = URL(fileURLWithPath: expanded, isDirectory: true)
        }

        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    private func revealInFinder(path: String, createIfMissing: Bool) {
        let expanded = (path as NSString).expandingTildeInPath
        guard !expanded.isEmpty else { return }
        if createIfMissing {
            try? FileManager.default.createDirectory(atPath: expanded, withIntermediateDirectories: true)
        }
        if FileManager.default.fileExists(atPath: expanded) {
            NSWorkspace.shared.open(URL(fileURLWithPath: expanded))
        }
    }

    private func binding<T>(_ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(
            get: { settingsStore.settings[keyPath: keyPath] },
            set: { newValue in
                var updated = settingsStore.settings
                updated[keyPath: keyPath] = newValue
                settingsStore.settings = updated
            }
        )
    }
}
