import Foundation

/// Streaming ASR entries and default GGUF files from cjpais/Handy at da0efb5e4327.
/// Each file is pinned to the catalog revision and SHA-256. See Resources/Licenses/Handy.txt.
public struct SpeechModel: Identifiable, Sendable {
    public static let appleID = "apple-speech"
    public let id: String
    public let name: String
    public let languages: [String]
    let revision: String
    let filename: String
    public let bytes: Int64
    let sha256: String
    let repository: String

    public var modelCard: URL { URL(string: "https://huggingface.co/\(repository)")! }
    var sources: [URL] {
        [modelCard.appending(path: "resolve/\(revision)/\(filename)"),
         URL(string: "https://blob.handy.computer")!.appending(path: "\(repository)/\(revision)/\(filename)")]
    }

    public static let catalog: [SpeechModel] = [
        SpeechModel(
            id: "parakeet-unified-en-0.6b", name: "Parakeet Unified English 0.6B",
            languages: ["en"],
            revision: "7e948f21b7bdbac698d3318db9d350f1096f3b6c", filename: "parakeet-unified-en-0.6b-Q8_0.gguf",
            bytes: 731357568, sha256: "4b50b6dd862bf6e346929aaf4f5eaacec003bfa3f56462d6c874b41ef2f38795",
            repository: "handy-computer/parakeet-unified-en-0.6b-gguf"
        ),
        SpeechModel(
            id: "nemotron-3.5-asr-streaming-0.6b", name: "Nemotron Streaming 3.5",
            languages: ["en-US", "en-GB", "es-US", "es-ES", "fr-FR", "fr-CA", "it-IT", "pt-BR", "pt-PT", "nl-NL", "de-DE", "tr-TR", "ru-RU", "ar-AR", "hi-IN", "ja-JP", "ko-KR", "vi-VN", "uk-UA", "pl-PL", "sv-SE", "cs-CZ", "nb-NO", "da-DK", "bg-BG", "fi-FI", "hr-HR", "sk-SK", "zh-CN", "hu-HU", "ro-RO", "et-EE"],
            revision: "6d44e540bc31b0de1dbe174a3cea87f53a7f22fb", filename: "nemotron-3.5-asr-streaming-0.6b-Q8_0.gguf",
            bytes: 751094240, sha256: "b94545b313b3223fda7b2857a52681da813935c2127643d1e9ff0c23d988089c",
            repository: "handy-computer/nemotron-3.5-asr-streaming-0.6b-gguf"
        ),
        SpeechModel(
            id: "Voxtral-Mini-4B-Realtime-2602", name: "Voxtral Mini 4B Realtime",
            languages: ["en", "fr", "es", "de", "ru", "zh", "ja", "it", "pt", "nl", "ar", "hi", "ko"],
            revision: "b3e1c979e3775cbd0a49a65878a0ec7f06789ed7", filename: "Voxtral-Mini-4B-Realtime-2602-Q8_0.gguf",
            bytes: 4731791648, sha256: "6fb22249463c1e7a600d920ad732e2dd0a231510e9db59fb8061d3d1d48d0c67",
            repository: "handy-computer/Voxtral-Mini-4B-Realtime-2602-gguf"
        ),
        SpeechModel(
            id: "multitalker-parakeet-streaming-0.6b-v1", name: "Parakeet Multitalker English",
            languages: ["en"],
            revision: "d9ed2931bc10058f79809bd88139a27c2ef09a53", filename: "multitalker-parakeet-streaming-0.6b-v1-Q8_0.gguf",
            bytes: 873443456, sha256: "cf83cedc6777d2528a4d2a8a4bf476174ef7e5c65b86bc6c955f4cc9f5951ac5",
            repository: "handy-computer/multitalker-parakeet-streaming-0.6b-v1-gguf"
        ),
        SpeechModel(
            id: "moonshine-streaming-medium", name: "Moonshine Streaming Medium",
            languages: ["en"],
            revision: "c722a9455a40a1844c3d25267dc84eff61d8dd84", filename: "moonshine-streaming-medium-Q8_0.gguf",
            bytes: 295793568, sha256: "f7c9564249b508f6012927ec4f9e536087da53a7047f858ca9975bea5f75299e",
            repository: "handy-computer/moonshine-streaming-medium-gguf"
        ),
        SpeechModel(
            id: "moonshine-streaming-small", name: "Moonshine Streaming Small",
            languages: ["en"],
            revision: "41444173ed8210852a883e046fadcfba3e7bfbae", filename: "moonshine-streaming-small-Q8_0.gguf",
            bytes: 198506848, sha256: "d03670f69629b649085d0f44a63d97668b4119117cc9611a4e4ad94341713dfc",
            repository: "handy-computer/moonshine-streaming-small-gguf"
        ),
        SpeechModel(
            id: "moonshine-streaming-tiny", name: "Moonshine Streaming Tiny",
            languages: ["en"],
            revision: "85ddff612fa3a2cf40b2f745abcfa90ef82f293b", filename: "moonshine-streaming-tiny-Q8_0.gguf",
            bytes: 50462816, sha256: "930e4622ad3a24158b91406c30c977fa6a26b34cb32d6ac3e57cfb23383a869e",
            repository: "handy-computer/moonshine-streaming-tiny-gguf"
        ),
        SpeechModel(
            id: "nemotron-labs-unified-asr-0.6b", name: "Nemotron Labs Unified ASR 0.6B",
            languages: ["bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it", "lv", "lt", "mt", "pl", "pt", "ro", "sk", "sl", "es", "sv", "ru", "uk"],
            revision: "b4e9896606dea32ab54d35ad8751e54864fb1af2", filename: "nemotron-labs-unified-asr-0.6b-Q8_0.gguf",
            bytes: 740361088, sha256: "53af479a0b724cf53a4c60931bac1808f5cee6d3c0fe52bbd29a310ad8fd662c",
            repository: "handy-computer/nemotron-labs-unified-asr-0.6b-gguf"
        ),
        SpeechModel(
            id: "nemotron-speech-streaming-en-0.6b", name: "Nemotron Speech Streaming English 0.6B",
            languages: ["en"],
            revision: "7d9b719206789e4068d87c6398262ab4dfd4e45d", filename: "nemotron-speech-streaming-en-0.6b-Q8_0.gguf",
            bytes: 729650176, sha256: "90d8c89714cd31efc88be62a40c6b2bea57e0cc2063af1ffe2c28f1a228ca110",
            repository: "handy-computer/nemotron-speech-streaming-en-0.6b-gguf"
        ),
    ]
}
