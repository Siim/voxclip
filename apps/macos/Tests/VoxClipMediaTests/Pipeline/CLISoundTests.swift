import Foundation
import Testing
import VoxClipCore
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
