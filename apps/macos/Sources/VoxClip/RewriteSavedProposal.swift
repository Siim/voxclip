import Foundation
import VoxClipCore
import VoxClipMedia

/// A Rewrite's proposal with its unused paid work, saved beside the project's Voice Lab data and never in the .voxclip
/// (voice-lab §3 "Paid takes are kept"): after a relaunch or a crash, opening Rewrite on the same scope, as it reads now,
/// shows the proposal again with no AI call, and offers its paid work back. The patch's takes and the whole clip's voice
/// parts come back through the take journal (synthesis free, only each part's word check priced); the whole clip's lip
/// sync through the lip sync's imported index (free). What fal.ai charged for failed lip syncs stays counted. A record
/// goes when its paid work is used, discarded on the user's word, or replaced by a new run, and after 60 days unused, as
/// the journal's takes do.
struct RewriteSavedProposal: Codable, Equatable {
    static let schema = "voxclip-rewrite-proposal/1"
    /// Unused records go with the journal's unused takes (`VoiceLabTakeJournal.unusedLifetime`).
    static let lifetime = VoiceLabTakeJournal.unusedLifetime

    struct Hunk: Codable, Equatable {
        var kind: String
        var sourceWordIds: [String]
        var newTokens: [String]
        var correctedTexts: [String]
        var absorbedItemIds: [String]
        var bridgeWordIds: [String]
        var sourceStartIndex: Int
        var sourceEndIndex: Int
        var anchorSeconds: Double?
        var audioTags: [VoiceLabAudioTag]
    }
    struct Change: Codable, Equatable {
        var hunk: Hunk
        var insertionAfterItemID: String?
        var checkThis: Bool
        var lines: [String]
        var reasons: [String]
        /// "pending", "kept" or "excluded": the change's inclusion as the creator left it.
        var state: String
    }
    struct VoiceEntry: Codable, Equatable {
        var key: WholeClipRevoiceLedger.VoiceKey
        var usd: Decimal
    }
    struct LipsyncEntry: Codable, Equatable {
        var key: WholeClipRevoiceLedger.LipsyncKey
        var usd: Decimal
    }
    struct PendingLipsync: Codable, Equatable {
        let key: WholeClipRevoiceLedger.LipsyncKey
        let quoteID: UUID
        let videoSHA256: String
        let audioSHA256: String
        var redoVersion: String? = nil

        func acceptedUSD(projectID: String, root: URL, now: Date = Date()) -> Decimal? {
            guard let attempt = LipsyncAttemptStore.load(videoSHA256: videoSHA256, audioSHA256: audioSHA256, projectID: projectID,
                                                        paidRoot: root, model: key.model.rawValue, redoVersion: redoVersion),
                  attempt.quoteID == quoteID, attempt.model == key.model.rawValue,
                  attempt.keptResult || attempt.importedAsset != nil || attempt.refetchable(at: now) else { return nil }
            return attempt.estimate.usd
        }
    }
    /// The whole clip's paid work: its script, what each voice and lip sync cost, fal.ai's charges for failed attempts,
    /// and the journal requests of the voice's parts, which say which parts can come back with their word check only.
    struct WholeClip: Codable, Equatable {
        var script: WholeClipScript
        var baseScript: WholeClipScript
        var voices: [VoiceEntry]
        var lipsyncs: [LipsyncEntry]
        var billed: [String: Decimal]
        /// The voice's parts, and the journal request of each part's paid take, in part order ("" for a part with none).
        var parts: Int
        var partRequests: [String]
        var pending: PendingLipsync?
        var pictureRedoModel: WholeClipRevoice.Lipsync? = nil
        var submissionUnconfirmed: Bool? = nil
    }

    var schema = Self.schema
    var projectId: String
    var scope: String
    /// SHA-256 of the scope's inputs (`RewriteSession.inside`): a project edited since reads differently and restores nothing.
    var inputs: String
    var instruction: String
    var changes: [Change]
    var kept: [Int]
    var pricedAnyway: [Int]
    var voiceRecordID: String?
    /// The patch's paid takes when it was saved, what they cost, and their journal requests, which say how many can still
    /// come back with their word check only.
    var patchTakes: Int
    var patchUSD: Decimal
    var patchRequests: [String]
    var wholeClip: WholeClip?
    var savedAt: Date
    var partialUseRemainingPhrases: Int? = nil
}

