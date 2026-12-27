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
        let greyCards: Set<Int>
        init(contextDemo: Set<Int> = [], failure: (any Error & Sendable)? = nil, greyCards: Set<Int> = []) {
            self.contextDemo = contextDemo; self.failure = failure; self.greyCards = greyCards
        }
        /// The projects it was given to draw.
        let projects = Mutex<[Project]>([])
        var draw: HarnessFinishedDraw {
            { [self] project, clip, times in
                calls.withLock { $0.append((clip, times.map(\.seconds))) }
                projects.withLock { $0.append(project) }
                if let failure { throw failure }
                return times.enumerated().map { index, time in
                    .init(renderedSeconds: time.seconds, jpeg: Data("frame \(index)".utf8).base64EncodedString(), showsPrivatePicture: contextDemo.contains(index),
                          greyCards: greyCards.contains(index))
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
        // 30 s is in the next clip; the clip's last kept moment is the nearest time that plays, and it plays when asked for.
        func named(_ refusal: String?, prefix: String) throws -> Double {
            let text = try #require(refusal)
            try #require(text.hasPrefix(prefix) && text.hasSuffix("."), "\(text)")
            return try #require(Double(text.dropFirst(prefix.count).dropLast()), "\(text)")
        }
        let end = try named(await Self.refusal(["times": .array([.number(1), .number(30)]), "picture": .string("finished"), "clipId": .string(vector.clipId)],
                                               project: project, host: host),
                            prefix: "Time 30 is cut from this clip or outside it; the nearest time that plays is ")
        #expect(end < last.source.upperBound && last.source.upperBound - end <= 1 / timeline.sampleRate + 0.000_001)
        #expect(await Self.refusal(["times": .array([.number(end)]), "picture": .string("finished"), "clipId": .string(vector.clipId)],
                                project: project, host: Host()) == nil)
        // A cut word inside the clip: the gap between two kept pieces names the closer edge.
        let sorted = pieces.sorted { $0.source.lowerBound < $1.source.lowerBound }
        let gap = try #require(zip(sorted, sorted.dropFirst()).first { $0.source.upperBound < $1.source.lowerBound - 0.2 })
        let inside = gap.1.source.lowerBound - 0.05
        let start = try named(await Self.refusal(["times": .array([.number(inside)]), "picture": .string("finished"), "clipId": .string(vector.clipId)],
                                                 project: project, host: host),
                              prefix: "Time \(HarnessFinishedPicture.seconds(inside)) is cut from this clip or outside it; the nearest time that plays is ")
        #expect(start >= gap.1.source.lowerBound && start - gap.1.source.lowerBound < 0.000_01)
        #expect(host.calls.withLock { $0.isEmpty })
    }

    @Test func finishedNeedsAClipAndAHostAndSourceTakesNoClip() async throws {
        let (project, vector) = try Self.speedProject()
        let times: JSONValue = .array([.number(1)])
        #expect(await Self.refusal(["times": times, "picture": .string("finished")], project: project, host: Host()) == "Choose a clip id from read_clips.")
        #expect(await Self.refusal(["times": times, "picture": .string("finished"), "clipId": .string("gone")], project: project, host: Host()) == "Choose a clip id from read_clips.")
        #expect(await Self.refusal(["times": times, "picture": .string("finished"), "clipId": .string(vector.clipId)], project: project, host: nil) == "The finished picture isn’t available in this host.")
        #expect(await Self.refusal(["times": times, "picture": .string("export"), "clipId": .string(vector.clipId)], project: project, host: Host()) == "Choose source or finished for picture.")
        #expect(await Self.refusal(["times": times, "clipId": .string(vector.clipId)], project: project, host: Host()) == "Give clipId and proposal only with picture finished.")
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
        // Never the recording's label, which can be its file's name (review cause 1).
        (VoxClipError.recordingMissing("0010"), "A recording of the clip is missing. Relink it in VoxClip."),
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
        #expect(!HarnessFinishedPicture.showsPrivatePictures)
        #expect(result.images.map(\.requested) == [9])
        #expect(result.fields["frames"]?.aiArray.map { $0[ai: "shown"] } == [.bool(false), .null])
        #expect(result.fields["notShown"] == .string("The creator's own picture, or a recording the chat can't read, is on screen at 8, so that frame isn't shown."))
    }

    /// The lead's step 4: a look at graphics that show the creator's own pictures shows them as grey cards of the same
    /// size, and the answer says so once, so the model judges the layout and doesn't call the card a missing picture.
    @Test func greyCardsAreSaidOnce() async throws {
        let (project, vector) = try Self.speedProject()
        let arguments: [String: JSONValue] = ["times": .array([.number(8), .number(9)]), "picture": .string("finished"), "clipId": .string(vector.clipId)]
        let carded = try await Self.call(arguments, project: project, host: Host(greyCards: [1]))
        #expect(carded.images.map(\.requested) == [8, 9])
        #expect(carded.fields["greyCards"] == .string("The creator's own pictures in the graphics show as plain grey cards of the same size: judge the layout, not the picture."))
        let plain = try await Self.call(arguments, project: project, host: Host())
        #expect(plain.fields["greyCards"] == nil)
    }

    // MARK: The command line's staged proposal

    /// The CLI host: a saved copy of the long-take project and its staged proposal adding a title to clip-2f1c.
    private static func staged(_ directory: URL, generateMusic: Bool = false) async throws -> (project: Project, url: URL, proposal: HarnessProposal) {
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let url = directory.appendingPathComponent("Talk.voxclip")
        try await JSONProjectStore().save(project, to: url)
        let saved = try JSONProjectStore.decode(Data(contentsOf: url))
        var timeline: [String: JSONValue] = [
            "clipId": .string("clip-2f1c"), "reason": .string("Name the point."),
            "effects": .array([.object(["kind": .string("motionTitle"), "startWord": .number(9), "endWord": .number(12),
                                        "text": .string("The main point"), "reason": .string("Name the point.")])])]
        if generateMusic { timeline["generateMusic"] = .string("A restrained piano bed") }
        let result = try await HarnessTools.call(.proposeTimeline, arguments: .object(timeline), project: saved, shared: SharedResources.locate(),
                                                 projectURL: url, chat: false)
        let proposal = try #require(result.proposal)
        try HarnessInbox.stage(proposal, for: url)
        return (saved, url, proposal)
    }

    private static func look(_ proposal: String, clip: String? = "clip-2f1c", project: Project, url: URL, host: Host) async throws -> HarnessResult {
        var arguments: [String: JSONValue] = ["times": .array([.number(6.5)]), "picture": .string("finished"), "proposal": .string(proposal)]
        if let clip { arguments["clipId"] = .string(clip) }
        return try await HarnessTools.call(.readFrames, arguments: .object(arguments), project: project, shared: SharedResources.locate(),
                                           projectURL: url, finishedFrames: host.draw, chat: false)
    }

    private static func lookRefusal(_ proposal: String, clip: String? = "clip-2f1c", project: Project, url: URL, host: Host) async -> String? {
        do { _ = try await look(proposal, clip: clip, project: project, url: url, host: host); return nil }
        catch let error as HarnessError { return error.localizedDescription }
        catch { return "unexpected \(error)" }
    }

    /// The staged proposal is drawn as Keep would apply it, in memory: the project file and the sidecar stay byte for byte.
    @Test func theStagedProposalIsDrawnWithoutWritingAnything() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-finished-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (project, url, proposal) = try await Self.staged(directory, generateMusic: true)
        let projectBytes = try Data(contentsOf: url), sidecarBytes = try Data(contentsOf: HarnessInbox.url(for: url))
        let recording = Host()
        let host = Host()
        let result = try await Self.look(proposal.id.uuidString, project: project, url: url, host: recording)
        let drawn = try #require(recording.projects.withLock { $0.first })
        #expect(drawn.clipEffects.contains { $0.clipId == "clip-2f1c" && $0.text == "The main point" })
        #expect(!project.clipEffects.contains { $0.text == "The main point" })
        #expect(result.fields["proposal"] == .string(proposal.id.uuidString))
        #expect(result.fields["notInPicture"] == .string("Not in the picture: the generated music, which isn't bought yet."))
        #expect(try Data(contentsOf: url) == projectBytes)
        #expect(try Data(contentsOf: HarnessInbox.url(for: url)) == sidecarBytes)
        // A proposal of one clip names its clip itself.
        _ = try await Self.look(proposal.id.uuidString, clip: nil, project: project, url: url, host: host)
        #expect(host.calls.withLock { $0.map(\.clip) } == ["clip-2f1c"])
    }

    @Test func aReplacedDismissedOrStaleProposalIsRefused() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-finished-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (project, url, proposal) = try await Self.staged(directory)
        let host = Host()
        let other = UUID().uuidString
        #expect(await Self.lookRefusal(other, project: project, url: url, host: host)
                == "Proposal \(other) isn't the one waiting for review: it was replaced, kept or undone in VoxClip.")
        #expect(await Self.lookRefusal(proposal.id.uuidString, clip: "clip-9a0b", project: project, url: url, host: host)
                == "Proposal \(proposal.id.uuidString) doesn't change clip clip-9a0b. Choose one of its clips: clip-2f1c.")
        var edited = project
        edited.edits.cutWordIds.append("w12")
        #expect(await Self.lookRefusal(proposal.id.uuidString, project: edited, url: url, host: host)
                == "The project changed. Ask for a new timeline proposal.")
        try HarnessInbox.dismiss(proposal, for: url)
        #expect(await Self.lookRefusal(proposal.id.uuidString, project: project, url: url, host: host)
                == "No proposal is waiting for review, so there's none to show. Propose the timeline again.")
        #expect(host.calls.withLock { $0.isEmpty })
    }

    /// Review cause 2: two timelines of one staged proposal can change the same clip, each its own Keep row. Each is its own
    /// look, named by its timeline index; the proposal's id alone is refused with both names, never one picked silently.
    @Test func twoTimelinesForOneClipAreLookedAtOneByOne() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-finished-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let url = directory.appendingPathComponent("Talk.voxclip")
        try await JSONProjectStore().save(project, to: url)
        let saved = try JSONProjectStore.decode(Data(contentsOf: url))
        func timeline(_ text: String, _ start: Int, _ end: Int) -> JSONValue {
            .object(["clipId": .string("clip-2f1c"), "reason": .string("Name it."), "effects": .array([.object([
                "kind": .string("motionTitle"), "startWord": .number(Double(start)), "endWord": .number(Double(end)),
                "text": .string(text), "reason": .string("Name it.")])])])
        }
        let result = try await HarnessTools.call(.proposeTimeline, arguments: .object(["timelines": .array([
            timeline("The main point", 9, 11), timeline("What comes next", 13, 16)])]), project: saved, shared: SharedResources.locate(),
            projectURL: url, chat: false)
        let proposal = try #require(result.proposal)
        try HarnessInbox.stage(proposal, for: url)
        let id = proposal.id.uuidString
        let host = Host()
        #expect(await Self.lookRefusal(id, project: saved, url: url, host: host)
                == "Proposal \(id) changes clip clip-2f1c in more than one timeline. Name one: \(id)#0, \(id)#1.")
        #expect(await Self.lookRefusal(id, clip: nil, project: saved, url: url, host: host)
                == "Name one of the proposal's timelines: \(id)#0, \(id)#1.")
        #expect(await Self.lookRefusal("\(id)#2", project: saved, url: url, host: host)
                == "Proposal \(id) has no timeline 2. Name one: \(id)#0, \(id)#1.")
        #expect(await Self.lookRefusal("\(id)#1", clip: "clip-9a0b", project: saved, url: url, host: host)
                == "Timeline 1 of proposal \(id) changes clip clip-2f1c, not clip-9a0b.")
        #expect(host.calls.withLock { $0.isEmpty })
        for (index, text, other) in [(0, "The main point", "What comes next"), (1, "What comes next", "The main point")] {
            let looked = try await Self.look("\(id)#\(index)", clip: nil, project: saved, url: url, host: host)
            #expect(looked.fields["proposal"] == .string("\(id)#\(index)"))
            #expect(looked.fields["clipId"] == .string("clip-2f1c"))
            let drawn = try #require(host.projects.withLock { $0.last })
            #expect(drawn.clipEffects.contains { $0.text == text }, "\(index)")
            #expect(!drawn.clipEffects.contains { $0.text == other }, "\(index)")
        }
    }
}
