import Foundation

// MARK: - Workstream 1: Pre-Call Briefing & Live Vocabulary Refresh

extension CallOrchestrator {
    func launchPreCallBriefing(appName: String) {
        let currentSettings = settingsStore.settings
        let initialVocabulary = currentSettings.parsedVocabularyTerms()
        let expectedGeneration = sessionGeneration
        isBriefingLoading = true

        briefingTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.sessionGeneration == expectedGeneration {
                    self.isBriefingLoading = false
                }
            }

            var initialCalendarContext = ""
            var seededVocabulary = VocabularyHelper.normalize(
                initialVocabulary + self.sessionLearnedVocabulary,
                limit: VocabularyHelper.defaultLimit
            )
            var calendarVocabulary: [String] = []
            var calendarMeeting: CalendarMeetingContext?

            if currentSettings.useAppleCalendar {
                let result = await CalendarEventProvider.fetchCurrentMeetingWithDiagnostics(
                    now: Date(),
                    requestPermissionIfNeeded: true
                )
                guard self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled else { return }

                calendarMeeting = result.meeting
                if let meeting = result.meeting {
                    self.activeCalendarMeeting = meeting
                    self.callEndMonitor.setCalendarTiming(Self.calendarTiming(from: meeting))
                    CueLogger.shared.info(
                        "brief",
                        "Apple Calendar matched '\(meeting.title)' (\(meeting.externalAttendees.count) external attendees, calendar='\(meeting.calendarName)', candidates=\(result.candidateCount))"
                    )
                    let trimmedTitle = meeting.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedTitle.isEmpty {
                        self.activeCallName = meeting.title
                    }
                    calendarVocabulary = meeting.vocabularyTerms
                    initialCalendarContext = meeting.formattedPromptBlock()
                } else if result.status == .authorized {
                    CueLogger.shared.info(
                        "brief",
                        "Apple Calendar authorized but no active/upcoming meeting matched in [-30m, +20m] (candidates=\(result.candidateCount)); falling back to CLI brief"
                    )
                } else {
                    CueLogger.shared.info(
                        "brief",
                        "Apple Calendar skipped (status=\(result.status.rawValue)); grant Calendar access in Cue Settings for instant meeting detection"
                    )
                }
            } else {
                CueLogger.shared.info(
                    "brief",
                    "Apple Calendar disabled in Settings; using CLI brief"
                )
            }

            var memoryDigest = ""
            var memoryVocabulary = self.sessionLearnedVocabulary
            if currentSettings.memoryEnabled {
                let store = self.makeMemoryStore(settings: currentSettings)
                let hydration = await store.hydrateForCallStart(
                    calendarMeeting: calendarMeeting,
                    callLabel: appName
                )
                guard self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled else { return }

                let existingRenderedMemory = await self.contextStore.renderedMemoryContext()
                guard self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled else { return }
                if existingRenderedMemory.isEmpty {
                    let entityBlocks = hydration.matchedEntities.map { (key: $0.key, block: $0.content) }
                    await self.contextStore.setMemoryContext(
                        hotMemory: hydration.hotMemory,
                        matchedEntities: entityBlocks
                    )
                } else {
                    for entity in hydration.matchedEntities {
                        guard self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled else { return }
                        await self.contextStore.appendMemoryEntityIfNew(key: entity.key, block: entity.content)
                    }
                }
                guard self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled else { return }

                let matchedEntityVocab = hydration.matchedEntities.flatMap(\.vocabularyTerms)
                memoryVocabulary = VocabularyHelper.normalize(
                    hydration.learnedVocabulary + matchedEntityVocab,
                    limit: VocabularyHelper.defaultLimit
                )
                self.sessionLearnedVocabulary = memoryVocabulary
                memoryDigest = hydration.renderedDigest

                if !hydration.matchedEntities.isEmpty {
                    CueLogger.shared.info(
                        "memory",
                        "Hydrated \(hydration.matchedEntities.count) memory entity file(s) at briefing: \(hydration.matchedEntities.map(\.key).joined(separator: ", "))"
                    )
                }
            }

            let mergedSeededVocabulary = VocabularyHelper.normalize(
                initialVocabulary + calendarVocabulary + memoryVocabulary,
                limit: VocabularyHelper.defaultLimit
            )
            if !calendarVocabulary.isEmpty || mergedSeededVocabulary != seededVocabulary {
                seededVocabulary = mergedSeededVocabulary
                await self.speechEngine.updateVocabulary(seededVocabulary)
                guard self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled else { return }
            }