extension RewriteSavedProposal.Change {
    init(_ change: RewriteChange, state: TranscriptChange.State) {
        let hunk = change.hunk
        let saved: String = switch state { case .pending: "pending"; case .kept: "kept"; case .excluded: "excluded" }
        self.init(hunk: .init(kind: hunk.kind.rawValue, sourceWordIds: hunk.sourceWordIds, newTokens: hunk.newTokens,
                              correctedTexts: hunk.correctedTexts, absorbedItemIds: hunk.absorbedItemIds, bridgeWordIds: hunk.bridgeWordIds,
                              sourceStartIndex: hunk.sourceStartIndex, sourceEndIndex: hunk.sourceEndIndex, anchorSeconds: hunk.anchorSeconds,
                              audioTags: hunk.audioTags),
                  insertionAfterItemID: change.insertionAfterItemID, checkThis: change.checkThis, lines: change.lines,
                  reasons: change.reasons, state: saved)
    }
    var change: RewriteChange {
        let kind = VoiceLabDiffHunkKind(rawValue: hunk.kind) ?? .textOnly
        return RewriteChange(hunk: VoiceLabDiffHunk(kind: kind, sourceWordIds: hunk.sourceWordIds, newTokens: hunk.newTokens,
                                                    correctedTexts: hunk.correctedTexts, absorbedItemIds: hunk.absorbedItemIds,
                                                    bridgeWordIds: hunk.bridgeWordIds, sourceStartIndex: hunk.sourceStartIndex,
                                                    sourceEndIndex: hunk.sourceEndIndex, anchorSeconds: hunk.anchorSeconds, audioTags: hunk.audioTags),
                             insertionAfterItemID: insertionAfterItemID, checkThis: checkThis, lines: lines, reasons: reasons)
    }
    var transcriptState: TranscriptChange.State {
        switch state { case "kept": .kept; case "excluded": .excluded; default: .pending }
    }
}

/// Where saved proposals live: `<data>/VoiceLab/<projectId>/rewrite/<sha256 of the scope>.json`, owner-only from the
/// moment it exists (0600 in a 0700 folder), written atomically and fsynced. The Voice Lab's asset retention reads only
/// audio and video files there, so it never takes one. A launch sweeps the records 60 days unused (`sweepStale`).
enum RewriteSavedProposalStore {
    struct DraftNotice: Equatable {
        let scope: String
        let partialUseRemainingPhrases: Int?
    }

    static let folderName = "rewrite"
    private static let draftSuffix = ".draft"

    static func url(paidRoot: URL, projectId: String, scope: String, draft: Bool = false) -> URL? {
        guard !projectId.isEmpty, projectId != ".", projectId != "..", !projectId.contains("/") else { return nil }
        return paidRoot.appendingPathComponent(projectId, isDirectory: true).appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent(VoiceLabFingerprint.bytes(Data(scope.utf8)) + (draft ? draftSuffix : ".json"))
    }

