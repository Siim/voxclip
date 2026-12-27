import Foundation
import Synchronization
import Testing
import VoxClipCore
@testable import VoxClipMedia
@testable import voxclip_cli

/// `voxclip-cli sound add|remove` (package 6c, decision 7): a sound VoxClip makes, at a word of a clip. `--align start`
/// starts it where the word starts; `--align end` ends it there as the export plays the clip, its cuts and its speed
/// included. A refused command leaves the project file as it was.
@Suite(.serialized, .offlineFixtures) struct CLISoundTests {
    /// The v11 golden project (w1…w15, 0.5 s each; clip-main is w1…w15, clip-two w5…w12) without its scene and sound, in a
    /// fresh folder.
    static func project(_ change: (inout Project) -> Void = { _ in }) async throws -> URL {
        var project = try JSONProjectStore.decode(FixtureLoader.data("fixtures/scenes/v11-project.voxclip"))
        project.clipEffects = []
        project.scenes = []
        change(&project)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cli-sound-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("story.voxclip")
        try await JSONProjectStore().save(project, to: url)
        return url
    }

    static func add(_ url: URL, _ arguments: [String]) async throws -> JSONValue {
        try await CLISound.add(SoundAdd.parse(["--project", url.path] + arguments)).0
    }

    static func remove(_ url: URL, _ arguments: [String]) async throws -> JSONValue {
        try await CLISound.remove(SoundRemove.parse(["--project", url.path] + arguments)).0
    }

    /// Where an export of `clip` plays the source second `source`, in its own seconds.
    static func rendered(_ source: Double, clip: String, in project: Project) throws -> Double {
        let timeline = try RenderCallerInputs.timeline(project: project, clipID: clip)
        return ClipSpeedTiming(clip: clip, in: project, timeline: timeline).rendered(timeline.mapTime(source))
    }

    /// A field of the command's JSON object.
    static func field(_ value: JSONValue, _ key: String) -> JSONValue? {
        if case .object(let fields) = value { return fields[key] }
        return nil
    }

    static func word(_ id: String, in project: Project) throws -> TimedWord {
        try #require(ProjectClock.build(project).words.first { $0.id == id })
    }

    @Test(arguments: ["as it is", "w6 cut", "speed 0.75", "speed 1.5"]) func aRiserEndsWhereItsWordStarts(_ change: String) async throws {
        let url = try await Self.project { project in
            if change == "w6 cut" { project.edits.cutWordIds = ["w6"] }
            if change.hasPrefix("speed") { project.clipControls = [ProjectClipControls(clipId: "clip-main", speed: Double(change.dropFirst(6))!)] }
        }
        let value = try await Self.add(url, ["--clip", "clip-main", "--kind", "riser", "--word", "w9", "--align", "end", "--length", "1.5", "--gain", "-4"])
        let project = try await JSONProjectStore().load(from: url)
        #expect(project.schemaVersion == 11)
        let effect = try #require(project.clipEffects.first)
        #expect(project.clipEffects.count == 1 && Self.field(value, "effectId") == .string(effect.id) && effect.id == "fx-sound-1")
        #expect(effect.kind == .sound && effect.clipId == "clip-main" && effect.gainDb == -4)
        #expect(effect.sound == .generated(.riser, settings: .init(lengthSeconds: 1.5, peakDb: -18), title: "Riser"))
        #expect(abs(effect.end - effect.start - 1.5) < 1e-9)
        // Where the export starts it, plus its length, is where the word starts: to the sample.
        let start = try Self.rendered(effect.start, clip: "clip-main", in: project)
        let word = try Self.rendered(Self.word("w9", in: project).start, clip: "clip-main", in: project)
        #expect(abs(start + 1.5 - word) < 0.5 / 48_000, "\(change): starts at \(start) s, the word at \(word) s")
    }

