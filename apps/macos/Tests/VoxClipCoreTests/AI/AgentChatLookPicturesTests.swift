import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers
import VoxClipTestSupport
@testable import VoxClipCore

/// The pictures' life (scene plan, package 2, review cause 4): a look's pictures go out with the next request and its
/// retries only, a failed look leaves none, the limit of looks is in the code, and `done` with a look waits for them.
@Suite(.offlineFixtures) @MainActor struct AgentChatLookPicturesTests {
    static let clip = "clip-2f1c"

    /// A real little JPEG, one shade per frame, so a request's pictures can be told apart.
    nonisolated static func jpeg(_ shade: Int) -> Data {
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        context.setFillColor(gray: CGFloat(shade % 256) / 255, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    /// What the host drew, in order, each frame a new shade.
    final class Host: Sendable {
        let drawn = Mutex<[Data]>([])
        var draw: HarnessFinishedDraw {
            { [self] _, _, times in
                times.map { time in
                    let data = drawn.withLock { list in
                        let data = AgentChatLookPicturesTests.jpeg(list.count * 40 + 20)
                        list.append(data)
                        return data
                    }
                    return .init(renderedSeconds: time.seconds, jpeg: data.base64EncodedString())
                }
            }
        }
    }

    static func step(_ say: String, _ calls: [JSONValue], done: Bool = false) -> JSONValue {
        .object(["say": .string(say), "calls": .array(calls), "done": .bool(done)])
    }

    static func call(_ tool: String, _ args: JSONValue) -> JSONValue { .object(["tool": .string(tool), "args": args]) }

    static let propose = call("propose_timeline", .object([
        "clipId": .string(clip), "reason": .string("Name the point."),
        "effects": .array([.object(["kind": .string("motionTitle"), "startWord": .number(9), "endWord": .number(12),
                                    "text": .string("The main point"), "reason": .string("Name the point.")])])]))

    static func look(_ times: [Double] = [6.4]) -> JSONValue {
        call("read_frames", .object(["times": .array(times.map(JSONValue.number)), "picture": .string("finished"), "proposal": .string("t1-c1")]))
    }

    static func run(_ replies: [JSONValue], host: Host) async throws -> (AgentChatSession, [LLMRequest]) {
        let connector = ScriptedConnector(replies: replies)
        await connector.setImageSupport(true)
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture",
                                           finishedFrames: host.draw)
        session.context = .init(clipID: clip)
        await session.send(.init(text: "Name the point."))
        return (session, await connector.requests)
    }

    static func log(_ session: AgentChatSession) -> [String] {
        (session.project.agentThread?.turns.last?.steps ?? []).map { "\($0.tool) \($0.ok): \($0.digest.prefix(200))" }
    }

    /// `done` in the reply that looks: the turn doesn't end until the next request carried the pictures.
    @Test func doneInTheReplyThatLooksWaitsUntilThePicturesAreSeen() async throws {
        let host = Host()
        let (session, requests) = try await Self.run([
            Self.step("Adding the title.", [Self.propose]),
            Self.step("It looks right.", [Self.look()], done: true),
            Self.step("It looks right.", [], done: true),
        ], host: host)
        try #require(requests.count == 3, "stopped at \(session.status) after \(Self.log(session))")
        #expect(requests.map(\.images.count) == [0, 0, 1])
        #expect(requests[2].images.map(\.data) == host.drawn.withLock { $0 })
        #expect(session.project.agentThread?.turns.last?.summary == "It looks right.")
    }

    /// Continue starts without pictures (review 2 of the finished picture, finding H): a look in the last budgeted step
    /// waits, the project may change while the turn is paused, and Continue sends none of them; the look's result says
    /// they weren't shown, so the chat looks again.
    @Test func continueDropsTheWaitingPicturesAndSaysSo() async throws {
        let host = Host()
        let connector = ScriptedConnector(replies: [
            Self.step("Adding the title.", [Self.propose]),
            Self.step("Looking.", [Self.look()]),
            Self.step("It looks right.", [], done: true),
        ])
        await connector.setImageSupport(true)
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture",
                                           stepBudget: 2, finishedFrames: host.draw)
        session.context = .init(clipID: Self.clip)
        await session.send(.init(text: "Name the point."))
        guard case .budget = session.status else { Issue.record("Expected the step budget, got \(session.status)"); return }
        try #require(await connector.requests.count == 2 && host.drawn.withLock { $0.count } == 1, "\(Self.log(session))")
        await session.resume()
        let requests = await connector.requests
        try #require(requests.count == 3, "stopped at \(session.status) after \(Self.log(session))")
        #expect(requests[2].images.isEmpty)
        #expect(requests[2].instruction.contains(AgentChatSession.notShownAfterContinue))
    }

