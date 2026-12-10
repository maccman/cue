import CryptoKit
import Foundation

public struct SpeechModelFiles: Sendable {
    public static let standard = SpeechModelFiles(directory: URL.applicationSupportDirectory
        .appending(path: "Cue/Speech Models", directoryHint: .isDirectory))
    let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    func location(for model: SpeechModel) -> URL {
        directory.appending(path: model.sha256 + ".gguf")
    }

    public func contains(_ model: SpeechModel) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: location(for: model).path)
        return attributes?[.size] as? Int64 == model.bytes
    }

    @concurrent public func download(
        _ model: SpeechModel,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        if contains(model) { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var lastError: Error = URLError(.cannotFindHost)
        for url in model.sources {
            try Task.checkCancellation()
            do {
                let delegate = ModelDownloadProgress(size: model.bytes, onProgress: onProgress)
                let (temp, response) = try await URLSession.shared.download(from: url, delegate: delegate)
                defer { try? FileManager.default.removeItem(at: temp) }
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw URLError(.badServerResponse)
                }
                try install(temp, model: model)
                return
            } catch {
                try Task.checkCancellation()
                lastError = error
            }
        }
        throw lastError
    }

    func install(_ file: URL, model: SpeechModel) throws {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var hash = SHA256()
        var length: Int64 = 0
        while let block = try input.read(upToCount: 1 << 20), !block.isEmpty {
            try Task.checkCancellation()
            hash.update(data: block)
            length += Int64(block.count)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard length == model.bytes, digest == model.sha256 else {
            throw SpeechModelError("The downloaded file did not match the catalog checksum.")
        }
        try Task.checkCancellation()
        let manager = FileManager.default
        let destination = location(for: model)
        // Stage on the destination volume before publishing the complete, verified file.
        let staging = directory.appending(path: UUID().uuidString + ".partial")
        try manager.moveItem(at: file, to: staging)
        defer { try? manager.removeItem(at: staging) }
        try Task.checkCancellation()
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: staging)
        } else {
            try manager.moveItem(at: staging, to: destination)
        }
    }
}

struct SpeechModelError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// URLSession invokes this delegate on a serial queue.
private final class ModelDownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let size: Int64
    let onProgress: @Sendable (Double) -> Void
    private var reportedPercent = -1

    init(size: Int64, onProgress: @escaping @Sendable (Double) -> Void) {
        self.size = size
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let fraction = min(1, Double(totalBytesWritten) / Double(size))
        let percent = Int(fraction * 100)
        if percent != reportedPercent {
            reportedPercent = percent
            onProgress(fraction)
        }
    }
}
