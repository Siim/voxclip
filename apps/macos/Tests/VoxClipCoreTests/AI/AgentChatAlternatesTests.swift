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
        let steerAfterKeep: JSONValue
        let reviseAfterUndo: JSONValue
        let keepAllDuringRevise: JSONValue
        let undoBothDuringTurn: JSONValue
        let chooseWhileRunning: JSONValue
        let steerNotSent: JSONValue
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

    /// A script whose reply at `gate` signals `entered`, then waits for `release`, so a test can act while the turn runs.
    private func gatedScript(_ replies: [JSONValue], gate: Int)
        -> (script: [ScriptedConnector.Reply], entered: AsyncStream<Void>, release: AsyncStream<Void>.Continuation) {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let script: [ScriptedConnector.Reply] = replies.enumerated().map { index, reply in
            guard index == gate else { return { _, model in RawCompletion(object: reply, model: model, stop: .complete) } }
            return { _, model in
                started.yield(())
                for await _ in released { break }
                return RawCompletion(object: reply, model: model, stop: .complete)
            }
        }
        return (script, entered, release)
    }

    private func noteCount(_ note: String?, in turn: AgentTurn?) -> Int {
        (turn?.check?.lines ?? []).filter { $0 == note }.count
    }

    /// The creator's choice wins at a Revise turn's publish (#114 T4). Keeping the aimed row while the revision runs is never
    /// blocked: the revision is refused as stale, the kept row stays, and the Revise turn says why once.
    @Test func keepingTheAimedRowDuringARevisionWins() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.reviseAfterKeep
        let initial = section[ai: "initialReplies"].aiArray
        let gated = gatedScript(initial + section[ai: "reviseReplies"].aiArray, gate: initial.count)
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(script: gated.script), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))
        let turn = try #require(session.project.agentThread?.turns.first)
        let row = try #require(turn.changes.first)
        #expect(row.alternates?.count == 2)

        let reviseText = try #require(section[ai: "reviseRequest"].aiString)
        let revising = Task { await session.send(.init(text: reviseText, aim: .change(turn.id, change: row.id))) }
        for await _ in gated.entered { break }
        let kept = try AgentTurns.chooseAlternate(session.project, turnId: turn.id, changeId: row.id,
                                                  alternateId: try #require(section[ai: "keep"].aiString))
        session.updateProject(kept)
        gated.release.yield(())
        await revising.value

        let after = try #require(session.project.agentThread?.turns.first?.changes.first)
        #expect(after == kept.agentThread?.turns.first?.changes.first)
        #expect(after.alternates == nil)
        #expect(after.review == .kept)
        #expect(session.project.edits.clips.first?.parts?.first?.startWordId == section[ai: "expectedStartWordId"].aiString)
        let refusal = try #require(section[ai: "expectedRefusal"].aiString)
        let revision = session.project.agentThread?.turns.last
        #expect((revision?.steps ?? []).contains { !$0.ok && $0.digest.contains(refusal) })
        #expect(noteCount(section[ai: "expectedNote"].aiString, in: revision) == 1)
    }

    /// Undo during Revise: the row stays undone, the revision is refused, and the Revise turn says why once.
    @Test func undoingTheAimedRowDuringARevisionWins() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.reviseAfterUndo
        let initial = section[ai: "initialReplies"].aiArray
        let gated = gatedScript(initial + section[ai: "reviseReplies"].aiArray, gate: initial.count)
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(script: gated.script), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))
        let turn = try #require(session.project.agentThread?.turns.first)
        let row = try #require(turn.changes.first)

        let reviseText = try #require(section[ai: "reviseRequest"].aiString)
        let revising = Task { await session.send(.init(text: reviseText, aim: .change(turn.id, change: row.id))) }
        for await _ in gated.entered { break }
        let undone = try AgentTurns.undo(session.project, plan: AgentTurns.planUndo(session.project, turnId: turn.id, changeId: row.id))
        session.updateProject(undone)
        gated.release.yield(())
        await revising.value

        #expect(session.project.agentThread?.turns.first?.changes.first?.state == .undone)
        #expect(session.project.edits.clips == undone.edits.clips)
        let refusal = try #require(section[ai: "expectedRefusal"].aiString)
        let revision = session.project.agentThread?.turns.last
        #expect((revision?.steps ?? []).contains { !$0.ok && $0.digest.contains(refusal) })
        #expect(noteCount(section[ai: "expectedNote"].aiString, in: revision) == 1)
    }

    /// Keep All during a turn is never blocked. A Revise of a row it kept is refused; the row stays kept.
    @Test func keepAllDuringARevisionWins() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.keepAllDuringRevise
        let initial = section[ai: "initialReplies"].aiArray
        let gated = gatedScript(initial + section[ai: "reviseReplies"].aiArray, gate: initial.count)
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(script: gated.script), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))
        let turn = try #require(session.project.agentThread?.turns.first)
        let row = try #require(turn.changes.first)

        let reviseText = try #require(section[ai: "reviseRequest"].aiString)
        let revising = Task { await session.send(.init(text: reviseText, aim: .change(turn.id, change: row.id))) }
        for await _ in gated.entered { break }
        session.updateProject(try AgentTurns.keepAll(session.project))
        gated.release.yield(())
        await revising.value

        let first = session.project.agentThread?.turns.first
        #expect(first?.state == .kept)
        #expect(first?.reviewState(for: try #require(first?.changes.first)) == .kept)
        #expect(MusicProject.entry(for: "clip-main", in: session.project)?.title == section[ai: "expectedMusicTitle"].aiString)
        #expect(noteCount(section[ai: "expectedNote"].aiString, in: session.project.agentThread?.turns.last) == 1)
    }

    /// Undo Both during a turn: the running turn made the dependant. Its next publish writes its other rows, leaves the
    /// undone row as the creator set it, keeps running to the end, and says so once.
    @Test func undoBothDuringATurnLeavesTheRunningTurnsDependantUndone() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.undoBothDuringTurn
        let initial = section[ai: "initialReplies"].aiArray
        let gated = gatedScript(initial + section[ai: "laterReplies"].aiArray, gate: initial.count + 1)
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(script: gated.script), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))
        let first = try #require(session.project.agentThread?.turns.first)
        let hook = try #require(first.changes.first)

        let laterText = try #require(section[ai: "laterRequest"].aiString)
        let running = Task { await session.send(.init(text: laterText)) }
        for await _ in gated.entered { break }
        let later = try #require(session.project.agentThread?.turns.last)
        #expect(later.state == .running)
        let dependant = try #require(later.changes.first)
        let plan = try AgentTurns.planUndo(session.project, turnId: first.id, changeId: hook.id)
        #expect(plan.requiresConfirmation)
        session.updateProject(try AgentTurns.undo(session.project, plan: plan, confirmed: true))
        gated.release.yield(())
        await running.value

        #expect(session.status == .finished)
        let turns = session.project.agentThread?.turns ?? []
        #expect(turns.first?.changes.first?.state == .undone)
        let published = try #require(turns.last)
        #expect(published.id == later.id)
        #expect(published.changes.count == 2)
        #expect(published.changes.first { $0.id == dependant.id }?.state == .undone)
        #expect(MusicProject.entry(for: "clip-main", in: session.project)?.title == section[ai: "expectedMusicTitle"].aiString)
        #expect(noteCount(section[ai: "expectedNote"].aiString, in: published) == 1)
    }

    /// Choosing B while the turn that made the versions still runs is never blocked. The turn's next publish leaves the
    /// chosen row as the creator set it and says so once.
    @Test func choosingAVersionWhileItsTurnRunsSurvivesTheTurnsNextPublish() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.chooseWhileRunning
        let gated = gatedScript(section[ai: "replies"].aiArray, gate: 1)
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(script: gated.script), model: "fixture")
        let request = try #require(section[ai: "request"].aiString)
        let running = Task { await session.send(.init(text: request)) }
        for await _ in gated.entered { break }
        let turn = try #require(session.project.agentThread?.turns.last)
        let row = try #require(turn.changes.first)
        #expect(row.alternates?.count == 2)
        let chosen = try AgentTurns.chooseAlternate(session.project, turnId: turn.id, changeId: row.id,
                                                    alternateId: try #require(section[ai: "choose"].aiString))
        session.updateProject(chosen)
        gated.release.yield(())
        await running.value

        #expect(session.status == .finished)
        let published = try #require(session.project.agentThread?.turns.last)
        #expect(published.state == .pending)
        #expect(published.changes == chosen.agentThread?.turns.last?.changes)
        #expect(session.project.edits.clips.first?.parts?.first?.startWordId == section[ai: "hookBStartWordId"].aiString)
        #expect(noteCount(section[ai: "expectedNote"].aiString, in: published) == 1)
    }

    /// Choosing while the turn that made the versions is parked on a question is never blocked. The answer resumes the turn
    /// from the live thread, so its later publish keeps the choice, with no note.
    @Test func choosingWhileTheTurnIsParkedIsNeverBlocked() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.chooseWhileParked
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: section[ai: "replies"].aiArray), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "request"].aiString)))
        guard case .question = session.status else { Issue.record("Expected a waiting question"); return }
        let turn = try #require(session.project.agentThread?.turns.first)
        let change = try #require(turn.changes.first)
        let chosen = try AgentTurns.chooseAlternate(session.project, turnId: turn.id, changeId: change.id, alternateId: "B")
        session.updateProject(chosen)

        await session.send(.init(text: try #require(section[ai: "answer"].aiString)))
        #expect(session.status == .finished)
        let after = session.project.agentThread?.turns.first
        #expect(after?.changes.first == chosen.agentThread?.turns.first?.changes.first)
        #expect(session.project.edits.clips.first?.parts?.first?.startWordId == section[ai: "hookBStartWordId"].aiString)
        #expect(noteCount(replay.chooseWhileRunning[ai: "expectedNote"].aiString, in: after) == 0)
    }

    /// #114 V1: a failed Revise turn is saved for a retry. A retry after the creator kept the aimed row is refused as stale,
    /// and the kept row stays.
    @Test func aRetriedRevisionOfARowKeptAfterItFailedIsRefused() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.reviseAfterKeep
        let revision = try #require(section[ai: "reviseReplies"].aiArray.first)
        var script: [ScriptedConnector.Reply] = section[ai: "initialReplies"].aiArray.map { reply in
            { _, model in RawCompletion(object: reply, model: model, stop: .complete) }
        }
        script.append { _, _ in throw LLMError.server(status: 500) }
        script.append { _, model in RawCompletion(object: revision, model: model, stop: .complete) }
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(script: script), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))
        let turn = try #require(session.project.agentThread?.turns.first)
        let row = try #require(turn.changes.first)

        await session.send(.init(text: try #require(section[ai: "reviseRequest"].aiString), aim: .change(turn.id, change: row.id)))
        guard case .failed = session.status else { Issue.record("Expected the revision to fail, got \(session.status)"); return }
        let kept = try AgentTurns.chooseAlternate(session.project, turnId: turn.id, changeId: row.id,
                                                  alternateId: try #require(section[ai: "keep"].aiString))
        session.updateProject(kept)

        await session.resume()
        let after = try #require(session.project.agentThread?.turns.first?.changes.first)
        #expect(after == kept.agentThread?.turns.first?.changes.first)
        #expect(after.review == .kept)
        let refusal = try #require(section[ai: "expectedRefusal"].aiString)
        let retried = session.project.agentThread?.turns.last
        #expect((retried?.steps ?? []).contains { !$0.ok && $0.digest.contains(refusal) })
        #expect(noteCount(section[ai: "expectedNote"].aiString, in: retried) == 1)
    }

    /// #114 V1: Stop on a Revise turn parked on a question ends the turn; its transcript stays.
    @Test func stopOnAParkedRevisionEndsTheTurn() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.reviseAfterKeep
        let replies = section[ai: "initialReplies"].aiArray + [section[ai: "reviseQuestion"]]
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: replies), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))
        let turn = try #require(session.project.agentThread?.turns.first)
        let row = try #require(turn.changes.first)
        await session.send(.init(text: try #require(section[ai: "reviseRequest"].aiString), aim: .change(turn.id, change: row.id)))
        guard case .question = session.status else { Issue.record("Expected a waiting question, got \(session.status)"); return }
        let parked = try #require(session.project.agentThread?.turns.last)

        session.stop()
        #expect(session.status == .stopped)
        let stopped = try #require(session.project.agentThread?.turns.last)
        #expect(stopped.id == parked.id)
        #expect(stopped.summary == parked.summary)
        #expect(stopped.state == .stopped)
    }

    /// #114 V3: a steer's row is recorded when the steer is accepted. Keeping that row before the steer goes out makes the
    /// steered revision stale: it is refused, the kept row stays, and the turn says why once.
    @Test func aRowKeptBetweenSteerAcceptanceAndConsumptionIsNotRevised() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.steerAfterKeep
        let initial = section[ai: "initialReplies"].aiArray + section[ai: "musicReplies"].aiArray
        let gated = gatedScript(initial + section[ai: "reviseReplies"].aiArray, gate: initial.count)
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(script: gated.script), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))
        await session.send(.init(text: try #require(section[ai: "musicRequest"].aiString)))
        let turns = try #require(session.project.agentThread?.turns)
        let hook = try #require(turns.first?.changes.first)
        let musicTurn = try #require(turns.last)
        let music = try #require(musicTurn.changes.first)

        let revising = Task {
            await session.send(.init(text: try #require(section[ai: "reviseRequest"].aiString), aim: .change(turns[0].id, change: hook.id)))
        }
        for await _ in gated.entered { break }
        await session.steer(.init(text: try #require(section[ai: "steerRequest"].aiString), aim: .change(musicTurn.id, change: music.id)))
        let kept = try AgentTurns.keepChange(session.project, turnId: musicTurn.id, changeId: music.id)
        session.updateProject(kept)
        gated.release.yield(())
        try await revising.value

        let after = try #require(session.project.agentThread?.turns.first { $0.id == musicTurn.id }?.changes.first)
        #expect(after == kept.agentThread?.turns.first { $0.id == musicTurn.id }?.changes.first)
        #expect(after.review == .kept)
        let refusal = try #require(section[ai: "expectedRefusal"].aiString)
        let revision = session.project.agentThread?.turns.last
        #expect((revision?.steps ?? []).contains { !$0.ok && $0.digest.contains(refusal) })
        #expect(noteCount(section[ai: "expectedNote"].aiString, in: revision) == 1)
    }

    private actor Availability {
        private var ready = true
        private var hold: AsyncStream<Void>?
        private var entered: AsyncStream<Void>.Continuation?

        func set(ready: Bool) { self.ready = ready }
        /// The next status check signals `entered`, then waits until `released` yields.
        func holdNextCheck(entered: AsyncStream<Void>.Continuation, released: AsyncStream<Void>) {
            self.entered = entered
            hold = released
        }
        func status() async -> ConnectorStatus {
            if let hold, let entered {
                self.hold = nil
                self.entered = nil
                entered.yield(())
                for await _ in hold { break }
            }
            return ready ? .ready : .unavailable(reason: "The connector is offline.")
        }
    }

    /// X1: an answer accepted for a parked turn whose preflight then fails never goes out. It is dropped and quoted once, and
    /// a later, unrelated send isn't aimed by it.
    @Test func anAnswerWhosePreflightFailedIsDroppedAndQuoted() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.steerNotSent
        let availability = Availability()
        let replies = section[ai: "initialReplies"].aiArray + section[ai: "musicReplies"].aiArray + [section[ai: "reviseQuestion"]]
            + section[ai: "nextReplies"].aiArray
        let connector = ScriptedConnector(script: replies.map { reply in { _, model in RawCompletion(object: reply, model: model, stop: .complete) } },
                                          availability: { await availability.status() })
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(), connector: connector, model: "fixture")
        var notices: [String] = []
        session.onNotSent = { notices.append($0) }
        await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))
        await session.send(.init(text: try #require(section[ai: "musicRequest"].aiString)))
        let turns = try #require(session.project.agentThread?.turns)
        let hook = try #require(turns.first?.changes.first)
        let music = try #require(turns.last?.changes.first)
        await session.send(.init(text: try #require(section[ai: "reviseRequest"].aiString), aim: .change(turns[0].id, change: hook.id)))
        guard case .question = session.status else { Issue.record("Expected a waiting question, got \(session.status)"); return }

        await availability.set(ready: false)
        await session.send(.init(text: try #require(section[ai: "steerRequest"].aiString), aim: .change(turns[1].id, change: music.id)))
        guard case .unavailable = session.status else { Issue.record("Expected the connector to be unavailable, got \(session.status)"); return }
        #expect(notices == [try #require(section[ai: "expectedNotice"].aiString)])

        await availability.set(ready: true)
        let next = try #require(section[ai: "nextRequest"].aiString)
        await session.send(.init(text: next))
        let last = try #require(session.project.agentThread?.turns.last)
        #expect(last.request.text == next)
        #expect(last.request.aim?.kind == .clip)
        #expect(notices.count == 1)
    }

    /// X1: a steer accepted while a turn runs is dropped and quoted once when the turn is stopped before it went out.
    @Test func aSteerForAStoppedTurnIsDroppedAndQuoted() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.steerNotSent
        let gated = gatedScript(section[ai: "initialReplies"].aiArray + section[ai: "nextReplies"].aiArray, gate: 0)
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(script: gated.script), model: "fixture")
        var notices: [String] = []
        session.onNotSent = { notices.append($0) }
        let request = try #require(section[ai: "initialRequest"].aiString)
        let running = Task { await session.send(.init(text: request)) }
        for await _ in gated.entered { break }
        await session.steer(.init(text: try #require(section[ai: "steerRequest"].aiString)))
        session.stop()
        gated.release.yield(())
        await running.value
        #expect(session.status == .stopped)
        #expect(notices == [try #require(section[ai: "expectedNotice"].aiString)])

        let next = try #require(section[ai: "nextRequest"].aiString)
        await session.send(.init(text: next))
        #expect(session.project.agentThread?.turns.last?.request.text == next)
        #expect(notices.count == 1)
    }

    /// X2: Resume reads the live thread after its preflight and never writes back one captured before it. A Keep made while
    /// the preflight waited stays.
    @Test func resumeKeepsAKeepMadeWhileItsPreflightWaited() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.steerNotSent
        let availability = Availability()
        let replies = section[ai: "initialReplies"].aiArray + section[ai: "musicReplies"].aiArray + [section[ai: "reviseQuestion"]]
            + section[ai: "nextReplies"].aiArray
        let connector = ScriptedConnector(script: replies.map { reply in { _, model in RawCompletion(object: reply, model: model, stop: .complete) } },
                                          availability: { await availability.status() })
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))
        await session.send(.init(text: try #require(section[ai: "musicRequest"].aiString)))
        let turns = try #require(session.project.agentThread?.turns)
        let hook = try #require(turns.first?.changes.first)
        let music = try #require(turns.last?.changes.first)
        await session.send(.init(text: try #require(section[ai: "reviseRequest"].aiString), aim: .change(turns[0].id, change: hook.id)))
        guard case .question = session.status else { Issue.record("Expected a waiting question, got \(session.status)"); return }

        let (entered, enter) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        await availability.holdNextCheck(entered: enter, released: released)
        let answering = Task { await session.send(.init(text: "Takeaway")) }
        for await _ in entered { break }
        let kept = try AgentTurns.keepChange(session.project, turnId: turns[1].id, changeId: music.id)
        session.updateProject(kept)
        release.yield(())
        await answering.value

        let musicTurn = session.project.agentThread?.turns.first { $0.id == turns[1].id }
        #expect(musicTurn?.changes.first?.review == .kept)
        #expect(musicTurn?.changes.first == kept.agentThread?.turns.first { $0.id == turns[1].id }?.changes.first)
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
