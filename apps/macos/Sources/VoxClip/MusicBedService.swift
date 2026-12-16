import Foundation
import Synchronization
import VoxClipCore
import VoxClipMedia

struct MusicBedInlineResult: Sendable {
    let placed: Project
    let entry: ProjectMusic
    let assetID: String
    let spentUSD: Decimal
}

enum MusicBedServiceError: LocalizedError, Equatable {
    case missingKey
    case pricingUnavailable
    case priceChanged(updatedUSD: Decimal)
    case recoveryUnavailable

    var errorDescription: String? {
        switch self {
        case .missingKey: "Add an ElevenLabs key to make an original track."
        case .pricingUnavailable: "Eleven Music pricing is unavailable right now."
        case .priceChanged(let updatedUSD): "Price updated to \(EditorModel.makeItDollars(updatedUSD)). Click Generate to hear again."
        case .recoveryUnavailable: "The saved paid track is no longer available on disk."
        }
    }
}

private final class MusicChargeFlag: Sendable {
    private let charged = Mutex(false)
    func claim() -> Bool {
        charged.withLock { already in
            guard !already else { return false }
            already = true
            return true
        }
    }
}

/// Headless paid-music pipeline shared by `MusicPanel` (`EditorModel+Music.swift`) and `PaidVersionService`.
/// Never opens the Music panel and never pushes a separate `"Add music"` undo step when used inline.
struct MusicBedService {
    var quote: @Sendable (String, Double) throws -> MusicQuote
    var compose: @Sendable (MusicQuote, @Sendable () async -> Void) async throws -> (data: Data, fileExtension: String)
    var dataRoot: @Sendable () -> URL

    init(quote: @escaping @Sendable (String, Double) throws -> MusicQuote,
         compose: @escaping @Sendable (MusicQuote, @Sendable () async -> Void) async throws -> (data: Data, fileExtension: String),
         dataRoot: @escaping @Sendable () -> URL) {
        self.quote = quote
        self.compose = compose
        self.dataRoot = dataRoot
    }

    init(client: ElevenMusicClient, dataRoot: @escaping @Sendable () -> URL) {
        self.quote = { prompt, seconds in try client.quote(prompt: prompt, clipSeconds: seconds) }
        self.compose = { quote, accepted in (try await client.compose(quote, accepted: accepted), "mp3") }
        self.dataRoot = dataRoot
    }

    // MARK: - Shared Basis Quote & Placement

    static func renderedSeconds(in basis: Project, clipID: String?) throws -> Double {
        let edit = try RenderCallerInputs.timeline(project: basis, clipID: clipID)
        let speed = clipID.flatMap { ClipControlsProject.controls(for: $0, in: basis)?.speed } ?? 1
        let timing = ClipSpeedTiming(speed: speed, timeline: edit, effects: ClipEffects.rendered(in: basis, clipID: clipID))
        return timing.rendered(edit.duration)
    }

    static func importing(_ data: Data, candidate: MusicCandidate, projectId: String, clipId: String?,
                          dataRoot: URL, mood: String?) async throws -> ProjectMusic {
        try await MusicAssetStore.importing(data, candidate: candidate, projectId: projectId, clipId: clipId, dataRoot: dataRoot, mood: mood)
    }

    static func place(_ entry: ProjectMusic, in basis: Project, clipID: String?,
                      musicShape: ClipPlanMusicShape?) throws -> (placed: Project, entry: ProjectMusic) {
        var shaped = entry
        shaped.clipId = clipID
        if let current = MusicProject.entry(for: clipID, in: basis) {
            shaped.gainDb = current.gainDb
            shaped.ducking = current.ducking
            shaped.duckDb = current.duckDb
            shaped.fadeInSeconds = current.fadeInSeconds
            shaped.fadeOutSeconds = current.fadeOutSeconds
        }
        if let musicShape {
            if let placedShape = try? musicShape.placing(shaped, in: basis, clipID: clipID) {
                shaped = placedShape
            } else if let whole = try? musicShape.wholeBed.placing(shaped, in: basis, clipID: clipID) {
                shaped = whole
            }
        }
        let uniqueEntry = MusicProject.unique(shaped, in: basis)
        let placed = try MusicProject.setting(uniqueEntry, clipId: clipID, in: basis)
        return (placed, uniqueEntry)
    }

