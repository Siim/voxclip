import Foundation
import Testing
@testable import VoxClipCore

@Suite(.offlineFixtures) struct AgentTurnsTests {
    private static let at = Date(timeIntervalSince1970: 1_795_790_000)

    private struct EvictedSpendCases: Decodable {
        struct Eviction: Decodable {
            let boughtUndoNames: [String]
            let freeTurns: Int
            let newTurns: Int
            let evictedSpend: String
            let spentUSD: String
        }
        struct Reopen: Decodable {
            let project: String
            let evictedSpend: String
            let spentUSD: String
            let schemaVersion: Int
        }
        let eviction: Eviction
        let reopen: Reopen
        let invalidEvictedSpend: [String]
    }

    private static func usd(_ text: String) -> Decimal { Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) ?? -1 }

    @Test func evictingPaidTurnsKeepsTheirSpendInTheThread() throws {
        let vector = try FixtureLoader.decode(EvictedSpendCases.self, at: "fixtures/agent-chat/evicted-spend-cases.json").eviction
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/agent-chat/pending-turn.voxclip"))
        let threadID = try #require(project.agentThread?.id)
        func turn(_ id: String, events: [AgentTurn.Event] = []) -> AgentTurn {
            AgentTurn(id: id, createdAt: Self.at, request: .init(text: id), connector: "anthropic", model: "claude-sonnet-5-5",
                      summary: "Done.", state: .kept, events: events)
        }
        var thread = AgentThread(id: threadID)
        for (index, name) in vector.boughtUndoNames.enumerated() {
            thread.turns.append(turn("paid-\(index)", events: [.init(kind: .bought, undoName: name, target: "Chat reply", at: Self.at)]))
        }
        for index in 0..<vector.freeTurns { thread.turns.append(turn("free-\(index)")) }
        project.agentThread = thread
        for index in 0..<vector.newTurns { project = try AgentTurns.record(turn("new-\(index)"), in: project, threadId: threadID) }

        let saved = try #require(project.agentThread)
        #expect(saved.turns.count == 200)
        #expect(!saved.turns.contains { $0.id.hasPrefix("paid-") })
        #expect(saved.evictedSpend == vector.evictedSpend)
        #expect(AgentSpend.spentUSD(in: project) == Self.usd(vector.spentUSD))
        let raw = try JSONDecoder().decode(JSONValue.self, from: ProjectJSON.encode(project))
        #expect(raw[ai: "schemaVersion"] == .number(10))
        #expect(raw[ai: "agentThread"][ai: "evictedSpend"] == .string(vector.evictedSpend))
    }

    @Test func reopenedProjectCountsEvictedSpendAndGatesItAtVersionTen() throws {
        let vectors = try FixtureLoader.decode(EvictedSpendCases.self, at: "fixtures/agent-chat/evicted-spend-cases.json")
        let data = try FixtureLoader.data(vectors.reopen.project)
        let project = try ProjectJSON.decode(data)
        #expect(project.agentThread?.evictedSpend == vectors.reopen.evictedSpend)
        #expect(AgentSpend.spentUSD(in: project) == Self.usd(vectors.reopen.spentUSD))
        let raw = try JSONDecoder().decode(JSONValue.self, from: ProjectJSON.encode(project))
        #expect(raw[ai: "schemaVersion"] == .number(Double(vectors.reopen.schemaVersion)))

        let source = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var older = source
        older["schemaVersion"] = 8
        #expect(throws: (any Error).self) { try ProjectJSON.decode(JSONSerialization.data(withJSONObject: older)) }
        for invalid in vectors.invalidEvictedSpend {
            var document = source
            var thread = try #require(document["agentThread"] as? [String: Any])
            thread["evictedSpend"] = invalid
            document["agentThread"] = thread
            #expect(throws: (any Error).self, "\(invalid)") { try ProjectJSON.decode(JSONSerialization.data(withJSONObject: document)) }
        }
    }

    @Test func reviewFieldsSurviveProjectRoundTrip() throws {
        struct Vector: Decodable {
            let name: String
            let state: String
            let fields: [String: StringOrNumber]
        }
        struct StringOrNumber: Decodable {
            let value: JSONValue
            init(from decoder: Decoder) throws { value = try JSONValue(from: decoder) }
        }
        let vectors = try FixtureLoader.decode([Vector].self, at: "fixtures/agent-chat/review-wire-cases.json")
        let data = try FixtureLoader.data("fixtures/agent-chat/pending-turn.voxclip")
        let source = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for vector in vectors {
            var document = source
            var thread = try #require(document["agentThread"] as? [String: Any])
            var turns = try #require(thread["turns"] as? [[String: Any]])
            var changes = try #require(turns[0]["changes"] as? [[String: Any]])
            for (key, entry) in vector.fields {
                changes[0][key] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry.value), options: .fragmentsAllowed)
            }
            turns[0]["state"] = vector.state
            turns[0]["changes"] = changes
            thread["turns"] = turns
            document["agentThread"] = thread
            let project = try ProjectJSON.decode(JSONSerialization.data(withJSONObject: document))
            let saved = try JSONDecoder().decode(JSONValue.self, from: ProjectJSON.encode(project))
            let change = saved[ai: "agentThread"][ai: "turns"].aiArray.first?[ai: "changes"].aiArray.first
            for (key, entry) in vector.fields {
                #expect(change?[ai: key] == entry.value, "\(vector.name): \(key)")
            }
        }
    }

    private struct PatchCase: Decodable {
        let name: String
        let before: JSONValue?
        let after: JSONValue
        let patch: [AgentPatch]
    }

    private struct UndoCase: Decodable {
        struct Turn: Decodable {
            struct Edit: Decodable { let id: String; let set: JSONValue }
            struct Hand: Decodable { let set: JSONValue; let target: String }
            let id: String
            let changes: [Edit]
            let hand: Hand?
        }
        let name: String
        let turns: [Turn]
        let unlogged: JSONValue?
        let turnId: String
        let changeId: String?
        let redo: Bool?
        let dependants: [String]
        let conflicts: [String]?
        let states: [AgentTurn.State]
        let expected: JSONValue
    }

    @Test func sharedPatchCases() throws {
        let cases = try FixtureLoader.decode([PatchCase].self, at: "fixtures/agent-chat/patch-cases.json")
        let base = try Self.base()
        for item in cases {
            let before = try item.before.map { try Self.setting($0, in: base) } ?? base
            let after = try Self.setting(item.after, in: before)
            let change = try AgentTurns.change(from: before, to: after, id: "change", label: item.name, undoName: "Edit clip")
            #expect(change?.patch ?? [] == item.patch, "\(item.name)")
            guard let change else { continue }
            let recorded = try Self.record("t1", [change], in: after)
            let undone = try AgentTurns.undo(recorded, plan: AgentTurns.planUndo(recorded, turnId: "t1", changeId: "change"))
            #expect(try Self.editingBytes(undone) == Self.editingBytes(before), "\(item.name)")
            #expect(try Self.editingBytes(AgentTurns.redo(undone, turnId: "t1", changeId: "change")) == Self.editingBytes(after), "\(item.name)")
        }
    }

    @Test func sharedUndoCases() throws {
        let cases = try FixtureLoader.decode([UndoCase].self, at: "fixtures/agent-chat/undo-cases.json")
        let base = try Self.base()
        for item in cases {
            var project = base
            for turn in item.turns {
                var changes: [AgentChange] = []
                for edit in turn.changes {
                    let after = try Self.setting(edit.set, in: project)
                    changes.append(try #require(try AgentTurns.change(from: project, to: after, id: edit.id, label: edit.id, undoName: edit.id)))
                    project = after
                }
                project = try Self.record(turn.id, changes, in: project)
                if let hand = turn.hand {
                    project = try AgentTurns.logHandEdit(from: project, to: Self.setting(hand.set, in: project), undoName: "Hand edit", target: hand.target, at: Self.at)
                }
            }
            if let unlogged = item.unlogged { project = try Self.setting(unlogged, in: project) }
            let data = try ProjectJSON.encode(project)
            project = try ProjectJSON.decode(data)
            #expect(try ProjectJSON.encode(project) == data, "\(item.name)")
            let plan = try AgentTurns.planUndo(project, turnId: item.turnId, changeId: item.changeId)
            #expect(plan.dependants.compactMap { $0.changeId ?? $0.target } == item.dependants, "\(item.name)")
            #expect(plan.conflictingPaths == item.conflicts ?? [], "\(item.name)")
            if !item.dependants.isEmpty || !(item.conflicts ?? []).isEmpty {
                #expect(throws: AgentTurns.Refusal.confirmationRequired) { try AgentTurns.undo(project, plan: plan) }
            }
            let undone = try AgentTurns.undo(project, plan: plan, confirmed: plan.requiresConfirmation)
            #expect(undone.agentThread?.turns.map(\.state) == item.states, "\(item.name)")
            #expect(undone.agentThread?.turns.allSatisfy { $0.events.isEmpty } == true, "\(item.name)")
            #expect(try Self.editingBytes(undone) == Self.editingBytes(Self.setting(item.expected, in: base)), "\(item.name)")
            if item.redo == true, let changeId = item.changeId {
                let redone = try AgentTurns.redo(undone, turnId: item.turnId, changeId: changeId)
                #expect(try ProjectJSON.encode(redone) == data, "\(item.name)")
            }
        }
    }

    @Test func revisionRetainsTheOriginalBeforeValueAndKeepDoesNotEdit() throws {
        let base = try Self.base()
        let first = try Self.setting(.object(["captions": .object(["styleId": .string("off")])]), in: base)
        let later = try Self.setting(.object(["captions": .object(["styleId": .string("vox-bold")])]), in: first)
        let change = try #require(try AgentTurns.change(from: base, to: first, id: "style", label: "Style", undoName: "Style"))
        let pending = try Self.record("t1", [change], in: first)
        var proposed = later
        proposed.agentThread = pending.agentThread
        let revised = try AgentTurns.revise(pending, proposed: proposed, turnId: "t1", revisionId: "follow-up", changeId: "style", label: "Style", undoName: "Style")
        #expect(revised.agentThread?.turns.map(\.revisionOf) == ["follow-up"])
        let kept = try AgentTurns.keepAll(revised)
        #expect(kept.agentThread?.turns.map(\.state) == [.kept])
        #expect(try Self.editingBytes(kept) == Self.editingBytes(revised))
        #expect(throws: AgentTurns.Refusal.notPending) {
            try AgentTurns.revise(kept, proposed: proposed, turnId: "t1", revisionId: "another", changeId: "style", label: "Style", undoName: "Style")
        }
        let undone = try AgentTurns.undo(kept, plan: AgentTurns.planUndo(kept, turnId: "t1"))
        #expect(try Self.editingBytes(undone) == Self.editingBytes(base))
    }

    @Test func keepPrunesTheThirtyFirstKeptCheckpointButNeverAPendingOne() throws {
        let before = try Self.base()
        let after = try Self.setting(.object(["captions": .object(["styleId": .string("off")])]), in: before)
        let change = try #require(try AgentTurns.change(from: before, to: after, id: "style", label: "Style", undoName: "Style"))
        var project = try Self.record("pending", [change], in: after)
        for index in 1...31 { project = try AgentTurns.keep(Self.record("kept-\(index)", [change], in: project), turnId: "kept-\(index)") }
        #expect(project.agentThread?.turns[0].changes[0].patch == change.patch)
        #expect(project.agentThread?.turns[1].changes[0].patch.isEmpty == true)
        #expect(project.agentThread?.turns[1].summary == "Changed the edit")
        #expect(project.agentThread?.turns[2].changes[0].patch == change.patch)
        #expect(throws: AgentTurns.Refusal.unavailable(AgentTurns.prunedReason)) { try AgentTurns.planUndo(project, turnId: "kept-1") }
    }

    @Test func queuedSnapshotNeverReplacesAStartedTurn() throws {
        let queued = AgentTurn(id: "t1", createdAt: Self.at, request: .init(text: "Edit this"), connector: "claude-code",
                               model: "default", state: .queued)
        let saved = try AgentTurns.record(queued, in: Self.base(), threadId: "th-test")
        var running = queued
        running.state = .running
        let started = try AgentTurns.record(running, in: saved, threadId: "th-test")

        #expect(throws: AgentTurns.Refusal.notPending) { try AgentTurns.record(queued, in: started, threadId: "th-test") }
        #expect(started.agentThread?.turns.map(\.state) == [.running])
    }

    @Test func removeUnstartedDropsOnlyATurnThatDidNothing() throws {
        let basis = try Self.base()
        let edited = try Self.setting(.object(["captions": .object(["styleId": .string("off")])]), in: basis)
        let change = try #require(try AgentTurns.change(from: basis, to: edited, id: "style", label: "Style", undoName: "Style"))
        let empty = AgentTurn(id: "t1", createdAt: Self.at, request: .init(text: "Edit this"), connector: "claude-code",
                              model: "default", state: .running)
        let working = AgentTurn(id: "t2", createdAt: Self.at, request: .init(text: "Edit this"), connector: "claude-code",
                                model: "default", summary: "Changed the edit", state: .running, changes: [change])
        var project = try AgentTurns.record(empty, in: edited, threadId: "th-test")
        project = try AgentTurns.record(working, in: project, threadId: "th-test")

        let removed = try AgentTurns.removeUnstarted(project, turnId: "t1")
        #expect(removed.agentThread?.turns.map(\.id) == ["t2"])
        #expect(try AgentTurns.removeUnstarted(removed, turnId: "t2") == removed)
    }

    @Test func undoSecondProposalKeepsAnEarlierHandEditInTheSameTurn() throws {
        let basis = try Self.base()
        let first = try Self.setting(.object(["captions": .object(["styleId": .string("off")])]), in: basis)
        let firstChange = try #require(try AgentTurns.change(from: basis, to: first, id: "first", label: "Style", undoName: "Style"))
        let turn = AgentTurn(id: "t1", createdAt: Self.at, request: .init(text: "Edit this"), connector: "claude-code", model: "default",
                             summary: "Changed the edit", state: .running, changes: [firstChange])
        let running = try AgentTurns.record(turn, in: first, threadId: "th-test")
        let edited = try Self.setting(.object(["captions": .object(["styleId": .string("vox-bold")])]), in: running)
        let hand = try AgentTurns.logHandEdit(from: running, to: edited, undoName: "Hand style", target: "Captions", at: Self.at)
        let second = try Self.setting(.object(["captions": .object(["styleId": .string("vox-highlight")])]), in: hand)
        let secondChange = try #require(try AgentTurns.change(from: hand, to: second, id: "second", label: "Style again", undoName: "Style again"))
        var updated = try #require(hand.agentThread?.turns.first)
        updated.changes.append(secondChange)
        updated.state = .pending
        let pending = try AgentTurns.record(updated, in: second, threadId: "th-test")
        let reopened = try ProjectJSON.decode(ProjectJSON.encode(pending))

        let plan = try AgentTurns.planUndo(reopened, turnId: "t1", changeId: secondChange.id)
        try #require(!plan.requiresConfirmation)
        let undone = try AgentTurns.undo(reopened, plan: plan)
        #expect(try Self.editingBytes(hand) == Self.editingBytes(undone))
        #expect(undone.agentThread?.turns.first?.events.contains { $0.kind == .hand && $0.undoName == "Hand style" } == true)
    }

    private static func record(_ id: String, _ changes: [AgentChange], in project: Project) throws -> Project {
        try AgentTurns.record(.init(id: id, createdAt: at, request: .init(text: "Edit this"), connector: "claude-code", model: "default",
                                    summary: "Changed the edit", state: .pending, changes: changes), in: project, threadId: "th-test")
    }

    private static func base() throws -> Project {
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        project.agentThread = AgentThread(id: "th-test")
        return try ProjectJSON.decode(ProjectJSON.encode(project))
    }

    private static func editingBytes(_ project: Project) throws -> Data {
        var copy = project
        copy.agentThread?.turns = []
        return try ProjectJSON.encode(copy)
    }

    private static func setting(_ changes: JSONValue, in project: Project) throws -> Project {
        func merge(_ before: JSONValue?, _ after: JSONValue) -> JSONValue {
            guard case .object(let overrides) = after, case .object(var result) = before else { return after }
            for (key, value) in overrides { result[key] = merge(result[key], value) }
            return .object(result)
        }
        let document = try ProjectJSON.decoder().decode(JSONValue.self, from: ProjectJSON.encode(project))
        return try ProjectJSON.decode(ProjectJSON.encoder().encode(merge(document, changes)))
    }
}