    @Test func aTickStartsWithItsWordInTheShortestItem() async throws {
        let url = try await Self.project()
        _ = try await Self.add(url, ["--clip", "2", "--kind", "tick", "--word", "w7", "--align", "start", "--length", "0.01"])
        let project = try await JSONProjectStore().load(from: url)
        let effect = try #require(project.clipEffects.first)
        #expect(try effect.clipId == "clip-two" && effect.start == Self.word("w7", in: project).start)
        #expect(abs(effect.end - effect.start - ClipEffect.shortestSoundItemSeconds) < 1e-9 && effect.gainDb == 0)
        #expect(effect.sound == .generated(.tick, settings: .init(lengthSeconds: 0.01, peakDb: -24), title: "Tick"))
        // Its default length when none is given; a second one takes the next id.
        _ = try await Self.add(url, ["--clip", "clip-two", "--kind", "chime", "--word", "w8", "--align", "start"])
        let second = try #require(try await JSONProjectStore().load(from: url).clipEffects.last)
        #expect(second.id == "fx-sound-2" && second.sound?.durationSeconds == 2.2 && abs(second.end - second.start - 2.2) < 1e-9)
    }

    @Test(arguments: [
        (["--clip", "clip-main", "--kind", "riser", "--word", "w6", "--align", "end"], "w6 is cut"),
        (["--clip", "clip-two", "--kind", "pop", "--word", "w2", "--align", "start"], "w2 is not in clip clip-two"),
        (["--clip", "clip-main", "--kind", "riser", "--word", "w2", "--align", "end", "--length", "2"], "starts before the clip"),
        (["--clip", "clip-main", "--kind", "riser", "--word", "w12", "--align", "end", "--length", "12"], "riser longer than 10 s"),
        (["--clip", "clip-main", "--kind", "riser", "--word", "w12", "--align", "end", "--length", "0.2"], "riser shorter than its recipe"),
        (["--clip", "clip-main", "--kind", "pop", "--word", "w99", "--align", "start"], "no such word"),
        (["--clip", "clip-9", "--kind", "pop", "--word", "w2", "--align", "start"], "no such clip"),
    ]) func aRefusedAddChangesNothing(_ arguments: [String], _ reason: String) async throws {
        let url = try await Self.project { $0.edits.cutWordIds = ["w6"] }
        let before = try Data(contentsOf: url)
        await #expect(throws: (any Error).self, "\(reason)") { _ = try await Self.add(url, arguments) }
        #expect(try Data(contentsOf: url) == before, "\(reason)")
    }

    @Test func theOptionsAreChecked() throws {
        let base = ["--project", "/tmp/p.voxclip", "--clip", "1", "--word", "w2"]
        #expect(throws: (any Error).self) { try SoundAdd.parse(base + ["--kind", "ding", "--align", "start"]) }
        #expect(throws: (any Error).self) { try SoundAdd.parse(base + ["--kind", "pop", "--align", "middle"]) }
        #expect(throws: (any Error).self) { try SoundAdd.parse(base + ["--kind", "pop", "--align", "start", "--gain", "7"]) }
        #expect(throws: (any Error).self) { try SoundAdd.parse(base + ["--kind", "pop", "--align", "start", "--length", "nan"]) }
        #expect(throws: (any Error).self) { try SoundAdd.parse(base + ["--kind", "pop"]) }
        let options = try SoundAdd.parse(base + ["--kind", "hit", "--align", "end", "--length", "0.5", "--gain", "-30", "--json"])
        #expect(options.kind == "hit" && options.align == "end" && options.length == 0.5 && options.gain == -30 && options.json)
    }

