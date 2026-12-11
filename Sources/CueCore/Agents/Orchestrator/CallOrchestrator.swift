import Foundation
import Observation

public enum CallSessionState: Equatable, Sendable {
    case idle
    case starting
    case active
    case finishing
}

/// Central multi-stream orchestrator tying together dual-channel audio capture, on-device transcription,
/// the shared per-call ContextStore, and all 4 parallel agentic workstreams (Pre-Call Brief, Fast Coach,
/// Parallel Deep Research Workers, and Preemption Strategist).
@MainActor
@Observable
public final class CallOrchestrator {
    /// Memory bounds enforced on long-running sessions so SwiftUI rendering stays responsive over multi-hour calls.
    public static let maxRetainedTips = 80
    public static let maxLiveTranscriptSegments = 500
    public static let maxRetainedWorkers = 40
    /// Time window after a call stops during which the user can click `Resume` to continue the same session.
    public static let resumeTTLSeconds: TimeInterval = 15 * 60
    /// Minimum substantive transcript segments required before automatic post-call memory consolidation runs.
    public static let minimumSubstantiveSegmentsForAutoMemory = 6

    public var state: CallSessionState = .idle {
        didSet {
            if state != oldValue {
                onSessionStateChanged?(state)
            }
        }
    }
    public var onSessionStateChanged: ((CallSessionState) -> Void)?
    public var onPendingAutoEndChanged: ((PendingAutoEnd?) -> Void)?
    public var onTrackedFamilyChanged: ((String?) -> Void)?
    public var activeCallName: String = "Live Call"
    public private(set) var sessionOrigin: SessionOrigin = .manual
    public internal(set) var activeCalendarMeeting: CalendarMeetingContext?
    public internal(set) var pendingAutoEnd: PendingAutoEnd?
    public private(set) var lastCallEndReason: CallEndReason?
    public private(set) var lastEndedTrackedFamilyKey: String?
    public var startedAt: Date?
    public var errorMessage: String?
    public var remoteSilentWarning: Bool = false

    // Live audio meters (0...1)
    public var micLevel: Float = 0
    public var remoteLevel: Float = 0

    // Live transcript UI preview (bounded to maxLiveTranscriptSegments; full call kept in contextStore)
    public var transcript: [TranscriptSegment] = []
    public var volatileLocalText: String = ""
    public var volatileRemoteText: String = ""

    // Intelligence outputs
    public var dossier: CallDossier?
    public var tips: [TipCard] = []
    public var referencedLinks: [CardLink] = []
    public var preemptedQuestions: [PreemptedQuestion] = []
    public var workers: [ResearchWorkerStatus] = []
    public var isBriefingLoading: Bool = false
    public var isCoachingTurnActive: Bool = false
    public var isExtractingIntents: Bool = false
    public var isPreempting: Bool = false
    public var lastExtractorSummary: String?
    public var lastReport: PostCallReport?
    public var isSyncingPostCall: Bool = false
    public var isUpdatingMemory: Bool = false
    public var isCompactingMemory: Bool = false
    public var lastMemoryStatusMessage: String?

    // Resumable post-call state (tracked by @Observable so `canResumeLastSession` updates live in HUD views)
    internal var resumableMarkdownPath: String?
    internal var resumableEndedAt: Date?

    // Internal collaborators & task handles shared across extension files
    @ObservationIgnored let settingsStore: SettingsStore
    @ObservationIgnored private var audioManager: DualAudioCaptureManager?
    @ObservationIgnored var speechEngine: any TranscriptionEngine
    @ObservationIgnored private let injectedSpeechEngine: (any TranscriptionEngine)?
    @ObservationIgnored private var speechUpdates: AsyncStream<TranscriptionUpdate>.Continuation?
    @ObservationIgnored private var speechDelivery: Task<Void, Never>?
    @ObservationIgnored var transcriptWriteTask: Task<Void, Never>?
    @ObservationIgnored let backendFactory: (@Sendable (AgentRole, AppSettings) -> any AgentBackend)?
    @ObservationIgnored let contextStore = CallContextStore()
    @ObservationIgnored let questionExtractor = AppleFoundationQuestionExtractor()
    @ObservationIgnored let callEndMonitor: CallEndMonitor
    @ObservationIgnored let nowProvider: @Sendable () -> Date
    @ObservationIgnored let micLevelThrottle = AudioLevelThrottle(minInterval: 0.05)
    @ObservationIgnored let remoteLevelThrottle = AudioLevelThrottle(minInterval: 0.05)

    @ObservationIgnored var persistentCoachSession: ClaudePersistentSession?
    @ObservationIgnored var warmResearchSession: ClaudePersistentSession?
    @ObservationIgnored var prewarmTask: Task<Void, Never>?
    @ObservationIgnored var debounceTask: Task<Void, Never>?
    @ObservationIgnored var coachLoopTask: Task<Void, Never>?
    @ObservationIgnored var preemptLoopTask: Task<Void, Never>?
    @ObservationIgnored var briefingTask: Task<Void, Never>?
    @ObservationIgnored var midCallMemoryHydrationTask: Task<Void, Never>?
    @ObservationIgnored var memoryConsolidationTask: Task<Void, Never>?
    @ObservationIgnored var activeMemoryConsolidationToken: UUID?
    @ObservationIgnored var sessionGeneration: UInt64 = 0
    @ObservationIgnored var activeResearchTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored internal var inFlightTopicTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var lastPipelineRunAt: Date?
    @ObservationIgnored var isPipelineTurnActive: Bool = false
    @ObservationIgnored var pendingDebounceIsUrgent: Bool = false
    @ObservationIgnored var pendingRerunAfterCoach: Bool = false
    @ObservationIgnored var lastCoachProcessGeneration: UInt64 = 0
    @ObservationIgnored internal var lastPreemptorSegmentCount: Int = 0
    @ObservationIgnored internal var lastCoachNudgeAt: Date?
    @ObservationIgnored internal var preemptorCardUpdateState: [UUID: (lastUpdatedAt: Date, updateCount: Int)] = [:]
    @ObservationIgnored internal var activeExportPath: String?
    @ObservationIgnored private var activeAuthErrorMessage: String?
    @ObservationIgnored internal var authErrorRevision: UInt64 = 0
    @ObservationIgnored internal var testAudioStreamsProvider: (() async throws -> DualAudioStreams)?
    @ObservationIgnored internal var pendingStartupUpdates: [TranscriptionUpdate] = []
    @ObservationIgnored internal var pendingGraceSegments: [TranscriptSegment] = []
    @ObservationIgnored internal var pendingGraceEchoRemovals: Set<UUID> = []
    @ObservationIgnored internal var forceCoachContextReseed: Bool = false
    @ObservationIgnored internal var lastAudioCaptureEnabled: Bool = true
    @ObservationIgnored internal var isPendingAutoFinalize: Bool = false
    @ObservationIgnored internal var queuedAutoFinalize: (effectiveEndedAt: Date, reason: CallEndReason)?

