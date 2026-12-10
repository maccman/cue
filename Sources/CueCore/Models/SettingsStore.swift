import Foundation
import Observation

@MainActor
@Observable
public final class SettingsStore {
    public static let storageKey = "com.cueapp.Cue.settings.v1"
    public static let corruptedBackupKey = "com.cueapp.Cue.settings.v1.corrupted_backup"

    @ObservationIgnored private let userDefaults: UserDefaults

    /// Indicates whether the store recovered from corrupted persisted settings on initialization.
    public private(set) var didRecoverFromCorruption: Bool = false

    public var settings: AppSettings {
        didSet {
            if settings != oldValue {
                if userDefaults === UserDefaults.standard {
                    CueLogger.shared.setLLMTraceEnabled(settings.logLLMPrompts)
                }
                save()
            }
        }
    }

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        if let data = userDefaults.data(forKey: Self.storageKey) {
            do {
                let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
                let (migrated, didMigrate) = Self.migrateIfNeeded(decoded)
                self.settings = migrated
                if didMigrate {
                    save()
                }
            } catch {
                CueLogger.shared.warn(
                    "settings",
                    "Corrupted settings JSON (\(data.count) bytes): \(error.localizedDescription). Backing up to \(Self.corruptedBackupKey) and resetting to defaults."
                )
                userDefaults.set(data, forKey: Self.corruptedBackupKey)
                self.didRecoverFromCorruption = true
                self.settings = .default
                save()
            }
        } else if userDefaults.object(forKey: Self.storageKey) != nil {
            CueLogger.shared.warn(
                "settings",
                "Unexpected non-Data value stored at \(Self.storageKey); resetting to defaults."
            )
            self.didRecoverFromCorruption = true
            self.settings = .default
            save()
        } else {
            self.settings = .default
        }
        if userDefaults === UserDefaults.standard {
            CueLogger.shared.setLLMTraceEnabled(self.settings.logLLMPrompts)
        }
    }

    /// Migrates legacy settings once per schema bump while strictly preserving user customizations
    /// (prompts, vocabulary, folders, display name, backend choice, and non-default tuning):
    /// - v1 → v2: upgrades legacy slow default model/intervals to fast defaults.
    /// - v2 → v3: switches default router from on-device Tier-0 extractor to warm Claude Haiku (`useOnDeviceExtractor = false`).
    nonisolated public static func migrateIfNeeded(_ settings: AppSettings) -> (settings: AppSettings, didMigrate: Bool) {
        guard settings.settingsVersion < AppSettings.currentSettingsVersion else {
            return (settings, false)
        }
        var migrated = settings
        if settings.settingsVersion < 2 {
            if migrated.claudeFastModel == "sonnet" {
                migrated.claudeFastModel = "claude-haiku-4-5"
            }
            if migrated.coachIntervalSeconds == 10 {
                migrated.coachIntervalSeconds = 3
            }
            if migrated.preemptIntervalSeconds == 60 {
                migrated.preemptIntervalSeconds = 45
            }
        }
        if settings.settingsVersion < 3 {
            migrated.useOnDeviceExtractor = false
        }
        migrated.settingsVersion = AppSettings.currentSettingsVersion
        return (migrated, true)
    }

    public func resetAdvancedToDefaults() {
        let defaults = AppSettings.default
        var updated = settings
        updated.claudeCLIPath = defaults.claudeCLIPath
        updated.codexCLIPath = defaults.codexCLIPath
        updated.useOnDeviceExtractor = defaults.useOnDeviceExtractor
        updated.logLLMPrompts = defaults.logLLMPrompts
        updated.coachIntervalSeconds = defaults.coachIntervalSeconds
        updated.preemptIntervalSeconds = defaults.preemptIntervalSeconds
        updated.maxConcurrentWorkers = defaults.maxConcurrentWorkers
        updated.memoryCompactionIntervalCalls = defaults.memoryCompactionIntervalCalls
        updated.settingsVersion = AppSettings.currentSettingsVersion
        settings = updated
    }

    public func resetPromptsToDefaults() {
        var updated = settings
        updated.researchInstructions = AppSettings.defaultResearchInstructions
        updated.postCallSyncPrompt = AppSettings.defaultPostCallSyncPrompt
        settings = updated
    }

    private func save() {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(settings)
            userDefaults.set(data, forKey: Self.storageKey)
        } catch {
            CueLogger.shared.error("settings", "Failed to persist settings: \(error.localizedDescription)")
        }
    }
}

/// Pure, `Sendable` helper for parsing user-configured custom vocabulary and extracting
/// high-signal proper nouns (attendee names, organizations, meeting entities) from a `CallDossier`
/// for live speech recognition biasing and agent spelling hints.
public enum VocabularyHelper: Sendable {
    public static let defaultLimit = 100

    private static let rawDelimiters = CharacterSet.newlines.union(CharacterSet(charactersIn: ","))

    private static let genericAttendeeTokens: Set<String> = [
        "you", "me", "guest", "guests", "host", "hosts", "remote", "speaker",
        "attendee", "attendees", "unknown", "team", "all", "everyone", "others"
    ]