            let backend = self.makeBackend(for: .preCallBrief, settings: currentSettings)
            let req = AgentRunRequest(
                role: .preCallBrief,
                prompt: PromptTemplates.preCallBriefPrompt(
                    appName: appName,
                    initialContext: initialCalendarContext,
                    vocabularyTerms: seededVocabulary,
                    memoryContext: memoryDigest
                ),
                systemPrompt: PromptTemplates.preCallBriefSystem(settings: currentSettings),
                allowTools: true,
                readOnly: true,
                allowWebSearch: currentSettings.allowWebSearch,
                model: self.modelForRole(.preCallBrief, settings: currentSettings),
                effort: "low",
                workingDirectory: currentSettings.workingDirectory,
                timeoutSeconds: 45,
                maxTurns: 12,
                disableThinking: true,
                includeMCPServers: true,
                includeCloudMCPServers: false,
                includeUserSkills: true
            )

            let authRevision = self.authErrorRevision
            do {
                let response = try await backend.run(req, onStatus: nil)
                guard self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled else { return }
                self.clearAuthErrorIfRecovered(startedAtRevision: authRevision)
                guard let parsed = PromptTemplates.decodeJSON(DossierOutput.self, from: response.text) else {
                    return
                }

                let resolvedLinks = PromptTemplates.resolveLinks(payloads: parsed.links, fallbackSources: nil)
                let built = CallDossier(
                    meetingTitle: parsed.meetingTitle,
                    attendees: parsed.attendees ?? [],
                    summary: parsed.summary ?? "",
                    keyFacts: parsed.keyFacts ?? [],
                    openCommitments: parsed.openCommitments ?? [],
                    likelyTopics: parsed.likelyTopics ?? [],
                    links: resolvedLinks
                )

                // Guard against empty neutral dossiers returned when no calendar event matches
                let isEmptyNeutralDossier =
                    built.meetingTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && built.attendees.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    && built.keyFacts.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    && built.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if isEmptyNeutralDossier {
                    CueLogger.shared.info("brief", "Pre-call brief returned empty neutral dossier; skipping HUD card")
                    return
                }

                await self.contextStore.setDossier(built)
                guard self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled else { return }

                var extraDossierMemoryVocab: [String] = []
                if currentSettings.memoryEnabled {
                    let dossierQueryText = ([built.meetingTitle] + built.attendees + built.likelyTopics)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
                    if !dossierQueryText.isEmpty {
                        let store = self.makeMemoryStore(settings: currentSettings)
                        let loadedKeys = await self.contextStore.loadedMemoryEntityKeys()
                        guard self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled else { return }
                        let matchedEntities = await store.matchEntitiesInText(
                            dossierQueryText,
                            excludingKeys: loadedKeys
                        )
                        guard self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled else { return }
                        for entity in matchedEntities {
                            guard self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled else { return }
                            await self.contextStore.appendMemoryEntityIfNew(key: entity.key, block: entity.content)
                            extraDossierMemoryVocab.append(contentsOf: entity.vocabularyTerms)
                        }
                        guard self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled else { return }
                        if !extraDossierMemoryVocab.isEmpty {
                            self.sessionLearnedVocabulary = VocabularyHelper.normalize(
                                self.sessionLearnedVocabulary + extraDossierMemoryVocab,
                                limit: VocabularyHelper.defaultLimit
                            )
                        }
                    }
                }

                let dossierVocabulary = self.settingsStore.settings.mergedVocabularyTerms(dossier: built)
                let mergedVocabulary = VocabularyHelper.normalize(
                    dossierVocabulary + calendarVocabulary + self.sessionLearnedVocabulary + extraDossierMemoryVocab,
                    limit: VocabularyHelper.defaultLimit
                )
                await self.speechEngine.updateVocabulary(mergedVocabulary)
                guard self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled else { return }

                self.dossier = built
                self.mergeReferencedLinks(resolvedLinks)
                if !built.meetingTitle.isEmpty {
                    self.activeCallName = built.meetingTitle
                }
                if !built.summary.isEmpty || !built.keyFacts.isEmpty || parsed.visual?.value != nil {
                    let bullets = ([built.summary] + built.keyFacts)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .prefix(3)
                    self.insertTip(TipCard(
                        kind: .dossier,
                        title: built.meetingTitle.isEmpty ? "Call Brief" : built.meetingTitle,
                        bullets: Array(bullets),
                        detail: built.openCommitments.isEmpty
                            ? nil
                            : "Open commitments:\n• " + built.openCommitments.joined(separator: "\n• "),
                        sources: ["Pre-Call Brief (\(backend.name))"],
                        links: resolvedLinks,
                        visual: parsed.visual?.value,
                        priority: .medium
                    ))
                }
            } catch {
                if self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled {
                    self.handleBackendError(error, source: "brief")
                }
                // Non-fatal if calendar/notes have no match
            }
        }
    }
}