    // Session memory hydration & behavioral HUD feedback state
    @ObservationIgnored var sessionLearnedVocabulary: [String] = []
    @ObservationIgnored var scannedMidCallMemoryTexts: Set<String> = []
    @ObservationIgnored var pinnedTipKinds: [String] = []
    @ObservationIgnored var pinnedTipTitles: [String] = []
    @ObservationIgnored var dismissedTipKinds: [String] = []
    @ObservationIgnored var dismissedTipTitles: [String] = []
    @ObservationIgnored var manualAskQueries: [String] = []
    @ObservationIgnored var recordedPinnedTipIDs: Set<UUID> = []
    @ObservationIgnored var recordedDismissedTipIDs: Set<UUID> = []
    @ObservationIgnored var totalTipsShown: Int = 0
    @ObservationIgnored var lastCallMemoryPayload: LastCallMemoryPayload?

    public init(
        settingsStore: SettingsStore,
        speechEngine: (any TranscriptionEngine)? = nil,
        callEndMonitor: CallEndMonitor? = nil,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        backendFactory: (@Sendable (AgentRole, AppSettings) -> any AgentBackend)? = nil
    ) {
        self.settingsStore = settingsStore
        self.injectedSpeechEngine = speechEngine
        self.speechEngine = speechEngine ?? AppleSpeechEngine()
        self.backendFactory = backendFactory
        self.nowProvider = nowProvider
        self.callEndMonitor = callEndMonitor ?? CallEndMonitor(nowProvider: nowProvider)
        wireCallEndMonitorCallbacks()
    }

    /// Canonical tracked conferencing app family key for the current session (if auto-detected or late-bound).
    public var trackedFamilyKey: String? {
        callEndMonitor.trackedFamilyKey ?? sessionOrigin.familyKey
    }

    /// Whether the most recently ended session can be resumed cleanly (within 15 minutes and not yet synced).
    public var canResumeLastSession: Bool {
        guard state == .idle,
              let report = lastReport,
              let path = resumableMarkdownPath, !path.isEmpty,
              let endedAt = resumableEndedAt,
              !isSyncingPostCall,
              !report.syncedWithAgent else {
            return false
        }
        return nowProvider().timeIntervalSince(endedAt) <= Self.resumeTTLSeconds
    }

    public var visibleTips: [TipCard] {
        tips.filter { !$0.isDismissed }
            .sorted { lhs, rhs in
                if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.priority > rhs.priority
            }
    }

    public var runningWorkerCount: Int {
        workers.filter { $0.state == .running }.count
    }

    // MARK: - Session Lifecycle

    public func startSession(
        callLabel: String = "Live Call",
        origin: SessionOrigin = .manual,
        enableAudioCapture: Bool = true
    ) async {
        guard state == .idle else { return }
        CueLogger.shared.startSessionTrace(label: callLabel, backend: settingsStore.settings.backendChoice.rawValue)
        CueLogger.shared.info(
            "session",
            "Starting session '\(callLabel)' (origin=\(origin.familyKey ?? "manual"), audio=\(enableAudioCapture), backend=\(settingsStore.settings.backendChoice.rawValue), fast=\(settingsStore.settings.claudeFastModel), deep=\(settingsStore.settings.claudeDeepModel), tier0=\(settingsStore.settings.useOnDeviceExtractor && AppleFoundationQuestionExtractor.isAvailable))"
        )

        // Set session provenance BEFORE `state = .starting` so `onSessionStateChanged` observers see `trackedFamilyKey`.
        sessionOrigin = origin
        lastAudioCaptureEnabled = enableAudioCapture
        activeCalendarMeeting = nil
        activeExportPath = nil
        resumableMarkdownPath = nil
        resumableEndedAt = nil
        pendingAutoEnd = nil
        pendingStartupUpdates.removeAll()
        pendingGraceSegments.removeAll()
        pendingGraceEchoRemovals.removeAll()
        forceCoachContextReseed = false
        isPendingAutoFinalize = false
        queuedAutoFinalize = nil
        lastCallEndReason = nil
        lastEndedTrackedFamilyKey = nil

        state = .starting
        sessionGeneration &+= 1
        let startGeneration = sessionGeneration
        errorMessage = nil
        activeAuthErrorMessage = nil
        remoteSilentWarning = false
        lastReport = nil
        lastMemoryStatusMessage = nil
        lastCallMemoryPayload = nil
        cancelActiveMemoryConsolidation()
        resetSessionMemoryState()
        activeCallName = callLabel
        let sessionStart = nowProvider()
        startedAt = sessionStart
        transcript = []
        volatileLocalText = ""
        volatileRemoteText = ""
        dossier = nil
        tips = []
        referencedLinks = []
        preemptedQuestions = []
        workers = []
        await contextStore.reset()
        guard sessionGeneration == startGeneration, state == .starting else { return }

        let currentSettings = settingsStore.settings
        selectSpeechEngine(for: currentSettings)
        var initialVocabulary = currentSettings.parsedVocabularyTerms()
        if currentSettings.memoryEnabled {
            let hydration = await hydrateInitialMemoryOnCallStart(
                callLabel: callLabel,
                settings: currentSettings,
                expectedGeneration: startGeneration
            )
            guard sessionGeneration == startGeneration, state == .starting else { return }
            initialVocabulary = VocabularyHelper.normalize(
                initialVocabulary + hydration.learnedVocabulary,
                limit: VocabularyHelper.defaultLimit
            )
        }
        await speechEngine.updateVocabulary(initialVocabulary)
        guard sessionGeneration == startGeneration, state == .starting else { return }

        if enableAudioCapture {
            do {
                try await startAudioAndSpeechPipeline(generation: startGeneration)
                guard sessionGeneration == startGeneration, state == .starting else { return }
            } catch {
                guard sessionGeneration == startGeneration, state == .starting else { return }
                pendingStartupUpdates.removeAll()
                audioManager?.stop()
                await speechEngine.stopAll()
                await finishSpeechDelivery()
                guard sessionGeneration == startGeneration, state == .starting else { return }
                pendingStartupUpdates.removeAll()
                errorMessage = error.localizedDescription
                state = .idle
                return
            }
        }

        configurePersistentSessions(settings: currentSettings, vocabulary: initialVocabulary)

        lastExtractorSummary = nil
        lastPipelineRunAt = nil
        isPipelineTurnActive = false
        pendingDebounceIsUrgent = false
        pendingRerunAfterCoach = false
        lastCoachProcessGeneration = 0
        lastPreemptorSegmentCount = 0
        lastCoachNudgeAt = nil
        preemptorCardUpdateState.removeAll()
        state = .active

        callEndMonitor.start(
            origin: origin,
            startedAt: sessionStart,
            enabled: currentSettings.autoEndCalls
        )
        flushPendingStartupUpdates()
        launchPrewarmTask(settings: currentSettings)

        launchPreCallBriefing(appName: callLabel)
        startCoachLoop()
        startPreemptLoop()
    }

