import Foundation
import Synchronization
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// Which moment a finished look shows (scene plan, package 2, review cause 3): the times are output frames, each the nearest
/// frame inside the kept stretch the asked time is in, and a time a refusal names plays when it is asked for again.
@Suite(.offlineFixtures) struct HarnessFinishedMomentTests {
    /// The speed vector's project, at its speed: a clip with cuts and a rendered clock that isn't the edited one.
    private static func speedProject() throws -> (Project, String) {
        struct Vector: Decodable { let clipId: String; let project: String; let speed: Double }
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/agent-chat/mark-speed.json")
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/\(vector.project)"))
        project.clipControls = [ProjectClipControls(clipId: vector.clipId, speed: vector.speed)]
        return (project, vector.clipId)
    }

    /// The times a host was asked to draw.
    private final class Host: Sendable {
        let times = Mutex<[HarnessFinishedTime]>([])
        var draw: HarnessFinishedDraw {
            { [self] _, _, asked in
                times.withLock { $0 += asked }
                return asked.map { .init(renderedSeconds: $0.seconds, jpeg: "AA==") }
            }
        }
    }

    private static func look(_ time: Double, clip: String, project: Project, host: Host) async -> String? {
        do {
            _ = try await HarnessTools.call(.readFrames, arguments: .object([
                "times": .array([.number(time)]), "picture": .string("finished"), "clipId": .string(clip)]),
                project: project, shared: nil, finishedFrames: host.draw)
            return nil
        } catch { return (error as? LocalizedError)?.errorDescription ?? "\(error)" }
    }

    /// The time a refusal names as the nearest that plays.
    private static func named(_ refusal: String?) -> Double? {
        guard let refusal, let range = refusal.range(of: "the nearest time that plays is ") else { return nil }
        return Double(refusal[range.upperBound...].dropLast())
    }

