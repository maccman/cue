@preconcurrency import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import CueCore

@Suite("Downloadable speech models")
struct SpeechModelTests {
    @Test func settingsAndCatalog() throws {
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(legacy.speechModelID == SpeechModel.appleID)
        let models = SpeechModel.catalog
        #expect(Set(models.map(\.id)).count == models.count)
        for model in models {
            var selected = legacy
            selected.speechModelID = model.id
            let saved = try JSONEncoder().encode(selected)
            #expect(try JSONDecoder().decode(AppSettings.self, from: saved).speechModelID == model.id)
            #expect(model.sources.allSatisfy { $0.scheme == "https" && $0.path.contains(model.revision) })
            #expect(model.sha256.count == 64)
        }
    }

    @Test func verifiedInstall() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = SpeechModelFiles(directory: directory)
        let model = SpeechModel(id: "fixture", name: "Fixture", languages: ["en"], revision: "",
                                filename: "fixture", bytes: 3,
                                sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
                                repository: "")
        let source = directory.appending(path: "download")
        try Data("bad".utf8).write(to: source)
        #expect(throws: SpeechModelError.self) { try files.install(source, model: model) }
        #expect(!files.contains(model))
        try Data("abc".utf8).write(to: source)
        try files.install(source, model: model)
        #expect(files.contains(model))
    }

    private func makeFixtureModel(bytes: Int64 = 3, sha256: String = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad") -> SpeechModel {
        SpeechModel(
            id: "fixture",
            name: "Fixture Speech Model",
            languages: ["en"],
            revision: "rev1",
            filename: "fixture.gguf",
            bytes: bytes,
            sha256: sha256,
            repository: "example/fixture-gguf"
        )
    }

    private enum LocalInstallError: Error, Equatable {
        case diskFull
    }

    @Test("SpeechModelFiles.download retries mirror 2 on checksum or fetch failure, but never retries mirror 2 on local install failure")
    func downloadMirrorRetryVsLocalInstallFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let model = makeFixtureModel()
        #expect(model.sources.count == 2)

        // 1. Checksum mismatch on mirror 1 retries mirror 2 and succeeds when mirror 2 is valid.
        do {
            let files = SpeechModelFiles(directory: directory.appending(path: "checksum-retry"))
            let fetchedURLs = Mutex<[URL]>([])
            try await files.download(
                model,
                fetch: { url in
                    let attempt = fetchedURLs.withLock { urls -> Int in
                        urls.append(url)
                        return urls.count
                    }
                    let temp = directory.appending(path: "checksum-attempt-\(attempt)-\(UUID().uuidString)")
                    try Data((attempt == 1 ? "bad" : "abc").utf8).write(to: temp)
                    return temp
                }
            )
            #expect(fetchedURLs.withLock { $0 } == model.sources)
            #expect(files.contains(model))
            #expect(try files.verifyInstalled(model))
        }

        // 2. Network/fetch error on mirror 1 retries mirror 2 and succeeds.
        do {
            let files = SpeechModelFiles(directory: directory.appending(path: "network-retry"))
            let fetchedURLs = Mutex<[URL]>([])
            try await files.download(
                model,
                fetch: { url in
                    let attempt = fetchedURLs.withLock { urls -> Int in
                        urls.append(url)
                        return urls.count
                    }
                    if attempt == 1 {
                        throw URLError(.timedOut)
                    }
                    let temp = directory.appending(path: "network-attempt-\(attempt)-\(UUID().uuidString)")
                    try Data("abc".utf8).write(to: temp)
                    return temp
                }
            )
            #expect(fetchedURLs.withLock { $0 } == model.sources)
            #expect(try files.verifyInstalled(model))
        }

        // 3. Local installFile failure after verified mirror 1 download must NOT retry mirror 2 and must rethrow exact error.
        do {
            let files = SpeechModelFiles(directory: directory.appending(path: "local-install-fail"))
            let fetchedURLs = Mutex<[URL]>([])
            let verifiedTempPath = Mutex<String?>(nil)
            do {
                try await files.download(
                    model,
                    fetch: { url in
                        fetchedURLs.withLock { $0.append(url) }
                        let temp = directory.appending(path: "valid-\(UUID().uuidString)")
                        try Data("abc".utf8).write(to: temp)
                        verifiedTempPath.withLock { $0 = temp.path }
                        return temp
                    },
                    installFile: { _, _ in
                        throw LocalInstallError.diskFull
                    }
                )
                Issue.record("Expected local installFile failure to be thrown.")
            } catch let error as LocalInstallError {
                #expect(error == .diskFull)
            }
            #expect(fetchedURLs.withLock { $0 } == [model.sources[0]])
            if let tempPath = verifiedTempPath.withLock({ $0 }) {
                #expect(!FileManager.default.fileExists(atPath: tempPath))
            }
        }
    }

    @Test("SpeechModelFiles verifies, removes, and force-redownloads corrupted same-size models; HandySpeechEngine removes corrupted files on open failure but preserves intact ones")
    func corruptedModelRepairAndOpenFailureHandling() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let files = SpeechModelFiles(directory: directory)
        let model = makeFixtureModel()
        let destination = files.location(for: model)

        // Missing file: verifyInstalled == false, remove is idempotent.
        #expect(!files.contains(model))
        #expect(try !files.verifyInstalled(model))
        try files.remove(model)

        // Valid installed file: contains == true, verifyInstalled == true.
        let validSource = directory.appending(path: "valid-source")
        try Data("abc".utf8).write(to: validSource)
        try files.install(validSource, model: model)
        #expect(files.contains(model))
        #expect(try files.verifyInstalled(model))

        // remove deletes the existing file and stays idempotent when called again.
        try files.remove(model)
        #expect(!files.contains(model))
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        try files.remove(model)

        // Same-size corrupted file: contains == true, verifyInstalled == false.
        try Data("xyz".utf8).write(to: destination)
        #expect(files.contains(model))
        #expect(try !files.verifyInstalled(model))

        // Without force, download short-circuits on contains(_:).
        let skippedFetchCount = Mutex(0)
        try await files.download(
            model,
            force: false,
            fetch: { _ in
                skippedFetchCount.withLock { $0 += 1 }
                let temp = directory.appending(path: "unexpected-\(UUID().uuidString)")
                try Data("abc".utf8).write(to: temp)
                return temp
            }
        )
        #expect(skippedFetchCount.withLock { $0 } == 0)
        #expect(try !files.verifyInstalled(model))

        // With force: true, download bypasses contains(_:) and replaces the corrupted file with a verified copy.
        let forcedFetchCount = Mutex(0)
        try await files.download(
            model,
            force: true,
            fetch: { _ in
                forcedFetchCount.withLock { $0 += 1 }
                let temp = directory.appending(path: "forced-\(UUID().uuidString)")
                try Data("abc".utf8).write(to: temp)
                return temp
            }
        )
        #expect(forcedFetchCount.withLock { $0 } == 1)
        #expect(files.contains(model))
        #expect(try files.verifyInstalled(model))
        #expect(try Data(contentsOf: destination) == Data("abc".utf8))

        // HandySpeechEngine.handleOpenFailure preserves an intact (checksum-valid) file on open failure.
        let intactError = HandySpeechEngine.handleOpenFailure(
            SpeechModelError("out of memory"),
            model: model,
            files: files
        )
        #expect(files.contains(model))
        #expect(try files.verifyInstalled(model))
        #expect(intactError.localizedDescription.contains("out of memory"))
        #expect(!intactError.localizedDescription.localizedCaseInsensitiveContains("was removed"))

        // HandySpeechEngine.handleOpenFailure deletes a corrupted same-size file and returns a clear re-download error.
        try Data("xyz".utf8).write(to: destination)
        #expect(files.contains(model))
        #expect(try !files.verifyInstalled(model))
        let corruptedError = HandySpeechEngine.handleOpenFailure(
            SpeechModelError("invalid header"),
            model: model,
            files: files
        )
        #expect(!files.contains(model))
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(corruptedError.localizedDescription.localizedCaseInsensitiveContains("corrupted"))
        #expect(corruptedError.localizedDescription.localizedCaseInsensitiveContains("re-download"))
    }

    @Test("SpeechUtteranceSegmenter handles normal 700ms pause, 12s soft pause dip, and 15s hardCap with 400ms overlap")
    func speechUtteranceSegmenterPauseSoftAndHardCap() {
        let chunkSize = 1_600 // 100 ms at 16 kHz
        let quietChunk = Array(repeating: Float(0.0), count: chunkSize)
        func loudChunk(_ amplitude: Float = 0.05) -> [Float] {
            Array(repeating: amplitude, count: chunkSize)
        }

        // 1. Normal 700 ms pause triggers .pause and clears overlap state.
        var normal = SpeechUtteranceSegmenter()
        let quietPre1 = normal.process(quietChunk)
        #expect(!quietPre1.shouldFeed)
        #expect(quietPre1.split == .none)
        let quietPre2 = normal.process(quietChunk)
        #expect(!quietPre2.shouldFeed)
        #expect(normal.preRoll.count == SpeechUtteranceSegmenter.preRollSamples)

        let speechStart = normal.process(loudChunk())
        #expect(speechStart.shouldFeed)
        #expect(speechStart.preRoll.count == SpeechUtteranceSegmenter.preRollSamples)
        #expect(speechStart.split == .none)

        // Seed an overlap anchor to verify completePauseOrEnd clears overlap state cleanly.
        normal.completeHardCapSplit(finalizedText: "previous tail words", overlap: loudChunk())
        #expect(normal.overlapAnchorText == "previous tail words")

        for _ in 0..<6 {
            let step = normal.process(quietChunk)
            #expect(step.shouldFeed)
            #expect(step.split == .none)
        }
        let pauseStep = normal.process(quietChunk) // 700 ms quiet
        #expect(pauseStep.shouldFeed)
        #expect(pauseStep.split == .pause)

        normal.completePauseOrEnd()
        #expect(!normal.hasActiveUtterance)
        #expect(normal.utteranceSamples == 0)
        #expect(normal.quietSamples == 0)
        #expect(normal.recentTail.isEmpty)
        #expect(normal.overlapAnchorText == nil)
        #expect(normal.deduplicatedText("previous tail words again") == "previous tail words again")

        // 2. Continuous speech reaching 12s then hitting a brief 100ms quiet dip triggers .pause early without hard-cap overlap.
        var soft = SpeechUtteranceSegmenter()
        for idx in 0..<120 { // 12.0 s of continuous speech
            let step = soft.process(loudChunk(0.05))
            #expect(step.shouldFeed)
            #expect(step.split == .none, "Unexpected early split at chunk \(idx)")
        }
        let dipStep = soft.process(quietChunk) // 100 ms quiet dip at >= 12s
        #expect(dipStep.shouldFeed)
        #expect(dipStep.split == .pause)
        soft.completePauseOrEnd()
        #expect(soft.overlapAnchorText == nil)
        #expect(soft.utteranceSamples == 0)

        // 3. Continuous non-stop speech reaching 15s triggers .hardCap(overlap:) with trailing 400 ms (6,400 samples).
        var hard = SpeechUtteranceSegmenter()
        var lastFourChunks: [[Float]] = []
        for idx in 0..<149 { // 14.9 s
            let chunk = loudChunk(Float(0.01 + Double(idx) * 0.001))
            if idx >= 146 { lastFourChunks.append(chunk) }
            let step = hard.process(chunk)
            #expect(step.shouldFeed)
            #expect(step.split == .none)
        }
        let finalChunk = loudChunk(Float(0.01 + 149.0 * 0.001))
        lastFourChunks.append(finalChunk)
        let capStep = hard.process(finalChunk) // 15.0 s
        #expect(capStep.shouldFeed)
        guard case .hardCap(let overlap) = capStep.split else {
            Issue.record("Expected .hardCap split at 15s, got \(capStep.split)")
            return
        }
        #expect(overlap.count == SpeechUtteranceSegmenter.tailOverlapSamples)
        #expect(overlap.count == 6_400)
        #expect(overlap == lastFourChunks.flatMap { $0 })

        hard.completeHardCapSplit(finalizedText: "we should finalize the budget today", overlap: overlap)
        #expect(hard.utteranceSamples == overlap.count)
        #expect(hard.quietSamples == 0)
        #expect(hard.recentTail == overlap)
        #expect(hard.overlapAnchorText == "we should finalize the budget today")
        #expect(hard.deduplicatedText("the budget today and share the plan.") == "and share the plan.")
    }

    @Test("SpeechUtteranceSegmenter.trimWordOverlap trims 1-4 boundary words case/punctuation-insensitively and preserves formatting")
    func trimWordOverlapCases() {
        // 1-word overlap
        #expect(
            SpeechUtteranceSegmenter.trimWordOverlap(
                previous: "Let's check the roadmap",
                next: "Roadmap looks solid."
            ) == "looks solid."
        )
        // 2-word overlap with punctuation & casing differences
        #expect(
            SpeechUtteranceSegmenter.trimWordOverlap(
                previous: "We will ship Q4, right?",
                next: "q4 right, by Friday at 3:30 PM!"
            ) == "by Friday at 3:30 PM!"
        )
        // 3-word overlap
        #expect(
            SpeechUtteranceSegmenter.trimWordOverlap(
                previous: "Please review the security addendum.",
                next: "The, Security Addendum: looks ready for sign-off."
            ) == "looks ready for sign-off."
        )
        // 4-word overlap
        #expect(
            SpeechUtteranceSegmenter.trimWordOverlap(
                previous: "Alpha beta gamma delta",
                next: "ALPHA, beta; gamma. delta? Epsilon & Zeta!"
            ) == "Epsilon & Zeta!"
        )
        // Entire next segment is duplicate overlap -> ""
        #expect(
            SpeechUtteranceSegmenter.trimWordOverlap(
                previous: "Hello world today",
                next: "World, today!"
            ) == ""
        )
        // Non-overlapping text untouched
        #expect(
            SpeechUtteranceSegmenter.trimWordOverlap(
                previous: "Hello world",
                next: "Completely new sentence."
            ) == "Completely new sentence."
        )
        // Empty inputs
        #expect(SpeechUtteranceSegmenter.trimWordOverlap(previous: "", next: "Keep me.") == "Keep me.")
        #expect(SpeechUtteranceSegmenter.trimWordOverlap(previous: "Hello", next: "") == "")
    }

    @MainActor @Test func switchingUsesPersistedSelection() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(userDefaults: defaults)
        let orchestrator = CallOrchestrator(settingsStore: settings)
        for model in SpeechModel.catalog {
            settings.settings.speechModelID = model.id
            let restored = SettingsStore(userDefaults: defaults)
            orchestrator.selectSpeechEngine(for: restored.settings)
            #expect(orchestrator.speechEngine.name == model.name)
        }
        settings.settings.speechModelID = SpeechModel.appleID
        orchestrator.selectSpeechEngine(for: settings.settings)
        #expect(orchestrator.speechEngine is AppleSpeechEngine)
    }

    // Set CUE_STT_SMOKE_AUDIO to transcribe.cpp's samples/jfk.wav to exercise the real
    // download and dual-channel decoder. Ordinary CI never needs model weights.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CUE_STT_SMOKE_AUDIO"] != nil))
    func recognizeSpeechOnBothChannels() async throws {
        let environment = ProcessInfo.processInfo.environment
        let modelID = environment["CUE_STT_SMOKE_MODEL"] ?? "moonshine-streaming-tiny"
        let model = try #require(SpeechModel.catalog.first { $0.id == modelID })
        let audio = URL(filePath: try #require(environment["CUE_STT_SMOKE_AUDIO"]))
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = SpeechModelFiles(directory: directory)
        try await files.download(model) { _ in }
        #expect(files.contains(model))
        let engine = HandySpeechEngine(model: model, files: files) { Issue.record("\($0)") }
        let received = Mutex<[TranscriptionUpdate]>([])
        var inputs: [AudioChannel: AsyncStream<AVAudioPCMBuffer>.Continuation] = [:]
        for channel in AudioChannel.allCases {
            let (stream, input) = AsyncStream.makeStream(of: AVAudioPCMBuffer.self)
            inputs[channel] = input
            try await engine.startChannel(channel, audioStream: stream) { update in
                received.withLock { $0.append(update) }
            }
        }
        for channel in AudioChannel.allCases {
            let file = try AVAudioFile(forReading: audio)
            while file.framePosition < file.length {
                let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1600))
                try file.read(into: buffer)
                inputs[channel]?.yield(buffer)
            }
            if channel == .remoteSystem {
                let frames = AVAudioFrameCount(file.processingFormat.sampleRate)
                let silence = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
                silence.frameLength = silence.frameCapacity
                for index in 0..<Int(file.processingFormat.channelCount) {
                    silence.floatChannelData?[index].update(repeating: 0, count: Int(frames))
                }
                inputs[channel]?.yield(silence)
            }
        }
        // The remote speaker pauses while both inputs are still open. Coaching
        // needs a final phrase here. The mic's last phrase can flush at hangup.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(45))
        while clock.now < deadline && !received.withLock({ $0.contains { $0.channel == .remoteSystem && $0.isFinal } }) {
            try await Task.sleep(for: .milliseconds(50))
        }
        let remoteFinal = received.withLock { $0.contains { $0.channel == .remoteSystem && $0.isFinal } }
        #expect(remoteFinal)
        for input in inputs.values { input.finish() }
        await engine.finishAfterInputEnds()
        for channel in AudioChannel.allCases {
            let updates = received.withLock { $0.filter { $0.channel == channel } }
            #expect(updates.contains { !$0.isFinal && !$0.text.isEmpty })
            let text = updates.filter(\.isFinal).map(\.text).joined(separator: " ").lowercased()
            #expect(text.contains("country"))
            #expect(text.contains("you"))
        }
    }
}
