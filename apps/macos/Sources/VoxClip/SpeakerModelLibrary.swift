import Foundation
import Observation
import SwiftUI
import VoxClipCore
import VoxClipMedia

@MainActor @Observable final class SpeakerModelLibrary {
    var model: SpeakerModel?
    var installed = false
    var progress: ModelDownloadProgress?
    var message: String?
    private var downloadApproved = false
    @ObservationIgnored private unowned let app: AppModel
    @ObservationIgnored private var store: ModelStore?
    @ObservationIgnored private let embedder = DemotableCache<ONNXSpeakerEmbedder>()
    @ObservationIgnored private var downloadID: UUID?
    @ObservationIgnored var task: Task<Void, Never>?
    init(app: AppModel) { self.app = app }
    func load() async {
        guard let shared = app.shared else { return }
        do {
            let catalog = try SpeakerModelCatalog(shared: shared)
            model = catalog.entry
            if store == nil {
                store = ModelStore(catalog: catalog, locations: app.locations, namespace: .voiceLab, confirm: { [weak self] _, _ in
                    await MainActor.run { self?.consumeDownloadApproval() ?? false }
                })
            }
            installed = try await store?.verify(id: catalog.entry.id) == true
        } catch {
            installed = false; message = "The own-voice check model is unavailable. No audio was sent."
            await app.logFailure(error, context: .models)
        }
    }
    var downloadLicence: String {
        guard let model else { return "The own-voice check model is unavailable." }
        let bytes = ByteCountFormatter.string(fromByteCount: model.totalBytes, countStyle: .file)
        return "This model is published by \(model.publisher), not by VoxClip. It downloads from the publisher (\(bytes)) and runs on this Mac. Licence: \(model.license). By downloading you accept the publisher's terms."
    }
    private func consumeDownloadApproval() -> Bool {
        defer { downloadApproved = false }
        return downloadApproved && app.bool("voiceLab.enabled")
    }
    func cancelDownload() { downloadApproved = false; task?.cancel() }
    func download(approved: Bool) {
        guard approved, let model, let store, progress == nil, app.bool("voiceLab.enabled") else { return }
        downloadApproved = true
        progress = .init(modelID: model.id, receivedBytes: 0, totalBytes: model.totalBytes)
        let requestID = UUID(); downloadID = requestID
        message = nil
        task = Task {
            defer { if downloadID == requestID { downloadID = nil; progress = nil; task = nil } }
            do {
                try await store.install(id: model.id) { [weak library = self] update in
                    Task { @MainActor in
                        guard let library, library.downloadID == requestID else { return }
                        library.progress = update
                    }
                }
                try Task.checkCancellation()
                await load()
            } catch is CancellationError {} catch VoxClipError.cancelled {} catch {
                message = "The model could not be installed. Your videos and edits are still here. Retry when ready."
                await app.logFailure(error, context: .models)
            }
        }
    }
    func remove() {
        guard let model, let store, progress == nil else { return }
        task = Task {
            do { try await store.remove(id: model.id); embedder.removeAll(); installed = false }
            catch {
                message = "The model could not be removed."
                await app.logFailure(error, context: .models)
            }
            task = nil
        }
    }
    func check(language: String = "en") async throws -> VoiceSpeakerCheck {
        guard let shared = app.shared else { return .unavailable }
        let model = try SpeakerModelCatalog(shared: shared).entry
        guard model.calibratedThreshold(language: language) != nil else { return .unavailable }
        let directory = model.directory(app.locations)
        do {
            _ = try await Task.detached(priority: .utility) { try model.verifiedFiles(at: directory) }.value
            let loaded = try await embedder.value {
                try await Task.detached(priority: .utility) { try ONNXSpeakerEmbedder(model: model, directory: directory) }.value
            }
            installed = true
            return try await loaded.speakerCheck(language: language)
        } catch { embedder.removeAll(); installed = false; return .unavailable }
    }
    /// Lets go of the loaded speaker model, under memory pressure: an idle one is freed and the next check loads it again;
    /// one a running check or a use guard still holds is reused by the next check rather than loaded a second time.
    func forgetLoadedModel() { embedder.demote() }

    func useGuard(store: VoiceConsentStore, recordID: String) async throws -> VoiceUseGuard {
        let record = try await store.load(recordID)
        return VoiceUseGuard(store: store, check: try await check(language: record.language))
    }
}

/// One loaded instance, held strongly until `demote` (memory pressure) leaves only a weak reference: while something else
/// still holds it, `value` returns that same instance instead of loading another; once nothing does, it is freed and the
/// next `value` loads again. `removeAll` forgets it either way (a removed model, a failed load).
@MainActor final class DemotableCache<Value: AnyObject> {
    private var strong: Value?
    private weak var live: Value?
    func value(loading load: () async throws -> Value) async rethrows -> Value {
        if let value = strong ?? live { strong = value; return value }
        let value = try await load()
        strong = value; live = value
        return value
    }
    func demote() { strong = nil }
    func removeAll() { strong = nil; live = nil }
}

@MainActor struct SpeakerModelRows: View {
    let app: AppModel
    private var library: SpeakerModelLibrary { app.speakerModelLibrary }
    var body: some View {
        Section("Own-voice check · on this Mac") {
            if let model = library.model {
                Text(model.displayName).fontWeight(.medium)
                Text("\(ByteCountFormatter.string(fromByteCount: model.totalBytes, countStyle: .file)) · \(model.license)").font(.caption)
                Text(model.attribution).font(.caption2).textSelection(.enabled)
                Text("Runs on this Mac using CPU only. No audio leaves this Mac for the speaker check.").font(.caption)
                Text(model.calibratedThreshold() == nil ? "The speaker check is not ready yet. Creating a voice is unavailable." : "English speaker checks are available. Estonian is not available yet. Check your own voice with this Mac's microphone before relying on the check.").font(.caption)
                if let progress = library.progress {
                    ProgressView(value: Double(progress.receivedBytes), total: Double(max(1, progress.totalBytes)))
                    Text(progress.verifying ? "Verifying download…" : "Downloading \(ByteCountFormatter.string(fromByteCount: progress.receivedBytes, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: progress.totalBytes, countStyle: .file))").font(.caption)
                    Button("Cancel") { library.cancelDownload() }
                } else if library.installed {
                    Text("Installed ✓")
                    Button("Remove") { library.remove() }.disabled(app.voiceLabSession.busy || app.voiceLabSession.recorder.recording)
                } else {
                    Text(library.downloadLicence).font(.caption)
                    Link("Source page", destination: model.sourcePage)
                    Button("Download") { library.download(approved: true) }.disabled(app.voiceLabSession.busy || !app.bool("voiceLab.enabled"))
                }
            }
            if let message = library.message { Text(message).font(.caption) }
        }
        .task { await library.load() }
    }
}
