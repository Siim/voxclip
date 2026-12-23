import Foundation
import Synchronization
import VoxClipCore
import VoxClipMedia

struct VoiceTakeInlineResult: Sendable {
    let placed: Project
    let assetID: String
    let spentUSD: Decimal
    let segments: [VoiceLabSegment]
    let assets: [VoiceLabAsset]
    let voice: VoiceLabVoiceReference?
    let videoAssets: [VoiceLabVideoAsset]
}

struct VoiceTakeRecovery: Codable, Sendable, Equatable {
    let assetID: String
    let segments: [VoiceLabSegment]
    let assets: [VoiceLabAsset]
    let voice: VoiceLabVoiceReference?
    let videoAssets: [VoiceLabVideoAsset]
    let cutWordIDs: [String]
    let corrections: [String: String]
    let clipID: String

    var localCommands: [EditCommand] {
        var commands: [EditCommand] = []
        if !cutWordIDs.isEmpty { commands.append(.cutSelection(ids: cutWordIDs)) }
        for (id, text) in corrections.sorted(by: { $0.key < $1.key }) {
            commands.append(.correct(id: id, text: text))
        }
        return commands
    }
}

enum VoiceTakeServiceError: LocalizedError, Equatable {
    case missingKey
    case voiceLabDisabled
    case noVerifiedVoice
    case invalidWords
    case noSourceAudio
    case nothingToVoice
    case priceUnavailable
    case priceChanged(updatedUSD: Decimal)
    case monthlyCapReached
    case blocked(String)
    case noUsableTake(String)
    case recoveryUnavailable

    var errorDescription: String? {
        switch self {
        case .missingKey: "Add an ElevenLabs key in Settings to generate a voice take."
        case .voiceLabDisabled: "Turn on Voice Lab Rewrite in Settings to generate a voice take."
        case .noVerifiedVoice: "Verify a voice in Settings › Voices to generate a voice take."
        case .invalidWords: "The words for this version are no longer available in this clip."
        case .noSourceAudio: "Source audio is unavailable for this recording."
        case .nothingToVoice: "There are no words to revoice for this version."
        case .priceUnavailable: "Voice Lab pricing is unavailable right now."
        case .priceChanged(let updatedUSD): "Price updated to \(EditorModel.makeItDollars(updatedUSD)). Click Generate to hear again."
        case .monthlyCapReached: "This exceeds your monthly ElevenLabs Voice Lab cap."
        case .blocked(let reason): reason
        case .noUsableTake(let reason): reason.isEmpty ? "No usable voice take was produced. Your paid audio is kept." : reason
        case .recoveryUnavailable: "The saved paid take is no longer available on disk."
        }
    }
}

private final class SpentAccumulator: Sendable {
    private let value = Mutex<Decimal>(0)
    func add(_ amount: Decimal) { value.withLock { $0 += amount } }
    var total: Decimal { value.withLock { $0 } }
}

private final class ReportedAssetSet: Sendable {
    private let value = Mutex<Set<String>>([])
    func claim(_ id: String) -> Bool { value.withLock { $0.insert(id).inserted } }
}

/// Headless voice-take pipeline shared by `RewriteSession` / `ClipTakePlan` and `PaidVersionService`.
/// Never opens `editor.openRewrite` and never mutates live `editor.project`.
struct VoiceTakeService {
    struct Runtime {
        let storage: VoiceLabTakeStorage
        let dataRoot: URL
        let client: ElevenLabsVoiceLab
        let store: VoiceConsentStore
        let speaker: VoiceSpeakerCheck
        let localTiming: VoiceLabLocalTiming?
        let sourceURL: URL
        let resolveVoice: @MainActor (Project) async throws -> (recordID: String, modelID: String)
        let readCap: @MainActor () async throws -> VoiceLabMonthlyCap?
        let rateSamples: @MainActor (Project, String, String) -> [VoiceLabRateSample]
        let prepareDurationRender: VideoDurationRenderPreparer?
        let makeInput: (@MainActor (Project, VoiceLabOutputScope, String, String, AudioEnvelope, ClipTakePlan.Phrase) async throws -> VoiceLabTakeInput)?
        let now: @Sendable () -> Date
        let isCurrent: @Sendable () async -> Bool