    public func stopSessionAndExport(
        effectiveEndedAt: Date? = nil,
        autoEndReason: CallEndReason? = nil
    ) async {
        guard state == .active || state == .starting else { return }
        sessionGeneration &+= 1
        let resolvedEffectiveEndedAt = effectiveEndedAt ?? queuedAutoFinalize?.effectiveEndedAt
        let resolvedAutoEndReason = autoEndReason ?? queuedAutoFinalize?.reason
        let endingTrackedFamilyKey = trackedFamilyKey
        isPendingAutoFinalize = false
        queuedAutoFinalize = nil
        pendingStartupUpdates.removeAll()
        callEndMonitor.stop()
        discardPendingAutoEndState()
        state = .finishing

        // Stop capture & background streams
        audioManager?.stop()
        await speechEngine.finishAfterInputEnds()
        await finishSpeechDelivery()
        micLevel = 0
        remoteLevel = 0
        volatileLocalText = ""
        volatileRemoteText = ""

        prewarmTask?.cancel()
        prewarmTask = nil
        debounceTask?.cancel()
        debounceTask = nil
        coachLoopTask?.cancel()
        coachLoopTask = nil
        preemptLoopTask?.cancel()
        preemptLoopTask = nil
        briefingTask?.cancel()
        briefingTask = nil
        midCallMemoryHydrationTask?.cancel()
        midCallMemoryHydrationTask = nil
        for task in activeResearchTasks.values {
            task.cancel()
        }
        activeResearchTasks.removeAll()
        for task in inFlightTopicTasks.values {
            task.cancel()
        }
        inFlightTopicTasks.removeAll()
        lastCoachNudgeAt = nil
        preemptorCardUpdateState.removeAll()

        await questionExtractor.reset()

        if let session = persistentCoachSession {
            await session.stop()
            persistentCoachSession = nil
        }
        if let researchSession = warmResearchSession {
            await researchSession.stop()
            warmResearchSession = nil
        }

        let end = resolvedEffectiveEndedAt ?? nowProvider()
        let start = startedAt ?? end
        let clampedEnd = max(start, end)
        let targetExportPath = activeExportPath
        activeExportPath = nil

        // When auto-end clamps `effectiveEndedAt` back to hangup / sleep start, prune any segments
        // committed during the pre-countdown debounce window (e.g. post-hangup YouTube audio) so
        // they never appear in the exported transcript or post-call summary.
        if resolvedEffectiveEndedAt != nil {
            transcript.removeAll { $0.timestamp > clampedEnd }
            let pruned = await contextStore.pruneSegments(after: clampedEnd)
            if pruned > 0 {
                CueLogger.shared.info("session", "Pruned \(pruned) post-hangup transcript segment(s) timestamped after clamped end \(clampedEnd)")
            }
        }

        let shouldAutoConsolidate = await generatePostCallSummaryAndExport(
            startedAt: start,
            endedAt: clampedEnd,
            autoEndReason: resolvedAutoEndReason,
            existingPath: targetExportPath
        )

        lastCallEndReason = resolvedAutoEndReason
        lastEndedTrackedFamilyKey = endingTrackedFamilyKey
        CueLogger.shared.endSessionTrace()
        state = .idle

        if shouldAutoConsolidate {
            launchAutoMemoryConsolidationIfNeeded()
        }
    }

    /// Resumes the most recently ended session in place (within the 15-minute TTL and before post-call sync):
    /// preserves transcript, dossier, tips, links, preempted questions, workers, `startedAt`, calendar context,
    /// and `contextStore`, forces persistent-coach context re-seeding, and overwrites the prior Markdown file on stop.
    public func resumeLastSession(enableAudioCapture: Bool? = nil) async {
        guard canResumeLastSession else {
            if let endedAt = resumableEndedAt,
               nowProvider().timeIntervalSince(endedAt) > Self.resumeTTLSeconds {
                resumableMarkdownPath = nil
                resumableEndedAt = nil
            }
            return
        }

        let priorReport = lastReport
        let resumePath = resumableMarkdownPath
        let priorEndedAt = resumableEndedAt
        let useAudioCapture = enableAudioCapture ?? lastAudioCaptureEnabled
        let currentSettings = settingsStore.settings

        CueLogger.shared.startSessionTrace(
            label: "\(activeCallName) (resumed)",
            backend: currentSettings.backendChoice.rawValue
        )
        CueLogger.shared.info(
            "session",
            "Resuming session '\(activeCallName)' (origin=\(sessionOrigin.familyKey ?? "manual"), audio=\(useAudioCapture), overwritePath=\(resumePath ?? "none"))"
        )

        pendingAutoEnd = nil
        pendingStartupUpdates.removeAll()
        pendingGraceSegments.removeAll()
        pendingGraceEchoRemovals.removeAll()
        isPendingAutoFinalize = false
        queuedAutoFinalize = nil
        lastCallEndReason = nil
        lastEndedTrackedFamilyKey = nil
        lastReport = nil
        lastMemoryStatusMessage = nil
        lastCallMemoryPayload = nil
        cancelActiveMemoryConsolidation()
        activeExportPath = resumePath
        resumableMarkdownPath = nil
        resumableEndedAt = nil
        errorMessage = nil
        activeAuthErrorMessage = nil
        remoteSilentWarning = false
        state = .starting
        sessionGeneration &+= 1

        let startGeneration = sessionGeneration
        selectSpeechEngine(for: currentSettings)
        let baseVocabulary = currentSettings.mergedVocabularyTerms(dossier: dossier)
        let calendarVocabulary = activeCalendarMeeting?.vocabularyTerms ?? []
        let mergedVocabulary = calendarVocabulary.isEmpty
            ? baseVocabulary
            : VocabularyHelper.normalize(baseVocabulary + calendarVocabulary)
        await speechEngine.updateVocabulary(mergedVocabulary)
        guard sessionGeneration == startGeneration, state == .starting else { return }

        if useAudioCapture {
            do {
                try await startAudioAndSpeechPipeline(generation: startGeneration)
                guard sessionGeneration == startGeneration, state == .starting else { return }
            } catch {
                guard sessionGeneration == startGeneration, state == .starting else { return }
                pendingStartupUpdates.removeAll()
                audioManager?.stop()
                await speechEngine.stopAll()
                await finishSpeechDelivery()
                guard sessionGeneration == startGeneration, state == .starting else { return }
                pendingStartupUpdates.removeAll()
                lastReport = priorReport
                resumableMarkdownPath = resumePath
                resumableEndedAt = priorEndedAt
                activeExportPath = nil
                errorMessage = error.localizedDescription
                state = .idle
                return
            }
        }

        // Reset persistent coach cursors AND force a fresh context re-seed on the first resumed coach turn
        // so prewarmed subprocesses still receive the full dossier, findings, links, and recent transcript tail.
        await contextStore.resetPersistentCoachCursors()
        guard sessionGeneration == startGeneration, state == .starting else { return }
        forceCoachContextReseed = true

        let existingSegments = await contextStore.allSegments()
        guard sessionGeneration == startGeneration, state == .starting else { return }
        let existingRemoteCount = existingSegments.filter { $0.channel == .remoteSystem }.count
        let existingTotalCount = existingSegments.count

        configurePersistentSessions(settings: currentSettings, vocabulary: mergedVocabulary)

        lastPipelineRunAt = nil
        isPipelineTurnActive = false
        pendingDebounceIsUrgent = false
        pendingRerunAfterCoach = false
        lastCoachProcessGeneration = 0
        lastCoachNudgeAt = nil
        preemptorCardUpdateState.removeAll()
        state = .active

        callEndMonitor.start(
            origin: sessionOrigin,
            startedAt: nowProvider(),
            enabled: currentSettings.autoEndCalls,
            initialRemoteSegmentCount: existingRemoteCount,
            initialTotalSegmentCount: existingTotalCount,
            initialCalendarTiming: activeCalendarMeeting.map(Self.calendarTiming(from:))
        )
        flushPendingStartupUpdates()
        launchPrewarmTask(settings: currentSettings)

        if dossier == nil {
            launchPreCallBriefing(appName: activeCallName)
        }
        startCoachLoop()
        startPreemptLoop()
    }

