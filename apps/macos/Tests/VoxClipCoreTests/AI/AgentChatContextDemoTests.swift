import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// Open Context Demo from the chat (spec/agent-chat-proposals.md, "Open Context Demo"): the link carries an address only when the
/// creator wrote it, a range on the open clip's clock that the panel uses on the full edited narration, and the owner's beta
/// requests each lead to it in one sentence. Windows runs the same replay (AgentChatContextDemoTests.cs).
@Suite(.offlineFixtures) @MainActor struct AgentChatContextDemoTests {
    private struct Replay: Decodable {
        struct Case: Decodable {
            let name: String
            let message: String
            let args: JSONValue
            let say: String
            let link: AgentTurn.Link
            let addressLeftOut: Bool?
        }
        let clipId: String
        let promptRule: String
        let forbidden: [String]
        let cases: [Case]
    }

    private func project(selecting clipID: String? = nil) throws -> Project {
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        for index in project.edits.clips.indices { project.edits.clips[index].selected = project.edits.clips[index].id == clipID }
        return project
    }

    static func isOneSentence(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.contains("\n"), let last = trimmed.last, ".!?".contains(last) else { return false }
        return trimmed.dropLast().range(of: #"[.!?]\s+\S"#, options: .regularExpression) == nil
    }

    @Test func theOwnersRequestsEachLeadToOneOpenContextDemoLinkInOneSentence() async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/context-demo.json")
        #expect(replay.cases.count == 4)
        for item in replay.cases {
            let call: JSONValue = .object(["tool": .string("point_to"), "args": item.args])
            let connector = ScriptedConnector(replies: [
                .object(["say": .string("Opening Context demo."), "done": .bool(false), "calls": .array([call])]),
                .object(["say": .string(item.say), "done": .bool(true), "calls": .array([])])
            ])
            let session = try AgentChatSession(project: project(selecting: replay.clipId), shared: SharedResources.locate(),
                connector: connector, model: "fixture")
            await session.send(.init(text: item.message))
            let requests = await connector.requests
            try #require(requests.count == 2, "\(item.name)")
            // The instructions say what the creator can do, and the chat hears the link it made.
            #expect(requests[0].system.contains(replay.promptRule), "\(item.name)")
            #expect(requests[1].instruction.contains("Open Context Demo"), "\(item.name)")
            #expect(requests[1].instruction.contains("addressLeftOut") == (item.addressLeftOut == true), "\(item.name)")
            let turn = try #require(session.project.agentThread?.turns.last)
            #expect(turn.links == [item.link], "\(item.name)")
            #expect(turn.summary == item.say && Self.isOneSentence(turn.summary), "\(item.name)")
            for word in replay.forbidden { #expect(!turn.summary.localizedCaseInsensitiveContains(word), "\(item.name): \(word)") }
            #expect(turn.changes.isEmpty, "\(item.name)")
            // The link is saved: a v10 field, so the file is written at v10 and reads back the same.
            let saved = try JSONProjectStore.decode(JSONProjectStore.encode(session.project))
            #expect(saved.schemaVersion == 10, "\(item.name)")
            #expect(saved.agentThread?.turns.last?.links == [item.link], "\(item.name)")
        }
    }

    @Test func anAddressCountsOnlyWhenTheCreatorWroteIt() {
        let address = "https://example.com/startups/revenue"
        #expect(ContextDemoChatLink.isCreators(address, in: ["Put the chart from \(address) over 0:08 to 0:13"]))
        #expect(ContextDemoChatLink.isCreators(address, in: ["The chart is here (\(address))."]))
        #expect(ContextDemoChatLink.isCreators(address, in: ["chart at example.com/startups/revenue please"]))
        #expect(ContextDemoChatLink.isCreators(address, in: ["Show the chart", "steer: \(address)"]))
        #expect(!ContextDemoChatLink.isCreators(address, in: ["Show the chart from that page over 0:08 to 0:13"]))
        #expect(!ContextDemoChatLink.isCreators(address, in: ["\(address)/2026"]))
        #expect(!ContextDemoChatLink.isCreators(address + "?ref=transcript", in: ["Put the chart from \(address) over it"]))
        #expect(!ContextDemoChatLink.isCreators("", in: [""]))
    }

    @Test func aRangeOnALateClipWithCutsBeforeItLandsOnTheFullNarration() throws {
        let project = try project()
        // clip-2f1c starts at w10, 5.9 seconds into the take, and w9 before it is cut.
        #expect(project.edits.cutWordIds.contains("w9"))
        let scoped = try RenderCallerInputs.timeline(project: project, clipID: "clip-2f1c")
        let full = try RenderCallerInputs.timeline(project: project)
        let mapped = try ContextDemoChatLink.narrationRange(project: project, clipID: "clip-2f1c", start: 0.5, end: 1.5)
        // As the panel maps the clip-local playhead: through source time into the full edited narration.
        #expect(abs(mapped.position - full.mapTime(scoped.sourceTime(0.5))) < 0.000_001)
        #expect(mapped.position > 5)
        #expect(mapped.position < scoped.sourceTime(0.5) - 0.1)
        #expect(abs(mapped.length - 1) < 0.001)
        let take = try ContextDemoChatLink.narrationRange(project: project, clipID: nil, start: 0.5, end: 1.5)
        #expect(abs(take.position - 0.5) < 0.000_001 && abs(take.length - 1) < 0.001)
        #expect(throws: (any Error).self) { _ = try ContextDemoChatLink.narrationRange(project: project, clipID: "clip-2f1c", start: 2, end: 1) }
        #expect(throws: (any Error).self) { _ = try ContextDemoChatLink.narrationRange(project: project, clipID: "gone", start: 0, end: 1) }
    }

    @Test func pointToChecksWhatAContextDemoLinkMayCarry() async throws {
        let fixture = try FixtureLoader.decode(JSONValue.self, at: "fixtures/agent-chat/tool-cases.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture[ai: "project"].aiString ?? ""))
        let shared = try SharedResources.locate()
        let demo = fixture[ai: "pointToContextDemo"]
        let link = try await HarnessTools.call(.pointTo, arguments: demo[ai: "arguments"], project: project, shared: shared)
        #expect(link.fields["label"]?.aiString == demo[ai: "label"].aiString)
        for key in ["panel", "target", "url", "start", "end", "source"] {
            #expect(link.fields[key] == demo[ai: "arguments"][ai: key], "\(key)")
        }
        #expect(link.proposal == nil)
        func refused(_ arguments: [String: JSONValue]) async -> Bool {
            do { _ = try await HarnessTools.call(.pointTo, arguments: .object(arguments), project: project, shared: shared); return false }
            catch { return true }
        }
        #expect(await refused(fixture[ai: "pointToMisplacedSeed"][ai: "arguments"].aiObject ?? [:]))
        let base: [String: JSONValue] = ["panel": .string("contextDemo")]
        #expect(await refused(base.merging(["url": .string("http://example.com/chart")]) { $1 }))
        #expect(await refused(base.merging(["url": .string("https://example.com/chart?token=secret")]) { $1 }))
        #expect(await refused(base.merging(["start": .number(8)]) { $1 }))
        #expect(await refused(base.merging(["start": .number(8), "end": .number(40)]) { $1 }))
        #expect(await refused(base.merging(["start": .number(9), "end": .number(8)]) { $1 }))
        #expect(await refused(base.merging(["source": .string("picture"), "url": .string("https://example.com/chart")]) { $1 }))
        #expect(await refused(base.merging(["target": .string("clip-missing")]) { $1 }))
        #expect(!(await refused(base.merging(["source": .string("picture"), "start": .number(8), "end": .number(13)]) { $1 })))
    }
}
