import AppKit
import CueCore
import SwiftUI

/// Slim root container coordinating all HUD sections.
struct HUDView: View {
    @Bindable var orchestrator: CallOrchestrator
    @Bindable var settingsStore: SettingsStore
    @Bindable var detectedCallState: DetectedCallState
    let onToggleStealth: (Bool) -> Void
    let onOpenSettings: () -> Void
    let onStartDetectedCall: (DetectedCall) -> Void
    let onDismissDetectedCall: () -> Void
    let onCloseHUD: () -> Void
    var onStartListening: (() -> Void)? = nil
    var onStopListening: (() -> Void)? = nil

    @State private var manualQuery = ""
    @State private var showTranscript = false
    @State private var isPreemptedExpanded = true
    @State private var expandedTipIDs: Set<UUID> = []
    @State private var readiness = SystemReadinessSnapshot(
        microphone: .pending,
        speechRecognition: .pending,
        claudePath: nil,
        codexPath: nil
    )
    @State private var claudeAuthCheckTask: Task<Void, Never>?
    @FocusState private var isAskFocused: Bool

    private var hasManualQuery: Bool {
        !manualQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var answeredPreemptedQuestions: [PreemptedQuestion] {
        orchestrator.preemptedQuestions.filter {
            !$0.preparedAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private var validatedReferencedLinks: [CardLink] {
        orchestrator.referencedLinks.filter { $0.validatedURL != nil }
    }

    var body: some View {
        VStack(spacing: 0) {
            HUDHeaderView(
                state: orchestrator.state,
                activeCallName: orchestrator.activeCallName,
                micLevel: orchestrator.micLevel,
                remoteLevel: orchestrator.remoteLevel,
                stealthModeEnabled: settingsStore.settings.stealthModeEnabled,
                showTranscript: showTranscript,
                canClearHUD: orchestrator.state == .idle && orchestrator.hasClearableUIContent,
                isPendingAutoEnd: orchestrator.pendingAutoEnd != nil,
                onToggleStealth: {
                    var updated = settingsStore.settings
                    updated.stealthModeEnabled.toggle()
                    settingsStore.settings = updated
                    onToggleStealth(updated.stealthModeEnabled)
                },
                onToggleTranscript: { showTranscript.toggle() },
                onClearHUD: {
                    withAnimation(.snappy(duration: 0.2)) {
                        orchestrator.clearUI()
                        expandedTipIDs.removeAll()
                        showTranscript = false
                    }
                },
                onOpenSettings: onOpenSettings,
                onStartListening: {
                    if let onStartListening {
                        onStartListening()
                    } else if let active = detectedCallState.activeCall {
                        onStartDetectedCall(active)
                    } else {
                        Task {
                            await orchestrator.startSession(callLabel: "Live Call", origin: .manual, enableAudioCapture: true)
                        }
                    }
                },
                onStopListening: {
                    if let onStopListening {
                        onStopListening()
                    } else {
                        Task {
                            if orchestrator.pendingAutoEnd != nil {
                                await orchestrator.confirmAutoEndNow()
                            } else {
                                await orchestrator.stopSessionAndExport()
                            }
                        }
                    }
                },
                onCloseHUD: onCloseHUD
            )

            HUDHairlineDivider()

            if let pending = orchestrator.pendingAutoEnd {
                HUDAutoEndStrip(
                    pending: pending,
                    onKeepListening: {
                        orchestrator.keepListening()
                    },
                    onEndNow: {
                        Task {
                            await orchestrator.confirmAutoEndNow()
                        }
                    }
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
                HUDHairlineDivider()
            }

            if let err = orchestrator.errorMessage {
                HUDWarningStrip(text: err, color: .red) {
                    orchestrator.errorMessage = nil
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            } else if orchestrator.remoteSilentWarning {
                HUDWarningStrip(
                    text: "System audio is silent. Grant Cue 'System Audio Recording' in Privacy & Security.",
                    color: .orange,
                    onDismiss: { orchestrator.remoteSilentWarning = false }
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if !orchestrator.workers.isEmpty || orchestrator.isBriefingLoading {
                HUDActiveWorkersStrip(
                    workers: orchestrator.workers,
                    isBriefingLoading: orchestrator.isBriefingLoading
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
                HUDHairlineDivider()
            }

            if !validatedReferencedLinks.isEmpty {
                HUDReferencedDocsTray(links: validatedReferencedLinks)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                HUDHairlineDivider()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: HUDTheme.sectionSpacing) {
                    if let report = orchestrator.lastReport, orchestrator.state == .idle {
                        HUDPostCallView(
                            report: report,
                            isSyncing: orchestrator.isSyncingPostCall,
                            canResume: orchestrator.canResumeLastSession,
                            memoryEnabled: settingsStore.settings.memoryEnabled,
                            isUpdatingMemory: orchestrator.isUpdatingMemory,
                            memoryStatusMessage: orchestrator.lastMemoryStatusMessage,
                            onSyncRecap: {
                                Task { await orchestrator.runPostCallAgentSync() }
                            },
                            onResume: {
                                Task { await orchestrator.resumeLastSession() }
                            },
                            onUpdateMemory: {
                                Task { await orchestrator.updateMemoryNow() }
                            },
                            onUndoMemory: {
                                Task { await orchestrator.undoLastMemoryUpdate() }
                            },
                            onOpenMemoryFolder: {
                                openMemoryFolder()
                            }
                        )
                        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                    }

                    if !answeredPreemptedQuestions.isEmpty {
                        HUDPreemptedQuestionsView(
                            questions: answeredPreemptedQuestions,
                            isPreempting: orchestrator.isPreempting,
                            isExpanded: $isPreemptedExpanded
                        )
                        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                    }

                    if orchestrator.visibleTips.isEmpty {
                        HUDIdleView(
                            state: orchestrator.state,
                            detectedCall: detectedCallState.activeCall,
                            readiness: readiness,
                            backendChoice: settingsStore.settings.backendChoice,
                            onStartDetectedCall: onStartDetectedCall,
                            onDismissDetectedCall: onDismissDetectedCall,
                            onOpenSettings: onOpenSettings
                        )
                        .transition(.opacity)
                    } else {
                        VStack(alignment: .leading, spacing: HUDTheme.sectionSpacing) {
                            ForEach(orchestrator.visibleTips) { card in
                                if card.kind == .dossier {
                                    HUDDossierCardView(
                                        card: card,
                                        dossier: orchestrator.dossier,
                                        isExpanded: expandedTipIDs.contains(card.id),
                                        onToggleExpand: { toggleExpand(card.id) },
                                        onTogglePin: { orchestrator.togglePin(card.id) },
                                        onDismiss: { orchestrator.dismissTip(card.id) },
                                        onToggleChecklistItem: { itemID in
                                            orchestrator.toggleChecklistItem(cardID: card.id, itemID: itemID)
                                        }
                                    )
                                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                                } else {
                                    HUDTipCardView(
                                        card: card,
                                        accent: HUDTheme.accentColor(for: card.kind),
                                        isExpanded: expandedTipIDs.contains(card.id),
                                        onToggleExpand: { toggleExpand(card.id) },
                                        onTogglePin: { orchestrator.togglePin(card.id) },
                                        onDismiss: { orchestrator.dismissTip(card.id) },
                                        onToggleChecklistItem: { itemID in
                                            orchestrator.toggleChecklistItem(cardID: card.id, itemID: itemID)
                                        }
                                    )
                                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                                }
                            }
                        }
                        .animation(.snappy(duration: 0.25), value: orchestrator.visibleTips.map(\.id))
                    }
                }
                .padding(HUDTheme.horizontalPadding)
            }

            if showTranscript {
                HUDHairlineDivider()
                HUDTranscriptDrawerView(
                    segments: orchestrator.transcript,
                    volatileLocalText: orchestrator.volatileLocalText,
                    volatileRemoteText: orchestrator.volatileRemoteText,
                    userDisplayName: settingsStore.settings.userDisplayName
                )
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            HUDHairlineDivider()
            bottomInputBar
        }
        .hudPanelChrome()
        .onAppear {
            refreshReadiness()
        }
        .onDisappear {
            claudeAuthCheckTask?.cancel()
            claudeAuthCheckTask = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshReadiness()
        }
        .onChange(of: settingsStore.settings.backendChoice) { _, _ in
            refreshReadiness()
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
        .animation(.snappy(duration: 0.25), value: orchestrator.visibleTips.map(\.id))
        .animation(.snappy(duration: 0.22), value: expandedTipIDs)
        .animation(.snappy(duration: 0.22), value: orchestrator.workers)
        .animation(.snappy(duration: 0.22), value: orchestrator.isBriefingLoading)
        .animation(.snappy(duration: 0.22), value: validatedReferencedLinks.count)
        .animation(.snappy(duration: 0.22), value: answeredPreemptedQuestions)
        .animation(.snappy(duration: 0.22), value: isPreemptedExpanded)
        .animation(.snappy(duration: 0.22), value: showTranscript)
        .animation(.snappy(duration: 0.22), value: orchestrator.errorMessage != nil)
        .animation(.snappy(duration: 0.22), value: orchestrator.remoteSilentWarning)
        .animation(.snappy(duration: 0.22), value: orchestrator.pendingAutoEnd != nil)
        .animation(.snappy(duration: 0.22), value: orchestrator.state)
        .animation(.snappy(duration: 0.22), value: orchestrator.isUpdatingMemory)
        .animation(.snappy(duration: 0.22), value: detectedCallState.activeCall)
    }

    // MARK: - Bottom Manual Ask Bar

    private var bottomInputBar: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isAskFocused ? Color.accentColor : .secondary)

            TextField("Ask Cue anything…", text: $manualQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($isAskFocused)
                .onSubmit(submitManualQuery)

            Button(action: submitManualQuery) {
                Image(systemName: "return")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(hasManualQuery ? Color.white : Color.secondary.opacity(0.6))
                    .frame(width: 24, height: 20)
                    .background(
                        Capsule()
                            .fill(hasManualQuery ? Color.accentColor : Color.white.opacity(0.07))
                    )
            }
            .buttonStyle(.plain)
            .disabled(!hasManualQuery)
            .help("Send question (Return)")
        }
        .padding(.leading, 11)
        .padding(.trailing, 5)
        .padding(.vertical, 5)
        .background(
            Capsule()
                .fill(Color.white.opacity(isAskFocused ? 0.08 : 0.055))
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    isAskFocused ? Color.accentColor.opacity(0.6) : Color.white.opacity(0.11),
                    lineWidth: isAskFocused ? 1 : 0.75
                )
        )
        .shadow(color: isAskFocused ? Color.accentColor.opacity(0.18) : .clear, radius: 6, y: 0)
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .animation(.snappy(duration: 0.18), value: isAskFocused)
        .animation(.snappy(duration: 0.16), value: hasManualQuery)
    }

    private func submitManualQuery() {
        let query = manualQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        manualQuery = ""
        orchestrator.askManualQuestion(query)
    }

    private func toggleExpand(_ id: UUID) {
        if expandedTipIDs.contains(id) {
            expandedTipIDs.remove(id)
        } else {
            expandedTipIDs.insert(id)
        }
    }

    private func refreshReadiness() {
        let previous = readiness
        let evaluated = SystemReadinessSnapshot.evaluate(settings: settingsStore.settings)
        let preservedAuth = previous.claudePath == evaluated.claudePath ? previous.claudeAuthenticated : nil
        readiness = evaluated.withClaudeAuthenticated(preservedAuth)

        claudeAuthCheckTask?.cancel()
        guard settingsStore.settings.backendChoice != .codexOnly,
              let claudePath = evaluated.claudePath else {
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

    private func openMemoryFolder() {
        let currentSettings = settingsStore.settings
        let store = MarkdownMemoryStore.shared(for: currentSettings.memoryDirectory)
        Task {
            try? await store.ensureVaultInitialized(
                userDisplayName: currentSettings.userDisplayName,
                userContext: currentSettings.userContext
            )
            let path = await store.directoryPath
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        }
    }
}

// MARK: - Inline Auto-End Countdown Strip

private struct HUDAutoEndStrip: View {
    let pending: PendingAutoEnd
    let onKeepListening: () -> Void
    let onEndNow: () -> Void

    @State private var isHoveringKeep = false
    @State private var isHoveringEnd = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Circle()
                    .fill(HUDTheme.amber)
                    .frame(width: 7, height: 7)
                    .shadow(color: HUDTheme.amber.opacity(0.55), radius: 3)

                Text(pending.reason.countdownTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text("·")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HUDTheme.amber.opacity(0.75))

                Text(pending.countdownActionSubtitle)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(HUDTheme.amber)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 0)
            }

            HStack(spacing: 6) {
                Button(action: onKeepListening) {
                    Text("Keep Listening")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(Color.white.opacity(isHoveringKeep ? 0.16 : 0.10))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { isHoveringKeep = $0 }
                .animation(.snappy(duration: 0.15), value: isHoveringKeep)

                Button(action: onEndNow) {
                    Text("End Now")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(HUDTheme.amber)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(HUDTheme.amber.opacity(isHoveringEnd ? 0.28 : 0.18))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(HUDTheme.amber.opacity(0.45), lineWidth: 0.5)
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { isHoveringEnd = $0 }
                .animation(.snappy(duration: 0.15), value: isHoveringEnd)

                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, HUDTheme.horizontalPadding)
        .padding(.vertical, 8)
        .background(HUDTheme.amber.opacity(0.13))
    }
}
