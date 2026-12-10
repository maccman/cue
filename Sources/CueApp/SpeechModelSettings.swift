import CueCore
import SwiftUI

@MainActor @Observable
final class ModelDownloads {
    static let shared = ModelDownloads(files: .standard)
    private let files: SpeechModelFiles
    private(set) var installed: Set<String> = []
    var downloading: String?
    var progress = 0.0
    var error: String?
    @ObservationIgnored var task: Task<Void, Never>?

    init(files: SpeechModelFiles) {
        self.files = files
        refresh()
    }

    func refresh() {
        installed = Set(SpeechModel.catalog.filter(files.contains).map(\.id))
    }

    func download(_ model: SpeechModel) {
        guard downloading == nil else { return }
        downloading = model.id
        progress = 0
        error = nil
        task = Task {
            defer {
                downloading = nil
                task = nil
            }
            do {
                try await files.download(model) { fraction in
                    Task { @MainActor in
                        if self.downloading == model.id { self.progress = fraction }
                    }
                }
                installed.insert(model.id)
            } catch where Task.isCancelled {
                return
            } catch {
                self.error = "\(model.name): \(error.localizedDescription)"
            }
        }
    }
}

struct SpeechModelSettings: View {
    @Binding var selection: String
    var downloads: ModelDownloads = .shared

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("Apple Speech")
                    Spacer()
                    selectionButton(SpeechModel.appleID)
                }
            } footer: {
                Text("Cue uses the selected model when you start or resume a call. Audio stays on your Mac.")
            }

            Section("Downloadable models") {
                ForEach(SpeechModel.catalog) { model in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Link(model.name, destination: model.modelCard)
                            let languages = model.languages.map { Locale.current.localizedString(forIdentifier: $0) ?? $0 }
                            Text("\(languages.count == 1 ? languages[0] : "\(languages.count) locales") · \(ByteCountFormatter.string(fromByteCount: model.bytes, countStyle: .file))")
                                .foregroundStyle(.secondary)
                                .font(.caption)
                                .help(languages.joined(separator: ", "))
                        }
                        Spacer()
                        if downloads.downloading == model.id {
                            ProgressView(value: downloads.progress)
                                .frame(width: 64)
                                .accessibilityLabel("Download progress")
                            Button("Cancel") { downloads.task?.cancel() }
                        } else if downloads.installed.contains(model.id) {
                            selectionButton(model.id)
                        } else {
                            Button("Download") { downloads.download(model) }
                                .disabled(downloads.downloading != nil)
                        }
                    }
                }
                if let error = downloads.error {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            downloads.refresh()
        }
    }

    @ViewBuilder private func selectionButton(_ id: String) -> some View {
        if selection == id {
            Label("Selected", systemImage: "checkmark")
        } else {
            Button("Use model") { selection = id }
        }
    }
}
