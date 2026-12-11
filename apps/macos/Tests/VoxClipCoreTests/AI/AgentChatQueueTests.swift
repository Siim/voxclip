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
        let holdUSD: String?
        let chargedUSD: String?
        let removed: Bool?
    }

    private struct ExpectedQueued: Decodable {
        let id: String
        let placement: String
        let shortfallUSD: String?
    }

    private struct Expected: Decodable {
        let running: [String]
        let paused: [String]
        let queued: [ExpectedQueued]
        let remainingUSD: String?
    }

    private struct Step: Decodable {
        let actions: [Action]
        let expected: Expected
    }

    private struct Case: Decodable {
        let name: String
        let capUSD: String?
        let actions: [Action]
        let expected: Expected
        let then: [Step]?
    }

    private func usd(_ value: String?) -> Decimal {
        guard let value else { return 0 }
        return Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")) ?? 0
    }

    private func formatUSD(_ value: Decimal) -> String {
        String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), NSDecimalNumber(decimal: value).doubleValue)
    }

    @Test func replaysSharedQueueSchedulingVectors() throws {
        let vectors = try FixtureLoader.decode(Vectors.self, at: "fixtures/agent-chat/queue-cases.json")
        #expect(vectors.maxConcurrent == AgentChatScheduler.defaultMaxConcurrent)
        for testCase in vectors.cases {
            let pool = testCase.capUSD.map { AgentSpendPool(cap: usd($0)) }
            var scheduler = AgentChatScheduler(maxConcurrent: vectors.maxConcurrent, spendBudget: pool)

            func run(_ actions: [Action], expecting expected: Expected, stepLabel: String) {
                for action in actions {
                    switch action.op {
                    case "enqueue":
                        let entry = AgentChatScheduler.Entry(
                            id: action.id,
                            scope: action.scope?.scope ?? .wholeProject,
                            holdUSD: usd(action.holdUSD)
                        )
                        _ = scheduler.enqueue(entry)
                    case "finish":
                        _ = scheduler.finish(id: action.id, chargedUSD: usd(action.chargedUSD))
                    case "stop":
                        _ = scheduler.stop(id: action.id)
                    case "remove":
                        let result = scheduler.removeQueued(id: action.id)
                        if let wanted = action.removed {
                            #expect(result.removed == wanted, "\(testCase.name) (\(stepLabel)): remove \(action.id)")
                        }
                    case "pause":
                        _ = scheduler.pause(id: action.id)
                    case "resume":
                        _ = scheduler.resume(id: action.id)
                    case "close":
                        scheduler.close()
                    default:
                        Issue.record("Unknown action \(action.op)")
                    }
                }
                #expect(scheduler.running.map(\.id) == expected.running, "\(testCase.name) (\(stepLabel)) running")
                #expect(scheduler.paused.map(\.id) == expected.paused, "\(testCase.name) (\(stepLabel)) paused")
                let queued = scheduler.queuedItems()
                #expect(queued.map(\.entry.id) == expected.queued.map(\.id), "\(testCase.name) (\(stepLabel)) queued ids")
                for (actual, wanted) in zip(queued, expected.queued) {
                    let actualKind: String
                    let actualShortfall: String?
                    switch actual.placement {
                    case .upNext:
                        actualKind = "upNext"
                        actualShortfall = nil
                    case .queued:
                        actualKind = "queued"
                        actualShortfall = nil
                    case .waitingForCap(let shortfall, _, _):
                        actualKind = "waitingForCap"
                        actualShortfall = formatUSD(shortfall)
                    }
                    #expect(actualKind == wanted.placement, "\(testCase.name) (\(stepLabel)) placement for \(wanted.id)")
                    #expect(actualShortfall == wanted.shortfallUSD, "\(testCase.name) (\(stepLabel)) shortfall for \(wanted.id)")
                }
                if let expectedRemaining = expected.remainingUSD, let pool {
                    #expect(formatUSD(pool.remaining) == expectedRemaining, "\(testCase.name) (\(stepLabel)) remaining")
                }
            }

            run(testCase.actions, expecting: testCase.expected, stepLabel: "initial")
            for (index, step) in (testCase.then ?? []).enumerated() {
                run(step.actions, expecting: step.expected, stepLabel: "then[\(index)]")
            }
        }
    }

    @Test func resolvesScopeFromAimStyleKitAndChange() throws {
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let clipID = try #require(project.edits.clips.first?.id)
        let kit = StyleKit(id: "kit-1", name: "Clean",
                           clipStyle: try ClipStyleCatalog.load(shared: SharedResources.locate()).initial(saved: nil))

        #expect(AgentChatScope.resolve(request: .init(text: "Tighten", aim: .clip(clipID)), in: project) == .clip(clipID))
        #expect(AgentChatScope.resolve(request: .init(text: "Tighten", aim: .moment(clipID, seconds: 2)), in: project) == .clip(clipID))
        #expect(AgentChatScope.resolve(request: .init(text: "Tighten", aim: .range(clipID, start: 1, end: 3)), in: project) == .clip(clipID))
        #expect(AgentChatScope.resolve(request: .init(text: "Find clips", aim: .clip(nil)), in: project) == .wholeProject)
        #expect(AgentChatScope.resolve(request: .init(text: "Apply kit", aim: .clip(clipID), styleKit: kit), in: project) == .wholeProject)
        #expect(AgentChatScope.resolve(request: .init(text: "Cut words", aim: .words("source", ids: ["w1"])), in: project) == .wholeProject)
    }
}
