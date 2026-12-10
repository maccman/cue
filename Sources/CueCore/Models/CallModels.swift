import Foundation

public enum AudioChannel: String, Codable, Sendable, CaseIterable {
    case localMic
    case remoteSystem

    public var defaultSpeakerLabel: String {
        switch self {
        case .localMic: return "You"
        case .remoteSystem: return "Remote"
        }
    }
}

public struct TranscriptSegment: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let channel: AudioChannel
    public var speakerLabel: String
    public var text: String
    public var isFinal: Bool
    public let timestamp: Date

    public init(
        id: UUID = UUID(),
        channel: AudioChannel,
        speakerLabel: String? = nil,
        text: String,
        isFinal: Bool = true,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.channel = channel
        self.speakerLabel = speakerLabel ?? channel.defaultSpeakerLabel
        self.text = text
        self.isFinal = isFinal
        self.timestamp = timestamp
    }

    public var formattedLine: String {
        let components = Calendar.current.dateComponents([.hour, .minute, .second], from: timestamp)
        let hour = String(format: "%02d", components.hour ?? 0)
        let minute = String(format: "%02d", components.minute ?? 0)
        let second = String(format: "%02d", components.second ?? 0)
        return "[\(hour):\(minute):\(second)] \(speakerLabel): \(text)"
    }
}

public enum TipKind: String, Codable, Sendable, CaseIterable {
    case answer        // Direct factual answer to a question just asked
    case nudge         // Suggested question, framing, or tactical move
    case contradiction // Discrepancy vs notes, prior emails, or commitments
    case research      // Deep research worker result
    case preempt       // Anticipated upcoming question + prepared answer
    case dossier       // Pre-call briefing insight

    public var displayName: String {
        switch self {
        case .answer: return "Answer"
        case .nudge: return "Tip"
        case .contradiction: return "Check"
        case .research: return "Research"
        case .preempt: return "Next Q"
        case .dossier: return "Brief"
        }
    }

    public var symbolName: String {
        switch self {
        case .answer: return "bolt.fill"
        case .nudge: return "lightbulb.fill"
        case .contradiction: return "exclamationmark.triangle.fill"
        case .research: return "doc.text.magnifyingglass"
        case .preempt: return "sparkles"
        case .dossier: return "person.text.rectangle"
        }
    }
}

public enum TipPriority: Int, Codable, Sendable, Comparable {
    case low = 1
    case medium = 2
    case high = 3

    public static func < (lhs: TipPriority, rhs: TipPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct TipCard: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let kind: TipKind
    public let title: String
    public let bullets: [String]
    public let detail: String?
    public let sources: [String]
    public var links: [CardLink]
    public var visual: CardVisual?
    public let priority: TipPriority
    public let createdAt: Date
    public var isPinned: Bool
    public var isDismissed: Bool
    public var topicKey: String?
    public var revision: Int
    public var updatedAt: Date
    public var isUpdating: Bool

    public init(
        id: UUID = UUID(),
        kind: TipKind,
        title: String,
        bullets: [String],
        detail: String? = nil,
        sources: [String] = [],
        links: [CardLink] = [],
        visual: CardVisual? = nil,
        priority: TipPriority = .medium,
        createdAt: Date = Date(),
        isPinned: Bool = false,
        isDismissed: Bool = false,
        topicKey: String? = nil,
        revision: Int = 1,
        updatedAt: Date? = nil,
        isUpdating: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.bullets = bullets
        self.detail = detail
        self.sources = sources
        self.links = links
        self.visual = visual
        self.priority = priority
        self.createdAt = createdAt
        self.isPinned = isPinned
        self.isDismissed = isDismissed
        self.topicKey = topicKey
        self.revision = revision
        self.updatedAt = updatedAt ?? createdAt
        self.isUpdating = isUpdating
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.kind = try c.decode(TipKind.self, forKey: .kind)
        self.title = try c.decode(String.self, forKey: .title)
        self.bullets = try c.decode([String].self, forKey: .bullets)
        self.detail = try c.decodeIfPresent(String.self, forKey: .detail)
        self.sources = try c.decodeIfPresent([String].self, forKey: .sources) ?? []
        self.links = try c.decodeIfPresent([CardLink].self, forKey: .links) ?? []
        self.visual = try c.decodeIfPresent(CardVisual.self, forKey: .visual)
        self.priority = try c.decodeIfPresent(TipPriority.self, forKey: .priority) ?? .medium
        let createdAt = try c.decode(Date.self, forKey: .createdAt)
        self.createdAt = createdAt
        self.isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        self.isDismissed = try c.decodeIfPresent(Bool.self, forKey: .isDismissed) ?? false
        self.topicKey = try c.decodeIfPresent(String.self, forKey: .topicKey)
        self.revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 1
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        self.isUpdating = try c.decodeIfPresent(Bool.self, forKey: .isUpdating) ?? false
    }
}

public struct PreemptedQuestion: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let question: String
    public let preparedAnswer: String
    public let supportingFacts: [String]
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        question: String,
        preparedAnswer: String,
        supportingFacts: [String] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.question = question
        self.preparedAnswer = preparedAnswer
        self.supportingFacts = supportingFacts
        self.createdAt = createdAt
    }
}