    static func draftNotices(paidRoot: URL, projectId: String) -> [DraftNotice] {
        guard let folder = url(paidRoot: paidRoot, projectId: projectId, scope: "full", draft: true)?.deletingLastPathComponent(),
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                                                      options: [.skipsHiddenFiles]) else { return [] }
        return files.compactMap { file in
            guard file.pathExtension == String(draftSuffix.dropFirst()),
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let saved = load(file), saved.projectId == projectId, !saved.changes.isEmpty || saved.wholeClip != nil,
                  url(paidRoot: paidRoot, projectId: projectId, scope: saved.scope, draft: true)?.lastPathComponent == file.lastPathComponent
            else { return nil }
            return DraftNotice(scope: saved.scope, partialUseRemainingPhrases: saved.partialUseRemainingPhrases)
        }.sorted { $0.scope < $1.scope }
    }

    static func forgetDraft(paidRoot: URL, projectId: String, scope: String) {
        remove(url(paidRoot: paidRoot, projectId: projectId, scope: scope, draft: true))
    }

    /// The record at `url`; one of another schema, unreadable or older than its lifetime is removed and nil. Only the very
    /// file that was read goes (`removeIfStill`), so a record written to the same path meanwhile (a saved Rewrite can hold
    /// paid work) stays. `afterReading` is a test seam between the read and the removal.
    static func load(_ url: URL?, now: Date = Date(), afterReading: (URL) -> Void = { _ in }, whileRemoving: (URL) -> Void = { _ in }) -> RewriteSavedProposal? {
        guard let url else { return nil }
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        guard let data = try? FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).readToEnd() ?? Data() else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let saved = try? decoder.decode(RewriteSavedProposal.self, from: data), saved.schema == RewriteSavedProposal.schema,
              url.lastPathComponent.hasSuffix(draftSuffix) || now.timeIntervalSince(saved.savedAt) < RewriteSavedProposal.lifetime else {
            afterReading(url)
            removeIfStill(url, read: descriptor, whileRemoving: whileRemoving)
            return nil
        }
        return saved
    }

    /// One lock for every copy of the app on the data folder, a file in the Voice Lab folder (three levels above a record),
    /// as `VoiceLabAssetActivity` keeps its own: a write holds it while it renames a record into place; a removal for age,
    /// schema or damage only tries it, so a caller that loads and then writes, or any nesting, never waits on itself.
    static let lockName = ".rewrite-records.lock"

    /// A descriptor holding the records lock for `url` (closing it lets go), or nil when the lock can't be made or opened
    /// safely, or, without `wait`, while another descriptor holds it.
    private static func lockRecords(for url: URL, wait: Bool) -> Int32? {
        let paidRoot = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard let root = try? VoiceLabPaidRoot.open(paidRoot) else { return nil }
        defer { close(root) }
        let descriptor = openat(root, lockName, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { close(descriptor); return nil }
        while flock(descriptor, wait ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
            guard wait, errno == EINTR else { close(descriptor); return nil }
        }
        return descriptor
    }

    /// Removes `url` only while it is still the file `descriptor` read (same device and inode; the open descriptor keeps
    /// the inode from being reused), holding the records lock from that check to the unlink. While another write or
    /// removal, in this copy of the app or another, holds the lock, or when it can't be made, nothing is removed; the
    /// next read removes the record if it is still stale. `whileRemoving` is a test seam inside the lock.
    private static func removeIfStill(_ url: URL, read descriptor: Int32, whileRemoving: (URL) -> Void) {
        var read = stat()
        guard fstat(descriptor, &read) == 0, let lock = lockRecords(for: url, wait: false) else { return }
        defer { close(lock) }
        var current = stat()
        guard lstat(url.path, &current) == 0, current.st_dev == read.st_dev, current.st_ino == read.st_ino else { return }
        whileRemoving(url)
        _ = unlink(url.path)
    }

    static func encode(_ saved: RewriteSavedProposal) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(saved)
    }

    /// Writes `data` at `url` atomically: a temporary file created 0600 in the record's folder (forced to 0700, also when
    /// it already exists), written and fsynced, then renamed over the record and the folder fsynced. No moment shows the
    /// record with other permissions, half written, or under its name before it is complete.
    static func write(_ data: Data, to url: URL, whileRenaming: () -> Void = {}) throws {
        let folder = url.deletingLastPathComponent()
        try ownerOnlyFolder(folder)
        let temporary = folder.appendingPathComponent("." + url.lastPathComponent + "." + UUID().uuidString.lowercased() + ".partial")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        var renamed = false
        defer {
            close(descriptor)
            if !renamed { unlink(temporary.path) }
        }
        // The umask can only take bits away; the mode is set exactly on the temporary file, before it has the record's name.
        guard fchmod(descriptor, 0o600) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw CocoaError(.fileWriteUnknown) }
                offset += written
            }
        }
        guard fsync(descriptor) == 0 else { throw CocoaError(.fileWriteUnknown) }
        // No removal, in this copy of the app or another, runs between its identity check and its unlink while this
        // renames. A lock that can't be made never stops the write (`whileRenaming` is a test seam inside the lock).
        let lock = lockRecords(for: url, wait: true)
        whileRenaming()
        let renamedResult = rename(temporary.path, url.path)
        if let lock { close(lock) }
        guard renamedResult == 0 else { throw CocoaError(.fileWriteUnknown) }
        renamed = true
        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if directory >= 0 { _ = fsync(directory); close(directory) }
    }

    /// The records' folder, 0700: made so, or set so when it already exists with other permissions. A link or a file in
    /// its place is refused.
    static func ownerOnlyFolder(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw CocoaError(.fileWriteNoPermission) }
        if info.st_mode & 0o777 != 0o700 { guard chmod(folder.path, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) } }
    }

    static func remove(_ url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// The launch's sweep, beside the Voice Lab scratch sweep (`AppModel.loadStartup`): every project's records 60 days
    /// unused, unreadable or of another schema go (`load`), and temporary files a quit or crash left mid-write an hour ago
    /// or more. Records still in their 60 days stay. Returns how many files went; one folder's failure never stops the rest.
    @discardableResult static func sweepStale(paidRoot: URL, now: Date = Date(), afterReading: (URL) -> Void = { _ in }) -> Int {
        let manager = FileManager.default
        guard let projects = try? manager.contentsOfDirectory(at: paidRoot, includingPropertiesForKeys: nil) else { return 0 }
        var removed = 0
        for project in projects {
            var info = stat()
            guard lstat(project.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { continue }
            let folder = project.appendingPathComponent(folderName, isDirectory: true)
            guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
                  let names = try? manager.contentsOfDirectory(atPath: folder.path) else { continue }
            for name in names {
                let file = folder.appendingPathComponent(name)
                guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { continue }
                if name.hasPrefix("."), name.hasSuffix(".partial") {
                    let modified = (try? manager.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) ?? now
                    if now.timeIntervalSince(modified) >= 60 * 60, (try? manager.removeItem(at: file)) != nil { removed += 1 }
                } else if name.hasSuffix(".json"), load(file, now: now, afterReading: afterReading) == nil, !manager.fileExists(atPath: file.path) {
                    removed += 1
                }
            }
        }
        return removed
    }
}

extension RewriteSession {
    /// The scope a record is saved for: the clip, Full take, or a selection with the clip it sits in.
    var savedProposalScope: String {
        switch rewriteScope {
        case .clip(let id): return "clip:" + id
        case .fullTake: return "full"
        case .selection(let range):
            let clip: String = if case .clip(let id) = scope { id } else { "" }
            return "selection:\(range.lowerBound)-\(range.upperBound):" + clip
        }
    }

    var savedProposalURL: URL? {
        RewriteSavedProposalStore.url(paidRoot: editor.app.locations.root.appendingPathComponent("VoiceLab", isDirectory: true),
                                      projectId: project.id, scope: savedProposalScope)
    }

    var draftProposalURL: URL? {
        RewriteSavedProposalStore.url(paidRoot: editor.app.locations.root.appendingPathComponent("VoiceLab", isDirectory: true),
                                      projectId: project.id, scope: savedProposalScope, draft: true)
    }

    @discardableResult func persistDraft(_ found: [RewriteChange], proposal: TranscriptProposal? = nil,
                                         in finishedProject: Project? = nil, omitting applied: Set<Int> = [],
                                         retaining takes: [VoiceLabTakeRow] = [], partialUseRemainingPhrases: Int? = nil) -> RewriteSavedProposal? {
        guard let url = draftProposalURL,
              var record = draftSnapshot(found, proposal: proposal, in: finishedProject, omitting: applied) else { return nil }
        if let partialUseRemainingPhrases { record.partialUseRemainingPhrases = partialUseRemainingPhrases }
        if !takes.isEmpty {
            record.patchRequests = Set(takes.compactMap { $0.receipt?.requestID.uuidString.lowercased() }).sorted()
            record.patchTakes = record.patchRequests.count
            record.voiceRecordID = generation?.selectedVoiceID
            let accepted = takes.reduce(into: [UUID: Decimal]()) { costs, take in
                for quote in take.quote?.providerQuotes ?? [] where take.acceptedRequestIDs.contains(quote.requestID) {
                    costs[quote.requestID] = quote.estimate.usd
                }
            }
            record.patchUSD = accepted.values.reduce(0, +)
        }
        do {
            let data = try RewriteSavedProposalStore.encode(record)
            try RewriteSavedProposalStore.write(data, to: url)
            draftProposalData = data
        } catch {
            Task { [log = editor.app.log] in await log.write(LogEntry(level: .warn, category: "voice-lab", message: "rewrite draft save failed")) }
        }
        return record
    }

    private func draftSnapshot(_ found: [RewriteChange], proposal: TranscriptProposal?,
                               in finishedProject: Project? = nil, omitting applied: Set<Int> = []) -> RewriteSavedProposal? {
        let remaining = found.indices.filter { !applied.contains($0 + 1) }
        guard !remaining.isEmpty,
              let inputs = finishedProject.map({ Self.inputsDigest(inside(Self.asReopened($0))) }) ?? savedProposalInputs else { return nil }
        let states = Dictionary(uniqueKeysWithValues: (proposal?.changes ?? []).map {
            ($0.ordinal, leftOutUnavailable.contains($0.ordinal) ? .pending : $0.state)
        })
        func remap(_ ordinals: Set<Int>) -> [Int] {
            remaining.enumerated().compactMap { ordinals.contains($0.element + 1) ? $0.offset + 1 : nil }
        }
        return RewriteSavedProposal(projectId: project.id, scope: savedProposalScope, inputs: inputs,
            instruction: draftInstruction ?? restoredProposal?.instruction ?? instruction,
            changes: remaining.map { .init(found[$0], state: states[$0 + 1] ?? .pending) },
            kept: remap(wordingFit.kept), pricedAnyway: remap(pricedAnyway), voiceRecordID: nil,
            patchTakes: 0, patchUSD: 0, patchRequests: [], wholeClip: nil, savedAt: Date(),
            partialUseRemainingPhrases: draftPartialUseRemainingPhrases)
    }

    func finishProposalSnapshot() -> RewriteSavedProposal? {
        if let inputs = savedProposalInputs, let paid = paidProposalSnapshot(inputs: inputs) { return paid }
        return draftSnapshot(changes, proposal: ownProposal)
    }

    func forgetDraft() {
        RewriteSavedProposalStore.forgetDraft(paidRoot: editor.app.locations.root.appendingPathComponent("VoiceLab", isDirectory: true),
                                              projectId: project.id, scope: savedProposalScope)
        setAsideDraft = nil
        draftProposalData = nil
        draftPartialUseRemainingPhrases = nil
    }

    func forgetMatchingDraft() {
        guard let url = draftProposalURL, let draftProposalData,
              (try? Data(contentsOf: url)) == draftProposalData else { return }
        forgetDraft()
    }

    /// The digest of what the scope reads (`inside`), as a relaunch reads it: the same after a relaunch when nothing in the
    /// scope changed. The project goes through the document's own encoding and decoding first, so what a save rounds or
    /// orders (dates to the millisecond, cuts in transcript order, NFC text) digests the same before the quit and after:
    /// a project imported or transcribed this session holds `Date()`s finer than its .voxclip file keeps. Cached for the
    /// project it was made from.
    var savedProposalInputs: String? {
        if let cached = savedInputsDigest, cached.project == project { return cached.digest }
        let digest = Self.inputsDigest(inside(Self.asReopened(project)))
        if let digest { savedInputsDigest = (project, digest) }
        return digest
    }

    /// `project` as the .voxclip file gives it back (`JSONProjectStore.encode` then `decode`); as it is when it can't be
    /// encoded (it couldn't be saved either).
    static func asReopened(_ project: Project) -> Project {
        (try? JSONProjectStore.decode(JSONProjectStore.encode(project))) ?? project
    }

    /// A plain sorted encoding of the scoped inputs, every date as whole milliseconds as the document writes them: the
    /// scoped inputs are no document of their own (their save dates are cleared), so they are neither validated nor dated
    /// as one.
    static func inputsDigest(_ inputs: Project) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(UTCTimestamp.milliseconds(from: date) ?? 0)
        }
        return (try? encoder.encode(inputs)).map(VoiceLabFingerprint.bytes)
    }

    /// The restored proposal's paid patch takes the journal can still give back (`restoredTakesKept`, read at restore), as
    /// a note: "Your 2 paid takes from before VoxClip closed are kept: Make Takes uses them again and pays only for the word
    /// checks.", or "1 of your 2 paid takes …" when some are gone. Nil once a plan holds takes again, or when none is left.
    var restoredPaidWorkNote: String? {
        guard let saved = restoredProposal, saved.patchTakes > 0, takePlan == nil, restoredTakesKept > 0 else { return nil }
        let kept = min(restoredTakesKept, saved.patchTakes)
        let lead = kept < saved.patchTakes ? "\(kept) of your \(saved.patchTakes) paid takes from before VoxClip closed \(kept == 1 ? "is" : "are") kept"
            : kept == 1 ? "Your paid take from before VoxClip closed is kept" : "Your \(kept) paid takes from before VoxClip closed are kept"
        return lead + ": Make Takes uses \(kept == 1 ? "it" : "them") again and pays only for the word checks."
    }

    /// The journal requests whose paid take can still come back for its word check: adoptable (no check failed it) and
    /// within the journal's 60 days.
    func adoptableJournalRequests(now: Date = Date()) -> Set<String> {
        let paidRoot = editor.app.locations.root.appendingPathComponent("VoiceLab", isDirectory: true)
        return Set(VoiceLabTakeJournal.list(projectID: project.id, paidRoot: paidRoot)
            .filter { $0.adoptable && now.timeIntervalSince($0.createdAt) < VoiceLabTakeJournal.unusedLifetime }.map(\.requestID))
    }

    /// The journal requests of the patch's paid takes (its plan's cloned-voice takes and the generation's). An adopted
    /// take's receipt is the journal entry's own, so a second relaunch finds it under the same request.
    private var patchTakeRequests: [String] {
        let planned = takePlan?.phrases.flatMap { phrase in
            phrase.takes.filter { $0.source == .clonedVoice }.compactMap { $0.row.receipt?.requestID.uuidString.lowercased() }
        } ?? []
        return planned + (generation?.rows.compactMap { $0.receipt?.requestID.uuidString.lowercased() } ?? [])
    }

    /// Paid patch takes saved before VoxClip closed that the journal can still give back, while no plan holds paid patch
    /// work again (before Make Takes adopts them, or while its price waits for the click): unused paid work, which
    /// closing, a new run and a change of the proposal ask about first (`hasUnusedPaidWork`, `changeNeedsDiscard`).
    var restoredTakesPending: Bool { restoredPendingTakes > 0 }

    /// How many of `restoredTakesPending`'s takes the journal can give back; 0 when none pends.
    var restoredPendingTakes: Int {
        guard let saved = restoredProposal, saved.patchTakes > 0, restoredTakesKept > 0, !hasPaidPatchWork else { return 0 }
        return min(restoredTakesKept, saved.patchTakes)
    }

    /// The user let the patch's paid takes go (Discard Takes, Discard Changes): the takes saved before a relaunch go with
    /// them, so the next write finds nothing of them to keep and is not offered them back.
    func letGoOfRestoredTakes() {
        guard restoredProposal != nil else { return }
        restoredProposal?.patchTakes = 0
        restoredProposal?.patchUSD = 0
        restoredProposal?.patchRequests = []
        restoredTakesKept = 0
    }

    /// Saves the proposal with its unused paid work. Free; an unchanged record is not written again, and a proposal with
    /// nothing paid reads nothing. The record stays while the proposal or its take plan is open, whatever the plan holds
    /// at the moment: a plan only priced, or still adopting the takes saved before a relaunch, keeps those takes in it. It
    /// goes on Use (Use Takes, Use Whole Clip, Use the Voice Without Lip Sync), on an explicit discard (the paid-work
    /// question's Discard, Discard Takes, Discard Changes, Undo on a whole clip's Review or the patch over it), on a new
    /// run of the Rewrite that restored or wrote it (which asks first over unused paid work), and after 60 days unused. The
    /// editor's Undo of Use Whole Clip, with Rewrite open, makes the work unused again, and it is written again.
    func persistPaidWork() {
        guard isOpen else { return }
        // Use Whole Clip, or Use the Voice Without Lip Sync, put the whole clip's paid work into the project as one undo
        // step (Rewrite's own commit, `commitOwnEdit`): the record goes, and a relaunch never offers that work back to put
        // in or pay for again. The editor's Undo of that step writes it again (`WholeClipRevoiceSession.useUndone`).
        if wholeClip?.phase == .used, !hasPaidPatchWork {
            if savedProposalData != nil || restoredProposal != nil { forgetSavedProposal() }
            return
        }
        guard !paidWorkUsed, ownProposal != nil || voicePanelAsEdited else { return }
        guard let url = savedProposalURL, let inputs = savedProposalInputs else { return }
        guard let record = paidProposalSnapshot(inputs: inputs) else {
            if savedProposalData != nil || restoredProposal != nil { forgetSavedProposal() }
            return
        }
        guard let shape = try? RewriteSavedProposalStore.encode(record), shape != savedProposalData else { return }
        var dated = record
        dated.savedAt = Date()
        guard let data = try? RewriteSavedProposalStore.encode(dated) else { return }
        do {
            try RewriteSavedProposalStore.write(data, to: url)
            savedProposalData = shape
        } catch {
            Task { [log = editor.app.log] in await log.write(LogEntry(level: .warn, category: "voice-lab", message: "rewrite proposal save failed")) }
        }
    }

    private func paidProposalSnapshot(inputs: String) -> RewriteSavedProposal? {
        let whole = savedWholeClip
        let planTakes = hasPaidPatchWork ? paidTakeCount : 0
        let planUSD = hasPaidPatchWork ? (takePlan.flatMap { $0.isRetired ? nil : $0.spent.usd } ?? 0) : 0
        // Takes saved before a relaunch are still the proposal's until a plan holds paid takes again: Make Takes' price
        // before its click, or a plan still adopting them, holds none yet.
        let restored = planTakes > 0 ? nil : restoredProposal
        let patchTakes = planTakes > 0 ? planTakes : (restored?.patchTakes ?? 0)
        let patchUSD = planTakes > 0 ? planUSD : (restored?.patchUSD ?? 0)
        let patchRequests = planTakes > 0 ? patchTakeRequests : (restored?.patchRequests ?? [])
        // Nothing paid is left in this Rewrite: only the explicit discards above get here with a record to remove.
        guard whole != nil || patchTakes > 0 else { return nil }
        let states = Dictionary((ownProposal?.changes ?? []).map { ($0.ordinal, $0.state) }, uniquingKeysWith: { first, _ in first })
        // A restored proposal keeps what it answered, even while another instruction waits for Rewrite Again.
        return RewriteSavedProposal(projectId: project.id, scope: savedProposalScope, inputs: inputs, instruction: restoredProposal?.instruction ?? instruction,
            changes: changes.enumerated().map { .init($0.element, state: states[$0.offset + 1] ?? .pending) },
            kept: wordingFit.kept.sorted(), pricedAnyway: pricedAnyway.sorted(), voiceRecordID: generation?.selectedVoiceID ?? restoredProposal?.voiceRecordID,
            patchTakes: patchTakes, patchUSD: patchUSD, patchRequests: patchRequests, wholeClip: whole, savedAt: Date(timeIntervalSince1970: 0),
            partialUseRemainingPhrases: draftPartialUseRemainingPhrases)
    }

    /// The paid work is gone from this Rewrite (used, discarded on the user's word, or replaced by a new run): its record
    /// goes. The journal keeps unused takes for their own 60 days.
    func forgetSavedProposal() {
        restoredProposal = nil
        savedProposalData = nil
        RewriteSavedProposalStore.remove(savedProposalURL)
    }

    /// The whole clip's unused paid work, as saved: the session's ledger and its restored amounts, or the restored record
    /// while no card has taken it yet. Nil when it holds nothing paid, or once used.
    private var savedWholeClip: RewriteSavedProposal.WholeClip? {
        guard let whole = wholeClip, whole.phase != .choose else { return restoredProposal?.wholeClip }
        guard whole.phase != .used, let script = whole.script else { return nil }
        // Only the voice for the script the card holds, and lip syncs over it: one let go (Start Over) is not offered back.
        var voices = whole.ledger.voices.filter { $0.key.script == script.text }
        for (key, usd) in whole.restoredVoices where key.script == script.text { voices[key, default: 0] += usd }
        var lipsyncs = whole.ledger.lipsyncs.filter { $0.key.voice.script == script.text }
        for (key, usd) in whole.restoredLipsyncs where key.voice.script == script.text && key != whole.pendingLipsync?.key { lipsyncs[key, default: 0] += usd }
        var parts = restoredProposal?.wholeClip?.parts ?? whole.restoredParts
        var requests = restoredProposal?.wholeClip?.partRequests ?? whole.restoredPartRequests
        if let plan = wholeClipPlan, wholeClipPlanScript == script, !plan.isRetired {
            parts = plan.phrases.count
            // In part order, so each part's word check or new voice can be priced on its own (`restoredVoiceUSD`).
            requests = plan.phrases.map { plan.automaticTake(phrase: $0.id)?.row.receipt?.requestID.uuidString.lowercased() ?? "" }
            // Parts paid of a voice not finished yet come back through the journal too.
            if voices.isEmpty, let usd = plan.spent.usd, plan.spent.units > 0, let record = generation?.selectedVoiceID {
                voices[.init(script: script.text, recordId: record, model: plan.modelID ?? VoiceLabWordingFit.modelID)] = usd
            }
        }
        guard !voices.isEmpty else { return nil }
        let savedVoices: [RewriteSavedProposal.VoiceEntry] = voices.map { RewriteSavedProposal.VoiceEntry(key: $0.key, usd: $0.value) }
            .sorted { $0.key.recordId < $1.key.recordId }
        let savedLipsyncs: [RewriteSavedProposal.LipsyncEntry] = lipsyncs.map { RewriteSavedProposal.LipsyncEntry(key: $0.key, usd: $0.value) }
            .sorted { $0.key.retime < $1.key.retime }
        let base: WholeClipScript = whole.savedBaseScript ?? script
        return RewriteSavedProposal.WholeClip(script: script, baseScript: base, voices: savedVoices, lipsyncs: savedLipsyncs,
                                              billed: whole.billedLipsyncs, parts: parts, partRequests: requests,
                                              pending: whole.pendingLipsync.flatMap { voices[$0.key.voice] == nil ? nil : $0 },
                                              pictureRedoModel: whole.pictureRedoModel,
                                              submissionUnconfirmed: whole.pictureRedoModel != nil && whole.submissionUnconfirmed ? true : nil)
    }

    /// Puts the restored whole clip on a fresh card: a stop whose Try Again puts the paid voice back for its parts' word
    /// checks, and the paid lip sync for free, when every part is still in the journal (adoptable); otherwise it voices
    /// the parts that can't come back and lip syncs the clip again, priced so before the click.
    func restoreWholeClip(into session: WholeClipRevoiceSession) {
        guard let saved = restoredProposal?.wholeClip else { return }
        let root = editor.app.locations.root.appendingPathComponent("VoiceLab")
        let accepted = saved.pending.flatMap { $0.acceptedUSD(projectID: project.id, root: root) }
        var lipPrices = Dictionary(saved.lipsyncs.map { ($0.key, $0.usd) }, uniquingKeysWith: +)
        if let pending = saved.pending, let accepted { lipPrices[pending.key] = accepted }
        if let previousModel = saved.pictureRedoModel {
            guard let record = usedWholeClip, let source = try? wholeClipPictureRedoSource(record) else { return }
            let uncertain = saved.submissionUnconfirmed == true || (saved.pending != nil && accepted == nil)
            let model = lipPrices.keys.contains { $0.model == previousModel } ? previousModel : .standard
            restoredProposal?.wholeClip = nil
            holdPictureRedo(session, source: source, script: saved.script, model: model)
            session.restorePictureRedo(paid: lipPrices, billed: saved.billed, pending: saved.pending, uncertain: uncertain)
            return
        }
        restoredProposal?.wholeClip = nil
        let catalog = prices ?? editor.app.shared.flatMap { try? VoiceLabPriceCatalog.load(shared: $0) }
        let adoptable = adoptableJournalRequests()
        let back = saved.partRequests.filter { !$0.isEmpty && adoptable.contains($0) }.count
        if accepted != nil { session.pendingLipsync = saved.pending }
        session.restore(.init(script: saved.script, baseScript: saved.baseScript,
                              voices: Dictionary(saved.voices.map { ($0.key, $0.usd) }, uniquingKeysWith: +),
                              lipsyncs: lipPrices,
                              billed: saved.billed, voiceUSD: Self.restoredVoiceUSD(saved, adoptable: adoptable, catalog: catalog),
                              parts: saved.parts, partsBack: min(back, saved.parts), checkUSD: catalog.flatMap(Self.wordCheckUSD),
                              partRequests: saved.partRequests, awaitingLipsync: session.pendingLipsync != nil))
    }

    var canPlaySavedWholeClipVoice: Bool {
        guard let whole = wholeClip, voiceSpendCurrent, whole.isStopped, whole.restoredVoiceChosen, whole.restoredVoiceWhole else { return false }
        return whole.restoredPartRequests.count == whole.restoredParts && !whole.restoredPartRequests.contains("")
    }

    func previewSavedVoice(playPart: @MainActor (Data) async throws -> Void) async throws {
        guard canPlaySavedWholeClipVoice, let whole = wholeClip, let key = whole.restoredVoiceKey else { throw VoiceLabError.invalidAudio }
        let projectID = project.id, locations = editor.app.locations, root = locations.root.appendingPathComponent("VoiceLab")
        let store = VoiceConsentStore(locations: locations)
        let entries = await Task.detached { VoiceLabTakeJournal.list(projectID: projectID, paidRoot: root) }.value
        for request in whole.restoredPartRequests {
            try Task.checkCancellation()
            guard let entry = entries.first(where: { $0.requestID == request && $0.recordID == key.recordId && $0.modelID == key.model }),
                  entry.adoptable, Date().timeIntervalSince(entry.createdAt) < VoiceLabTakeJournal.unusedLifetime,
                  try await store.activeVoices().contains(where: { $0.id == entry.recordID }) else { throw VoiceLabError.invalidAudio }
            let wav = try await Task.detached { try VoiceLabTakeJournal.verifiedWave(of: entry, projectID: projectID, paidRoot: root) }.value
            try Task.checkCancellation()
            guard wholeClip === whole, canPlaySavedWholeClipVoice else { throw CancellationError() }
            try await playPart(wav)
        }
    }

    /// One take's word check, as a take's quote prices it.
    static func wordCheckUSD(_ catalog: VoiceLabPriceCatalog) -> Decimal? {
        try? VoiceLabPricing.estimate(operation: .elevenLabsSpeechToText, model: ElevenLabsScribe.modelID,
                                      units: VoiceLabTakeProcessing.maximumQASeconds, catalog: catalog).usd
    }

    /// What putting the restored voice back costs, part by part as the fresh plan prices it: a part whose paid take the
    /// journal gives back (adoptable, under 60 days) only its word check; any other part a new voice of its words and its
    /// word check. Nil when that can't be made exact (no prices, or parts the record doesn't line up with): the card then
    /// prices the voice as new (`WholeClipRevoiceSession.restoredRetryVoiceUSD`).
    static func restoredVoiceUSD(_ saved: RewriteSavedProposal.WholeClip, adoptable: Set<String>,
                                 catalog: VoiceLabPriceCatalog?) -> Decimal? {
        let parts = saved.script.parts
        guard saved.parts > 0, saved.partRequests.count == saved.parts, parts.count == saved.parts, let catalog,
              let check = wordCheckUSD(catalog) else { return nil }
        var usd = Decimal(0)
        for (part, request) in zip(parts, saved.partRequests) {
            usd += check
            if !request.isEmpty, adoptable.contains(request) { continue }
            let characters: Double = Double(part.text.unicodeScalars.count)
            guard let voice = try? VoiceLabPricing.estimate(operation: .elevenLabsTextToSpeech, model: VoiceLabWordingFit.modelID,
                                                            units: characters, catalog: catalog).usd else { return nil }
            usd += voice
        }
        return usd
    }
}
