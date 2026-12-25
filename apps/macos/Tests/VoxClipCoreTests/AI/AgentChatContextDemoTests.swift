import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// Open Context Demo from the chat (spec/agent-chat-proposals.md, "Open Context Demo"): the link carries an address only when the
/// creator wrote it, and a range on the open clip's clock that the panel uses on the full edited narration.
@Suite(.offlineFixtures) @MainActor struct AgentChatContextDemoTests {
    private func project(selecting clipID: String? = nil) throws -> Project {
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        for index in project.edits.clips.indices { project.edits.clips[index].selected = project.edits.clips[index].id == clipID }
        return project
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