public enum WorkerState: String, Codable, Sendable {
    case running
    case completed
    case failed
}

public struct ResearchWorkerStatus: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let query: String
    public var sourceHint: String
    public let backendName: String
    public var state: WorkerState
    public let startedAt: Date
    public var finishedAt: Date?
    public var summary: String?

    public init(
        id: UUID = UUID(),
        query: String,
        sourceHint: String,
        backendName: String,
        state: WorkerState = .running,
        startedAt: Date = Date(),
        finishedAt: Date? = nil,
        summary: String? = nil
    ) {
        self.id = id
        self.query = query
        self.sourceHint = sourceHint
        self.backendName = backendName
        self.state = state
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.summary = summary
    }
}

public struct CallDossier: Codable, Sendable, Equatable {
    public var meetingTitle: String
    public var attendees: [String]
    public var summary: String
    public var keyFacts: [String]
    public var openCommitments: [String]
    public var likelyTopics: [String]
    public var links: [CardLink]
    public var generatedAt: Date

    public init(
        meetingTitle: String,
        attendees: [String] = [],
        summary: String = "",
        keyFacts: [String] = [],
        openCommitments: [String] = [],
        likelyTopics: [String] = [],
        links: [CardLink] = [],
        generatedAt: Date = Date()
    ) {
        self.meetingTitle = meetingTitle
        self.attendees = attendees
        self.summary = summary
        self.keyFacts = keyFacts
        self.openCommitments = openCommitments
        self.likelyTopics = likelyTopics
        self.links = links
        self.generatedAt = generatedAt
    }
}

public struct DetectedCall: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let appName: String
    public let bundleID: String
    public let pid: pid_t
    public let cameraActive: Bool
    public let micActive: Bool
    public let detectedAt: Date

    public init(
        id: UUID = UUID(),
        appName: String,
        bundleID: String,
        pid: pid_t,
        cameraActive: Bool,
        micActive: Bool,
        detectedAt: Date = Date()
    ) {
        self.id = id
        self.appName = appName
        self.bundleID = bundleID
        self.pid = pid
        self.cameraActive = cameraActive
        self.micActive = micActive
        self.detectedAt = detectedAt
    }
}

public enum AgentBackendChoice: String, Codable, Sendable, CaseIterable, Identifiable {
    case claudeOnly = "claude"
    case codexOnly = "codex"
    case hybridClaudeCodex = "hybrid"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claudeOnly: return "Claude Code (Default)"
        case .codexOnly: return "Codex CLI"
        case .hybridClaudeCodex: return "Hybrid (Claude Fast + Codex Deep)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .claudeOnly: return "Claude"
        case .codexOnly: return "Codex"
        case .hybridClaudeCodex: return "Claude + Codex"
        }
    }
}

public enum ClaudeSpeed: String, Codable, Sendable, CaseIterable {
    case cliDefault
    case standard
    case fast

    public static func supportsFastMode(model: String?) -> Bool {
        switch model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "opus", "best", "claude-opus-5-5", "claude-opus-5", "fable", "claude-fable-5-2":
            return true
        default:
            return false
        }
    }
}

public enum ClaudeThinkingLevel: String, Codable, Sendable, CaseIterable {
    case cueDefault
    case cliDefault
    case low
    case medium
    case high
    case xhigh
    case max

    public var displayName: String {
        switch self {
        case .cueDefault: return "Cue Default"
        case .cliDefault: return "CLI Default"
        case .xhigh: return "Extra High"
        default: return rawValue.capitalized
        }
    }
}