    /// Two looks at one clip, the look and one after a correction; a third is refused with "Finish now" and draws nothing.
    /// Each look's pictures go with the next request only.
    @Test func aThirdLookAtOneClipIsRefusedAndEachLooksPicturesGoOnce() async throws {
        let host = Host()
        let (session, requests) = try await Self.run([
            Self.step("Adding the title.", [Self.propose]),
            Self.step("Looking.", [Self.look([5.95, 6.4])]),
            Self.step("Looking again.", [Self.look()]),
            Self.step("Once more.", [Self.look()]),
            Self.step("Done.", [], done: true),
        ], host: host)
        try #require(requests.count == 5, "stopped at \(session.status) after \(Self.log(session))")
        let drawn = host.drawn.withLock { $0 }
        #expect(drawn.count == 3)
        #expect(requests.map(\.images.count) == [0, 0, 2, 1, 0])
        #expect(requests[2].images.map(\.data) == Array(drawn.prefix(2)))
        #expect(requests[3].images.map(\.data) == [drawn[2]])
        let steps = session.project.agentThread?.turns.last?.steps ?? []
        let third = try #require(steps.last { $0.tool == "read_frames" })
        #expect(!third.ok && third.digest.contains("Finish now: this request already looked at this clip's finished picture twice."), "\(third.digest)")
    }

    /// A look that fails sends no pictures: neither its own nor an earlier look's.
    @Test func aFailedLookLeavesNoPicturesBehind() async throws {
        let host = Host()
        let (session, requests) = try await Self.run([
            Self.step("Adding the title.", [Self.propose]),
            Self.step("Looking.", [Self.look()]),
            Self.step("Looking at a cut moment.", [Self.look([30])]),
            Self.step("Done.", [], done: true),
        ], host: host)
        try #require(requests.count == 4, "stopped at \(session.status) after \(Self.log(session))")
        #expect(requests.map(\.images.count) == [0, 0, 1, 0])
        #expect(host.drawn.withLock { $0.count } == 1)
    }

    /// Frames that show a picture the chat may not see are left out: nothing waits, so `done` with that look finishes.
    @Test func withheldFramesSendNothingAndDoneFinishes() async throws {
        let connector = ScriptedConnector(replies: [
            Self.step("Adding the title.", [Self.propose]),
            Self.step("The frame isn't shown, so I left it as it is.", [Self.look()], done: true),
        ])
        await connector.setImageSupport(true)
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture",
                                           finishedFrames: { _, _, times in
            times.map { .init(renderedSeconds: $0.seconds, jpeg: "", showsPrivatePicture: true) }
        })
        session.context = .init(clipID: Self.clip)
        await session.send(.init(text: "Name the point."))
        let requests = await connector.requests
        #expect(requests.count == 2, "\(Self.log(session))")
        #expect(requests.allSatisfy { $0.images.isEmpty })
        #expect(session.project.agentThread?.turns.last?.summary == "The frame isn't shown, so I left it as it is.")
    }

    /// A marked message steered in while the look runs: the next request carries the mark's picture and the look's, neither
    /// in place of the other.
    @Test func aMarkedSteerAndALookGoOutTogether() async throws {
        struct Replay: Decodable { let steers: [AgentTurn.Request] }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark-steers.json"))
        let steer = try #require(replay.steers.first)
        let replies = [Self.step("Adding the title.", [Self.propose]), Self.step("Looking.", [Self.look()]), Self.step("Done.", [], done: true)]
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        // The look's reply waits while the test steers, so the steer goes with the request after the look.
        let connector = ScriptedConnector(script: [
            { _, model in .init(object: replies[0], model: model, stop: .complete) },
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: replies[1], model: model, stop: .complete)
            },
            { _, model in .init(object: replies[2], model: model, stop: .complete) },
        ])
        await connector.setImageSupport(true)
        let host = Host()
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture",
                                           finishedFrames: host.draw)
        session.context = .init(clipID: Self.clip)
        let mark = Self.jpeg(250)
        session.markedFrame = { _ in LLMImage(label: "Marked", mediaType: "image/jpeg", data: mark, width: 8, height: 8) }
        let sending = Task { await session.send(.init(text: "Name the point.")) }
        var waits = entered.makeAsyncIterator()
        _ = await waits.next()
        await session.steer(steer)
        release.yield(())
        await sending.value
        let requests = await connector.requests
        try #require(requests.count == 3, "stopped at \(session.status) after \(Self.log(session))")
        #expect(requests[2].images.map(\.label).first == "Marked")
        #expect(requests[2].images.dropFirst().allSatisfy { $0.label.hasPrefix("Finished frame of the clip at ") })
        #expect(requests[2].images.map(\.data) == [mark] + host.drawn.withLock { $0 })
    }
}
