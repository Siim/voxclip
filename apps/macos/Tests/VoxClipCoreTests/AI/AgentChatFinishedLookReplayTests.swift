import Foundation
import Synchronization
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// `replays/finished-look.json` (scene plan, package 2, item 4): propose two titles, look once at the finished picture,
/// check notes that the first covers the face and the second doesn't, one correction proposes only the first, lower down,
/// then the answer.
@Suite(.offlineFixtures) @MainActor struct AgentChatFinishedLookReplayTests {
    struct Replay: Decodable, Sendable {
        let project: String
        let clipId: String
        let message: String
        let promptRule: String
        let label: String
        let propose: JSONValue
        let lookTimes: [Double]
        let lookProposal: String
        let correction: JSONValue
        let say: String
        let faces: [String: ClipEffect.Rect]
        let boxes: [String: ClipEffect.Rect]
        let firstCheck: [TimelineCheck.Line]
        let finalCheck: [TimelineCheck.Line]
    }

    /// The check's measurement stood in by the replay's made-up geometry: each title's box at its position, at its start and
    /// middle, over the face the replay puts there.
    nonisolated static func check(_ replay: Replay, project: Project, clipID: String) throws -> JSONValue {
        let timeline = try RenderCallerInputs.timeline(project: project, clipID: clipID)
        let titles = project.clipEffects.filter { $0.clipId == clipID && $0.kind == .title }
        var samples: [TextOverFace.Sample] = []
        for title in titles {
            let position = title.rect.map(FrameMark.titlePosition) ?? title.position ?? .top
            let row = switch position { case .center: "center"; case .bottom, .bottomLeft, .bottomRight: "bottom"; default: "top" }
            let start = timeline.mapTime(title.start), end = timeline.mapEndTime(title.end)
            for time in [start, (start + end) / 2] {
                samples.append(.init(time: time, face: replay.faces[title.text ?? ""],
                                     boxes: [.init(item: title.id, rect: replay.boxes[row]!, moves: row == "bottom" ? [.up: replay.boxes["top"]!] : [.down: replay.boxes["bottom"]!])]))
            }
        }
        let lines = TextOverFace.lines(titles.map { .init(id: $0.id, kind: .title, text: $0.text) }, samples: samples)
        return .object(["ok": .bool(true), "lines": .array(lines.map { line in
            var value: [String: JSONValue] = ["rule": .string(line.rule), "severity": .string(line.severity.rawValue), "text": .string(line.text)]
            if let fix = line.fix { value["fix"] = .string(fix) }
            return .object(value)
        })])
    }

    @Test func theFirstTitleOverTheFaceIsMovedAfterOneLookAndTheSecondStays() async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/finished-look.json")
        let look: JSONValue = .object(["tool": .string("read_frames"), "args": .object([
            "times": .array(replay.lookTimes.map(JSONValue.number)), "picture": .string("finished"), "proposal": .string(replay.lookProposal)])])
        func call(_ tool: String, _ args: JSONValue) -> JSONValue { .object(["tool": .string(tool), "args": args]) }
        func step(_ say: String, _ calls: [JSONValue], done: Bool = false) -> JSONValue {
            .object(["say": .string(say), "calls": .array(calls), "done": .bool(done)])
        }
        let checkCall = call("check", .object(["clipId": .string(replay.clipId)]))
        let connector = ScriptedConnector(replies: [
            step("Adding the titles.", [call("propose_timeline", replay.propose)]),
            step("Checking the finished picture.", [look, checkCall]),
            step("Moving the first title off the face.", [call("propose_timeline", replay.correction)]),
            step("Checking the titles again.", [checkCall]),
            step(replay.say, [], done: true),
        ])
        await connector.setImageSupport(true)
        let looks = Mutex(0)
        let drawn = Mutex<[Data]>([])
        let checks = Mutex<[JSONValue]>([])
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/\(replay.project)"))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture",
            finishedFrames: { _, _, times in
                looks.withLock { $0 += 1 }
                // Real little pictures, one shade each, so every request's pictures can be told apart.
                return times.enumerated().map { index, time in
                    let picture = AgentChatLookPicturesTests.jpeg(40 * index + 30)
                    drawn.withLock { $0.append(picture) }
                    return .init(renderedSeconds: time.seconds, jpeg: picture.base64EncodedString())
                }
            },
            check: { project, clipID, _ in
                let result = try Self.check(replay, project: project, clipID: clipID)
                checks.withLock { $0.append(result) }
                return result
            })
        session.context = .init(clipID: replay.clipId)
        await session.send(.init(text: replay.message))
        let requests = await connector.requests
        let log = (session.project.agentThread?.turns.last?.steps ?? []).map { "\($0.tool) \($0.ok): \($0.digest.prefix(400))" }
        try #require(requests.count == 5, "Chat stopped at \(session.status) after \(log)")
        #expect(requests[0].system.contains(replay.promptRule))
        // One look, labelled for the creator, with its pictures in the next request.
        #expect(looks.withLock { $0 } == 1)
        let steps = session.activity.finishedSteps.map(\.step.labelKey)
        #expect(steps.filter { $0 == "read_frames.finished" }.count == 1, "\(steps)")
        let labels = try FixtureLoader.decode([String: String].self, at: "fixtures/agent-activity/step-labels.json")
        #expect(labels["read_frames.finished"] == replay.label)
        // The look's pictures go with the request after it, and with no other: not after the correction, nor with the answer.
        #expect(requests.map(\.images.count) == [0, 0, replay.lookTimes.count, 0, 0])
        #expect(requests[2].images.map(\.data) == drawn.withLock { $0 })
        // The check names only the first title, with the move the tools can make.
        let first = try #require(checks.withLock { $0.first })
        #expect(first[ai: "lines"].aiArray.filter { $0[ai: "rule"] == .string("text_over_face") }.map { line in
            TimelineCheck.Line(rule: line[ai: "rule"].aiString ?? "", severity: .note, text: line[ai: "text"].aiString ?? "", fix: line[ai: "fix"].aiString)
        } == replay.firstCheck)
        for line in replay.firstCheck { #expect(requests[2].instruction.contains(line.text)) }
        #expect(!requests[2].instruction.contains("What comes next” covers"))
        // After the one correction the first title is at the bottom, the second where it was, and nothing covers the face.
        let titles = session.project.clipEffects.filter { $0.clipId == replay.clipId && $0.kind == .title }
        #expect(titles.compactMap(\.text).sorted() == ["The main point", "What comes next"])
        let moved = try #require(titles.first { $0.text == "The main point" })
        #expect(moved.rect.map(FrameMark.titlePosition) == .bottom)
        #expect(titles.first { $0.text == "What comes next" }?.rect == nil)
        // The fix proposed only the moved title: its change touches that title and nothing else.
        let fix = try #require(session.project.agentThread?.turns.last?.changes.last)
        #expect(fix.patch.allSatisfy { $0.path.hasPrefix("/clipEffects[id=\(moved.id)]") })
        let last = try #require(checks.withLock { $0.last })
        #expect(last[ai: "lines"].aiArray.filter { $0[ai: "rule"] == .string("text_over_face") }.isEmpty == replay.finalCheck.isEmpty)
        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(turn.summary == replay.say)
    }
}