public enum CodexSpeed: String, Codable, Sendable, CaseIterable {
    case cliDefault
    case standard = "default"
    case fast
    case ultrafast
}

public enum CodexThinkingLevel: String, Codable, Sendable {
    case cliDefault
    case none
    case minimal
    case low
    case medium
    case high
    case xhigh
    case max
    case ultra

    public var displayName: String {
        switch self {
        case .cliDefault: return "CLI Default"
        case .none: return "None"
        case .minimal: return "Minimal"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "Extra High"
        case .max: return "Max"
        case .ultra: return "Ultra"
        }
    }
}

public struct PostCallReport: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let title: String
    public let startedAt: Date
    public let endedAt: Date
    public let summary: String
    public let keyDecisions: [String]
    public let actionItems: [String]
    public let markdownPath: String
    public var syncedWithAgent: Bool
    public var syncOutput: String?
    public let autoEndReasonLabel: String?
    public var memoryUpdated: Bool
    public var memoryChanges: [String]
    public var canUndoMemory: Bool
    public var memoryUndone: Bool

    public init(
        id: UUID = UUID(),
        title: String,
        startedAt: Date,
        endedAt: Date,
        summary: String,
        keyDecisions: [String] = [],
        actionItems: [String] = [],
        markdownPath: String,
        syncedWithAgent: Bool = false,
        syncOutput: String? = nil,
        autoEndReasonLabel: String? = nil,
        memoryUpdated: Bool = false,
        memoryChanges: [String] = [],
        canUndoMemory: Bool = false,
        memoryUndone: Bool = false
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.summary = summary
        self.keyDecisions = keyDecisions
        self.actionItems = actionItems
        self.markdownPath = markdownPath
        self.syncedWithAgent = syncedWithAgent
        self.syncOutput = syncOutput
        self.autoEndReasonLabel = autoEndReasonLabel
        self.memoryUpdated = memoryUpdated
        self.memoryChanges = memoryChanges
        self.canUndoMemory = canUndoMemory
        self.memoryUndone = memoryUndone
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.title = try c.decode(String.self, forKey: .title)
        self.startedAt = try c.decode(Date.self, forKey: .startedAt)
        self.endedAt = try c.decode(Date.self, forKey: .endedAt)
        self.summary = try c.decode(String.self, forKey: .summary)
        self.keyDecisions = try c.decodeIfPresent([String].self, forKey: .keyDecisions) ?? []
        self.actionItems = try c.decodeIfPresent([String].self, forKey: .actionItems) ?? []
        self.markdownPath = try c.decode(String.self, forKey: .markdownPath)
        self.syncedWithAgent = try c.decodeIfPresent(Bool.self, forKey: .syncedWithAgent) ?? false
        self.syncOutput = try c.decodeIfPresent(String.self, forKey: .syncOutput)
        self.autoEndReasonLabel = try c.decodeIfPresent(String.self, forKey: .autoEndReasonLabel)
        self.memoryUpdated = try c.decodeIfPresent(Bool.self, forKey: .memoryUpdated) ?? false
        self.memoryChanges = try c.decodeIfPresent([String].self, forKey: .memoryChanges) ?? []
        self.canUndoMemory = try c.decodeIfPresent(Bool.self, forKey: .canUndoMemory) ?? false
        self.memoryUndone = try c.decodeIfPresent(Bool.self, forKey: .memoryUndone) ?? false
    }
}

public struct AppSettings: Codable, Sendable, Equatable {
    public static let currentSettingsVersion = 3

