@preconcurrency import AVFoundation
import CTranscribe
import Foundation

/// Each channel owns a model handle. transcribe.cpp allows one active stream per handle.
actor HandySpeechEngine: TranscriptionEngine {
    nonisolated let name: String
    let model: SpeechModel
    let files: SpeechModelFiles
    let onError: @Sendable (String) -> Void
    private var tasks: [AudioChannel: Task<Void, Never>] = [:]

    init(model: SpeechModel, files: SpeechModelFiles, onError: @escaping @Sendable (String) -> Void) {
        self.model = model
        self.files = files
        self.name = model.name
        self.onError = onError
    }

    func startChannel(
        _ channel: AudioChannel,
        audioStream: sending AsyncStream<AVAudioPCMBuffer>,
        onUpdate: @escaping @Sendable (TranscriptionUpdate) -> Void
    ) throws {
        guard tasks[channel] == nil else { throw SpeechModelError("This audio channel is already running.") }
        guard files.contains(model) else {
            throw SpeechModelError("Download \(name) in Settings → Transcription or choose another model.")
        }
        let decoder = try StreamingSpeechChannel(path: files.location(for: model), channel: channel, stream: audioStream, onUpdate: onUpdate)
        tasks[channel] = Task { [onError, name] in
            do {
                try await decoder.consume()
            } catch {
                if !Task.isCancelled {
                    onError("\(name) stopped transcribing \(channel.defaultSpeakerLabel): \(error.localizedDescription)")
                    await decoder.discardRemainingAudio()
                }
            }
        }
    }

    func finishAfterInputEnds() async {
        let running = tasks
        tasks.removeAll()
        for task in running.values { await task.value }
    }

    func stopAll() async {
        for task in tasks.values { task.cancel() }
        await finishAfterInputEnds()
    }
}

/// An actor per channel keeps inference off the UI and serializes access to each native session.
private actor StreamingSpeechChannel {
    private let stream: AsyncStream<AVAudioPCMBuffer>
    private let session: NativeSpeechSession
    private let channel: AudioChannel
    private let onUpdate: @Sendable (TranscriptionUpdate) -> Void
    private let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    private var converter: AVAudioConverter?
    private var queued: [Float] = []
    private var preRoll: [Float] = []
    private var utteranceSamples = 0
    private var quietSamples = 0
    private var previousPreview = ""

    init(path: URL, channel: AudioChannel, stream: sending AsyncStream<AVAudioPCMBuffer>,
         onUpdate: @escaping @Sendable (TranscriptionUpdate) -> Void) throws {
        self.stream = stream
        self.channel = channel
        self.onUpdate = onUpdate
        session = try NativeSpeechSession(path: path)
    }

    func consume() async throws {
        for await buffer in stream {
            try Task.checkCancellation()
            guard buffer.frameLength > 0 else { continue }
            if converter?.inputFormat != buffer.format {
                converter = AVAudioConverter(from: buffer.format, to: format)
            }
            guard let converter else { throw SpeechModelError("Could not convert the call audio to 16 kHz.") }
            if let converted = SpeechAudioConverter.convert(buffer, using: converter, to: format),
               let data = converted.floatChannelData?[0] {
                queued.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(converted.frameLength)))
            }
            // Feed 100 ms at a time, independent of microphone or tap buffer sizes.
            var offset = 0
            while queued.count - offset >= 1600 {
                try feed(Array(queued[offset..<offset + 1600]))
                offset += 1600
            }
            if offset > 0 { queued.removeFirst(offset) }
        }
        try Task.checkCancellation()
        if !queued.isEmpty { try feed(queued) }
        try finishUtterance()
    }

    // Capture can continue on the other channel after a decoder error. Keep
    // consuming this input so its producer cannot accumulate the rest of the call.
    func discardRemainingAudio() async {
        for await _ in stream {
            if Task.isCancelled { break }
        }
    }

    private func feed(_ samples: [Float]) throws {
        let power = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)
        let quiet = power < 0.000001 // -60 dBFS
        if utteranceSamples == 0 {
            if quiet {
                preRoll.append(contentsOf: samples)
                if preRoll.count > 3200 { preRoll.removeFirst(preRoll.count - 3200) }
                return
            }
            if !preRoll.isEmpty {
                _ = try session.feed(preRoll)
                preRoll.removeAll(keepingCapacity: true)
            }
        }
        utteranceSamples += samples.count
        quietSamples = quiet ? quietSamples + samples.count : 0
        if try session.feed(samples) {
            let preview = try session.text()
            if preview != previousPreview {
                onUpdate(TranscriptionUpdate(channel: channel, text: preview, isFinal: false))
                previousPreview = preview
            }
        }
        // Finalize during the call so coaching receives complete phrases. Bound a
        // continuous monologue as well as families that retain the whole stream.
        if quietSamples >= 11_200 || utteranceSamples >= 16_000 * 15 {
            try finishUtterance()
            try session.begin()
        }
    }

    private func finishUtterance() throws {
        guard utteranceSamples > 0 else { return }
        let final = try session.finish()
        if !final.isEmpty { onUpdate(TranscriptionUpdate(channel: channel, text: final, isFinal: true)) }
        else if !previousPreview.isEmpty { onUpdate(TranscriptionUpdate(channel: channel, text: "", isFinal: false)) }
        utteranceSamples = 0
        quietSamples = 0
        previousPreview = ""
    }
}

/// Owns both the native session and its model. Only its channel actor calls it.
private final class NativeSpeechSession {
    private let handle: OpaquePointer

    init(path: URL) throws {
        var opened: OpaquePointer?
        try Self.check(transcribe_open(path.path, nil, nil, &opened))
        guard let opened else { throw SpeechModelError("Could not open the speech model.") }
        handle = opened
        try begin() // Also checks the loaded model's streaming capability.
    }

    deinit { transcribe_session_free(handle) }

    func begin() throws {
        try Self.check(transcribe_stream_begin(handle, nil, nil))
    }

    func feed(_ samples: [Float]) throws -> Bool {
        var update = transcribe_stream_update()
        transcribe_stream_update_init(&update)
        try samples.withUnsafeBufferPointer { buffer in
            try Self.check(transcribe_stream_feed(handle, buffer.baseAddress, Int32(buffer.count), &update))
        }
        return update.result_changed || update.committed_changed || update.tentative_changed
    }

    func finish() throws -> String {
        try Self.check(transcribe_stream_finalize(handle, nil))
        return try text()
    }

    func text() throws -> String {
        var snapshot = transcribe_stream_text()
        transcribe_stream_text_init(&snapshot)
        try Self.check(transcribe_stream_get_text(handle, &snapshot))
        return snapshot.full_text.map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
    }

    private static func check(_ status: transcribe_status) throws {
        guard status == TRANSCRIBE_OK else {
            throw SpeechModelError(String(cString: transcribe_status_string(Int32(status.rawValue))))
        }
    }
}
