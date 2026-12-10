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