    public var settingsVersion: Int
    public var backendChoice: AgentBackendChoice
    public var claudeCLIPath: String
    public var codexCLIPath: String
    public var speechModelID = SpeechModel.appleID
    public var claudeFastModel: String
    public var claudeDeepModel: String
    public var claudeSpeed: ClaudeSpeed
    public var claudeThinkingLevel: ClaudeThinkingLevel
    public var codexModel: String
    public var codexSpeed: CodexSpeed
    public var codexThinkingLevel: CodexThinkingLevel
    public var stealthModeEnabled: Bool
    public var autoDetectCalls: Bool
    /// When enabled, automatically stops listening and exports notes after the active call ends or goes quiet.
    public var autoEndCalls: Bool
    public var autoCheckForUpdates: Bool
    public var allowWebSearch: Bool
    /// When enabled, reads active macOS Calendar meetings via EventKit for instant call titles,
    /// attendee vocabulary, and faster pre-call briefs.
    public var useAppleCalendar: Bool
    public var useOnDeviceExtractor: Bool
    /// When enabled, writes full LLM system prompts, contexts, tool inputs/outputs, and raw responses
    /// to owner-only (`0600`) per-session JSONL files under `~/Library/Logs/Cue/sessions/` for debugging.
    public var logLLMPrompts: Bool
    public var coachIntervalSeconds: Double
    public var preemptIntervalSeconds: Double
    public var maxConcurrentWorkers: Int
    public var exportDirectory: String
    public var workingDirectory: String
    public var userDisplayName: String
    /// Brief local profile of the user's role, company, and current focus injected into live-call
    /// agents so they stay grounded from second 0.
    public var userContext: String
    /// User-customizable prompt instructions telling the CLI agent how to use their installed skills, notes, calendar, CRM, and local files.
    public var researchInstructions: String
    /// Optional prompt run on demand after a call ends (e.g. to sync the saved Markdown report into the user's preferred CRM or notes skill).
    public var postCallSyncPrompt: String
    /// Comma- or newline-separated custom vocabulary (names, companies, acronyms, technical terms)
    /// used to bias live on-device speech recognition and provide spelling hints.
    public var customVocabulary: String
    /// When enabled, Cue hydrates relevant local Markdown memory files before/during calls.
    public var memoryEnabled: Bool
    /// When enabled, Cue automatically extracts durable learnings into Markdown memory after each call.
    public var autoUpdateMemory: Bool
    /// Local folder storing `MEMORY.md`, `vocabulary.md`, and `people/`, `orgs/`, `topics/` Markdown files.
    public var memoryDirectory: String
    /// Number of recorded calls between automatic deterministic memory compactions (clamped to 3...100).
    public var memoryCompactionIntervalCalls: Int