    @Test func removeTakesTheSoundAwayAndTheProjectBack() async throws {
        let url = try await Self.project()
        let before = try await JSONProjectStore().load(from: url)
        _ = try await Self.add(url, ["--clip", "clip-main", "--kind", "whoosh", "--word", "w4", "--align", "start"])
        // Another clip's sound and an id that isn't there are refused and change nothing.
        let added = try Data(contentsOf: url)
        await #expect(throws: (any Error).self) { _ = try await Self.remove(url, ["--clip", "clip-two", "--id", "fx-sound-1"]) }
        await #expect(throws: (any Error).self) { _ = try await Self.remove(url, ["--clip", "clip-main", "--id", "fx-sound-7"]) }
        #expect(try Data(contentsOf: url) == added)
        let value = try await Self.remove(url, ["--clip", "1", "--id", "fx-sound-1"])
        #expect(Self.field(value, "effectId") == .string("fx-sound-1"))
        let after = try await JSONProjectStore().load(from: url)
        #expect(after.clipEffects.isEmpty && after.schemaVersion == before.schemaVersion && after.schemaVersion < 11)
    }
}

#if DEBUG
/// Two commands on one project file (review of 6c, finding 1): each saves only while the file still holds what it read.
extension CLISoundTests {
    /// Lets one caller through, once.
    final class Once: Sendable {
        private let taken = Mutex(false)
        func take() -> Bool { taken.withLock { was in defer { was = true }; return !was } }
    }

    static func outcome(_ body: () async throws -> JSONValue) async -> Result<JSONValue, any Error> {
        do { return .success(try await body()) } catch { return .failure(error) }
    }

    /// The reviewer's two adds at once, a riser at w5 and a tick at w6: the riser has read the file, the tick reads the
    /// same bytes and saves first, so the riser is refused in the known words and the file holds the tick. Two saves in the
    /// very same few milliseconds are not told apart (no lock; the lead left that).
    @Test func twoAddsAtOnceNeverLoseASound() async throws {
        let url = try await Self.project()
        let first = Once()
        CLIProjectFile.afterLoading.withLock { $0 = {
            guard first.take() else { return }
            _ = try? await Self.add(url, ["--clip", "clip-main", "--kind", "tick", "--word", "w6", "--align", "start"])
        } }
        defer { CLIProjectFile.afterLoading.withLock { $0 = nil } }
        let riser = await Self.outcome { try await Self.add(url, ["--clip", "clip-main", "--kind", "riser", "--word", "w5", "--align", "end", "--length", "1"]) }
        guard case .failure(let error) = riser else { Issue.record("both adds were saved over one another"); return }
        #expect("\(error)" == CLIProjectFile.changedMeanwhile)
        let kinds = try await JSONProjectStore().load(from: url).clipEffects.compactMap { $0.sound?.kind }
        #expect(kinds == [.tick], "the file holds \(kinds)")
    }

