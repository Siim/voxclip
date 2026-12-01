#if DEBUG
import AppKit
import Foundation
import Testing
@testable import VoxClipCore
@testable import VoxClip

/// What paid voice work is made from (`Project.voiceTakeIdentity`, voice-lab.md "What counts as an edit"), replayed from
/// shared/fixtures/voice-lab/voice-take-identity-cases.json: a save, the tab, music, captions, clip controls, motion,
/// export, share and VoxClip's own rate samples leave it as it is; the clip's words, cuts, pauses and corrections, the
/// transcript, the pause threshold, the source and clean audio change it. The Windows Core replays the same file
/// (`ProjectVoiceTakeIdentity`).
@Suite("Rewrite take currency", .offlineFixtures)
struct RewriteTakeCurrencyTests {
    struct Cases: Decodable {
        struct Set: Decodable { let path: String }
        struct Scope: Decodable { let kind: String; let clipId: String?; let first: Int?; let last: Int?; let enclosingClipId: String? }
        struct Case: Decodable { let id: String; let scope: Scope; let set: [Set]; let sameIdentity: Bool; let sameRewriteInputs: Bool; let why: String }
        let schema: String; let caseCount: Int; let project: String; let base: [Set]; let cases: [Case]; let sharedKeyCase: Case
    }
    private static let file = "fixtures/voice-lab/voice-take-identity-cases.json"
    private let raw: [String: Any]
    private let cases: Cases
    private let shared: URL
    init() throws {
        shared = try SharedResources.locate().root
        let data = try Data(contentsOf: shared.appendingPathComponent(Self.file))
        raw = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        cases = try JSONDecoder().decode(Cases.self, from: data)
    }

    @Test func casesHaveTheirSchemaAndCount() {
        #expect(Swift.Set(raw.keys) == ["schema", "caseCount", "project", "base", "cases", "sharedKeyCase"])
        #expect(cases.schema == "voxclip-voice-take-identity/1" && cases.caseCount == 39 && cases.cases.count == cases.caseCount)
        #expect(Swift.Set(cases.cases.map(\.id)).count == cases.caseCount)
    }

    @Test func everyCaseKeepsOrChangesWhatTakesAreMadeFrom() throws {
        let baseSets = try #require(raw["base"] as? [[String: Any]])
        let rows = try #require(raw["cases"] as? [[String: Any]])
        for (row, item) in zip(rows, cases.cases) {
            let before = baseSets + (row["before"] as? [[String: Any]] ?? [])
            let base = try project(applying: before)
            let sets = try #require(row["set"] as? [[String: Any]])
            let changed: Project
            do { changed = try project(applying: before + sets) } catch {
                Issue.record("\(item.id) does not decode: \(error)"); continue
            }
            let (scope, enclosing) = try Self.scope(item.scope)
            let same = base.voiceTakeIdentity(scope: scope, enclosingClipID: enclosing) == changed.voiceTakeIdentity(scope: scope, enclosingClipID: enclosing)
            #expect(same == item.sameIdentity, "\(item.id): \(item.why)")
            let inputs = base.rewriteInputs(scope: scope, enclosingClipID: enclosing) == changed.rewriteInputs(scope: scope, enclosingClipID: enclosing)
            #expect(inputs == item.sameRewriteInputs, "\(item.id) (rewrite inputs): \(item.why)")
            #expect(changed != base, "\(item.id) changes nothing")
        }
    }

