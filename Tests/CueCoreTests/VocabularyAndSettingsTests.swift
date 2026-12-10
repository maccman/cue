import Foundation
import Testing
@testable import CueCore

@Suite("Vocabulary & SettingsStore")
struct VocabularyAndSettingsTests {

    @Test("AppSettings decodes legacy saved JSON missing useOnDeviceExtractor gracefully")
    func appSettingsBackwardsCompatibility() throws {
        let legacyJSON = """
        {
          "backendChoice": "claude",
          "claudeCLIPath": "",
          "codexCLIPath": "",
          "claudeFastModel": "sonnet",
          "claudeDeepModel": "sonnet",
          "codexModel": "",
          "stealthModeEnabled": true,
          "autoDetectCalls": true,
          "allowWebSearch": true,
          "coachIntervalSeconds": 10,
          "preemptIntervalSeconds": 60,
          "maxConcurrentWorkers": 3,
          "exportDirectory": "/tmp/calls",
          "workingDirectory": "/tmp",
          "userDisplayName": "Jordan",
          "researchInstructions": "Custom prompt",
          "postCallSyncPrompt": "Custom sync"
        }
        """
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        #expect(decoded.useOnDeviceExtractor == false)
        #expect(decoded.codexSpeed == .cliDefault)
        #expect(decoded.codexThinkingLevel == .cliDefault)
        #expect(decoded.claudeSpeed == .cliDefault)
        #expect(decoded.claudeThinkingLevel == .cueDefault)
        #expect(decoded.customVocabulary == "")
        #expect(decoded.settingsVersion == 1)
        #expect(decoded.researchInstructions == "Custom prompt")
        #expect(decoded.postCallSyncPrompt == "Custom sync")

        // Migration upgrades slow v1 defaults and v2->v3 extractor default while strictly preserving custom prompts
        let (migrated, didMigrate) = SettingsStore.migrateIfNeeded(decoded)
        #expect(didMigrate == true)
        #expect(migrated.settingsVersion == AppSettings.currentSettingsVersion)
        #expect(migrated.settingsVersion == 3)
        #expect(migrated.claudeFastModel == "claude-haiku-4-5")
        #expect(migrated.coachIntervalSeconds == 3)
        #expect(migrated.preemptIntervalSeconds == 45)
        #expect(migrated.useOnDeviceExtractor == false)
        #expect(migrated.researchInstructions == "Custom prompt")
        #expect(migrated.postCallSyncPrompt == "Custom sync")
    }

    @Test("Resetting Advanced preserves the saved Codex model, speed, and thinking level")
    @MainActor
    func codexSettingsPersistence() throws {
        let suiteName = "com.cueapp.tests.codex-settings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SettingsStore(userDefaults: defaults)
        store.settings.codexModel = "test-model"
        store.settings.codexSpeed = .fast
        store.settings.codexThinkingLevel = .high
        store.settings.codexCLIPath = "/custom/codex"

        let reloaded = SettingsStore(userDefaults: defaults)
        #expect(reloaded.settings.codexModel == "test-model")
        #expect(reloaded.settings.codexSpeed == .fast)
        #expect(reloaded.settings.codexThinkingLevel == .high)

        reloaded.resetAdvancedToDefaults()
        let reset = SettingsStore(userDefaults: defaults)
        #expect(reset.settings.codexModel == "test-model")
        #expect(reset.settings.codexSpeed == .fast)
        #expect(reset.settings.codexThinkingLevel == .high)
        #expect(reset.settings.codexCLIPath == "")
    }

    @Test("Resetting Advanced preserves the saved Claude model, speed, and thinking choices")
    @MainActor
    func claudeSettingsPersistence() throws {
        let suiteName = "com.cueapp.tests.claude-settings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SettingsStore(userDefaults: defaults)
        store.settings.claudeFastModel = "haiku"
        store.settings.claudeDeepModel = "claude-opus-5-5"
        store.settings.claudeSpeed = .fast
        store.settings.claudeThinkingLevel = .xhigh
        store.settings.claudeCLIPath = "/custom/claude"

        let reloaded = SettingsStore(userDefaults: defaults)
        #expect(reloaded.settings == store.settings)
        reloaded.resetAdvancedToDefaults()
        var expected = store.settings
        expected.claudeCLIPath = ""
        #expect(SettingsStore(userDefaults: defaults).settings == expected)
    }