    // MARK: - Recovery of Already-Paid Track on Disk

    static func storedTrack(assetID: String, projectID: String, dataRoot: URL) async -> ProjectMusic? {
        let reusable = await MusicAssetStore.reusableTracks(projectId: projectID, dataRoot: dataRoot)
        return reusable.first(where: { $0.track.id == assetID })?.track
    }

    static func hasStoredTrack(assetID: String, projectID: String, dataRoot: URL) -> Bool {
        guard UUID(uuidString: projectID) != nil else { return false }
        let folder = MusicRenderInput.root(dataRoot: dataRoot).appendingPathComponent(projectID, isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else {
            return false
        }
        for sidecar in files where sidecar.lastPathComponent.hasSuffix(".generated.json") {
            guard let data = try? Data(contentsOf: sidecar),
                  let stored = try? JSONDecoder().decode(MusicAssetStore.StoredTrack.self, from: data),
                  stored.track.id == assetID else { continue }
            let audioURL = MusicRenderInput.url(for: stored.track.asset, dataRoot: dataRoot)
            if FileManager.default.isReadableFile(atPath: audioURL.path) { return true }
        }
        return false
    }

    static func placeStoredTrack(assetID: String, in basis: Project, clipID: String?,
                                 musicShape: ClipPlanMusicShape?, dataRoot: URL) async throws -> (placed: Project, entry: ProjectMusic) {
        guard let stored = await storedTrack(assetID: assetID, projectID: basis.id, dataRoot: dataRoot) else {
            throw MusicBedServiceError.recoveryUnavailable
        }
        return try place(stored, in: basis, clipID: clipID, musicShape: musicShape)
    }

    // MARK: - Headless Inline Generation

    @MainActor func generateInline(basis: Project, clipID: String?, brief: String,
                                   musicShape: ClipPlanMusicShape?, approvedMaxUSD: Decimal,
                                   onAcceptedCharge: @escaping @MainActor (Decimal) -> Void,
                                   onPersistedAsset: @escaping @MainActor (String) -> Void) async throws -> MusicBedInlineResult {
        let seconds = try Self.renderedSeconds(in: basis, clipID: clipID)
        let quoted = try quote(brief, seconds)
        guard let price = quoted.estimate.usd else { throw MusicBedServiceError.pricingUnavailable }
        if price > approvedMaxUSD {
            throw MusicBedServiceError.priceChanged(updatedUSD: price)
        }

        let chargeFlag = MusicChargeFlag()
        let composed = try await compose(quoted) {
            guard chargeFlag.claim() else { return }
            await MainActor.run { onAcceptedCharge(price) }
        }

        let title = Self.trackTitle(for: brief)
        let candidate = MusicCandidate(id: "eleven-\(quoted.id.uuidString.lowercased())", source: .generated,
                                       title: title, license: .generated, fileExtension: composed.fileExtension,
                                       prompt: quoted.prompt, durationSeconds: Double(quoted.lengthSeconds),
                                       estimate: quoted.estimate)
        let stored = try await Self.importing(composed.data, candidate: candidate, projectId: basis.id,
                                                         clipId: clipID, dataRoot: dataRoot(), mood: title)
        onPersistedAsset(stored.id)

        let (placed, placedEntry) = try Self.place(stored, in: basis, clipID: clipID, musicShape: musicShape)
        return MusicBedInlineResult(placed: placed, entry: placedEntry, assetID: stored.id, spentUSD: price)
    }

    static func trackTitle(for brief: String) -> String {
        let trimmed = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Original track" }
        return String(trimmed.prefix(80))
    }

    // MARK: - Production Wiring

    @MainActor static func live(editor: EditorModel) -> MusicBedService? {
        let app = editor.app
        guard let shared = app.shared, let catalog = try? VoiceLabPriceCatalog.load(shared: shared) else { return nil }
        let region = ElevenLabsRegion(rawValue: app.string("transcription.elevenlabs.region", fallback: "default")) ?? .default
        let client = ElevenMusicClient(keys: app.secrets, catalog: catalog,
                                       spend: VoiceLabSpendLedger(locations: app.locations), region: region)
        let root = app.locations.root
        return MusicBedService(client: client, dataRoot: { root })
    }
}
