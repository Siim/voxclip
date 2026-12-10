import Foundation
import Testing
import VoxClipCore
import VoxClipMedia

@Suite struct HarnessProjectCLITests {
    @Test func newUsesCachedTranscriptAndProbedMedia() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, transcript) = try seedTranscript(in: directory)
        let output = directory.appendingPathComponent("new.voxclip")
        let result = try runCLI(["new", "--open", source.path, "--out", output.path], directory: directory)
        try #require(result.status == 0)
        #expect(try result.json["output"] as? String == output.path)
        let project = try await JSONProjectStore().load(from: output)
        let probe = try await AVMediaProbe().probe(source)
        #expect(project.transcript == transcript)
        #expect(project.media.source.absolutePath == source.path)
        #expect(project.media.source.contentKey == (try JSONProjectStore.contentKey(for: source)))
        #expect(project.media.source.sizeBytes == (try Data(contentsOf: source).count))
        #expect(project.media.source.durationSeconds == probe.durationSeconds)
        #expect(project.media.source.video != nil && project.media.source.video == probe.video)
        #expect(project.media.source.audio != nil && project.media.source.audio == probe.audio)
    }

    @Test func newRefusesOverwriteUnlessForced() throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, _) = try seedTranscript(in: directory)
        let output = directory.appendingPathComponent("existing.voxclip")
        let original = Data("leave me alone".utf8)
        try original.write(to: output)
        let args = ["new", "--open", source.path, "--out", output.path]
        let result = try runCLI(args, directory: directory)
        #expect(result.status == 3)
        #expect(result.stderr.contains("--force"))
        #expect(try Data(contentsOf: output) == original)
        let forced = try runCLI(args + ["--force"], directory: directory)
        try #require(forced.status == 0)
        #expect(try JSONProjectStore.decode(Data(contentsOf: output)).transcript != nil)
    }

    @Test func newWithoutCacheNamesTheTranscribeCommand() throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/media/fillers-chirp.mp4")
        let output = directory.appendingPathComponent("missing.voxclip")
        let result = try runCLI(["new", "--open", source.path, "--out", output.path], directory: directory)
        #expect(result.status == 3)
        #expect(result.stderr.contains("No transcript for this video yet"))
        #expect(result.stderr.contains("voxclip-cli transcribe --open"))
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test(arguments: [false, true]) func applyMatchesKeepAndReportsPricedWork(_ priced: Bool) async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (project, output, _) = try stageProject(in: directory)
        let music = priced ? #", "generateMusic": "A quiet instrumental bed""# : ""
        let bytes = Data(#"{"clipId":"clip-2f1c","reason":"Make the point.","title":"A clearer point"\#(music)}"#.utf8)
        let proposed = try runCLI(["propose-timeline", "--project", output.path], directory: directory, input: bytes)
        try #require(proposed.status == 0)
        let proposal = try #require(try HarnessInbox.read(for: output))
        let shared = SharedResources(root: try FixtureLoader.sharedRoot())
        var kept = try proposal.review(project, shared: shared).project
        let result = try runCLI(["apply-timeline", "--project", output.path], directory: directory, input: bytes)
        try #require(result.status == 0)
        let actual = try await JSONProjectStore().load(from: output)
        kept.modifiedAt = actual.modifiedAt
        kept.savedBy = actual.savedBy
        kept.media.source.relativePath = actual.media.source.relativePath
        #expect(actual == (try JSONProjectStore.decode(JSONProjectStore.encodeForSave(kept))))
        #expect(try HarnessInbox.read(for: output) == proposal)
        let applied = try #require(result.json["applied"] as? [[String: Any]])
        #expect(applied.first?["clipId"] as? String == "clip-2f1c")
        let refusals = try #require(result.json["refusals"] as? [[String: Any]])
        #expect(refusals.count == (priced ? 1 : 0))
        if priced {
            #expect(refusals.first?["kind"] as? String == "generateMusic")
            #expect(refusals.first?["reason"] as? String != nil)
            #expect(actual.music == project.music)
        }
    }

    @Test func applySavesTheRecordingGainUsedByKeep() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let media = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/media")
        let primary = media.appendingPathComponent("recording-0007.mp4")
        let companion = media.appendingPathComponent("recording-0010.mp4")
        let output = directory.appendingPathComponent("primary.voxclip")
        let companionProject = directory.appendingPathComponent("companion.voxclip")
        let cache = directory.appendingPathComponent("data/Cache")
        var transcript = try ProjectJSON.decoder().decode(Transcript.self, from: FixtureLoader.data("fixtures/media/fillers-chirp.transcript.json"))
        transcript.durationSeconds = 6
        transcript.engine.id = .whispercpp
        transcript.words = [TimedWord(id: "w1", text: "Opening", start: 0.3, end: 1.7),
                            TimedWord(id: "w2", text: "Payoff", start: 2.3, end: 3.7)]
        let store = JSONProjectStore()
        for (source, destination) in [(primary, output), (companion, companionProject)] {
            RecordingTranscriptCache.write(transcript, key: try JSONProjectStore.contentKey(for: source), cache: cache)
            let created = try runCLI(["new", "--open", source.path, "--out", destination.path], directory: directory)
            try #require(created.status == 0)
        }
        var project = try await ContextDemoProject.upgradeToV4(store.load(from: output))
        let reference = try await store.load(from: companionProject).media.source
        project.media.additionalSources = [reference]
        try await store.save(project, to: output)
        let expected = try #require(try await RecordingLoudness.match(primary: primary, project: project, recording: companion, transcript: transcript))
        try #require(expected > 1)

        let input = Data(#"{"newClip":{"kind":"story","title":"Opening and payoff"},"reason":"Use both recordings.","edits":[{"op":"useRecording","key":"\#(reference.contentKey)"}],"parts":[{"startWord":0,"endWord":1},{"startWord":2,"endWord":3}]}"#.utf8)
        let result = try runCLI(["apply-timeline", "--project", output.path], directory: directory, input: input)
        try #require(result.status == 0)
        let saved = try await store.load(from: output)
        let recording = try #require(saved.media.spokenSources?.first { $0.sourceKey == reference.contentKey })
        #expect(recording.gainDb == expected)
    }

    @Test(arguments: [false, true]) func applyWithoutChangesLeavesOriginalBytes(_ priced: Bool) throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (_, output, original) = try stageProject(in: directory)
        let body = priced ? #""generateMusic":"A quiet instrumental bed""# : #""captionStyle":"does-not-exist""#
        let bytes = Data(#"{"clipId":"clip-2f1c","reason":"Make the point.",\#(body)}"#.utf8)
        let result = try runCLI(["apply-timeline", "--project", output.path], directory: directory, input: bytes)
        #expect(result.status == 3)
        #expect(try Data(contentsOf: output) == original)
        #expect(try HarnessInbox.read(for: output) == nil)
        #expect(try (result.json["applied"] as? [[String: Any]])?.isEmpty == true)
        let refusals = try #require(result.json["refusals"] as? [[String: Any]])
        if priced {
            #expect(refusals.first?["kind"] as? String == "generateMusic")
        } else {
            #expect(refusals.first?["reason"] as? String == "Choose a bundled caption style or off.")
        }
    }

    private func seedTranscript(in directory: URL) throws -> (URL, Transcript) {
        let source = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/media/fillers-chirp.mp4")
        let transcript = try ProjectJSON.decoder().decode(Transcript.self, from: FixtureLoader.data("fixtures/media/fillers-chirp.transcript.json"))
        let cache = directory.appendingPathComponent("data/Cache")
        RecordingTranscriptCache.write(transcript, key: try JSONProjectStore.contentKey(for: source), cache: cache)
        return (source, transcript)
    }

    private func stageProject(in directory: URL) throws -> (Project, URL, Data) {
        let bytes = try FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip")
        let url = directory.appendingPathComponent("fixture.voxclip")
        try bytes.write(to: url)
        return (try JSONProjectStore.decode(bytes), url, bytes)
    }
}
