@preconcurrency import AVFoundation
import Foundation
import Speech

public enum AppleSpeechEngineError: LocalizedError, Sendable {
    case unavailable
    case unsupportedLocale
    case formatResolutionFailed

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Apple on-device SpeechTranscriber is not available on this Mac."
        case .unsupportedLocale:
            return "Current locale is not supported by SpeechTranscriber."
        case .formatResolutionFailed:
            return "Could not resolve an audio format compatible with SpeechAnalyzer."
        }
    }
}

/// On-device streaming transcription engine powered by macOS 26+ `SpeechAnalyzer` and `SpeechTranscriber`.
/// Runs independent parallel analyzers for `.localMic` and `.remoteSystem` channels with zero cloud STT dependency.
public actor AppleSpeechEngine: TranscriptionEngine {
    public nonisolated let name = "Apple SpeechAnalyzer (On-Device)"

    private struct ChannelPipeline {
        let id: UUID
        let analyzer: SpeechAnalyzer
        let feedTask: Task<Void, Never>
        let resultTask: Task<Void, Never>
        let continuation: AsyncStream<AnalyzerInput>.Continuation
    }

    private var pipelines: [AudioChannel: ChannelPipeline] = [:]
    private var channelGenerations: [AudioChannel: UInt64] = [:]
    private var nextChannelGeneration: UInt64 = 0

    private var vocabularyTerms: [String] = []
    private var vocabularyGeneration: UInt64 = 0
    private var lastAppliedVocabularyGeneration: UInt64 = 0
    private var activeVocabularySyncTask: Task<Void, Never>?

    public init() {}

    public func updateVocabulary(_ terms: [String]) async {
        let normalized = VocabularyHelper.normalize(terms)
        guard normalized != vocabularyTerms else { return }
        vocabularyTerms = normalized
        vocabularyGeneration &+= 1
        let targetGeneration = vocabularyGeneration

        guard !pipelines.isEmpty else {
            CueLogger.shared.info("speech", "Stored vocabulary context (\(normalized.count) terms; will apply when channels start)")
            return
        }

        await syncVocabularyToActivePipelines(untilGeneration: targetGeneration)
    }

    public func startChannel(
        _ channel: AudioChannel,
        audioStream: sending AsyncStream<AVAudioPCMBuffer>,
        onUpdate: @escaping @Sendable (TranscriptionUpdate) -> Void
    ) async throws {
        nextChannelGeneration &+= 1
        let startGeneration = nextChannelGeneration
        channelGenerations[channel] = startGeneration

        await stopChannelInternal(channel)
        guard channelGenerations[channel] == startGeneration, !Task.isCancelled else { return }

        guard SpeechTranscriber.isAvailable else {
            throw AppleSpeechEngineError.unavailable
        }

        let targetLocale: Locale
        if let equivalent = await SpeechTranscriber.supportedLocale(equivalentTo: .current) {
            targetLocale = equivalent
        } else if let english = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en_US")) {
            targetLocale = english
        } else {
            throw AppleSpeechEngineError.unsupportedLocale
        }
        guard channelGenerations[channel] == startGeneration, !Task.isCancelled else { return }

        let transcriber = SpeechTranscriber(
            locale: targetLocale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: []
        )

        // Ensure on-device speech assets are installed if needed
        if let installer = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await installer.downloadAndInstall()
        }
        guard channelGenerations[channel] == startGeneration, !Task.isCancelled else { return }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let initialGeneration = vocabularyGeneration
        let initialTerms = vocabularyTerms
        if !initialTerms.isEmpty {
            let context = Self.makeAnalysisContext(for: initialTerms)
            do {
                try await analyzer.setContext(context)
                CueLogger.shared.info("speech", "Applied initial vocabulary context (\(initialTerms.count) terms) on \(channel.rawValue)")
            } catch {
                CueLogger.shared.warn("speech", "Failed to apply initial vocabulary context on \(channel.rawValue): \(error.localizedDescription)")
            }
        }
        guard channelGenerations[channel] == startGeneration, !Task.isCancelled else {
            await analyzer.cancelAndFinishNow()
            return
        }

        guard let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            await analyzer.cancelAndFinishNow()
            throw AppleSpeechEngineError.formatResolutionFailed
        }
        guard channelGenerations[channel] == startGeneration, !Task.isCancelled else {
            await analyzer.cancelAndFinishNow()
            return
        }

        do {
            try await analyzer.prepareToAnalyze(in: targetFormat)
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
        guard channelGenerations[channel] == startGeneration, !Task.isCancelled else {
            await analyzer.cancelAndFinishNow()
            return
        }

        let (inputStream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        do {
            try await analyzer.start(inputSequence: inputStream)
        } catch {
            continuation.finish()
            await analyzer.cancelAndFinishNow()
            throw error
        }

        guard channelGenerations[channel] == startGeneration, !Task.isCancelled else {
            continuation.finish()
            await analyzer.cancelAndFinishNow()
            return
        }

        // Stream audio buffers into AnalyzerInput (rebuilding AVAudioConverter whenever sample rate changes, e.g. AirPods HFP)
        let feedTask = Task {
            var converter: AVAudioConverter?
            var lastSourceSampleRate: Double = 0
            var lastSourceChannels: AVAudioChannelCount = 0

            for await buffer in audioStream {
                if Task.isCancelled { break }
                guard buffer.frameLength > 0 else { continue }

                if converter == nil
                    || buffer.format.sampleRate != lastSourceSampleRate
                    || buffer.format.channelCount != lastSourceChannels {
                    converter = AVAudioConverter(from: buffer.format, to: targetFormat)
                    lastSourceSampleRate = buffer.format.sampleRate
                    lastSourceChannels = buffer.format.channelCount
                }

                guard let activeConverter = converter,
                      let converted = SpeechAudioConverter.convert(buffer, using: activeConverter, to: targetFormat) else {
                    continue
                }

                continuation.yield(AnalyzerInput(buffer: converted))
            }

            continuation.finish()
        }

        let resultTask = Task {
            do {
                for try await result in transcriber.results {
                    if Task.isCancelled { break }
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    onUpdate(TranscriptionUpdate(
                        channel: channel,
                        text: text,
                        isFinal: result.isFinal,
                        timestamp: Date()
                    ))
                }
            } catch {
                // Stream terminated or cancelled
            }
        }

        let pipeline = ChannelPipeline(
            id: UUID(),
            analyzer: analyzer,
            feedTask: feedTask,
            resultTask: resultTask,
            continuation: continuation
        )
        pipelines[channel] = pipeline

        // If updateVocabulary(_:) raced while this channel was starting, re-sync through the serialized loop.
        if vocabularyGeneration != initialGeneration {
            await syncVocabularyToActivePipelines(untilGeneration: vocabularyGeneration)
        }
    }

    public func stopChannel(_ channel: AudioChannel) async {
        nextChannelGeneration &+= 1
        channelGenerations[channel] = nextChannelGeneration
        await stopChannelInternal(channel)
    }

    public func stopAll() async {
        activeVocabularySyncTask?.cancel()
        activeVocabularySyncTask = nil

        // Invalidate any in-flight startChannel calls across all channels before draining
        for channel in AudioChannel.allCases {
            nextChannelGeneration &+= 1
            channelGenerations[channel] = nextChannelGeneration
        }

        while let channel = pipelines.keys.first {
            await stopChannelInternal(channel)
        }
    }

    // MARK: - Private Helpers

    private func stopChannelInternal(_ channel: AudioChannel) async {
        guard let pipeline = pipelines.removeValue(forKey: channel) else { return }
        pipeline.feedTask.cancel()
        pipeline.continuation.finish()
        await pipeline.analyzer.cancelAndFinishNow()
        pipeline.resultTask.cancel()
    }

    private func syncVocabularyToActivePipelines(untilGeneration targetGeneration: UInt64) async {
        while !Task.isCancelled {
            if let existingTask = activeVocabularySyncTask {
                await existingTask.value
                if lastAppliedVocabularyGeneration >= targetGeneration || pipelines.isEmpty {
                    return
                }
                continue
            }

            let syncTask = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.drainVocabularySyncLoop()
            }
            activeVocabularySyncTask = syncTask
            await syncTask.value
            if lastAppliedVocabularyGeneration >= targetGeneration || pipelines.isEmpty {
                return
            }
        }
    }

    private func drainVocabularySyncLoop() async {
        defer { activeVocabularySyncTask = nil }

        while !Task.isCancelled {
            let generation = vocabularyGeneration
            let terms = vocabularyTerms
            let snapshot = Array(pipelines)
            guard !snapshot.isEmpty else {
                lastAppliedVocabularyGeneration = generation
                return
            }

            let context = Self.makeAnalysisContext(for: terms)
            var appliedCount = 0
            var superseded = false

            for (channel, pipeline) in snapshot {
                if Task.isCancelled || vocabularyGeneration != generation {
                    superseded = true
                    break
                }
                guard pipelines[channel]?.id == pipeline.id else {
                    continue
                }
                do {
                    try await pipeline.analyzer.setContext(context)
                    appliedCount += 1
                } catch {
                    CueLogger.shared.warn("speech", "Failed to update vocabulary context on \(channel.rawValue): \(error.localizedDescription)")
                }
                if vocabularyGeneration != generation {
                    superseded = true
                    break
                }
            }

            if !superseded {
                lastAppliedVocabularyGeneration = generation
                CueLogger.shared.info("speech", "Updated vocabulary context (\(terms.count) terms) across \(appliedCount)/\(snapshot.count) active channel(s)")
                if vocabularyGeneration == generation {
                    return
                }
            }
        }
    }

    private nonisolated static func makeAnalysisContext(for terms: [String]) -> AnalysisContext {
        let context = AnalysisContext()
        context.contextualStrings[.general] = terms
        return context
    }
}
