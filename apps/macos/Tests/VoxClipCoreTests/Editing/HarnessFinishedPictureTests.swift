import Foundation
import Synchronization
import Testing
@testable import VoxClipCore

/// read_frames' finished picture (scene plan, package 2): project-clock times mapped onto the clip's rendered clock, the
/// host's drawing called once per call, and plain refusals.
@Suite struct HarnessFinishedPictureTests {
    /// The shared mark-speed vector's clip at its speed: edited 6 s plays at rendered 3 s.
    private struct SpeedVector: Decodable { let project: String; let clipId: String; let speed: Double; let edited: Double; let rendered: Double }

    private static func speedProject() throws -> (Project, SpeedVector) {
        let vector = try JSONDecoder().decode(SpeedVector.self, from: FixtureLoader.data("fixtures/agent-chat/mark-speed.json"))
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/\(vector.project)"))
        project.clipControls = [ProjectClipControls(clipId: vector.clipId, speed: vector.speed)]
        return (project, vector)
    }

    /// Records what the host was asked to draw and answers with one frame per time.
    private final class Host: Sendable {
        let calls = Mutex<[(clip: String, times: [Double])]>([])
        let contextDemo: Set<Int>
        let failure: (any Error & Sendable)?
        init(contextDemo: Set<Int> = [], failure: (any Error & Sendable)? = nil) { self.contextDemo = contextDemo; self.failure = failure }
        var draw: HarnessFinishedDraw {
            { [self] _, clip, times in
                calls.withLock { $0.append((clip, times)) }
                if let failure { throw failure }
                return times.enumerated().map { index, time in
                    .init(renderedSeconds: time, jpeg: Data("frame \(index)".utf8).base64EncodedString(), showsContextDemo: contextDemo.contains(index))
                }
            }
        }
    }

    private static func call(_ arguments: [String: JSONValue], project: Project, host: Host?) async throws -> HarnessResult {
        try await HarnessTools.call(.readFrames, arguments: .object(arguments), project: project, shared: nil, finishedFrames: host?.draw)
    }

    /// The refusal a call gives the model, or nil when it answers.
    private static func refusal(_ arguments: [String: JSONValue], project: Project, host: Host?) async -> String? {
        do { _ = try await call(arguments, project: project, host: host); return nil }
        catch let error as HarnessError { return error.localizedDescription }
        catch { return "unexpected \(error)" }
    }

    @Test func finishedTimesStayOnTheProjectClockAndAreDrawnAtTheClipsRenderedTime() async throws {
        let (project, vector) = try Self.speedProject()
        let timeline = try RenderCallerInputs.timeline(project: project, clipID: vector.clipId)
        let time = timeline.sourceTime(vector.edited)
        let host = Host()
        let result = try await Self.call(["times": .array([.number(time)]), "picture": .string("finished"), "clipId": .string(vector.clipId)],
                                         project: project, host: host)
        let calls = host.calls.withLock { $0 }
        #expect(calls.count == 1)
        #expect(calls.first?.clip == vector.clipId)
        #expect(abs((calls.first?.times.first ?? -1) - vector.rendered) < 1e-6)
        let frame = try #require(result.fields["frames"]?.aiArray.first)
        #expect(frame[ai: "requested"] == .number(time))
        #expect(abs((frame[ai: "actual"].aiDouble ?? -1) - time) < 0.002)
        #expect(abs((frame[ai: "clipSeconds"].aiDouble ?? -1) - vector.rendered) < 1e-6)
        #expect(result.fields["picture"] == .string("finished"))
        #expect(result.images.count == 1)
    }