    // MARK: - Auto-End Detection Controls & Signal Forwarding

    /// Cancels an active soft-pause countdown, flushes staged grace segments with zero lost words,
    /// and snoozes the triggering auto-end path.
    public func keepListening() {
        guard state == .active else { return }
        if pendingAutoEnd != nil {
            callEndMonitor.userKeepListening()
            // Ensure local soft-pause state is cleared even if invoked when monitor was already idle.
            if pendingAutoEnd != nil {
                cancelPendingAutoEndAndFlushGraceBuffer()
            }
        }
    }

    /// Immediately confirms and finalizes an active soft-pause countdown (discarding post-hangup grace noise
    /// and clamping `endedAt` to `effectiveEndedAt`).
    public func confirmAutoEndNow() async {
        guard state == .active, !isPendingAutoFinalize else { return }
        if let pending = pendingAutoEnd {
            callEndMonitor.stop()
            discardPendingAutoEndState()
            await stopSessionAndExport(
                effectiveEndedAt: pending.effectiveEndedAt,
                autoEndReason: pending.reason
            )
        } else {
            await stopSessionAndExport()
        }
    }

    /// Forwards per-process OS monitoring snapshots from `CallDetector` into `CallEndMonitor`.
    public func handleCallMonitoringSnapshot(_ snapshot: ActiveCallMonitoringSnapshot) {
        guard state == .active else { return }
        callEndMonitor.recordMonitoringSnapshot(snapshot)
    }

    /// Forwards instant main-app termination notifications from `CallDetector` into `CallEndMonitor`.
    public func handleTrackedAppTerminated(_ familyKey: String) {
        guard state == .active else { return }
        callEndMonitor.recordTrackedAppTerminated(familyKey: familyKey)
    }

    /// Forwards macOS sleep entry from `CallDetector` into `CallEndMonitor`.
    public func handleSystemWillSleep(at date: Date = Date()) {
        guard state == .active else { return }
        callEndMonitor.recordSystemWillSleep(at: date)
    }

    /// Forwards macOS wake notification from `CallDetector` into `CallEndMonitor`.
    public func handleSystemDidWake(at date: Date = Date(), sleepDuration: TimeInterval) {
        guard state == .active else { return }
        callEndMonitor.recordSystemDidWake(at: date, sleepDuration: sleepDuration)
    }

    /// Propagates live changes to `AppSettings.autoEndCalls` into `CallEndMonitor`.
    public func handleAutoEndSettingChanged(_ enabled: Bool) {
        callEndMonitor.setEnabled(enabled)
    }

    // MARK: - Private Session Setup Helpers

    private func wireCallEndMonitorCallbacks() {
        callEndMonitor.onPendingAutoEndChanged = { [weak self] pending in
            guard let self else { return }
            if let pending {
                let enteringSoftPause = (self.pendingAutoEnd == nil)
                self.pendingAutoEnd = pending
                if enteringSoftPause {
                    self.debounceTask?.cancel()
                    self.debounceTask = nil
                    self.pendingDebounceIsUrgent = false
                }
                self.onPendingAutoEndChanged?(pending)
            } else {
                self.cancelPendingAutoEndAndFlushGraceBuffer()
            }
        }

        callEndMonitor.onAutoFinalize = { [weak self] reason, effectiveEndedAt in
            guard let self, self.state == .active, !self.isPendingAutoFinalize else { return }
            self.isPendingAutoFinalize = true
            self.queuedAutoFinalize = (effectiveEndedAt: effectiveEndedAt, reason: reason)
            self.discardPendingAutoEndState()
            Task { @MainActor [weak self] in
                await self?.stopSessionAndExport(
                    effectiveEndedAt: effectiveEndedAt,
                    autoEndReason: reason
                )
            }
        }

        callEndMonitor.onLateBoundFamily = { [weak self] familyKey in
            self?.onTrackedFamilyChanged?(familyKey)
        }
    }

    func selectSpeechEngine(for settings: AppSettings, files: SpeechModelFiles = .standard) {
        if let injectedSpeechEngine {
            speechEngine = injectedSpeechEngine
        } else if let model = SpeechModel.catalog.first(where: { $0.id == settings.speechModelID }) {
            let generation = sessionGeneration
            speechEngine = HandySpeechEngine(model: model, files: files) { [weak self] message in
                Task { @MainActor in
                    guard let self, self.sessionGeneration == generation else { return }
                    self.errorMessage = message
                }
            }
        } else {
            speechEngine = AppleSpeechEngine()
        }
    }