        init(storage: VoiceLabTakeStorage, dataRoot: URL, client: ElevenLabsVoiceLab, store: VoiceConsentStore,
             speaker: VoiceSpeakerCheck, localTiming: VoiceLabLocalTiming? = nil, sourceURL: URL,
             resolveVoice: @escaping @MainActor (Project) async throws -> (recordID: String, modelID: String),
             readCap: @escaping @MainActor () async throws -> VoiceLabMonthlyCap? = { nil },
             rateSamples: @escaping @MainActor (Project, String, String) -> [VoiceLabRateSample] = { _, _, _ in [] },
             prepareDurationRender: VideoDurationRenderPreparer? = nil,
             makeInput: (@MainActor (Project, VoiceLabOutputScope, String, String, AudioEnvelope, ClipTakePlan.Phrase) async throws -> VoiceLabTakeInput)? = nil,
             now: @escaping @Sendable () -> Date = { Date() },
             isCurrent: @escaping @Sendable () async -> Bool = { true }) {
            self.storage = storage; self.dataRoot = dataRoot; self.client = client; self.store = store
            self.speaker = speaker; self.localTiming = localTiming; self.sourceURL = sourceURL
            self.resolveVoice = resolveVoice; self.readCap = readCap; self.rateSamples = rateSamples
            self.prepareDurationRender = prepareDurationRender; self.makeInput = makeInput
            self.now = now; self.isCurrent = isCurrent
        }
    }

    var generate: @MainActor (Project, String, [String], String, AudioEnvelope, Decimal,
                              @escaping @MainActor (Decimal) -> Void,
                              @escaping @MainActor (String) -> Void) async throws -> VoiceTakeInlineResult
    var hasRecoverableAsset: @MainActor (String, Project) -> Bool
    var recover: @MainActor (String, Project) async throws -> VoiceTakeInlineResult
    var hasVerifiedVoice: @MainActor (Project) -> Bool?

    init(generate: @escaping @MainActor (Project, String, [String], String, AudioEnvelope, Decimal,
                                         @escaping @MainActor (Decimal) -> Void,
                                         @escaping @MainActor (String) -> Void) async throws -> VoiceTakeInlineResult,
         hasRecoverableAsset: @escaping @MainActor (String, Project) -> Bool = { _, _ in false },
         recover: @escaping @MainActor (String, Project) async throws -> VoiceTakeInlineResult = { _, _ in throw VoiceTakeServiceError.recoveryUnavailable },
         hasVerifiedVoice: @escaping @MainActor (Project) -> Bool? = { _ in true }) {
        self.generate = generate
        self.hasRecoverableAsset = hasRecoverableAsset
        self.recover = recover
        self.hasVerifiedVoice = hasVerifiedVoice
    }

    @MainActor func generateInline(basis: Project, clipID: String, wordIDs: [String], replacementText: String,
                                   envelope: AudioEnvelope, approvedMaxUSD: Decimal,
                                   onAcceptedCharge: @escaping @MainActor (Decimal) -> Void,
                                   onPersistedAsset: @escaping @MainActor (String) -> Void) async throws -> VoiceTakeInlineResult {
        try await generate(basis, clipID, wordIDs, replacementText, envelope, approvedMaxUSD, onAcceptedCharge, onPersistedAsset)
    }

    // MARK: - Shared Interactive & Headless Primitives

    static func makeStorage(projectID: String, dataRoot: URL) -> VoiceLabTakeStorage {
        let paidRoot = dataRoot.appendingPathComponent("VoiceLab", isDirectory: true)
        let scratchRoot = dataRoot.appendingPathComponent("VoiceLabScratch", isDirectory: true)
        return VoiceLabTakeStorage(projectId: projectID, paidRoot: paidRoot, scratchRoot: scratchRoot)
    }

    static func makeLocalTiming(locations: DataLocations, scratchRoot: URL) -> VoiceLabLocalTiming {
        VoiceLabLocalTimingSource.onDevice(locations: locations,
                                           scratch: scratchRoot.appendingPathComponent("timing", isDirectory: true))
    }

    @MainActor static func makeTakeBackend(client: ElevenLabsVoiceLab, store: VoiceConsentStore, speaker: VoiceSpeakerCheck,
                                           storage: VoiceLabTakeStorage, localTiming: VoiceLabLocalTiming?,
                                           acceptedCharge: @escaping @Sendable (Decimal) async -> Void,
                                           isCurrent: @escaping @Sendable () async -> Bool) -> (Int, @escaping VoiceLabTakeDispatchBoundary) -> ClipTakePlan.Backend {
        { count, dispatch in
            let runs = (0..<count).map { _ in
                VoiceLabTakeRun(client: client, store: store, speaker: speaker, storage: storage,
                                dispatchIfCurrent: dispatch, localTiming: localTiming,
                                acceptedCharge: acceptedCharge, inputsAreCurrent: isCurrent)
            }
            return ClipTakePlan.Backend(runs: runs)
        }
    }

    static func planWindows(basis: Project, scope: VoiceLabOutputScope, envelope: AudioEnvelope,
                            hunks: [VoiceLabDiffHunk]) -> [PlacedOrRefused] {
        VoiceLabWindowPlanner.placeAll(project: basis, scope: scope, envelope: envelope, hunks: hunks)
    }