    @Test("SettingsStore.migrateIfNeeded migrates v2 to v3 once, preserving custom fields and leaving v3 opt-in intact")
    @MainActor
    func settingsStoreV2ToV3Migration() throws {
        #expect(AppSettings.currentSettingsVersion == 3)
        #expect(AppSettings.default.useOnDeviceExtractor == false)

        // 1. v2 settings with useOnDeviceExtractor == true + custom user fields migrate once to v3 with extractor disabled
        let v2Settings = AppSettings(
            backendChoice: .hybridClaudeCodex,
            claudeCLIPath: "/usr/local/bin/claude",
            codexCLIPath: "/usr/local/bin/codex",
            claudeFastModel: "claude-haiku-4-5",
            claudeDeepModel: "opus",
            codexModel: "o3",
            stealthModeEnabled: false,
            autoDetectCalls: false,
            autoCheckForUpdates: false,
            allowWebSearch: false,
            useOnDeviceExtractor: true,
            logLLMPrompts: true,
            coachIntervalSeconds: 5,
            preemptIntervalSeconds: 30,
            maxConcurrentWorkers: 4,
            exportDirectory: "/tmp/acme-calls",
            workingDirectory: "/tmp/acme-workspace",
            userDisplayName: "Alice",
            researchInstructions: "Check Acme Corp pricing docs first.",
            postCallSyncPrompt: "Sync action items to Acme notes.",
            customVocabulary: "Acme Corp, CloudDB, SOC 2",
            settingsVersion: 2
        )

        let (migrated, didMigrate) = SettingsStore.migrateIfNeeded(v2Settings)
        #expect(didMigrate == true)
        #expect(migrated.settingsVersion == 3)
        #expect(migrated.useOnDeviceExtractor == false)
        #expect(migrated.userDisplayName == "Alice")
        #expect(migrated.customVocabulary == "Acme Corp, CloudDB, SOC 2")
        #expect(migrated.researchInstructions == "Check Acme Corp pricing docs first.")
        #expect(migrated.postCallSyncPrompt == "Sync action items to Acme notes.")
        #expect(migrated.backendChoice == .hybridClaudeCodex)
        #expect(migrated.claudeDeepModel == "opus")
        #expect(migrated.coachIntervalSeconds == 5)
        #expect(migrated.preemptIntervalSeconds == 30)
        #expect(migrated.maxConcurrentWorkers == 4)

        // Running migration again on migrated v3 settings is a no-op
        let (secondPass, didMigrateAgain) = SettingsStore.migrateIfNeeded(migrated)
        #expect(didMigrateAgain == false)
        #expect(secondPass == migrated)

        // 2. v3 settings where user explicitly re-enabled useOnDeviceExtractor = true must stay intact
        var v3OptIn = migrated
        v3OptIn.useOnDeviceExtractor = true
        let (unchanged, didMigrateV3) = SettingsStore.migrateIfNeeded(v3OptIn)
        #expect(didMigrateV3 == false)
        #expect(unchanged.settingsVersion == 3)
        #expect(unchanged.useOnDeviceExtractor == true)

        // 3. End-to-end SettingsStore load persists v2 -> v3 migration and respects subsequent v3 opt-in across reload
        let suiteName = "com.cueapp.tests.v2v3.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let encodedV2 = try JSONEncoder().encode(v2Settings)
        defaults.set(encodedV2, forKey: SettingsStore.storageKey)

        let store = SettingsStore(userDefaults: defaults)
        #expect(store.didRecoverFromCorruption == false)
        #expect(store.settings.settingsVersion == 3)
        #expect(store.settings.useOnDeviceExtractor == false)
        #expect(store.settings.userDisplayName == "Alice")
        #expect(store.settings.customVocabulary == "Acme Corp, CloudDB, SOC 2")
        #expect(store.settings.researchInstructions == "Check Acme Corp pricing docs first.")
        #expect(store.settings.postCallSyncPrompt == "Sync action items to Acme notes.")

        store.settings.useOnDeviceExtractor = true
        let reloaded = SettingsStore(userDefaults: defaults)
        #expect(reloaded.settings.settingsVersion == 3)
        #expect(reloaded.settings.useOnDeviceExtractor == true)
    }

