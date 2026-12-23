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
            let offerKinds: [String?]?
            let emptyPatches: [Bool]?
            let musicQuoteUSD: String?
            let musicShapeDuckDb: Double?
            let refusal: String?
            let offRefusal: String?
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
        let paidVoiceLifecycle: JSONValue
        let paidVoiceABSameSlot: JSONValue
        let paidVoiceCrossClipEditDuringGen: JSONValue
        let paidMusicLifecycle: JSONValue
        let paidMusicABSameSlot: JSONValue
        let revisePaidItemRule: JSONValue
        let reviseReusingLettersAndLateBind: JSONValue
        let claudeModePaidVersions: JSONValue
        let parkedVersions: JSONValue
        let proposeHooks: ProposeHooks
        let claudePicksFirst: ClaudeFirst
        let claudeSkipsFlaggedMusic: ClaudeMusic
        let claudeSkipsCheckedHook: ClaudeHook
        let reviseReplacesSet: ReviseSet
    }

    @Test func theModelReadsTheTimelineShapeOnce() throws {
        let shared = try SharedResources.locate()
        let file = try String(contentsOf: shared.root.appendingPathComponent("schemas/agent-tools.schema.json"), encoding: .utf8)
        let proposal = try #require(HarnessTool.agentDefinitions(shared: shared).first { $0[ai: "name"].aiString == "propose_timeline" })[ai: "inputSchema"]
        func timelines(_ text: String) -> Int { text.components(separatedBy: "VoxClip harness timeline v2").count - 1 }
        #expect(timelines(file) == 4)
        let read = String(decoding: try JSONEncoder().encode(proposal), as: UTF8.self)
        #expect(timelines(read) == 2)
        let branches = proposal[ai: "oneOf"].aiArray
        try #require(branches.count == 2)
        let shape = try HarnessTool.alternateShape(shared: shared)
        for timeline in [branches[0], branches[1][ai: "properties"][ai: "timelines"][ai: "items"]] {
            let alternates = timeline[ai: "properties"][ai: "alternates"]
            #expect(alternates[ai: "maxItems"] == .number(2))
            #expect(alternates[ai: "items"][ai: "description"].aiString == shape)
            #expect(alternates[ai: "items"][ai: "properties"] == .null)
        }
        // #114 D1: the description names every key the schema file lets the holding timeline carry and a version can't, so a
        // later schema change can't widen the gap unnoticed.
        let full = try JSONDecoder().decode(JSONValue.self, from: Data(file.utf8))[ai: "$defs"][ai: "propose_timeline"][ai: "oneOf"].aiArray
        try #require(full.count == 2)
        func keys(_ node: JSONValue) -> Set<String> { Set(node[ai: "properties"].aiObject?.keys.map { $0 } ?? []) }
        var excluded = Set<String>()
        for parent in [full[0], full[1][ai: "properties"][ai: "timelines"][ai: "items"]] {
            excluded.formUnion(keys(parent).subtracting(keys(parent[ai: "properties"][ai: "alternates"][ai: "items"])))
        }
        // #114 F1: the "with no … of its own" clause names exactly those keys, no more and no fewer.
        let opening = try #require(shape.range(of: "with no "))
        let closing = try #require(shape.range(of: " of its own", range: opening.upperBound..<shape.endIndex))
        let named = Set(shape[opening.upperBound..<closing.lowerBound].components(separatedBy: ", ").flatMap { $0.components(separatedBy: " or ") })
        #expect(named == excluded, "\(named.sorted()) vs \(excluded.sorted())")
    }

    /// With paid versions off (0.1.0), a reply that holds one is refused as before #129, in the same words on both platforms.
    @Test(arguments: [false, true]) func alternatesValidationVectors(paidVersions: Bool) async throws {
        try await AgentPaidVersions.$override.withValue(paidVersions) { try await checkValidationVectors(paidVersions: paidVersions) }
    }

    @Test func paidVersionsAreOff() { #expect(!AgentPaidVersions.generationEnabled) }

    /// The whole request the model gets says versions are for free changes only while paid versions are off.
    @Test(arguments: [false, true]) func theModelIsToldAboutPaidVersionsOnlyWhileTheyAreOn(paidVersions: Bool) async throws {
        try await AgentPaidVersions.$override.withValue(paidVersions) {
            let fixture = try FixtureLoader.decode(ValidationCases.self, at: "fixtures/agent-chat/alternates-cases.json")
            let connector = ScriptedConnector(replies: [done("Nothing to change.")])
            let session = try AgentChatSession(project: ProjectJSON.decode(JSONEncoder().encode(fixture.project)),
                                               shared: SharedResources.locate(), connector: connector, model: "fixture")
            await session.send(.init(text: "Give me two ways to open this clip."))
            let request = try #require(await connector.requests.first)
            let text = request.system + "\n" + request.instruction
            #expect(text.contains("only for changes that need no purchase") == !paidVersions)
            #expect(text.contains("Only for changes that need no purchase: never a voice rewrite or a music bed that must be made.") == !paidVersions)
            #expect(text.contains("Voice rewrites and generated music beds may be offered as versions") == paidVersions)
            #expect(text.contains("May include voice rewrites or generated music beds") == paidVersions)
        }
    }

    /// A paid version Claude sends anyway: Claude is told why, the turn goes on, and the creator sees no error (as before #129).
    @Test func aPaidVersionInAReplyIsRefusedToTheModelOnly() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.paidVoiceABSameSlot
        let paid = JSONValue.object(["say": .string("Two voice options."), "done": .bool(false),
                                     "calls": try #require(section[ai: "replies"].aiArray.first)[ai: "calls"]])
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: [paid, done("I left the opening as it is.")]), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "request"].aiString)))
        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(turn.offers.isEmpty)
        #expect(turn.changes.isEmpty)
        #expect(turn.state != .failed)
        #expect(turn.steps.contains { !$0.ok && $0.digest.contains(AgentAlternates.freeOnly) })
        #expect(turn.summary == "I left the opening as it is.")
    }

    private func checkValidationVectors(paidVersions: Bool) async throws {
        let fixture = try FixtureLoader.decode(ValidationCases.self, at: "fixtures/agent-chat/alternates-cases.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(fixture.project))
        let shared = try SharedResources.locate()
        for entry in fixture.cases {
            let refused = paidVersions ? nil : entry.offRefusal
            if entry.valid, refused == nil {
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
                if let expectedKinds = entry.offerKinds {
                    let actualKinds: [String?] = alternates.map { alt in
                        guard let offerID = alt.offerId,
                              let offer = turn.offers.first(where: { $0.id == offerID }) else { return nil }
                        return offer.kind.rawValue
                    }
                    #expect(actualKinds == expectedKinds)
                }
                if let expectedEmpty = entry.emptyPatches {
                    let actualEmpty = alternates.map(\.patch.isEmpty)
                    #expect(actualEmpty == expectedEmpty)
                }
                if let expectedQuote = entry.musicQuoteUSD {
                    let musicOffer = try #require(turn.offers.first(where: { $0.kind == .generateMusic }))
                    #expect(musicOffer.quoteUSD == expectedQuote)
                }
                if let expectedDuck = entry.musicShapeDuckDb {
                    let musicOffer = try #require(turn.offers.first(where: { $0.kind == .generateMusic }))
                    #expect(musicOffer.musicShape?.duckDb == expectedDuck)
                }
            } else {
                var refusal: String?
                do {
                    _ = try await HarnessTools.call(.proposeTimeline, arguments: entry.args, project: project, shared: shared)
                } catch HarnessError.invalid(let message) {
                    refusal = message
                }
                #expect(refusal != nil, "Expected invalid case '\(entry.name)' to be refused")
                if let expected = refused ?? entry.refusal { #expect(refusal == expected, "Refusal for '\(entry.name)'") }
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
    @Test(arguments: [false, true]) func aRevisionMadeOnlyOfOffersIsRefused(paidVersions: Bool) async throws {
        try await AgentPaidVersions.$override.withValue(paidVersions) { try await checkRevisionOfOffers(paidVersions: paidVersions) }
    }

    private func checkRevisionOfOffers(paidVersions: Bool) async throws {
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
        let refusal = try #require(section[ai: paidVersions ? "expectedRefusal" : "offRefusal"].aiString)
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

    /// #114 V1, round 8: a Revise turn that asks a question ends there. It is finished with its transcript, nothing runs,
    /// and Stop has nothing to stop.
    @Test func aRevisionThatAsksAQuestionEndsItsTurn() async throws {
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
        guard case .question(let question) = session.status else { Issue.record("Expected a question, got \(session.status)"); return }
        let asked = try #require(session.project.agentThread?.turns.last)
        #expect(asked.state != .running)
        #expect(asked.completedAt != nil)
        #expect(session.liveTurnIDs(in: .running).isEmpty)
        #expect(session.openQuestion?.turn.id == asked.id)
        #expect(session.openQuestion?.question == question)

        session.stop()
        #expect(session.status == .question(question))
        #expect(session.project.agentThread?.turns.last == asked)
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

    /// X1, round 8: an answer whose preflight fails never goes out and changes nothing (r16: it waits in the quote, #112):
    /// the question's turn stays as it ended and the question stays answerable, so the next answer goes out as a new request that carries it.
    @Test func anAnswerWhosePreflightFailedLeavesTheQuestionOpen() async throws {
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
        guard case .question(let question) = session.status else { Issue.record("Expected a question, got \(session.status)"); return }
        let revise = try #require(session.project.agentThread?.turns.last)

        await availability.set(ready: false)
        await session.send(.init(text: try #require(section[ai: "steerRequest"].aiString), aim: .change(turns[1].id, change: music.id)))
        guard case .unavailable = session.status else { Issue.record("Expected the failed check, got \(session.status)"); return }
        #expect(session.project.agentThread?.turns.last == revise)
        #expect(session.openQuestion != nil)

        await availability.set(ready: true)
        let next = try #require(section[ai: "nextRequest"].aiString)
        await session.send(.init(text: next))
        let last = try #require(session.project.agentThread?.turns.last)
        #expect(last.id != revise.id)
        #expect(last.request.text == next)
        let requests = await connector.requests
        #expect(requests.last?.instruction.contains(AgentChatSession.answerMessage(question: question.text, answer: next)) == true)
        #expect(session.project.agentThread?.turns.first { $0.id == revise.id } == revise)
        #expect(session.project.agentThread?.turns.first { $0.id == turns[1].id }?.changes.first == music)
        // r16 (decision 2): the request whose check failed is in #112's quote, with its reason, to edit or dismiss.
        let refused = session.takeRefusedRequests()
        #expect(refused.map(\.request.text) == [try #require(section[ai: "steerRequest"].aiString)])
        #expect(refused.map(\.reason) == [AgentChatSession.checkFailedReason])
    }

    /// X1: a steer accepted while a turn runs is dropped and quoted once when the turn is stopped before it went out.
    @Test func aSteerForAStoppedTurnIsDroppedAndQuoted() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.steerNotSent
        let gated = gatedScript(section[ai: "initialReplies"].aiArray + section[ai: "nextReplies"].aiArray, gate: 0)
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(script: gated.script), model: "fixture")
        let request = try #require(section[ai: "initialRequest"].aiString)
        let running = Task { await session.send(.init(text: request)) }
        for await _ in gated.entered { break }
        await session.steer(.init(text: try #require(section[ai: "steerRequest"].aiString)))
        session.stop()
        gated.release.yield(())
        await running.value
        #expect(session.status == .stopped)
        let notices = quoted(session)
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
        let request = try #require(section[ai: "initialRequest"].aiString)
        let running = Task { await session.send(.init(text: request)) }
        for await _ in entered { break }
        let steer = try #require(section[ai: "steerRequest"].aiString)
        await session.steer(.init(text: steer))
        release.yield(())
        await running.value
        #expect(session.status == .stopped)
        #expect(await connector.requests.count == 1)
        let notices = quoted(session)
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
        let notices = quoted(session)
        #expect(notices == [try #require(section[ai: "expectedNotice"].aiString)])
    }

    /// r17 (R2, P3): a between-step check that fails, without Stop, ends the turn before it took its steer. The steer comes
    /// back in the quote with the check's reason and never goes out on its own; the message queued behind it is untouched and
    /// runs once the agent is ready again.
    @Test(.timeLimit(.minutes(5))) func aFailedBetweenStepCheckQuotesItsSteerAndTheQueuedMessageRunsOnRecovery() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.steerNotSent
        let looking = try #require(replay.steerAfterKeep[ai: "reviseReplies"].aiArray.first)
        let gated = gatedScript([looking, done("Tightened."), done("Spare.")], gate: 0)
        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
        }
        let checks = Count()
        // The first check passes, the one between steps fails, and every later one passes: the agent is back.
        let connector = ScriptedConnector(script: gated.script, availability: {
            checks.next() == 2 ? .unavailable(reason: "The connector is offline.") : .ready
        })
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let request = try #require(section[ai: "initialRequest"].aiString)
        let steer = try #require(section[ai: "steerRequest"].aiString)
        let running = Task { await session.send(.init(text: request)) }
        for await _ in gated.entered { break }
        await session.steer(.init(text: steer))
        await session.send(.init(text: "Tighten the ending."))
        gated.release.yield(())
        await running.value
        await session.waitUntilIdle()
        let refused = session.takeRefusedRequests()
        #expect(refused.map(\.request.text) == [steer])
        #expect(refused.map(\.reason) == [AgentChatSession.checkFailedReason])
        #expect(!session.needsResume && session.queuedRequests.isEmpty)
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains("Tighten the ending.") == true)
        #expect(requests.contains { $0.instruction.contains(steer) } == false)
    }

    /// r18 V6: a steer aimed at another clip whose question is open never moves the running row before it goes out. The
    /// between-step check fails, so the steer is quoted, the row keeps the clip its request went out with, and the other
    /// clip's question card stays answerable.
    @Test(.timeLimit(.minutes(5))) func aSteerThatNeverWentOutLeavesAnotherClipsQuestionAnswerable() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.steerNotSent
        let looking = try #require(replay.steerAfterKeep[ai: "reviseReplies"].aiArray.first)
        let asking: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
        ])
        let gated = gatedScript([asking, looking, done("Tightened.")], gate: 1)
        final class Failing: @unchecked Sendable {
            private let lock = NSLock()
            private var armed = false
            func arm() { lock.lock(); armed = true; lock.unlock() }
            func take() -> Bool { lock.lock(); defer { armed = false; lock.unlock() }; return armed }
        }
        let failing = Failing()
        // Every check passes except the one between the running request's steps.
        let connector = ScriptedConnector(script: gated.script, availability: {
            failing.take() ? .unavailable(reason: "The connector is offline.") : .ready
        })
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(.init(text: "Polish the other clip.", aim: .clip("clip-other")))
        let card = try #require(session.openQuestions.first)
        let request = try #require(section[ai: "initialRequest"].aiString)
        let steer = try #require(section[ai: "steerRequest"].aiString)
        let running = Task { await session.send(.init(text: request, aim: .clip("clip-main"))) }
        for await _ in gated.entered { break }
        await session.steer(.init(text: steer, aim: .clip("clip-other")))
        failing.arm()
        gated.release.yield(())
        await running.value
        await session.waitUntilIdle()
        let refused = session.takeRefusedRequests()
        #expect(refused.map(\.request.text) == [steer])
        #expect(refused.map(\.reason) == [AgentChatSession.checkFailedReason])
        let row = try #require(session.project.agentThread?.turns.first { $0.request.text == request })
        #expect(row.request.aim == .clip("clip-main"))
        #expect(session.openQuestions.map(\.turn) == [card.turn])
        #expect(!session.hasRunningRequests(in: card.scope) && !session.hasWaitingRequests(in: card.scope))
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.contains { $0.instruction.contains(steer) } == false)
    }

    /// r19 W1 (AIM2, Astra-W2): a steer aimed at another clip whose question is open stays pending while the step's read is
    /// saved and the next check waits; it never reaches the running row. Mid-turn that clip's card stays answerable, and an
    /// answer typed on it then carries its question. The check fails: the steer is quoted and the row keeps its clip.
    @Test(.timeLimit(.minutes(5))) func aPendingSteerNeverClosesAnotherClipsQuestionMidTurn() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.steerNotSent
        let asking: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
        ])
        let reading: JSONValue = .object([
            "say": .string("Reading the clips."), "done": .bool(false),
            "calls": .array([.object(["tool": .string("read_clips"), "args": .object([:])])]),
        ])
        let gated = gatedScript([asking, reading, done("Made it crisp.")], gate: 1)
        final class HeldCheck: @unchecked Sendable {
            private let lock = NSLock()
            private var armed = false
            let entered: AsyncStream<Void>
            private let enter: AsyncStream<Void>.Continuation
            private let released: AsyncStream<Void>
            let release: AsyncStream<Void>.Continuation
            init() {
                (entered, enter) = AsyncStream<Void>.makeStream()
                (released, release) = AsyncStream<Void>.makeStream()
            }
            func arm() { lock.withLock { armed = true } }
            func status() async -> ConnectorStatus {
                let holds = lock.withLock {
                    defer { armed = false }
                    return armed
                }
                guard holds else { return .ready }
                enter.yield(())
                for await _ in released { break }
                return .unavailable(reason: "The connector is offline.")
            }
        }
        let check = HeldCheck()
        // Every check passes at once except the one between the running request's steps, which waits and then fails.
        let connector = ScriptedConnector(script: gated.script, availability: { await check.status() })
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(.init(text: "Polish the other clip.", aim: .clip("clip-other")))
        let card = try #require(session.openQuestions.first)
        let request = try #require(section[ai: "initialRequest"].aiString)
        let steer = try #require(section[ai: "steerRequest"].aiString)
        let running = Task { await session.send(.init(text: request, aim: .clip("clip-main"))) }
        for await _ in gated.entered { break }
        await session.steer(.init(text: steer, aim: .clip("clip-other")))
        check.arm()
        gated.release.yield(())
        for await _ in check.entered { break }
        let row = try #require(session.project.agentThread?.turns.first { $0.request.text == request })
        #expect(row.steps.map(\.tool) == ["read_clips"])
        #expect(row.request.aim == .clip("clip-main"))
        #expect(session.openQuestions.map(\.turn) == [card.turn])
        await session.send(.init(text: "Crisp", aim: .clip("clip-other")), answering: card.turn)
        check.release.yield(())
        await running.value
        await session.waitUntilIdle()
        #expect(session.takeRefusedRequests().map(\.request.text) == [steer])
        #expect(session.project.agentThread?.turns.first { $0.request.text == request }?.request.aim == .clip("clip-main"))
        let requests = await connector.requests
        #expect(requests.contains { $0.instruction.contains("You asked: “Pick a tone” My answer: Crisp") })
        #expect(requests.contains { $0.instruction.contains(steer) } == false)
    }

    /// r20 (Z2, X2): a steer to range B, pending while the step's read runs, bounds that read only. The next check fails, so
    /// the steer is quoted and the run is kept for Continue on range A. After resume(), a proposal inside B but outside A is
    /// refused: the resumed request works on A, as its row says.
    @Test(.timeLimit(.minutes(5))) func aContinuedRunWorksOnItsOwnRangeNotAQuotedSteers() async throws {
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/aim-range.json"))
        let project = try ProjectJSON.decode(JSONEncoder().encode(fixture[ai: "project"]))
        let rangeA = try JSONDecoder().decode(AgentTurn.Request.self, from: JSONEncoder().encode(fixture[ai: "request"]))
        let rangeB = AgentAim.range("clip-aim", start: 52, end: 60)
        let reading: JSONValue = .object([
            "say": .string("Reading the clips."), "done": .bool(false),
            "calls": .array([.object(["tool": .string("read_clips"), "args": .object([:])])]),
        ])
        let outside: JSONValue = .object(["say": .string("Fixing it."), "done": .bool(false), "calls": .array([fixture[ai: "outside"]])])
        let gated = gatedScript([reading, outside, done("Done.")], gate: 0)
        final class FailOnce: @unchecked Sendable {
            private let lock = NSLock()
            private var armed = false
            func arm() { lock.withLock { armed = true } }
            func status() -> ConnectorStatus {
                lock.withLock {
                    defer { armed = false }
                    return armed ? .unavailable(reason: "The connector is offline.") : .ready
                }
            }
        }
        let check = FailOnce()
        let connector = ScriptedConnector(script: gated.script, availability: { check.status() })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let steer = "Fix this part instead."
        let running = Task { await session.send(rangeA) }
        for await _ in gated.entered { break }
        await session.steer(.init(text: steer, aim: rangeB))
        check.arm()
        gated.release.yield(())
        await running.value
        await session.waitUntilIdle()
        #expect(session.takeRefusedRequests().map(\.request.text) == [steer])
        #expect(await connector.requests.count == 1)
        await session.resume()
        await session.waitUntilIdle()
        let row = try #require(session.project.agentThread?.turns.first { $0.request.text == rangeA.text })
        #expect(row.request.aim == rangeA.aim)
        #expect(row.steps.first { $0.tool == "propose_timeline" }?.ok == false)
        #expect(session.project.edits.corrections.isEmpty)
        let resumed = try #require(await connector.requests.dropFirst().first?.instruction)
        #expect(!resumed.contains(steer))
        // The resumed request points at range A, the aim its row says (r21 AA7).
        let lines = resumed.components(separatedBy: "\n")
        let at = try #require(lines.firstIndex { $0.hasPrefix("The creator is pointing at:") })
        let pointing = try JSONDecoder().decode(JSONValue.self, from: Data(lines[at + 1].utf8))
        #expect(pointing[ai: "kind"] == .string("range"))
        #expect(pointing[ai: "start"] == .number(try #require(rangeA.aim?.start)))
        #expect(pointing[ai: "end"] == .number(try #require(rangeA.aim?.end)))
    }

    /// #114 I8: Stop wins over the between-step check. Stopped while that check waits, with the sign-in switched to a key
    /// meanwhile, the turn ends stopped: no key approval shows, nothing is left to continue, and no further request goes out.
    @Test func aStopDuringTheBetweenStepCheckWinsOverAKeyApproval() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.steerNotSent
        let looking = try #require(replay.steerAfterKeep[ai: "reviseReplies"].aiArray.first)
        let gated = gatedScript([looking] + section[ai: "nextReplies"].aiArray, gate: 0)
        let availability = Availability()
        let connector = ScriptedConnector(script: gated.script, availability: { await availability.status() })
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let running = Task { await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString))) }
        for await _ in gated.entered { break }
        let (checking, checkStarted) = AsyncStream<Void>.makeStream()
        let (checked, finishCheck) = AsyncStream<Void>.makeStream()
        await availability.holdNextCheck(entered: checkStarted, released: checked)
        gated.release.yield(())
        for await _ in checking { break }
        session.stop()
        await connector.setSignIn("api_key")
        finishCheck.yield(())
        try await running.value
        #expect(session.status == .stopped)
        await session.resume()
        #expect(await connector.requests.count == 1)
    }

    /// A turn whose request asks a question while steers wait for it (#114 T9).
    private func questionWithSteersBehindIt(_ section: JSONValue, steers: [String])
        async throws -> (session: AgentChatSession, connector: ScriptedConnector, notices: () -> [String]) {
        let nextReplies = section[ai: "nextReplies"].aiArray
        let gated = gatedScript([section[ai: "reviseQuestion"]] + nextReplies + nextReplies, gate: 0)
        let connector = ScriptedConnector(script: gated.script)
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)),
                                           shared: SharedResources.locate(), connector: connector, model: "fixture")
        // What the session quoted back so far, pulled from #112's quote as it is read (r16).
        @MainActor final class Notices {
            let session: AgentChatSession
            private var kept: [String] = []
            init(_ session: AgentChatSession) { self.session = session }
            var said: [String] { kept += quoted(session); return kept }
        }
        let notices = Notices(session)
        let request = try #require(section[ai: "initialRequest"].aiString)
        let running = Task { await session.send(.init(text: request)) }
        for await _ in gated.entered { break }
        for steer in steers { await session.steer(.init(text: steer)) }
        gated.release.yield(())
        await running.value
        guard case .question = session.status else { throw CancellationError() }
        #expect(await connector.requests.count == 1)
        return (session, connector, { notices.said })
    }

    /// #114 T9, round 8: steers typed while a turn runs go back to the composer, quoted once, when it ends with a question.
    /// Nothing sends later on its own: the answer goes out alone with its question, and so does a later request.
    @Test func steersTypedWhileATurnRunsAreQuotedWhenItEndsWithAQuestion() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let section = replay.steerNotSent
        let steer = try #require(section[ai: "steerRequest"].aiString)
        let second = try #require(section[ai: "nextRequest"].aiString)
        let (session, connector, notices) = try await questionWithSteersBehindIt(section, steers: [steer, second])
        #expect(notices() == [AgentChatSession.notSentNotice([steer, second])])
        #expect(session.openQuestion != nil)

        let question = try #require(section[ai: "reviseQuestion"][ai: "question"][ai: "text"].aiString)
        let answer = try #require(section[ai: "reviseQuestion"][ai: "question"][ai: "answers"].aiArray.first?.aiString)
        await session.send(.init(text: answer))
        let later = try #require(section[ai: "musicRequest"].aiString)
        await session.send(.init(text: later))
        let requests = await connector.requests
        #expect(requests.count == 3)
        #expect(requests.dropFirst().first?.instruction.contains(AgentChatSession.answerMessage(question: question, answer: answer)) == true)
        #expect(requests.last?.instruction.contains(later) == true)
        #expect(requests.contains { $0.instruction.contains(steer) || $0.instruction.contains(second) } == false)
        let texts: [String] = session.project.agentThread?.turns.map(\.request.text) ?? []
        #expect(texts == [try #require(section[ai: "initialRequest"].aiString), answer, later])
        #expect(notices().count == 1)
    }

    /// A turn that ended on `answerAfterChange`'s question, with a steer typed while it ran when `steer` is set.
    private func askedQuestion(_ section: JSONValue, steer: Bool = false, extraReplies: [JSONValue] = [], gates: Set<Int> = [0],
                               availability: @escaping @Sendable () async -> ConnectorStatus = { .ready })
        async throws -> (session: AgentChatSession, connector: ScriptedConnector, notices: () -> [String],
                         entered: AsyncStream<Void>, release: AsyncStream<Void>.Continuation) {
        let gated = gatedScript([section[ai: "question"]] + section[ai: "answerReplies"].aiArray + extraReplies, gates: gates)
        let connector = ScriptedConnector(script: gated.script, availability: availability)
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        // What the session quoted back so far, pulled from #112's quote as it is read (r16).
        @MainActor final class Notices {
            let session: AgentChatSession
            private var kept: [String] = []
            init(_ session: AgentChatSession) { self.session = session }
            var said: [String] { kept += quoted(session); return kept }
        }
        let notices = Notices(session)
        let request = try #require(section[ai: "request"].aiString)
        let running = Task { await session.send(.init(text: request)) }
        for await _ in gated.entered { break }
        if steer { await session.steer(.init(text: try #require(section[ai: "steerRequest"].aiString))) }
        gated.release.yield(())
        await running.value
        guard case .question = session.status else { throw CancellationError() }
        return (session, connector, { notices.said }, gated.entered, gated.release)
    }

    /// #114 round 8 (control): with nothing changed, the answer is a new request that carries the question. The question's
    /// turn stays as it ended and nothing is quoted.
    @Test func anAnswerIsANewRequestThatCarriesTheQuestion() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, connector, notices, _, _) = try await askedQuestion(section)
        let asked = try #require(session.project.agentThread?.turns.last)
        let digest = await session.digest()
        let answer = try #require(section[ai: "answer"].aiString)
        await session.send(.init(text: answer))
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains(try #require(section[ai: "answerMessage"].aiString)) == true)
        #expect(requests.last?.instruction.contains(AgentChatPrompt.text(digest)) == true)
        let turns = session.project.agentThread?.turns ?? []
        #expect(turns.count == 2)
        #expect(turns.first == asked)
        #expect(turns.last?.request.text == answer)
        #expect(session.status == .finished)
        #expect(notices().isEmpty)
    }

    /// #114 round 8: an answer after an edit is built from the edited project. Nothing restarts and nothing is dropped: the
    /// question's turn stays as it ended, the edit stays, and the answer carries the question.
    @Test func anAnswerAfterAnEditIsBuiltFromTheEditedProject() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, connector, notices, _, _) = try await askedQuestion(section)
        let asked = try #require(session.project.agentThread?.turns.last)
        let original = await session.digest()
        var changed = session.project
        let cut = try #require(section[ai: "cutWordId"].aiString)
        changed.edits.cutWordIds.append(cut)
        session.updateProject(changed)
        let edited = await session.digest()
        #expect(edited != original)

        let answer = try #require(section[ai: "answer"].aiString)
        await session.send(.init(text: answer))
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains(try #require(section[ai: "answerMessage"].aiString)) == true)
        #expect(requests.last?.instruction.contains(AgentChatPrompt.text(edited)) == true)
        #expect(requests.last?.instruction.contains(AgentChatPrompt.text(original)) == false)
        let turns = session.project.agentThread?.turns ?? []
        #expect(turns.count == 2)
        #expect(turns.first == asked)
        #expect(turns.last?.request.text == answer)
        #expect(session.project.edits.cutWordIds.contains(cut))
        #expect(session.status == .finished)
        #expect(notices().isEmpty)
    }

    /// #114 R2, round 8: the question can be answered only while its turn is the thread's latest and nothing runs or waits:
    /// not while the answer is out, and not after it.
    @Test func theQuestionCanBeAnsweredOnlyWhileItsTurnIsTheLatest() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, connector, _, entered, release) = try await askedQuestion(section, gates: [0, 1])
        let asked = try #require(session.project.agentThread?.turns.last)
        #expect(session.openQuestion?.turn.id == asked.id)
        let answer = try #require(section[ai: "answer"].aiString)
        let answering = Task { await session.send(.init(text: answer)) }
        for await _ in entered { break }
        #expect(session.openQuestion == nil)
        release.yield(())
        await answering.value
        #expect(await connector.requests.count == 2)
        #expect(session.openQuestion == nil)
    }

    /// The project with one more clip that a Find Clips run recorded as its own turn after the question (#114 Z13).
    private func withAFindClipsRun(_ project: Project) throws -> Project {
        var next = project
        var clip = try #require(next.edits.clips.first)
        clip.id = "clip-found"
        next.edits.clips.append(clip)
        next.recordClipProposal(addedSince: project, title: "Find Clips", mode: .propose)
        #expect(next.agentThread?.turns.last?.kind == .run)
        return next
    }

    /// #114 round 8: a Find Clips run recorded after the question is a later request, so the question closes. The next
    /// message goes out as an ordinary request without it, and the question's turn stays as it ended.
    @Test func aFindClipsRunAfterTheQuestionClosesIt() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, connector, notices, _, _) = try await askedQuestion(section)
        let asked = try #require(session.project.agentThread?.turns.last)
        session.updateProject(try withAFindClipsRun(session.project))
        #expect(session.openQuestion == nil)

        let answer = try #require(section[ai: "answer"].aiString)
        await session.send(.init(text: answer))
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains(try #require(section[ai: "answerMessage"].aiString)) == false)
        let turns = session.project.agentThread?.turns ?? []
        #expect(turns.map(\.kind) == [.agent, .run, .agent])
        #expect(turns.first == asked)
        #expect(notices().isEmpty)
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

    /// #114 T5, round 8: an answer with a picture mark, a word selection and a second clip meets the key approval. It waits
    /// in the queue as it was sent, and after Allow the request that goes out carries all three and the question.
    @Test func anAnswersMarkWordsAndClipGoOutAfterTheKeyApproval() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, connector, notices, _, _) = try await askedQuestion(section)
        await connector.setImageSupport(true)
        session.markedFrame = { _ in
            LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        }
        let mark = try markOnFirstClip(session.project)
        let clip = try #require(session.project.edits.clips.first)
        let other = try #require(session.project.edits.clips.last)
        #expect(other.id != clip.id)
        let context: [AgentTurn.Context] = [.init(kind: .words, clipId: clip.id, startWordId: clip.startWordId, endWordId: clip.startWordId),
                                            .init(kind: .clip, clipId: other.id)]
        let answer = AgentTurn.Request(text: try #require(section[ai: "answer"].aiString), context: context, aim: mark)
        await connector.setSignIn("api_key")
        await session.send(answer)
        guard case .approvalRequired(let approval) = session.status else { Issue.record("Expected approval, got \(session.status)"); return }
        #expect(await connector.requests.count == 1)

        await session.respond(to: approval, allow: true)
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains(try #require(section[ai: "answerMessage"].aiString)) == true)
        #expect(requests.last?.instruction.contains(AgentChatPrompt.text(AgentChatPrompt.json(context))) == true)
        #expect(requests.last?.images.isEmpty == false)
        let sent = session.project.agentThread?.turns.last?.request
        #expect(sent?.text == answer.text)
        #expect(sent?.context == context)
        #expect(sent?.aim == mark.resolvingMark(in: session.project))
        #expect(notices().isEmpty)
    }

    /// #114 round 8: declining the key approval sends nothing and changes nothing: the question's turn stays as it ended
    /// and the question stays open. r16 (decision 5): Not Now drops nothing, so the answer waits for Run on with its
    /// question (#112).
    @Test func decliningTheKeyApprovalLeavesTheQuestionOpen() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, connector, notices, _, _) = try await askedQuestion(section)
        let asked = try #require(session.project.agentThread?.turns.last)
        await connector.setSignIn("api_key")
        await session.send(.init(text: try #require(section[ai: "answer"].aiString)))
        guard case .approvalRequired(let approval) = session.status else { Issue.record("Expected approval, got \(session.status)"); return }

        await session.respond(to: approval, allow: false)
        #expect(session.neededApproval == nil)
        #expect(await connector.requests.count == 1)
        #expect(session.project.agentThread?.turns.first { $0.id == asked.id } == asked)
        let card = try #require(session.openQuestion)
        #expect(session.queuedRequests.map(\.request.text) == [try #require(section[ai: "answer"].aiString)])
        #expect(session.isAnswerWaiting(for: card.turn) && session.needsResume)
        #expect(notices().isEmpty)
    }

    /// #114 H4, decision 3: an observer that sends, continues or steers inside the first notification of an Allow, a decline
    /// or a Continue. Task.immediate starts the nested work inline, so it runs until its first wait before the notification
    /// returns. Every request is sent, quoted or left waiting exactly as listed: none is lost or quoted twice, nothing is
    /// continued without the creator, and no extra request reaches the connector. Mac's `onChange` can't throw, so no row
    /// throws.
    @Test(arguments: ReentryCase.all)
    func aReentrantNotificationLosesRepeatsAndContinuesNothing(_ row: ReentryCase) async throws {
        let working: JSONValue = .object(["say": .string("Working."), "calls": .array([]), "done": .bool(false)])
        let connector = ScriptedConnector(authMethod: row.operation == .resume ? "plan" : "api_key", replies: [working, working, working, working])
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)), shared: SharedResources.locate(),
                                           connector: connector, model: "fixture", stepBudget: 1)
        var quoted: [String] = []
        await session.send(.init(text: "Tighten the opening."))
        var approval: AgentChatApproval?
        if case .approvalRequired(let pending) = session.status { approval = pending }
        #expect((row.operation == .resume) == (approval == nil))
        var nested: Task<Void, Never>?
        session.onChange = {
            // r16: the first notification after the hold ends (#112's stopped turn keeps a Stopped status).
            if row.operation != .resume, session.neededApproval != nil { return }
            session.onChange = nil
            nested = Task.immediate { @MainActor in
                switch row.reentry {
                case .send: _ = await session.send(.init(text: "Make it shorter."))
                case .resume: await session.resume()
                case .steer: await session.steer(.init(text: "Keep the joke."))
                }
            }
        }
        switch row.operation {
        case .allow: await session.respond(to: try #require(approval), allow: true)
        case .decline: await session.respond(to: try #require(approval), allow: false)
        case .resume: await session.resume()
        }
        let reentered = try #require(nested, "The observer never reentered.")
        await reentered.value
        await session.waitUntilIdle()
        let requests = await connector.requests
        #expect(requests.count == row.requests)
        quoted += session.takeRefusedRequests().map(\.request.text)
        #expect(quoted == row.quoted)
        #expect(!session.queuedRequests.isEmpty == row.waiting)
        // Whatever the observer started is sent, quoted or waiting, and never sent twice.
        let started: String? = switch row.reentry { case .send: "Make it shorter."; case .steer: "Keep the joke."; case .resume: nil }
        if let started {
            let sent = requests.filter { $0.instruction.contains(started) }.count
            #expect(sent == 1 || row.waiting, "“\(started)” went out \(sent) times.")
        }
    }

    /// #114 H3, r16 (decision 5: #112's approval model): a decline whose Idle notification sends at once, inline up to its
    /// first wait, drops nothing. Not Now ends the hold and keeps the waiting steer's row; the new request waits behind it for
    /// Run on, nothing is quoted or sent, and nothing crashes.
    @Test(.timeLimit(.minutes(5))) func aDeclineWhoseNotificationSendsAtOnceKeepsBothRequestsWaiting() async throws {
        let working: JSONValue = .object(["say": .string("Working."), "calls": .array([]), "done": .bool(false)])
        let gated = gatedScript([working, done("Shorter now.")], gate: 0)
        let connector = ScriptedConnector(script: gated.script)
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)), shared: SharedResources.locate(),
                                           connector: connector, model: "fixture", stepBudget: 1)
        let running = Task { await session.send(.init(text: "Tighten the opening.")) }
        for await _ in gated.entered { break }
        // The steer misses the turn's only step, so it waits in the queue and needs the key approval.
        await session.steer(.init(text: "Keep the joke."))
        await connector.setSignIn("api_key")
        gated.release.yield(())
        await running.value
        guard case .approvalRequired(let approval) = session.status else { Issue.record("Expected approval, got \(session.status)"); return }
        #expect(session.queuedRequests.map(\.request.text) == ["Keep the joke."])
        await connector.setSignIn("plan")
        var nested: Task<Void, Never>?
        session.onChange = {
            // The decline's first notification: the hold has ended (r16: a stopped turn's status stays Stopped).
            guard session.neededApproval == nil else { return }
            session.onChange = nil
            nested = Task.immediate { @MainActor in _ = await session.send(.init(text: "Make it shorter.")) }
        }
        await session.respond(to: approval, allow: false)
        let reentered = try #require(nested)
        await reentered.value
        #expect(session.takeRefusedRequests().isEmpty)
        #expect(session.queuedRequests.map(\.request.text) == ["Keep the joke.", "Make it shorter."])
        #expect(session.needsResume)
        #expect(await connector.requests.count == 1)
    }

    /// #114 R8: while an answer's check runs, the working aim is the answer's, so Revising follows it.
    @Test func theWorkingAimFollowsTheAnswerBeingChecked() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let checks = Checks()
        let (checking, checkStarted) = AsyncStream<Void>.makeStream()
        let (checked, finishCheck) = AsyncStream<Void>.makeStream()
        let (session, _, _, _, _) = try await askedQuestion(section, availability: {
            guard checks.next() == 2 else { return .ready }
            checkStarted.yield(())
            for await _ in checked { break }
            return .ready
        })
        let aim = AgentAim.clip("clip-other")
        let answering = Task { await session.send(.init(text: "Result", aim: aim)) }
        for await _ in checking { break }
        #expect(session.workingAims.first == aim)
        finishCheck.yield(())
        finishCheck.finish()
        await answering.value
        #expect(session.workingAims.isEmpty)
    }

    /// Z3, round 8: Stop while the answer's request is out ends the answer's turn, and the steer quoted when the question
    /// ended never goes out. r16 (decision 5): a request the creator queued waits behind Run on (#112), then goes out.
    @Test func stopDuringTheAnswersRequestKeepsTheQueuedRequest() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let queued = try #require(try replayNextRequest())
        let (session, connector, notices, entered, release) = try await askedQuestion(
            section, steer: true, extraReplies: section[ai: "answerReplies"].aiArray, gates: [0, 1])
        let steer = try #require(section[ai: "steerRequest"].aiString)
        #expect(notices() == [try #require(section[ai: "expectedNotice"].aiString)])

        let answer = try #require(section[ai: "answer"].aiString)
        let answering = Task { await session.send(.init(text: answer)) }
        for await _ in entered { break }
        await session.send(.init(text: queued))
        session.stop()
        release.yield(())
        await answering.value
        #expect(await connector.requests.count == 2)
        #expect(session.queuedRequests.map(\.request.text) == [queued] && session.needsResume)
        session.resumeQueued()
        await session.waitUntilIdle()

        let requests = await connector.requests
        #expect(requests.count == 3)
        #expect(requests.last?.instruction.contains(queued) == true)
        #expect(requests.contains { $0.instruction.contains(steer) } == false)
        #expect(notices() == [AgentChatSession.notSentNotice([steer])])
    }

    private func replayNextRequest() throws -> String? {
        try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").steerNotSent[ai: "nextRequest"].aiString
    }

    /// #114 round 8 (control): a preview build saved a turn waiting on its question as running. It loads ended, with the
    /// question in its transcript, and an answer typed after it goes out as a new request with that transcript.
    @Test func aPreviewFileWithAWaitingQuestionLoadsEndedAndCanBeAnswered() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (asking, _, _, _, _) = try await askedQuestion(section)
        var saved = asking.project
        let index = try #require(saved.agentThread?.turns.indices.last)
        saved.agentThread?.turns[index].state = .running
        saved.agentThread?.turns[index].completedAt = nil
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("preview-\(UUID().uuidString).voxclip")
        defer { try? FileManager.default.removeItem(at: url) }
        try JSONProjectStore.encodeForSave(saved).write(to: url)
        let loaded = try await JSONProjectStore().load(from: url)
        let waiting = try #require(loaded.agentThread?.turns.last)
        #expect(waiting.state == .stopped)
        #expect(!waiting.summary.isEmpty)

        let connector = ScriptedConnector(replies: section[ai: "answerReplies"].aiArray)
        let session = try AgentChatSession(project: loaded, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let answer = try #require(section[ai: "answer"].aiString)
        await session.send(.init(text: answer))
        let requests = await connector.requests
        #expect(requests.count == 1)
        #expect(requests.last?.instruction.contains(waiting.summary) == true)
        #expect(session.project.agentThread?.turns.map(\.id) == [waiting.id, "t2"])
        #expect(session.project.agentThread?.turns.last?.request.text == answer)
        #expect(session.status == .finished)
    }

    /// X2: a request reads the live thread after its preflight and never writes back one captured before it. A Keep made
    /// while an answer's preflight waited stays.
    @Test func anAnswerKeepsAKeepMadeWhileItsPreflightWaited() async throws {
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

    // MARK: - #114 round 9

    private func done(_ say: String) -> JSONValue {
        .object(["say": .string(say), "calls": .array([]), "done": .bool(true)])
    }

    /// A clock that moves one second per turn, so two turns never share a creation time.
    private func ticking() -> @Sendable () -> Date {
        let checks = Checks()
        return { Date(timeIntervalSince1970: 1_800_000_000 + Double(checks.next())) }
    }

    /// #114 V1: a turn that asks saves its question in the summary, even when what Claude said is about something else, so a
    /// reloaded transcript and a typed answer's history hold the real question.
    @Test func aQuestionTurnSavesTheQuestionItAsked() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let section = replay.parkedVersions
        let first = try #require(section[ai: "replies"].aiArray.first)
        let say = try #require(first[ai: "say"].aiString)
        let question = try #require(first[ai: "question"][ai: "text"].aiString)
        #expect(!say.contains(question))
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)),
                                           shared: SharedResources.locate(), connector: ScriptedConnector(replies: [first]), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "request"].aiString)))
        guard case .question = session.status else { Issue.record("Expected a question, got \(session.status)"); return }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("asked-\(UUID().uuidString).voxclip")
        defer { try? FileManager.default.removeItem(at: url) }
        try JSONProjectStore.encodeForSave(session.project).write(to: url)
        let loaded = try await JSONProjectStore().load(from: url)
        let asked = try #require(loaded.agentThread?.turns.last)
        #expect(asked.summary.contains(question))
        #expect(asked.summary.contains(say))

        let connector = ScriptedConnector(replies: [done("No music, then.")])
        let reopened = try AgentChatSession(project: loaded, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await reopened.send(.init(text: "No"))
        #expect(await connector.requests.last?.instruction.contains(question) == true)
    }

    /// #114 V3: a question is its turn instance, not its ordinal. Undo past it, then a request that reuses the turn's ID:
    /// no question is open and the next message carries none.
    @Test func anUndoneQuestionNeverAttachesToAReusedTurnID() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let section = replay.answerAfterChange
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let connector = ScriptedConnector(replies: [section[ai: "question"], done("Added a warm bed."), done("Shorter now.")])
        let session = try AgentChatSession(project: basis, shared: SharedResources.locate(), connector: connector, model: "fixture",
                                           now: ticking())
        await session.send(.init(text: try #require(section[ai: "request"].aiString)))
        let asked = try #require(session.project.agentThread?.turns.last)
        #expect(session.openQuestion != nil)

        session.updateProject(basis)
        await session.send(.init(text: "Add a warm music bed."))
        // r16: #112's session allocates turn IDs itself and never hands one out twice, so the restored project can't make it
        // reuse the asking turn's ID. Either way, no question is open and none attaches.
        let next = try #require(session.project.agentThread?.turns.last)
        #expect(next.id != asked.id || next.createdAt != asked.createdAt)
        #expect(session.openQuestion == nil)
        await session.send(.init(text: "Make it shorter."))
        let requests = await connector.requests
        #expect(requests.count == 3)
        #expect(requests.dropFirst().contains { $0.instruction.contains("You asked:") } == false)
    }

    /// #114 XM2, V9: a question quotes back only the steers that didn't go out. Requests the creator queued stay queued
    /// with their attachments and go out in order afterwards, without the question; a new-turn note keeps its aim.
    @Test func aQuestionQuotesOnlySteersAndKeepsQueuedRequests() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let section = replay.steerNotSent
        let gated = gatedScript([section[ai: "reviseQuestion"], done("Added a warm bed."), done("Noted.")], gate: 0)
        let connector = ScriptedConnector(script: gated.script)
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)),
                                           shared: SharedResources.locate(), connector: connector, model: "fixture")
        let running = Task { await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString))) }
        for await _ in gated.entered { break }
        let steer = try #require(section[ai: "steerRequest"].aiString)
        await session.steer(.init(text: steer))
        let queued = try #require(section[ai: "musicRequest"].aiString)
        let clip = AgentTurn.Context(kind: .clip, clipId: try #require(session.project.edits.clips.last?.id))
        await session.send(.init(text: queued, context: [clip]))
        let note = "At 0:01 in the recording: say the client's name."
        let moment = AgentAim.moment(try #require(session.project.edits.clips.first?.id), seconds: 1)
        await session.send(.init(text: note, aim: moment), startsNewTurn: true)
        gated.release.yield(())
        try await running.value

        let notices = quoted(session)
        #expect(notices == [AgentChatSession.notSentNotice([steer])])
        let requests = await connector.requests
        #expect(requests.count == 3)
        #expect(requests.contains { $0.instruction.contains("You asked:") } == false)
        #expect(requests.contains { $0.instruction.contains(steer) } == false)
        let turns = session.project.agentThread?.turns ?? []
        let texts: [String] = turns.map(\.request.text)
        #expect(texts == [try #require(section[ai: "initialRequest"].aiString), queued, note])
        #expect(turns.dropFirst().first?.request.context == [clip])
        #expect(turns.last?.request.aim == moment)
    }

    /// #114 V5, r16 (decision 5): Stop while a promoted steer's check runs holds every steer still waiting, in order, as its
    /// saved row behind Run on (#112); an unrelated send waits behind them, and nothing more goes out.
    @Test func stopAtAPromotedSteersCheckHoldsEveryWaitingSteer() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let availability = Availability()
        let gated = gatedScript([done("Tightened the opening."), done("Added a warm bed.")], gate: 0)
        let connector = ScriptedConnector(script: gated.script, availability: { await availability.status() })
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)),
                                           shared: SharedResources.locate(), connector: connector, model: "fixture", stepBudget: 1)
        let running = Task { await session.send(.init(text: "Tighten the opening.")) }
        for await _ in gated.entered { break }
        await session.steer(.init(text: "Use the first hook."))
        await session.steer(.init(text: "Keep the pause after it."))
        let (checking, checkStarted) = AsyncStream<Void>.makeStream()
        let (checked, finishCheck) = AsyncStream<Void>.makeStream()
        await availability.holdNextCheck(entered: checkStarted, released: checked)
        gated.release.yield(())
        for await _ in checking { break }
        session.stop()
        finishCheck.yield(())
        await running.value
        #expect(quoted(session).isEmpty)
        #expect(session.queuedRequests.map(\.request.text) == ["Use the first hook.", "Keep the pause after it."] && session.needsResume)

        await session.send(.init(text: "Add a warm music bed."))
        #expect(session.queuedRequests.map(\.request.text) == ["Use the first hook.", "Keep the pause after it.", "Add a warm music bed."])
        #expect(await connector.requests.count == 1)
    }

    /// #114 XM4, W2, r16 (decisions 1 and 5): Stop during an answer's check holds the answer with its question and the
    /// message queued behind it, as saved rows behind Run on (#112). Nothing is quoted and the question stays open; Run on
    /// sends the answer carrying the question, then the message.
    @Test(.timeLimit(.minutes(5))) func aStoppedAnswerHoldsItAndTheMessageQueuedBehindIt() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let availability = Availability()
        let (session, connector, notices, _, _) = try await askedQuestion(section, extraReplies: [done("Opened."), done("Shorter now.")],
                                                                          availability: { await availability.status() })
        let open = try #require(session.openQuestion)
        let (checking, checkStarted) = AsyncStream<Void>.makeStream()
        let (checked, finishCheck) = AsyncStream<Void>.makeStream()
        await availability.holdNextCheck(entered: checkStarted, released: checked)
        let answer = try #require(section[ai: "answer"].aiString)
        let answering = Task { await session.send(.init(text: answer)) }
        for await _ in checking { break }
        await session.send(.init(text: "Make it shorter."))
        session.stop()
        finishCheck.yield(())
        await answering.value
        #expect(notices().isEmpty)
        #expect(session.queuedRequests.map(\.request.text) == [answer, "Make it shorter."] && session.needsResume)
        #expect(session.openQuestion == open && session.isAnswerWaiting(for: open.turn))
        #expect(await connector.requests.count == 1)

        session.resumeQueued()
        await session.waitUntilIdle()
        let requests = await connector.requests
        #expect(requests.count == 3)
        let question = try #require(section[ai: "question"][ai: "question"][ai: "text"].aiString)
        #expect(requests.dropFirst().first?.instruction.contains(AgentChatSession.answerMessage(question: question, answer: answer)) == true)
        #expect(requests.last?.instruction.contains("Make it shorter.") == true)
        #expect(requests.last?.instruction.contains("You asked:") == false)
    }

    /// #114 V10: a refused revision that then asks a question says why on its turn, as a finished turn does.
    @Test(.paidVersionsOn) func aRefusedRevisionThatAsksSaysWhy() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let section = replay.reviseIntoPaidVersions
        guard case .object(var revise) = try #require(section[ai: "reviseReplies"].aiArray.first) else { Issue.record("Expected a reply"); return }
        revise["done"] = .bool(false)
        revise["question"] = .object(["text": .string("Keep the cut instead?"), "answers": .array([.string("Yes"), .string("No")])])
        let replies: [JSONValue] = section[ai: "initialReplies"].aiArray + [.object(revise)]
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)),
                                           shared: SharedResources.locate(), connector: ScriptedConnector(replies: replies), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))
        let turn = try #require(session.project.agentThread?.turns.first)
        let original = try #require(turn.changes.first)
        await session.send(.init(text: try #require(section[ai: "reviseRequest"].aiString), aim: .change(turn.id, change: original.id)))
        guard case .question = session.status else { Issue.record("Expected a question, got \(session.status)"); return }
        let refusal = try #require(section[ai: "expectedRefusal"].aiString)
        let lines: [String] = session.project.agentThread?.turns.last?.check?.lines ?? []
        #expect(lines.contains { $0.hasPrefix("Couldn't make this change:") && $0.contains(refusal) })
    }

    /// r17 (R5, MACPATHS1): while a card's answer runs, a sync that drops its row (as an Undo restore does) leaves the
    /// question reading open, but a request is running on its clip: a message typed meanwhile never answers it again.
    @Test(.timeLimit(.minutes(5))) func aTypedMessageNeverAnswersAQuestionWhoseAnswerRunsAfterASyncDropsItsRow() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let section = replay.answerAfterChange
        let gated = gatedScript([section[ai: "question"], done("Opened on the takeaway."), done("Warmer now.")], gate: 1)
        let connector = ScriptedConnector(script: gated.script)
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)), shared: SharedResources.locate(),
                                           connector: connector, model: "fixture")
        await session.send(.init(text: try #require(section[ai: "request"].aiString), aim: .clip("clip-main")))
        let card = try #require(session.openQuestions.first)
        let snapshot = session.project
        let answering = Task { await session.send(.init(text: "Takeaway", aim: .clip("clip-main")), answering: card.turn) }
        for await _ in gated.entered { break }
        session.updateProject(snapshot)
        #expect(session.openQuestions.map(\.turn) == [card.turn])
        #expect(session.hasRunningRequests(in: card.scope))
        await session.send(.init(text: "Make it warmer.", aim: .clip("clip-main")))
        // It waits as an ordinary message, not as a second answer to the card.
        #expect(!session.isAnswerWaiting(for: card.turn))
        gated.release.yield(())
        await answering.value
        await session.waitUntilIdle()
        let requests = await connector.requests
        #expect(requests.count == 3)
        #expect(requests.last?.instruction.contains("Make it warmer.") == true)
        #expect(requests.last?.instruction.contains("You asked:") == false)
    }

    /// r17 (R6, P7): a question stays on the clip of the request that asked it. A steer to another clip, accepted while the
    /// asking reply was on its way, never went out: it comes back in the quote, and the answer goes to the asking clip.
    @Test(.timeLimit(.minutes(5))) func aCrossClipSteerDuringAnAskingReplyLeavesTheQuestionOnItsClip() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let section = replay.answerAfterChange
        let gated = gatedScript([section[ai: "question"], done("Opened on the takeaway.")], gate: 0)
        let connector = ScriptedConnector(script: gated.script)
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)), shared: SharedResources.locate(),
                                           connector: connector, model: "fixture")
        let request = try #require(section[ai: "request"].aiString)
        let running = Task { await session.send(.init(text: request, aim: .clip("clip-main"))) }
        for await _ in gated.entered { break }
        await session.steer(.init(text: "Make this one louder.", aim: .clip("clip-other")))
        gated.release.yield(())
        await running.value
        let refused = session.takeRefusedRequests()
        #expect(refused.map(\.request.text) == ["Make this one louder."])
        #expect(refused.map(\.reason) == [AgentChatSession.askedFirstReason])
        #expect(session.project.agentThread?.turns.last?.request.aim == .clip("clip-main"))
        #expect(session.openQuestions.count == 1)
        let open = try #require(session.openQuestions.first)
        #expect(open.scope.clipID == "clip-main")
        // The card answers on its own clip, as the chat sends it with no chip.
        await session.send(.init(text: "Takeaway", aim: open.scope.clipID.map { .clip($0) }), answering: open.turn)
        await session.waitUntilIdle()
        let answer = try #require(session.project.agentThread?.turns.last)
        #expect(answer.request.aim == .clip("clip-main"))
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains("You asked:") == true)
        #expect(requests.contains { $0.instruction.contains("Make this one louder.") } == false)
        #expect(session.openQuestions.isEmpty)
    }

    /// #114 V6: every question keeps its own card under its turn; only the latest turn's question is open.
    @Test func everyQuestionKeepsItsOwnCard() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let again: JSONValue = .object(["say": .string("Added it."), "calls": .array([]), "done": .bool(false),
                                        "question": .object(["text": .string("Louder?"), "answers": .array([.string("Yes"), .string("No")])])])
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)), shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: [section[ai: "question"], again]), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "request"].aiString)))
        let first = try #require(session.project.agentThread?.turns.last)
        let firstQuestion = try #require(session.openQuestion?.question)
        await session.send(.init(text: try #require(section[ai: "answer"].aiString)))
        let second = try #require(session.project.agentThread?.turns.last)
        #expect(second.id != first.id)
        #expect(session.questions[.init(first)] == firstQuestion)
        #expect(session.questions[.init(second)]?.text == "Louder?")
        #expect(session.openQuestion?.turn == .init(second))
    }

    /// #114 W1: a turn's key is its creation time rounded as the project writer rounds it, so a saved and reloaded copy of
    /// the turn keeps its card, even a hair under half a millisecond.
    @Test func aTurnKeyMatchesItsSavedCopyNearAHalfMillisecond() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let section = replay.answerAfterChange
        let at = Date(timeIntervalSinceReferenceDate: 800_000_000.0005)
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)), shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: [section[ai: "question"]]), model: "fixture", now: { at })
        await session.send(.init(text: try #require(section[ai: "request"].aiString)))
        let asked = try #require(session.project.agentThread?.turns.last)
        #expect(session.openQuestion != nil)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("half-ms-\(UUID().uuidString).voxclip")
        defer { try? FileManager.default.removeItem(at: url) }
        try JSONProjectStore.encodeForSave(session.project).write(to: url)
        let loaded = try await JSONProjectStore().load(from: url)
        let reloaded = try #require(loaded.agentThread?.turns.last)
        #expect(AgentChatSession.TurnKey(reloaded) == AgentChatSession.TurnKey(asked))
        session.updateProject(loaded)
        #expect(session.openQuestion?.turn == AgentChatSession.TurnKey(reloaded))
    }

    /// #114 W5: a card needs the project's copy of its turn to have ended with the question. A restored snapshot holding the
    /// same turn stopped before it asked has no open question, and the next send carries none.
    @Test func aRestoredCopyOfTheTurnFromBeforeItAskedHasNoQuestion() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let section = replay.answerAfterChange
        let connector = ScriptedConnector(replies: [section[ai: "question"], done("Added a warm bed.")])
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)), shared: SharedResources.locate(),
                                           connector: connector, model: "fixture")
        await session.send(.init(text: try #require(section[ai: "request"].aiString)))
        let question = try #require(session.openQuestion?.question)
        var restored = session.project
        let index = try #require(restored.agentThread?.turns.indices.last)
        let asked = try #require(restored.agentThread?.turns[index])
        restored.agentThread?.turns[index].state = .stopped
        restored.agentThread?.turns[index].completedAt = nil
        restored.agentThread?.turns[index].summary = ""
        session.updateProject(restored)
        let before = try #require(session.project.agentThread?.turns.last)
        #expect(AgentChatSession.TurnKey(before) == AgentChatSession.TurnKey(asked))
        #expect(session.openQuestion == nil)
        #expect(!AgentChatSession.ended(before, with: question))

        await session.send(.init(text: "Add a warm music bed."))
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains("You asked:") == false)
    }

    /// Two steers promoted at a turn's end, then a third steered while the first of them ran (#114 W3). With `hold`, the
    /// next status check (the second steer's) waits on it.
    private func threeSteers(availability: Availability = Availability(),
                             hold: (entered: AsyncStream<Void>.Continuation, released: AsyncStream<Void>)? = nil)
        async throws -> (session: AgentChatSession, connector: ScriptedConnector, notices: () -> [String], running: Task<Void, Never>) {
        let gated = gatedScript([done("Tightened."), done("Used it."), done("Kept it."), done("Louder.")], gates: [0, 1])
        let connector = ScriptedConnector(script: gated.script, availability: { await availability.status() })
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)), shared: SharedResources.locate(),
                                           connector: connector, model: "fixture", stepBudget: 1)
        // What the session quoted back so far, pulled from #112's quote as it is read (r16).
        @MainActor final class Notices {
            let session: AgentChatSession
            private var kept: [String] = []
            init(_ session: AgentChatSession) { self.session = session }
            var said: [String] { kept += quoted(session); return kept }
        }
        let notices = Notices(session)
        let running = Task { _ = await session.send(.init(text: "Tighten the opening.")) }
        for await _ in gated.entered { break }
        await session.steer(.init(text: "S1: use the first hook."))
        await session.steer(.init(text: "S2: keep the pause."))
        gated.release.yield(())
        for await _ in gated.entered { break }
        #expect(await connector.requests.last?.instruction.contains("S1: use the first hook.") == true)
        await session.steer(.init(text: "S3: louder."))
        if let hold { await availability.holdNextCheck(entered: hold.entered, released: hold.released) }
        gated.release.yield(())
        return (session, connector, { notices.said }, running)
    }

    /// #114 W3: steers keep the order they were accepted in across promotion waves. With nothing stopped, S2 goes out before
    /// S3.
    @Test func steersFromTwoPromotionWavesGoOutInTheOrderTheyWereAccepted() async throws {
        let (_, connector, notices, running) = try await threeSteers()
        await running.value
        let requests = await connector.requests
        #expect(requests.count == 4)
        #expect(requests.dropFirst(2).first?.instruction.contains("S2: keep the pause.") == true)
        #expect(requests.last?.instruction.contains("S3: louder.") == true)
        #expect(notices().isEmpty)
    }

    /// #114 W3, r16 (decision 5): Stop at the next promoted steer's check holds the waiting steers' saved rows behind Run on
    /// (#112), in the order they were accepted.
    @Test func stopAfterTwoPromotionWavesHoldsSteersInTheOrderTheyWereAccepted() async throws {
        let (checking, checkStarted) = AsyncStream<Void>.makeStream()
        let (checked, finishCheck) = AsyncStream<Void>.makeStream()
        let (session, connector, notices, running) = try await threeSteers(hold: (checkStarted, checked))
        for await _ in checking { break }
        session.stop()
        finishCheck.yield(())
        await running.value
        #expect(notices().isEmpty)
        #expect(await connector.requests.count == 2)
        #expect(session.queuedRequests.map(\.request.text) == ["S2: keep the pause.", "S3: louder."] && session.needsResume)
    }

    /// #114 A1: a finished question turn keeps its question in any review state, such as partial after one of its rows is
    /// undone. A run that stopped or failed has no completion time and has none.
    @Test func aFinishedQuestionTurnKeepsItsQuestionInAnyReviewState() throws {
        let question = AgentChatSession.Question(text: "Add captions?", answers: ["Yes", "No"])
        var turn = AgentTurn(id: "t1", createdAt: Date(timeIntervalSince1970: 1_800_000_000), request: .init(text: "Cut it."),
                             connector: "anthropic", model: "fixture")
        turn.summary = "Two cuts are on the card. Add captions?"
        turn.completedAt = Date(timeIntervalSince1970: 1_800_000_010)
        for state: AgentTurn.State in [.pending, .kept, .undone, .partial] {
            turn.state = state
            #expect(AgentChatSession.ended(turn, with: question), "\(state)")
        }
        turn.state = .running
        #expect(!AgentChatSession.ended(turn, with: question))
        turn.state = .partial
        turn.completedAt = nil
        #expect(!AgentChatSession.ended(turn, with: question))
    }

    /// #114 A3: a Resume whose turn is gone by the time its check passes sends nothing. r16 (map): only the resume is
    /// refused (#112's stale resume); a message queued meanwhile isn't quoted, and the queue goes on.
    @Test(.timeLimit(.minutes(5))) func aResumeWhoseTurnIsGoneSendsNothingAndTheQueueGoesOn() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let section = replay.answerAfterChange
        let working: JSONValue = .object(["say": .string("Working."), "calls": .array([]), "done": .bool(false)])
        let availability = Availability()
        let connector = ScriptedConnector(script: [section[ai: "question"], working, done("Opened on the result.")].map { reply in
            { _, model in RawCompletion(object: reply, model: model, stop: .complete) }
        }, availability: { await availability.status() })
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)), shared: SharedResources.locate(),
                                           connector: connector, model: "fixture", stepBudget: 1)
        // What the session quoted back so far, pulled from #112's quote as it is read (r16).
        @MainActor final class Notices {
            let session: AgentChatSession
            private var kept: [String] = []
            init(_ session: AgentChatSession) { self.session = session }
            var said: [String] { kept += quoted(session); return kept }
        }
        let notices = Notices(session)
        await session.send(.init(text: try #require(section[ai: "request"].aiString)))
        let open = try #require(session.openQuestion)
        let asked = session.project
        await session.send(.init(text: "Make it longer."))
        guard case .budget = session.status else { Issue.record("Expected the step budget, got \(session.status)"); return }

        let (checking, checkStarted) = AsyncStream<Void>.makeStream()
        let (checked, finishCheck) = AsyncStream<Void>.makeStream()
        await availability.holdNextCheck(entered: checkStarted, released: checked)
        let resuming = Task { await session.resume() }
        for await _ in checking { break }
        await session.send(.init(text: "Make it shorter."))
        session.updateProject(asked)
        finishCheck.yield(())
        await resuming.value
        await session.waitUntilIdle()
        #expect(!notices.said.contains(AgentChatSession.notSentNotice(["Make it shorter."])))
        #expect(session.queuedRequests.isEmpty)
        let requests = await connector.requests
        #expect(requests.count == 3)
        #expect(requests.last?.instruction.contains("Make it shorter.") == true)
        #expect(requests.last?.instruction.contains("You asked:") == false)
        _ = open
    }

    /// #114 A6: a request whose send is cancelled before its check never goes out later: it is quoted back, nothing waits,
    /// and the next answer carries the question.
    @Test func aSendCancelledBeforeItsCheckIsQuotedBack() async throws {
        let section = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json").answerAfterChange
        let (session, connector, notices, _, _) = try await askedQuestion(section)
        let cancelled = Task { await session.send(.init(text: "Takeaway first.")) { withUnsafeCurrentTask { $0?.cancel() } } }
        await cancelled.value
        #expect(notices() == [AgentChatSession.notSentNotice(["Takeaway first."])])
        #expect(session.queuedRequests.isEmpty)

        await session.send(.init(text: "Result"))
        let requests = await connector.requests
        #expect(requests.count == 2)
        let question = try #require(section[ai: "question"][ai: "question"][ai: "text"].aiString)
        #expect(requests.last?.instruction.contains(AgentChatSession.answerMessage(question: question, answer: "Result")) == true)
        #expect(requests.contains { $0.instruction.contains("Takeaway first.") } == false)
    }

    /// #114 A6, r16 (decision 2): a send cancelled while its turn runs stops only that turn. Caller cancellation never holds
    /// the queue, so the message queued behind it goes out, and nothing is quoted.
    @Test(.timeLimit(.minutes(5))) func aSendCancelledWhileItRunsStopsItsTurnAndTheQueuedMessageGoesOut() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let gated = gatedScript([done("Tightened."), done("Shorter now.")], gate: 0)
        let connector = ScriptedConnector(script: gated.script)
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)), shared: SharedResources.locate(),
                                           connector: connector, model: "fixture")
        let running = Task { await session.send(.init(text: "Tighten the opening.")) }
        for await _ in gated.entered { break }
        await session.send(.init(text: "Make it shorter."))
        running.cancel()
        gated.release.yield(())
        await running.value
        await session.waitUntilIdle()
        #expect(quoted(session).isEmpty)
        #expect(session.queuedRequests.isEmpty && !session.needsResume)
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains("Make it shorter.") == true)
        #expect(session.project.agentThread?.turns.first { $0.request.text == "Tighten the opening." }?.state == .stopped)
    }

    /// #114 C1, r16 (decision 2): the caller's cancellation stops its own turn, so the steer it caught is quoted; the message
    /// queued behind it isn't held and goes out.
    @Test(.timeLimit(.minutes(5))) func aCancelledSendQuotesItsSteerAndTheQueuedMessageGoesOut() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let gated = gatedScript([done("Tightened."), done("Shorter now.")], gate: 0)
        let connector = ScriptedConnector(script: gated.script)
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)), shared: SharedResources.locate(),
                                           connector: connector, model: "fixture")
        let running = Task { await session.send(.init(text: "Tighten the opening.")) }
        for await _ in gated.entered { break }
        await session.send(.init(text: "Make it shorter."))
        await session.steer(.init(text: "Keep the joke."))
        running.cancel()
        gated.release.yield(())
        await running.value
        await session.waitUntilIdle()
        #expect(quoted(session) == [AgentChatSession.notSentNotice(["Keep the joke."])])
        #expect(session.queuedRequests.isEmpty && !session.needsResume)
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains("Make it shorter.") == true)
        #expect(requests.contains { $0.instruction.contains("Keep the joke.") } == false)
    }

    /// r17 (R13, Q2): the caller's own cancellation of a request still queued takes it out with its saved row and quotes it
    /// once, in the order it was accepted. Nothing is held, and another caller's request behind it still runs.
    @Test(.timeLimit(.minutes(5))) func cancellingAQueuedRequestsOwnCallerQuotesOnlyItAndTheRequestBehindRuns() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let gated = gatedScript([done("Tightened."), done("Titled.")], gate: 0)
        let connector = ScriptedConnector(script: gated.script)
        let session = try AgentChatSession(project: try ProjectJSON.decode(JSONEncoder().encode(replay.project)), shared: SharedResources.locate(),
                                           connector: connector, model: "fixture")
        let running = Task { await session.send(.init(text: "Tighten the opening.")) }
        for await _ in gated.entered { break }
        // B's caller is cancelled once B is accepted and queued behind A.
        let own = Task { await session.send(.init(text: "Make it shorter."), onAccepted: { withUnsafeCurrentTask { $0?.cancel() } }) }
        _ = await own.value
        await session.send(.init(text: "Add a title."))
        let refused = session.takeRefusedRequests()
        #expect(refused.map(\.request.text) == ["Make it shorter."])
        #expect(refused.map(\.reason) == [AgentChatSession.stoppedBeforeSentReason])
        #expect(!session.needsResume)
        #expect(session.queuedRequests.map(\.request.text) == ["Add a title."])
        #expect(session.project.agentThread?.turns.contains { $0.request.text == "Make it shorter." } == false)
        gated.release.yield(())
        await running.value
        await session.waitUntilIdle()
        #expect(session.takeRefusedRequests().isEmpty)
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains("Add a title.") == true)
        #expect(requests.contains { $0.instruction.contains("Make it shorter.") } == false)
    }

    private func placeVoiceTake(on basis: Project, from node: JSONValue) throws -> Project {
        let asset = try ProjectJSON.decoder().decode(VoiceLabAsset.self, from: JSONEncoder().encode(node[ai: "asset"]))
        let segment = try ProjectJSON.decoder().decode(VoiceLabSegment.self, from: JSONEncoder().encode(node[ai: "segment"]))
        var next = basis
        var assets = next.voiceLab.assets ?? []
        if !assets.contains(where: { $0.id == asset.id }) { assets.append(asset) }
        next.voiceLab.assets = assets
        next.voiceLab.segments = next.voiceLab.segments.filter { $0.id != segment.id } + [segment]
        return next
    }

    private func placeMusicTrack(on basis: Project, from node: JSONValue) throws -> Project {
        let track = try ProjectJSON.decoder().decode(ProjectMusic.self, from: JSONEncoder().encode(node))
        var next = basis
        next.music = next.music.filter { $0.clipId != track.clipId } + [track]
        return next
    }

    private func recordReceipt(on project: Project, offer: AgentTurn.Offer, from node: JSONValue, at time: Date) throws -> Project {
        let assetID = try #require(node[ai: "assetId"].aiString)
        let usdText = try #require(node[ai: "usd"].aiString)
        let usd = try #require(Decimal(string: usdText, locale: Locale(identifier: "en_US_POSIX")))
        return try #require(AgentOffers.recordPurchase(project, offerID: offer.id, assetID: assetID, title: offer.label, usd: usd, at: time))
    }

    /// #129 §5.3 paidVoiceLifecycle: quote two paid voice versions, refuse preview/choose/keep before bind (even after receipt),
    /// bind B via alternateBasis + bindAlternateByOffer, preview B, choose B (declines A), round-trip v10, and undo cleanly.
    @Test(.paidVersionsOn) func paidVoiceLifecycle() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.paidVoiceLifecycle
        let shared = try SharedResources.locate()
        let session = try AgentChatSession(project: basis, shared: shared,
                                           connector: ScriptedConnector(replies: section[ai: "replies"].aiArray), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "request"].aiString)))

        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        #expect(saved.schemaVersion == 10)
        let turn = try #require(saved.agentThread?.turns.first)
        let change = try #require(turn.changes.first)
        let alternates = try #require(change.alternates)
        #expect(turn.reviewState(for: change) == .needsYou)
        #expect(change.chosenAlternate == "A")
        #expect(change.patch.isEmpty)
        let expectedLabels = section[ai: "expectedLabels"].aiArray.compactMap(\.aiString)
        #expect(alternates.map(\.label) == expectedLabels)
        for alt in alternates {
            #expect(alt.offerId != nil)
            #expect(alt.patch.isEmpty)
            #expect(!alt.hasBoundPatch)
        }
        #expect(turn.offers.count == 2)
        for offer in turn.offers {
            #expect(offer.kind == .revoice)
            #expect(offer.state == .offered)
            let quote = try #require(Decimal(string: offer.quoteUSD, locale: Locale(identifier: "en_US_POSIX")))
            #expect(quote >= Decimal(string: "0.05", locale: Locale(identifier: "en_US_POSIX"))!)
        }

        // Invariant 3: unbought versions cannot be previewed, chosen, or kept.
        #expect(throws: AgentTurns.Refusal.self) { _ = try AgentTurns.previewAlternate(saved, turnId: turn.id, changeId: change.id, alternateId: "A") }
        #expect(throws: AgentTurns.Refusal.self) { _ = try AgentTurns.previewAlternate(saved, turnId: turn.id, changeId: change.id, alternateId: "B") }
        #expect(throws: AgentTurns.Refusal.self) { _ = try AgentTurns.chooseAlternate(saved, turnId: turn.id, changeId: change.id, alternateId: "B") }
        #expect(throws: AgentTurns.Refusal.self) { _ = try AgentTurns.keep(saved, turnId: turn.id) }

        // Receipt alone (without bound patch) STILL refuses preview, choose, and keep (Invariant 3).
        let offerBID = try #require(alternates[1].offerId)
        let offerB = try #require(turn.offers.first(where: { $0.id == offerBID }))
        let boughtB = try recordReceipt(on: saved, offer: offerB, from: section[ai: "receiptB"], at: Date(timeIntervalSince1970: 0))
        #expect(throws: AgentTurns.Refusal.self) { _ = try AgentTurns.previewAlternate(boughtB, turnId: turn.id, changeId: change.id, alternateId: "B") }
        #expect(throws: AgentTurns.Refusal.self) { _ = try AgentTurns.chooseAlternate(boughtB, turnId: turn.id, changeId: change.id, alternateId: "B") }
        #expect(throws: AgentTurns.Refusal.self) { _ = try AgentTurns.keep(boughtB, turnId: turn.id) }

        // Bind B on its own basis.
        let basisB = try AgentTurns.alternateBasis(boughtB, offerId: offerB.id)
        #expect(basisB.turnId == turn.id)
        #expect(basisB.changeId == change.id)
        #expect(basisB.alternateId == "B")
        #expect(basisB.basis.voiceLab.segments.isEmpty)

        let placedB = try placeVoiceTake(on: basisB.basis, from: section[ai: "placedTakeB"])
        let boundB = try AgentTurns.bindAlternateByOffer(boughtB, basis: basisB.basis, placed: placedB, offerId: offerB.id)
        let boundRow = try #require(boundB.agentThread?.turns.first?.changes.first)
        let boundAlts = try #require(boundRow.alternates)
        #expect(boundRow.patch.isEmpty)
        #expect(boundB.voiceLab.segments.isEmpty)
        let assetIDs = (boundB.voiceLab.assets ?? []).map(\.id)
        #expect(assetIDs.contains("asset-alt-b"))
        #expect(!boundAlts[0].hasBoundPatch)
        #expect(boundAlts[1].hasBoundPatch)

        // Preview B shows vl-alt-b without mutating saved project.
        let previewB = try AgentTurns.previewAlternate(boundB, turnId: turn.id, changeId: change.id, alternateId: "B")
        #expect(previewB.voiceLab.segments.map(\.id) == ["vl-alt-b"])
        #expect(boundB.voiceLab.segments.isEmpty)

        // Choose B applies B, declines A's offer, keeps B's bought offer, and round-trips v10.
        let chosenB = try AgentTurns.chooseAlternate(boundB, turnId: turn.id, changeId: change.id, alternateId: "B")
        let keptB = try ProjectJSON.decode(ProjectJSON.encode(chosenB))
        #expect(keptB.voiceLab.segments.map(\.id) == ["vl-alt-b"])
        let keptTurn = try #require(keptB.agentThread?.turns.first)
        let keptRow = try #require(keptTurn.changes.first)
        #expect(keptTurn.reviewState(for: keptRow) == .kept)
        #expect(keptRow.alternates == nil)
        let offerAID = try #require(alternates[0].offerId)
        #expect(keptTurn.offers.first(where: { $0.id == offerAID })?.state == .declined)
        #expect(keptTurn.offers.first(where: { $0.id == offerB.id })?.state == .bought)

        // Undo removes vl-alt-b cleanly.
        let undoPlan = try AgentTurns.planUndo(keptB, turnId: turn.id, changeId: keptRow.id)
        #expect(!undoPlan.requiresConfirmation)
        let undone = try AgentTurns.undo(keptB, plan: undoPlan)
        #expect(undone.voiceLab.segments.isEmpty)
    }

    /// #129 §5.3 paidVoiceABSameSlot: buy and bind A (goes live), then buy and bind B on clean basis without A's segment;
    /// pool merge keeps both assets, B.patch never mentions A, Preview/Choose switch cleanly without declining A's bought offer.
    @Test(.paidVersionsOn) func paidVoiceABSameSlot() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.paidVoiceABSameSlot
        let shared = try SharedResources.locate()
        let session = try AgentChatSession(project: basis, shared: shared,
                                           connector: ScriptedConnector(replies: section[ai: "replies"].aiArray), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "request"].aiString)))

        var live = session.project
        let turn = try #require(live.agentThread?.turns.first)
        let change = try #require(turn.changes.first)
        let alternates = try #require(change.alternates)
        let offerA = try #require(turn.offers.first(where: { $0.id == alternates[0].offerId }))
        let offerB = try #require(turn.offers.first(where: { $0.id == alternates[1].offerId }))

        // Buy & bind A (currently chosenAlternate -> goes live immediately).
        live = try recordReceipt(on: live, offer: offerA, from: section[ai: "receiptA"], at: Date(timeIntervalSince1970: 0))
        let basisA = try AgentTurns.alternateBasis(live, offerId: offerA.id)
        let placedA = try placeVoiceTake(on: basisA.basis, from: section[ai: "placedTakeA"])
        live = try AgentTurns.bindAlternateByOffer(live, basis: basisA.basis, placed: placedA, offerId: offerA.id)
        #expect(live.voiceLab.segments.map(\.id) == ["vl-alt-a"])
        let patchA = try #require(live.agentThread?.turns.first?.changes.first?.patch)
        #expect(!patchA.isEmpty)

        // Invariant 2: alternateBasis for B must NOT contain A's segment.
        live = try recordReceipt(on: live, offer: offerB, from: section[ai: "receiptB"], at: Date(timeIntervalSince1970: 1))
        let basisB = try AgentTurns.alternateBasis(live, offerId: offerB.id)
        #expect(basisB.basis.voiceLab.segments.isEmpty)

        let placedB = try placeVoiceTake(on: basisB.basis, from: section[ai: "placedTakeB"])
        live = try AgentTurns.bindAlternateByOffer(live, basis: basisB.basis, placed: placedB, offerId: offerB.id)
        #expect(live.voiceLab.segments.map(\.id) == ["vl-alt-a"])
        let assetIDs = Set((live.voiceLab.assets ?? []).map(\.id))
        #expect(assetIDs.contains("asset-alt-a"))
        #expect(assetIDs.contains("asset-alt-b"))
        let altB = try #require(live.agentThread?.turns.first?.changes.first?.alternates?[1])
        #expect(!altB.patch.isEmpty)
        let mentionsA = altB.patch.contains { $0.path.contains("vl-alt-a") }
        #expect(!mentionsA)

        // Preview B swaps cleanly to vl-alt-b only.
        let previewB = try AgentTurns.previewAlternate(live, turnId: turn.id, changeId: change.id, alternateId: "B")
        #expect(previewB.voiceLab.segments.map(\.id) == ["vl-alt-b"])

        // Choose B switches live to vl-alt-b and keeps BOTH bought offers + total spend.
        let keptB = try AgentTurns.chooseAlternate(live, turnId: turn.id, changeId: change.id, alternateId: "B")
        #expect(keptB.voiceLab.segments.map(\.id) == ["vl-alt-b"])
        let keptOffers = try #require(keptB.agentThread?.turns.first?.offers)
        #expect(keptOffers.first(where: { $0.id == offerA.id })?.state == .bought)
        #expect(keptOffers.first(where: { $0.id == offerB.id })?.state == .bought)
        let spent = AgentTurns.spentUSD(in: keptB)
        #expect(spent == Decimal(string: "0.12", locale: Locale(identifier: "en_US_POSIX"))!)

        let undone = try AgentTurns.undo(keptB, plan: try AgentTurns.planUndo(keptB, turnId: turn.id, changeId: change.id))
        #expect(undone.voiceLab.segments.isEmpty)
    }

    /// #129 §5.3 paidVoiceCrossClipEditDuringGen: a concurrent non-overlapping edit on another clip while B generates
    /// never leaks into B's patch and survives both Choose B and Undo.
    @Test(.paidVersionsOn) func paidVoiceCrossClipEditDuringGen() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.paidVoiceCrossClipEditDuringGen
        let shared = try SharedResources.locate()
        let session = try AgentChatSession(project: basis, shared: shared,
                                           connector: ScriptedConnector(replies: section[ai: "replies"].aiArray), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "request"].aiString)))

        let initial = session.project
        let turn = try #require(initial.agentThread?.turns.first)
        let change = try #require(turn.changes.first)
        let offerBID = try #require(change.alternates?[1].offerId)
        let offerB = try #require(turn.offers.first(where: { $0.id == offerBID }))
        let basisB = try AgentTurns.alternateBasis(initial, offerId: offerB.id)
        let placedB = try placeVoiceTake(on: basisB.basis, from: section[ai: "placedTakeB"])

        // Concurrent non-overlapping edit lands on another clip before B finishes.
        let otherCut = try #require(section[ai: "otherCutWordId"].aiString)
        var editedLive = initial
        editedLive.edits.cutWordIds.append(otherCut)
        editedLive = try recordReceipt(on: editedLive, offer: offerB, from: section[ai: "receiptB"], at: Date(timeIntervalSince1970: 0))

        let bound = try AgentTurns.bindAlternateByOffer(editedLive, basis: basisB.basis, placed: placedB, offerId: offerB.id)
        let altB = try #require(bound.agentThread?.turns.first?.changes.first?.alternates?[1])
        let leaksCut = altB.patch.contains { $0.path.contains("cutWordIds") }
        #expect(!leaksCut)
        #expect(bound.edits.cutWordIds.contains(otherCut))

        let previewB = try AgentTurns.previewAlternate(bound, turnId: turn.id, changeId: change.id, alternateId: "B")
        #expect(previewB.voiceLab.segments.map(\.id) == ["vl-alt-b"])
        #expect(previewB.edits.cutWordIds.contains(otherCut))

        let keptB = try AgentTurns.chooseAlternate(bound, turnId: turn.id, changeId: change.id, alternateId: "B")
        #expect(keptB.voiceLab.segments.map(\.id) == ["vl-alt-b"])
        #expect(keptB.edits.cutWordIds.contains(otherCut))

        let undone = try AgentTurns.undo(keptB, plan: try AgentTurns.planUndo(keptB, turnId: turn.id, changeId: change.id))
        #expect(undone.voiceLab.segments.isEmpty)
        #expect(undone.edits.cutWordIds.contains(otherCut))
    }

    /// #129 §5.3 paidMusicLifecycle: library A + generated bed B (with quote & musicShape), bind B on clean basis without A,
    /// preview B, choose B, and reject cross-clip patches.
    @Test(.paidVersionsOn) func paidMusicLifecycle() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.paidMusicLifecycle
        let shared = try SharedResources.locate()
        let session = try AgentChatSession(project: basis, shared: shared,
                                           connector: ScriptedConnector(replies: section[ai: "replies"].aiArray), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "request"].aiString)))

        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        let turn = try #require(saved.agentThread?.turns.first)
        let change = try #require(turn.changes.first)
        let alternates = try #require(change.alternates)
        #expect(change.chosenAlternate == "A")
        #expect(MusicProject.entry(for: "clip-main", in: saved)?.title == "Warm acoustic")
        #expect(alternates[0].hasBoundPatch)
        #expect(!alternates[1].hasBoundPatch)

        let offerB = try #require(turn.offers.first)
        #expect(turn.offers.count == 1)
        #expect(offerB.kind == .generateMusic)
        #expect(offerB.quoteUSD == section[ai: "expectedQuoteUSD"].aiString)
        #expect(offerB.musicShape?.duckDb == section[ai: "expectedDuckDb"].aiDouble)

        // Receipt alone refuses preview/choose on B.
        let boughtB = try recordReceipt(on: saved, offer: offerB, from: section[ai: "receiptB"], at: Date(timeIntervalSince1970: 0))
        #expect(throws: AgentTurns.Refusal.self) { _ = try AgentTurns.previewAlternate(boughtB, turnId: turn.id, changeId: change.id, alternateId: "B") }
        #expect(throws: AgentTurns.Refusal.self) { _ = try AgentTurns.chooseAlternate(boughtB, turnId: turn.id, changeId: change.id, alternateId: "B") }

        // Invariant 2 & 5: basisB has no Warm acoustic track on clip-main.
        let basisB = try AgentTurns.alternateBasis(boughtB, offerId: offerB.id)
        #expect(MusicProject.entry(for: "clip-main", in: basisB.basis) == nil)

        // Cross-clip music patch is refused by bindAlternateByOffer.
        var wrongClipFields = try #require(section[ai: "placedTrackB"].aiObject)
        wrongClipFields["clipId"] = .string("clip-other")
        let wrongClipPlaced = try placeMusicTrack(on: basisB.basis, from: .object(wrongClipFields))
        do {
            _ = try AgentTurns.bindAlternateByOffer(boughtB, basis: basisB.basis, placed: wrongClipPlaced, offerId: offerB.id)
            Issue.record("Expected cross-clip music bind to be refused")
        } catch AgentTurns.Refusal.invalidPatch {
            // Expected.
        }

        // Valid music track binds cleanly.
        let placedB = try placeMusicTrack(on: basisB.basis, from: section[ai: "placedTrackB"])
        let boundB = try AgentTurns.bindAlternateByOffer(boughtB, basis: basisB.basis, placed: placedB, offerId: offerB.id)
        #expect(MusicProject.entry(for: "clip-main", in: boundB)?.title == "Warm acoustic")
        let previewB = try AgentTurns.previewAlternate(boundB, turnId: turn.id, changeId: change.id, alternateId: "B")
        let previewTrack = MusicProject.entry(for: "clip-main", in: previewB)
        #expect(previewTrack?.id == "gen-piano")
        #expect(previewTrack?.duckDb == -12)

        let chosenB = try AgentTurns.chooseAlternate(boundB, turnId: turn.id, changeId: change.id, alternateId: "B")
        let keptB = try ProjectJSON.decode(ProjectJSON.encode(chosenB))
        #expect(MusicProject.entry(for: "clip-main", in: keptB)?.id == "gen-piano")
        #expect(keptB.agentThread?.turns.first?.changes.first?.alternates == nil)

        let undone = try AgentTurns.undo(keptB, plan: try AgentTurns.planUndo(keptB, turnId: turn.id, changeId: change.id))
        #expect(MusicProject.entry(for: "clip-main", in: undone) == nil)
    }

    /// #129 §5.3 paidMusicABSameSlot: two generated music beds on one clip; buy & bind A, then buy & bind B on clean basis.
    @Test(.paidVersionsOn) func paidMusicABSameSlot() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.paidMusicABSameSlot
        let shared = try SharedResources.locate()
        let session = try AgentChatSession(project: basis, shared: shared,
                                           connector: ScriptedConnector(replies: section[ai: "replies"].aiArray), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "request"].aiString)))

        var live = session.project
        let turn = try #require(live.agentThread?.turns.first)
        let change = try #require(turn.changes.first)
        let alternates = try #require(change.alternates)
        #expect(change.patch.isEmpty)
        let offerA = try #require(turn.offers.first(where: { $0.id == alternates[0].offerId }))
        let offerB = try #require(turn.offers.first(where: { $0.id == alternates[1].offerId }))
        #expect(offerA.musicShape?.duckDb == -12)
        #expect(offerB.musicShape?.duckDb == -15)

        // Buy & bind A (goes live immediately).
        live = try recordReceipt(on: live, offer: offerA, from: section[ai: "receiptA"], at: Date(timeIntervalSince1970: 0))
        let basisA = try AgentTurns.alternateBasis(live, offerId: offerA.id)
        let placedA = try placeMusicTrack(on: basisA.basis, from: section[ai: "placedTrackA"])
        live = try AgentTurns.bindAlternateByOffer(live, basis: basisA.basis, placed: placedA, offerId: offerA.id)
        #expect(MusicProject.entry(for: "clip-main", in: live)?.id == "gen-piano")

        // Buy & bind B on clean basis without A.
        live = try recordReceipt(on: live, offer: offerB, from: section[ai: "receiptB"], at: Date(timeIntervalSince1970: 1))
        let basisB = try AgentTurns.alternateBasis(live, offerId: offerB.id)
        #expect(MusicProject.entry(for: "clip-main", in: basisB.basis) == nil)
        let placedB = try placeMusicTrack(on: basisB.basis, from: section[ai: "placedTrackB"])
        live = try AgentTurns.bindAlternateByOffer(live, basis: basisB.basis, placed: placedB, offerId: offerB.id)
        #expect(MusicProject.entry(for: "clip-main", in: live)?.id == "gen-piano")

        let previewB = try AgentTurns.previewAlternate(live, turnId: turn.id, changeId: change.id, alternateId: "B")
        #expect(MusicProject.entry(for: "clip-main", in: previewB)?.id == "gen-strings")

        let keptB = try AgentTurns.chooseAlternate(live, turnId: turn.id, changeId: change.id, alternateId: "B")
        #expect(MusicProject.entry(for: "clip-main", in: keptB)?.id == "gen-strings")
        let keptOffers = try #require(keptB.agentThread?.turns.first?.offers)
        #expect(keptOffers.first(where: { $0.id == offerA.id })?.state == .bought)
        #expect(keptOffers.first(where: { $0.id == offerB.id })?.state == .bought)
    }

    /// #129 §5.3 revisePaidItemRule: Invariant 1 refuses off-target paid revisions with outsideAim and accepts on-target ones.
    @Test(.paidVersionsOn) func revisePaidItemRule() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.revisePaidItemRule
        let expectedRefusal = try #require(section[ai: "expectedRefusal"].aiString)
        let shared = try SharedResources.locate()

        // 1. Cut w8 -> revise into voice rewrites on w1..w3: refused.
        do {
            let sub = section[ai: "cutOtherWordsRefused"]
            let replies = sub[ai: "initialReplies"].aiArray + sub[ai: "reviseReplies"].aiArray
            let session = try AgentChatSession(project: basis, shared: shared, connector: ScriptedConnector(replies: replies), model: "fixture")
            await session.send(.init(text: try #require(sub[ai: "initialRequest"].aiString)))
            let turn = try #require(session.project.agentThread?.turns.first)
            let orig = try #require(turn.changes.first)
            await session.send(.init(text: try #require(sub[ai: "reviseRequest"].aiString), aim: .change(turn.id, change: orig.id)))
            let expectedCuts = sub[ai: "expectedCutWordIds"].aiArray.compactMap(\.aiString)
            #expect(session.project.edits.cutWordIds == expectedCuts)
            #expect(session.project.agentThread?.turns.first?.offers.isEmpty == true)
            let steps = session.project.agentThread?.turns.last?.steps ?? []
            #expect(steps.contains { !$0.ok && $0.digest.contains(expectedRefusal) })
        }

        // 2. Music row -> revise into voice rewrites: refused.
        do {
            let sub = section[ai: "musicToVoiceRefused"]
            let replies = sub[ai: "initialReplies"].aiArray + sub[ai: "reviseReplies"].aiArray
            let session = try AgentChatSession(project: basis, shared: shared, connector: ScriptedConnector(replies: replies), model: "fixture")
            await session.send(.init(text: try #require(sub[ai: "initialRequest"].aiString)))
            let turn = try #require(session.project.agentThread?.turns.first)
            let orig = try #require(turn.changes.first)
            await session.send(.init(text: try #require(sub[ai: "reviseRequest"].aiString), aim: .change(turn.id, change: orig.id)))
            #expect(MusicProject.entry(for: "clip-main", in: session.project)?.title == "Warm acoustic")
            #expect(session.project.agentThread?.turns.first?.offers.isEmpty == true)
            let steps = session.project.agentThread?.turns.last?.steps ?? []
            #expect(steps.contains { !$0.ok && $0.digest.contains(expectedRefusal) })
        }

        // 3. Cut w1..w3 -> revise into voice rewrites on w1..w3: accepted.
        do {
            let sub = section[ai: "cutToVoiceAccepted"]
            let replies = sub[ai: "initialReplies"].aiArray + sub[ai: "reviseReplies"].aiArray
            let session = try AgentChatSession(project: basis, shared: shared, connector: ScriptedConnector(replies: replies), model: "fixture")
            await session.send(.init(text: try #require(sub[ai: "initialRequest"].aiString)))
            let turn = try #require(session.project.agentThread?.turns.first)
            let orig = try #require(turn.changes.first)
            await session.send(.init(text: try #require(sub[ai: "reviseRequest"].aiString), aim: .change(turn.id, change: orig.id)))
            let revisedTurn = try #require(session.project.agentThread?.turns.first)
            let revised = try #require(revisedTurn.changes.first)
            #expect(revised.reviewVersion == sub[ai: "expectedVersion"].aiInt)
            #expect(session.project.edits.cutWordIds.isEmpty)
            #expect(revised.alternates?.count == 2)
            #expect(revisedTurn.offers.count == 2)
            #expect(revisedTurn.offers.allSatisfy { $0.kind == .revoice })
        }

        // 4. Music row -> revise into two generated music beds on clip-main: accepted.
        do {
            let sub = section[ai: "musicToPaidBedsAccepted"]
            let replies = sub[ai: "initialReplies"].aiArray + sub[ai: "reviseReplies"].aiArray
            let session = try AgentChatSession(project: basis, shared: shared, connector: ScriptedConnector(replies: replies), model: "fixture")
            await session.send(.init(text: try #require(sub[ai: "initialRequest"].aiString)))
            let turn = try #require(session.project.agentThread?.turns.first)
            let orig = try #require(turn.changes.first)
            await session.send(.init(text: try #require(sub[ai: "reviseRequest"].aiString), aim: .change(turn.id, change: orig.id)))
            let revisedTurn = try #require(session.project.agentThread?.turns.first)
            let revised = try #require(revisedTurn.changes.first)
            #expect(revised.reviewVersion == sub[ai: "expectedVersion"].aiInt)
            #expect(MusicProject.entry(for: "clip-main", in: session.project) == nil)
            #expect(revised.alternates?.count == 2)
            #expect(revisedTurn.offers.count == 2)
            #expect(revisedTurn.offers.allSatisfy { $0.kind == .generateMusic })
        }
    }

    /// #129 §5.3 reviseReusingLettersAndLateBind: revising paid A/B reuses letters A/B with unique offer IDs, declines old
    /// offers, refuses late bind on old offer ID with withdrawnTake (while keeping its receipt/spend), and binds new B cleanly.
    @Test(.paidVersionsOn) func reviseReusingLettersAndLateBind() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.reviseReusingLettersAndLateBind
        let shared = try SharedResources.locate()
        let replies = section[ai: "initialReplies"].aiArray + section[ai: "reviseReplies"].aiArray
        let session = try AgentChatSession(project: basis, shared: shared, connector: ScriptedConnector(replies: replies), model: "fixture")
        await session.send(.init(text: try #require(section[ai: "initialRequest"].aiString)))

        let initialProject = session.project
        let turn = try #require(initialProject.agentThread?.turns.first)
        let origRow = try #require(turn.changes.first)
        let origAlts = try #require(origRow.alternates)
        let oldOfferAID = try #require(origAlts[0].offerId)
        let oldOfferBID = try #require(origAlts[1].offerId)
        let oldOfferB = try #require(turn.offers.first(where: { $0.id == oldOfferBID }))
        let oldBasisB = try AgentTurns.alternateBasis(initialProject, offerId: oldOfferB.id)
        let oldPlacedB = try placeVoiceTake(on: oldBasisB.basis, from: section[ai: "oldTakeB"])

        // Revise row into two new paid versions reusing letters A and B.
        await session.send(.init(text: try #require(section[ai: "reviseRequest"].aiString), aim: .change(turn.id, change: origRow.id)))
        let afterRevise = session.project
        let revisedTurn = try #require(afterRevise.agentThread?.turns.first)
        let revisedRow = try #require(revisedTurn.changes.first)
        let revisedAlts = try #require(revisedRow.alternates)
        #expect(revisedAlts.map(\.id) == ["A", "B"])
        let newOfferAID = try #require(revisedAlts[0].offerId)
        let newOfferBID = try #require(revisedAlts[1].offerId)
        #expect(newOfferAID != oldOfferAID)
        #expect(newOfferBID != oldOfferBID)
        #expect(revisedTurn.offers.first(where: { $0.id == oldOfferAID })?.state == .declined)
        #expect(revisedTurn.offers.first(where: { $0.id == oldOfferBID })?.state == .declined)

        // Late purchase settles for oldOfferB -> receipt & spend are preserved, but bindAlternateByOffer throws withdrawnTake.
        let lateSettled = try recordReceipt(on: afterRevise, offer: oldOfferB, from: section[ai: "oldReceiptB"], at: Date(timeIntervalSince1970: 0))
        #expect(lateSettled.agentThread?.turns.first?.offers.first(where: { $0.id == oldOfferBID })?.state == .bought)
        let spent = AgentTurns.spentUSD(in: lateSettled)
        #expect(spent == Decimal(string: "0.04", locale: Locale(identifier: "en_US_POSIX"))!)
        #expect(throws: AgentTurns.Refusal.unavailable(AgentTurns.withdrawnTake)) {
            _ = try AgentTurns.bindAlternateByOffer(lateSettled, basis: oldBasisB.basis, placed: oldPlacedB, offerId: oldOfferBID)
        }

        // New B is still completely untouched and can be bought & bound by newOfferBID.
        let newAltB = try #require(lateSettled.agentThread?.turns.first?.changes.first?.alternates?[1])
        #expect(!newAltB.hasBoundPatch)
        let newOfferB = try #require(lateSettled.agentThread?.turns.first?.offers.first(where: { $0.id == newOfferBID }))
        let boughtNewB = try recordReceipt(on: lateSettled, offer: newOfferB, from: section[ai: "newReceiptB"], at: Date(timeIntervalSince1970: 1))
        let newBasisB = try AgentTurns.alternateBasis(boughtNewB, offerId: newOfferBID)
        let newPlacedB = try placeVoiceTake(on: newBasisB.basis, from: section[ai: "newTakeB"])
        let boundNewB = try AgentTurns.bindAlternateByOffer(boughtNewB, basis: newBasisB.basis, placed: newPlacedB, offerId: newOfferBID)
        let boundNewAltB = try #require(boundNewB.agentThread?.turns.first?.changes.first?.alternates?[1])
        #expect(boundNewAltB.hasBoundPatch)
        let keptNewB = try AgentTurns.chooseAlternate(boundNewB, turnId: turn.id, changeId: revisedRow.id, alternateId: "B")
        #expect(keptNewB.voiceLab.segments.map(\.id) == ["vl-new-b"])
    }

    /// #129 §5.3 claudeModePaidVersions: in Claude mode, free ALWAYS beats paid regardless of position, and all-paid
    /// stays needsYou + pending (never auto-bought, never kept).
    @Test(.paidVersionsOn) func claudeModePaidVersions() async throws {
        let replay = try FixtureLoader.decode(ReplayFixture.self, at: "fixtures/agent-chat/replays/alternates.json")
        let basis = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let section = replay.claudeModePaidVersions
        let shared = try SharedResources.locate()

        // 1. Free A + Paid B -> picks A and keeps it; B stays under Done.
        do {
            let sub = section[ai: "freeAAndPaidB"]
            let session = try AgentChatSession(project: basis, shared: shared,
                                               connector: ScriptedConnector(replies: sub[ai: "replies"].aiArray), model: "fixture", defaultMode: .claude)
            await session.send(.init(text: try #require(sub[ai: "request"].aiString)))
            let turn = try #require(session.project.agentThread?.turns.first)
            let change = try #require(turn.changes.first)
            let alts = try #require(change.alternates)
            #expect(turn.state == .kept)
            #expect(turn.reviewState(for: change) == .kept)
            #expect(change.chosenAlternate == sub[ai: "chosen"].aiString)
            #expect(MusicProject.entry(for: "clip-main", in: session.project)?.title == sub[ai: "expectedTitle"].aiString)
            #expect(change.otherVersionCount == 1)
            #expect(alts[1].offerId != nil)
            #expect(alts[1].patch.isEmpty)
        }

        // 2. Paid A + Free B -> picks B (free beats paid even in second position) and keeps it.
        do {
            let sub = section[ai: "paidAAndFreeB"]
            let session = try AgentChatSession(project: basis, shared: shared,
                                               connector: ScriptedConnector(replies: sub[ai: "replies"].aiArray), model: "fixture", defaultMode: .claude)
            await session.send(.init(text: try #require(sub[ai: "request"].aiString)))
            let turn = try #require(session.project.agentThread?.turns.first)
            let change = try #require(turn.changes.first)
            #expect(turn.state == .kept)
            #expect(turn.reviewState(for: change) == .kept)
            #expect(change.chosenAlternate == sub[ai: "chosen"].aiString)
            #expect(MusicProject.entry(for: "clip-main", in: session.project)?.title == sub[ai: "expectedTitle"].aiString)
            #expect(change.otherVersionCount == 1)
        }

        // 3. Paid A + Paid B -> NEVER auto-kept; stays pending + needsYou with empty patch and zero bought offers.
        do {
            let sub = section[ai: "paidAAndPaidB"]
            let session = try AgentChatSession(project: basis, shared: shared,
                                               connector: ScriptedConnector(replies: sub[ai: "replies"].aiArray), model: "fixture", defaultMode: .claude)
            await session.send(.init(text: try #require(sub[ai: "request"].aiString)))
            let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
            let turn = try #require(saved.agentThread?.turns.first)
            let change = try #require(turn.changes.first)
            #expect(turn.state == .pending)
            #expect(turn.wasKept != true)
            #expect(turn.reviewState(for: change) == .needsYou)
            #expect(change.chosenAlternate == sub[ai: "chosen"].aiString)
            #expect(change.patch.isEmpty)
            #expect(saved.voiceLab.segments.isEmpty)
            #expect(turn.offers.allSatisfy { $0.state == .offered })
            #expect(throws: AgentTurns.Refusal.self) { _ = try AgentTurns.keep(saved, turnId: turn.id) }
        }
    }
}

/// One row of the reentrant-notification table (#114 H4): the operation whose first notification reenters, what the
/// observer starts there, and what must follow.
struct ReentryCase: Sendable, CustomTestStringConvertible {
    enum Operation: Sendable { case allow, decline, resume }
    enum Reentry: Sendable { case send, resume, steer }
    let operation: Operation
    let reentry: Reentry
    let requests: Int
    let quoted: [String]
    let waiting: Bool

    var testDescription: String { "\(operation) × \(reentry)" }

    /// r16 (decision 5, #112's approval model): Allow sends the held request and a nested Continue continues nothing; Not Now
    /// keeps the held request waiting; a steer nested in a Continue goes out as its own request after the continued step.
    static let all: [ReentryCase] = [
        .init(operation: .allow, reentry: .send, requests: 2, quoted: [], waiting: false),
        .init(operation: .allow, reentry: .resume, requests: 1, quoted: [], waiting: false),
        .init(operation: .allow, reentry: .steer, requests: 2, quoted: [], waiting: false),
        .init(operation: .decline, reentry: .send, requests: 0, quoted: [], waiting: true),
        .init(operation: .decline, reentry: .resume, requests: 0, quoted: [], waiting: true),
        .init(operation: .decline, reentry: .steer, requests: 0, quoted: [], waiting: true),
        .init(operation: .resume, reentry: .send, requests: 3, quoted: [], waiting: false),
        .init(operation: .resume, reentry: .resume, requests: 2, quoted: [], waiting: false),
        .init(operation: .resume, reentry: .steer, requests: 3, quoted: [], waiting: false),
    ]
}

/// What the session quoted back since the last look, as #114's notice for one batch (#112 quote, r16 reconcile).
@MainActor private func quoted(_ session: AgentChatSession) -> [String] {
    let refused = session.takeRefusedRequests()
    return refused.isEmpty ? [] : [AgentChatSession.notSentNotice(refused.map(\.request.text))]
}

extension AgentChatSession {
    /// The one open question of a single-clip test, as #114 named it. r16: questions are open per scope, and with one clip
    /// there is at most one.
    fileprivate var openQuestion: AskedQuestion? {
        openQuestions.first.map { AskedQuestion(turn: $0.turn, question: $0.question) }
    }

    /// The digest a whole-project request carries, as #114's `digest()` built it. r16: each run builds its own.
    fileprivate func digest() async -> JSONValue {
        await digest(for: Run(turn: AgentTurn(id: "digest", createdAt: Date(), request: .init(text: ""), connector: "", model: "")))
    }
}
