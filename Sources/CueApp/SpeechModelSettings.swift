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

    func download(
        _ model: SpeechModel,
        force: Bool = false,
        onComplete: (@MainActor () -> Void)? = nil
    ) {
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
                try await files.download(model, force: force) { fraction in
                    Task { @MainActor in
                        if self.downloading == model.id { self.progress = fraction }
                    }
                }
                refresh()
                onComplete?()
            } catch where Task.isCancelled {
                refresh()
                return
            } catch {
                refresh()
                self.error = "\(model.name): \(error.localizedDescription)"
            }
        }
    }

    @discardableResult
    func remove(_ model: SpeechModel) -> Bool {
        guard downloading != model.id else { return false }
        error = nil
        do {
            try files.remove(model)
            refresh()
            return true
        } catch {
            refresh()
            self.error = "\(model.name): \(error.localizedDescription)"
            return false
        }
    }
}

struct SpeechModelSettings: View {
    @Binding var selection: String
    var downloads: ModelDownloads = .shared
    var onModelsChanged: @MainActor () -> Void = {}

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
                    modelRow(model)
                }
                if let error = downloads.error {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            let previous = downloads.installed
            downloads.refresh()
            if downloads.installed != previous {
                onModelsChanged()
            }
        }
    }

    private func modelRow(_ model: SpeechModel) -> some View {
        HStack {
            modelDetails(model)
            Spacer()
            modelActions(model)
        }
    }

    private func modelDetails(_ model: SpeechModel) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Link(model.name, destination: model.modelCard)
            let languages = model.languages.map { Locale.current.localizedString(forIdentifier: $0) ?? $0 }
            Text("\(languages.count == 1 ? languages[0] : "\(languages.count) locales") · \(ByteCountFormatter.string(fromByteCount: model.bytes, countStyle: .file))")
                .foregroundStyle(.secondary)
                .font(.caption)
                .help(languages.joined(separator: ", "))
        }
    }

    @ViewBuilder private func modelActions(_ model: SpeechModel) -> some View {
        if downloads.downloading == model.id {
            ProgressView(value: downloads.progress)
                .frame(width: 64)
                .accessibilityLabel("Download progress")
            Button("Cancel") { downloads.task?.cancel() }
        } else if downloads.installed.contains(model.id) {
            selectionButton(model.id)
            installedModelMenu(model)
        } else {
            Button("Download") {
                downloads.download(model, onComplete: onModelsChanged)
            }
            .disabled(downloads.downloading != nil)
        }
    }

    private func installedModelMenu(_ model: SpeechModel) -> some View {
        Menu {
            Button("Redownload", systemImage: "arrow.clockwise") {
                downloads.download(model, force: true, onComplete: onModelsChanged)
            }
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) {
                deleteModel(model)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(downloads.downloading != nil)
        .help("Manage downloaded model")
        .accessibilityLabel("Manage \(model.name)")
    }

    private func deleteModel(_ model: SpeechModel) {
        guard downloads.remove(model) else { return }
        if selection == model.id {
            selection = SpeechModel.appleID
        }
        onModelsChanged()
    }

    @ViewBuilder private func selectionButton(_ id: String) -> some View {
        if selection == id {
            Label("Selected", systemImage: "checkmark")
        } else {
            Button("Use model") { selection = id }
        }
    }
}