    private static let genericRoleWords: Set<String> = [
        "ceo", "cto", "cfo", "coo", "cmo", "cpo", "cio", "ciso", "vp", "svp", "evp", "avp",
        "founder", "co-founder", "cofounder", "partner", "managing", "general", "director",
        "head", "lead", "senior", "staff", "principal", "chief", "officer", "executive",
        "engineer", "engineering", "developer", "architect", "product", "design", "designer",
        "sales", "marketing", "growth", "operations", "ops", "finance", "legal", "counsel",
        "manager", "pm", "em", "advisor", "investor", "analyst", "associate", "president",
        "chair", "chairman", "board", "member", "recruiter", "people", "hr",
        "guest", "host", "you", "remote", "attendee", "unknown",
        "of", "at", "in", "for", "the", "and", "&"
    ]

    private static let genericMeetingWords: Set<String> = [
        "live", "call", "calls", "meeting", "meetings", "sync", "syncs",
        "weekly", "biweekly", "monthly", "daily", "quarterly", "annual",
        "review", "reviews", "check-in", "checkin", "catch-up", "catchup", "catch", "up",
        "intro", "introduction", "debrief", "standup", "stand-up", "1:1", "1-1", "1on1",
        "chat", "with", "and", "for", "of", "on", "in", "to", "about", "the", "a", "an",
        "re", "fw", "fwd", "discussion", "planning", "plan", "update", "updates",
        "session", "follow-up", "followup", "follow", "demo", "product", "team",
        "project", "partnership", "onboarding", "diligence", "kickoff", "kick-off",
        "all-hands", "all", "hands", "retro", "retrospective", "touchpoint", "touchbase",
        "quick", "brief", "briefing", "q1", "q2", "q3", "q4", "h1", "h2", "fy",
        "fy24", "fy25", "fy26", "fy27", "fy28", "x", "vs", "&"
    ]

    /// Splits comma- or newline-separated terms, normalizes whitespace, drops empty entries,
    /// deduplicates case-insensitively while preserving original casing, and caps at `limit`.
    public static func parse(_ raw: String, limit: Int = defaultLimit) -> [String] {
        guard limit > 0 else { return [] }
        let pieces = raw.components(separatedBy: rawDelimiters)
        return normalize(pieces, limit: limit)
    }

    /// Normalizes, deduplicates (case-insensitively, preserving first-seen casing), and caps an array of terms.
    public static func normalize(_ terms: [String], limit: Int = defaultLimit) -> [String] {
        guard limit > 0 else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(min(terms.count, limit))

        for raw in terms {
            let cleaned = collapseWhitespace(raw)
            guard !cleaned.isEmpty else { continue }
            let key = cleaned.lowercased()
            if seen.insert(key).inserted {
                result.append(cleaned)
                if result.count >= limit {
                    break
                }
            }
        }
        return result
    }

    /// Extracts focused proper-noun candidates (attendee names, organizations, and non-generic
    /// meeting title entities) from an optional `CallDossier` without polluting context with prose filler.
    public static func extractTerms(from dossier: CallDossier?) -> [String] {
        guard let dossier else { return [] }
        var candidates: [String] = []

        for attendee in dossier.attendees {
            candidates.append(contentsOf: extractAttendeeTerms(attendee))
        }
        candidates.append(contentsOf: extractMeetingTitleTerms(dossier.meetingTitle))

        return normalize(candidates, limit: defaultLimit)
    }

    /// Merges explicit user custom vocabulary (highest priority, preserving user casing) with
    /// extracted terms from an optional `CallDossier`, deduplicated and capped cleanly at `limit`.
    public static func mergeVocabulary(
        custom: String,
        dossier: CallDossier?,
        limit: Int = defaultLimit
    ) -> [String] {
        guard limit > 0 else { return [] }
        let userTerms = parse(custom, limit: limit)
        let dossierTerms = extractTerms(from: dossier)
        return normalize(userTerms + dossierTerms, limit: limit)
    }

    // MARK: - Private Extraction Helpers