    /// A file removed after the command read it is refused and not written again.
    @Test func aFileRemovedMeanwhileIsRefused() async throws {
        let url = try await Self.project()
        _ = try await Self.add(url, ["--clip", "clip-main", "--kind", "pop", "--word", "w4", "--align", "start"])
        CLIProjectFile.afterLoading.withLock { $0 = { try? FileManager.default.removeItem(at: url) } }
        defer { CLIProjectFile.afterLoading.withLock { $0 = nil } }
        let result = await Self.outcome { try await Self.remove(url, ["--clip", "clip-main", "--id", "fx-sound-1"]) }
        guard case .failure(let error) = result else { Issue.record("removed a sound from a file that was gone"); return }
        #expect("\(error)" == CLIProjectFile.changedMeanwhile)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
#endif

// MARK: Placement at fixed frames (review of 6c)

extension CLISoundTests {
    /// The effects track a render of `clip` stages from `project`, as interleaved samples.
    static func staged(_ project: Project, clip: String, scratch: URL) async throws -> [Float] {
        let plan = try RenderCallerInputs.editPlan(project: project, clipID: clip)
        var request = RenderRequest(sourceURL: URL(fileURLWithPath: project.media.source.absolutePath), plan: plan,
                                    output: OutputSpec(size: PixelSize(width: 64, height: 64), fps: 30, videoBitrate: 1))
        request.effects = ClipEffectsRenderInput.resolve(project: project, clipID: clip, dataRoot: scratch, shared: nil)
        let lease = try #require(try await EffectAudio.stage(request, durationSeconds: request.renderedDuration, scratchRoot: scratch))
        return try MusicBedTests.readBed(lease.url)
    }

    /// `effect`'s recipe at output frame `frame` and nothing else before it: sample exact.
    static func expectAt(_ frame: Int, _ effect: ClipEffect, in track: [Float], _ label: String) {
        let recipe = GeneratedSoundTests.recipe(effect)
        guard track.count >= 2 * frame + recipe.count else { Issue.record("\(label): the track ends at \(track.count / 2)"); return }
        #expect(track[0..<(2 * frame)].allSatisfy { $0 == 0 }, "\(label): sound before frame \(frame)")
        let placed = Array(track[(2 * frame)..<(2 * frame + recipe.count)])
        #expect(GeneratedSoundTests.largestDifference(placed, recipe) < 1e-6, "\(label): not the recipe at frame \(frame)")
    }

    /// Reversed parts with a 0.5× section, frames worked out by hand rather than by the production clock. The story plays
    /// w9…w15 (source 4.0 to 7.75: w15 has no next word, so its 0.25 s tail stays) and then w1…w4 (0.0 to 2.0); w9 and
    /// w10 (4.0 to 5.0) play at 0.5×, so the first part renders 2 + 2.75 = 4.75 s and w2 starts at 4.75 + 0.5 = 5.25 s.
    /// A 1.25 s riser that ends there starts at rendered 4.0 s, frame 192,000, from source 7.0 (edited 1 + 2 = 3.0 into
    /// the first part), across the join.
    @Test func aRiserAcrossReversedPartsAndASlowSectionEndsAtItsWord() async throws {
        let url = try await Self.project { project in
            let parts = [ClipPart(id: "late", startWordId: "w9", endWordId: "w15"), ClipPart(id: "early", startWordId: "w1", endWordId: "w4")]
            var story = ClipRange(id: "clip-story", startWordId: "w1", endWordId: "w15")
            story.kind = .story; story.parts = parts
            project.edits.clips = [story]
            project.edits.activeClipId = "clip-story"
            project.clipEffects = [ClipEffect(id: "fx-speed-1", clipId: "clip-story", kind: .speedForPart, start: 4.0, end: 5.0, rate: 0.5)]
        }
        _ = try await Self.add(url, ["--clip", "clip-story", "--kind", "riser", "--word", "w2", "--align", "end", "--length", "1.25"])
        let project = try await JSONProjectStore().load(from: url)
        let riser = try #require(project.clipEffects.first { $0.kind == .sound })
        #expect(abs(riser.start - 7.0) < 0.5 / 48_000, "source start \(riser.start)")
        let track = try await Self.staged(project, clip: "clip-story", scratch: url.deletingLastPathComponent())
        Self.expectAt(192_000, riser, in: track, "riser")
        #expect(192_000 + 60_000 == 252_000 && Double(252_000) / 48_000 == 5.25)
    }

    /// The second recording's first word starts 5/44,100 s into its recording, and the clip's first part starts there
    /// (no lead-in into the guard gap): a tick at its start sits at output frame round(5/44,100 × 48,000) = 5.
    @Test func aTickAtTheSecondRecordingsFirstWordIsAtFrame5() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cli-sound-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("two.voxclip")
        try FixtureLoader.data("fixtures/recordings/two-recordings.voxclip").write(to: url)
        _ = try await Self.add(url, ["--clip", "clip-main", "--kind", "tick", "--word", "r2.w1", "--align", "start", "--length", "0.01"])
        let project = try await JSONProjectStore().load(from: url)
        let tick = try #require(project.clipEffects.first { $0.kind == .sound })
        let track = try await Self.staged(project, clip: "clip-main", scratch: folder)
        Self.expectAt(5, tick, in: track, "tick")
    }
}