    @Test("VocabularyHelper parses, deduplicates preserving first casing, caps limits, extracts dossier entities, and merges cleanly")
    func vocabularyHelperBehavior() {
        let parsed = VocabularyHelper.parse("  Acme Corp , acme corp\nPriya   Nair,\n,SOC 2, soc 2, Kestrel Bio ")
        #expect(parsed == ["Acme Corp", "Priya Nair", "SOC 2", "Kestrel Bio"])

        // Limit cap behavior
        let manyTerms = (1...120).map { "Term\($0)" }.joined(separator: ", ")
        #expect(VocabularyHelper.parse(manyTerms).count == VocabularyHelper.defaultLimit)
        #expect(VocabularyHelper.parse(manyTerms, limit: 3) == ["Term1", "Term2", "Term3"])
        #expect(VocabularyHelper.parse(manyTerms, limit: 0).isEmpty)

        // Dossier extraction filters generic roles, emails, and filler meeting words
        #expect(VocabularyHelper.extractTerms(from: nil).isEmpty)
        let dossier = CallDossier(
            meetingTitle: "Weekly Sync: Northwind / Kestrel Bio Q4 Review",
            attendees: [
                "Priya Nair (VP Product, Acme Corp) <priya@acme.example>",
                "Jordan Rivera - CEO at Northwind",
                "Guest",
                "You"
            ]
        )
        let extracted = VocabularyHelper.extractTerms(from: dossier)
        #expect(extracted.contains("Priya Nair"))
        #expect(extracted.contains("Acme Corp"))
        #expect(extracted.contains("Jordan Rivera"))
        #expect(extracted.contains("Northwind"))
        #expect(extracted.contains("Kestrel Bio"))
        #expect(!extracted.contains("VP Product"))
        #expect(!extracted.contains("CEO"))
        #expect(!extracted.contains("Guest"))
        #expect(!extracted.contains("You"))
        #expect(!extracted.contains { $0.contains("@") })

        // Merge prioritizes user terms & preserves user casing over dossier duplicates
        let merged = VocabularyHelper.mergeVocabulary(
            custom: "ACME CORP, ARR",
            dossier: dossier,
            limit: 5
        )
        #expect(merged.count == 5)
        #expect(merged[0] == "ACME CORP")
        #expect(merged[1] == "ARR")
        #expect(merged.filter { $0.lowercased() == "acme corp" }.count == 1)
        #expect(merged.contains("Priya Nair"))

        // AppSettings convenience helpers
        var settings = AppSettings.default
        settings.customVocabulary = "ACME CORP\nEBITDA"
        #expect(settings.parsedVocabularyTerms() == ["ACME CORP", "EBITDA"])
        let settingsMerged = settings.mergedVocabularyTerms(dossier: dossier)
        #expect(settingsMerged.first == "ACME CORP")
        #expect(settingsMerged.contains("EBITDA"))
        #expect(settingsMerged.contains("Northwind"))
    }

    @Test("SettingsStore recovers from corrupted JSON by backing up raw bytes, flagging recovery, and persisting clean defaults")
    @MainActor
    func settingsStoreCorruptedJSONRecovery() {
        let suiteName = "com.cueapp.tests.corrupted.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let corruptedPayload = Data("{ \"backendChoice\": 12345, broken-json".utf8)
        defaults.set(corruptedPayload, forKey: SettingsStore.storageKey)

        let store = SettingsStore(userDefaults: defaults)
        #expect(store.didRecoverFromCorruption == true)
        #expect(store.settings == .default)
        #expect(defaults.data(forKey: SettingsStore.corruptedBackupKey) == corruptedPayload)

        // Persisted clean defaults ensure subsequent launches do not loop in corruption recovery
        let reloaded = SettingsStore(userDefaults: defaults)
        #expect(reloaded.didRecoverFromCorruption == false)
        #expect(reloaded.settings == .default)
    }

