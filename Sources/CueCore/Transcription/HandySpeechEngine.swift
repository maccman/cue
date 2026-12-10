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
        let decoder: StreamingSpeechChannel
        do {
            decoder = try StreamingSpeechChannel(path: files.location(for: model), channel: channel, stream: audioStream, onUpdate: onUpdate)
        } catch {
            throw Self.handleOpenFailure(error, model: model, files: files)
        }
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

    static func handleOpenFailure(
        _ error: Error,
        model: SpeechModel,
        files: SpeechModelFiles
    ) -> Error {
        let verified: Bool?
        do {
            verified = try files.verifyInstalled(model)
        } catch is CancellationError {
            return CancellationError()
        } catch {
            verified = nil
        }
        if verified == false {
            try? files.remove(model)
            return SpeechModelError(
                "\(model.name) appears corrupted and was removed. Re-download it in Settings → Transcription."
            )
        }
        return SpeechModelError(
            "Could not load \(model.name) (\(error.localizedDescription)). Try re-downloading it in Settings → Transcription."
        )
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

/// Pure segmentation state machine and overlap deduplicator for 16 kHz mono streaming ASR.
struct SpeechUtteranceSegmenter: Sendable {
    static let sampleRate = 16_000
    static let quietPowerThreshold: Float = 0.000001 // -60 dBFS
    static let preRollSamples = 3_200 // 200 ms
    static let normalPauseSamples = 11_200 // 700 ms
    static let softSplitMinSamples = sampleRate * 12 // 12 s
    static let softSplitPauseSamples = 1_600 // 100 ms brief pause in [12s, 15s)
    static let hardCapSamples = sampleRate * 15 // 15 s
    static let tailOverlapSamples = 6_400 // 400 ms

    enum SplitAction: Equatable, Sendable {
        case none
        case pause
        case hardCap(overlap: [Float])
    }

    struct ChunkStep: Equatable, Sendable {
        let preRoll: [Float]
        let shouldFeed: Bool
        let split: SplitAction
    }

    private(set) var preRoll: [Float] = []
    private(set) var recentTail: [Float] = []
    private(set) var utteranceSamples = 0
    private(set) var quietSamples = 0
    private(set) var overlapAnchorText: String?

    var hasActiveUtterance: Bool { utteranceSamples > 0 }

    mutating func process(_ samples: [Float]) -> ChunkStep {
        guard !samples.isEmpty else {
            return ChunkStep(preRoll: [], shouldFeed: false, split: .none)
        }
        let power = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)
        let quiet = power < Self.quietPowerThreshold

        var leadIn: [Float] = []
        if utteranceSamples == 0 {
            if quiet {
                Self.appendTail(&preRoll, samples: samples, limit: Self.preRollSamples)
                return ChunkStep(preRoll: [], shouldFeed: false, split: .none)
            }
            if !preRoll.isEmpty {
                leadIn = preRoll
                preRoll.removeAll(keepingCapacity: true)
            }
        }

        utteranceSamples += samples.count
        quietSamples = quiet ? quietSamples + samples.count : 0
        Self.appendTail(&recentTail, samples: samples, limit: Self.tailOverlapSamples)

        if quietSamples >= Self.normalPauseSamples ||
            (utteranceSamples >= Self.softSplitMinSamples && quietSamples >= Self.softSplitPauseSamples) {
            return ChunkStep(preRoll: leadIn, shouldFeed: true, split: .pause)
        }
        if utteranceSamples >= Self.hardCapSamples {
            return ChunkStep(preRoll: leadIn, shouldFeed: true, split: .hardCap(overlap: recentTail))
        }
        return ChunkStep(preRoll: leadIn, shouldFeed: true, split: .none)
    }

    func deduplicatedText(_ text: String) -> String {
        guard let anchor = overlapAnchorText else { return text }
        return Self.trimWordOverlap(previous: anchor, next: text)
    }

    mutating func completePauseOrEnd() {
        utteranceSamples = 0
        quietSamples = 0
        recentTail.removeAll(keepingCapacity: true)
        overlapAnchorText = nil
    }

    mutating func completeHardCapSplit(finalizedText: String, overlap: [Float]) {
        preRoll.removeAll(keepingCapacity: true)
        recentTail = overlap
        utteranceSamples = overlap.count
        quietSamples = 0
        overlapAnchorText = finalizedText.isEmpty ? nil : finalizedText
    }

    /// Trims 1...`maxWords` leading words from `next` when they match the trailing words of `previous`
    /// (case- and punctuation-insensitive), preserving the original formatting of the remaining text.
    static func trimWordOverlap(previous: String, next: String, maxWords: Int = 4) -> String {
        guard maxWords > 0 else { return next }
        let previousWords = normalizedTokens(in: previous)
        let nextWords = normalizedTokens(in: next)
        let limit = min(maxWords, previousWords.count, nextWords.count)
        guard limit > 0 else { return next }

        for count in stride(from: limit, through: 1, by: -1) {
            let prevSuffix = previousWords[(previousWords.count - count)...]
            let nextPrefix = nextWords[..<count]
            if zip(prevSuffix, nextPrefix).allSatisfy({ $0.normalized == $1.normalized }) {
                guard count < nextWords.count else { return "" }
                return String(next[nextWords[count].range.lowerBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return next
    }

    private struct WordToken {
        let normalized: String
        let range: Range<String.Index>
    }

    private static func normalizedTokens(in text: String) -> [WordToken] {
        var tokens: [WordToken] = []
        var index = text.startIndex
        while index < text.endIndex {
            while index < text.endIndex && text[index].isWhitespace {
                index = text.index(after: index)
            }
            guard index < text.endIndex else { break }
            let start = index
            while index < text.endIndex && !text[index].isWhitespace {
                index = text.index(after: index)
            }
            let slice = text[start..<index]
            let normalized = String(slice.lowercased().filter { $0.isLetter || $0.isNumber })
            if !normalized.isEmpty {
                tokens.append(WordToken(normalized: normalized, range: start..<index))
            }
        }
        return tokens
    }

    private static func appendTail(_ buffer: inout [Float], samples: [Float], limit: Int) {
        if samples.count >= limit {
            buffer = Array(samples.suffix(limit))
            return
        }
        buffer.append(contentsOf: samples)
        if buffer.count > limit {
            buffer.removeFirst(buffer.count - limit)
        }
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
    private var segmenter = SpeechUtteranceSegmenter()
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
        let step = segmenter.process(samples)
        guard step.shouldFeed else { return }
        if !step.preRoll.isEmpty {
            _ = try session.feed(step.preRoll)
        }
        if try session.feed(samples) {
            let preview = segmenter.deduplicatedText(try session.text())
            if preview != previousPreview {
                onUpdate(TranscriptionUpdate(channel: channel, text: preview, isFinal: false))
                previousPreview = preview
            }
        }
        // Finalize during the call so coaching receives complete phrases. Bound a
        // continuous monologue as well as families that retain the whole stream.
        switch step.split {
        case .none:
            break
        case .pause:
            try finishUtterance()
            try session.begin()
        case .hardCap(let overlap):
            let rawFinal = try finalizeCurrentSegment()
            try session.begin()
            if !overlap.isEmpty {
                _ = try session.feed(overlap)
            }
            segmenter.completeHardCapSplit(finalizedText: rawFinal, overlap: overlap)
        }
    }

    private func finishUtterance() throws {
        guard segmenter.hasActiveUtterance else { return }
        _ = try finalizeCurrentSegment()
        segmenter.completePauseOrEnd()
    }

    private func finalizeCurrentSegment() throws -> String {
        let raw = try session.finish()
        let final = segmenter.deduplicatedText(raw)
        if !final.isEmpty {
            onUpdate(TranscriptionUpdate(channel: channel, text: final, isFinal: true))
        } else if !previousPreview.isEmpty {
            onUpdate(TranscriptionUpdate(channel: channel, text: "", isFinal: false))
        }
        previousPreview = ""
        return raw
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