    private func finishSpeechDelivery() async {
        speechUpdates?.finish()
        await speechDelivery?.value
        speechUpdates = nil
        speechDelivery = nil
        await transcriptWriteTask?.value
        transcriptWriteTask = nil
    }

    private func startAudioAndSpeechPipeline(generation: UInt64) async throws {
        let micThrottle = micLevelThrottle
        let remoteThrottle = remoteLevelThrottle
        micThrottle.reset()
        remoteThrottle.reset()

        guard sessionGeneration == generation, state == .starting else { throw CancellationError() }
        let streams: DualAudioStreams
        if let testAudioStreamsProvider {
            streams = try await testAudioStreamsProvider()
        } else {
            let capture = DualAudioCaptureManager()
            audioManager = capture
            streams = try await capture.start(
                captureMic: true,
                captureSystemAudio: true,
                onMicLevel: { [weak self] level in
                    guard let throttled = micThrottle.ingest(level) else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.state == .active else { return }
                        self.micLevel = throttled
                        self.callEndMonitor.recordAudioLevel(channel: .localMic, level: throttled)
                    }
                },
                onRemoteLevel: { [weak self] level in
                    guard let throttled = remoteThrottle.ingest(level) else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.state == .active else { return }
                        self.remoteLevel = throttled
                        self.callEndMonitor.recordAudioLevel(channel: .remoteSystem, level: throttled)
                    }
                },
                onRemoteSilentWarning: { [weak self] silent in
                    Task { @MainActor [weak self] in
                        guard let self, self.state == .active else { return }
                        self.remoteSilentWarning = silent
                    }
                },
                onAudioRouteOrConfigChanged: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.state == .active else { return }
                        self.callEndMonitor.recordRouteOrConfigChange()
                    }
                }
            )
            // Permission prompts can outlive the call that requested them.
            guard sessionGeneration == generation, state == .starting else {
                capture.stop()
                throw CancellationError()
            }
        }

        guard sessionGeneration == generation, state == .starting else {
            throw CancellationError()
        }
        let (updates, sink) = AsyncStream.makeStream(of: TranscriptionUpdate.self)
        speechUpdates = sink
        speechDelivery = Task { [weak self] in
            for await update in updates {
                guard let self else { return }
                self.handleTranscriptionUpdate(update, fromOpenCapture: true)
                await self.transcriptWriteTask?.value
            }
        }
        if let micStream = streams.micStream {
            try await speechEngine.startChannel(.localMic, audioStream: micStream) { sink.yield($0) }
        }
        guard sessionGeneration == generation, state == .starting else { throw CancellationError() }
        if let remoteStream = streams.remoteStream {
            try await speechEngine.startChannel(.remoteSystem, audioStream: remoteStream) { sink.yield($0) }
        }
    }

    private func configurePersistentSessions(settings: AppSettings, vocabulary: [String]) {
        if backendFactory == nil && settings.backendChoice != .codexOnly {
            persistentCoachSession = ClaudePersistentSession(
                cliPathOverride: settings.claudeCLIPath,
                systemPrompt: PromptTemplates.fastCoachSystem(settings: settings),
                model: settings.claudeFastModel.isEmpty ? "claude-haiku-4-5" : settings.claudeFastModel,
                effort: "low",
                allowTools: false,
                readOnly: true,
                allowWebSearch: false,
                maxTurnsBeforeRecycle: 55,
                workingDirectory: settings.workingDirectory,
                maxTurnsPerRequest: 1,
                disableThinking: true,
                includeMCPServers: false,
                includeCloudMCPServers: false,
                includeUserSkills: false,
                speed: settings.claudeSpeed,
                thinkingLevel: settings.claudeThinkingLevel
            )
        } else {
            persistentCoachSession = nil
        }

        if backendFactory == nil && settings.backendChoice == .claudeOnly {
            warmResearchSession = ClaudePersistentSession(
                cliPathOverride: settings.claudeCLIPath,
                systemPrompt: PromptTemplates.researchWorkerSystem(
                    settings: settings,
                    vocabularyTerms: vocabulary
                ),
                model: settings.claudeDeepModel.isEmpty ? nil : settings.claudeDeepModel,
                effort: "low",
                allowTools: true,
                readOnly: true,
                allowWebSearch: settings.allowWebSearch,
                maxTurnsBeforeRecycle: 6,
                workingDirectory: settings.workingDirectory,
                maxTurnsPerRequest: 10,
                disableThinking: true,
                includeMCPServers: true,
                includeCloudMCPServers: false,
                includeUserSkills: true,
                speed: settings.claudeSpeed,
                thinkingLevel: settings.claudeThinkingLevel
            )
        } else {
            warmResearchSession = nil
        }
    }

    private func launchPrewarmTask(settings: AppSettings) {
        let extractor = questionExtractor
        let coachSession = persistentCoachSession
        let researchSession = warmResearchSession
        let enableTier0 = settings.useOnDeviceExtractor
        let expectedGeneration = sessionGeneration
        prewarmTask?.cancel()
        prewarmTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                if enableTier0 {
                    group.addTask {
                        await extractor.prewarm()
                    }
                }
                if let coachSession {
                    group.addTask { [weak self] in
                        let err = await coachSession.prewarm()
                        guard let err else { return }
                        await MainActor.run {
                            guard let self, self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled else {
                                return
                            }
                            self.handleBackendError(err, source: "prewarm")
                        }
                    }
                }
                if let researchSession {
                    group.addTask { [weak self] in
                        let err = await researchSession.prewarm()
                        guard let err else { return }
                        await MainActor.run {
                            guard let self, self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled else {
                                return
                            }
                            self.handleBackendError(err, source: "prewarm")
                        }
                    }
                }
            }
        }
    }

    internal func handleBackendError(_ error: Error, source: String) {
        if case .authenticationRequired = error as? AgentBackendError {
            let message = error.localizedDescription
            authErrorRevision &+= 1
            activeAuthErrorMessage = message
            errorMessage = message
            CueLogger.shared.error(source, message)
        }
    }

    internal func clearAuthErrorIfRecovered(startedAtRevision: UInt64) {
        guard startedAtRevision == authErrorRevision else { return }
        if let authMsg = activeAuthErrorMessage, errorMessage == authMsg {
            errorMessage = nil
        }
        activeAuthErrorMessage = nil
    }

    internal func discardPendingAutoEndState() {
        let wasPending = pendingAutoEnd != nil
        pendingAutoEnd = nil
        pendingStartupUpdates.removeAll()
        pendingGraceSegments.removeAll()
        pendingGraceEchoRemovals.removeAll()
        if wasPending {
            onPendingAutoEndChanged?(nil)
        }
    }

    internal static func calendarTiming(from meeting: CalendarMeetingContext) -> CalendarMeetingTiming {
        CalendarMeetingTiming(
            startDate: meeting.startDate,
            endDate: meeting.endDate,
            isAllDay: meeting.isAllDay,
            hasExternalAttendees: !meeting.externalAttendees.isEmpty,
            hasVideoConferenceLink: meeting.hasVideoConferenceLink
        )
    }

    /// Whether the HUD currently has cards, recaps, briefs, or transcript lines that can be cleared.
    public var hasClearableUIContent: Bool {
        !tips.isEmpty
            || !preemptedQuestions.isEmpty
            || !referencedLinks.isEmpty
            || dossier != nil
            || errorMessage != nil
            || (state == .idle && (lastReport != nil || !transcript.isEmpty || !workers.isEmpty))
    }

    /// Clears the HUD UI safely in any non-finishing state:
    /// - When `.idle`: performs a full `clearSession()` reset (recap, cards, brief, docs, transcript, context).
    /// - When `.active` / `.starting`: clears visible cards, brief, docs, and likely-next questions without
    ///   stopping audio capture or discarding the live transcript.
    public func clearUI() {
        switch state {
        case .idle:
            clearSession()
        case .starting, .active:
            errorMessage = nil
            activeAuthErrorMessage = nil
            dossier = nil
            let clearedIDs = tips.map(\.id)
            tips = []
            referencedLinks = []
            preemptedQuestions = []
            lastExtractorSummary = nil
            if !clearedIDs.isEmpty {
                Task { [contextStore] in
                    for id in clearedIDs {
                        await contextStore.removeActiveCard(id: id)
                    }
                }
            }
        case .finishing:
            break
        }
    }

    /// Clears idle session state (cards, transcript preview, dossier, and last post-call report).
    public func clearSession() {
        guard state == .idle else { return }
        sessionGeneration &+= 1
        cancelActiveMemoryConsolidation()
        for task in inFlightTopicTasks.values {
            task.cancel()
        }
        inFlightTopicTasks.removeAll()
        activeCallName = "Live Call"
        sessionOrigin = .manual
        activeCalendarMeeting = nil
        activeExportPath = nil
        resumableMarkdownPath = nil
        resumableEndedAt = nil
        pendingAutoEnd = nil
        pendingStartupUpdates.removeAll()
        pendingGraceSegments.removeAll()
        pendingGraceEchoRemovals.removeAll()
        forceCoachContextReseed = false
        isPendingAutoFinalize = false
        queuedAutoFinalize = nil
        lastCallEndReason = nil
        lastEndedTrackedFamilyKey = nil
        startedAt = nil
        errorMessage = nil
        activeAuthErrorMessage = nil
        remoteSilentWarning = false
        transcript = []
        volatileLocalText = ""
        volatileRemoteText = ""
        dossier = nil
        tips = []
        referencedLinks = []
        preemptedQuestions = []
        workers = []
        lastExtractorSummary = nil
        lastReport = nil
        lastMemoryStatusMessage = nil
        lastCallMemoryPayload = nil
        resetSessionMemoryState()
        lastPreemptorSegmentCount = 0
        lastCoachNudgeAt = nil
        preemptorCardUpdateState.removeAll()
        Task { [contextStore] in
            await contextStore.reset()
        }
    }

    // MARK: - Manual Controls & UI Actions

    /// Injects a manual transcript utterance (useful for testing the full agent pipeline without an active call).
    public func injectSimulatedUtterance(channel: AudioChannel, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        handleTranscriptionUpdate(TranscriptionUpdate(channel: channel, text: trimmed, isFinal: true, timestamp: nowProvider()))
    }

    /// Manually dispatches a high-priority Deep Research Worker from the HUD "Ask Cue" bar.
    public func askManualQuestion(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if pendingAutoEnd != nil {
            keepListening()
        }
        recordManualAskQuery(trimmed)
        dispatchResearchWorker(query: trimmed, reason: "Directly asked by user during call", bypassDedupe: true)
    }

    public func togglePin(_ tipID: UUID) {
        if let idx = tips.firstIndex(where: { $0.id == tipID }) {
            tips[idx].isPinned.toggle()
            if tips[idx].isPinned {
                recordPinnedTip(tips[idx])
            }
        }
    }

    public func dismissTip(_ tipID: UUID) {
        if let idx = tips.firstIndex(where: { $0.id == tipID }) {
            let wasAlreadyDismissed = tips[idx].isDismissed
            tips[idx].isDismissed = true
            if !wasAlreadyDismissed {
                recordDismissedTip(tips[idx])
            }
        }
        Task { [contextStore] in
            await contextStore.removeActiveCard(id: tipID)
        }
    }

    public func toggleChecklistItem(cardID: UUID, itemID: UUID) {
        guard let cardIdx = tips.firstIndex(where: { $0.id == cardID }),
              case .checklist(var items) = tips[cardIdx].visual,
              let itemIdx = items.firstIndex(where: { $0.id == itemID }) else {
            return
        }
        items[itemIdx].isChecked.toggle()
        tips[cardIdx].visual = .checklist(items)
    }

    /// Populates sample rich visual cards and clickable Google Doc/Sheet chips for quick UI previewing.
    public func injectDemoRichCards() {
        let sheetLink = CardLink(
            label: "Q4 Financial Model",
            urlString: "https://docs.google.com/spreadsheets/d/1example-sheet-id/edit",
            kind: .googleSheet
        )
        let docLink = CardLink(
            label: "Q4 Launch Plan",
            urlString: "https://docs.google.com/document/d/1example-doc-id/edit",
            kind: .googleDoc
        )
        let slidesLink = CardLink(
            label: "Product Roadmap Deck",
            urlString: "https://docs.google.com/presentation/d/1example-slides-id/edit",
            kind: .googleSlides
        )

        let metricsCard = TipCard(
            kind: .research,
            title: "Q4 Growth & Pricing Snapshot",
            bullets: [
                "Enterprise tier accounts for 62% of net new ARR.",
                "Target gross margin remains above 74% across regions."
            ],
            detail: "Pulled from the latest quarterly forecast spreadsheet; assumes phased enterprise rollout across North America and EU.",
            links: [sheetLink, slidesLink],
            visual: .metrics([
                MetricItem(label: "ARR", value: "$2.4M", note: "+34% YoY", accent: "green"),
                MetricItem(label: "Runway", value: "24 mo", note: "Current burn", accent: "cyan"),
                MetricItem(label: "ACV", value: "$18k", note: "Enterprise", accent: "blue")
            ]),
            priority: .high
        )

        let chartCard = TipCard(
            kind: .research,
            title: "Planned Q4 Budget Split ($M)",
            bullets: ["Most budget is focused on core engineering and customer rollout."],
            links: [sheetLink],
            visual: .chart(ChartVisual(
                style: .horizontalBar,
                unit: "$M",
                points: [
                    ChartPoint(label: "Engineering", value: 2.1, accent: "cyan"),
                    ChartPoint(label: "Go-to-Market", value: 1.2, accent: "green"),
                    ChartPoint(label: "Support", value: 0.7, accent: "purple"),
                    ChartPoint(label: "Operations", value: 0.4, accent: "orange")
                ],
                caption: "Illustrative quarterly allocation"
            )),
            priority: .medium
        )

        let checklistCard = TipCard(
            kind: .nudge,
            title: "Hit These 3 Points Before Wrapping",
            bullets: [],
            links: [docLink],
            visual: .checklist([
                ChecklistItem(text: "Confirm next week's design review date"),
                ChecklistItem(text: "Align on Q4 milestone success criteria"),
                ChecklistItem(text: "Share link to updated onboarding doc")
            ]),
            priority: .medium
        )

        for card in [chartCard, checklistCard, metricsCard] {
            insertTip(card)
        }
        mergeReferencedLinks([sheetLink, docLink, slidesLink])
    }

    // MARK: - Shared Internal Helpers

    /// Inserts or updates a Living Topic Card in place:
    /// 1. Matches by `targetCardID`, else exact normalized `topicKey`, else exact normalized title match
    ///    against non-dismissed `.research` cards.
    /// 2. When matched, preserves `id` and `isPinned`, increments `revision`, refreshes `updatedAt`,
    ///    clears `isUpdating`, merges deduplicated `links` and `sources`, adopts or merges bullets/detail/visual,
    ///    and bubbles the card to the top of unpinned cards (right below any pinned cards).
    /// 3. When new, inserts at the top (below pinned cards) and enforces `maxRetainedTips`.
    @discardableResult
    public func upsertTipCard(
        targetCardID: UUID?,
        topicKey: String?,
        newTip: TipCard,
        preserveExistingContent: Bool = false
    ) -> TipCard {
        let normalizedRequestedKey = CallContextStore.normalizeTopicKey(topicKey ?? newTip.topicKey ?? "")

        var matchedIndex: Int?

        // 1. Explicit targetCardID match
        if let targetCardID {
            matchedIndex = tips.firstIndex(where: { $0.id == targetCardID && !$0.isDismissed })
        }

        // 2. Exact normalized topicKey match
        if matchedIndex == nil && !normalizedRequestedKey.isEmpty {
            matchedIndex = tips.firstIndex { existing in
                guard !existing.isDismissed else { return false }
                let existingKey = CallContextStore.normalizeTopicKey(existing.topicKey ?? "")
                return !existingKey.isEmpty && existingKey == normalizedRequestedKey
            }
        }

        // 3. Exact normalized title match against non-dismissed `.research` cards
        if matchedIndex == nil && newTip.kind != .dossier {
            let normalizedNewTitle = CallContextStore.normalizeTopicKey(newTip.title)
            if !normalizedNewTitle.isEmpty {
                matchedIndex = tips.firstIndex { existing in
                    guard !existing.isDismissed, existing.kind == .research else { return false }
                    let normalizedExistingTitle = CallContextStore.normalizeTopicKey(existing.title)
                    return !normalizedExistingTitle.isEmpty && normalizedExistingTitle == normalizedNewTitle
                }
            }
        }

        if let idx = matchedIndex {
            let existing = tips[idx]
            let isReactiveCollisionMerge = (targetCardID == nil) || preserveExistingContent

            let existingNormalizedKey = CallContextStore.normalizeTopicKey(existing.topicKey ?? "")
            let titleNormalizedKey = CallContextStore.normalizeTopicKey(newTip.title)
            let resolvedKey: String? = {
                if !normalizedRequestedKey.isEmpty { return normalizedRequestedKey }
                if !existingNormalizedKey.isEmpty { return existingNormalizedKey }
                if !titleNormalizedKey.isEmpty { return titleNormalizedKey }
                return nil
            }()

            // Merge & deduplicate links by canonical normalized URL
            var mergedLinks: [CardLink] = []
            var seenLinkKeys: Set<String> = []
            for link in existing.links + newTip.links {
                if seenLinkKeys.insert(link.canonicalKey).inserted {
                    mergedLinks.append(link)
                }
            }

            // Merge & deduplicate sources case-insensitively
            var mergedSources: [String] = []
            var seenSources: Set<String> = []
            for source in existing.sources + newTip.sources {
                let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if seenSources.insert(trimmed.lowercased()).inserted {
                    mergedSources.append(trimmed)
                }
            }

            let trimmedNewTitle = newTip.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = trimmedNewTitle.isEmpty ? existing.title : newTip.title

            let resolvedBullets: [String]
            if isReactiveCollisionMerge {
                var mergedBullets: [String] = []
                var seenBullets: Set<String> = []
                for bullet in existing.bullets + newTip.bullets {
                    let trimmed = bullet.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    if seenBullets.insert(trimmed.lowercased()).inserted {
                        mergedBullets.append(trimmed)
                        if mergedBullets.count >= 5 { break }
                    }
                }
                resolvedBullets = mergedBullets
            } else {
                let cleanedNewBullets = newTip.bullets
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                resolvedBullets = cleanedNewBullets.isEmpty ? existing.bullets : Array(cleanedNewBullets.prefix(5))
            }

            let existingDetail = existing.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
            let newDetail = newTip.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedDetail: String?
            if isReactiveCollisionMerge,
               let existingDetail, !existingDetail.isEmpty,
               let newDetail, !newDetail.isEmpty,
               existingDetail.lowercased() != newDetail.lowercased() {
                resolvedDetail = "\(existingDetail)\n\n\(newDetail)"
            } else if let newDetail, !newDetail.isEmpty {
                resolvedDetail = newDetail
            } else {
                resolvedDetail = existing.detail
            }

            let updated = TipCard(
                id: existing.id,
                kind: existing.kind,
                title: resolvedTitle,
                bullets: resolvedBullets,
                detail: resolvedDetail,
                sources: mergedSources,
                links: mergedLinks,
                visual: newTip.visual ?? existing.visual,
                priority: max(existing.priority, newTip.priority),
                createdAt: existing.createdAt,
                isPinned: existing.isPinned,
                isDismissed: false,
                topicKey: resolvedKey,
                revision: existing.revision + 1,
                updatedAt: Date(),
                isUpdating: false
            )

            tips.remove(at: idx)
            if updated.isPinned {
                tips.insert(updated, at: 0)
            } else {
                let insertIndex = tips.firstIndex(where: { !$0.isPinned }) ?? tips.count
                tips.insert(updated, at: insertIndex)
            }
            pruneTipsIfNeeded()
            return updated
        }

        // Insert new card at the top of unpinned cards (or top if pinned)
        let fallbackTitleKey = CallContextStore.normalizeTopicKey(newTip.title)
        let resolvedKey: String? = {
            if !normalizedRequestedKey.isEmpty { return normalizedRequestedKey }
            if !fallbackTitleKey.isEmpty { return fallbackTitleKey }
            return nil
        }()

        let inserted = TipCard(
            id: newTip.id,
            kind: newTip.kind,
            title: newTip.title,
            bullets: newTip.bullets,
            detail: newTip.detail,
            sources: newTip.sources,
            links: newTip.links,
            visual: newTip.visual,
            priority: newTip.priority,
            createdAt: newTip.createdAt,
            isPinned: newTip.isPinned,
            isDismissed: newTip.isDismissed,
            topicKey: resolvedKey,
            revision: newTip.revision,
            updatedAt: newTip.updatedAt,
            isUpdating: false
        )

        if inserted.isPinned {
            tips.insert(inserted, at: 0)
        } else {
            let insertIndex = tips.firstIndex(where: { !$0.isPinned }) ?? tips.count
            tips.insert(inserted, at: insertIndex)
        }
        totalTipsShown += 1
        pruneTipsIfNeeded()
        return inserted
    }

    internal func setCardUpdating(_ cardID: UUID, isUpdating: Bool) {
        guard let idx = tips.firstIndex(where: { $0.id == cardID }) else { return }
        tips[idx].isUpdating = isUpdating
    }

    /// Inserts a new tip card at the front and enforces `maxRetainedTips` by evicting
    /// oldest dismissed tips first, then oldest unpinned tips, preserving pinned & latest cards.
    func insertTip(_ card: TipCard) {
        tips.insert(card, at: 0)
        totalTipsShown += 1
        pruneTipsIfNeeded()
    }

    func pruneTipsIfNeeded() {
        guard tips.count > Self.maxRetainedTips else { return }

        while tips.count > Self.maxRetainedTips,
              let dismissedIdx = tips.lastIndex(where: { $0.isDismissed }) {
            tips.remove(at: dismissedIdx)
        }

        while tips.count > Self.maxRetainedTips,
              let unpinnedIdx = tips.lastIndex(where: { !$0.isPinned }) {
            tips.remove(at: unpinnedIdx)
        }

        if tips.count > Self.maxRetainedTips {
            tips.removeLast(tips.count - Self.maxRetainedTips)
        }
    }

    func trimWorkersIfNeeded() {
        guard workers.count > Self.maxRetainedWorkers else { return }

        while workers.count > Self.maxRetainedWorkers,
              let finishedIdx = workers.lastIndex(where: { $0.state != .running }) {
            workers.remove(at: finishedIdx)
        }

        if workers.count > Self.maxRetainedWorkers {
            workers.removeLast(workers.count - Self.maxRetainedWorkers)
        }
    }

    func mergeReferencedLinks(_ links: [CardLink]) {
        guard !links.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            let added = await self.contextStore.registerLinks(links)
            guard !added.isEmpty else { return }
            var seen = Set(self.referencedLinks.map(\.canonicalKey))
            for link in added where seen.insert(link.canonicalKey).inserted {
                guard self.referencedLinks.count < CallContextStore.maxReferencedLinks else { break }
                self.referencedLinks.append(link)
            }
        }
    }

    func makeBackend(for role: AgentRole, settings: AppSettings) -> any AgentBackend {
        if let backendFactory {
            return backendFactory(role, settings)
        }
        switch settings.backendChoice {
        case .claudeOnly:
            return ClaudeCLIBackend(
                cliPathOverride: settings.claudeCLIPath,
                speed: settings.claudeSpeed,
                thinkingLevel: settings.claudeThinkingLevel
            )
        case .codexOnly:
            return CodexCLIBackend(
                cliPathOverride: settings.codexCLIPath,
                speed: settings.codexSpeed,
                thinkingLevel: settings.codexThinkingLevel
            )
        case .hybridClaudeCodex:
            switch role {
            case .researchWorker, .postCallSync:
                return CodexCLIBackend(
                    cliPathOverride: settings.codexCLIPath,
                    speed: settings.codexSpeed,
                    thinkingLevel: settings.codexThinkingLevel
                )
            case .preCallBrief, .fastCoach, .preemptor, .postCallSummary, .memoryConsolidation:
                return ClaudeCLIBackend(
                    cliPathOverride: settings.claudeCLIPath,
                    speed: settings.claudeSpeed,
                    thinkingLevel: settings.claudeThinkingLevel
                )
            }
        }
    }

    func modelForRole(_ role: AgentRole, settings: AppSettings) -> String? {
        switch settings.backendChoice {
        case .claudeOnly:
            switch role {
            case .fastCoach, .preCallBrief, .preemptor:
                return settings.claudeFastModel.isEmpty ? "claude-haiku-4-5" : settings.claudeFastModel
            case .researchWorker, .postCallSummary, .postCallSync, .memoryConsolidation:
                return settings.claudeDeepModel.isEmpty ? nil : settings.claudeDeepModel
            }
        case .codexOnly:
            return settings.codexModel.isEmpty ? nil : settings.codexModel
        case .hybridClaudeCodex:
            switch role {
            case .researchWorker, .postCallSync:
                return settings.codexModel.isEmpty ? nil : settings.codexModel
            case .fastCoach, .preCallBrief, .preemptor:
                return settings.claudeFastModel.isEmpty ? "claude-haiku-4-5" : settings.claudeFastModel
            case .postCallSummary, .memoryConsolidation:
                return settings.claudeDeepModel.isEmpty ? nil : settings.claudeDeepModel
            }
        }
    }

    func parsePriority(_ value: String?) -> TipPriority {
        switch value?.lowercased() {
        case "high": return .high
        case "low": return .low
        default: return .medium
        }
    }
}