    @MainActor static func planPhrases(basis: Project, scope: VoiceLabOutputScope, envelope: AudioEnvelope,
                            hunks: [VoiceLabDiffHunk]) throws -> [ClipTakePlan.Phrase] {
        let placed = planWindows(basis: basis, scope: scope, envelope: envelope, hunks: hunks)
        let texts = Dictionary(RewriteSession.corrected(basis).map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
        var phrases: [ClipTakePlan.Phrase] = []
        for result in placed {
            switch result {
            case .refused(let index, _, let reason):
                throw ClipTakePlan.Failure.placement(reason, index: index)
            case .placed(let indices, let hunk, let window):
                let leftBridge = window.leftBridgeWordIds.compactMap { texts[$0] }
                let rightBridge = window.rightBridgeWordIds.compactMap { texts[$0] }
                let words = leftBridge + hunk.newTokens + rightBridge
                let shift = leftBridge.flatMap { EditingPrimitives.splitWords($0) }.count
                phrases.append(ClipTakePlan.Phrase(id: phrases.count, indices: indices, text: words.joined(separator: " "),
                                                   audioTags: VoiceLabAudioTags.shifted(hunk.audioTags, by: shift), window: window))
            }
        }
        guard !phrases.isEmpty else { throw ClipTakePlan.Failure.nothingToVoice }
        guard phrases.count <= ClipTakePlan.maximumPhrases else { throw ClipTakePlan.Failure.tooManyPhrases(count: phrases.count) }
        var final = basis
        final.edits.cutWordIds += hunks.filter { $0.kind == .cut }.flatMap(\.sourceWordIds)
        try VoiceLabRenderContract.validatePlacement(final, scope: scope, windows: phrases.map(\.window))
        let estimates = try ClipTakePlan.validateSpeechAvailability(phrases, project: final, scope: scope)
        for index in phrases.indices { phrases[index].estimatedVoicedSeconds = estimates[phrases[index].id] }
        return phrases
    }

    @MainActor static func makeInputMaker(basis: Project, scope: VoiceLabOutputScope, sourceURL: URL,
                                          recordID: String, modelID: String, envelope: AudioEnvelope,
                                          checksGeneratedSpeaker: Bool,
                                          rateSamples: @escaping @MainActor (String) -> [VoiceLabRateSample],
                                          model: @escaping @MainActor () -> String) throws -> @MainActor (ClipTakePlan.Phrase) async throws -> VoiceLabTakeInput {
        guard let audio = basis.media.source.audio else { throw RewriteSessionError.noSourceAudio }
        let sampleRate = Double(audio.sampleRate)
        let sampleCount = basis.media.source.durationSeconds * sampleRate
        let frames = Int64(EditingPrimitives.jsRound(sampleCount))
        let correctedItems = RewriteSession.corrected(basis)
        let timingInputs = RewriteReview.Inputs(transcript: correctedItems, project: basis, scope: scope,
                                                envelope: envelope, prices: nil, synthesisModel: modelID)
        let timingItems = RewriteReview.timingTranscript(timingInputs)
        let speakingRate = try VoiceLabPhraseTiming.speakingRate(transcript: timingItems)
        let pauseProfile = VoiceLabPauseProfile.measure(items: timingItems, envelope: envelope, start: 0, end: .greatestFiniteMagnitude)
        let sourceLevels = RewriteSourceLevels()
        return { phrase in
            let activeModelID = model()
            let silence = try VoiceLabWindowPlanner.lendableSilence(project: basis, scope: scope, window: phrase.window)
            let timing = try VoiceLabPaceMatching.measure(text: phrase.text, rate: speakingRate, window: phrase.window,
                incomingSilence: silence.incoming, outgoingSilence: silence.outgoing,
                sourceSampleRate: audio.sampleRate, supportsPace: activeModelID != "eleven_v4", hardJoinSmoothing: true,
                audioTags: phrase.audioTags, modelID: activeModelID, sourceItems: timingItems, sourceEnvelope: envelope,
                rateMultiplier: VoiceLabWordingFit.multiplier(rateSamples(activeModelID)))
            let levels = try await sourceLevels.levels(source: sourceURL, frames: frames, sampleRate: audio.sampleRate)
            let source = try await VoiceLabSourceAudio.rewriteSource(source: sourceURL, frames: frames, sampleRate: audio.sampleRate,
                window: phrase.window, incomingSilence: silence.incoming, outgoingSilence: silence.outgoing,
                items: correctedItems, envelope: levels)
            var input = VoiceLabTakeInput(text: phrase.text, modelID: activeModelID, recordID: recordID,
                language: basis.transcript?.language ?? "en", seed: UInt32.random(in: 0...UInt32.max),
                contentKey: basis.media.source.contentKey, source: source.excerpt, sourceEnvelope: source.envelope,
                sourceSampleRate: audio.sampleRate, items: correctedItems, cutWordIDs: Set(basis.edits.cutWordIds),
                window: phrase.window, incomingSilence: silence.incoming, outgoingSilence: silence.outgoing,
                providerConsent: true, pace: timing.pace, audioTags: phrase.audioTags, checksGeneratedSpeaker: checksGeneratedSpeaker)
            input.pauseProfile = pauseProfile
            return input
        }
    }

    @MainActor static func durationRenderPreparer(for editor: EditorModel,
                                                  isCurrent: @escaping @MainActor () -> Bool = { true },
                                                  expectedScope: (@MainActor () -> VoiceLabOutputScope)? = nil,
                                                  requireUnchangedLiveProject: Bool = false) -> VideoDurationRenderPreparer {
        { [weak editor] proposed, outputScope in
            guard let editor, isCurrent() else { throw VoiceLabProjectError.staleRenderContract }
            if let expectedScope, outputScope != expectedScope() { throw VoiceLabProjectError.staleRenderContract }
            let original = editor.project
            guard proposed.id == original.id, proposed.media == original.media,
                  proposed.transcript == original.transcript else { throw VoiceLabProjectError.staleRenderContract }
            try Task.checkCancellation()
            guard let transcript = proposed.transcript else { throw VoiceLabProjectError.invalidSegment }
            let edits = proposed.edits
            let target: ExportTarget
            let clipID: String?
            switch outputScope {
            case .full: target = .fullEdit; clipID = nil
            case .clip(let id): target = .clip(id); clipID = id
            }
            let pauses = try detectPauses(transcript.words, thresholdSeconds: edits.pauseThresholdSeconds)
            let state = EditState(transcript: transcript, pauses: pauses,
                                  pauseThresholdSeconds: edits.pauseThresholdSeconds, pauseKeepSeconds: edits.pauseKeepSeconds,
                                  cutWordIds: Set(edits.cutWordIds), cutPauseIds: Set(edits.cutPauseIds),
                                  corrections: edits.corrections, clips: edits.clips, activeClipId: clipID, cutEdges: edits.cutEdges)
            let snapshot = EditorRenderSnapshot(project: proposed, state: state, plan: nil)
            let request = try await editor.renderRequest(target: target, snapshot: snapshot)
            try Task.checkCancellation()
            guard isCurrent(),
                  (!requireUnchangedLiveProject || editor.project == original),
                  request.voiceLab?.project == proposed,
                  request.voiceLab?.scope == outputScope else { throw VoiceLabProjectError.staleRenderContract }
            return request
        }
    }

    // MARK: - Recovery Persistence

    private static func recoveryURL(assetID: String, projectID: String, dataRoot: URL) -> URL? {
        let safeProject = projectID.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeAsset = assetID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safeProject.isEmpty, !safeAsset.isEmpty,
              !safeProject.contains("/"), !safeProject.contains(".."),
              !safeAsset.contains("/"), !safeAsset.contains("..") else { return nil }
        return dataRoot
            .appendingPathComponent("VoiceLabPaidVersions", isDirectory: true)
            .appendingPathComponent(safeProject, isDirectory: true)
            .appendingPathComponent("\(safeAsset).json", isDirectory: false)
    }

    static func saveRecovery(_ recovery: VoiceTakeRecovery, projectID: String, dataRoot: URL) throws {
        guard let url = recoveryURL(assetID: recovery.assetID, projectID: projectID, dataRoot: dataRoot) else {
            throw VoiceTakeServiceError.recoveryUnavailable
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(recovery)
        try data.write(to: url, options: .atomic)
    }

    static func loadRecovery(assetID: String, projectID: String, dataRoot: URL) -> VoiceTakeRecovery? {
        guard let url = recoveryURL(assetID: assetID, projectID: projectID, dataRoot: dataRoot),
              let data = try? Data(contentsOf: url),
              let recovery = try? JSONDecoder().decode(VoiceTakeRecovery.self, from: data) else { return nil }
        let paidRoot = dataRoot.appendingPathComponent("VoiceLab", isDirectory: true)
        let allAssetsPresent = recovery.assets.allSatisfy { asset in
            FileManager.default.isReadableFile(atPath: paidRoot.appendingPathComponent(asset.file).path)
        }
        let allVideosPresent = recovery.videoAssets.allSatisfy { asset in
            FileManager.default.isReadableFile(atPath: paidRoot.appendingPathComponent(asset.file).path)
        }
        return allAssetsPresent && allVideosPresent ? recovery : nil
    }

    /// The files of every take this project can still place for free.
    static func recoverableFiles(projectID: String, dataRoot: URL) -> Set<String> {
        guard let folder = recoveryURL(assetID: "take", projectID: projectID, dataRoot: dataRoot)?.deletingLastPathComponent(),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        return names.filter { $0.hasSuffix(".json") }.reduce(into: []) { files, name in
            guard let recovery = loadRecovery(assetID: String(name.dropLast(5)), projectID: projectID, dataRoot: dataRoot) else { return }
            files.formUnion(recovery.assets.map(\.file) + recovery.videoAssets.map(\.file))
        }
    }

    static func placeRecovered(assetID: String, on basis: Project, dataRoot: URL) throws -> VoiceTakeInlineResult {
        guard let recovery = loadRecovery(assetID: assetID, projectID: basis.id, dataRoot: dataRoot) else {
            throw VoiceTakeServiceError.recoveryUnavailable
        }
        let placed = try VoiceLabPlacement.apply(to: basis, segments: recovery.segments, assets: recovery.assets,
                                                 voice: recovery.voice, scope: .clip(recovery.clipID),
                                                 localCommands: recovery.localCommands, videoAssets: recovery.videoAssets)
        return VoiceTakeInlineResult(placed: placed, assetID: recovery.assetID, spentUSD: 0,
                                     segments: recovery.segments, assets: recovery.assets,
                                     voice: recovery.voice, videoAssets: recovery.videoAssets)
    }

    // MARK: - Headless Inline Execution

    @MainActor static func runInline(runtime: Runtime, basis: Project, clipID: String, wordIDs: [String],
                                     replacementText: String, envelope: AudioEnvelope, approvedMaxUSD: Decimal,
                                     onAcceptedCharge: @escaping @MainActor (Decimal) -> Void,
                                     onPersistedAsset: @escaping @MainActor (String) -> Void) async throws -> VoiceTakeInlineResult {
        guard let transcript = basis.transcript else { throw VoiceTakeServiceError.invalidWords }
        guard basis.media.source.audio != nil else { throw VoiceTakeServiceError.noSourceAudio }
        guard let clip = basis.edits.clips.first(where: { $0.id == clipID }) else { throw VoiceTakeServiceError.invalidWords }

        let allWords = RewriteSession.corrected(basis)
        let positionsByID = Dictionary(allWords.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let wantedSet = Set(wordIDs)
        let positions = wantedSet.compactMap { positionsByID[$0] }
        guard !wantedSet.isEmpty, positions.count == wantedSet.count,
              let first = positions.min(), let last = positions.max(),
              clip.playPartIndices(in: transcript.words)?.contains(where: { $0.contains(first) && $0.contains(last) }) == true,
              Set(allWords[first...last].filter { $0.kind == .word }.map(\.id)) == wantedSet else {
            throw VoiceTakeServiceError.invalidWords
        }

        let selectedSource = Array(allWords[first...last])
        let diff = try VoiceLabWordDiff.diff(source: selectedSource, newText: replacementText)
        let cutSet = Set(basis.edits.cutWordIds)
        var cutWordIDs: [String] = []
        var corrections: [String: String] = [:]
        var localCommands: [EditCommand] = []
        for hunk in diff.hunks {
            switch hunk.kind {
            case .cut:
                let fresh = hunk.sourceWordIds.filter { !cutSet.contains($0) }
                if !fresh.isEmpty {
                    cutWordIDs += fresh
                    localCommands.append(.cutSelection(ids: fresh))
                }
            case .textOnly:
                for (id, text) in zip(hunk.sourceWordIds, hunk.correctedTexts) {
                    let current = basis.edits.corrections[id] ?? transcript.words.first(where: { $0.id == id })?.text
                    if current != text {
                        corrections[id] = text
                        localCommands.append(.correct(id: id, text: text))
                    }
                }
            case .voice:
                break
            }
        }
        let voiceHunks = diff.hunks.filter { $0.kind == .voice }
        guard !voiceHunks.isEmpty else { throw VoiceTakeServiceError.nothingToVoice }

        let scope: VoiceLabOutputScope = .clip(clipID)
        let reviewedBasis = try VoiceLabPlacement.reviewProject(from: basis, localCommands: localCommands)
        let phrases = try planPhrases(basis: reviewedBasis, scope: scope, envelope: envelope, hunks: voiceHunks)
        let (recordID, modelID) = try await runtime.resolveVoice(reviewedBasis)

        let makePhraseInput: @MainActor (ClipTakePlan.Phrase) async throws -> VoiceLabTakeInput
        if let customMaker = runtime.makeInput {
            makePhraseInput = { phrase in
                try await customMaker(reviewedBasis, scope, recordID, modelID, envelope, phrase)
            }
        } else {
            makePhraseInput = try makeInputMaker(basis: reviewedBasis, scope: scope, sourceURL: runtime.sourceURL,
                                                 recordID: recordID, modelID: modelID, envelope: envelope,
                                                 checksGeneratedSpeaker: false,
                                                 rateSamples: { model in runtime.rateSamples(reviewedBasis, recordID, model) },
                                                 model: { modelID })
        }

        var inputs: [VoiceLabTakeInput] = []
        for phrase in phrases {
            try Task.checkCancellation()
            inputs.append(try await makePhraseInput(phrase))
        }
        try ClipTakePlan.validateRun(inputs)

        let spent = SpentAccumulator()
        let reportedAssets = ReportedAssetSet()
        let runs: [VoiceLabTakeRun] = phrases.indices.map { _ in
            VoiceLabTakeRun(client: runtime.client, store: runtime.store, speaker: runtime.speaker,
                            storage: runtime.storage,
                            dispatchIfCurrent: { _, start in try start() },
                            localTiming: runtime.localTiming,
                            acceptedCharge: { amount in
                                spent.add(amount)
                                await MainActor.run { onAcceptedCharge(amount) }
                            },
                            inputsAreCurrent: runtime.isCurrent)
        }

        let verdicts = await runs[0].screenGuard(inputs)
        for verdict in verdicts {
            if case .blocked(let error) = verdict {
                throw VoiceTakeServiceError.blocked(ClipTakePlan.blockedCopy(.consent(error)))
            }
        }

        let batchRun = VoiceLabTakeBatchRun(runs: runs)
        let batch = try await batchRun.prepare(inputs, candidates: VoiceLabPricing.maximumCandidates)
        guard let quotedUSD = batch.estimate.usd else {
            for run in runs { await run.cancel(keepingTakes: true) }
            throw VoiceTakeServiceError.priceUnavailable
        }
        if quotedUSD > approvedMaxUSD {
            for run in runs { await run.cancel(keepingTakes: true) }
            throw VoiceTakeServiceError.priceChanged(updatedUSD: quotedUSD)
        }
        if let cap = try await runtime.readCap(), cap.spent + quotedUSD > cap.limit {
            for run in runs { await run.cancel(keepingTakes: true) }
            throw VoiceTakeServiceError.monthlyCapReached
        }

        try await batchRun.approve(batch)

        let shortSession = VoiceLabVoiceCheckSession()
        let shortPool: VoiceLabShortTakePool? = batch.windows.contains { $0.input.checksGeneratedSpeaker }
            ? VoiceLabShortTakePool(session: shortSession, retryPhrase: phrases.count == 1 ? 0 : nil) : nil

        var phraseRows: [[VoiceLabTakeRow]] = Array(repeating: [], count: phrases.count)
        do {
            for index in phrases.indices {
                try Task.checkCancellation()
                let run = runs[index]
                let result = try await run.execute(batch.windows[index].quote, approved: true, keepingPreviousTakes: true,
                                                   shortTakePool: shortPool, phraseID: index) { rows in
                    for row in rows {
                        if let paid = await run.paidAsset(for: row.id), reportedAssets.claim(paid.id) {
                            await MainActor.run { onPersistedAsset(paid.id) }
                        }
                    }
                }
                for row in result.rows {
                    if let paid = await run.paidAsset(for: row.id), reportedAssets.claim(paid.id) {
                        onPersistedAsset(paid.id)
                    }
                }
                phraseRows[index] = result.rows
                if result.end == .cancelled || result.end == .invalidated {
                    throw CancellationError()
                }
                if result.end == .blocked {
                    throw VoiceTakeServiceError.blocked(ClipTakePlan.blockedCopy(result.failure))
                }
                if result.end == .fatal {
                    throw VoiceTakeServiceError.noUsableTake(ClipTakePlan.failureCopy(result))
                }
            }
            if let shortPool {
                let updated = await shortPool.finish()
                for index in phraseRows.indices {
                    phraseRows[index] = phraseRows[index].map { updated[$0.id] ?? $0 }
                }
            }
        } catch {
            for run in runs { await run.cancel(keepingTakes: true) }
            throw error
        }

        let sourceSampleRate = reviewedBasis.media.source.audio?.sampleRate ?? 48_000
        let rendererReady = runtime.prepareDurationRender != nil && VoiceLabRenderInput.supportsVideoMode(.zoomCover)
        let now = runtime.now()

        var segments: [VoiceLabSegment] = []
        var assets: [VoiceLabAsset] = []
        var voiceReference: VoiceLabVoiceReference?
        var needsDurationRender = false

        do {
            for index in phrases.indices {
                let phrase = phrases[index]
                let rows = phraseRows[index]
                guard let chosen = selectBestTake(rows: rows, originalLength: phrase.originalLength,
                                                  sourceSampleRate: sourceSampleRate, rendererReady: rendererReady,
                                                  at: now) else {
                    throw VoiceTakeServiceError.noUsableTake(ClipTakePlan.failureCopy(rows))
                }
                guard let fit = chosen.row.audio?.fit.plan else {
                    throw VoiceTakeServiceError.noUsableTake(ClipTakePlan.failureCopy(rows))
                }
                let (published, record) = try await runs[index].publishForAcceptance(chosen.row, input: inputs[index], at: now)
                let candidate = try VoiceLabRecipeBuilder.candidate(row: chosen.row, input: inputs[index], published: published,
                                                                    record: record, createdAt: now, videoChoice: chosen.videoMode)
                let segment = try VoiceLabRecipeBuilder.segment(id: UUID().uuidString.lowercased(), candidates: [candidate],
                                                                selected: 0, input: inputs[index], plan: fit)
                segments.append(segment)
                for asset in published.assets {
                    if let previous = assets.first(where: { $0.id == asset.id }) {
                        guard previous == asset else { throw VoiceLabProjectError.invalidAsset }
                    } else {
                        assets.append(asset)
                    }
                }
                let reference = VoiceLabVoiceReference(id: record.id, provider: record.provider, voiceId: record.voiceId,
                                                       consentRecordId: record.id, displayName: record.voiceName, status: .active)
                guard voiceReference == nil || voiceReference == reference else { throw VoiceLabError.consentRequired }
                voiceReference = reference
                if chosen.videoMode == .retimed || chosen.videoMode == .cut {
                    needsDurationRender = true
                }
            }
            for run in runs { await run.cancel(keepingTakes: true) }
        } catch {
            for run in runs { await run.cancel(keepingTakes: true) }
            throw error
        }

        guard let primaryAssetID = assets.first?.id else { throw VoiceLabProjectError.invalidAsset }
        let recovery = VoiceTakeRecovery(assetID: primaryAssetID, segments: segments, assets: assets,
                                         voice: voiceReference, videoAssets: [], cutWordIDs: cutWordIDs,
                                         corrections: corrections, clipID: clipID)
        try saveRecovery(recovery, projectID: basis.id, dataRoot: runtime.dataRoot)
        onPersistedAsset(primaryAssetID)
        let placed = try VoiceLabPlacement.apply(to: basis, segments: segments, assets: assets, voice: voiceReference,
                                                 scope: scope, localCommands: localCommands, videoAssets: [])
        if needsDurationRender {
            _ = try await VideoDurationRenderReadiness.prepare(placed, scope: scope, using: runtime.prepareDurationRender)
        }

        return VoiceTakeInlineResult(placed: placed, assetID: primaryAssetID, spentUSD: spent.total,
                                     segments: segments, assets: assets, voice: voiceReference, videoAssets: [])
    }

    static func selectBestTake(rows: [VoiceLabTakeRow], originalLength: Double,
                                       sourceSampleRate: Int, rendererReady: Bool,
                                       at date: Date) -> (row: VoiceLabTakeRow, videoMode: VoiceLabVideoMode)? {
        struct Candidate {
            let row: VoiceLabTakeRow
            let mode: VoiceLabVideoMode
            let clean: Bool
            let score: Double
            let distance: Double
        }
        var candidates: [Candidate] = []
        for raw in rows where raw.selectable && (raw.voiceCheck == .selectedVoice || raw.qa?.values.speakerScore?.isFinite == true) {
            let resolved: VoiceLabTakeRow
            if raw.requiresJoinAdvisoryAcceptance {
                guard let accepted = try? raw.acceptingJoinAdvisory(at: date) else { continue }
                resolved = accepted
            } else {
                resolved = raw
            }
            let availability = VideoDurationChoiceAvailability(row: resolved, sourceSampleRate: sourceSampleRate, rendererReady: rendererReady)
            guard let mode = [VoiceLabVideoMode.source, .cut, .retimed].first(where: availability.allows) else { continue }
            let length = resolved.audio.map { Double($0.trimmed.count) / Double(max(1, $0.sampleRate)) }
            let distance = length.map { abs($0 - originalLength) } ?? .infinity
            candidates.append(Candidate(row: resolved, mode: mode, clean: !raw.hasJoinAdvisory,
                                        score: resolved.score ?? 0, distance: distance))
        }
        candidates.sort { lhs, rhs in
            if lhs.clean != rhs.clean { return lhs.clean }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.distance < rhs.distance
        }
        return candidates.first.map { ($0.row, $0.mode) }
    }

    // MARK: - Production Wiring

    @MainActor static func live(editor: EditorModel) -> VoiceTakeService {
        VoiceTakeService(
            generate: { [weak editor] basis, clipID, wordIDs, replacementText, envelope, approvedMaxUSD, onAcceptedCharge, onPersistedAsset in
                guard let editor else { throw CancellationError() }
                let app = editor.app
                guard app.voiceLabRewriteEnabled else { throw VoiceTakeServiceError.voiceLabDisabled }
                guard app.bool("voiceLab.providerConsent.elevenlabs") else { throw VoiceLabError.consentRequired }
                guard await app.providerKeyStore.hasKey(for: "elevenlabs") else { throw VoiceTakeServiceError.missingKey }

                let language = basis.transcript?.language ?? "en"
                let storage = makeStorage(projectID: basis.id, dataRoot: app.locations.root)
                let localTiming = makeLocalTiming(locations: app.locations, scratchRoot: storage.scratchRoot)
                let region = ElevenLabsRegion(rawValue: app.string("transcription.elevenlabs.region", fallback: "default")) ?? .default
                let spend = VoiceLabSpendLedger(locations: app.locations)
                let client = ElevenLabsVoiceLab(keys: VoiceChangePinnedKeys(source: app.secrets), region: region,
                                                logger: app.log, spend: spend)
                let store = VoiceConsentStore(locations: app.locations)
                let speaker = try await app.speakerModelLibrary.check(language: language)

                let voiceLab = app.voiceLabSession
                if voiceLab.records.isEmpty {
                    await voiceLab.load(recover: false)
                }
                guard let preferredID = voiceLab.rewriteVoicePreference(contentKey: basis.media.source.contentKey, language: language) else {
                    throw VoiceTakeServiceError.noVerifiedVoice
                }
                let runtime = Runtime(
                    storage: storage,
                    dataRoot: app.locations.root,
                    client: client,
                    store: store,
                    speaker: speaker,
                    localTiming: localTiming,
                    sourceURL: editor.sourceURL,
                    resolveVoice: { _ in
                        let run = VoiceLabTakeRun(client: client, store: store, speaker: speaker, storage: storage,
                                                  dispatchIfCurrent: { _, start in try start() },
                                                  localTiming: localTiming, inputsAreCurrent: { true })
                        let discovered = try await run.discover(language: language)
                        let chosenVoice = discovered.voices.first { $0.id == preferredID && $0.status == .active }
                        guard let chosenVoice else { throw VoiceTakeServiceError.noVerifiedVoice }
                        let modelID = discovered.models.first(where: { $0.id == VoiceLabWordingFit.modelID })?.id
                            ?? discovered.models.first(where: { $0.id == VoiceLabModel.patchingModelID })?.id
                            ?? discovered.models.first?.id
                            ?? VoiceLabWordingFit.modelID
                        return (chosenVoice.id, modelID)
                    },
                    readCap: { [weak app] in
                        guard let app else { return nil }
                        let total = await VoiceLabSpendLedger(locations: app.locations).total(provider: "elevenlabs", at: Date())
                        guard let limit = Decimal(string: app.string("voiceLab.monthlyCapUsd.elevenlabs"), locale: Locale(identifier: "en_US_POSIX")) else { return nil }
                        guard let total else { throw VoiceLabError.consentRequired }
                        return VoiceLabMonthlyCap(limit: limit, spent: total.usd)
                    },
                    rateSamples: { [weak app] project, recordID, model in
                        let calibration = app?.rateCalibration(recordID: recordID)
                        return VoiceLabRateCalibration.samples(project: project, model: model, voice: calibration)
                    },
                    prepareDurationRender: durationRenderPreparer(for: editor),
                    isCurrent: { [weak editor] in
                        await MainActor.run {
                            guard let editor else { return false }
                            return !editor.isLeaving && editor.project.id == basis.id && editor.project.media == basis.media
                                && editor.project.transcript == basis.transcript && editor.app.voiceLabRewriteEnabled
                                && editor.app.bool("voiceLab.providerConsent.elevenlabs")
                        }
                    }
                )
                return try await runInline(runtime: runtime, basis: basis, clipID: clipID, wordIDs: wordIDs,
                                           replacementText: replacementText, envelope: envelope,
                                           approvedMaxUSD: approvedMaxUSD,
                                           onAcceptedCharge: onAcceptedCharge,
                                           onPersistedAsset: onPersistedAsset)
            },
            hasRecoverableAsset: { [weak editor] assetID, project in
                guard let editor else { return false }
                return loadRecovery(assetID: assetID, projectID: project.id, dataRoot: editor.app.locations.root) != nil
            },
            recover: { [weak editor] assetID, basis in
                guard let editor else { throw VoiceTakeServiceError.recoveryUnavailable }
                return try placeRecovered(assetID: assetID, on: basis, dataRoot: editor.app.locations.root)
            },
            hasVerifiedVoice: { [weak editor] project in
                guard let editor else { return nil }
                let session = editor.app.voiceLabSession
                guard !session.records.isEmpty else { return nil }
                return session.rewriteVoicePreference(contentKey: project.media.source.contentKey,
                                                      language: project.transcript?.language) != nil
            }
        )
    }
}