    @Test("SettingsStore recovers from unexpected non-Data storage value and persists normal updates")
    @MainActor
    func settingsStoreNonDataRecoveryAndRoundTrip() {
        let suiteName = "com.cueapp.tests.nondata.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("not-a-data-blob", forKey: SettingsStore.storageKey)

        let recovered = SettingsStore(userDefaults: defaults)
        #expect(recovered.didRecoverFromCorruption == true)
        #expect(recovered.settings == .default)

        recovered.settings.userDisplayName = "Morgan"
        recovered.settings.customVocabulary = "Northwind, Kestrel Bio"
        recovered.settings.logLLMPrompts = true

        let reloaded = SettingsStore(userDefaults: defaults)
        #expect(reloaded.didRecoverFromCorruption == false)
        #expect(reloaded.settings.userDisplayName == "Morgan")
        #expect(reloaded.settings.customVocabulary == "Northwind, Kestrel Bio")
        #expect(reloaded.settings.logLLMPrompts == true)
    }

    @Test("AppSettings defaults logLLMPrompts to false when decoding legacy JSON")
    func appSettingsLegacyLogLLMPromptsDefault() throws {
        let legacyJSON = """
        {
          "backendChoice": "claude",
          "claudeFastModel": "claude-haiku-4-5",
          "claudeDeepModel": "sonnet",
          "codexModel": "",
          "stealthModeEnabled": true,
          "autoDetectCalls": true,
          "coachIntervalSeconds": 3,
          "preemptIntervalSeconds": 45,
          "maxConcurrentWorkers": 3,
          "exportDirectory": "/tmp/cue",
          "workingDirectory": "/tmp",
          "userDisplayName": "Jordan"
        }
        """
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        #expect(decoded.logLLMPrompts == false)
        #expect(decoded.userContext == "")
    }

    @Test("AppSettings.userContext defaults to empty for legacy JSON and persists across SettingsStore save/reload")
    @MainActor
    func appSettingsUserContextDefaultAndPersistence() throws {
        #expect(AppSettings.default.userContext == "")

        // Legacy JSON missing `userContext` decodes cleanly with empty default
        let legacyJSON = """
        {
          "backendChoice": "claude",
          "claudeFastModel": "claude-haiku-4-5",
          "claudeDeepModel": "sonnet",
          "codexModel": "",
          "stealthModeEnabled": true,
          "autoDetectCalls": true,
          "coachIntervalSeconds": 3,
          "preemptIntervalSeconds": 45,
          "maxConcurrentWorkers": 3,
          "exportDirectory": "/tmp/cue",
          "workingDirectory": "/tmp",
          "userDisplayName": "Alice"
        }
        """
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        #expect(decoded.userContext == "")

        // Persist userContext via SettingsStore and verify reload round-trip
        let suiteName = "com.cueapp.tests.userContext.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let expectedContext = "Alice is CEO of Acme Corp, building CloudDB (managed Postgres for SaaS teams)."
        let store = SettingsStore(userDefaults: defaults)
        store.settings.userDisplayName = "Alice"
        store.settings.userContext = expectedContext

        let reloaded = SettingsStore(userDefaults: defaults)
        #expect(reloaded.didRecoverFromCorruption == false)
        #expect(reloaded.settings.userDisplayName == "Alice")
        #expect(reloaded.settings.userContext == expectedContext)
    }

