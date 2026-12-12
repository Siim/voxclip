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
        let lateReceiptOnDeclinedOffer: JSONValue
        let musicBedQuote: JSONValue
        let reviseAfterKeep: JSONValue
        let steerAfterKeep: JSONValue
        let steerNotSent: JSONValue
        let answerAfterChange: JSONValue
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
        gatedScript(replies, gates: [gate])
    }

    /// Each gated reply signals `entered`, then waits for one `release`.
    private func gatedScript(_ replies: [JSONValue], gates: Set<Int>)
        -> (script: [ScriptedConnector.Reply], entered: AsyncStream<Void>, release: AsyncStream<Void>.Continuation) {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let script: [ScriptedConnector.Reply] = replies.enumerated().map { index, reply in
            guard gates.contains(index) else { return { _, model in RawCompletion(object: reply, model: model, stop: .complete) } }
            return { _, model in
                started.yield(())
                for await _ in released { break }
                return RawCompletion(object: reply, model: model, stop: .complete)
            }
        }
        return (script, entered, release)
    }

    /// The refusal line a turn shows when its revision was refused (#114 T4).
    private func refusalLineCount(_ refusal: String, in turn: AgentTurn?) -> Int {
        (turn?.check?.lines ?? []).filter { $0 == "Couldn't make this change: \(refusal)" }.count
    }

    /// #114 T4: a Revise turn's aimed row kept while it ran (the apps block Keep then, so only a race gets here) makes the
    /// revision stale. It is refused, the kept row stays, and the Revise turn says why once.
    @Test func aRevisionOfARowKeptWhileItRanIsRefusedAsStale() async throws {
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
        #expect(refusalLineCount(refusal, in: revision) == 1)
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
        #expect(refusalLineCount(refusal, in: retried) == 1)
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
        #expect(refusalLineCount(refusal, in: revision) == 1)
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

    /// X1, Z8: an answer accepted for a parked turn whose preflight then fails never goes out. It is dropped and quoted once,
    /// the question reopens on the same turn, and the next answer resumes that turn without the dropped answer's aim.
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
        session.onNotice = { notices.append($0) }
        await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))
        await session.send(.init(text: try #require(section[ai: "musicRequest"].aiString)))
        let turns = try #require(session.project.agentThread?.turns)
        let hook = try #require(turns.first?.changes.first)
        let music = try #require(turns.last?.changes.first)
        await session.send(.init(text: try #require(section[ai: "reviseRequest"].aiString), aim: .change(turns[0].id, change: hook.id)))
        guard case .question = session.status else { Issue.record("Expected a waiting question, got \(session.status)"); return }

        await availability.set(ready: false)
        await session.send(.init(text: try #require(section[ai: "steerRequest"].aiString), aim: .change(turns[1].id, change: music.id)))
        guard case .question = session.status else { Issue.record("Expected the question to reopen, got \(session.status)"); return }
        #expect(notices == [try #require(section[ai: "expectedNotice"].aiString)])

        await availability.set(ready: true)
        let revise = try #require(session.project.agentThread?.turns.last)
        await session.send(.init(text: try #require(section[ai: "nextRequest"].aiString)))
        let last = try #require(session.project.agentThread?.turns.last)
        #expect(last.id == revise.id)
        #expect(last.request.aim == .change(turns[0].id, change: hook.id))
        #expect(session.project.agentThread?.turns.first { $0.id == turns[1].id }?.changes.first == music)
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
        session.onNotice = { notices.append($0) }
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

    /// Y4: a connector that reports its own cancellation, with no Stop and no task cancellation, ends the turn as stopped. A
    /// steer waiting for it is dropped and quoted once; it never becomes a request of its own.
    @Test func aSteerWaitingWhenTheConnectorCancelsIsDroppedAndQuoted() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.steerNotSent
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        var script: [ScriptedConnector.Reply] = [{ _, _ in
            started.yield(())
            for await _ in released { break }
            throw LLMError.cancelled
        }]
        script += section[ai: "nextReplies"].aiArray.map { reply in { _, model in RawCompletion(object: reply, model: model, stop: .complete) } }
        let connector = ScriptedConnector(script: script)
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(), connector: connector, model: "fixture")
        var notices: [String] = []
        session.onNotice = { notices.append($0) }
        let request = try #require(section[ai: "initialRequest"].aiString)
        let running = Task { await session.send(.init(text: request)) }
        for await _ in entered { break }
        let steer = try #require(section[ai: "steerRequest"].aiString)
        await session.steer(.init(text: steer))
        release.yield(())
        await running.value
        #expect(session.status == .stopped)
        #expect(await connector.requests.count == 1)
        #expect(notices == [try #require(section[ai: "expectedNotice"].aiString)])

        let next = try #require(section[ai: "nextRequest"].aiString)
        await session.send(.init(text: next))
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains(next) == true)
        #expect(requests.last?.instruction.contains(steer) == false)
        #expect(notices.count == 1)
    }

    /// Y5: a steer counts as sent only when its request goes out. Stopped while the between-step check waits, and that check
    /// then says ready, the steer is dropped and quoted once, and no request carries it.
    @Test func aSteerStoppedDuringTheBetweenStepCheckIsDroppedAndQuoted() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.steerNotSent
        let looking = try #require(replay.steerAfterKeep[ai: "reviseReplies"].aiArray.first)
        let gated = gatedScript([looking] + section[ai: "nextReplies"].aiArray, gate: 0)
        let availability = Availability()
        let connector = ScriptedConnector(script: gated.script, availability: { await availability.status() })
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(), connector: connector, model: "fixture")
        var notices: [String] = []
        session.onNotice = { notices.append($0) }
        let request = try #require(section[ai: "initialRequest"].aiString)
        let running = Task { await session.send(.init(text: request)) }
        for await _ in gated.entered { break }
        await session.steer(.init(text: try #require(section[ai: "steerRequest"].aiString)))
        let (checking, checkStarted) = AsyncStream<Void>.makeStream()
        let (checked, finishCheck) = AsyncStream<Void>.makeStream()
        await availability.holdNextCheck(entered: checkStarted, released: checked)
        gated.release.yield(())
        for await _ in checking { break }
        session.stop()
        finishCheck.yield(())
        await running.value
        #expect(session.status == .stopped)
        #expect(await connector.requests.count == 1)
        #expect(notices == [try #require(section[ai: "expectedNotice"].aiString)])
    }

    /// A turn whose request asks a question while a steer waits for it: the steer stays behind the question, unsent.
    private func questionWithASteerBehindIt(_ section: JSONValue, availability: Availability)
        async throws -> (session: AgentChatSession, connector: ScriptedConnector, notices: () -> [String]) {
        let gated = gatedScript([section[ai: "reviseQuestion"]] + section[ai: "nextReplies"].aiArray, gate: 0)
        let connector = ScriptedConnector(script: gated.script, availability: { await availability.status() })
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)),
                                           shared: SharedResources.locate(), connector: connector, model: "fixture")
        final class Notices { var said: [String] = [] }
        let notices = Notices()
        session.onNotice = { notices.said.append($0) }
        let request = try #require(section[ai: "initialRequest"].aiString)
        let running = Task { await session.send(.init(text: request)) }
        for await _ in gated.entered { break }
        await session.steer(.init(text: try #require(section[ai: "steerRequest"].aiString)))
        gated.release.yield(())
        await running.value
        guard case .question = session.status else { throw CancellationError() }
        #expect(await connector.requests.count == 1)
        return (session, connector, { notices.said })
    }

    /// Y11, Z8: when the answer's Resume can't start, the steer that waited behind the question and the answer are both
    /// dropped and quoted once, in order. The question reopens on the same turn, so answering again resumes it and no turn is
    /// left running.
    @Test func aSteerBehindAQuestionIsDroppedWhenResumeFails() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let section = replay.steerNotSent
        let availability = Availability()
        let (session, connector, notices) = try await questionWithASteerBehindIt(section, availability: availability)
        let steer = try #require(section[ai: "steerRequest"].aiString)
        let question = try #require(section[ai: "reviseQuestion"][ai: "question"][ai: "text"].aiString)
        let answer = try #require(section[ai: "reviseQuestion"][ai: "question"][ai: "answers"].aiArray.first?.aiString)
        let parked = try #require(session.project.agentThread?.turns.last)

        await availability.set(ready: false)
        await session.send(.init(text: answer))
        guard case .question(let reopened) = session.status else { Issue.record("Expected the question to reopen, got \(session.status)"); return }
        #expect(reopened.text == question)
        #expect(notices() == [AgentChatSession.notSentNotice([steer, answer])])

        await availability.set(ready: true)
        await session.send(.init(text: answer))
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains(answer) == true)
        #expect(requests.last?.instruction.contains(steer) == false)
        #expect(session.project.agentThread?.turns.map(\.id) == [parked.id])
        #expect(session.project.agentThread?.turns.contains { $0.state == .running } == false)
        #expect(notices().count == 1)
    }

    /// A turn parked on `answerAfterChange`'s question, with its steer waiting behind it when `steer` is set.
    private func pausedQuestion(_ section: JSONValue, steer: Bool = false, extraReplies: [JSONValue] = [], gates: Set<Int> = [0],
                                answerReplies: [JSONValue]? = nil,
                                availability: @escaping @Sendable () async -> ConnectorStatus = { .ready },
                                prepare: (inout Project) -> Void = { _ in })
        async throws -> (session: AgentChatSession, connector: ScriptedConnector, notices: () -> [String],
                         entered: AsyncStream<Void>, release: AsyncStream<Void>.Continuation) {
        let gated = gatedScript([section[ai: "question"]] + (answerReplies ?? section[ai: "answerReplies"].aiArray) + extraReplies, gates: gates)
        let connector = ScriptedConnector(script: gated.script, availability: availability)
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        var project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        prepare(&project)
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        final class Notices { var said: [String] = [] }
        let notices = Notices()
        session.onNotice = { notices.said.append($0) }
        let request = try #require(section[ai: "request"].aiString)
        let running = Task { await session.send(.init(text: request)) }
        for await _ in gated.entered { break }
        if steer { await session.steer(.init(text: try #require(section[ai: "steerRequest"].aiString))) }
        gated.release.yield(())
        await running.value
        guard case .question = session.status else { throw CancellationError() }
        return (session, connector, { notices.said }, gated.entered, gated.release)
    }

    /// #114 round 6: a paused question blocks nothing, so its answer checks once that the project still matches what the
    /// turn parked over. Unchanged, the same turn resumes with the answer.
    @Test func anAnswerResumesThePausedTurnWhenNothingChanged() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, connector, notices, _, _) = try await pausedQuestion(section)
        let parked = try #require(session.project.agentThread?.turns.last)
        await session.send(.init(text: try #require(section[ai: "answer"].aiString)))
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains(try #require(section[ai: "restartMessage"].aiString)) == false)
        #expect(session.project.agentThread?.turns.map(\.id) == [parked.id])
        #expect(session.status == .finished)
        #expect(notices().isEmpty)
    }

    /// #114 round 6: an answer given after the project changed closes the paused turn (its transcript stays, marked stopped),
    /// drops and quotes the steer that waited behind it, and starts a new request from the answer that carries the question.
    @Test func anAnswerAfterAChangeStartsAgainFromIt() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, connector, notices, _, _) = try await pausedQuestion(section, steer: true)
        let parked = try #require(session.project.agentThread?.turns.last)
        var changed = session.project
        changed.edits.cutWordIds.append(try #require(section[ai: "cutWordId"].aiString))
        session.updateProject(changed)

        let answer = try #require(section[ai: "answer"].aiString)
        await session.send(.init(text: answer))
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains(try #require(section[ai: "restartMessage"].aiString)) == true)
        #expect(requests.last?.instruction.contains(try #require(section[ai: "steerRequest"].aiString)) == false)
        let turns = session.project.agentThread?.turns ?? []
        #expect(turns.count == 2)
        #expect(turns.first { $0.id == parked.id }?.state == .stopped)
        #expect(turns.last?.id != parked.id)
        #expect(turns.last?.request.text == answer)
        #expect(session.status == .finished)
        #expect(notices() == [try #require(section[ai: "expectedNotice"].aiString)])
    }

    /// The paused project with one more clip that a Find Clips run recorded as its own turn after the question (#114 Z13).
    private func withAFindClipsRun(_ project: Project) throws -> Project {
        var next = project
        var clip = try #require(next.edits.clips.first)
        clip.id = "clip-found"
        next.edits.clips.append(clip)
        next.recordClipProposal(addedSince: project, title: "Find Clips", mode: .propose)
        #expect(next.agentThread?.turns.last?.kind == .run)
        return next
    }

    /// Z13: the paused turn is found by its ID, so a Find Clips run appended after it leaves the question stoppable.
    @Test func stopReachesAPausedTurnThatAFindClipsRunFollowed() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, _, _, _, _) = try await pausedQuestion(section)
        let parked = try #require(session.project.agentThread?.turns.last)
        session.updateProject(try withAFindClipsRun(session.project))

        session.stop()
        #expect(session.status == .stopped)
        #expect(session.project.agentThread?.turns.first { $0.id == parked.id }?.state == .stopped)
        #expect(session.project.agentThread?.turns.last?.kind == .run)
    }

    /// Z13: an answer after a Find Clips run starts again from the answer; the paused turn stops even though it isn't last.
    @Test func anAnswerAfterAFindClipsRunStartsAgain() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, connector, notices, _, _) = try await pausedQuestion(section)
        let parked = try #require(session.project.agentThread?.turns.last)
        session.updateProject(try withAFindClipsRun(session.project))

        let answer = try #require(section[ai: "answer"].aiString)
        await session.send(.init(text: answer))
        #expect(await connector.requests.count == 2)
        let turns = session.project.agentThread?.turns ?? []
        #expect(turns.map(\.kind) == [.agent, .run, .agent])
        #expect(turns.first { $0.id == parked.id }?.state == .stopped)
        #expect(turns.last?.request.text == answer)
        #expect(notices() == [try #require(section[ai: "restartNotice"].aiString)])
    }

    /// A thread-safe count of status checks, so a test can answer each check in turn.
    private final class Checks: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
    }

    /// A picture mark on the replay project's first clip, at its first word.
    private func markOnFirstClip(_ project: Project) throws -> AgentAim {
        let clip = try #require(project.edits.clips.first)
        let word = try #require(ProjectClock.build(project).words.first { $0.id == clip.startWordId })
        let json = """
        {"kind":"mark","clipId":"\(clip.id)","seconds":0,"shape":{"kind":"box","x":0.25,"y":0.25,"w":0.5,"h":0.5},\
        "recordingKey":"\(project.media.source.footageKey)","sourceSeconds":\(word.start + 0.05)}
        """
        return try JSONDecoder().decode(AgentAim.self, from: Data(json.utf8))
    }

    /// #114 R10: the answer checks the project at its handoff, in the same step as the send. An edit made while its marked
    /// picture is prepared starts it again, and the steer that waited behind the question never leaves.
    @Test func anEditWhileTheAnswersPictureIsPreparedStartsItAgain() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, connector, notices, _, _) = try await pausedQuestion(section, steer: true)
        await connector.setImageSupport(true)
        let parked = try #require(session.project.agentThread?.turns.last)
        let (framing, frameStarted) = AsyncStream<Void>.makeStream()
        let (framed, finishFrame) = AsyncStream<Void>.makeStream()
        session.markedFrame = { _ in
            frameStarted.yield(())
            for await _ in framed { break }
            return LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        }
        let answer = try #require(section[ai: "answer"].aiString)
        let mark = try markOnFirstClip(session.project)
        let answering = Task { await session.send(.init(text: answer, aim: mark)) }
        for await _ in framing { break }
        var changed = session.project
        changed.edits.cutWordIds.append(try #require(section[ai: "cutWordId"].aiString))
        session.updateProject(changed)
        finishFrame.yield(())
        finishFrame.finish()
        await answering.value

        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains(try #require(section[ai: "restartMessage"].aiString)) == true)
        #expect(requests.last?.instruction.contains(try #require(section[ai: "steerRequest"].aiString)) == false)
        let turns = session.project.agentThread?.turns ?? []
        #expect(turns.first { $0.id == parked.id }?.state == .stopped)
        #expect(turns.last?.request.text == answer)
        #expect(notices() == [try #require(section[ai: "expectedNotice"].aiString)])
    }

    /// #114 R4: a post caption is part of the project, so editing only it starts the answer again and the steer that waited
    /// behind the question never leaves.
    @Test func aPostCaptionEditStartsTheAnswerAgain() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, connector, notices, _, _) = try await pausedQuestion(section, steer: true)
        var changed = session.project
        changed.share.captions["full"] = "A post caption the creator wrote."
        session.updateProject(changed)

        await session.send(.init(text: try #require(section[ai: "answer"].aiString)))
        let steer = try #require(section[ai: "steerRequest"].aiString)
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains(try #require(section[ai: "restartMessage"].aiString)) == true)
        #expect(requests.contains { $0.instruction.contains(steer) } == false)
        #expect(notices() == [try #require(section[ai: "expectedNotice"].aiString)])
    }

    /// #114 R13: the same cuts in another order are the same project, so the answer resumes its turn.
    @Test func theSameCutsInAnotherOrderResumeTheAnswer() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, connector, notices, _, _) = try await pausedQuestion(section, prepare: { project in
            project.edits.cutWordIds = ["w2", "w3"]
        })
        let parked = try #require(session.project.agentThread?.turns.last)
        var reordered = session.project
        reordered.edits.cutWordIds = ["w3", "w2"]
        session.updateProject(reordered)

        await session.send(.init(text: try #require(section[ai: "answer"].aiString)))
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains(try #require(section[ai: "restartMessage"].aiString)) == false)
        #expect(session.project.agentThread?.turns.map(\.id) == [parked.id])
        #expect(notices().isEmpty)
    }

    /// #114 R2: an answer goes only to the question it was given for, and only once. A second click while the first is out
    /// does nothing, and a card left from another question does nothing either.
    @Test func aSecondAnswerToTheSameQuestionIsIgnored() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, connector, _, entered, release) = try await pausedQuestion(section, gates: [0, 1])
        let parked = try #require(session.pausedTurnID)
        let answer = try #require(section[ai: "answer"].aiString)
        let first = Task { await session.answer(.init(text: answer), toQuestionOf: parked) }
        for await _ in entered { break }
        await session.answer(.init(text: "Result"), toQuestionOf: parked)
        release.yield(())
        await first.value
        #expect(await connector.requests.count == 2)
        #expect(session.status == .finished)
        await session.answer(.init(text: "Result"), toQuestionOf: parked)
        #expect(await connector.requests.count == 2)
    }

    /// #114 R12: a failed status check between the answer's steps drops the steer that waited behind the question and quotes
    /// it, so a later resume never sends it as a request of its own.
    @Test func aFailedCheckBetweenAnswerStepsDropsTheWaitingSteer() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let checks = Checks()
        let more: JSONValue = .object(["say": .string("Looking at the opening."), "calls": .array([]), "done": .bool(false)])
        let done: JSONValue = .object(["say": .string("Opening on the takeaway."), "calls": .array([]), "done": .bool(true)])
        let (session, connector, notices, _, _) = try await pausedQuestion(
            section, steer: true, answerReplies: [more, done],
            availability: { checks.next() == 3 ? .unavailable(reason: "Signed out for a moment.") : .ready })
        await session.send(.init(text: try #require(section[ai: "answer"].aiString)))
        let steer = try #require(section[ai: "steerRequest"].aiString)
        guard case .unavailable = session.status else { Issue.record("Expected the failed check, got \(session.status)"); return }
        #expect(notices() == [AgentChatSession.notSentNotice([steer])])

        await session.resume()
        let requests = await connector.requests
        #expect(requests.contains { $0.instruction.contains(steer) } == false)
        #expect(session.project.agentThread?.turns.contains { $0.request.text == steer } == false)
    }

    /// #114 R6: the billing changed to an API key while the question waited. The question stays open behind the approval,
    /// with its answer neither sent nor quoted; after Allow it opens again, and answering again checks the project.
    @Test func aBillingChangeKeepsTheQuestionOpenBehindTheApproval() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, connector, notices, _, _) = try await pausedQuestion(section, steer: true)
        let parked = try #require(session.pausedTurnID)
        await connector.setSignIn("api_key")
        var changed = session.project
        changed.edits.cutWordIds.append(try #require(section[ai: "cutWordId"].aiString))
        session.updateProject(changed)

        let answer = try #require(section[ai: "answer"].aiString)
        await session.answer(.init(text: answer), toQuestionOf: parked)
        guard case .approvalRequired(let approval) = session.status else { Issue.record("Expected approval, got \(session.status)"); return }
        #expect(await connector.requests.count == 1)
        #expect(notices().isEmpty)
        #expect(session.pausedTurnID == parked)

        await session.respond(to: approval, allow: true)
        #expect(session.status == .question(.init(text: "Open on the takeaway or the result?", answers: ["Takeaway", "Result"])))
        #expect(await connector.requests.count == 1)

        await session.answer(.init(text: answer), toQuestionOf: parked)
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains(try #require(section[ai: "restartMessage"].aiString)) == true)
        #expect(notices() == [try #require(section[ai: "expectedNotice"].aiString)])
    }

    /// #114 R6: declining the approval ends the paused turn cleanly: nothing goes out and the waiting steer is quoted.
    @Test func decliningTheApprovalEndsThePausedTurn() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, connector, notices, _, _) = try await pausedQuestion(section, steer: true)
        let parked = try #require(session.pausedTurnID)
        await connector.setSignIn("api_key")
        await session.answer(.init(text: try #require(section[ai: "answer"].aiString)), toQuestionOf: parked)
        guard case .approvalRequired(let approval) = session.status else { Issue.record("Expected approval, got \(session.status)"); return }

        await session.respond(to: approval, allow: false)
        #expect(session.status == .idle)
        #expect(session.pausedTurnID == nil)
        #expect(session.project.agentThread?.turns.first { $0.id == parked }?.state == .stopped)
        #expect(await connector.requests.count == 1)
        #expect(notices() == [AgentChatSession.notSentNotice([try #require(section[ai: "steerRequest"].aiString)])])
    }

    /// #114 R1: a paused turn whose row is gone, such as after an earlier snapshot came back, ends at once and quotes its
    /// waiting steer; no answer can reach it.
    @Test func aPausedTurnWhoseRowIsGoneEnds() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, connector, notices, _, _) = try await pausedQuestion(section, steer: true)
        let parked = try #require(session.pausedTurnID)
        var restored = session.project
        restored.agentThread?.turns.removeAll { $0.id == parked }
        session.updateProject(restored)

        #expect(session.status == .stopped)
        #expect(session.pausedTurnID == nil)
        #expect(notices() == [AgentChatSession.notSentNotice([try #require(section[ai: "steerRequest"].aiString)])])
        await session.answer(.init(text: try #require(section[ai: "answer"].aiString)), toQuestionOf: parked)
        #expect(await connector.requests.count == 1)
    }

    /// #114 R8: while an answer's check runs, the working aim is the answer's, so Revising follows it.
    @Test func theWorkingAimFollowsTheAnswerBeingChecked() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let checks = Checks()
        let (checking, checkStarted) = AsyncStream<Void>.makeStream()
        let (checked, finishCheck) = AsyncStream<Void>.makeStream()
        let (session, _, _, _, _) = try await pausedQuestion(section, availability: {
            guard checks.next() == 2 else { return .ready }
            checkStarted.yield(())
            for await _ in checked { break }
            return .ready
        })
        let parked = try #require(session.pausedTurnID)
        let aim = AgentAim.clip("clip-other")
        let answering = Task { await session.answer(.init(text: "Result", aim: aim), toQuestionOf: parked) }
        for await _ in checking { break }
        #expect(session.workingAim == aim)
        finishCheck.yield(())
        finishCheck.finish()
        await answering.value
        #expect(session.workingAim == nil)
    }

    /// Z3: Stop while the answer's request is out ends the resumed turn. The steer that waited behind the question is
    /// dropped and quoted once, the answer that went out is not, and a request the creator queued still goes out.
    @Test func stopDuringTheAnswersRequestDropsTheSteerThatWaited() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let queued = try #require(try replayNextRequest())
        let (session, connector, notices, entered, release) = try await pausedQuestion(
            section, steer: true, extraReplies: section[ai: "answerReplies"].aiArray, gates: [0, 1])
        let steer = try #require(section[ai: "steerRequest"].aiString)

        let answer = try #require(section[ai: "answer"].aiString)
        let answering = Task { await session.send(.init(text: answer)) }
        for await _ in entered { break }
        await session.send(.init(text: queued))
        session.stop()
        release.yield(())
        await answering.value

        let requests = await connector.requests
        #expect(requests.count == 3)
        #expect(requests.last?.instruction.contains(queued) == true)
        #expect(requests.contains { $0.instruction.contains(steer) } == false)
        #expect(notices() == [AgentChatSession.notSentNotice([steer])])
    }

    private func replayNextRequest() throws -> String? {
        try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").steerNotSent[ai: "nextRequest"].aiString
    }

    /// Y11: a new turn started while one is parked on a question ends the parked turn. The steer that waited behind the
    /// question is dropped and quoted once and never opens the new turn.
    @Test func aSteerBehindAQuestionIsDroppedWhenANewTurnStarts() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let section = replay.steerNotSent
        let (session, connector, notices) = try await questionWithASteerBehindIt(section, availability: Availability())
        let steer = try #require(section[ai: "steerRequest"].aiString)
        let parked = try #require(session.project.agentThread?.turns.last)

        let next = try #require(section[ai: "nextRequest"].aiString)
        await session.send(.init(text: next), startsNewTurn: true)
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains(next) == true)
        #expect(requests.last?.instruction.contains(steer) == false)
        #expect(session.project.agentThread?.turns.first { $0.id == parked.id }?.state == .stopped)
        #expect(notices() == [AgentChatSession.notSentNotice([steer])])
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