    /// Every cut time, before, between and after the kept stretches: the nearest time the refusal names plays when it is
    /// asked for, and lies at the edge of the stretch it named.
    @Test func everyNearestTimeARefusalNamesPlaysWhenAskedAgain() async throws {
        let (project, clip) = try Self.speedProject()
        let timeline = try RenderCallerInputs.timeline(project: project, clipID: clip)
        let pieces = TimelinePieces(timeline).pieces.filter { !$0.source.isEmpty }.sorted { $0.source.lowerBound < $1.source.lowerBound }
        try #require(pieces.count > 1)
        var cut = [try #require(pieces.first).source.lowerBound - 0.3, try #require(pieces.last).source.upperBound + 0.3]
        for (left, right) in zip(pieces, pieces.dropFirst()) where right.source.lowerBound - left.source.upperBound > 0.02 {
            cut += [left.source.upperBound + 0.004, right.source.lowerBound - 0.004]
        }
        for time in cut where time >= 0 {
            let host = Host()
            let refusal = await Self.look(time, clip: clip, project: project, host: host)
            let nearest = try #require(Self.named(refusal), "\(time): \(refusal ?? "answered")")
            let edges = pieces.flatMap { [$0.source.lowerBound, $0.source.upperBound] }
            #expect(edges.contains { abs($0 - nearest) < 0.000_01 + 1 / timeline.sampleRate }, "\(time) → \(nearest)")
            let again = await Self.look(nearest, clip: clip, project: project, host: host)
            #expect(again == nil, "\(time) → \(nearest): \(again ?? "")")
            #expect(host.times.withLock { $0.count } == 1)
        }
    }

    /// The host is given the rendered span of the kept stretch, so it can draw that stretch's own frame.
    @Test func eachTimeGoesToTheHostWithItsStretch() async throws {
        let (project, clip) = try Self.speedProject()
        let timeline = try RenderCallerInputs.timeline(project: project, clipID: clip)
        let piece = try #require(TimelinePieces(timeline).pieces.filter { !$0.source.isEmpty }.dropFirst().first)
        let host = Host()
        #expect(await Self.look(piece.source.lowerBound, clip: clip, project: project, host: host) == nil)
        let asked = try #require(host.times.withLock { $0.first })
        #expect(asked.piece.contains(asked.seconds))
        #expect(abs(asked.seconds - asked.piece.lowerBound) < 1e-9)
        #expect(asked.piece.upperBound > asked.piece.lowerBound)
    }

    /// The nearest output frame that starts inside the stretch: at 30 fps a stretch starting at 1.010 s begins on the frame at
    /// 1.0333 s, never on 1.000 s from the stretch before; a stretch shorter than a frame holds none.
    @Test func theFrameIsTheNearestOneInsideItsStretch() {
        func frame(_ seconds: Double, _ piece: Range<Double>, fps: Double = 30) -> Double? {
            HarnessFinishedTime(seconds: seconds, piece: piece).frame(fps: fps)
        }
        #expect(frame(1.010, 1.010..<2) == 31.0 / 30)
        #expect(frame(1.5, 1.010..<2) == 45.0 / 30)
        #expect(frame(1.999, 1.010..<2) == 59.0 / 30)
        #expect(frame(1.0, 1.0..<2) == 1.0)
        #expect(frame(1.011, 1.010..<1.02) == nil)
        #expect(frame(0.5, 0..<1, fps: 24) == 0.5)
        #expect(frame(2.5, 0..<Double.infinity, fps: 25) == 2.52)
    }

    /// The frame at or after the asked time, inside its stretch (review 2 of the finished picture, finding I): at 30 fps a
    /// title or a cutaway that starts at 1.010 s over an uncut speaker shows on the frame at 1.0333 s, never on 1.000 s
    /// before it, without a list of where pictures change; when the stretch has no frame after the time, its last one.
    /// The paused picture and the cover show the frame that contains a time instead: a moment the chat asks for is usually
    /// where something starts, and that frame is the last one without it.
    @Test func theFrameIsTheFirstAtOrAfterTheTime() {
        func frame(_ seconds: Double, _ piece: Range<Double>, fps: Double = 30) -> Double? {
            HarnessFinishedTime(seconds: seconds, piece: piece).frame(fps: fps)
        }
        #expect(frame(1.010, 0..<2) == 31.0 / 30)
        #expect(frame(1.04, 0..<2) == 32.0 / 30)
        #expect(frame(1.0, 0..<2) == 1.0)
        #expect(frame(1.99, 0..<2) == 59.0 / 30)
        #expect(frame(0.98, 0..<1.010) == 30.0 / 30)
    }

    /// A look at a beat's own start shows the beat (second review, J): a beat from 1.010 s at 30 fps is drawn from frame 31,
    /// the first at or after its start (`SceneTiming.frames`), and frame 31 is the one a look at 1.010 s shows, so the
    /// two rules can't drift apart.
    @Test func aLookAtABeatsStartIsInsideItsGroup() throws {
        let group = try #require(SceneTiming.frames([SceneBeatTime(id: "b", start: 1.010, end: 1.5)], fps: 30, frameCount: 90).first)
        let shown = try #require(HarnessFinishedTime(seconds: 1.010, piece: 0..<3).frame(fps: 30, count: 90))
        #expect(group.lowerBound == Int((shown * 30).rounded()), "frame \(shown * 30), group \(group)")
    }

    /// A time a refusal names never lies in a stretch without a frame: at 30 fps with 0–1.010, 2–2.010 and 3–4 s kept,
    /// 1.99 is cut, and the stretch at 2 s plays for a third of a frame, so the named time is in a stretch that has one.
    @Test func aSuggestedTimeIsInAStretchWithAFrame() throws {
        func samples(_ seconds: Double) -> Int64 { Int64((seconds * 48_000).rounded()) }
        let kept = [(0.0, 1.010), (2.0, 2.010), (3.0, 4.0)].map { MediaInterval(startSample: samples($0.0), endSample: samples($0.1)) }
        let timeline = RenderTimeline.legacy(EditPlan(sampleRate: 48_000, totalSamples: samples(5), kept: kept))
        let spans = HarnessFinishedPicture.spans(timeline, timing: ClipSpeedTiming(speed: 1, timeline: timeline, effects: []))
        try #require(spans.count == 3)
        let named = try #require(HarnessFinishedPicture.nearest(1.99, in: spans, timeline: timeline, fps: 30))
        let value = try #require(Double(named))
        let span = try #require(HarnessFinishedPicture.span(of: value, in: spans, timeline: timeline))
        #expect(HarnessFinishedTime(seconds: span.rendered.lowerBound, piece: span.rendered).frame(fps: 30) != nil, "\(named)")
        #expect(named == "1.00998")
    }

    /// A Voice Lab rewrite whose picture was cut to fit its new length: the cut stretch plays no picture of its own, so a
    /// time in it is cut like any other, and the nearest time named is outside it.
    @Test func aPictureCutInsideRevoicedFootageSplitsTheStretch() throws {
        let piece = VoiceLabOutputPiece(kind: .synth, sourceStartSample: 0, sourceEndSample: 240_000,
            outputStartSample: 0, outputEndSample: 144_000, segmentId: "cut", assetId: nil, audio: nil)
        var plan = VoiceLabOutputPlan(sampleRate: 48_000, totalSourceSamples: 240_000, pieces: [piece], captions: [], scope: .full)
        plan.videoCuts = ["cut": [.init(startSample: 48_000, endSample: 144_000)]]
        let timeline = RenderTimeline.voiceLab(plan)
        let spans = HarnessFinishedPicture.spans(timeline, timing: ClipSpeedTiming(speed: 1, timeline: timeline, effects: []))
        #expect(spans.map(\.source) == [0..<1, 3..<5])
        #expect(HarnessFinishedPicture.span(of: 2, in: spans, timeline: timeline) == nil)
        #expect(HarnessFinishedPicture.span(of: 0.5, in: spans, timeline: timeline)?.source == 0..<1)
        #expect(HarnessFinishedPicture.span(of: 3.5, in: spans, timeline: timeline)?.source == 3..<5)
        let nearest = try #require(HarnessFinishedPicture.nearest(2.2, in: spans, timeline: timeline, fps: 30))
        #expect(nearest == "3")
        #expect(HarnessFinishedPicture.span(of: try #require(Double(nearest)), in: spans, timeline: timeline)?.source == 3..<5)
        // The stretch before the cut ends one sample short of 1 s: it is written with the decimals that keep it inside.
        let before = try #require(HarnessFinishedPicture.nearest(1.3, in: spans, timeline: timeline, fps: 30))
        #expect(before == "0.99998")
        #expect(HarnessFinishedPicture.span(of: try #require(Double(before)), in: spans, timeline: timeline)?.source == 0..<1)
    }

    /// A stretch the host finds no frame in is refused before anything is drawn, naming a time in another stretch that plays.
    @Test func aStretchWithoutAFrameIsRefusedWithATimeThatPlays() async throws {
        let (project, clip) = try Self.speedProject()
        let timeline = try RenderCallerInputs.timeline(project: project, clipID: clip)
        let piece = try #require(TimelinePieces(timeline).pieces.filter { !$0.source.isEmpty }.dropFirst().first)
        let time = (piece.source.lowerBound + piece.source.upperBound) / 2
        let refused: HarnessFinishedDraw = { _, _, _ in throw HarnessFinishedPicture.Failure.noFrame(0) }
        let refusal: String?
        do {
            _ = try await HarnessTools.call(.readFrames, arguments: .object([
                "times": .array([.number(time)]), "picture": .string("finished"), "clipId": .string(clip)]),
                project: project, shared: nil, finishedFrames: refused)
            refusal = nil
        } catch { refusal = (error as? LocalizedError)?.errorDescription }
        let text = try #require(refusal)
        #expect(text.hasPrefix("Time \(HarnessFinishedPicture.seconds(time)) plays for less than one frame of the finished clip; the nearest time that plays is "), "\(text)")
        let nearest = try #require(Self.named(text))
        #expect(!piece.source.contains(nearest))
        #expect(await Self.look(nearest, clip: clip, project: project, host: Host()) == nil)
    }
}
