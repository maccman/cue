import Foundation

// MARK: - Workstream 3: Parallel Deep Research Workers (Warm Primary + Atomic Parallel Overflow)

extension CallOrchestrator {
    func dispatchResearchWorker(
        query: String,
        reason: String,
        targetCardID: String? = nil,
        topicKey: String? = nil,
        bypassDedupe: Bool = false,
        triggeredByUtteranceAt: Date = Date(),
        fromPreemptor: Bool = false
    ) {
        guard state == .active, pendingAutoEnd == nil else { return }
        let currentSettings = settingsStore.settings
        guard activeResearchTasks.count < currentSettings.maxConcurrentWorkers else { return }

        // Reserve the concurrency slot SYNCHRONOUSLY before any await to prevent bursts exceeding cap or leaking on stop
        let workerID = UUID()
        let warmSessionRef = currentSettings.backendChoice == .claudeOnly ? self.warmResearchSession : nil
        let backend = self.makeBackend(for: .researchWorker, settings: currentSettings)

        let task = Task { [weak self] in
            guard let self else { return }
            let myTaskRef = self.activeResearchTasks[workerID]
            var registeredTopicKey: String?
            var updatingCardID: UUID?

            defer {
                if let updatingCardID {
                    self.setCardUpdating(updatingCardID, isUpdating: false)
                }
                if let key = registeredTopicKey,
                   let myTaskRef,
                   self.inFlightTopicTasks[key] == myTaskRef {
                    self.inFlightTopicTasks.removeValue(forKey: key)
                }
                self.activeResearchTasks.removeValue(forKey: workerID)
                let store = self.contextStore
                Task {
                    await store.markQueryFinished(id: workerID)
                }
            }

            // Resolve any existing living topic card first so we can serialize updates per topic
            var existingCard = await self.contextStore.activeCard(
                matchingShortID: targetCardID,
                topicKey: topicKey,
                query: query
            )
            guard self.state == .active, self.pendingAutoEnd == nil, !Task.isCancelled else { return }

            let serializedTopicKey = CallContextStore.normalizeTopicKey(
                topicKey ?? existingCard?.topicKey ?? ""
            )

            // Per-topic serialization: chain behind any in-flight update for the same topic so updates never overwrite each other
            if !serializedTopicKey.isEmpty {
                while let priorTask = self.inFlightTopicTasks[serializedTopicKey],
                      priorTask != myTaskRef {
                    await priorTask.value
                    guard self.state == .active, self.pendingAutoEnd == nil, !Task.isCancelled else { return }
                }
                if let myTaskRef {
                    self.inFlightTopicTasks[serializedTopicKey] = myTaskRef
                    registeredTopicKey = serializedTopicKey
                }
                existingCard = await self.contextStore.activeCard(
                    matchingShortID: targetCardID,
                    topicKey: topicKey ?? serializedTopicKey,
                    query: query
                )
                guard self.state == .active, self.pendingAutoEnd == nil, !Task.isCancelled else { return }
            }

            // Preemptor per-card churn guard: prevent repeated anticipatory re-fetches on already-rich cards
            if fromPreemptor, let existing = existingCard {
                let churnState = self.preemptorCardUpdateState[existing.cardID]
                let hitUpdateCap = (churnState?.updateCount ?? 0) >= 2
                let inCooldown = churnState.map { Date().timeIntervalSince($0.lastUpdatedAt) < 120 } ?? false
                if hitUpdateCap || inCooldown || existing.revision >= 3 {
                    CueLogger.shared.info("research", "Skipped Preemptor churn update on '\(existing.title)' (rev=\(existing.revision))")
                    return
                }
            }

            let isExplicitCardUpdate = existingCard != nil && (
                !(targetCardID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    || !(topicKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            )

            if !bypassDedupe {
                if isExplicitCardUpdate {
                    // Allow fresh angles targeting an existing card while still deduping identical queries
                    let normalizedRaw = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let candidateTokens = CallContextStore.semanticTokens(query)
                    let priorQueries = await self.contextStore.allTrackedTopicQueries()
                    let priorFindingQueries = await self.contextStore.allFindings().map(\.query)
                    let isIdenticalQuery = (priorQueries + priorFindingQueries).contains { prior in
                        prior.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedRaw
                            || (!candidateTokens.isEmpty && CallContextStore.semanticTokens(prior) == candidateTokens)
                    }
                    guard !isIdenticalQuery else {
                        CueLogger.shared.info("research", "Skipped identical update query for existing card: \(query)")
                        return
                    }
                    _ = await self.contextStore.registerResearchQueryIfNew(query)
                } else {
                    // If an overlapping query is still in flight, wait for it to settle before deduping
                    // so a failing (`found: false`) worker never drops a better follow-up query.
                    if let inFlightID = await self.contextStore.overlappingInFlightQueryID(for: query),
                       inFlightID != workerID,
                       let inFlightTask = self.activeResearchTasks[inFlightID],
                       inFlightTask != myTaskRef {
                        CueLogger.shared.info("research", "Deferring overlapping query until in-flight worker settles: \(query)")
                        await inFlightTask.value
                        guard self.state == .active, self.pendingAutoEnd == nil, !Task.isCancelled else { return }
                        existingCard = await self.contextStore.activeCard(
                            matchingShortID: targetCardID,
                            topicKey: topicKey ?? (serializedTopicKey.isEmpty ? nil : serializedTopicKey),
                            query: query
                        )
                        guard self.state == .active, self.pendingAutoEnd == nil, !Task.isCancelled else { return }
                    }
                    let isNew = await self.contextStore.registerResearchQueryIfNew(query)
                    guard isNew else {
                        CueLogger.shared.info("research", "Skipped overlapping research query: \(query)")
                        return
                    }
                }
            }

            guard self.state == .active, self.pendingAutoEnd == nil, !Task.isCancelled else {
                self.workers.removeAll { $0.id == workerID }
                await self.contextStore.markQueryFinished(id: workerID)
                if !bypassDedupe {
                    await self.contextStore.unregisterResearchQuery(query)
                }
                return
            }

            if fromPreemptor, let existing = existingCard {
                let churnState = self.preemptorCardUpdateState[existing.cardID]
                let hitUpdateCap = (churnState?.updateCount ?? 0) >= 2
                let inCooldown = churnState.map { Date().timeIntervalSince($0.lastUpdatedAt) < 120 } ?? false
                if hitUpdateCap || inCooldown || existing.revision >= 3 {
                    if !bypassDedupe {
                        await self.contextStore.unregisterResearchQuery(query)
                    }
                    CueLogger.shared.info("research", "Skipped Preemptor churn update on '\(existing.title)' (rev=\(existing.revision))")
                    return
                }
                self.preemptorCardUpdateState[existing.cardID] = (Date(), (churnState?.updateCount ?? 0) + 1)
            }

            if let target = existingCard {
                updatingCardID = target.cardID
                self.setCardUpdating(target.cardID, isUpdating: true)
            }

            await self.contextStore.markQueryInFlight(id: workerID, query: query)
            let status = ResearchWorkerStatus(
                id: workerID,
                query: query,
                sourceHint: existingCard != nil ? "Updating topic card…" : "Searching skills & files…",
                backendName: backend.name
            )
            self.workers.insert(status, at: 0)
            self.trimWorkersIfNeeded()

            let digest = await self.contextStore.renderWorkerContextDigest(forQuery: query)
            let currentDossier = await self.contextStore.currentDossier()
            let singleChannelRoomAudio = await self.contextStore.isSingleChannelMicOnly()
            let activeCardsDirectory = existingCard == nil
                ? await self.contextStore.renderCompactCardDirectory()
                : ""
            guard self.state == .active, self.pendingAutoEnd == nil, !Task.isCancelled else {
                self.workers.removeAll { $0.id == workerID }
                await self.contextStore.markQueryFinished(id: workerID)
                if !bypassDedupe {
                    await self.contextStore.unregisterResearchQuery(query)
                }
                return
            }

            let activeVocabulary = VocabularyHelper.normalize(
                self.settingsStore.settings.mergedVocabularyTerms(dossier: currentDossier) + self.sessionLearnedVocabulary,
                limit: VocabularyHelper.defaultLimit
            )
            let prompt = PromptTemplates.researchWorkerPrompt(
                query: query,
                reason: reason,
                contextDigest: digest,
                vocabularyTerms: activeVocabulary,
                singleChannelRoomAudio: singleChannelRoomAudio,
                existingCard: existingCard,
                activeCardsDirectory: activeCardsDirectory
            )
            let req = AgentRunRequest(
                role: .researchWorker,
                prompt: prompt,
                systemPrompt: PromptTemplates.researchWorkerSystem(
                    settings: currentSettings,
                    vocabularyTerms: activeVocabulary
                ),
                allowTools: true,
                readOnly: true,
                allowWebSearch: currentSettings.allowWebSearch,
                model: self.modelForRole(.researchWorker, settings: currentSettings),
                effort: "low",
                workingDirectory: currentSettings.workingDirectory,
                timeoutSeconds: 50,
                maxTurns: 10,
                disableThinking: true,
                includeMCPServers: true,
                includeCloudMCPServers: false,
                includeUserSkills: true
            )

            let expectedGeneration = self.sessionGeneration
            let authRevision = self.authErrorRevision
            let started = Date()
            do {
                let rawResponseText: String
                let workerMode: String
                // Atomically try the warm persistent research worker; if nil (busy/warming), immediately overflow in parallel
                if let warm = warmSessionRef,
                   let warmText = try await warm.trySendTurnIfIdle(
                       prompt,
                       label: "research.warm",
                       timeoutSeconds: 50,
                       onStatus: { [weak self] toolStatus in
                           Task { @MainActor [weak self] in
                               self?.updateWorkerSourceHint(workerID: workerID, hint: toolStatus)
                           }
                       }
                   ) {
                    rawResponseText = warmText
                    workerMode = "tier2.warm"
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    CueLogger.shared.info("research", "Warm worker completed in \(ms)ms: \(query)")
                } else {
                    workerMode = "tier2.parallel"
                    CueLogger.shared.info("research", "Running parallel overflow worker (\(backend.name)): \(query)")
                    let response = try await backend.run(req) { [weak self] toolStatus in
                        Task { @MainActor [weak self] in
                            self?.updateWorkerSourceHint(workerID: workerID, hint: toolStatus)
                        }
                    }
                    rawResponseText = response.text
                    CueLogger.shared.info(
                        "research",
                        "Parallel worker completed in \(response.durationMs)ms (tools=\(response.toolActivity.count)): \(query)"
                    )
                }

                let workerWallMs = Int(Date().timeIntervalSince(started) * 1000)
                guard self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled else { return }
                self.clearAuthErrorIfRecovered(startedAtRevision: authRevision)

                if let parsed = PromptTemplates.decodeJSON(ResearchWorkerOutput.self, from: rawResponseText) {
                    if parsed.found {
                        self.finishWorker(
                            workerID: workerID,
                            state: .completed,
                            summary: parsed.title
                        )
                        var resolvedExistingCard = existingCard
                        if resolvedExistingCard == nil,
                           let rawUpdateID = parsed.updateCardID?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !rawUpdateID.isEmpty,
                           rawUpdateID.lowercased() != "null",
                           rawUpdateID.lowercased() != "none" {
                            resolvedExistingCard = await self.contextStore.activeCard(
                                matchingShortID: rawUpdateID,
                                topicKey: nil,
                                query: nil
                            )
                            guard self.state == .active, !Task.isCancelled else { return }
                        }
                        let isWorkerRedirectedUpdate = (existingCard == nil && resolvedExistingCard != nil)

                        let resolvedLinks = PromptTemplates.resolveLinks(payloads: parsed.links, fallbackSources: parsed.sources)
                        let e2eMs = Int(Date().timeIntervalSince(triggeredByUtteranceAt) * 1000)
                        CueLogger.shared.info(
                            "e2e",
                            "Research card '\(parsed.title)' shown in \(e2eMs)ms from utterance (worker=\(workerWallMs)ms, mode=\(workerMode), links=\(resolvedLinks.count), update=\(resolvedExistingCard != nil))"
                        )
                        CueLogger.shared.recordMetric(
                            stage: workerMode,
                            durationMs: workerWallMs,
                            utteranceToCardMs: e2eMs,
                            fields: [
                                "query": query,
                                "found": "true",
                                "title": parsed.title,
                                "update": resolvedExistingCard != nil ? "true" : "false"
                            ]
                        )
                        let finding = ResearchFinding(
                            query: query,
                            factSummary: parsed.contextFact,
                            sources: parsed.sources ?? []
                        )
                        await self.contextStore.addFinding(finding)
                        guard self.state == .active, !Task.isCancelled else { return }

                        let resolvedTopicKey: String? = {
                            let candidate = CallContextStore.normalizeTopicKey(
                                parsed.topicKey ?? topicKey ?? resolvedExistingCard?.topicKey ?? parsed.title
                            )
                            return candidate.isEmpty ? nil : candidate
                        }()
                        let card = TipCard(
                            kind: .research,
                            title: parsed.title,
                            bullets: Array(parsed.bullets.prefix(resolvedExistingCard != nil ? 5 : 3)),
                            detail: parsed.detail,
                            sources: parsed.sources ?? [backend.name],
                            links: resolvedLinks,
                            visual: parsed.visual?.value,
                            priority: bypassDedupe ? .high : .medium,
                            topicKey: resolvedTopicKey
                        )
                        let savedTip = self.upsertTipCard(
                            targetCardID: resolvedExistingCard?.cardID,
                            topicKey: resolvedTopicKey,
                            newTip: card,
                            preserveExistingContent: isWorkerRedirectedUpdate
                        )
                        await self.contextStore.registerOrUpdateActiveCard(savedTip)
                        self.mergeReferencedLinks(savedTip.links)
                        await self.contextStore.markQueryFinished(id: workerID)
                    } else {
                        CueLogger.shared.warn("research", "Worker returned found=false (allowing retry): \(query)")
                        // Remove pill silently so a green checkmark only ever represents a card shown on the HUD
                        self.workers.removeAll { $0.id == workerID }
                        await self.contextStore.unregisterResearchQuery(query)
                        await self.contextStore.markQueryFinished(id: workerID)
                    }
                } else {
                    let preview = rawResponseText.replacingOccurrences(of: "\n", with: " ").prefix(180)
                    CueLogger.shared.warn("research", "Worker JSON decode failed (allowing retry): \(query) | preview=\(preview)")
                    await self.contextStore.unregisterResearchQuery(query)
                    await self.contextStore.markQueryFinished(id: workerID)
                    self.finishWorker(
                        workerID: workerID,
                        state: .failed,
                        summary: "Could not parse research response"
                    )
                }
            } catch {
                CueLogger.shared.warn("research", "Worker failed (allowing retry): \(query) | \(error.localizedDescription)")
                if self.sessionGeneration == expectedGeneration, self.state == .active, !Task.isCancelled {
                    self.handleBackendError(error, source: "research")
                }
                await self.contextStore.unregisterResearchQuery(query)
                await self.contextStore.markQueryFinished(id: workerID)
                self.finishWorker(
                    workerID: workerID,
                    state: .failed,
                    summary: error.localizedDescription
                )
            }
        }
        self.activeResearchTasks[workerID] = task
    }

    private func updateWorkerSourceHint(workerID: UUID, hint: String) {
        if let idx = workers.firstIndex(where: { $0.id == workerID }) {
            workers[idx].sourceHint = hint
        }
    }

    private func finishWorker(workerID: UUID, state: WorkerState, summary: String) {
        if let idx = workers.firstIndex(where: { $0.id == workerID }) {
            workers[idx].state = state
            workers[idx].finishedAt = Date()
            workers[idx].summary = summary
        }
    }
}