    @Test @MainActor func activatingASharedKeyChangesALiveRewritesVoiceIdentity() async throws {
        let row = try #require(raw["sharedKeyCase"] as? [String: Any])
        let before = try #require(raw["base"] as? [[String: Any]]) + #require(row["before"] as? [[String: Any]])
        let paid = try project(applying: before)
        let changed = try project(applying: before + #require(row["set"] as? [[String: Any]]))
        let item = cases.sharedKeyCase
        let (scope, _) = try Self.scope(item.scope)
        let clip = try #require(item.scope.clipId)
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        await app.shell.attachForTesting(VoxClipDocument(project: paid, demo: true), selection: .clip(clip))
        let editor = try #require(app.shell.editor)
        defer { editor.close(); try? FileManager.default.removeItem(at: root) }
        let session = RewriteSession(editor: editor, scope: scope, envelope: nil, connector: nil)
        let identity = session.voiceIdentity(session.project), inputs = session.inside(session.project)
        session.follow(changed)
        #expect(session.project.edits.cutWordIds == changed.edits.cutWordIds)
        #expect((session.voiceIdentity(session.project) == identity) == item.sameIdentity)
        #expect((session.inside(session.project) == inputs) == item.sameRewriteInputs)
    }

    @Test(arguments: [false, true], [false, true]) @MainActor
    func followingACutEdgeEditUsesPaidCurrencyOnlyWithPaidWork(activeEdge: Bool, paid: Bool) async throws {
        let caseID = activeEdge ? "cut-edge-inside-clip" : "cut-edge-at-clip-edge"
        let rows = try #require(raw["cases"] as? [[String: Any]])
        let row = try #require(rows.first { $0["id"] as? String == caseID })
        let changed = try project(applying: #require(raw["base"] as? [[String: Any]]) + #require(row["set"] as? [[String: Any]]))
        var original = changed
        original.edits.cutEdges.removeValue(forKey: activeEdge ? "w5" : "w3")
        let scope = RewriteScope.clip("clip-main")
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        app.settings.values["voiceLab.enabled"] = .bool(true)
        app.settings.values["voiceLab.betaNoticeAccepted"] = .bool(true)
        app.settings.values["voiceLab.providerConsent.elevenlabs"] = .bool(true)
        await app.shell.attachForTesting(VoxClipDocument(project: original, demo: true), selection: .clip("clip-main"))
        let editor = try #require(app.shell.editor)
        defer { editor.close(); try? FileManager.default.removeItem(at: root) }
        editor.mediaResolved = true
        editor.refresh()
        let session = RewriteSession(editor: editor, scope: scope,
            envelope: AudioEnvelope(sampleRate: 48_000, levels: Array(repeating: 0.01, count: 10_000)), connector: nil)
        editor.rewrite = session
        try session.receivePassage(activeEdge ? "Today made uh the" : "Today we made uh the")
        session.finishRun(seconds: 1)
        guard case .proposal = session.task.state else { Issue.record("Expected a wording proposal"); return }
        let identity = session.voiceIdentity(original)
        try #require(session.inside(original) != session.inside(changed))
        try #require((identity != session.voiceIdentity(changed)) == activeEdge)
        let plan: ClipTakePlan?
        let basis: TakePlanBasis?
        if paid {
            try DebugRewriteGeneration.install("ready", in: session)
            let fixture = try #require(session.takePlan)
            try #require(session.paidTakeCount > 0)
            plan = fixture
            session.takePlanReview = try #require(session.review)
            let voice = try #require(session.generation?.selectedVoiceID)
            let model = try #require(session.generation?.selectedModelID)
            let madeFrom = TakePlanBasis(identity: identity, revision: session.revision, ordinals: session.includedVoice,
                commands: session.localCommands, changes: session.changes, proposalChanges: session.ownProposal?.changes,
                recordID: voice, modelID: { model }, region: session.takeRegion)
            try #require(session.staleCause(madeFrom, generation: session.generation) == nil)
            basis = madeFrom
        } else {
            plan = nil; basis = nil
        }

        if paid && !activeEdge {
            let proposalID = try #require(session.ownProposal?.id)
            try #require(!session.localCommands.isEmpty)
            var matching = original
            matching.modifiedAt = original.modifiedAt.addingTimeInterval(1)
            try #require(session.inside(matching) == session.inside(original))
            editor.replace(matching, name: "Update timestamp", restoringSnapshot: true)
            await session.reviewing?.value
            #expect(session.ownProposal?.id == proposalID)
            #expect(!session.localCommands.isEmpty)

            var corrected = original
            corrected.edits.corrections["w6"] = "and"
            try #require(identity != session.voiceIdentity(corrected))
            editor.replace(corrected, name: "Correct word", restoringSnapshot: true)
            try #require(session.task.state == .changed)
            editor.replace(changed, name: "Restore with a different cut edge", restoringSnapshot: true)
            await session.reviewing?.value
            #expect(session.voiceSpendCurrent)
            #expect(session.task.state == .changed)
            #expect(session.ownProposal == nil, "Matching paid voice cannot restore a proposal for different wording inputs")
            #expect(session.localCommands.isEmpty)

            editor.replace(original, name: "Restore original inputs", restoringSnapshot: true)
            await session.reviewing?.value
            #expect(session.ownProposal?.id == proposalID)
            if let plan, let basis {
                #expect(session.takePlan === plan && !plan.isRetired)
                #expect(session.staleCause(basis, generation: session.generation) == nil)
            }
        }

        editor.replace(changed, name: "Move cut edge", restoringSnapshot: true)
        await session.reviewing?.value

        #expect(session.task.state == .changed)
        #expect(session.ownProposal == nil, "Changed wording inputs set aside the proposal even when paid voice matches")
        #expect(session.localCommands.isEmpty)
        if paid && !activeEdge {
            #expect(session.voiceSpendCurrent)
        }
        if let plan, let basis {
            #expect(session.takePlan === plan && !plan.isRetired)
            let cause = session.staleCause(basis, generation: session.generation)
            if activeEdge { #expect(cause != nil) } else { #expect(cause == nil) }
            #expect(session.paidTakeCount > 0)
        }
    }

    @Test(arguments: [false, true]) @MainActor
    func setAsidePaidPlanFollowsBridgeWordCorrections(leftOut: Bool) async throws {
        var original = try project(applying: [])
        original.edits.cutWordIds = ["w2"]
        let scope = RewriteScope.selection(2...4)
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        app.settings.values["voiceLab.enabled"] = .bool(true)
        app.settings.values["voiceLab.betaNoticeAccepted"] = .bool(true)
        app.settings.values["voiceLab.providerConsent.elevenlabs"] = .bool(true)
        await app.shell.attachForTesting(VoxClipDocument(project: original, demo: true), selection: .fullTake)
        let editor = try #require(app.shell.editor)
        defer { editor.close(); try? FileManager.default.removeItem(at: root) }
        editor.mediaResolved = true
        editor.refresh()
        let session = RewriteSession(editor: editor, scope: scope,
            envelope: AudioEnvelope(sampleRate: 48_000, levels: Array(repeating: 0.01, count: 10_000)), connector: nil)
        editor.rewrite = session
        try session.receivePassage("today we made")
        session.finishRun(seconds: 1)
        let proposal = try #require(session.ownProposal)
        try DebugRewriteGeneration.install("ready", in: session)
        let plan = try #require(session.takePlan)
        try #require(session.paidTakeCount > 0)
        let review = try #require(session.review)
        session.takePlanReview = review
        let generation = try #require(session.generation)
        let model = try #require(generation.selectedModelID)
        let basis = TakePlanBasis(identity: session.voiceIdentity(original), revision: session.revision,
            ordinals: session.includedVoice, commands: session.localCommands, changes: session.changes,
            proposalChanges: proposal.changes, recordID: try #require(generation.selectedVoiceID), modelID: { model }, region: session.takeRegion)
        try #require(session.staleCause(basis, generation: generation) == nil)
        try #require(review.voiceHunks.contains { $0.window?.rightBridgeWordIds.contains("w6") == true })

        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        var edged = editor.project
        edged.edits.cutEdges["w3"] = 1.04
        try #require(session.voiceIdentity(edged) == basis.identity)
        undo.beginUndoGrouping()
        editor.replace(edged, name: "Move cut edge", restoringSnapshot: true)
        undo.endUndoGrouping()
        await session.reviewing?.value
        try #require(session.task.state == .changed)
        try #require(session.staleCause(basis, generation: generation) == nil)
        if leftOut { plan.leaveOut(phrase: 0) }

        var corrected = editor.project
        corrected.edits.corrections["w6"] = "and"
        try #require(session.voiceIdentity(corrected) == basis.identity)
        undo.beginUndoGrouping()
        editor.replace(corrected, name: "Correct bridge word", restoringSnapshot: true)
        undo.endUndoGrouping()
        await session.reviewing?.value
        let moved = session.staleCause(basis, generation: generation)
        if leftOut {
            plan.restore(phrase: 0)
            await session.reviewing?.value
            #expect([moved, session.staleCause(basis, generation: generation)] == [nil, .beside(session.staleBeside)])
        } else {
            #expect(moved == .beside(session.staleBeside))
        }

        undo.undo()
        await session.reviewing?.value
        #expect(session.staleCause(basis, generation: generation) == nil)
        #expect(session.ownProposal == nil)
        undo.undo()
        await session.reviewing?.value
        #expect(session.staleCause(basis, generation: generation) == nil)
        #expect(session.ownProposal?.id == proposal.id)
        #expect(session.takePlan === plan && !plan.isRetired)
    }

    @Test(arguments: [false, true]) @MainActor
    func onlyIncludedPhrasesMakePaidTakesStaleAfterBridgeCorrections(paidBeforeLeavingOut: Bool) async throws {
        let original = try project(applying: [["path": "/transcript/words/4/end", "value": 2.95]])
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        app.settings.values["voiceLab.enabled"] = .bool(true)
        app.settings.values["voiceLab.betaNoticeAccepted"] = .bool(true)
        app.settings.values["voiceLab.providerConsent.elevenlabs"] = .bool(true)
        await app.shell.attachForTesting(VoxClipDocument(project: original, demo: true), selection: .fullTake)
        let editor = try #require(app.shell.editor)
        defer { editor.close(); try? FileManager.default.removeItem(at: root) }
        editor.mediaResolved = true
        editor.refresh()
        let session = RewriteSession(editor: editor, scope: .selection(2...6),
            envelope: AudioEnvelope(sampleRate: 48_000, levels: Array(repeating: 0.01, count: 10_000)), connector: nil)
        editor.rewrite = session
        try session.receivePassage("tomorrow we shipped uh our")
        session.finishRun(seconds: 1)
        let review = try #require(session.review)
        try #require(review.voiceHunks.count == 2)
        try #require(review.voiceHunks[0].window?.leftBridgeWordIds.contains("w2") == true)
        try #require(review.voiceHunks[1].window?.rightBridgeWordIds.contains("w8") == true)
        let changes = try #require(session.ownProposal).changes.filter { $0.kind == .voice }
        try #require(changes.count == 2)
        if !paidBeforeLeavingOut { session.leaveOutChange(changes[1].ordinal) }
        try DebugRewriteGeneration.install("ready", in: session)
        session.takePlanReview = review
        let plan = try #require(session.takePlan)
        let included = paidBeforeLeavingOut ? changes : Array(changes.prefix(1))
        try #require(session.takePlanOrdinals == included.map(\.ordinal) && session.paidTakeCount > 0)
        if paidBeforeLeavingOut {
            try #require(plan.phrases.count == 2, "\(plan.phrases.map(\.indices))")
            session.keepOriginal(phrase: 1)
            try #require(plan.phrases[1].leftOut)
        }

        let before = editor.project
        var moved: [Bool] = []
        for (word, correction) in [("w8", "tool."), ("w2", "well,")] {
            var corrected = before
            corrected.edits.corrections[word] = correction
            try #require(session.voiceIdentity(corrected) == session.voiceIdentity(before))
            editor.replace(corrected, name: "Correct bridge word", restoringSnapshot: true)
            await session.reviewing?.value
            try #require(session.takePlan === plan && !plan.isRetired)
            moved.append(session.takeWindowsMoved)
            if paidBeforeLeavingOut && word == "w8" {
                session.undoKeepOriginal(phrase: 1)
                moved.append(session.takeWindowsMoved)
            }
        }
        #expect(moved == (paidBeforeLeavingOut ? [false, true, true] : [false, true]))
    }

    @Test(arguments: ["passage-project", "lipsync-render-v3"])
    func existingPaidProjectsReopenUnchanged(_ name: String) throws {
        let data = try Data(contentsOf: shared.appendingPathComponent("fixtures/voice-lab/\(name).voxclip"))
        let project = try JSONProjectStore.decode(data)
        let reopened = try JSONProjectStore.decode(JSONProjectStore.encode(project))
        #expect(!project.voiceLab.segments.isEmpty)
        #expect(reopened == project)
    }

    /// The brief's own list, on the Rewrite fixture project: what a save, the tab, music, captions, clip controls, the
    /// clip style and rate samples change is not part of the identity; a cut or correction inside the clip, a transcript
    /// change and clean audio are.
    @Test func editsOutsideWhatTakesAreMadeFromKeepTheIdentity() throws {
        let base = try project(applying: try #require(raw["base"] as? [[String: Any]]))
        func identity(_ project: Project) -> VoiceTakeIdentity { project.voiceTakeIdentity(scope: .clip("clip-main"), enclosingClipID: nil) }
        var same = base
        same.modifiedAt = base.modifiedAt.addingTimeInterval(5)
        same.savedBy = ProjectWriter(version: "9.9")
        same.media.source.relativePath = "elsewhere.mov"
        same.title = "Another title"
        same.edits.activeClipId = nil
        same.music = []
        same.captions.position = CaptionPosition(x: 0.5, y: 0.2)
        same.clipControls = []
        same.clipStyle = ClipStyle(preset: .punchy, captions: .init(raw: "auto"), music: .auto, maxLengthSec: 60, shapes: [.portrait],
                                   rewording: .fixOnly)
        same.voiceLab.speakingRateSamples = ["eleven_v4": [VoiceLabRateSample(id: "take", ratio: 1.1)]]
        #expect(identity(same) == identity(base))
        var cut = base; cut.edits.cutWordIds.append("w4")
        var corrected = base; corrected.edits.corrections["w6"] = "and"
        var transcript = base; transcript.transcript?.words[4].text = "shipped"
        var clean = base; clean.voiceLab.cleanAudio = VoiceLabCleanAudio(mode: .on, assetId: nil, mix: 1)
        for changed in [cut, corrected, transcript, clean] { #expect(identity(changed) != identity(base)) }
    }

    /// A cut w2 seated its w3 edge before paid work over the clip w3–w7 was bought, so the work counts that key. Restoring
    /// w2, outside the clip, keeps the key (the planner ignores it): the work stays current and the full take has no cut.
    @Test func restoringACutBesidePaidWorkKeepsItCurrent() throws {
        let seated: [[String: Any]] = [["path": "/schemaVersion", "value": 8], ["path": "/edits/cutWordIds", "value": ["w2"]],
                                       ["path": "/edits/cutEdges", "value": ["w3": 1.04]]]
        let cut = try project(applying: try #require(raw["base"] as? [[String: Any]]) + seated)
        var restored = cut
        try restored.applyEditing(.toggle(id: "w2"))
        let paid = [cut.media.source.contentKey: CutEdges.Freeze(paidScopes: [CutEdges.PaidScope(startWordId: "w3", endWordId: "w7", plan: .clip)])]
        let held = try CutEdges.finalize(before: cut, after: restored, envelopes: [:], freeze: paid)
        #expect(held.edits.cutWordIds.isEmpty && held.edits.cutEdges == ["w3": 1.04])
        let scope = RewriteScope.clip("clip-main")
        #expect(held.voiceTakeIdentity(scope: scope, enclosingClipID: nil) == cut.voiceTakeIdentity(scope: scope, enclosingClipID: nil))
        #expect(held.rewriteInputs(scope: scope, enclosingClipID: nil) == cut.rewriteInputs(scope: scope, enclosingClipID: nil))
        let state = try #require(try EditState(project: held))
        let plan = try EditPlan.build(transcript: state.transcript, editState: state, activeClip: nil, duration: held.media.source.durationSeconds,
                                      sampleRate: 48_000)
        #expect(plan.cuts.isEmpty)
        // With nothing paid there, the restore drops the key, so a cut and its restore leave the edits as they were.
        #expect(try CutEdges.finalize(before: cut, after: restored, envelopes: [:]).edits.cutEdges.isEmpty)
    }

    /// The same restore with the w3 key at 1.15, inside w3 past the word edge 1.05: applied, it opened the clip at 1.15, and
    /// with w2 restored the clip opens at its own edge. The restore changes what the paid work is made from, so the key goes
    /// and the work is stale.
    @Test func restoringACutThatMovedPaidWorksEdgeMakesItStale() throws {
        let seated: [[String: Any]] = [["path": "/schemaVersion", "value": 8], ["path": "/edits/cutWordIds", "value": ["w2"]],
                                       ["path": "/edits/cutEdges", "value": ["w3": 1.15]]]
        let cut = try project(applying: try #require(raw["base"] as? [[String: Any]]) + seated)
        var restored = cut
        try restored.applyEditing(.toggle(id: "w2"))
        let paid = [cut.media.source.contentKey: CutEdges.Freeze(paidScopes: [CutEdges.PaidScope(startWordId: "w3", endWordId: "w7", plan: .clip)])]
        let dropped = try CutEdges.finalize(before: cut, after: restored, envelopes: [:], freeze: paid)
        #expect(dropped.edits.cutWordIds.isEmpty && dropped.edits.cutEdges.isEmpty)
        let scope = RewriteScope.clip("clip-main")
        #expect(dropped.voiceTakeIdentity(scope: scope, enclosingClipID: nil) != cut.voiceTakeIdentity(scope: scope, enclosingClipID: nil))
        #expect(dropped.rewriteInputs(scope: scope, enclosingClipID: nil) != cut.rewriteInputs(scope: scope, enclosingClipID: nil))
        func opening(_ project: Project) throws -> Int64? {
            let state = try #require(try EditState(project: project))
            let clip = try #require(project.edits.clips.first { $0.id == "clip-main" })
            return try EditPlan.build(transcript: state.transcript, editState: state, activeClip: clip, duration: project.media.source.durationSeconds,
                                      sampleRate: 48_000).cuts.first?.endSample
        }
        #expect(try opening(cut) == 55_200 && opening(dropped) == 50_400)
    }

    /// Both cut at the clip's own edge: w3, its first word, is cut from its key at 1.15 (inside w3), or w7, its last, up to its
    /// key at 3.58 (inside w7), with paid work over the clip w3–w7. Cutting the word just outside the clip changes nothing the
    /// clip hears, because its plan cut that word already and applied the key at neither step, so the key stays and the work
    /// stays current. A selection over the same words outside every clip plans the full take, where the key kept part of the
    /// edge word: the same cut closes it, so there the key goes.
    @Test func cuttingTheWordBesideACutClipEdgeKeepsPaidWorkCurrent() throws {
        for (edgeWord, key, value, outside) in [("w3", "w3", 1.15, "w2"), ("w7", "w8", 3.58, "w8")] {
            let seated: [[String: Any]] = [["path": "/schemaVersion", "value": 8], ["path": "/edits/cutWordIds", "value": [edgeWord]],
                                           ["path": "/edits/cutEdges", "value": [key: value]]]
            let cut = try project(applying: try #require(raw["base"] as? [[String: Any]]) + seated)
            var both = cut
            try both.applyEditing(.toggle(id: outside))
            func paid(_ plan: CutEdges.PaidScope.Plan) -> [String: CutEdges.Freeze] {
                [cut.media.source.contentKey: CutEdges.Freeze(paidScopes: [CutEdges.PaidScope(startWordId: "w3", endWordId: "w7", plan: plan)])]
            }
            let held = try CutEdges.finalize(before: cut, after: both, envelopes: [:], freeze: paid(.clip))
            #expect(held.edits.cutEdges == [key: value])
            let scope = RewriteScope.clip("clip-main")
            #expect(held.voiceTakeIdentity(scope: scope, enclosingClipID: nil) == cut.voiceTakeIdentity(scope: scope, enclosingClipID: nil))
            #expect(held.rewriteInputs(scope: scope, enclosingClipID: nil) == cut.rewriteInputs(scope: scope, enclosingClipID: nil))
            func clipCuts(_ project: Project) throws -> [MediaInterval] {
                let state = try #require(try EditState(project: project))
                let clip = try #require(project.edits.clips.first { $0.id == "clip-main" })
                return try EditPlan.build(transcript: state.transcript, editState: state, activeClip: clip, duration: project.media.source.durationSeconds,
                                          sampleRate: 48_000).cuts
            }
            #expect(try clipCuts(held) == clipCuts(cut))
            let selection = RewriteScope.selection(2...6)
            let dropped = try CutEdges.finalize(before: cut, after: both, envelopes: [:], freeze: paid(.fullTake))
            #expect(dropped.edits.cutEdges.isEmpty)
            #expect(dropped.voiceTakeIdentity(scope: selection, enclosingClipID: nil) != cut.voiceTakeIdentity(scope: selection, enclosingClipID: nil))
        }
    }

    private func project(applying sets: [[String: Any]]) throws -> Project {
        let data = try Data(contentsOf: shared.appendingPathComponent(cases.project))
        var root: Any = try JSONSerialization.jsonObject(with: data)
        for set in sets {
            let path = try #require(set["path"] as? String)
            root = try Self.setting(root, at: path.split(separator: "/", omittingEmptySubsequences: true).map(String.init), to: set["value"] ?? NSNull())
        }
        return try JSONProjectStore.decode(JSONSerialization.data(withJSONObject: root))
    }
    /// `value` at the JSON pointer `path` (no escapes) in `node`.
    private static func setting(_ node: Any, at path: [String], to value: Any) throws -> Any {
        guard let key = path.first else { return value }
        let rest = Array(path.dropFirst())
        if var object = node as? [String: Any] {
            object[key] = try setting(object[key] ?? NSNull(), at: rest, to: value)
            return object
        }
        var array = try #require(node as? [Any], "\(key) is not in an object or array")
        let index = try #require(Int(key))
        array[index] = try setting(array[index], at: rest, to: value)
        return array
    }
    private static func scope(_ scope: Cases.Scope) throws -> (RewriteScope, String?) {
        switch scope.kind {
        case "clip": return (.clip(try #require(scope.clipId)), nil)
        case "fullTake": return (.fullTake, nil)
        case "selection": return (.selection(try #require(scope.first)...(try #require(scope.last))), scope.enclosingClipId)
        default: throw CocoaError(.coderInvalidValue)
        }
    }
}
#endif
