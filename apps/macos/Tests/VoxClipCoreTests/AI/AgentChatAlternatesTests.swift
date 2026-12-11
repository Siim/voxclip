import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

@Suite(.offlineFixtures) @MainActor struct AgentChatAlternatesTests {
    private struct ValidationCases: Decodable {
        struct Entry: Decodable {
            let name: String
            let valid: Bool
            let count: Int?
            let labels: [String]?
            let refusal: String?
            let args: JSONValue
        }
        let project: JSONValue
        let cases: [Entry]
    }

    private struct ReplayFixture: Decodable {
        struct ProposeHooks: Decodable {
            let request: String
            let replies: [JSONValue]
            let expectedLabels: [String]
            let hookBStartWordId: String
            let hookBEndWordId: String
            let originalStartWordId: String
            let originalEndWordId: String
        }
        struct ClaudeFirst: Decodable {
            let request: String
            let replies: [JSONValue]
            let chosen: String
            let otherCount: Int
            let switchTo: String
            let switchedStartWordId: String
        }
        struct ClaudeMusic: Decodable {
            let request: String
            let replies: [JSONValue]
            let chosen: String
            let expectedTrackId: String
        }
        struct ClaudeHook: Decodable {
            let request: String
            let replies: [JSONValue]
            let chosen: String
            let expectedStartWordId: String
        }
        struct ReviseSet: Decodable {
            let initialRequest: String
            let initialReplies: [JSONValue]
            let reviseRequest: String
            let reviseReplies: [JSONValue]
            let expectedStartWordId: String
            let expectedVersion: Int
            let expectedPreviousLabel: String
        }
        let project: JSONValue
        let reviseVersionsStayOnChange: JSONValue
        let claudeReviseKeepsOneRow: JSONValue
        let chooseWhileParked: JSONValue
        let lateReceiptOnDeclinedOffer: JSONValue
        let musicBedQuote: JSONValue
        let reviseAfterKeep: JSONValue
        let reviseIntoPaidVersions: JSONValue
        let proposeHooks: ProposeHooks
        let claudePicksFirst: ClaudeFirst
        let claudeSkipsFlaggedMusic: ClaudeMusic
        let claudeSkipsCheckedHook: ClaudeHook
        let reviseReplacesSet: ReviseSet
    }

    @Test func alternatesValidationVectors() async throws {
        let fixture = try FixtureLoader.decode(ValidationCases.self, at: "fixtures/agent-chat/alternates-cases.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(fixture.project))
        let shared = try SharedResources.locate()
        for entry in fixture.cases {
            if entry.valid {
                let result = try await HarnessTools.call(.proposeTimeline, arguments: entry.args, project: project, shared: shared)
                #expect(result.fields["refusals"] == nil, "Expected valid case '\(entry.name)' to succeed")
                let reply = JSONValue.object([
                    "say": .string(entry.name),
                    "calls": .array([.object(["tool": .string("propose_timeline"), "args": entry.args])]),
                    "done": .bool(true),
                ])
                let session = try AgentChatSession(project: project, shared: shared,
                                                   connector: ScriptedConnector(replies: [reply]), model: "fixture")
                await session.send(.init(text: entry.name))
                let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
                let turn = try #require(saved.agentThread?.turns.last)
                let change = try #require(turn.changes.first)
                let alternates = try #require(change.alternates)
                #expect(alternates.count == entry.count)
                #expect(alternates.map(\.label) == entry.labels)
                #expect(change.chosenAlternate == "A")
            } else {
                var refusal: String?
                do {
                    _ = try await HarnessTools.call(.proposeTimeline, arguments: entry.args, project: project, shared: shared)
                } catch HarnessError.invalid(let message) {
                    refusal = message
                }
                #expect(refusal != nil, "Expected invalid case '\(entry.name)' to be refused")
                if let expected = entry.refusal { #expect(refusal == expected, "Refusal for '\(entry.name)'") }
            }
        }
    }

    @Test func proposeHookVersionsPreviewKeepBAsOneStepAndUndoWithBApplied() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.proposeHooks
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: section.replies), model: "fixture")
        await session.send(.init(text: section.request))

        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        #expect(saved.schemaVersion == 10)
        let turn = try #require(saved.agentThread?.turns.first)
        let change = try #require(turn.changes.first)
        #expect(turn.reviewState(for: change) == .needsYou)
        #expect(change.chosenAlternate == "A")
        #expect(change.alternates?.map(\.label) == section.expectedLabels)
        let appliedFirstPart = try #require(saved.edits.clips.first?.parts?.first)
        #expect(appliedFirstPart.startWordId == "w1")
        #expect(appliedFirstPart.endWordId == "w6")

