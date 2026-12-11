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
        struct PaidVoice: Decodable {
            let request: String
            let replies: [JSONValue]
            let expectedLabels: [String]
            let placedTakeB: JSONValue
        }
        struct PaidBed: Decodable {
            let request: String
            let replies: [JSONValue]
            let expectedOfferVersion: String
            let expectedQuoteUSD: String
        }
        let project: JSONValue
        let reviseVersionsStayOnChange: JSONValue
        let claudeReviseKeepsOneRow: JSONValue
        let chooseWhileParked: JSONValue
        let delayedPurchaseAfterWithdraw: JSONValue
        let reviseQuotesOnly: JSONValue
        let proposeHooks: ProposeHooks
        let claudePicksFirst: ClaudeFirst
        let claudeSkipsFlaggedMusic: ClaudeMusic
        let claudeSkipsCheckedHook: ClaudeHook
        let reviseReplacesSet: ReviseSet
        let paidVoiceAlternates: PaidVoice
        let paidBedMusicVersions: PaidBed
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
                var threw = false
                do {
                    _ = try await HarnessTools.call(.proposeTimeline, arguments: entry.args, project: project, shared: shared)
                } catch is HarnessError {
                    threw = true
                }
                #expect(threw, "Expected invalid case '\(entry.name)' to be refused")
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

    @Test func aRevisionMadeOnlyOfOffersReplacesTheSet() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.reviseQuotesOnly
        let replies = section[ai: "initialReplies"].aiArray + section[ai: "reviseReplies"].aiArray
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: replies), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))
        let turn = try #require(session.project.agentThread?.turns.first)
        let original = try #require(turn.changes.first)
        let oldOffers = Set(turn.offers.map(\.id))
        #expect(oldOffers.count == 2)

        await session.send(.init(text: try #require(section[ai: "reviseRequest"].aiString), aim: .change(turn.id, change: original.id)))
        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        let after = try #require(saved.agentThread?.turns.first)
        let revised = try #require(after.changes.first { $0.id == original.id })
        #expect(revised.reviewVersion == section[ai: "expectedVersion"].aiInt)
        #expect(revised.alternates?.map(\.label) == section[ai: "expectedLabels"].aiArray.compactMap(\.aiString))
        // The new versions' offers live on the row's own turn, where preview, choose and withdraw look for them.
        let newOffers = revised.alternates?.compactMap(\.offerId) ?? []
        #expect(newOffers.count == 2)
        #expect(newOffers.allSatisfy { id in after.offers.contains { $0.id == id && $0.state == .offered } })
        #expect(after.offers.filter { oldOffers.contains($0.id) }.allSatisfy { $0.state == .declined })
        #expect(throws: AgentTurns.Refusal.unavailable("Generate this version before keeping it.")) {
            try AgentTurns.chooseAlternate(saved, turnId: turn.id, changeId: revised.id, alternateId: "B")
        }
    }

    @Test func aPurchaseStillRunningWhenItsVersionIsWithdrawnKeepsItsReceipt() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.delayedPurchaseAfterWithdraw
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: section[ai: "replies"].aiArray), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "request"].aiString)))
        let turn = try #require(session.project.agentThread?.turns.first)
        let change = try #require(turn.changes.first)
        let offerA = try #require(change.alternates?.first { $0.id == "A" }?.offerId)
        let offerB = try #require(change.alternates?.first { $0.id == "B" }?.offerId)
        func usd(_ key: String) throws -> Decimal {
            let text = try #require(section[ai: key][ai: "usd"].aiString)
            return try #require(Decimal(string: text))
        }
        let usdA = try usd("receiptA"), usdB = try usd("receiptB")
        let boughtA = try #require(AgentOffers.recordPurchase(session.project, offerID: offerA, assetID: section[ai: "receiptA"][ai: "assetId"].aiString,
                                                              title: "Version A", usd: usdA, at: Date()))
        // B's purchase is still running when the creator keeps A, which declines B's offer.
        let keptA = try AgentTurns.chooseAlternate(boughtA, turnId: turn.id, changeId: change.id, alternateId: "A")
        #expect(keptA.agentThread?.turns.first?.offers.first { $0.id == offerB }?.state == .declined)

        let assetB = try #require(section[ai: "receiptB"][ai: "assetId"].aiString)
        let settled = try #require(AgentOffers.recordPurchase(keptA, offerID: offerB, assetID: assetB, title: "Version B",
                                                               usd: usdB, at: Date()))
        let saved = try ProjectJSON.decode(ProjectJSON.encode(settled))
        let after = try #require(saved.agentThread?.turns.first)
        let offer = try #require(after.offers.first { $0.id == offerB })
        #expect(offer.state == .bought)
        #expect(offer.assetId == assetB)
        let spent = after.events.filter { $0.kind == .bought }.compactMap { event in
            event.undoName.lastIndex(of: "$").flatMap { Decimal(string: String(event.undoName[event.undoName.index(after: $0)...])) }
        }.reduce(0, +)
        let expectedSpent = section[ai: "expectedSpentUSD"].aiString.flatMap { Decimal(string: $0) }
        #expect(spent == expectedSpent)
        // The withdrawn version does not come back.
        #expect(after.changes.first?.alternates == nil)
        let row = try #require(after.changes.first)
        #expect(after.reviewState(for: row) == .kept)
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

    @Test func paidVoiceAlternatesQuoteLocallyWithoutSpendingAtDispatch() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.paidVoiceAlternates
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: section.replies), model: "fixture")
        await session.send(.init(text: section.request))

        let turn = try #require(session.project.agentThread?.turns.first)
        let change = try #require(turn.changes.first)
        let alternates = try #require(change.alternates)
        #expect(alternates.count == 2)
        #expect(alternates.map(\.label) == section.expectedLabels)
        #expect(alternates.allSatisfy { $0.offerId != nil })
        #expect(turn.offers.count == 2)
        #expect(turn.offers.allSatisfy { $0.state == .offered })
        var unavailable = false
        do {
            _ = try AgentTurns.chooseAlternate(session.project, turnId: turn.id, changeId: change.id, alternateId: "B")
        } catch AgentTurns.Refusal.unavailable {
            unavailable = true
        }
        #expect(unavailable)
    }

    /// Parity (#114): a music version whose bed must be made is a priced offer on both Cores, quoted on the story clip's
    /// rendered parts.
    @Test func aPaidBedMusicVersionIsQuotedOnTheClipsRenderedParts() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.paidBedMusicVersions
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: section.replies), model: "fixture")
        await session.send(.init(text: section.request))
        let turn = try #require(session.project.agentThread?.turns.first)
        let offer = try #require(turn.offers.first)
        #expect(turn.offers.count == 1)
        #expect(offer.kind == .generateMusic)
        #expect(offer.quoteUSD == section.expectedQuoteUSD)
        let versions = try #require(turn.changes.first?.alternates)
        #expect(versions.filter { $0.offerId != nil }.map(\.id) == [section.expectedOfferVersion])
        #expect(versions.first { $0.id == section.expectedOfferVersion }?.offerId == offer.id)
    }

    @MainActor private struct PaidVoiceSetup {
        let project: Project
        let turnID: String
        let changeID: String
        let offers: [String: String]
        let quotes: [String: Decimal]
        let asset: VoiceLabAsset
        let segment: VoiceLabSegment

        /// The project after Rewrite placed the synthetic take on top of `project`.
        func placed(on project: Project) -> Project {
            var placed = project
            placed.voiceLab.assets = (placed.voiceLab.assets ?? []) + [asset]
            placed.voiceLab.segments.append(segment)
            return placed
        }

        func buy(_ letter: String, in project: Project) throws -> Project {
            try #require(AgentOffers.recordPurchase(project, offerID: offers[letter] ?? "", assetID: asset.id, title: "Version \(letter)",
                                                    usd: quotes[letter] ?? 0, at: Date(), continuing: true))
        }
    }

    private func paidVoiceSetup() async throws -> PaidVoiceSetup {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.paidVoiceAlternates
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: section.replies), model: "fixture")
        await session.send(.init(text: section.request))
        let turn = try #require(session.project.agentThread?.turns.first)
        let change = try #require(turn.changes.first)
        var offers: [String: String] = [:], quotes: [String: Decimal] = [:]
        for alternate in change.alternates ?? [] {
            let offer = try #require(turn.offers.first { $0.id == alternate.offerId })
            offers[alternate.id] = offer.id
            quotes[alternate.id] = try #require(Decimal(string: offer.quoteUSD))
        }
        func decode<T: Decodable>(_ type: T.Type, _ value: JSONValue) throws -> T {
            try ProjectJSON.decoder().decode(type, from: JSONEncoder().encode(value))
        }
        return PaidVoiceSetup(project: session.project, turnID: turn.id, changeID: change.id, offers: offers, quotes: quotes,
                              asset: try decode(VoiceLabAsset.self, section.placedTakeB[ai: "asset"]),
                              segment: try decode(VoiceLabSegment.self, section.placedTakeB[ai: "segment"]))
    }

    /// #114 S3: Use Takes on version B's tagged Rewrite session binds the placed take as B's patch, without a separate
    /// edit, so preview, Keep B and per-change Undo play the bought take.
    @Test func aBoughtVoiceTakeBecomesItsVersionForPreviewKeepAndUndo() async throws {
        let setup = try await paidVoiceSetup()
        let bought = try setup.buy("B", in: setup.project)
        let bound = try AgentTurns.bindAlternateTake(bought, placed: setup.placed(on: bought), turnId: setup.turnID,
                                                     changeId: setup.changeID, alternateId: "B")
        // A still plays; B holds the take; the asset stays in the project and on the offer.
        #expect(bound.voiceLab.segments.isEmpty)
        #expect(bound.voiceLab.assets?.contains { $0.id == setup.asset.id } == true)
        let row = try #require(bound.agentThread?.turns.first?.changes.first)
        #expect(row.chosenAlternate == "A")
        #expect(row.patch.isEmpty)
        #expect(row.alternates?.first { $0.id == "B" }?.patch.contains { $0.path == "/voiceLab/segments[id=vl-alt-b]" } == true)
        let offer = bound.agentThread?.turns.first?.offers.first { $0.id == setup.offers["B"] }
        #expect(offer?.state == .bought)
        #expect(offer?.assetId == setup.asset.id)

        let preview = try AgentTurns.previewAlternate(bound, turnId: setup.turnID, changeId: setup.changeID, alternateId: "B")
        #expect(preview.voiceLab.segments.map(\.id) == [setup.segment.id])
        let kept = try ProjectJSON.decode(ProjectJSON.encode(
            AgentTurns.chooseAlternate(bound, turnId: setup.turnID, changeId: setup.changeID, alternateId: "B")))
        #expect(kept.voiceLab.segments.map(\.id) == [setup.segment.id])
        #expect(kept.agentThread?.turns.first?.changes.first?.alternates == nil)
        let undone = try AgentTurns.undo(kept, plan: AgentTurns.planUndo(kept, turnId: setup.turnID, changeId: setup.changeID))
        #expect(undone.voiceLab.segments.isEmpty)
        #expect(undone.voiceLab.assets?.contains { $0.id == setup.asset.id } == true)
        #expect(undone.agentThread?.turns.first?.offers.first { $0.id == setup.offers["B"] }?.state == .bought)
    }

    /// Binding the version that plays puts its take in the project at once, in the same step.
    @Test func bindingThePlayingVersionPlaysItsTake() async throws {
        let setup = try await paidVoiceSetup()
        let bought = try setup.buy("A", in: setup.project)
        let placed = setup.placed(on: bought)
        let bound = try AgentTurns.bindAlternateTake(bought, placed: placed, turnId: setup.turnID, changeId: setup.changeID, alternateId: "A")
        #expect(bound.voiceLab.segments.map(\.id) == [setup.segment.id])
        let row = try #require(bound.agentThread?.turns.first?.changes.first)
        #expect(row.patch == row.alternates?.first { $0.id == "A" }?.patch)
        #expect(row.patch.contains { $0.path == "/voiceLab/segments[id=vl-alt-b]" })
        let undone = try AgentTurns.undo(bound, plan: AgentTurns.planUndo(bound, turnId: setup.turnID, changeId: setup.changeID))
        #expect(undone.voiceLab.segments.isEmpty)
    }

    /// S8 with a take: a version withdrawn while its take was made keeps the receipt and asset, and nothing is bound.
    @Test func aTakeForAWithdrawnVersionIsNotBoundAndKeepsItsReceipt() async throws {
        let setup = try await paidVoiceSetup()
        let boughtB = try setup.buy("B", in: setup.project)
        let placed = setup.placed(on: boughtB)
        let bound = try AgentTurns.bindAlternateTake(boughtB, placed: placed, turnId: setup.turnID, changeId: setup.changeID, alternateId: "B")
        let keptB = try AgentTurns.chooseAlternate(bound, turnId: setup.turnID, changeId: setup.changeID, alternateId: "B")
        let lateA = try setup.buy("A", in: keptB)
        var refusal: AgentTurns.Refusal?
        do {
            _ = try AgentTurns.bindAlternateTake(lateA, placed: placed, turnId: setup.turnID,
                                                 changeId: setup.changeID, alternateId: "A")
        } catch let error as AgentTurns.Refusal { refusal = error }
        #expect(refusal == .unavailable(AgentTurns.withdrawnTake))
        #expect(lateA.agentThread?.turns.first?.offers.first { $0.id == setup.offers["A"] }?.state == .bought)
    }
}
