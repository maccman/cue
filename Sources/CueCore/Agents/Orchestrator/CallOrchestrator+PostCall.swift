import Foundation

// MARK: - Post-Call Summary, Markdown Export & Sync Recap

extension CallOrchestrator {
    /// Generates an executive summary via the configured backend and writes a Markdown report to disk.
    /// Returns `true` when post-call auto-memory consolidation should launch in the background once
    /// the session transitions to `.idle`.
    @discardableResult
    func generatePostCallSummaryAndExport(
        startedAt start: Date,
        endedAt end: Date,
        autoEndReason: CallEndReason? = nil,
        existingPath: String? = nil
    ) async -> Bool {
        let allSegments = await contextStore.allSegments()
        let currentDossier = await contextStore.currentDossier()
        let allFindings = await contextStore.allFindings()
        let allLinks = await contextStore.allReferencedLinks()
        let loadedMemoryKeys = Array(await contextStore.loadedMemoryEntityKeys()).sorted()
        let digest = await contextStore.renderContextDigest(maxRecentLines: 50)
        let singleChannelRoomAudio = await contextStore.isSingleChannelMicOnly()
        let feedbackSignals = currentFeedbackSignals()
        let currentSettings = settingsStore.settings

        var summaryTitle = currentDossier?.meetingTitle ?? activeCallName
        var summaryText = ""
        var decisions: [String] = []
        var actions: [String] = []

        if !allSegments.isEmpty {
            let fullTranscript = allSegments.map(\.formattedLine).joined(separator: "\n")
            let backend = makeBackend(for: .postCallSummary, settings: currentSettings)
            let req = AgentRunRequest(
                role: .postCallSummary,
                prompt: PromptTemplates.postCallSummaryPrompt(
                    contextDigest: digest,
                    fullTranscript: fullTranscript,
                    singleChannelRoomAudio: singleChannelRoomAudio
                ),
                systemPrompt: PromptTemplates.safetyGuardrail(readOnly: true),
                allowTools: false,
                readOnly: true,
                allowWebSearch: false,
                model: modelForRole(.postCallSummary, settings: currentSettings),
                effort: "low",
                workingDirectory: currentSettings.workingDirectory,
                timeoutSeconds: 45,
                maxTurns: 1,
                disableThinking: true,
                includeMCPServers: false,
                includeCloudMCPServers: false,
                includeUserSkills: false
            )
            let authRevision = authErrorRevision
            do {
                let resp = try await backend.run(req, onStatus: nil)
                clearAuthErrorIfRecovered(startedAtRevision: authRevision)
                if let parsed = PromptTemplates.decodeJSON(PostCallSummaryOutput.self, from: resp.text) {
                    summaryTitle = parsed.title
                    summaryText = parsed.summary
                    decisions = parsed.keyDecisions ?? []
                    actions = parsed.actionItems ?? []
                }
            } catch {
                if !Task.isCancelled {
                    handleBackendError(error, source: "postCallSummary")
                }
                CueLogger.shared.warn("postcall", "Post-call summary failed: \(error.localizedDescription)")
            }
        }

        var exportedMarkdownPath: String?
        do {
            let mdPath = try CallExporter.exportMarkdown(
                title: summaryTitle,
                startedAt: start,
                endedAt: end,
                dossier: currentDossier,
                summary: summaryText,
                keyDecisions: decisions,
                actionItems: actions,
                tips: tips,
                referencedLinks: allLinks,
                segments: allSegments,
                exportDirectory: currentSettings.exportDirectory,
                existingPath: existingPath
            )
            exportedMarkdownPath = mdPath
            lastReport = PostCallReport(
                title: summaryTitle,
                startedAt: start,
                endedAt: end,
                summary: summaryText,
                keyDecisions: decisions,
                actionItems: actions,
                markdownPath: mdPath,
                autoEndReasonLabel: autoEndReason?.badgeLabel
            )
            resumableMarkdownPath = mdPath
            resumableEndedAt = nowProvider()
        } catch {
            errorMessage = "Export failed: \(error.localizedDescription)"
        }

        let payload = makeLastCallMemoryPayload(
            reportID: lastReport?.id,
            callTitle: summaryTitle,
            callDate: end,
            dossier: currentDossier,
            summary: summaryText,
            decisions: decisions,
            actionItems: actions,
            findings: allFindings,
            links: allLinks,
            segments: allSegments,
            singleChannelRoomAudio: singleChannelRoomAudio,
            feedbackSignals: feedbackSignals,
            markdownPath: exportedMarkdownPath,
            loadedMemoryEntityKeys: loadedMemoryKeys
        )
        lastCallMemoryPayload = payload

        return currentSettings.memoryEnabled
            && currentSettings.autoUpdateMemory
            && allSegments.count >= Self.minimumSubstantiveSegmentsForAutoMemory
    }

    /// Runs the user's customizable post-call "Sync Recap" prompt via their configured CLI agent
    /// (which has access to their installed skills and MCP servers).
    public func runPostCallAgentSync() async {
        guard let report = lastReport, !isSyncingPostCall else { return }
        let reportID = report.id
        let reportMarkdownPath = report.markdownPath
        let reportTitle = report.title
        isSyncingPostCall = true
        defer { isSyncingPostCall = false }

        let currentSettings = settingsStore.settings
        let backend = makeBackend(for: .postCallSync, settings: currentSettings)
        let prompt = """
        \(currentSettings.postCallSyncPrompt)

        Saved call report file: \(reportMarkdownPath)
        Call title: \(reportTitle)
        """
        let req = AgentRunRequest(
            role: .postCallSync,
            prompt: prompt,
            systemPrompt: PromptTemplates.safetyGuardrail(readOnly: false),
            allowTools: true,
            readOnly: false,
            allowWebSearch: false,
            model: modelForRole(.postCallSync, settings: currentSettings),
            effort: "medium",
            workingDirectory: currentSettings.workingDirectory,
            timeoutSeconds: 90,
            disableThinking: false,
            includeMCPServers: true,
            includeCloudMCPServers: true,
            includeUserSkills: true
        )

        do {
            let response = try await backend.run(req, onStatus: nil)
            if var latest = lastReport, latest.id == reportID {
                latest.syncedWithAgent = true
                latest.syncOutput = response.text
                lastReport = latest
                resumableMarkdownPath = nil
                resumableEndedAt = nil
                activeExportPath = nil
            }
        } catch {
            if lastReport?.id == reportID {
                errorMessage = "Post-call sync failed: \(error.localizedDescription)"
            }
        }
    }
}