    @Test func oneCallAsksTheHostOnceForUpToFourFrames() async throws {
        let (project, vector) = try Self.speedProject()
        let timeline = try RenderCallerInputs.timeline(project: project, clipID: vector.clipId)
        let times = [1.0, 2.0, 3.0, 4.0].map { JSONValue.number(timeline.sourceTime($0)) }
        let host = Host()
        let result = try await Self.call(["times": .array(times), "picture": .string("finished"), "clipId": .string(vector.clipId)],
                                         project: project, host: host)
        #expect(host.calls.withLock { $0.count } == 1)
        #expect(host.calls.withLock { $0.first?.times.count } == 4)
        #expect(result.images.count == 4)
        #expect(await Self.refusal(["times": .array(times + [times[0]]), "picture": .string("finished"), "clipId": .string(vector.clipId)],
                                project: project, host: host) == "Give one to four project times inside a recording.")
    }

    @Test func aCutOrOutsideTimeIsRefusedWithTheNearestTimeThatPlays() async throws {
        let (project, vector) = try Self.speedProject()
        let timeline = try RenderCallerInputs.timeline(project: project, clipID: vector.clipId)
        let pieces = TimelinePieces(timeline).pieces
        let last = try #require(pieces.max { $0.source.upperBound < $1.source.upperBound })
        let host = Host()
        // 30 s is in the next clip; the clip's last kept frame is the nearest time that plays.
        let nearest = HarnessFinishedPicture.seconds(last.source.upperBound - 1 / timeline.sampleRate)
        #expect(await Self.refusal(["times": .array([.number(1), .number(30)]), "picture": .string("finished"), "clipId": .string(vector.clipId)],
                                project: project, host: host) == "Time 30 is cut from this clip or outside it; the nearest time that plays is \(nearest).")
        // A cut word inside the clip: the gap between two kept pieces names the closer edge.
        let sorted = pieces.sorted { $0.source.lowerBound < $1.source.lowerBound }
        let gap = try #require(zip(sorted, sorted.dropFirst()).first { $0.source.upperBound < $1.source.lowerBound - 0.2 })
        let inside = gap.1.source.lowerBound - 0.05
        #expect(await Self.refusal(["times": .array([.number(inside)]), "picture": .string("finished"), "clipId": .string(vector.clipId)],
                                project: project, host: host) == "Time \(HarnessFinishedPicture.seconds(inside)) is cut from this clip or outside it; the nearest time that plays is \(HarnessFinishedPicture.seconds(gap.1.source.lowerBound)).")
        #expect(host.calls.withLock { $0.isEmpty })
    }

    @Test func finishedNeedsAClipAndAHostAndSourceTakesNoClip() async throws {
        let (project, vector) = try Self.speedProject()
        let times: JSONValue = .array([.number(1)])
        #expect(await Self.refusal(["times": times, "picture": .string("finished")], project: project, host: Host()) == "Choose a clip id from read_clips.")
        #expect(await Self.refusal(["times": times, "picture": .string("finished"), "clipId": .string("gone")], project: project, host: Host()) == "Choose a clip id from read_clips.")
        #expect(await Self.refusal(["times": times, "picture": .string("finished"), "clipId": .string(vector.clipId)], project: project, host: nil) == "The finished picture isn’t available in this host.")
        #expect(await Self.refusal(["times": times, "picture": .string("export"), "clipId": .string(vector.clipId)], project: project, host: Host()) == "Choose source or finished for picture.")
        #expect(await Self.refusal(["times": times, "clipId": .string(vector.clipId)], project: project, host: Host()) == "Give clipId only with picture finished.")
    }

    /// Everything that worked before answers the same: the source thumbnails, with and without an explicit `source`.
    @Test func sourceFramesAnswerAsBefore() async throws {
        var (project, _) = try Self.speedProject()
        let source = try SharedResources.locate().root.appendingPathComponent("fixtures/media/counter-1080p.mp4")
        project.media.source.absolutePath = source.path
        project.media.source.sizeBytes = Int64(try #require(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize))
        project.media.source.contentKey = try JSONProjectStore.contentKey(for: source)
        let decoded = Mutex<[Double]>([])
        for arguments: [String: JSONValue] in [["times": .array([.number(2.5)])], ["times": .array([.number(2.5)]), "picture": .string("source")]] {
            let result = try await HarnessTools.call(.readFrames, arguments: .object(arguments), project: project, shared: nil,
                decodeFrames: { _, times in
                    decoded.withLock { $0 += times }
                    return times.map { .init(requested: $0, actual: $0, jpeg: "AA==") }
                }, finishedFrames: Host().draw)
            #expect(result.fields == ["frames": .array([.object(["requested": .number(2.5), "actual": .number(2.5)])])])
        }
        #expect(decoded.withLock { $0 } == [2.5, 2.5])
    }

    @Test(arguments: [
        (VoxClipError.mediaMissing("Talk.mp4") as any Error & Sendable, "The project's source video is missing. Relink it in VoxClip."),
        (VoxClipError.recordingMissing("0010"), "0010 is missing. Locate it to use its words."),
        (HarnessFinishedPicture.Failure.captionStyle, "Captions are not available in this build. Your video and edits are still here."),
        (VoxClipError.decodeFailed("Missing source video frame"), "VoxClip couldn’t draw the finished picture."),
    ])
    func whatStoppedTheDrawingIsSaidInTheAppsWords(failure: any Error & Sendable, reason: String) async throws {
        let (project, vector) = try Self.speedProject()
        #expect(await Self.refusal(["times": .array([.number(8)]), "picture": .string("finished"), "clipId": .string(vector.clipId)],
                                project: project, host: Host(failure: failure)) == reason)
    }

    /// The creator's own Context demo picture never goes to the chat: the frame is listed without its picture.
    @Test func aFrameShowingTheCreatorsOwnPictureIsLeftOutAndSaid() async throws {
        let (project, vector) = try Self.speedProject()
        let result = try await Self.call(["times": .array([.number(8), .number(9)]), "picture": .string("finished"),
                                          "clipId": .string(vector.clipId)], project: project, host: Host(contextDemo: [0]))
        #expect(!HarnessFinishedPicture.showsContextDemo)
        #expect(result.images.map(\.requested) == [9])
        #expect(result.fields["frames"]?.aiArray.map { $0[ai: "shown"] } == [.bool(false), .null])
        #expect(result.fields["notShown"] == .string("The creator's own Context demo picture or recording is on screen at 8, and the chat doesn't look at it, so that frame isn't shown."))
    }
}
