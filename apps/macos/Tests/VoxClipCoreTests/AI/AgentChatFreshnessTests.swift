import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// The whole-project freshness hash (#114 round 7) replays the shared vector: Windows hashes the same canonical text.
@Suite(.offlineFixtures) struct AgentChatFreshnessTests {
    private static func editing(_ value: Any, _ keys: ArraySlice<String>, _ newValue: Any?) -> Any {
        guard let key = keys.first else { return newValue ?? value }
        if var array = value as? [Any], let index = Int(key) {
            if keys.count == 1, newValue == nil { array.remove(at: index) }
            else if keys.count == 1, index == array.count, let newValue { array.append(newValue) }
            else { array[index] = editing(array[index], keys.dropFirst(), newValue) }
            return array
        }
        guard var object = value as? [String: Any] else { return value }
        if keys.count == 1 { object[key] = newValue } else if let child = object[key] { object[key] = editing(child, keys.dropFirst(), newValue) }
        return object
    }

    @Test func bothCoresHashTheSameCanonicalProject() throws {
        let vector = try #require(JSONSerialization.jsonObject(with: FixtureLoader.data("fixtures/agent-chat/freshness-cases.json")) as? [String: Any])
        #expect(vector["stamps"] as? [String] == ProjectFreshness.saveStamps.sorted())
        #expect(vector["pausedTurnKeeps"] as? [String] == ProjectFreshness.pausedTurnKeeps.sorted())
        let unordered = try #require(vector["unordered"] as? [[String]])
        #expect(Set(unordered) == ProjectFreshness.unordered)
        let paused = try #require(vector["pausedTurn"] as? String)
        let base = try #require(vector["project"])
        let cases = try #require(vector["cases"] as? [[String: Any]])
        #expect(cases.count >= 10)
        for vectorCase in cases {
            let name = vectorCase["name"] as? String ?? ""
            var document = base
            for pointer in vectorCase["remove"] as? [String] ?? [] {
                document = Self.editing(document, pointer.split(separator: "/").map(String.init)[...], nil)
            }
            for (pointer, value) in vectorCase["set"] as? [String: Any] ?? [:] {
                document = Self.editing(document, pointer.split(separator: "/").map(String.init)[...], value)
            }
            let project = try ProjectJSON.decode(JSONSerialization.data(withJSONObject: document))
            let digest = ProjectFreshness.digest(project, excludingTurn: paused)
            #expect(digest == vectorCase["digest"] as? String, "\(name)")
        }
    }

    /// A restored snapshot never brings back a live turn: a running turn is stopped unless a session still runs it.
    @Test func aRestoredSnapshotKeepsOnlyTheLiveTurnRunning() throws {
        let vector = try #require(JSONSerialization.jsonObject(with: FixtureLoader.data("fixtures/agent-chat/freshness-cases.json")) as? [String: Any])
        let project = try ProjectJSON.decode(JSONSerialization.data(withJSONObject: try #require(vector["project"])))
        var twoRunning = project
        twoRunning.agentThread?.turns[0].state = .running
        let kept = AgentTurns.recoveringAfterRelaunch(twoRunning, keeping: "t2")
        #expect(kept.agentThread?.turns.map(\.state) == [.stopped, .running])
        #expect(AgentTurns.recoveringAfterRelaunch(twoRunning).agentThread?.turns.map(\.state) == [.stopped, .stopped])
    }

    @Test func numbersTakeOneShortestForm() {
        #expect(ProjectFreshness.canonicalNumber(0) == "0")
        #expect(ProjectFreshness.canonicalNumber(-0.0) == "0")
        #expect(ProjectFreshness.canonicalNumber(9_437_184) == "9437184")
        #expect(ProjectFreshness.canonicalNumber(2.125) == "2.125e0")
        #expect(ProjectFreshness.canonicalNumber(1234.5) == "1.2345e3")
        #expect(ProjectFreshness.canonicalNumber(0.0001) == "1e-4")
        #expect(ProjectFreshness.canonicalNumber(1e-7) == "1e-7")
        #expect(ProjectFreshness.canonicalNumber(-1.5e300) == "-1.5e300")
        #expect(ProjectFreshness.canonicalNumber(1e16) == "1e16")
    }
}
