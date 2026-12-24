#if DEBUG
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia
@testable import VoxClip

/// Settings for an editor in a temporary data folder: nothing loads or saves.
private actor CutEdgeTestSettings: SettingsStore {
    func load() async throws -> SettingsDocument { SettingsDocument(values: ["update.autoCheck": .bool(false)]) }
    func save(_ settings: SettingsDocument) async throws {}
    func flush() async throws {}
}

/// Cut edges seated in the quiet in the Mac editor (editing §5.10, issue #42 CE4): the commit hook in `replace`, the
/// freeze it reads, the edit bar's offer and per-cut rows, and Edit ▸ Fix Cut Edges. The words and levels are the
/// spec's V1–V3 layout: touching w1 0.30–0.80, w2 0.80–1.30 and w3 1.30–1.90, speech at 0.5 with dips at 0.0625.
@Suite("Cut edges in the editor", .serialized, .offlineFixtures)
@MainActor struct CutEdgesEditorTests {
    /// 300 frames of 10 ms: room tone at 2^-9, speech at 0.5 over frames 30–189, and the dips given.
    static func levels(dips: [ClosedRange<Int>]) -> [Float] {
        var levels = [Float](repeating: 0x1p-9, count: 300)
        for frame in 30...189 { levels[frame] = 0.5 }
        for dip in dips { for frame in dip { levels[frame] = 0.0625 } }
        return levels
    }
    /// V3: a dip before w2's true start and one after its true end, so both seams move.
    static let bothSeams = levels(dips: [69...71, 119...121])

    private func app() throws -> AppModel {
        let parent = ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let root = parent.appendingPathComponent("voxclip-cut-edges-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Cache"), withIntermediateDirectories: true)
        return AppModel(settingsStore: CutEdgeTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
    }