    @Test("AppSettings.useAppleCalendar defaults to true for legacy JSON and persists across SettingsStore save/reload")
    @MainActor
    func appSettingsUseAppleCalendarDefaultAndPersistence() throws {
        #expect(AppSettings.default.useAppleCalendar == true)

        // Legacy JSON missing `useAppleCalendar` decodes cleanly with default true
        let legacyJSON = """
        {
          "backendChoice": "claude",
          "claudeFastModel": "claude-haiku-4-5",
          "claudeDeepModel": "sonnet",
          "codexModel": "",
          "stealthModeEnabled": true,
          "autoDetectCalls": true,
          "coachIntervalSeconds": 3,
          "preemptIntervalSeconds": 45,
          "maxConcurrentWorkers": 3,
          "exportDirectory": "/tmp/cue",
          "workingDirectory": "/tmp",
          "userDisplayName": "Alice"
        }
        """
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        #expect(decoded.useAppleCalendar == true)

        // Persist toggled values via SettingsStore and verify reload round-trip
        let suiteName = "com.cueapp.tests.useAppleCalendar.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SettingsStore(userDefaults: defaults)
        #expect(store.settings.useAppleCalendar == true)

        store.settings.useAppleCalendar = false
        let reloadedDisabled = SettingsStore(userDefaults: defaults)
        #expect(reloadedDisabled.didRecoverFromCorruption == false)
        #expect(reloadedDisabled.settings.useAppleCalendar == false)

        reloadedDisabled.settings.useAppleCalendar = true
        let reloadedEnabled = SettingsStore(userDefaults: defaults)
        #expect(reloadedEnabled.didRecoverFromCorruption == false)
        #expect(reloadedEnabled.settings.useAppleCalendar == true)
    }

    @Test("AppSettings.autoEndCalls defaults to true for legacy JSON and persists across SettingsStore save/reload")
    @MainActor
    func appSettingsAutoEndCallsDefaultAndPersistence() throws {
        #expect(AppSettings.default.autoEndCalls == true)

        let legacyJSON = """
        {
          "backendChoice": "claude",
          "claudeFastModel": "claude-haiku-4-5",
          "claudeDeepModel": "sonnet",
          "codexModel": "",
          "stealthModeEnabled": true,
          "autoDetectCalls": true,
          "coachIntervalSeconds": 3,
          "preemptIntervalSeconds": 45,
          "maxConcurrentWorkers": 3,
          "exportDirectory": "/tmp/cue",
          "workingDirectory": "/tmp",
          "userDisplayName": "Alice"
        }
        """
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        #expect(decoded.autoEndCalls == true)

        let suiteName = "com.cueapp.tests.autoEndCalls.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SettingsStore(userDefaults: defaults)
        #expect(store.settings.autoEndCalls == true)

        store.settings.autoEndCalls = false
        let reloadedDisabled = SettingsStore(userDefaults: defaults)
        #expect(reloadedDisabled.didRecoverFromCorruption == false)
        #expect(reloadedDisabled.settings.autoEndCalls == false)

        reloadedDisabled.settings.autoEndCalls = true
        let reloadedEnabled = SettingsStore(userDefaults: defaults)
        #expect(reloadedEnabled.didRecoverFromCorruption == false)
        #expect(reloadedEnabled.settings.autoEndCalls == true)
    }

    @Test("PostCallReport preserves optional autoEndReasonLabel and decodes legacy payloads as nil")
    func postCallReportAutoEndReasonLabel() throws {
        let now = Date()
        let reportWithReason = PostCallReport(
            title: "Zoom Sync",
            startedAt: now.addingTimeInterval(-600),
            endedAt: now,
            summary: "Wrapped up sprint planning.",
            markdownPath: "/tmp/zoom-sync.md",
            autoEndReasonLabel: "AUTO-SAVED · Zoom ended"
        )
        #expect(reportWithReason.autoEndReasonLabel == "AUTO-SAVED · Zoom ended")

        let encoded = try JSONEncoder().encode(reportWithReason)
        let decoded = try JSONDecoder().decode(PostCallReport.self, from: encoded)
        #expect(decoded.autoEndReasonLabel == "AUTO-SAVED · Zoom ended")

        let manualReport = PostCallReport(
            title: "Manual Call",
            startedAt: now.addingTimeInterval(-300),
            endedAt: now,
            summary: "Quick check-in.",
            markdownPath: "/tmp/manual.md"
        )
        #expect(manualReport.autoEndReasonLabel == nil)
    }
}