    private static func extractAttendeeTerms(_ raw: String) -> [String] {
        // Strip bracketed email addresses like "<user@example.com>"
        let withoutAngleEmails = raw.replacingOccurrences(
            of: #"<[^<>@]*@[^<>]*>"#,
            with: "",
            options: .regularExpression
        )
        let trimmed = collapseWhitespace(withoutAngleEmails)
        guard !trimmed.isEmpty else { return [] }

        // Separate parentheticals, e.g. "Priya Nair (VP Product, Acme Corp)"
        var primaryText = trimmed
        var secondaryChunks: [String] = []

        if let openIdx = trimmed.firstIndex(of: "("),
           let closeIdx = trimmed[openIdx...].firstIndex(of: ")") {
            primaryText = collapseWhitespace(String(trimmed[..<openIdx]))
            let inside = String(trimmed[trimmed.index(after: openIdx)..<closeIdx])
            secondaryChunks.append(contentsOf: splitAttendeeMetadata(inside))
            let trailing = collapseWhitespace(String(trimmed[trimmed.index(after: closeIdx)...]))
            if !trailing.isEmpty {
                secondaryChunks.append(contentsOf: splitAttendeeMetadata(trailing))
            }
        }

        // Split primary text if it uses inline separators like "Name - Role at Org" or "Name, Org"
        let primaryParts = splitAttendeeMetadata(primaryText)
        var results: [String] = []

        if let nameCandidate = primaryParts.first {
            let cleaned = stripEdgePunctuation(nameCandidate)
            if isValidAttendeeEntity(cleaned, isPrimaryName: true) {
                results.append(cleaned)
            }
        }
        for extra in primaryParts.dropFirst() + secondaryChunks {
            let cleaned = stripEdgePunctuation(extra)
            if isValidAttendeeEntity(cleaned, isPrimaryName: false) {
                results.append(cleaned)
            }
        }

        return results
    }

    private static func splitAttendeeMetadata(_ text: String) -> [String] {
        var chunks = [text]
        let separators = [" — ", " – ", " - ", " | ", ", ", " / ", " @ ", " at ", " AT "]
        for sep in separators {
            chunks = chunks.flatMap { $0.components(separatedBy: sep) }
        }
        return chunks.map(collapseWhitespace).filter { !$0.isEmpty }
    }

    private static func isValidAttendeeEntity(_ text: String, isPrimaryName: Bool) -> Bool {
        guard text.count >= 2, !text.contains("@") else { return false }
        let words = text.split(separator: " ").map(String.init)
        guard !words.isEmpty, words.count <= 5 else { return false }

        let lowered = text.lowercased()
        if genericAttendeeTokens.contains(lowered) {
            return false
        }

        // Reject pure numbers/punctuation
        guard text.rangeOfCharacter(from: .letters) != nil else { return false }

        if !isPrimaryName {
            let normalizedWords = words.map {
                $0.trimmingCharacters(in: .punctuationCharacters).lowercased()
            }.filter { !$0.isEmpty }
            if normalizedWords.isEmpty || normalizedWords.allSatisfy({ genericRoleWords.contains($0) }) {
                return false
            }
        }
        return true
    }

    private static func extractMeetingTitleTerms(_ title: String) -> [String] {
        let trimmed = collapseWhitespace(title)
        guard !trimmed.isEmpty else { return [] }

        var chunks = [trimmed]
        let delimiters = [" / ", "/", " | ", "|", " — ", " – ", " - ", ": ", "<->", "<>", " + ", ", ", "(", ")"]
        for delim in delimiters {
            chunks = chunks.flatMap { $0.components(separatedBy: delim) }
        }
        let connectorRegex = #"(?i)\s+(?:with|about|vs\.?|and|re|for)\s+"#
        chunks = chunks.flatMap { chunk -> [String] in
            let replaced = chunk.replacingOccurrences(of: connectorRegex, with: "\u{001F}", options: .regularExpression)
            return replaced.components(separatedBy: "\u{001F}")
        }

        var results: [String] = []
        for rawChunk in chunks {
            let words = collapseWhitespace(rawChunk)
                .split(separator: " ")
                .map { stripEdgePunctuation(String($0)) }
                .filter { !$0.isEmpty }

            var start = 0
            var end = words.count
            while start < end && genericMeetingWords.contains(words[start].lowercased()) {
                start += 1
            }
            while end > start && genericMeetingWords.contains(words[end - 1].lowercased()) {
                end -= 1
            }
            guard start < end else { continue }

            let slice = Array(words[start..<end])
            guard slice.count <= 4 else { continue }

            let phrase = slice.joined(separator: " ")
            guard phrase.count >= 2,
                  phrase.rangeOfCharacter(from: .letters) != nil,
                  phrase.rangeOfCharacter(from: .uppercaseLetters) != nil else {
                continue
            }
            if !genericAttendeeTokens.contains(phrase.lowercased()) {
                results.append(phrase)
            }
        }
        return results
    }

    private static func collapseWhitespace(_ string: String) -> String {
        string
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func stripEdgePunctuation(_ string: String) -> String {
        let trimSet = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "\"'“”‘’•*-–—|:;,.()[]{}<>"))
        return string.trimmingCharacters(in: trimSet)
    }
}

extension AppSettings {
    /// Returns normalized, deduplicated custom vocabulary terms configured by the user.
    public func parsedVocabularyTerms(limit: Int = VocabularyHelper.defaultLimit) -> [String] {
        VocabularyHelper.parse(customVocabulary, limit: limit)
    }

    /// Returns user custom vocabulary merged with proper-noun candidates from an optional `CallDossier`.
    public func mergedVocabularyTerms(
        dossier: CallDossier?,
        limit: Int = VocabularyHelper.defaultLimit
    ) -> [String] {
        VocabularyHelper.mergeVocabulary(custom: customVocabulary, dossier: dossier, limit: limit)
    }
}