        // Preview B does not mutate the saved project.
        let previewB = try AgentTurns.previewAlternate(saved, turnId: turn.id, changeId: change.id, alternateId: "B")
        let previewPart = try #require(previewB.edits.clips.first?.parts?.first)
        #expect(previewPart.startWordId == section.hookBStartWordId)
        #expect(previewPart.endWordId == section.hookBEndWordId)
        #expect(saved.edits.clips.first?.parts?.first?.startWordId == "w1")

        // Keep B applies B, keeps it, and withdraws A in one step.
        let keptB = try AgentTurns.chooseAlternate(saved, turnId: turn.id, changeId: change.id, alternateId: "B")
        let reopened = try ProjectJSON.decode(ProjectJSON.encode(keptB))
        let keptPart = try #require(reopened.edits.clips.first?.parts?.first)
        #expect(keptPart.startWordId == section.hookBStartWordId)
        #expect(keptPart.endWordId == section.hookBEndWordId)
        let keptTurn = try #require(reopened.agentThread?.turns.first)
        let keptRow = try #require(keptTurn.changes.first)
        #expect(keptTurn.reviewState(for: keptRow) == .kept)
        #expect(keptRow.alternates == nil)
        #expect(keptRow.chosenAlternate == nil)

        // Undo with B applied removes the change and restores the original opening.
        let undoPlan = try AgentTurns.planUndo(reopened, turnId: turn.id, changeId: keptRow.id)
        #expect(!undoPlan.requiresConfirmation)
        let undone = try AgentTurns.undo(reopened, plan: undoPlan)
        let restoredPart = try #require(undone.edits.clips.first?.parts?.first)
        #expect(restoredPart.startWordId == section.originalStartWordId)
        #expect(restoredPart.endWordId == section.originalEndWordId)
        #expect(undone.agentThread?.turns.first?.changes.first?.state == .undone)
    }

    @Test func claudeModePicksFirstCleanAndOffersOthersUnderDone() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.claudePicksFirst
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: section.replies), model: "fixture", defaultMode: .claude)
        await session.send(.init(text: section.request))

        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        let turn = try #require(saved.agentThread?.turns.first)
        let change = try #require(turn.changes.first)
        #expect(turn.state == .kept)
        #expect(turn.reviewState(for: change) == .kept)
        #expect(change.chosenAlternate == section.chosen)
        #expect(change.otherVersionCount == section.otherCount)

        let switched = try AgentTurns.chooseAlternate(saved, turnId: turn.id, changeId: change.id, alternateId: section.switchTo)
        #expect(switched.edits.clips.first?.parts?.first?.startWordId == section.switchedStartWordId)
        #expect(switched.agentThread?.turns.first?.changes.first?.alternates == nil)
    }

    @Test func claudeModeSkipsVersionFlaggedByCheck() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let shared = try SharedResources.locate()

        let musicSection = replay.claudeSkipsFlaggedMusic
        let musicSession = try AgentChatSession(project: basis, shared: shared,
                                                connector: ScriptedConnector(replies: musicSection.replies), model: "fixture", defaultMode: .claude)
        await musicSession.send(.init(text: musicSection.request))
        let musicChange = try #require(musicSession.project.agentThread?.turns.first?.changes.first)
        #expect(musicChange.chosenAlternate == musicSection.chosen)
        #expect(MusicProject.entry(for: "clip-main", in: musicSession.project)?.title == "Warm acoustic")
        #expect(musicChange.otherVersionCount == 1)

        let hookSection = replay.claudeSkipsCheckedHook
        let hookSession = try AgentChatSession(project: basis, shared: shared,
                                               connector: ScriptedConnector(replies: hookSection.replies), model: "fixture", defaultMode: .claude)
        await hookSession.send(.init(text: hookSection.request))
        let hookChange = try #require(hookSession.project.agentThread?.turns.first?.changes.first)
        #expect(hookChange.chosenAlternate == hookSection.chosen)
        #expect(hookSession.project.edits.clips.first?.parts?.first?.startWordId == hookSection.expectedStartWordId)
    }

    @Test func reviseReplacesTheWholeAlternateSet() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.reviseReplacesSet
        let allReplies = section.initialReplies + section.reviseReplies
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: allReplies), model: "fixture")
        await session.send(.init(text: section.initialRequest))
        let turn = try #require(session.project.agentThread?.turns.first)
        let original = try #require(turn.changes.first)
        #expect(original.hasAlternates)

        await session.send(.init(text: section.reviseRequest, aim: .change(turn.id, change: original.id)))
        let revised = try #require(session.project.agentThread?.turns.first?.changes.first)
        #expect(session.project.edits.clips.first?.parts?.first?.startWordId == section.expectedStartWordId)
        #expect(revised.reviewVersion == section.expectedVersion)
        #expect(revised.previousLabel == section.expectedPreviousLabel)
        #expect(revised.alternates == nil)
        #expect(revised.chosenAlternate == nil)
    }

    /// Paid versions are #129: a revision made only of offers is refused, and the applied cut row stays as it was.
    @Test func aRevisionMadeOnlyOfOffersIsRefused() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.reviseIntoPaidVersions
        let replies = section[ai: "initialReplies"].aiArray + section[ai: "reviseReplies"].aiArray
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: replies), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))
        let turn = try #require(session.project.agentThread?.turns.first)
        let original = try #require(turn.changes.first)
        let expectedCuts = section[ai: "expectedCutWordIds"].aiArray.compactMap(\.aiString)
        #expect(session.project.edits.cutWordIds == expectedCuts)

        await session.send(.init(text: try #require(section[ai: "reviseRequest"].aiString), aim: .change(turn.id, change: original.id)))
        let after = try #require(session.project.agentThread?.turns.first)
        #expect(after.changes.first == original)
        #expect(after.offers.isEmpty)
        #expect(session.project.edits.cutWordIds == expectedCuts)
        #expect(session.project.voiceLab.segments.isEmpty)
        let refusal = try #require(section[ai: "expectedRefusal"].aiString)
        let steps = session.project.agentThread?.turns.last?.steps ?? []
        #expect(steps.contains { !$0.ok && $0.digest.contains(refusal) })
    }

    /// Parity (#114): a bed that must be made is one priced change, quoted on the story clip's rendered parts on both Cores.
    @Test func aMusicBedQuoteUsesTheClipsRenderedParts() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.musicBedQuote
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: section[ai: "replies"].aiArray), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "request"].aiString)))
        let turn = try #require(session.project.agentThread?.turns.first)
        #expect(turn.offers.count == 1)
        #expect(turn.offers.first?.kind == .generateMusic)
        #expect(turn.offers.first?.quoteUSD == section[ai: "expectedQuoteUSD"].aiString)
    }

    /// S8: a purchase that settles after its offer was declined keeps its receipt and spend, matched by the offer's ID.
    @Test func aReceiptForADeclinedOfferIsKept() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.lateReceiptOnDeclinedOffer
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: section[ai: "replies"].aiArray), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "request"].aiString)))
        var declined = session.project
        let offerID = try #require(declined.agentThread?.turns.first?.offers.first?.id)
        declined.agentThread?.turns[0].offers[0].state = .declined
        let usd = try #require(section[ai: "receipt"][ai: "usd"].aiString.flatMap { Decimal(string: $0) })
        let assetID = try #require(section[ai: "receipt"][ai: "assetId"].aiString)
        let settled = try #require(AgentOffers.recordPurchase(declined, offerID: offerID, assetID: assetID, title: "Rewrite",
                                                               usd: usd, at: Date()))
        let saved = try ProjectJSON.decode(ProjectJSON.encode(settled))
        let after = try #require(saved.agentThread?.turns.first)
        let offer = try #require(after.offers.first { $0.id == offerID })
        #expect(offer.state == .bought)
        #expect(offer.assetId == assetID)
        let spent = after.events.filter { $0.kind == .bought }.compactMap { event in
            event.undoName.lastIndex(of: "$").flatMap { Decimal(string: String(event.undoName[event.undoName.index(after: $0)...])) }
        }.reduce(0, +)
        #expect(spent == section[ai: "expectedSpentUSD"].aiString.flatMap { Decimal(string: $0) })
    }

    /// #114 T4: a Revise turn aimed at a version row protects it while it runs (`revisingAim`). A revision whose row was
    /// kept anyway before it arrived is refused as stale, and the kept row stays as the creator left it.
    @Test func aRevisionOfARowKeptWhileItRanIsRefusedAsStale() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.reviseAfterKeep
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let revision = try #require(section[ai: "reviseReplies"].aiArray.first)
        var script: [ScriptedConnector.Reply] = section[ai: "initialReplies"].aiArray.map { reply in
            { _, model in RawCompletion(object: reply, model: model, stop: .complete) }
        }
        script.append { _, model in
            started.yield(())
            for await _ in released { break }
            return RawCompletion(object: revision, model: model, stop: .complete)
        }
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(script: script), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))
        let turn = try #require(session.project.agentThread?.turns.first)
        let row = try #require(turn.changes.first)
        #expect(row.alternates?.count == 2)

        let reviseText = try #require(section[ai: "reviseRequest"].aiString)
        let revising = Task { await session.send(.init(text: reviseText, aim: .change(turn.id, change: row.id))) }
        for await _ in entered { break }
        // While T2 runs, the row it revises is protected; the apps disable its Keep, choose and Undo with this reason.
        #expect(session.revisingAim?.turnId == turn.id)
        #expect(session.revisingAim?.changeId == row.id)
        #expect(section[ai: "expectedWait"].aiString == AgentTurns.waitForTurn)
        // A race the guard prevents: the creator keeps A before the revision arrives.
        let kept = try AgentTurns.chooseAlternate(session.project, turnId: turn.id, changeId: row.id,
                                                  alternateId: try #require(section[ai: "keep"].aiString))
        session.updateProject(kept)
        release.yield(())
        await revising.value

        let after = try #require(session.project.agentThread?.turns.first?.changes.first)
        #expect(after == kept.agentThread?.turns.first?.changes.first)
        #expect(after.alternates == nil)
        #expect(after.review == .kept)
        #expect(session.project.edits.clips.first?.parts?.first?.startWordId == section[ai: "expectedStartWordId"].aiString)
        let refusal = try #require(section[ai: "expectedRefusal"].aiString)
        let steps = session.project.agentThread?.turns.last?.steps ?? []
        #expect(steps.contains { !$0.ok && $0.digest.contains(refusal) })
        #expect(session.revisingAim == nil)
    }

    @Test func choosingWaitsWhileTheTurnCanStillPublish() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.chooseWhileParked
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: section[ai: "replies"].aiArray), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "request"].aiString)))
        guard case .question = session.status else { Issue.record("Expected a waiting question"); return }
        let turn = try #require(session.project.agentThread?.turns.first)
        let change = try #require(turn.changes.first)
        #expect(change.alternates?.count == 2)
        // Parked on a question, the turn can still publish a checkpoint over a choice made now.
        #expect(session.publishingTurnID == turn.id)
        let reason = try #require(section[ai: "expectedRefusal"].aiString)
        #expect(throws: AgentTurns.Refusal.unavailable(reason)) {
            try AgentTurns.chooseAlternate(session.project, turnId: turn.id, changeId: change.id, alternateId: "B",
                                           publishingTurnID: session.publishingTurnID)
        }

        await session.send(.init(text: try #require(section[ai: "answer"].aiString)))
        #expect(session.status == .finished)
        #expect(session.publishingTurnID == nil)
        let kept = try AgentTurns.chooseAlternate(session.project, turnId: turn.id, changeId: change.id, alternateId: "B",
                                                  publishingTurnID: session.publishingTurnID)
        #expect(kept.edits.clips.first?.parts?.first?.startWordId == section[ai: "hookBStartWordId"].aiString)
    }

    @Test func claudeModeRevisionKeepsOnlyTheRevisedRow() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.claudeReviseKeepsOneRow
        let replies = section[ai: "initialReplies"].aiArray + section[ai: "reviseReplies"].aiArray
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: replies), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))
        let turn = try #require(session.project.agentThread?.turns.first)
        #expect(turn.changes.count == 2)
        let flagged = try #require(turn.changes.first { $0.check != nil })
        let opening = try #require(turn.changes.first { $0.check == nil })
        #expect(turn.reviewState(for: flagged) == .needsYou)

        var claude = session.project
        claude.agentThread?.mode = .claude
        session.updateProject(claude)
        await session.send(.init(text: try #require(section[ai: "reviseRequest"].aiString), aim: .change(turn.id, change: opening.id)))

        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        let after = try #require(saved.agentThread?.turns.first)
        let revised = try #require(after.changes.first { $0.id == opening.id })
        let other = try #require(after.changes.first { $0.id == flagged.id })
        // Only the revised row is kept; its other versions stay on the Done row, and the flagged row still needs the creator.
        #expect(after.reviewState(for: revised) == .kept)
        #expect(revised.alternates?.count == section[ai: "expectedVersions"].aiInt)
        #expect(after.reviewState(for: other) == .needsYou)
        #expect(after.wasKept != true)
    }

    /// A card Keep on a change with versions is the creator's decision: it stamps `decidedAt` whichever version is kept.
    /// Claude mode's own keep of a revised version set records none (#113, #114).
    @Test func cardKeepOfAVersionStampsDecidedAtButClaudeModeVersionKeepsDoNot() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let hooks = replay.proposeHooks
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: hooks.replies), model: "fixture")
        await session.send(.init(text: hooks.request))
        let turn = try #require(session.project.agentThread?.turns.first)
        let change = try #require(turn.changes.first)
        #expect(change.hasAlternates && change.decidedAt == nil)
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let keptChosen = try AgentTurns.keepChange(session.project, turnId: turn.id, changeId: change.id, at: at)
        #expect(keptChosen.agentThread?.turns.first?.changes.first?.decidedAt == at)
        let keptB = try AgentTurns.chooseAlternate(session.project, turnId: turn.id, changeId: change.id, alternateId: "B")
        #expect(keptB.agentThread?.turns.first?.changes.first?.decidedAt != nil)

        let section = replay.claudeReviseKeepsOneRow
        let replies = section[ai: "initialReplies"].aiArray + section[ai: "reviseReplies"].aiArray
        let claudeSession = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                                 connector: ScriptedConnector(replies: replies), model: "fixture")
        await claudeSession.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))
        let first = try #require(claudeSession.project.agentThread?.turns.first)
        let opening = try #require(first.changes.first { $0.check == nil })
        var claude = claudeSession.project
        claude.agentThread?.mode = .claude
        claudeSession.updateProject(claude)
        await claudeSession.send(.init(text: try #require(section[ai: "reviseRequest"].aiString), aim: .change(first.id, change: opening.id)))
        let revised = try #require(claudeSession.project.agentThread?.turns.first?.changes.first { $0.id == opening.id })
        #expect(revised.review == .kept && revised.hasAlternates)
        #expect(revised.decidedAt == nil)
    }

    @Test func reviseRefusesASetWhoseOtherVersionLeavesTheChange() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.reviseVersionsStayOnChange
        let replies = section[ai: "initialReplies"].aiArray + section[ai: "reviseReplies"].aiArray
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: replies), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))
        let turn = try #require(session.project.agentThread?.turns.first)
        let original = try #require(turn.changes.first)
        let expectedCuts = section[ai: "expectedCutWordIds"].aiArray.compactMap(\.aiString)
        #expect(session.project.edits.cutWordIds == expectedCuts)

        await session.send(.init(text: try #require(section[ai: "reviseRequest"].aiString), aim: .change(turn.id, change: original.id)))
        // B cuts words outside the original change, so the whole set is refused with the aim rule's text.
        let kept = try #require(session.project.agentThread?.turns.first?.changes.first)
        #expect(kept.alternates == nil)
        #expect(kept.reviewVersion == original.reviewVersion)
        #expect(session.project.edits.cutWordIds == expectedCuts)
        let refusal = try #require(section[ai: "expectedRefusal"].aiString)
        let steps = session.project.agentThread?.turns.last?.steps ?? []
        #expect(steps.contains { !$0.ok && $0.digest.contains(refusal) })
    }

    /// #114 V2: the readers refuse a stored version with nothing in it; preview and choose refuse one too, changing nothing.
    @Test func anEmptyVersionIsNeitherPreviewedNorChosen() throws {
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/agent-chat/v10-project.voxclip"))
        let turn = try #require(project.agentThread?.turns.first)
        let change = try #require(turn.changes.first)
        #expect(change.chosenAlternate == "A")
        project.agentThread?.turns[0].changes[0].alternates?[1].patch = []
        #expect(throws: AgentTurns.Refusal.unknownChange) {
            try AgentTurns.previewAlternate(project, turnId: turn.id, changeId: change.id, alternateId: "B")
        }
        #expect(throws: AgentTurns.Refusal.unknownChange) {
            try AgentTurns.chooseAlternate(project, turnId: turn.id, changeId: change.id, alternateId: "B")
        }
    }
}