    static func project(cut: [String] = []) throws -> Project {
        let shared = try SharedResources.locate()
        // At v4, as a project with Voice Lab segments is.
        var project = try ContextDemoProject.upgradeToV4(JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip"))))
        project.transcript?.words = [("w1", 0.30, 0.80), ("w2", 0.80, 1.30), ("w3", 1.30, 1.90)].map {
            TimedWord(id: $0.0, text: $0.0, kind: .word, start: $0.1, end: $0.2)
        }
        project.transcript?.durationSeconds = 3
        project.media.source.durationSeconds = 3
        project.edits = ProjectEdits(pauseThresholdSeconds: 0.8, cutWordIds: cut)
        return project
    }

    /// An editable editor over `project` with its waveform loaded, or none.
    private func editor(_ app: AppModel, project: Project, levels: [Float]? = bothSeams) -> (EditorModel, UndoManager) {
        let model = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        model.mediaResolved = true
        model.refresh()
        if let levels { model.waveform = WaveformData(fine: levels) }
        return (model, undo)
    }

    private func step(_ undo: UndoManager, _ body: () -> Void) {
        undo.beginUndoGrouping(); body(); undo.endUndoGrouping()
    }

    @Test func aNewCutLandsInTheQuietInTheSameUndoStep() throws {
        let app = try app()
        let original = try Self.project()
        let (model, undo) = editor(app, project: original)
        defer { model.close(); try? FileManager.default.removeItem(at: app.locations.root) }
        let steps = model.undoSteps
        model.selectedWordIDs = ["w2"]
        step(undo) { model.cutSelection() }
        #expect(model.project.edits.cutWordIds == ["w2"])
        #expect(model.project.edits.cutEdges == ["w2": 0.705, "w3": 1.205])
        #expect(model.project.schemaVersion == 8)
        #expect(model.undoSteps == steps + 1 && undo.undoActionName == "Cut selection")
        #expect(model.plan?.cuts == [MediaInterval(startSample: 33_840, endSample: 57_840)])
        undo.undo()
        #expect(model.project.edits == original.edits && model.project.schemaVersion == original.schemaVersion)
        undo.redo()
        #expect(model.project.edits.cutEdges == ["w2": 0.705, "w3": 1.205])
    }

    @Test func aCutWithoutAWaveformAndItsRestoreKeepTodaysPadding() throws {
        let app = try app()
        let original = try Self.project()
        let (model, undo) = editor(app, project: original, levels: nil)
        defer { model.close(); try? FileManager.default.removeItem(at: app.locations.root) }
        model.selectedWordIDs = ["w2"]
        step(undo) { model.cutSelection() }
        #expect(model.project.edits.cutEdges.isEmpty && model.project.schemaVersion == original.schemaVersion)
        #expect(model.plan?.cuts == [MediaInterval(startSample: 38_400, endSample: 62_400)])
        // Seated, then restored as a new step (not an Undo): the edits are byte for byte the ones before the cut.
        model.waveform = WaveformData(fine: Self.bothSeams)
        step(undo) { model.cutSelection(restore: true) }
        step(undo) { model.cutSelection() }
        #expect(model.project.edits.cutEdges == ["w2": 0.705, "w3": 1.205])
        step(undo) { model.cutSelection(restore: true) }
        #expect(try ProjectJSON.encoder().encode(model.project.edits) == ProjectJSON.encoder().encode(original.edits))
        // The v4 file went to v8 with its first key and lands at 6 once the last one goes (editing §10.1).
        #expect(model.project.schemaVersion == 6)
    }

    /// The editor reuses its planning segments when only cut words change, flipping their cut flags. A stored edge is on
    /// the segment beside its boundary, so a step that keeps the keys and swaps the side that is cut plans as a fresh
    /// editor does: here w2's two edges become w1's end and w3's start.
    @Test func aSwapAroundStoredEdgesPlansAsAFreshEditorDoes() throws {
        let app = try app()
        let (model, undo) = editor(app, project: try Self.project())
        defer { model.close(); try? FileManager.default.removeItem(at: app.locations.root) }
        model.selectedWordIDs = ["w2"]
        step(undo) { model.cutSelection() }
        #expect(model.project.edits.cutEdges == ["w2": 0.705, "w3": 1.205])
        // Without levels the swap seats nothing, and both keys stay at a kept/cut boundary.
        model.waveform = nil
        var swapped = model.project
        swapped.edits.cutWordIds = ["w1", "w3"]
        step(undo) { model.replace(swapped, name: "Swap cuts") }
        #expect(model.project.edits.cutWordIds == ["w1", "w3"] && model.project.edits.cutEdges == ["w2": 0.705, "w3": 1.205])
        #expect(model.plan?.cuts == [MediaInterval(startSample: 9_600, endSample: 33_840), MediaInterval(startSample: 57_840, endSample: 96_000)])
        let (fresh, _) = editor(app, project: model.project, levels: nil)
        defer { fresh.close() }
        #expect(model.plan == fresh.plan)
    }

    /// V1's levels: only the w2|w3 edge would move (to 1.205). Each kind of paid or open work keeps it where it is.
    static let lateBoundary = levels(dips: [79...81, 119...121])

    private func cutW2(_ app: AppModel, _ project: Project, prepare: (EditorModel) throws -> Void = { _ in }) throws -> [String: Double] {
        let (model, undo) = editor(app, project: project, levels: Self.lateBoundary)
        defer { model.close() }
        try prepare(model)
        model.selectedWordIDs = ["w2"]
        step(undo) { model.cutSelection() }
        #expect(model.project.edits.cutWordIds == ["w2"])
        return model.project.edits.cutEdges
    }

    /// A clip over w3 alone, so the w2|w3 edge is that clip's edge.
    static func projectWithClip() throws -> Project {
        var project = try project()
        project.edits.clips = [ClipRange(id: "c3", startWordId: "w3", endWordId: "w3")]
        return project
    }

    @Test func paidAndOpenWorkKeepTheEdgesBesideIt() throws {
        let app = try app()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }
        #expect(try cutW2(app, Self.projectWithClip()) == ["w3": 1.205])
        // A voice patch over w3, enabled or not.
        let shared = try SharedResources.locate()
        let revoiced = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/voice-lab/whole-clip-revoice-project.voxclip")))
        var segment = try #require(revoiced.voiceLab.segments.first)
        segment.replace = VoiceLabReplacement(start: 1.30, end: 1.90, firstWordId: "w3", lastWordId: "w3")
        segment.candidates = segment.candidates.map { candidate in
            var candidate = candidate
            candidate.recipe?.video.mode = .source
            return candidate
        }
        for enabled in [true, false] {
            var patched = try Self.projectWithClip()
            segment.enabled = enabled
            patched.voiceLab.segments = [segment]
            #expect(try cutW2(app, patched).isEmpty, "voice patch, enabled \(enabled)")
        }
        // A whole-clip revoice of the clip over w3.
        var whole = try Self.projectWithClip()
        var record = try #require(revoiced.voiceLab.wholeClipRevoices?.first)
        record.clipId = "c3"
        whole.voiceLab.wholeClipRevoices = [record]
        #expect(try cutW2(app, whole).isEmpty, "whole-clip revoice")
        // An open Rewrite on that clip with paid takes (spec §3.2b); one with nothing paid yet keeps nothing.
        for takes in [true, false] {
            var paid: Bool?
            let edges = try cutW2(app, Self.projectWithClip()) { model in
                let session = RewriteSession(editor: model, scope: .clip("c3"), envelope: nil, connector: nil)
                model.rewrite = session
                if takes { try DebugRewriteGeneration.install("ready", in: session) }
                paid = session.hasPaidWork
            }
            #expect(paid == takes && edges == (takes ? [:] : ["w3": 1.205]), "open Rewrite, paid takes \(takes)")
        }
        // Paid takes saved beside the project for that clip; a saved proposal with nothing paid keeps nothing.
        for takes in [1, 0] {
            let project = try Self.projectWithClip()
            let url = try #require(RewriteSavedProposalStore.url(paidRoot: app.locations.root.appendingPathComponent("VoiceLab", isDirectory: true),
                                                                 projectId: project.id, scope: "clip:c3"))
            let saved = RewriteSavedProposal(projectId: project.id, scope: "clip:c3", inputs: "x", instruction: "", changes: [], kept: [], pricedAnyway: [],
                                             voiceRecordID: nil, patchTakes: takes, patchUSD: 0, patchRequests: [], wholeClip: nil, savedAt: Date())
            try RewriteSavedProposalStore.write(RewriteSavedProposalStore.encode(saved), to: url)
            #expect(try cutW2(app, project) == (takes > 0 ? [:] : ["w3": 1.205]), "saved proposal with \(takes) paid takes")
            RewriteSavedProposalStore.remove(url)
        }
    }

    /// Restoring cut w2 beside a whole-clip revoice of the clip over w3, through the editor's commit: a w3 key on w2's side
    /// of the clip's edge 1.30 stays and the revoice stays current; one inside w3 moved the clip's edge, so it goes and the
    /// revoice is stale. Undo brings the key back either way.
    @Test func restoringACutBesidePaidWorkHoldsOnlyAnOutsideKey() throws {
        let app = try app()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }
        let shared = try SharedResources.locate()
        let revoiced = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/voice-lab/whole-clip-revoice-project.voxclip")))
        var record = try #require(revoiced.voiceLab.wholeClipRevoices?.first)
        record.clipId = "c3"
        let scope = RewriteScope.clip("c3")
        for (key, held) in [(1.205, true), (1.405, false)] {
            var project = try Self.projectWithClip()
            project.edits.cutWordIds = ["w2"]
            project.edits.cutEdges = ["w3": key]
            project.schemaVersion = 8
            project.voiceLab.wholeClipRevoices = [record]
            let (model, undo) = editor(app, project: project, levels: Self.lateBoundary)
            defer { model.close() }
            let before = model.project
            model.selectedWordIDs = ["w2"]
            step(undo) { model.cutSelection(restore: true) }
            #expect(model.project.edits.cutWordIds.isEmpty, "key \(key)")
            #expect(model.project.edits.cutEdges == (held ? ["w3": key] : [:]), "key \(key)")
            #expect((model.project.voiceTakeIdentity(scope: scope, enclosingClipID: nil) == before.voiceTakeIdentity(scope: scope, enclosingClipID: nil)) == held,
                    "key \(key)")
            undo.undo()
            #expect(model.project.edits == before.edits, "key \(key)")
        }
    }

    /// Cutting w1 just outside paid work that starts at cut w2, whose w1|w2 key 0.905 lies inside w2 (past the word edge
    /// 0.80), through the editor's commit. The key is held only where the editor gives the work its clip's plan: a clip's
    /// whole-clip revoice or saved proposal over w2-w3, and a Rewrite of a selection inside that clip, keep the key and their
    /// identity, because the clip's plan cut w1 and w2 both before the commit. A Rewrite of a selection outside every clip is
    /// heard through the full take, where the key kept w2's head audible and the cut closes it, so the key goes. An open
    /// Rewrite with no takes yet is not paid work (spec §3.2b), so it holds nothing, but dropping the unused key leaves
    /// its clip-plan voice identity unchanged.
    @Test func cuttingBesideACutEdgeWordHoldsTheKeyOnlyForAClipPlan() throws {
        let app = try app()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }
        let shared = try SharedResources.locate()
        let revoiced = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/voice-lab/whole-clip-revoice-project.voxclip")))
        var record = try #require(revoiced.voiceLab.wholeClipRevoices?.first)
        record.clipId = "c23"
        func project(clip: Bool) throws -> Project {
            var project = try Self.project(cut: ["w2"])
            if clip { project.edits.clips = [ClipRange(id: "c23", startWordId: "w2", endWordId: "w3")] }
            project.edits.cutEdges = ["w2": 0.905]
            project.schemaVersion = 8
            return project
        }
        struct Case {
            let name: String, clip: Bool, scope: RewriteScope, enclosing: String?, held: Bool, identityUnchanged: Bool
            var revoiced = false
            var prepare: @MainActor (EditorModel) -> Void = { _ in }
            var saved: (scope: String, loads: Bool)?
        }
        let cases = [
            Case(name: "whole-clip revoice", clip: true, scope: .clip("c23"), enclosing: nil, held: true, identityUnchanged: true, revoiced: true),
            Case(name: "saved clip proposal", clip: true, scope: .clip("c23"), enclosing: nil, held: true, identityUnchanged: true,
                 saved: ("clip:c23", true)),
            Case(name: "open selection outside every clip", clip: false, scope: .selection(1...2), enclosing: nil, held: false, identityUnchanged: false,
                 prepare: { $0.rewrite = RewriteSession(editor: $0, scope: .selection(1...2), envelope: nil, connector: nil) }),
            Case(name: "saved selection outside every clip", clip: false, scope: .selection(1...2), enclosing: nil, held: false, identityUnchanged: false,
                 saved: ("selection:1-2:", false)),
            Case(name: "open selection inside the clip, no takes yet", clip: true, scope: .selection(1...1), enclosing: "c23", held: false, identityUnchanged: true,
                 prepare: { $0.rewrite = RewriteSession(editor: $0, scope: .selection(1...1), envelope: nil, connector: nil, forClipID: "c23") }),
            Case(name: "saved selection inside the clip", clip: true, scope: .selection(1...1), enclosing: "c23", held: true, identityUnchanged: true,
                 saved: ("selection:1-1:c23", true)),
        ]
        for test in cases {
            var start = try project(clip: test.clip)
            if test.revoiced { start.voiceLab.wholeClipRevoices = [record] }
            let saved = try test.saved.map { try savePaidProposal(app, start, scope: $0.scope, rewriteScope: test.scope, clip: test.enclosing) }
            defer { saved.map { RewriteSavedProposalStore.remove($0.0) } }
            let (model, undo) = editor(app, project: start, levels: Self.lateBoundary)
            defer { model.close() }
            test.prepare(model)
            let before = model.project
            model.selectedWordIDs = ["w1"]
            step(undo) { model.cutSelection() }
            #expect(model.project.edits.cutWordIds == ["w1", "w2"], "\(test.name)")
            #expect(model.project.edits.cutEdges == (test.held ? ["w2": 0.905] : [:]), "\(test.name)")
            #expect((model.project.voiceTakeIdentity(scope: test.scope, enclosingClipID: test.enclosing)
                     == before.voiceTakeIdentity(scope: test.scope, enclosingClipID: test.enclosing)) == test.identityUnchanged, "\(test.name)")
            if let digest = saved?.1, let expected = test.saved?.loads {
                #expect((digest(model.project) == digest(before)) == expected, "\(test.name)")
            }
            undo.undo()
            #expect(model.project.edits == before.edits, "\(test.name)")
        }
    }

    // MARK: Old cuts

    @Test func oldCutsAreOfferedInlineAndFixedInOneStep() throws {
        let app = try app()
        let original = try Self.project(cut: ["w2"])
        let (model, undo) = editor(app, project: original)
        defer { model.close(); try? FileManager.default.removeItem(at: app.locations.root) }
        // Opening changes nothing; the edit bar offers the two edges.
        #expect(model.project == original)
        #expect(model.cutEdgeOffer == CutEdges.Offer(count: 2, frozen: 0, unloaded: []))
        #expect(model.cutEdgeBarRow == CutEdgeBarRow(text: "2 cuts can land in the quiet", action: "Fix cut edges"))
        #expect(model.canFixCutEdges && model.fixCutEdgesReason == nil && model.mutationEnabled(77) == true)
        let steps = model.undoSteps
        step(undo) { model.fixCutEdges() }
        #expect(model.undoSteps == steps + 1 && undo.undoActionName == "Fix cut edges")
        #expect(model.project.edits.cutEdges == ["w2": 0.705, "w3": 1.205] && model.project.schemaVersion == 8)
        #expect(model.plan?.cuts == [MediaInterval(startSample: 33_840, endSample: 57_840)])
        #expect(model.cutEdgeBarRow == CutEdgeBarRow(text: "Moved 2 cut edges into the quiet"))
        #expect(model.lastAnnouncement == "Moved 2 cut edges into the quiet")
        // Edit ▸ Fix Cut Edges stays, disabled with its reason.
        #expect(!model.canFixCutEdges && model.fixCutEdgesReason == "All cut edges are in the quiet")
        undo.undo()
        #expect(model.project == original && model.cutEdgeBarRow?.action == "Fix cut edges")
    }

    @Test func fixingBesideAVoicePatchSaysWhatItKept() throws {
        let app = try app()
        var project = try Self.project(cut: ["w2"])
        let shared = try SharedResources.locate()
        let revoiced = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/voice-lab/whole-clip-revoice-project.voxclip")))
        var segment = try #require(revoiced.voiceLab.segments.first)
        segment.replace = VoiceLabReplacement(start: 1.30, end: 1.90, firstWordId: "w3", lastWordId: "w3")
        // Its takes play the source video: a lip sync would hold every edge of the take (`oldCutsInsidePaidWorkKeepTheirEdges`).
        segment.candidates = segment.candidates.map { candidate in
            var candidate = candidate
            candidate.recipe?.video.mode = .source
            return candidate
        }
        project.voiceLab.segments = [segment]
        let (model, undo) = editor(app, project: project)
        defer { model.close(); try? FileManager.default.removeItem(at: app.locations.root) }
        #expect(model.cutEdgeOffer == CutEdges.Offer(count: 1, frozen: 1, unloaded: []))
        #expect(model.cutEdgeBarRow?.text == "1 cut can land in the quiet")
        step(undo) { model.fixCutEdges() }
        #expect(model.project.edits.cutEdges == ["w2": 0.705])
        #expect(model.cutEdgeBarRow == CutEdgeBarRow(text: "Moved 1 cut edge into the quiet · 1 kept beside voice patches"))
    }

    /// Saves a Rewrite proposal with one paid take beside `project` for `scope`, with the inputs digest the session
    /// compares on reopening, and returns that digest's reader.
    private func savePaidProposal(_ app: AppModel, _ project: Project, scope: String, rewriteScope: RewriteScope, clip: String?) throws -> (URL, (Project) -> String?) {
        let url = try #require(RewriteSavedProposalStore.url(paidRoot: app.locations.root.appendingPathComponent("VoiceLab", isDirectory: true),
                                                             projectId: project.id, scope: scope))
        let digest: (Project) -> String? = { RewriteSession.inputsDigest(RewriteSession.asReopened($0).rewriteInputs(scope: rewriteScope, enclosingClipID: clip)) }
        let saved = RewriteSavedProposal(projectId: project.id, scope: scope, inputs: try #require(digest(project)), instruction: "", changes: [], kept: [],
                                         pricedAnyway: [], voiceRecordID: nil, patchTakes: 1, patchUSD: 0, patchRequests: [], wholeClip: nil, savedAt: Date())
        try RewriteSavedProposalStore.write(RewriteSavedProposalStore.encode(saved), to: url)
        return (url, digest)
    }

    /// An old cut inside paid work (both words of the edge in a clip with paid takes saved, or anywhere under a full-take
    /// proposal): Fix cut edges and the selected cut's action leave it alone, so the saved proposal still restores.
    @Test func oldCutsInsidePaidWorkKeepTheirEdges() throws {
        let app = try app()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }
        var project = try Self.project(cut: ["w2"])
        project.edits.clips = [ClipRange(id: "c23", startWordId: "w2", endWordId: "w3")]
        let (url, digest) = try savePaidProposal(app, project, scope: "clip:c23", rewriteScope: .clip("c23"), clip: "c23")
        let before = digest(project)
        let (model, undo) = editor(app, project: project, levels: Self.lateBoundary)
        defer { model.close() }
        #expect(model.cutEdgeOffer == CutEdges.Offer(count: 0, frozen: 1, unloaded: []))
        #expect(!model.canFixCutEdges && model.cutEdgeBarRow == nil)
        let steps = model.undoSteps
        step(undo) { model.fixCutEdges() }
        model.selectedWordIDs = ["w2"]
        #expect(model.cutEdgeBarRow == CutEdgeBarRow(text: "Cut edge: word edge", action: "Use quiet point", reason: "Kept beside a voice patch"))
        step(undo) { model.runCutEdgeBarAction() }
        #expect(model.undoSteps == steps && model.project.edits.cutEdges.isEmpty && digest(model.project) == before)
        RewriteSavedProposalStore.remove(url)
        // A full-take proposal holds every edge of the first recording.
        let plain = try Self.project(cut: ["w2"])
        let (fullURL, fullDigest) = try savePaidProposal(app, plain, scope: "full", rewriteScope: .fullTake, clip: nil)
        defer { RewriteSavedProposalStore.remove(fullURL) }
        let (whole, wholeUndo) = editor(app, project: plain)
        defer { whole.close() }
        #expect(whole.cutEdgeOffer == CutEdges.Offer(count: 0, frozen: 2, unloaded: []))
        step(wholeUndo) { whole.fixCutEdges() }
        #expect(whole.project.edits.cutEdges.isEmpty && fullDigest(whole.project) == fullDigest(plain))
        // So does a lip sync outside every clip, even with its patch clear of both edges.
        let shared = try SharedResources.locate()
        let revoiced = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/voice-lab/whole-clip-revoice-project.voxclip")))
        var segment = try #require(revoiced.voiceLab.segments.first)
        segment.replace = VoiceLabReplacement(start: 0.30, end: 0.50, firstWordId: "w1", lastWordId: "w1")
        segment.candidates = segment.candidates.map { candidate in
            var candidate = candidate
            candidate.recipe?.video.mode = .lipsync
            return candidate
        }
        var lipSynced = try Self.project(cut: ["w2"])
        lipSynced.voiceLab.segments = [segment]
        let (synced, _) = editor(app, project: lipSynced)
        defer { synced.close() }
        #expect(synced.cutEdgeOffer == CutEdges.Offer(count: 0, frozen: 2, unloaded: []))
    }

    @Test func fixCutEdgesSaysWhyItCannotRun() throws {
        let app = try app()
        let (loading, _) = editor(app, project: try Self.project(cut: ["w2"]), levels: nil)
        defer { loading.close(); try? FileManager.default.removeItem(at: app.locations.root) }
        #expect(loading.cutEdgeOffer.unloaded == [loading.project.media.source.contentKey] && loading.cutEdgeBarRow == nil)
        #expect(!loading.canFixCutEdges && loading.fixCutEdgesReason == "Waveform still loading")
        // The video is missing: its waveform can't load until it is found again.
        var project = try Self.project(cut: ["w2"])
        project.media.source.absolutePath = app.locations.root.appendingPathComponent("absent.mov").path
        let missing = EditorModel(document: VoxClipDocument(project: project, demo: false), app: app, preview: DemoPreviewEngine())
        defer { missing.close() }
        missing.markMediaCheckedForAudit()
        let label = ProjectClock.label(project.media.source)
        #expect(missing.fixCutEdgesReason == "Reconnect \(label) to fix its cut edges")
        // No old cut to move.
        let (none, _) = editor(app, project: try Self.project())
        defer { none.close() }
        #expect(none.fixCutEdgesReason == "All cut edges are in the quiet" && none.cutEdgeBarRow == nil)
    }

    /// A video that is there but can't be read (W3): its load ends without levels, so its cuts say Reconnect rather than
    /// "Waveform still loading" for good, as the only recording or as a later one beside a recording that loads.
    @Test func aRecordingThatCannotBeReadSaysReconnect() async throws {
        let app = try app()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }
        let unreadable = app.locations.root.appendingPathComponent("unreadable.mov"), readable = app.locations.root.appendingPathComponent("readable.wav")
        try Data("not a video".utf8).write(to: unreadable)
        let pcm = try PCMFile(url: readable, rate: 48_000, channels: 1, float: false)
        try pcm.append(Data(count: 48_000 * 2 * 3))
        try pcm.finish()
        let primaryKey = try await Task.detached { try JSONProjectStore.contentKey(for: readable) }.value
        let primarySize = try #require(readable.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        func opened(_ project: Project) -> EditorModel {
            let model = EditorModel(document: VoxClipDocument(project: project, demo: false), app: app, preview: DemoPreviewEngine())
            model.mediaResolved = true
            model.refresh()
            return model
        }
        var single = try Self.project(cut: ["w2"])
        single.media.source.absolutePath = unreadable.path
        let one = opened(single)
        defer { one.close() }
        one.selectedWordIDs = ["w2"]
        #expect(one.cutEdgeBarRow?.reason == "Waveform still loading")
        await one.waveformTask?.value
        let reconnect = "Reconnect \(ProjectClock.label(single.media.source)) to fix its cut edges"
        #expect(one.waveform == nil && one.cutEdgeBarRow?.reason == reconnect, "\(String(describing: one.cutEdgeBarRow))")
        #expect(one.fixCutEdgesReason == reconnect)
        // Two recordings: the first loads; the second is the file recorded but can't be decoded, or isn't the file recorded.
        let shared = try SharedResources.locate()
        for recorded in [true, false] {
            var two = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/recordings/two-recordings.voxclip")))
            var sources = try #require(two.media.spokenSources)
            let companion = try #require(two.media.additionalSources.firstIndex { $0.contentKey == sources[0].sourceKey })
            if recorded {
                let key = try JSONProjectStore.contentKey(for: unreadable)
                sources[0].sourceKey = key
                two.media.additionalSources[companion].contentKey = key
                two.media.additionalSources[companion].sizeBytes = Int64(try Data(contentsOf: unreadable).count)
            }
            sources[0].transcript.words = try #require(Self.project().transcript?.words)
            two.media.spokenSources = sources
            two.media.additionalSources[companion].durationSeconds = 3
            two.media.additionalSources[companion].absolutePath = unreadable.path
            two.media.source.absolutePath = readable.path
            two.media.source.contentKey = primaryKey
            two.media.source.sizeBytes = Int64(primarySize)
            two.edits.cutWordIds = ["r2.w2"]; two.edits.cutPauseIds = []; two.edits.clips = []; two.edits.activeClipId = nil
            let model = opened(two)
            defer { model.close() }
            await model.refreshRecordingMedia()
            await model.waveformTask?.value
            let key = sources[0].sourceKey
            #expect(model.waveform != nil && model.recordingWaveforms.keys.sorted() == [two.media.source.contentKey], "The first recording loads")
            #expect(model.recordingIsMissing(key) == !recorded)
            model.selectedWordIDs = ["r2.w2"]
            let later = "Reconnect \(model.recordingLabel(key)) to fix its cut edges"
            #expect(model.recordingLabel(key) != ProjectClock.label(two.media.source))
            #expect(model.cutEdgeBarRow?.reason == later && model.fixCutEdgesReason == later, "recorded \(recorded): \(String(describing: model.cutEdgeBarRow))")
        }
    }

    // MARK: A selected cut

    @Test func aSelectedCutGoesToItsWordEdgeAndBack() throws {
        let app = try app()
        var seated = try Self.project(cut: ["w2"])
        seated.edits.cutEdges = ["w2": 0.705, "w3": 1.205]
        seated.schemaVersion = 8
        let (model, undo) = editor(app, project: seated)
        defer { model.close(); try? FileManager.default.removeItem(at: app.locations.root) }
        #expect(model.cutEdgeBarRow == nil)
        model.selectedWordIDs = ["w2"]
        #expect(model.cutEdgeBarRow == CutEdgeBarRow(text: "Cut edge: quiet point", action: "Use word edge"))
        let steps = model.undoSteps
        step(undo) { model.runCutEdgeBarAction() }
        #expect(model.undoSteps == steps + 1 && undo.undoActionName == "Use word edge")
        // The pin is the word edge itself, which today's padding gave: the cut is the stored words' cut again.
        #expect(model.project.edits.cutEdges == ["w2": 0.80, "w3": 1.30])
        #expect(model.plan?.cuts == [MediaInterval(startSample: 38_400, endSample: 62_400)])
        #expect(model.cutEdgeBarRow == CutEdgeBarRow(text: "Cut edge: word edge", action: "Use quiet point"))
        // A pin stays: nothing is offered for it.
        model.selectedWordIDs = []
        #expect(model.cutEdgeBarRow == nil && model.fixCutEdgesReason == "All cut edges are in the quiet")
        model.selectedWordIDs = ["w2"]
        step(undo) { model.runCutEdgeBarAction() }
        #expect(undo.undoActionName == "Use quiet point" && model.project.edits.cutEdges == ["w2": 0.705, "w3": 1.205])
        #expect(model.plan?.cuts == [MediaInterval(startSample: 33_840, endSample: 57_840)])
        undo.undo()
        #expect(model.project.edits.cutEdges == ["w2": 0.80, "w3": 1.30])
    }

    @Test func aSelectedCutSaysWhyItsEdgeCannotMove() throws {
        let app = try app()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }
        let wordEdge = "Cut edge: word edge", quiet = "Use quiet point"
        // Coarticulated: no dip near either edge.
        let (flat, _) = editor(app, project: try Self.project(cut: ["w2"]), levels: Self.levels(dips: []))
        defer { flat.close() }
        flat.selectedWordIDs = ["w2"]
        #expect(flat.cutEdgeBarRow == CutEdgeBarRow(text: wordEdge, action: quiet, reason: "No quiet point near this edge"))
        let (loading, _) = editor(app, project: try Self.project(cut: ["w2"]), levels: nil)
        defer { loading.close() }
        loading.selectedWordIDs = ["w2"]
        #expect(loading.cutEdgeBarRow == CutEdgeBarRow(text: wordEdge, action: quiet, reason: "Waveform still loading"))
        // Beside a voice patch over w3 and w1 (both edges): an edge seated before the patch stays where it is.
        let shared = try SharedResources.locate()
        let revoiced = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/voice-lab/whole-clip-revoice-project.voxclip")))
        var segment = try #require(revoiced.voiceLab.segments.first)
        var patched = try Self.project(cut: ["w2"])
        segment.replace = VoiceLabReplacement(start: 0.30, end: 1.90, firstWordId: "w1", lastWordId: "w3")
        patched.voiceLab.segments = [segment]
        let (frozen, _) = editor(app, project: patched)
        defer { frozen.close() }
        frozen.selectedWordIDs = ["w2"]
        #expect(frozen.cutEdgeBarRow == CutEdgeBarRow(text: wordEdge, action: quiet, reason: "Kept beside a voice patch"))
        patched.edits.cutEdges = ["w3": 1.205]
        patched.schemaVersion = 8
        let (kept, _) = editor(app, project: patched)
        defer { kept.close() }
        kept.selectedWordIDs = ["w2"]
        #expect(kept.cutEdgeBarRow == CutEdgeBarRow(text: "Cut edge: quiet point", action: "Use word edge", reason: "Kept beside a voice patch"))
        kept.runCutEdgeBarAction()
        #expect(kept.project.edits.cutEdges == ["w3": 1.205])
    }

    /// The shallow timeline's Edit menu keeps the cut edge rows while the timeline can't be edited, off with that reason.
    @Test func theShallowMenuSaysWhyItsCutEdgeRowsAreOffWhileTheTimelineCannotBeEdited() async throws {
        let app = try app()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }
        var seated = try Self.project(cut: ["w2"])
        seated.edits.cutEdges = ["w2": 0.705, "w3": 1.205]
        seated.schemaVersion = 8
        let (offer, _) = editor(app, project: try Self.project(cut: ["w2"])), (selected, _) = editor(app, project: seated)
        defer { offer.close(); selected.close() }
        selected.selectedWordIDs = ["w2"]
        func rows(_ model: EditorModel) -> [String] {
            let actions = TimelineEditBar.menuGroups(model)[2]
            return TimelineEditBar.menuRows(actions).map { row in
                switch row {
                case .action(let index): actions[index].enabled ? actions[index].title : "(\(actions[index].title))"
                case .reason(let text): "— " + text
                }
            }
        }
        #expect(rows(offer) == ["Fix cut edges"])
        #expect(rows(selected) == ["Use word edge", "(Fix cut edges)", "— All cut edges are in the quiet"])
        offer.mediaResolved = false; selected.mediaResolved = false
        #expect(!offer.capabilities.edit && !selected.capabilities.edit)
        let notReady = "— " + EditorModel.timelineNotReadyReason
        #expect(rows(offer) == ["(Fix cut edges)", notReady])
        #expect(rows(selected) == ["(Use word edge)", "(Fix cut edges)", notReady])
        // The bar's row gives the same reason: its action is off, and its help, VoiceOver label and inline line say why.
        let row = try #require(offer.cutEdgeBarRow), reason = EditorModel.timelineNotReadyReason
        #expect(row.action == "Fix cut edges" && row.reason == nil)
        for (width, action, line) in [(1056.0, "off | Fix cut edges | \(reason)", reason as String?),
                                      (160.0, "off | \(row.text), Fix cut edges, \(reason) | \(row.text). \(reason)", nil)] {
            let host = NSHostingView(rootView: TimelineCutEdgeRow(model: offer, row: row))
            host.frame = CGRect(x: 0, y: 0, width: width, height: 28)
            for _ in 0..<20 where DebugRightColumn.texts(in: host)["timeline.cutEdges.action"] == nil { host.layoutSubtreeIfNeeded(); await Task.yield() }
            let texts = DebugRightColumn.texts(in: host)
            #expect(texts["timeline.cutEdges.action"] == action && texts["timeline.cutEdges.reason"] == line, "at \(width): \(texts)")
        }
    }

    /// The row sits in the edit bar beside Cut selection and fits a narrow window: the hint and a reason give way first.
    @Test func theEditBarRowFitsBesideCutSelection() async throws {
        let app = try app()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }
        let (offer, _) = editor(app, project: try Self.project(cut: ["w2"]))
        let (flat, _) = editor(app, project: try Self.project(cut: ["w2"]), levels: Self.levels(dips: []))
        defer { offer.close(); flat.close() }
        flat.selectedWordIDs = ["w2"]
        for (name, model) in [("offer", offer), ("no-quiet-point", flat)] {
            for width in [700.0, 1056.0] {
                let size = NSSize(width: width, height: 210)
                let host = ShellHost.controller(TimelinePanel(model: model, shell: WorkspaceShell(app: app)), app: app)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.contentViewController = host
                defer { window.close() }
                host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutSubtreeIfNeeded()
                let rects = DebugRightColumn.markers(in: host.view)
                let action = try #require(rects["timeline.cutEdges.action"], "\(name) at \(width)")
                let cut = try #require(rects["timeline.cutSelection"])
                #expect(action.width > 5 && action.minX > cut.maxX && action.maxX <= size.width, "\(name) at \(width)")
            }
            try await ReviewCaptures.capture(TimelineEditBar(model: model), name: "cut-edges-\(name)", size: CGSize(width: 1056, height: 28))
        }
    }

    /// The app's own self-test cases (`-uiSelfTest`) run here too: the seam, A1, preview against export, undo steps and
    /// disabled reasons.
    @Test func theDebugCasesPass() async throws {
        let app = try app()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }
        let shared = try SharedResources.locate()
        let fixture = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        let results = try await DebugCutEdges.run(app: app, fixture: fixture)
        #expect(results.count >= 14)
        for result in results { #expect(result.passed, "\(result.name)") }
    }

    @Test func editMenuListsFixCutEdges() throws {
        _ = NSApplication.shared
        let previous = NSApp.mainMenu
        defer { NSApp.mainMenu = previous }
        AppDelegate().installMenus()
        let edit = try #require(NSApp.mainMenu?.item(withTitle: "Edit")?.submenu)
        let item = try #require(edit.item(withTitle: "Fix Cut Edges"))
        #expect(item.tag == 77 && item.action == NSSelectorFromString("performEditorCommand:") && !item.isHidden)
        let restore = try #require(edit.item(withTitle: "Restore All Cuts"))
        #expect(edit.index(of: item) == edit.index(of: restore) + 1)
    }

    /// Saved paid-rewrite scopes are read from disk once rather than twice per cut, while saving, updating or deleting a
    /// paid proposal on disk while the project stays open updates edge freezing, `cutEdgeOffer` and `selectedCutEdge`
    /// immediately (F5).
    @Test func savedPaidRewriteScopesReadOnceAcrossCutsAndTrackDiskChanges() throws {
        let app = try app()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }

        // 1. Multiple consecutive cuts + offer/selection reads scan disk once total when nothing on disk changes.
        var multi = try Self.project()
        multi.transcript?.words = (0..<12).map { index in
            let start = 0.30 + Double(index) * 0.50
            return TimedWord(id: "w\(index)", text: "w\(index)", kind: .word, start: start, end: start + 0.50)
        }
        multi.transcript?.durationSeconds = 7.0
        multi.media.source.durationSeconds = 7.0
        multi.edits.clips = [ClipRange(id: "tail", startWordId: "w10", endWordId: "w11")]
        var levels = [Float](repeating: 0x1p-9, count: 700)
        for frame in 30..<630 { levels[frame] = 0.5 }
        for index in 1..<11 {
            let boundary = 30 + index * 50
            for frame in (boundary - 11)...(boundary - 9) { levels[frame] = 0.0625 }
        }
        let (tailURL, _) = try savePaidProposal(app, multi, scope: "clip:tail", rewriteScope: .clip("tail"), clip: "tail")
        defer { RewriteSavedProposalStore.remove(tailURL) }

        let (model, undo) = editor(app, project: multi, levels: levels)
        defer { model.close() }
        EditorModel.savedPaidRewriteScopeScansForTests = 0
        for id in ["w1", "w3", "w5", "w7"] {
            model.selectedWordIDs = [id]
            step(undo) { model.cutSelection() }
            _ = model.cutEdgeOffer
            _ = model.selectedCutEdge
        }
        #expect(EditorModel.savedPaidRewriteScopeScansForTests == 1)

        // 2. Saving and deleting a paid proposal while a project stays open updates freezing, offer and choice immediately.
        let liveProject = try Self.projectWithClip()
        let (live, liveUndo) = editor(app, project: liveProject, levels: Self.lateBoundary)
        defer { live.close() }
        EditorModel.savedPaidRewriteScopeScansForTests = 0

        // Unfrozen initially: cutting w1+w2 leaves w2|w3 as the only kept/cut boundary and moves w3 into the quiet.
        live.selectedWordIDs = ["w1", "w2"]
        step(liveUndo) { live.cutSelection() }
        #expect(live.project.edits.cutEdges == ["w3": 1.205])
        _ = live.cutEdgeOffer
        _ = live.selectedCutEdge
        #expect(EditorModel.savedPaidRewriteScopeScansForTests == 1)
        step(liveUndo) { live.cutSelection(restore: true) }
        #expect(live.project.edits.cutEdges.isEmpty)
        #expect(EditorModel.savedPaidRewriteScopeScansForTests == 1)

        // Save a paid proposal for clip c3 while the project stays open: next cut freezes w3.
        let (liveURL, _) = try savePaidProposal(app, live.project, scope: "clip:c3", rewriteScope: .clip("c3"), clip: "c3")
        defer { RewriteSavedProposalStore.remove(liveURL) }
        live.selectedWordIDs = ["w1", "w2"]
        step(liveUndo) { live.cutSelection() }
        #expect(live.project.edits.cutEdges.isEmpty, "Saving a paid proposal while open must freeze the next cut")
        #expect(live.cutEdgeOffer == CutEdges.Offer(count: 0, frozen: 1, unloaded: []))
        #expect(live.selectedCutEdge?.reason == "Kept beside a voice patch")
        #expect(EditorModel.savedPaidRewriteScopeScansForTests == 2)

        // Overwrite the saved proposal in place with 0 paid takes while open: offer and choice unfreeze immediately.
        let unpaid = RewriteSavedProposal(projectId: live.project.id, scope: "clip:c3", inputs: "x", instruction: "", changes: [], kept: [],
                                          pricedAnyway: [], voiceRecordID: nil, patchTakes: 0, patchUSD: 0, patchRequests: [], wholeClip: nil, savedAt: Date())
        try RewriteSavedProposalStore.encode(unpaid).write(to: liveURL)
        #expect(live.cutEdgeOffer == CutEdges.Offer(count: 1, frozen: 0, unloaded: []))
        #expect(live.selectedCutEdge?.reason == nil && live.selectedCutEdge?.writes == ["w3": 1.205])
        #expect(EditorModel.savedPaidRewriteScopeScansForTests == 3)

        // Re-save the paid proposal, then delete it while open: freezes again, then unfreezes immediately without editing.
        _ = try savePaidProposal(app, live.project, scope: "clip:c3", rewriteScope: .clip("c3"), clip: "c3")
        #expect(live.cutEdgeOffer == CutEdges.Offer(count: 0, frozen: 1, unloaded: []))
        #expect(live.selectedCutEdge?.reason == "Kept beside a voice patch")
        #expect(EditorModel.savedPaidRewriteScopeScansForTests == 4)

        RewriteSavedProposalStore.remove(liveURL)
        #expect(live.cutEdgeOffer == CutEdges.Offer(count: 1, frozen: 0, unloaded: []))
        #expect(live.selectedCutEdge?.reason == nil && live.selectedCutEdge?.writes == ["w3": 1.205])
        #expect(EditorModel.savedPaidRewriteScopeScansForTests == 5)
        // Re-reading without further disk changes does not rescan.
        _ = live.cutEdgeOffer
        _ = live.selectedCutEdge
        #expect(EditorModel.savedPaidRewriteScopeScansForTests == 5)
    }
}
#endif
