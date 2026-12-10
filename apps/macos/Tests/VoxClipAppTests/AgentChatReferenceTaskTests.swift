#if DEBUG
import Foundation
import Testing
@testable import VoxClip
@testable import VoxClipCore
import VoxClipTestSupport

@MainActor struct AgentChatReferenceTaskTests {
    @Test func sevenActionsKeepTheHandTrimAndExportBothShapes() async throws {
        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures/agent-chat/suggestion-cases.json")
        let data = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: fixtures))
        var fixture = try ProjectJSON.decode(JSONEncoder().encode(data[ai: "projects"][ai: "three"]))
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: output) }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        func localRecording(_ reference: MediaReference) throws -> MediaReference {
            let filename = URL(fileURLWithPath: reference.absolutePath).lastPathComponent
            let url = output.appendingPathComponent(filename)
            let bytes = Data(filename.utf8)
            try bytes.write(to: url)
            var local = reference
            local.absolutePath = url.path
            local.sizeBytes = Int64(bytes.count)
            local.contentKey = try JSONProjectStore.contentKey(for: url)
            return local
        }
        fixture.media.source = try localRecording(fixture.media.source)
        let companions = fixture.media.additionalSources
        fixture.media.additionalSources = try companions.map(localRecording)
        let localKeys = Dictionary(uniqueKeysWithValues: zip(companions.map(\.contentKey), fixture.media.additionalSources.map(\.contentKey)))
        if var spokenSources = fixture.media.spokenSources {
            for index in spokenSources.indices {
                spokenSources[index].sourceKey = try #require(localKeys[spokenSources[index].sourceKey])
            }
            fixture.media.spokenSources = spokenSources
        }
        fixture.export.aspect = .landscape
        fixture.captions.styleId = "off"
        fixture.music = [.init(id: "reference-bed", clipId: nil,
            asset: .init(file: "\(fixture.id)/music-reference-bed.wav", sha256: String(repeating: "a", count: 64), durationSeconds: 30),
            source: .library, title: "Reference bed", creator: "Fixture", license: .by,
            attribution: "Reference bed by Fixture", sourceUrl: "https://example.com/reference-bed")]
        let connector = ScriptedConnector(replies: [reply([proposal([
            "newClip": .object(["kind": .string("story"), "title": .string("X clip")]),
            "parts": parts([4...5, 8...9, 20...23, 32...34, 40...43]), "label": .string("Clip 1")
        ])])])
        let exporter = RegressionExporter(writesFiles: true)
        let app = AppModel(settingsStore: RegressionSettingsStore())
        app.connectorOverride = { _ in connector }
        app.set("llm.connector", .string(connector.id.rawValue))
        let shell = app.shell
        await shell.attachForTesting(VoxClipDocument(project: fixture), selection: .fullTake, preview: DemoPreviewEngine(), exporter: exporter)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        editor.mediaResolved = true; editor.mediaUnreadable = false; editor.refresh()
        editor.exportJob.folderOverride = output
        editor.exportJob.checkInputForTests = { job, edit in
            #expect(!edit.words.isEmpty)
            #expect(edit.recordingBoundaries.count >= 2)
            let track = ExportCheckInput.Track(start: 0, end: edit.duration)
            return .init(expected: edit.words, heard: edit.words.map { .init(text: $0.text, start: $0.start, end: $0.end) },
                         cuts: edit.cuts, phrases: edit.phrases, video: track, audio: track,
                         frameSeconds: 1 / Double(job.render.output.fps),
                         loudness: .init(setting: job.loudness, integratedLufs: ExportCheck.targetLufs, truePeakDbtp: -2),
                         frame: job.render.output.size)
        }
        let chat = editor.agentChat
        try #require(chat.disabledReason == nil, "\(chat.disabledReason ?? "")")
        var actions: [String] = []

        let make = try #require(chat.chips.first { $0.id == "best-parts" && $0.enabled }, "\(chat.chips)")
        actions.append("chip"); await chat.send(make.prompt)
        let first = try #require(chat.turns.last, "\(chat.notice ?? "") \(chat.status) \(chat.disabledReason ?? "")")
        #expect(first.steps.map(\.ok) == [true], "\(first.steps.map(\.digest))")
        let clip = try #require(editor.project.edits.clips.first { $0.title == "X clip" })
        let change = try #require(first.changes.first)
        actions.append("play"); chat.play(change, in: shell)

        await connector.append(reply([proposal(["clipId": .string(clip.id), "revises": .string(first.id),
            "parts": parts([16...17, 8...9, 20...23, 32...34, 40...43]), "label": .string("Opening")])]))
        actions.append("correction"); chat.draft = "use 0007's opening instead"; await chat.submitDraft()
        #expect(chat.turns.last?.steps.allSatisfy(\.ok) == true, "\(chat.turns.last?.steps.map(\.digest) ?? [])")
        let third = try #require(editor.activeClip?.parts?[2])
        let shorterEnd = try #require(editor.index(third.endWordId)) - 1
        let duration = editor.words[shorterEnd + 1].end - editor.words[shorterEnd].end
        actions.append("trim")
        #expect(editor.commitTimelineItemEdit(.trim(item: .part(third.id), edge: .end, toSource: editor.words[shorterEnd].end)))
        #expect(editor.activeClip?.parts?[2].endWordId == editor.words[shorterEnd].id)
        #expect(chat.turns.flatMap(\.events).contains {
            $0.undoName == "Trim part" && $0.target == "part 3's end by \(String(format: "%.1f", duration)) s"
        })

        let cameraReplay = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: fixtures.deletingLastPathComponent().appendingPathComponent("camera-look-replay.json")))
        let lookLabel = try #require(cameraReplay[ai: "label"].aiString)
        await connector.append(reply([
            proposal(["clipId": .string(clip.id), "musicTrackId": .string("reference-bed"), "label": .string("Library music")]),
            proposal(["clipId": .string(clip.id), "captionStyle": .string("vox-highlight"), "label": .string("Captions")]),
            proposal(["clipId": .string(clip.id), "look": cameraReplay[ai: "look"], "label": .string(lookLabel)]),
            .object(["tool": .string("offer"), "args": .object(["kind": .string("generateMusic"), "target": .string(clip.id), "brief": .string("Quiet piano")])])
        ]))
        let polish = try #require(chat.chips.first { $0.label == "Add music and captions, then export" && $0.enabled })
        actions.append("chip"); await chat.send(polish.prompt + " " + (try #require(cameraReplay[ai: "words"].aiString)))
        let last = try #require(chat.turns.last)
        #expect(last.steps.map(\.ok) == [true, true, true, true], "\(last.steps.map(\.digest))")
        #expect(last.offers.first?.state == .offered)
        let look = try #require(last.changes.first { $0.label == lookLabel })
        let saved = try ProjectJSON.decode(ProjectJSON.encode(editor.project))
        let replay = try #require(ClipControlsProject.controls(for: clip.id, in: saved))
        #expect(replay.colorGrade?.preset == cameraReplay[ai: "look"][ai: "id"].aiString)
        #expect(replay.colorGrade?.amount == cameraReplay[ai: "look"][ai: "amount"].aiInt)
        #expect(replay.colorAdjustments?.contrast == cameraReplay[ai: "contrast"].aiInt)
        #expect(replay.colorAdjustments?.warmth == cameraReplay[ai: "warmth"].aiInt)
        #expect(replay.colorGrade?.highlights == cameraReplay[ai: "highlights"].aiInt)
        let canvas = TimelineCanvasView(model: editor)
        canvas.renderContent()
        #expect(canvas.content.scope == clip.id)
        let clipRange = try #require(canvas.content.inOut)
        let pendingLook = canvas.content.agentGhosts.first { $0.changeID == look.id }
        #expect(pendingLook?.lane == .effects)
        #expect(pendingLook?.ranges == [TimeRange(start: clipRange.lowerBound, end: clipRange.upperBound)])
        #expect(pendingLook?.undone == false)
        actions.append("undo change"); chat.undo(last.id, change: look.id)
        #expect(chat.turns.last?.changes.first { $0.id == look.id }?.state == .undone)
        canvas.renderContent()
        let undoneLook = canvas.content.agentGhosts.first { $0.changeID == look.id }
        #expect(undoneLook?.lane == .effects)
        #expect(undoneLook?.ranges == [TimeRange(start: clipRange.lowerBound, end: clipRange.upperBound)])
        #expect(undoneLook?.label == "undone")

        #expect(chat.proposalExportReason == nil, "\(chat.proposalExportReason ?? "")")
        actions.append("Keep All and Export"); chat.exportProposal()
        await editor.exportTask?.value
        let jobs = await exporter.jobs
        #expect(actions.count == 7)
        #expect(jobs.map(\.aspect) == [.landscape, .portrait], "\(editor.exportError ?? "")")
        #expect(Set(jobs.map(\.outputURL)).count == 2)
        #expect(jobs.allSatisfy { Set($0.render.recordings.map(\.url)).count == 3 })
        #expect(jobs.allSatisfy { $0.render.music?.entry.title == "Reference bed" })
        let reviews = editor.exportJob.checks[clip.id, default: []]
        #expect(reviews.count == 2)
        #expect(reviews.allSatisfy { $0.report?.passed == true && FileManager.default.fileExists(atPath: $0.url.path) })
        #expect(chat.pendingCount == 0)
        #expect(editor.activeClip?.parts?[2].endWordId == editor.words[shorterEnd].id)
    }

    private func proposal(_ fields: [String: JSONValue]) -> JSONValue {
        .object(["tool": .string("propose_timeline"), "args": .object(fields.merging(["reason": .string("Build the reference cut.")]) { original, _ in original })])
    }

    private func reply(_ calls: [JSONValue]) -> JSONValue {
        .object(["say": .string("Here is the cut."), "calls": .array(calls), "done": .bool(true),
                 "next": .array([.string("Add music and captions, then export")])])
    }

    private func parts(_ ranges: [ClosedRange<Int>]) -> JSONValue {
        .array(ranges.map { .object(["startWord": .number(Double($0.lowerBound)), "endWord": .number(Double($0.upperBound))]) })
    }
}
#endif
