import Foundation
import Testing
@testable import VoxClipCore

@Suite(.offlineFixtures) struct AgentTurnsTests {
    private static let at = Date(timeIntervalSince1970: 1_795_790_000)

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
        let changedAfterPlan: JSONValue?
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
            if let changed = item.changedAfterPlan {
                let updated = try Self.setting(changed, in: project)
                #expect(throws: AgentTurns.Refusal.stalePlan) { try AgentTurns.undo(updated, plan: plan, confirmed: true) }
                let refreshed = try AgentTurns.planUndo(updated, turnId: item.turnId, changeId: item.changeId)
                #expect(refreshed.requiresConfirmation && refreshed != plan)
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

    /// A stopped row with a kept change and a few steps, as a Resume finds it.
    private static func resumingRow(_ change: AgentChange) -> AgentTurn {
        var turn = AgentTurn(id: "resuming", createdAt: at, request: .init(text: "Tighten the intro"), connector: "claude-code",
                             model: "default", summary: "Tightened the intro", state: .stopped, changes: [change])
        turn.wasKept = true
        turn.steps = [.init(tool: "read_clip", ok: true, digest: "Read the intro", ms: 12)]
        return turn
    }

    @Test func keptCheckpointPressureNeverPrunesAPinnedRow() throws {
        let before = try Self.base()
        let after = try Self.setting(.object(["captions": .object(["styleId": .string("off")])]), in: before)
        let change = try #require(try AgentTurns.change(from: before, to: after, id: "style", label: "Style", undoName: "Style"))
        var project = try AgentTurns.record(Self.resumingRow(change), in: after, threadId: "th-test")
        for index in 1...30 {
            var kept = AgentTurn(id: "kept-\(index)", createdAt: Self.at, request: .init(text: "Edit this"), connector: "claude-code",
                                 model: "default", summary: "Changed the edit", state: .kept, changes: [change])
            kept.wasKept = true
            project = try AgentTurns.record(kept, in: project, threadId: "th-test", pinned: ["resuming"])
        }
        let resuming = try #require(project.agentThread?.turns.first { $0.id == "resuming" })
        #expect(resuming.changes[0].patch == change.patch)
        #expect(resuming.steps.count == 1)
        // The oldest unpinned kept row is pruned instead.
        #expect(project.agentThread?.turns.first { $0.id == "kept-1" }?.changes[0].patch.isEmpty == true)
    }

    /// r16 (decision 6): every decision that settles the thread passes the rows a run holds, so count pressure prunes the
    /// oldest unpinned kept row and never a pinned one: keepChange's redirect to chooseAlternate, chooseAlternate itself and
    /// Claude mode's keepVersions.
    @Test(arguments: ["keepChange", "chooseAlternate", "keepVersions"])
    func aDecisionAtTheKeptCapNeverPrunesAPinnedRow(_ path: String) throws {
        let before = try Self.base()
        let after = try Self.setting(.object(["captions": .object(["styleId": .string("off")])]), in: before)
        let change = try #require(try AgentTurns.change(from: before, to: after, id: "style", label: "Style", undoName: "Style"))
        var project = try AgentTurns.record(Self.resumingRow(change), in: after, threadId: "th-test")
        for index in 1...29 {
            var kept = AgentTurn(id: "kept-\(index)", createdAt: Self.at, request: .init(text: "Edit this"), connector: "claude-code",
                                 model: "default", summary: "Changed the edit", state: .kept, changes: [change])
            kept.wasKept = true
            project = try AgentTurns.record(kept, in: project, threadId: "th-test", pinned: ["resuming"])
        }
        var versioned = change
        versioned.alternates = [.init(id: "A", label: "Version A", patch: change.patch), .init(id: "B", label: "Version B", patch: change.patch)]
        versioned.chosenAlternate = "A"
        let pending = AgentTurn(id: "pending", createdAt: Self.at, request: .init(text: "Try two styles"), connector: "claude-code",
                                model: "default", summary: "Made two styles", state: .pending, changes: [versioned])
        project = try AgentTurns.record(pending, in: project, threadId: "th-test", pinned: ["resuming"])
        #expect(project.agentThread?.turns.first { $0.id == "kept-1" }?.changes[0].patch == change.patch)

        let decided = switch path {
        case "keepChange": try AgentTurns.keepChange(project, turnId: "pending", changeId: "style", pinned: ["resuming"])
        case "chooseAlternate": try AgentTurns.chooseAlternate(project, turnId: "pending", changeId: "style", alternateId: "A", pinned: ["resuming"])
        default: try AgentTurns.keepVersions(project, turnId: "pending", changeId: "style", pinned: ["resuming"])
        }
        let resuming = try #require(decided.agentThread?.turns.first { $0.id == "resuming" })
        #expect(resuming.changes[0].patch == change.patch)
        #expect(resuming.steps.count == 1)
        #expect(decided.agentThread?.turns.first { $0.id == "kept-1" }?.changes[0].patch.isEmpty == true)
    }

    @Test func bytePressureNeverClearsAPinnedRowsStepsOrPatches() throws {
        let before = try Self.base()
        let after = try Self.setting(.object(["captions": .object(["styleId": .string("off")])]), in: before)
        let change = try #require(try AgentTurns.change(from: before, to: after, id: "style", label: "Style", undoName: "Style"))
        var project = try AgentTurns.record(Self.resumingRow(change), in: after, threadId: "th-test")
        let digest = String(repeating: "Checked the pacing of the intro. ", count: 1_200)
        for index in 1...3 {
            var filler = AgentTurn(id: "filler-\(index)", createdAt: Self.at, request: .init(text: "Edit this"), connector: "claude-code",
                                   model: "default", summary: "Changed the edit", state: .kept, changes: [change])
            filler.steps = (0..<24).map { .init(tool: "read_clip", ok: true, digest: "\(index)-\($0) " + digest, ms: 5) }
            project = try AgentTurns.record(filler, in: project, threadId: "th-test", pinned: ["resuming"])
        }
        let resuming = try #require(project.agentThread?.turns.first { $0.id == "resuming" })
        #expect(resuming.steps.count == 1)
        #expect(resuming.changes[0].patch == change.patch)
        #expect(project.agentThread?.turns.first { $0.id == "filler-1" }?.steps.isEmpty == true)
    }

    /// 0.1.0 review A2, A4, B5: an older state put back keeps every receipt, as often as it was filed, and what was bought.
    @Test func anOlderStateKeepsReceiptsAndBoughtOffers() throws {
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        var older = project
        var turn = AgentTurn(id: "t1", createdAt: now, request: .init(text: "Add music"), connector: "claude-code", model: "default", state: .pending)
        turn.offers = [.init(id: "t1-o1", kind: .generateMusic, label: "Generate a track", quoteUSD: "0.20"),
                       .init(id: "t1-o2", kind: .generateMusic, label: "Generate a track", quoteUSD: "0.30")]
        older.agentThread = AgentThread(id: "agent-1", turns: [turn])
        var live = older
        // Two charges of the same amount in the same instant are two charges.
        let receipt = AgentTurn.Event(kind: .bought, undoName: "$0.05", target: "Generate a track", at: now)
        live.agentThread?.turns[0].events = [receipt, receipt]
        live.agentThread?.turns[0].offers[0].state = .bought
        live.agentThread?.turns[0].offers[0].assetId = "music-0123456789ab"

        let kept = AgentTurns.keepingPurchases(of: live, in: older, placed: false)
        #expect(AgentTurns.spentUSD(in: kept) == Decimal(string: "0.10"))
        #expect(kept.agentThread?.turns[0].offers == live.agentThread?.turns[0].offers)
        #expect(AgentTurns.keepingPurchases(of: live, in: kept, placed: true) == kept, "nothing is kept twice")
        #expect(AgentTurns.owedReceipts(from: kept, to: live).isEmpty)

        // A state from before the chat keeps the charges on a receipt row, in the chat's own thread.
        let bare = AgentTurns.keepingPurchases(of: live, in: project, placed: true)
        #expect(bare.agentThread?.id == "agent-1" && AgentTurns.spentUSD(in: bare) == Decimal(string: "0.10"))
        var other = older
        other.id = UUID().uuidString.lowercased()
        #expect(AgentTurns.keepingPurchases(of: live, in: other, placed: true) == other, "never another project's purchases")
    }

    /// 0.1.0 review R2: a receipt is the same one as its saved copy, whose time is in whole milliseconds. A repeat that
    /// happened still counts, and so does a charge a millisecond later.
    @Test(arguments: [1_798_000_000.123, 1_798_000_000.123_456_7, 1_798_000_000.999_9]) func aSavedReceiptIsTheSameReceipt(seconds: Double) throws {
        var live = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let now = Date(timeIntervalSince1970: seconds)
        var turn = AgentTurn(id: "t1", createdAt: now, request: .init(text: "Save this"), connector: "claude-code", model: "default", state: .kept)
        turn.completedAt = now
        let receipt = AgentTurn.Event(kind: .bought, undoName: "$0.05", target: "Save as skill", at: now)
        turn.events = [receipt, receipt]
        live.agentThread = AgentThread(id: "agent-1", turns: [turn])
        let saved = try ProjectJSON.decode(ProjectJSON.encode(live))
        for (one, other) in [(live, saved), (saved, live)] {
            #expect(AgentTurns.owedReceipts(from: one, to: other).isEmpty)
            #expect(AgentTurns.keepingPurchases(of: one, in: other, placed: false) == other)
        }
        var once = saved
        once.agentThread?.turns[0].events.removeLast()
        #expect(AgentTurns.owedReceipts(from: live, to: once).count == 1)
        #expect(AgentTurns.spentUSD(in: AgentTurns.keepingPurchases(of: live, in: once, placed: false)) == Decimal(string: "0.10"))
        var later = receipt
        later.at = now.addingTimeInterval(0.001)
        #expect(later != receipt)
    }

    /// One voice take's charges read as one purchase, also after a save; two purchases with the same label stay two.
    @Test func aPurchaseChargedInPartsReadsAsOne() throws {
        let start = Date(timeIntervalSince1970: 1_790_000_000.123456)
        var turn = AgentTurn(id: "t1", createdAt: start, request: .init(text: "Two hooks"), connector: "claude-code", model: "default", state: .pending)
        func bought(_ usd: String, _ start: Date, _ index: Int) -> AgentTurn.Event {
            .init(kind: .bought, undoName: "$" + usd, target: "Revoice in Rewrite", at: AgentTurns.receiptTime(start, charge: index))
        }
        turn.events = [bought("0.03", start, 0), .init(kind: .hand, undoName: "Correct spelling", target: "Clip 1", at: start),
                       bought("0.02", start, 1), bought("0.02", start, 2),
                       bought("0.04", start.addingTimeInterval(5), 0), bought("0.01", start.addingTimeInterval(5), 1)]
        let saved = try ProjectJSON.decoder().decode(AgentTurn.self, from: ProjectJSON.encoder().encode(turn))
        for item in [turn, saved] {
            #expect(item.purchaseReceipts(at: 0) == [0, 2, 3] && item.purchaseReceipts(at: 3) == [0, 2, 3])
            #expect(item.purchaseReceipts(at: 4) == [4, 5] && item.purchaseReceipts(at: 5) == [4, 5])
            #expect(item.purchaseReceipts(at: 1).isEmpty)
        }
    }

    /// Replays the shared receipt-eviction vector (#112): count eviction never evicts a row that holds a purchase.
    @Test func countEvictionNeverEvictsARowThatHoldsAPurchase() throws {
        struct Row: Decodable { let id: String; let bought: Bool? }
        struct Case: Decodable { let name: String; let rows: [Row]; let append: String; let evicted: [String]?; let kept: [String]?; let refused: Bool? }
        struct Vector: Decodable { let boughtUndoName: String; let cases: [Case] }
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/agent-chat/receipt-eviction.json")
        #expect(vector.cases.count >= 3)
        for testCase in vector.cases {
            func turn(_ id: String, _ state: AgentTurn.State) -> AgentTurn {
                var turn = AgentTurn(id: id, createdAt: Self.at, request: .init(text: "Tighten \(id)"), connector: "claude-code",
                                     model: "default", summary: "Done", state: state)
                if state == .kept { turn.completedAt = Self.at }
                return turn
            }
            var turns: [AgentTurn] = testCase.rows.map { row in
                var kept = turn(row.id, .kept)
                if row.bought == true { kept.events = [.init(kind: .bought, undoName: vector.boughtUndoName, target: "music", at: Self.at)] }
                return kept
            }
            let fill: Int = AgentThreadWire.maxTurns - turns.count
            turns += (0..<fill).map { turn("queued-\($0)", .queued) }
            var project = try Self.base()
            project.agentThread = AgentThread(id: "th-test", turns: turns)
            let next = turn(testCase.append, .queued)
            if testCase.refused == true {
                #expect(throws: AgentTurns.Refusal.threadFull, "\(testCase.name)") {
                    try AgentTurns.record(next, in: project, threadId: "th-test")
                }
                continue
            }
            let saved = try AgentTurns.record(next, in: project, threadId: "th-test")
            let ids = Set(saved.agentThread?.turns.map(\.id) ?? [])
            for id in testCase.evicted ?? [] { #expect(!ids.contains(id), "\(testCase.name): \(id) should be evicted") }
            for id in testCase.kept ?? [] { #expect(ids.contains(id), "\(testCase.name): \(id) should stay") }
            let bought = saved.agentThread?.turns.flatMap(\.events).filter { $0.kind == .bought }.count ?? 0
            #expect(bought == testCase.rows.filter { $0.bought == true }.count, "\(testCase.name): purchases kept")
        }
    }

    /// Replays the shared receipt-room cases (#112): a priced action needs somewhere durable for its receipt.
    @Test func aPricedActionNeedsSomewhereDurableForItsReceipt() throws {
        struct Case: Decodable { let name: String; let history: Int; let queued: Int; let expect: Bool }
        struct Vector: Decodable { let receiptRoom: [Case] }
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/agent-chat/receipt-eviction.json")
        #expect(vector.receiptRoom.count >= 3)
        for testCase in vector.receiptRoom {
            func turn(_ id: String, _ state: AgentTurn.State) -> AgentTurn {
                AgentTurn(id: id, createdAt: Self.at, request: .init(text: "Tighten \(id)"), connector: "claude-code", model: "default", state: state)
            }
            var project = try Self.base()
            project.agentThread = AgentThread(id: "th-test", turns: (0..<testCase.history).map { turn("kept-\($0)", .kept) }
                + (0..<testCase.queued).map { turn("queued-\($0)", .queued) })
            #expect(AgentTurns.hasReceiptRoom(project) == testCase.expect, "\(testCase.name)")
        }
    }

    /// Replays the shared settle-unsaved vector (#112): no saved row is left running without a live run.
    @Test func aTurnThatEndedWithoutASavedTerminalStateSettles() throws {
        struct Row: Decodable { let state: String; let bought: Bool?; let step: Bool?; let fillsThread: Bool?; let pinned: Bool? }
        struct Case: Decodable { let name: String; let row: Row; let stopped: Bool; let expect: String?; let completedAt: Bool? }
        struct Vector: Decodable { let boughtUndoName: String; let cases: [Case] }
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/agent-chat/settle-unsaved.json")
        #expect(vector.cases.count >= 6)
        for testCase in vector.cases {
            var turn = AgentTurn(id: "row", createdAt: Self.at, request: .init(text: "Tighten clip one"), connector: "claude-code",
                                 model: "default", state: try #require(AgentTurn.State(rawValue: testCase.row.state)))
            if testCase.row.bought == true { turn.events = [.init(kind: .bought, undoName: vector.boughtUndoName, target: "music", at: Self.at)] }
            if testCase.row.step == true { turn.steps = [.init(tool: "read_clip", ok: true, digest: "Read clip one", ms: 5)] }
            var project = try Self.base()
            project.agentThread = AgentThread(id: "th-test", turns: [turn])
            if testCase.row.fillsThread == true {
                // The thread fills to a few bytes under its limit: a state change fits, the time it ended doesn't.
                for _ in 0..<3 {
                    let size = try AgentThreadWire.size(try #require(project.agentThread))
                    let padding = String(repeating: "a", count: max(0, AgentThreadWire.maxBytes - 8 - size))
                    turn.steps = [.init(tool: "read_clip", ok: true, digest: (turn.steps.first?.digest ?? "") + padding, ms: 5)]
                    project.agentThread = AgentThread(id: "th-test", turns: [turn])
                }
                #expect(try AgentThreadWire.size(try #require(project.agentThread)) == AgentThreadWire.maxBytes - 8, "\(testCase.name): fill")
            }
            // A live run's row is pinned: settling may not strip it to make room.
            let settled = try AgentTurns.settleUnsaved(project, turnId: "row", stopped: testCase.stopped, at: Self.at,
                                                       pinned: testCase.row.pinned == true ? ["row"] : [])
            let row = settled.agentThread?.turns.first { $0.id == "row" }
            #expect(row.map { $0.steps.count } ?? 0 == (testCase.row.step == true ? 1 : 0), "\(testCase.name): steps")
            #expect(row?.state.rawValue == testCase.expect, "\(testCase.name)")
            if let ended = testCase.completedAt { #expect((row?.completedAt != nil) == ended, "\(testCase.name): completedAt") }
            #expect(row.map { $0.events.count } ?? 0 == (testCase.row.bought == true ? 1 : 0), "\(testCase.name): purchase")
        }
    }

    @Test func aThreadThatFitsOnlyByStrippingAPinnedRowRefusesTheSave() throws {
        let before = try Self.base()
        let after = try Self.setting(.object(["captions": .object(["styleId": .string("off")])]), in: before)
        let change = try #require(try AgentTurns.change(from: before, to: after, id: "style", label: "Style", undoName: "Style"))
        var resuming = Self.resumingRow(change)
        let digest = String(repeating: "Checked the pacing of the intro. ", count: 3_000)
        resuming.steps = (0..<24).map { .init(tool: "read_clip", ok: true, digest: "\($0) " + digest, ms: 5) }
        var project = after
        project.agentThread = AgentThread(id: "th-test", turns: [resuming])
        let next = AgentTurn(id: "next", createdAt: Self.at, request: .init(text: "Edit this"), connector: "claude-code",
                             model: "default", summary: "Changed the edit", state: .kept, changes: [change])

        #expect(throws: AgentTurns.Refusal.threadFull) {
            try AgentTurns.record(next, in: project, threadId: "th-test", pinned: ["resuming"])
        }
        let unpinned = try AgentTurns.record(next, in: project, threadId: "th-test")
        #expect(unpinned.agentThread?.turns.first { $0.id == "resuming" }?.steps.isEmpty == true)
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

    @Test func aHandEditGoesOnTheLatestHistoryRowAndSurvivesRemovingAQueuedRequest() throws {
        let basis = try Self.base()
        let first = try Self.setting(.object(["captions": .object(["styleId": .string("off")])]), in: basis)
        let change = try #require(try AgentTurns.change(from: basis, to: first, id: "first", label: "Style", undoName: "Style"))
        let proposed = AgentTurn(id: "t1", createdAt: Self.at, request: .init(text: "Edit this"), connector: "claude-code",
                                 model: "default", summary: "Changed the edit", state: .running, changes: [change])
        let queued = AgentTurn(id: "t2", createdAt: Self.at, request: .init(text: "Tighten clip two"), connector: "claude-code",
                               model: "default", state: .queued)
        var project = try AgentTurns.record(proposed, in: first, threadId: "th-test")
        project = try AgentTurns.record(queued, in: project, threadId: "th-test")
        let edited = try Self.setting(.object(["captions": .object(["styleId": .string("vox-bold")])]), in: project)

        let hand = try AgentTurns.logHandEdit(from: project, to: edited, undoName: "Hand style", target: "Captions", at: Self.at)
        #expect(hand.agentThread?.turns.first { $0.id == "t1" }?.events.map(\.undoName) == ["Hand style"])
        #expect(hand.agentThread?.turns.first { $0.id == "t2" }?.events.isEmpty == true)

        let removed = try AgentTurns.removeQueued(hand, turnId: "t2")
        #expect(removed.agentThread?.turns.map(\.id) == ["t1"])
        #expect(removed.agentThread?.turns.first?.events.contains { $0.kind == .hand && $0.undoName == "Hand style" } == true)
    }

    @Test func redoOfTheOnlyRegionalEditAfterUndoSavesV10() throws {
        let before = try Self.base()
        var after = before
        after.motionCues = [MotionCue(id: "motion", clipID: "clip-2f1c", sourceStart: 6.5, sourceEnd: 7.5,
                                      keyframes: [MotionKeyframe(progress: 0), MotionKeyframe(progress: 1, scale: 1.2)],
                                      region: .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))]
        let change = try #require(try AgentTurns.change(from: before, to: after, id: "change", label: "Punch in", undoName: "Edit clip"))
        let recorded = try Self.record("t1", [change], in: after)
        // Undo leaves no v10 field; Redo brings the region back in memory, and only the writer picks the version. The Undo
        // records no decidedAt here, which is a v10 field of its own (#113).
        let undone = try AgentTurns.undo(recorded, plan: AgentTurns.planUndo(recorded, turnId: "t1", changeId: "change"), at: nil)
        #expect(try ProjectJSON.decode(ProjectJSON.encode(undone)).schemaVersion == 8)
        let redone = try AgentTurns.redo(undone, turnId: "t1", changeId: "change")
        #expect(redone.motionCues.first?.region != nil)
        #expect(try ProjectJSON.decode(ProjectJSON.encode(redone)).schemaVersion == 10)
    }

    /// #114 round 7: a restored snapshot or a loaded file never brings back a live turn. A running turn is stopped unless a
    /// session still runs it. Parallel runs (#112) keep every turn the session runs.
    @Test func aRestoredSnapshotKeepsOnlyTheLiveTurnsRunning() throws {
        var project = try Self.record("t2", [], in: Self.record("t1", [], in: Self.base()))
        for index in project.agentThread?.turns.indices ?? 0..<0 { project.agentThread?.turns[index].state = .running }
        let kept = AgentTurns.recoveringAfterRelaunch(project, keeping: ["t2"])
        #expect(kept.agentThread?.turns.map(\.state) == [.stopped, .running])
        let both = AgentTurns.recoveringAfterRelaunch(project, keeping: ["t1", "t2"])
        #expect(both.agentThread?.turns.map(\.state) == [.running, .running])
        #expect(AgentTurns.recoveringAfterRelaunch(project).agentThread?.turns.map(\.state) == [.stopped, .stopped])
    }

    /// MERGE4: Undo replaces the snapshot's queued rows with the chat's queue. A legacy queued row that held a receipt and
    /// is not in that queue still counts toward spent, on a history row.
    @Test func replacingQueuedRowsKeepsADroppedLegacyReceipt() throws {
        var project = try Self.base()
        var history = AgentTurn(id: "h1", createdAt: Self.at, request: .init(text: "Kept."), connector: "claude-code", model: "default",
                                summary: "Kept.", state: .kept)
        history.completedAt = Self.at
        var queued = AgentTurn(id: "q-legacy", createdAt: Self.at, request: .init(text: "Keep the beat."), connector: "claude-code",
                               model: "default", state: .queued)
        queued.events = [.init(kind: .bought, undoName: "$1.25", target: "music", at: Self.at)]
        project.agentThread = AgentThread(id: "th-test", turns: [history, queued])
        let replaced = AgentTurns.replacingQueuedRows(project, with: [], thread: project.agentThread)
        #expect(AgentTurns.spentUSD(in: replaced) == Decimal(string: "1.25", locale: Locale(identifier: "en_US_POSIX")))
        #expect(replaced.agentThread?.turns.contains { $0.state == .queued } != true)
        #expect(replaced.agentThread?.turns.contains { $0.state != .queued && $0.events.contains(queued.events[0]) } == true)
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
