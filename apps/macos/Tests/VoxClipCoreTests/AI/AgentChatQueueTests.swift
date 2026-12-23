import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

@Suite(.offlineFixtures) struct AgentChatQueueTests {
    private struct Vectors: Decodable {
        let maxConcurrent: Int
        let cases: [Case]
    }

    private struct ScopeWire: Decodable {
        let kind: String
        let clipId: String?

        var scope: AgentChatScope {
            kind == "clip" ? .clip(clipId ?? "") : .wholeProject
        }
    }

    private struct Action: Decodable {
        let op: String
        let id: String
        let scope: ScopeWire?
        let removed: Bool?
        let turn: String?
        let source: String?
        let moved: Bool?
    }

    private struct ExpectedQueued: Decodable {
        let id: String
        let placement: String
    }

    private struct Expected: Decodable {
        let running: [String]
        let queued: [ExpectedQueued]
    }

    private struct Step: Decodable {
        let actions: [Action]
        let expected: Expected
    }

    private struct Case: Decodable {
        let name: String
        let actions: [Action]
        let expected: Expected
        let then: [Step]?
    }

    @Test func replaysSharedQueueSchedulingVectors() throws {
        let vectors = try FixtureLoader.decode(Vectors.self, at: "fixtures/agent-chat/queue-cases.json")
        #expect(vectors.maxConcurrent == AgentChatScheduler.defaultMaxConcurrent)
        for testCase in vectors.cases {
            var scheduler = AgentChatScheduler(maxConcurrent: vectors.maxConcurrent)

            func run(_ actions: [Action], expecting expected: Expected, stepLabel: String) {
                for action in actions {
                    switch action.op {
                    case "enqueue":
                        _ = scheduler.enqueue(.init(id: action.id, scope: action.scope?.scope ?? .wholeProject,
                                                    turnID: action.turn, sourceTurnID: action.source))
                    case "retarget":
                        let result = scheduler.retargetRunning(id: action.id, to: action.scope?.scope ?? .wholeProject, source: action.source)
                        #expect(result.moved == action.moved, "\(testCase.name) (\(stepLabel)): retarget \(action.id)")
                    case "finish":
                        _ = scheduler.finish(id: action.id)
                    case "stop":
                        _ = scheduler.stop(id: action.id)
                    case "remove":
                        let result = scheduler.removeQueued(id: action.id)
                        if let wanted = action.removed {
                            #expect(result.removed == wanted, "\(testCase.name) (\(stepLabel)): remove \(action.id)")
                        }
                    case "requeue":
                        scheduler.requeueFront(id: action.id)
                    case "close":
                        scheduler.close()
                    default:
                        Issue.record("Unknown action \(action.op)")
                    }
                }
                #expect(scheduler.running.map(\.id) == expected.running, "\(testCase.name) (\(stepLabel)) running")
                let queued = scheduler.queuedItems()
                #expect(queued.map(\.entry.id) == expected.queued.map(\.id), "\(testCase.name) (\(stepLabel)) queued ids")
                for (actual, wanted) in zip(queued, expected.queued) {
                    let actualKind = switch actual.placement {
                    case .upNext: "upNext"
                    case .queued: "queued"
                    }
                    #expect(actualKind == wanted.placement, "\(testCase.name) (\(stepLabel)) placement for \(wanted.id)")
                }
            }

            run(testCase.actions, expecting: testCase.expected, stepLabel: "initial")
            for (index, step) in (testCase.then ?? []).enumerated() {
                run(step.actions, expecting: step.expected, stepLabel: "then[\(index)]")
            }
        }
    }

    @Test func scopesOverlapOnlyOnTheSameClipOrTheWholeProject() {
        #expect(AgentChatScope.clip("a").overlaps(.clip("a")))
        #expect(!AgentChatScope.clip("a").overlaps(.clip("b")))
        #expect(AgentChatScope.wholeProject.overlaps(.clip("b")))
        #expect(AgentChatScope.clip("a").overlaps(.wholeProject))
    }

    @Test func resolvesScopeFromAimStyleKitAndChange() throws {
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let clipID = try #require(project.edits.clips.first?.id)
        let kit = StyleKit(id: "kit-1", name: "Clean",
                           clipStyle: try ClipStyleCatalog.load(shared: SharedResources.locate()).initial(saved: nil))

        #expect(AgentChatScope.resolve(request: .init(text: "Tighten", aim: .clip(clipID)), in: project) == .clip(clipID))
        #expect(AgentChatScope.resolve(request: .init(text: "Tighten", aim: .moment(clipID, seconds: 2)), in: project) == .clip(clipID))
        #expect(AgentChatScope.resolve(request: .init(text: "Tighten", aim: .range(clipID, start: 1, end: 3)), in: project) == .clip(clipID))
        // A picture mark (#111) sits on one clip, like a moment.
        let shape = FrameMark.box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        #expect(AgentChatScope.resolve(request: .init(text: "Brighten this", aim: .mark(clipID, seconds: 2, shape: shape)), in: project) == .clip(clipID))
        #expect(AgentChatScope.resolve(request: .init(text: "Find clips", aim: .clip(nil)), in: project) == .wholeProject)
        #expect(AgentChatScope.resolve(request: .init(text: "Apply kit", aim: .clip(clipID), styleKit: kit), in: project) == .wholeProject)
        #expect(AgentChatScope.resolve(request: .init(text: "Cut words", aim: .words("source", ids: ["w1"])), in: project) == .wholeProject)
    }
}