    public static var defaultMemoryDirectory: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/Documents/Cue Calls/Memory"
    }

    public static let defaultResearchInstructions = """
    Use whatever local skills, MCP tools, CLI utilities, and workspace files are already available in your environment to gather real context for the user:
    - Check calendar events around the current time to identify the meeting title, attendees, and agenda.
    - Search personal notes, CRMs, email threads, docs, past sessions, and local files relevant to the attendees or topics discussed.
    - Strictly READ-ONLY during a live call: never send messages/emails, edit files, or mutate databases.
    """

    public static let defaultPostCallSyncPrompt = """
    Review the saved call summary and transcript file below. Using any personal notes, CRM, or knowledge-base skills installed in your environment, record this call and its action items cleanly (avoiding duplicates). Report concisely what was saved.
    """

    public static var `default`: AppSettings {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fullName = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        let firstName = fullName.split(separator: " ").first.map(String.init) ?? "You"
        return AppSettings(
            backendChoice: .claudeOnly,
            claudeCLIPath: "",
            codexCLIPath: "",
            claudeFastModel: "claude-haiku-4-5",
            claudeDeepModel: "sonnet",
            codexModel: "",
            stealthModeEnabled: true,
            autoDetectCalls: true,
            autoEndCalls: true,
            autoCheckForUpdates: true,
            allowWebSearch: true,
            useAppleCalendar: true,
            useOnDeviceExtractor: false,
            logLLMPrompts: false,
            coachIntervalSeconds: 3,
            preemptIntervalSeconds: 45,
            maxConcurrentWorkers: 3,
            exportDirectory: "\(home)/Documents/Cue Calls",
            workingDirectory: home,
            userDisplayName: firstName,
            userContext: "",
            researchInstructions: defaultResearchInstructions,
            postCallSyncPrompt: defaultPostCallSyncPrompt,
            customVocabulary: "",
            memoryEnabled: true,
            autoUpdateMemory: true,
            memoryDirectory: "\(home)/Documents/Cue Calls/Memory",
            memoryCompactionIntervalCalls: 10,
            settingsVersion: currentSettingsVersion
        )
    }

    public init(
        backendChoice: AgentBackendChoice,
        claudeCLIPath: String = "",
        codexCLIPath: String = "",
        claudeFastModel: String,
        claudeDeepModel: String,
        claudeSpeed: ClaudeSpeed = .cliDefault,
        claudeThinkingLevel: ClaudeThinkingLevel = .cueDefault,
        codexModel: String,
        codexSpeed: CodexSpeed = .cliDefault,
        codexThinkingLevel: CodexThinkingLevel = .cliDefault,
        stealthModeEnabled: Bool,
        autoDetectCalls: Bool,
        autoEndCalls: Bool = true,
        autoCheckForUpdates: Bool = true,
        allowWebSearch: Bool = true,
        useAppleCalendar: Bool = true,
        useOnDeviceExtractor: Bool = false,
        logLLMPrompts: Bool = false,
        coachIntervalSeconds: Double,
        preemptIntervalSeconds: Double,
        maxConcurrentWorkers: Int,
        exportDirectory: String,
        workingDirectory: String,
        userDisplayName: String,
        userContext: String = "",
        researchInstructions: String = AppSettings.defaultResearchInstructions,
        postCallSyncPrompt: String = AppSettings.defaultPostCallSyncPrompt,
        customVocabulary: String = "",
        memoryEnabled: Bool = true,
        autoUpdateMemory: Bool = true,
        memoryDirectory: String = AppSettings.defaultMemoryDirectory,
        memoryCompactionIntervalCalls: Int = 10,
        settingsVersion: Int = AppSettings.currentSettingsVersion
    ) {
        self.settingsVersion = settingsVersion
        self.backendChoice = backendChoice
        self.claudeCLIPath = claudeCLIPath
        self.codexCLIPath = codexCLIPath
        self.claudeFastModel = claudeFastModel
        self.claudeDeepModel = claudeDeepModel
        self.claudeSpeed = claudeSpeed
        self.claudeThinkingLevel = claudeThinkingLevel
        self.codexModel = codexModel
        self.codexSpeed = codexSpeed
        self.codexThinkingLevel = codexThinkingLevel
        self.stealthModeEnabled = stealthModeEnabled
        self.autoDetectCalls = autoDetectCalls
        self.autoEndCalls = autoEndCalls
        self.autoCheckForUpdates = autoCheckForUpdates
        self.allowWebSearch = allowWebSearch
        self.useAppleCalendar = useAppleCalendar
        self.useOnDeviceExtractor = useOnDeviceExtractor
        self.logLLMPrompts = logLLMPrompts
        self.coachIntervalSeconds = coachIntervalSeconds.isFinite ? max(2, coachIntervalSeconds) : 3
        self.preemptIntervalSeconds = preemptIntervalSeconds.isFinite ? max(20, preemptIntervalSeconds) : 45
        self.maxConcurrentWorkers = max(1, min(5, maxConcurrentWorkers))
        self.exportDirectory = exportDirectory
        self.workingDirectory = workingDirectory
        self.userDisplayName = userDisplayName
        self.userContext = userContext
        self.researchInstructions = researchInstructions
        self.postCallSyncPrompt = postCallSyncPrompt
        self.customVocabulary = customVocabulary
        self.memoryEnabled = memoryEnabled
        self.autoUpdateMemory = autoUpdateMemory
        let trimmedMemoryDir = memoryDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        self.memoryDirectory = trimmedMemoryDir.isEmpty ? Self.defaultMemoryDirectory : trimmedMemoryDir
        self.memoryCompactionIntervalCalls = max(3, min(100, memoryCompactionIntervalCalls))
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings.default
        if let modelID = try c.decodeIfPresent(String.self, forKey: .speechModelID),
           SpeechModel.catalog.contains(where: { $0.id == modelID }) {
            self.speechModelID = modelID
        }
        self.settingsVersion = try c.decodeIfPresent(Int.self, forKey: .settingsVersion) ?? 1
        self.backendChoice = try c.decodeIfPresent(AgentBackendChoice.self, forKey: .backendChoice) ?? d.backendChoice
        self.claudeCLIPath = try c.decodeIfPresent(String.self, forKey: .claudeCLIPath) ?? d.claudeCLIPath
        self.codexCLIPath = try c.decodeIfPresent(String.self, forKey: .codexCLIPath) ?? d.codexCLIPath
        self.claudeFastModel = try c.decodeIfPresent(String.self, forKey: .claudeFastModel) ?? d.claudeFastModel
        self.claudeDeepModel = try c.decodeIfPresent(String.self, forKey: .claudeDeepModel) ?? d.claudeDeepModel
        self.claudeSpeed = try c.decodeIfPresent(String.self, forKey: .claudeSpeed)
            .flatMap(ClaudeSpeed.init(rawValue:)) ?? d.claudeSpeed
        self.claudeThinkingLevel = try c.decodeIfPresent(String.self, forKey: .claudeThinkingLevel)
            .flatMap(ClaudeThinkingLevel.init(rawValue:)) ?? d.claudeThinkingLevel
        self.codexModel = try c.decodeIfPresent(String.self, forKey: .codexModel) ?? d.codexModel
        self.codexSpeed = try c.decodeIfPresent(String.self, forKey: .codexSpeed)
            .flatMap(CodexSpeed.init(rawValue:)) ?? d.codexSpeed
        self.codexThinkingLevel = try c.decodeIfPresent(String.self, forKey: .codexThinkingLevel)
            .flatMap(CodexThinkingLevel.init(rawValue:)) ?? d.codexThinkingLevel
        self.stealthModeEnabled = try c.decodeIfPresent(Bool.self, forKey: .stealthModeEnabled) ?? d.stealthModeEnabled
        self.autoDetectCalls = try c.decodeIfPresent(Bool.self, forKey: .autoDetectCalls) ?? d.autoDetectCalls
        self.autoEndCalls = try c.decodeIfPresent(Bool.self, forKey: .autoEndCalls) ?? true
        self.autoCheckForUpdates = try c.decodeIfPresent(Bool.self, forKey: .autoCheckForUpdates) ?? true
        self.allowWebSearch = try c.decodeIfPresent(Bool.self, forKey: .allowWebSearch) ?? d.allowWebSearch
        self.useAppleCalendar = try c.decodeIfPresent(Bool.self, forKey: .useAppleCalendar) ?? true
        self.useOnDeviceExtractor = try c.decodeIfPresent(Bool.self, forKey: .useOnDeviceExtractor) ?? false
        self.logLLMPrompts = try c.decodeIfPresent(Bool.self, forKey: .logLLMPrompts) ?? false
        let rawCoach = try c.decodeIfPresent(Double.self, forKey: .coachIntervalSeconds) ?? d.coachIntervalSeconds
        self.coachIntervalSeconds = rawCoach.isFinite ? max(2, rawCoach) : d.coachIntervalSeconds
        let rawPreempt = try c.decodeIfPresent(Double.self, forKey: .preemptIntervalSeconds) ?? d.preemptIntervalSeconds
        self.preemptIntervalSeconds = rawPreempt.isFinite ? max(20, rawPreempt) : d.preemptIntervalSeconds
        self.maxConcurrentWorkers = max(1, min(5, try c.decodeIfPresent(Int.self, forKey: .maxConcurrentWorkers) ?? d.maxConcurrentWorkers))
        self.exportDirectory = try c.decodeIfPresent(String.self, forKey: .exportDirectory) ?? d.exportDirectory
        self.workingDirectory = try c.decodeIfPresent(String.self, forKey: .workingDirectory) ?? d.workingDirectory
        self.userDisplayName = try c.decodeIfPresent(String.self, forKey: .userDisplayName) ?? d.userDisplayName
        self.userContext = try c.decodeIfPresent(String.self, forKey: .userContext) ?? ""
        self.researchInstructions = try c.decodeIfPresent(String.self, forKey: .researchInstructions) ?? d.researchInstructions
        self.postCallSyncPrompt = try c.decodeIfPresent(String.self, forKey: .postCallSyncPrompt) ?? d.postCallSyncPrompt
        self.customVocabulary = try c.decodeIfPresent(String.self, forKey: .customVocabulary) ?? ""
        self.memoryEnabled = try c.decodeIfPresent(Bool.self, forKey: .memoryEnabled) ?? d.memoryEnabled
        // Upgraded installs missing `autoUpdateMemory` default to off (opt-in) so existing users
        // are not surprised by an extra deep-model pass or automatic writes to ~/Documents;
        // brand-new installs still get `AppSettings.default.autoUpdateMemory == true`.
        self.autoUpdateMemory = try c.decodeIfPresent(Bool.self, forKey: .autoUpdateMemory) ?? false
        let rawMemoryDir = try c.decodeIfPresent(String.self, forKey: .memoryDirectory)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.memoryDirectory = (rawMemoryDir?.isEmpty == false) ? rawMemoryDir! : d.memoryDirectory
        let rawCompactionInterval = try c.decodeIfPresent(Int.self, forKey: .memoryCompactionIntervalCalls) ?? d.memoryCompactionIntervalCalls
        self.memoryCompactionIntervalCalls = max(3, min(100, rawCompactionInterval))
    }
}
