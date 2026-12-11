import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

@Suite(.offlineFixtures) @MainActor struct AgentChatReviewTests {
    private struct Replay: Decodable {
        let project: JSONValue
        let request: String
        let reason: String
        let replies: [JSONValue]
        let questionReplies: [JSONValue]
        let revisionReply: JSONValue
        let aimedRevisionReply: JSONValue
        let revisionRangeReply: JSONValue
        let revisionCreatedRangeSetup: JSONValue
        let keepClipReplies: [JSONValue]
        let undoKeptReplies: [JSONValue]
        let undoKeptRangeReplies: [JSONValue]
        let undoLaterKeptRangeReplies: [JSONValue]
    }

    private struct PartsReplay: Decodable {
        struct Case: Decodable {
            let checks: [String?]
            let replies: [JSONValue]
            let setupStory: Bool?
            let restoredStarts: [String]?
        }

        struct Revision: Decodable {
            let setup: [JSONValue]
            let reply: JSONValue
            let check: String
            let version: Int
            let starts: [String]
        }

        let project: JSONValue
        let request: String
        let storyReply: JSONValue
        let checkedStoryReply: JSONValue
        let doubleCheckedStretchReply: JSONValue
        let reorderedRevision: Revision
        let cases: [Case]
    }

    @Test(arguments: [0, 1, 2, 3, 4, 5]) func checkedPartsKeepTheirOwnRows(index: Int) async throws {
        let replay = try FixtureLoader.decode(PartsReplay.self, at: "fixtures/agent-chat/replays/review-parts.json")
        let entry = replay.cases[index]
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let replies = entry.setupStory == true ? [replay.storyReply] + entry.replies : entry.replies
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: replies), model: "fixture")
        if entry.setupStory == true { await session.send(.init(text: "Set up the story.")) }
        await session.send(.init(text: replay.request))

        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        let turn = try #require(saved.agentThread?.turns.last)
        try #require(turn.steps.first?.ok == true, "\(turn.steps.map(\.digest))")
        #expect(turn.changes.map(\.check) == entry.checks)
        let postUndo: Project
        if let flagged = turn.changes.first(where: { $0.check != nil }) {
            postUndo = try AgentTurns.undo(saved, plan: AgentTurns.planUndo(saved, turnId: turn.id, changeId: flagged.id))
        } else {
            postUndo = saved
        }
        #expect(postUndo.edits.clips.first?.playParts.map(\.startWordId) == (entry.restoredStarts ?? ["w1", "w9", "w13"]))
    }

    @Test(arguments: ["story", "stretch"]) func checkedCreationKeepsDistinctReasons(kind: String) async throws {
        let replay = try FixtureLoader.decode(PartsReplay.self, at: "fixtures/agent-chat/replays/review-parts.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let reply = kind == "story" ? replay.checkedStoryReply : replay.doubleCheckedStretchReply
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: [reply]), model: "fixture")
        await session.send(.init(text: replay.request))

        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        let turn = try #require(saved.agentThread?.turns.last)
        if kind == "stretch" {
            #expect(turn.steps.first?.ok == false)
            #expect(saved.edits.clips.map(\.id) == ["clip-main"])
            return
        }
        let created = try #require(saved.edits.clips.first { $0.id != "clip-main" })
        let creation = try #require(turn.changes.first)
        #expect(creation.patch.contains { $0.path == "/edits/clips[id=\(created.id)]" && $0.beforeMissing == true })
        #expect(turn.changes.map(\.check) == ["Does this story belong?", "Check the opening.", "Check the ending."])
        #expect(turn.changes.map { turn.reviewState(for: $0) } == [.needsYou, .needsYou, .needsYou])
    }

    @Test func aFlagDoesNotClaimTheSafeEditBesideIt() async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/review-decisions.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: replay.replies), model: "fixture")

        await session.send(.init(text: replay.request))

        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        let turn = try #require(saved.agentThread?.turns.last)
        try #require(turn.steps.first?.ok == true, "\(turn.steps.map(\.digest))")
        #expect(turn.changes.map { turn.reviewState(for: $0) } == [.applied, .needsYou])
        #expect(turn.changes.map(\.check) == [nil, replay.reason])
        #expect(turn.changes.map(\.reviewVersion) == [1, 1])
        #expect(saved.edits.clips.first?.title == "The paper desk")
        #expect(saved.edits.cutWordIds.contains("w3"))
    }

    @Test(arguments: [false, true]) func reviewGuidanceDependsOnWhetherClaudeRunsAlone(claude: Bool) async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/review-decisions.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let connector = ScriptedConnector(replies: replay.questionReplies)
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: connector, model: "fixture", defaultMode: claude ? .claude : .propose)

        await session.send(.init(text: replay.request))

        let request = try #require(await connector.requests.first)
        #expect(request.instruction.contains(claude ? "likely mistakes only" : "taste calls on story and openings"))
        let turn = try #require(session.project.agentThread?.turns.last)
        if claude {
            #expect(session.status == .finished)
            #expect(turn.changes.last?.check == replay.reason)
            #expect(!turn.changes.contains { turn.reviewState(for: $0) == .needsYou })
        } else {
            guard case .question(let question) = session.status else { Issue.record("Expected a waiting question"); return }
            #expect(question.text == "Music under the whole clip?")
            #expect(turn.changes.contains { turn.reviewState(for: $0) == .needsYou })
        }
    }

    @Test func contextShowsWhatChanged() throws {
        struct Vector: Decodable { let patch: AgentPatch; let before: [String]; let after: [String] }
        let vectors = try FixtureLoader.decode([Vector].self, at: "fixtures/agent-chat/change-context.json")
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/review-decisions.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        for vector in vectors {
            let change = AgentChange(id: "change", label: "Change", undoName: "Edit", patch: [vector.patch])
            let context = AgentChangeContext.build(change, in: project)
            let display: (AgentChangeContext.Segment) -> String = { segment in
                (segment.mark == .removed ? "-" : segment.mark == .added ? "+" : "") + segment.text
            }
            #expect(context.before.map(display) == vector.before, "\(vector.patch.path)")
            #expect(context.after.map(display) == vector.after, "\(vector.patch.path)")
        }
    }

    @Test func deletedOverlayPreviewPlaysAroundWhereItWas() throws {
        struct Vector: Decodable { let project: String; let effect: ClipEffect; let at: Double; let within: Double }
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/agent-chat/deleted-item-preview.json")
        var prior = try ContextDemoProject.upgradeToV4(ProjectJSON.decode(FixtureLoader.data(vector.project)))
        prior.clipEffects = [vector.effect]
        var after = prior
        after.clipEffects = []
        let change = try #require(try AgentTurns.change(from: prior, to: after, id: "delete", label: "Remove title", undoName: "Remove title"))
        for played in [prior, after] {
            let timeline = try RenderCallerInputs.timeline(project: played, clipID: nil)
            let span = AgentChangeContext.previewSpan(change, in: played, before: prior, on: timeline, clipID: nil)
            let at = timeline.mapTime(vector.at)
            #expect(span.contains(at) && span.lowerBound >= at - vector.within, "\(span)")
        }
    }

    @Test func reorderPreviewCoversTheFirstChangedJoin() throws {
        struct Vector: Decodable { let name: String; let parts: [ClipPart]; let cut: [String]; let after: [Int]; let start: Double; let end: Double }
        struct Cases: Decodable { let cases: [Vector] }
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/review-decisions.json")
        for vector in try FixtureLoader.decode(Cases.self, at: "fixtures/agent-chat/replays/reorder-preview.json").cases {
            var prior = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
            prior.schemaVersion = 5
            prior.edits.clips[0].parts = vector.parts
            prior.edits.cutWordIds = vector.cut
            var after = prior
            after.edits.clips[0].parts = vector.after.map { vector.parts[$0] }
            let clipID = prior.edits.clips[0].id
            let change = try #require(try AgentTurns.change(from: prior, to: after, id: "order", label: "Reorder", undoName: "Reorder"))
            for before in [true, false] {
                let project = before ? prior : after
                let timeline = try RenderCallerInputs.timeline(project: project, clipID: clipID)
                let span = AgentChangeContext.previewSpan(change, in: project, before: prior, on: timeline, clipID: clipID)
                #expect(abs(span.lowerBound - vector.start) < 0.001, "\(vector.name) \(span)")
                #expect(abs(span.upperBound - vector.end) < 0.001, "\(vector.name) \(span)")
            }
        }
    }

    /// revision-scope: another clip; revision-effect-scope: a title moved far from the change it revises.
    @Test(arguments: ["revision-scope", "revision-effect-scope"], [false, true])
    func aimedRevisionStaysInsideItsChange(scope name: String, live: Bool) async throws {
        let scope = try FixtureLoader.decode(JSONValue.self, at: "fixtures/agent-chat/replays/\(name).json")
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/review-decisions.json")
        var project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        if let wordIndex = scope[ai: "wordIndex"].aiInt {
            project.transcript?.words[wordIndex].id = try #require(scope[ai: "wordId"].aiString)
            project.edits.clips.append(try JSONDecoder().decode(ClipRange.self, from: scope[ai: "clip"].aiEncoded()))
        }
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: [scope[ai: "setup"], scope[ai: "reply"]]), model: "fixture")
        await session.send(.init(text: replay.request))
        let turn = try #require(session.project.agentThread?.turns.last)
        let change = try #require(turn.changes.last)
        let edits = session.project.edits, effects = session.project.clipEffects
        let revision = if live {
            try AgentChatSession(project: session.project, shared: SharedResources.locate(),
                connector: await CLIConnectorTests.revisionScopeConnector(), model: "default")
        } else { session }
        await revision.send(.init(text: try #require(scope[ai: "message"].aiString), aim: .change(turn.id, change: change.id)))
        if case .approvalRequired(let approval) = revision.status { await revision.respond(to: approval, allow: true) }
        try #require(revision.project.agentThread?.turns.count == 2, "\(revision.status)")
        let refused = try #require(revision.project.agentThread?.turns.last?.steps.last)
        let refusal = try #require(scope[ai: "refusal"].aiString)
        #expect(!refused.ok && refused.digest.contains(refusal), "\(refused.tool): \(refused.digest)")
        #expect(revision.project.edits == edits)
        #expect(revision.project.clipEffects == effects)
        #expect(revision.project.agentThread?.turns.first?.changes == turn.changes)
    }

    @Test(arguments: [false, true]) func aimedRevisionTouchesOnlyItsChangesItems(live: Bool) async throws {
        let vector = try FixtureLoader.decode(JSONValue.self, at: "fixtures/agent-chat/replays/revision-items.json")
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/review-decisions.json")
        let refusal = try #require(vector[ai: "refusal"].aiString)
        for scope in vector[ai: "cases"].aiArray {
            let name = scope[ai: "name"].aiString ?? ""
            var wire = replay.project.aiObject ?? [:]
            for (key, value) in scope[ai: "project"].aiObject ?? [:] { wire[key] = value }
            let project = try ProjectJSON.decode(JSONEncoder().encode(JSONValue.object(wire)))
            let setup = (scope[ai: "earlier"] == .null ? [] : [scope[ai: "earlier"]]) + [scope[ai: "setup"]]
            let connector = ScriptedConnector(replies: setup)
            let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
            for _ in setup { await session.send(.init(text: replay.request)) }
            let turn = try #require(session.project.agentThread?.turns.last, "\(name)")
            let change = try #require(turn.changes.last, "\(name)")
            let saved = session.project
            let revision: AgentChatSession
            if live {
                revision = try AgentChatSession(project: session.project, shared: SharedResources.locate(),
                                                connector: await CLIConnectorTests.revisionScopeConnector(), model: "default")
            } else {
                let clipID = session.project.edits.clips.last?.id ?? ""
                let text = String(decoding: try JSONEncoder().encode(scope[ai: "reply"]), as: UTF8.self)
                await connector.append(try JSONDecoder().decode(JSONValue.self, from: Data(text.replacingOccurrences(of: "{createdClip}", with: clipID).utf8)))
                revision = session
            }
            await revision.send(.init(text: try #require(scope[ai: "message"].aiString), aim: .change(turn.id, change: change.id)))
            if case .approvalRequired(let approval) = revision.status { await revision.respond(to: approval, allow: true) }
            let step = try #require(revision.project.agentThread?.turns.last?.steps.last, "\(name)")
            if scope[ai: "allowed"] == .bool(true) {
                #expect(step.ok, "\(name): \(step.digest)")
                #expect(revision.project.agentThread?.turns.first { $0.id == turn.id }?.changes.last?.reviewVersion == 2, "\(name)")
                if scope[ai: "keepsIds"] == .bool(true) {
                    #expect(revision.project.clipEffects.map(\.id) == saved.clipEffects.map(\.id), "\(name)")
                    #expect(revision.project.motionCues.map(\.id) == saved.motionCues.map(\.id), "\(name)")
                }
                // The effects and cues outside the aimed change stay as they were.
                func outside(_ id: String) -> Bool { !change.patch.contains { $0.path.contains("[id=\(id)]") } }
                #expect(saved.clipEffects.filter { outside($0.id) }.allSatisfy(revision.project.clipEffects.contains), "\(name)")
                #expect(saved.motionCues.filter { outside($0.id) }.allSatisfy(revision.project.motionCues.contains), "\(name)")
            } else {
                #expect(!step.ok && step.digest.contains(refusal), "\(name): \(step.digest)")
                #expect(revision.project.edits == saved.edits && revision.project.clipEffects == saved.clipEffects, "\(name)")
                #expect(revision.project.motionCues == saved.motionCues, "\(name)")
                #expect(revision.project.agentThread?.turns.first { $0.id == turn.id }?.changes == turn.changes, "\(name)")
            }
        }
    }

    @Test(arguments: [false, true]) func aimedRevisionOfAnAgentClipKeepsFewerOfItsWords(live: Bool) async throws {
        let scope = try FixtureLoader.decode(JSONValue.self, at: "fixtures/agent-chat/replays/revision-created-clip.json")
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/review-decisions.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let connector = ScriptedConnector(replies: [scope[ai: "setup"]])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(.init(text: replay.request))
        let turn = try #require(session.project.agentThread?.turns.last)
        let change = try #require(turn.changes.last)
        let clipID = try #require(session.project.edits.clips.last?.id)
        // A clip added by hand after the agent's clip stays behind it when the agent's clip is revised.
        var appended = session.project
        appended.edits.clips.append(try JSONDecoder().decode(ClipRange.self, from: scope[ai: "appendClip"].aiEncoded()))
        session.updateProject(appended)
        let order = session.project.edits.clips.map(\.id)
        let revision: AgentChatSession
        if live {
            revision = try AgentChatSession(project: session.project, shared: SharedResources.locate(),
                                            connector: await CLIConnectorTests.revisionScopeConnector(), model: "default")
        } else {
            let text = String(decoding: try JSONEncoder().encode(scope[ai: "reply"]), as: UTF8.self)
            await connector.append(try JSONDecoder().decode(JSONValue.self, from: Data(text.replacingOccurrences(of: "{createdClip}", with: clipID).utf8)))
            revision = session
        }
        await revision.send(.init(text: try #require(scope[ai: "message"].aiString), aim: .change(turn.id, change: change.id)))
        if case .approvalRequired(let approval) = revision.status { await revision.respond(to: approval, allow: true) }
        let step = try #require(revision.project.agentThread?.turns.last?.steps.last)
        #expect(step.ok, "\(step.digest)")
        let clip = try #require(revision.project.edits.clips.first { $0.id == clipID })
        #expect(clip.playParts.last?.endWordId == scope[ai: "endWordId"].aiString)
        #expect(revision.project.edits.clips.map(\.id) == order)
        #expect(revision.project.agentThread?.turns.first?.changes.map(\.reviewVersion) == [2])
    }

    @Test func olderChangeRowsReviseTheOneClipThatOwnsTheirCut() throws {
        let vector = try FixtureLoader.decode(JSONValue.self, at: "fixtures/agent-chat/change-owner-cases.json")
        let replay = try FixtureLoader.decode(JSONValue.self, at: "fixtures/agent-chat/replays/review-decisions.json")
        #expect(AgentTurns.olderRevisionReason == vector[ai: "reason"].aiString)
        for item in vector[ai: "cases"].aiArray {
            var wire = try #require(replay[ai: "project"].aiObject)
            var edits = try #require(wire["edits"]?.aiObject)
            let removed = Set(item[ai: "remove"].aiArray.compactMap(\.aiString))
            edits["clips"] = .array(((edits["clips"]?.aiArray ?? []) + [vector[ai: "clip"]]).filter { !removed.contains($0[ai: "id"].aiString ?? "") })
            edits["cutWordIds"] = item[ai: "cut"]
            wire["edits"] = .object(edits)
            var turn = try #require(vector[ai: "turn"].aiObject)
            turn["changes"] = .array([.object(["id": .string("t1-c1"), "label": .string("Cut a word."), "undoName": .string("Cut"),
                "state": .string("applied"), "patch": .array([.object(["path": .string("/edits/cutWordIds"), "before": .array([]), "after": item[ai: "cut"]])])])])
            wire["agentThread"] = .object(["id": .string("thread"), "mode": .string("propose"), "turns": .array([.object(turn)])])
            wire["schemaVersion"] = .number(8)
            let project = try ProjectJSON.decode(JSONEncoder().encode(JSONValue.object(wire)))
            let change = try #require(project.agentThread?.turns.first?.changes.first)
            let owner = item[ai: "owner"].aiString
            let name = item[ai: "name"].aiString ?? ""
            #expect(AgentTurns.revisionClipID(change, in: project) == owner, "\(name)")
            let proposal = JSONValue.object(["clipId": .string(owner ?? "clip-main"), "reason": .string("Cut less."),
                "cuts": .array([.object(["startWord": .number(2), "endWord": .number(2), "kind": .string("other"), "reason": .string("Cut less.")])])])
            let aim = AgentAim.change("t1", change: "t1-c1")
            if owner == nil {
                #expect(throws: HarnessError.self, "\(name)") {
                    try AgentAimBounds.require(aim, range: nil, project: project, arguments: proposal, revision: nil, appliesStyleKit: false)
                }
            } else {
                try AgentAimBounds.require(aim, range: nil, project: project, arguments: proposal, revision: nil, appliesStyleKit: false)
            }
        }
    }

    @Test func aimedRevisionReplacesOnlyTheSelectedChange() async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/review-decisions.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: replay.replies + [replay.aimedRevisionReply]), model: "fixture")
        await session.send(.init(text: replay.request))
        let original = try #require(session.project.agentThread?.turns.last)
        let selected = try #require(original.changes.last)
        let basis = try AgentTurns.undo(session.project, plan: AgentTurns.planUndo(session.project, turnId: original.id, changeId: selected.id))
        await session.send(.init(text: "Reconsider this word.", aim: .change(original.id, change: selected.id)))
        let revised = try #require(session.project.agentThread?.turns.first { $0.id == original.id })
        #expect(revised.changes.dropLast() == original.changes.dropLast())
        let replacement = try #require(revised.changes.last)
        #expect(replacement.id == selected.id && replacement.reviewVersion == 2)
        #expect(replacement.check == "Listen to the new join.")
        let restored = try AgentTurns.undo(session.project, plan: AgentTurns.planUndo(session.project, turnId: original.id, changeId: selected.id))
        #expect(restored.edits == basis.edits)
        let kept = try AgentTurns.keepChange(session.project, turnId: original.id, changeId: selected.id)
        let keptTurn = try #require(kept.agentThread?.turns.first { $0.id == original.id })
        #expect(keptTurn.changes.dropLast() == original.changes.dropLast())
        let keptChange = try #require(keptTurn.changes.last)
        #expect(keptTurn.reviewState(for: keptChange) == .kept)
    }

    /// The change card's Keep and its Undo of one change are the creator's decisions and record `decidedAt` (#113). Claude
    /// mode's own keep of a revised change records nothing.
    @Test func cardDecisionsAreStampedButClaudeModesOwnKeepIsNot() async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/review-decisions.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: replay.replies), model: "fixture")
        await session.send(.init(text: replay.request))
        let turn = try #require(session.project.agentThread?.turns.last)
        let first = try #require(turn.changes.first)
        #expect(turn.changes.allSatisfy { $0.decidedAt == nil })
        let kept = try AgentTurns.keepChange(session.project, turnId: turn.id, changeId: first.id)
        #expect(kept.agentThread?.turns.last?.changes.map { $0.decidedAt != nil } == turn.changes.map { $0.id == first.id })
        let undone = try AgentTurns.undo(session.project, plan: AgentTurns.planUndo(session.project, turnId: turn.id, changeId: first.id),
                                         confirmed: true)
        #expect(undone.agentThread?.turns.last?.changes.map { $0.decidedAt != nil } == turn.changes.map { $0.id == first.id })

        let claude = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: replay.replies + [replay.aimedRevisionReply]), model: "fixture", defaultMode: .claude)
        await claude.send(.init(text: replay.request))
        let original = try #require(claude.project.agentThread?.turns.last)
        let selected = try #require(original.changes.last)
        await claude.send(.init(text: "Reconsider this word.", aim: .change(original.id, change: selected.id)))
        let revised = try #require(claude.project.agentThread?.turns.first { $0.id == original.id })
        let replacement = try #require(revised.changes.last)
        #expect(replacement.reviewVersion == 2 && revised.reviewState(for: replacement) == .kept)
        #expect(revised.changes.allSatisfy { $0.decidedAt == nil })
    }

    @Test func keepAllLeavesTheFlaggedChangeOpen() async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/review-decisions.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: replay.replies), model: "fixture")
        await session.send(.init(text: replay.request))

        let kept = try AgentTurns.keepSafe(session.project)
        let turn = try #require(kept.agentThread?.turns.last)
        #expect(turn.changes.map { turn.reviewState(for: $0) } == [.kept, .needsYou])
        #expect(kept.edits == session.project.edits)
        let flagged = try #require(turn.changes.last)
        let undone = try AgentTurns.undo(kept, plan: AgentTurns.planUndo(kept, turnId: turn.id, changeId: flagged.id))
        #expect(undone.edits.clips.first?.title == "The paper desk")
        #expect(!undone.edits.cutWordIds.contains("w3"))
    }

    @Test func revisedStoryKeepsTheMovedPartCheck() async throws {
        let replay = try FixtureLoader.decode(PartsReplay.self, at: "fixtures/agent-chat/replays/review-parts.json")
        let entry = replay.reorderedRevision
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let connector = ScriptedConnector(replies: entry.setup)
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(.init(text: "Set up two parts."))
        await session.send(.init(text: "Name the story."))
        let turnID = try #require(session.project.agentThread?.turns.last?.id)
        var reply = try #require(entry.reply.aiObject)
        var call = try #require(reply["calls"]?.aiArray.first?.aiObject)
        var args = try #require(call["args"]?.aiObject)
        args["revises"] = .string(turnID)
        call["args"] = .object(args)
        reply["calls"] = .array([.object(call)])
        await connector.append(.object(reply))
        await session.send(.init(text: "Switch the order."))

        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        let turn = try #require(saved.agentThread?.turns.first { $0.id == turnID })
        try #require(saved.agentThread?.turns.last?.steps.first?.ok == true)
        #expect(turn.changes.map(\.check) == [entry.check])
        #expect(turn.changes.map(\.reviewVersion) == [entry.version])
        #expect(turn.changes.map { turn.reviewState(for: $0) } == [.needsYou])
        #expect(saved.edits.clips.first?.playParts.map(\.startWordId) == entry.starts)
    }

    @Test(arguments: ["cut", "range", "new clip"]) func revisedRowCarriesTheNewCheckAndVersion(scenario: String) async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/review-decisions.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let setup = switch scenario {
        case "new clip": [replay.revisionCreatedRangeSetup]
        case "range": Array(replay.undoLaterKeptRangeReplies.prefix(1))
        default: replay.replies
        }
        let retainRange = scenario != "cut"
        let connector = ScriptedConnector(replies: setup)
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(.init(text: replay.request))
        let turnID = try #require(session.project.agentThread?.turns.last?.id)
        var reply = try #require((retainRange ? replay.revisionRangeReply : replay.revisionReply).aiObject)
        var call = try #require(reply["calls"]?.aiArray.first?.aiObject)
        var args = try #require(call["args"]?.aiObject)
        args["revises"] = .string(turnID)
        let clipID = try #require(session.project.edits.clips.last?.id)
        args["clipId"] = .string(clipID)
        call["args"] = .object(args)
        reply["calls"] = .array([.object(call)])
        await connector.append(.object(reply))
        await session.send(.init(text: retainRange ? "Name this version." : "Try the adjacent word instead."))

        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        let turn = try #require(saved.agentThread?.turns.first { $0.id == turnID })
        try #require(saved.agentThread?.turns.last?.steps.first?.ok == true)
        let reason = retainRange ? "Does the current ending work?" : "Listen to the new join."
        #expect(turn.changes.map(\.check) == [reason])
        #expect(turn.changes.map(\.reviewVersion) == [2])
        #expect(turn.changes.map { turn.reviewState(for: $0) } == [.needsYou])
        if retainRange {
            let clip = saved.edits.clips.first { $0.id == clipID }
            #expect(clip?.title == "The paper desk")
            #expect(clip?.endWordId == "w12")
        }
    }

    @Test func keepingClipFromChangesClearsItsPendingBadge() async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/review-decisions.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: replay.keepClipReplies), model: "fixture")
        await session.send(.init(text: replay.request))

        let proposed = session.project
        let turn = try #require(proposed.agentThread?.turns.last)
        let clipID = try #require(turn.proposedClips?.first?.id)
        try #require(proposed.isPendingAgentClip(clipID))
        let clipRow = try #require(turn.changes.first { turn.reviewState(for: $0) == .applied })
        for kept in [try AgentTurns.keepChange(proposed, turnId: turn.id, changeId: clipRow.id), try AgentTurns.keepSafe(proposed)] {
            let pending = try #require(kept.agentThread?.turns.last)
            #expect(!kept.isPendingAgentClip(clipID))
            #expect(pending.proposedClips?.first?.wasKept == true)
            #expect(pending.isPending)
            #expect(pending.changes.map { pending.reviewState(for: $0) } == [.kept, .needsYou])
        }
    }

    @Test func turnUndoPreservesTheDisjointKeptCut() async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/review-decisions.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: replay.undoKeptReplies), model: "fixture")
        await session.send(.init(text: replay.request))

        let kept = try AgentTurns.keepSafe(session.project)
        let turn = try #require(kept.agentThread?.turns.last)
        #expect(turn.changes.map { turn.reviewState(for: $0) } == [.needsYou, .kept])
        let plan = try AgentTurns.planUndo(kept, turnId: turn.id)
        #expect(!plan.requiresConfirmation)
        let undone = try AgentTurns.undo(kept, plan: plan)
        #expect(undone.edits.cutWordIds == ["w5"])
    }

    @Test func turnUndoAsksBeforeUndoingALaterKeptRange() async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/review-decisions.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: replay.undoLaterKeptRangeReplies), model: "fixture")
        await session.send(.init(text: replay.request))
        let first = try #require(session.project.agentThread?.turns.last)
        await session.send(.init(text: "Trim the ending again."))
        let later = try #require(session.project.agentThread?.turns.last)
        let laterChange = try #require(later.changes.first)
        let kept = try AgentTurns.keep(session.project, turnId: later.id)

        let plan = try AgentTurns.planUndo(kept, turnId: first.id)
        #expect(plan.requiresConfirmation)
        #expect(plan.dependants.map(\.turnId) == [later.id])
        #expect(plan.dependants.map(\.changeId) == [laterChange.id])
    }

    @Test func turnUndoRefusesToOverwriteAKeptRange() async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/review-decisions.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: replay.undoKeptRangeReplies), model: "fixture")
        await session.send(.init(text: replay.request))

        let kept = try AgentTurns.keepSafe(session.project)
        let turn = try #require(kept.agentThread?.turns.last)
        #expect(turn.changes.map { turn.reviewState(for: $0) } == [.needsYou, .kept])
        #expect(throws: AgentTurns.Refusal.unavailable("This undo would take back a kept change.")) {
            try AgentTurns.planUndo(kept, turnId: turn.id)
        }
    }
}
