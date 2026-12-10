@preconcurrency import AVFoundation
import Foundation

public struct TranscriptionUpdate: Sendable {
    public let channel: AudioChannel
    public let text: String
    public let isFinal: Bool
    public let timestamp: Date

    public init(channel: AudioChannel, text: String, isFinal: Bool, timestamp: Date = Date()) {
        self.channel = channel
        self.text = text
        self.isFinal = isFinal
        self.timestamp = timestamp
    }
}

/// Pluggable local speech-to-text engine protocol.
/// Both Apple Speech and downloaded streaming models emit per-channel updates.
public protocol TranscriptionEngine: Sendable {
    var name: String { get }

    func startChannel(
        _ channel: AudioChannel,
        audioStream: sending AsyncStream<AVAudioPCMBuffer>,
        onUpdate: @escaping @Sendable (TranscriptionUpdate) -> Void
    ) async throws

    func updateVocabulary(_ terms: [String]) async

    /// Called after capture has closed both input streams.
    func finishAfterInputEnds() async

    func stopAll() async
}

public extension TranscriptionEngine {
    func finishAfterInputEnds() async { await stopAll() }

    func updateVocabulary(_ terms: [String]) async {}
}

/// Resamples captured PCM for either speech engine, including Bluetooth route changes.
enum SpeechAudioConverter {
    static func convert(
        _ buffer: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        to targetFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let sourceRate = buffer.format.sampleRate
        let targetRate = targetFormat.sampleRate
        guard sourceRate.isFinite, sourceRate > 0, targetRate.isFinite, targetRate > 0 else {
            return nil
        }

        if sourceRate == targetRate
            && buffer.format.channelCount == targetFormat.channelCount
            && buffer.format.commonFormat == targetFormat.commonFormat
            && buffer.format.isInterleaved == targetFormat.isInterleaved {
            return buffer
        }

        let ratio = targetRate / sourceRate
        let estimated = ceil(Double(buffer.frameLength) * ratio) + 64
        guard estimated.isFinite, estimated > 0, estimated <= 1_048_576 else {
            return nil
        }

        let outFrames = AVAudioFrameCount(estimated)
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(outFrames, 512)) else {
            return nil
        }

        final class InputBox: @unchecked Sendable {
            var consumed = false
            let buffer: AVAudioPCMBuffer
            init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        }
        let box = InputBox(buffer)

        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if box.consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            box.consumed = true
            outStatus.pointee = .haveData
            return box.buffer
        }

        guard error == nil, status != .error, output.frameLength > 0 else {
            return nil
        }
        return output
    }
}
