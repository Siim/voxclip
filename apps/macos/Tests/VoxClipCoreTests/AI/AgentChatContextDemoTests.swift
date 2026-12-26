import Foundation
import Synchronization
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// Open Context Demo from the chat (spec/agent-chat-proposals.md, "Open Context Demo"): the link carries an address only when the
/// creator wrote it, a range on the open clip's clock that the panel uses on the full edited narration, and the owner's beta
/// requests each lead to it in one sentence. Windows runs the same replay (AgentChatContextDemoTests.cs).
@Suite(.offlineFixtures) @MainActor struct AgentChatContextDemoTests {
    private struct Replay: Decodable {
        struct Case: Decodable {
            let name: String
            let message: String
            let args: JSONValue
            let say: String
            let link: AgentTurn.Link
            let addressLeftOut: Bool?
        }
        struct Turn: Decodable {
            let message: String
            let args: JSONValue?
            let say: String
            let link: AgentTurn.Link?
            let addressLeftOut: Bool?
        }
        struct Conversation: Decodable { let name: String; let turns: [Turn] }
        struct Placement: Decodable { let start: Double; let end: Double; let length: Double }
        struct Still: Decodable { let companionFrom: String; let message: String; let call: JSONValue; let say: String; let footageStart: Double }
        let project: String
        let clipId: String
        let placement: Placement
        let shortProject: String
        let shortClipId: String
        let stillRule: String
        let oldRule: String
        let still: Still
        let promptRule: String
        let forbidden: [String]
        let cases: [Case]
        let conversations: [Conversation]
    }

    private struct Addresses: Decodable {
        struct Text: Decodable { let text: String; let addresses: [String] }
        struct Match: Decodable { let messages: [String]; let url: String; let creators: Bool }
        struct History: Decodable {
            let turns: Int, window: Int, creatorTurn: Int, runTurn: Int, summaryTurn: Int, answerTurn: Int
            let creatorText: String, address: String, runText: String, summaryText: String, answerText: String
        }
        let texts: [Text]
        let matches: [Match]
        let history: History
    }

    private func project(selecting clipID: String? = nil, from path: String = "projects/clip-from-long-take.voxclip") throws -> Project {
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/\(path)"))
        for index in project.edits.clips.indices { project.edits.clips[index].selected = project.edits.clips[index].id == clipID }
        return project
    }

    static func isOneSentence(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.contains("\n"), let last = trimmed.last, ".!?".contains(last) else { return false }
        return trimmed.dropLast().range(of: #"[.!?]\s+\S"#, options: .regularExpression) == nil
    }

    @Test func theOwnersRequestsEachLeadToOneOpenContextDemoLinkInOneSentence() async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/context-demo.json")
        #expect(replay.cases.count == 4)
        for item in replay.cases {
            let call: JSONValue = .object(["tool": .string("point_to"), "args": item.args])
            let connector = ScriptedConnector(replies: [
                .object(["say": .string("Opening Context demo."), "done": .bool(false), "calls": .array([call])]),
                .object(["say": .string(item.say), "done": .bool(true), "calls": .array([])])
            ])
            let session = try AgentChatSession(project: project(selecting: replay.clipId, from: replay.project), shared: SharedResources.locate(),
                connector: connector, model: "fixture")
            // The owner had the clip open in the viewer, which the live view tells the session (review 3c).
            session.context = .init(clipID: replay.clipId)
            await session.send(.init(text: item.message, writtenByCreator: true))
            let requests = await connector.requests
            try #require(requests.count == 2, "\(item.name)")
            // The instructions say what the creator can do, and the chat hears the link it made.
            #expect(requests[0].system.contains(replay.promptRule), "\(item.name)")
            #expect(requests[1].instruction.contains("Open Context Demo"), "\(item.name)")
            #expect(requests[1].instruction.contains("addressLeftOut") == (item.addressLeftOut == true), "\(item.name)")
            let turn = try #require(session.project.agentThread?.turns.last)
            #expect(turn.links == [item.link], "\(item.name)")
            #expect(turn.summary == item.say && Self.isOneSentence(turn.summary), "\(item.name)")
            for word in replay.forbidden { #expect(!turn.summary.localizedCaseInsensitiveContains(word), "\(item.name): \(word)") }
            #expect(turn.changes.isEmpty, "\(item.name)")
            // The link is saved: a v10 field, so the file is written at v10 and reads back the same.
            let saved = try JSONProjectStore.decode(JSONProjectStore.encode(session.project))
            #expect(saved.schemaVersion == 10, "\(item.name)")
            #expect(saved.agentThread?.turns.last?.links == [item.link], "\(item.name)")
            // Following the link: 0:08–0:13 on the open clip's clock lands where the panel maps the playhead, for 5 seconds.
            guard let start = item.link.start, let end = item.link.end else { continue }
            #expect(start == replay.placement.start && end == replay.placement.end, "\(item.name)")
            let scoped = try RenderCallerInputs.timeline(project: session.project, clipID: item.link.target)
            let full = try RenderCallerInputs.timeline(project: session.project)
            let mapped = try usable(ContextDemoChatLink.placement(project: session.project, clipID: item.link.target, start: start, end: end))
            #expect(abs(mapped.position - full.mapTime(scoped.sourceTime(start))) < 0.000_001, "\(item.name)")
            #expect(abs((mapped.length ?? 0) - replay.placement.length) < 0.000_001, "\(item.name)")
            // On a 3-second clip the same times are past its end: a reason, never the playhead.
            let short = reason(ContextDemoChatLink.placement(project: try project(from: replay.shortProject), clipID: replay.shortClipId,
                                                             start: start, end: end))
            #expect(short?.contains("past the end of this clip") == true, "\(item.name)")
        }
    }

    /// Review 2c, finding 12: a still from a recording that is already in the project stays a screenshot on the timeline;
    /// the Context demo rule covers only pages, windows and the creator's own image files.
    @Test func aStillFromARecordingInTheProjectStaysAScreenshot() async throws {
        struct Placed: Decodable { let recordingHash: String; let companion: MediaReference }
        struct Mark: Decodable { let placed: Placed }
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/context-demo.json")
        let mark = try FixtureLoader.decode(Mark.self, at: "fixtures/\(replay.still.companionFrom)")
        let connector = ScriptedConnector(replies: [
            .object(["say": .string("Adding the still."), "done": .bool(false), "calls": .array([replay.still.call])]),
            .object(["say": .string(replay.still.say), "done": .bool(true), "calls": .array([])]),
        ])
        var project = try ContextDemoProject.upgradeToV4(project(selecting: replay.shortClipId, from: replay.shortProject))
        project.media.source.recordingHash = mark.placed.recordingHash
        project.media.additionalSources = [mark.placed.companion]
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(.init(text: replay.still.message, writtenByCreator: true))
        let requests = await connector.requests
        try #require(requests.count == 2, "\(session.status)")
        #expect(requests[0].system.contains(replay.stillRule) && requests[0].system.contains(replay.promptRule))
        #expect(!requests[0].system.contains(replay.oldRule))
        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(turn.links == nil && turn.summary == replay.still.say && Self.isOneSentence(turn.summary))
        let still = try #require(session.project.media.footage.first, "\(String(describing: turn.check))")
        #expect(still.kind == .screenshot && still.footage.sourceKey == mark.placed.companion.recordingHash && still.footage.start == replay.still.footageStart)
        #expect(session.project.contextDemo == nil)
    }

    /// The owner pasted the address in one message and asked for it in later ones; an address only the agent wrote stays out.
    @Test func anAddressTheCreatorPastedEarlierCountsButOneOnlyInASummaryDoesNot() async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/context-demo.json")
        #expect(replay.conversations.count == 2)
        for conversation in replay.conversations {
            var replies: [JSONValue] = []
            for turn in conversation.turns {
                if let args = turn.args {
                    replies.append(.object(["say": .string("Opening Context demo."), "done": .bool(false),
                                            "calls": .array([.object(["tool": .string("point_to"), "args": args])])]))
                }
                replies.append(.object(["say": .string(turn.say), "done": .bool(true), "calls": .array([])]))
            }
            let connector = ScriptedConnector(replies: replies)
            let session = try AgentChatSession(project: project(selecting: replay.clipId, from: replay.project), shared: SharedResources.locate(),
                connector: connector, model: "fixture")
            // The owner had the clip open in the viewer, which the live view tells the session (review 3c).
            session.context = .init(clipID: replay.clipId)
            for (index, turn) in conversation.turns.enumerated() {
                let sent = await connector.requests.count
                await session.send(.init(text: turn.message, writtenByCreator: true))
                let requests = await connector.requests
                let saved = try #require(session.project.agentThread?.turns.last, "\(conversation.name) \(index)")
                #expect(saved.request.text == turn.message && saved.summary == turn.say, "\(conversation.name) \(index)")
                #expect(saved.links == turn.link.map { [$0] }, "\(conversation.name) \(index)")
                #expect(Self.isOneSentence(saved.summary), "\(conversation.name) \(index)")
                if turn.args != nil {
                    try #require(requests.count == sent + 2, "\(conversation.name) \(index)")
                    #expect(requests[sent + 1].instruction.contains("addressLeftOut") == (turn.addressLeftOut == true),
                            "\(conversation.name) \(index)")
                }
            }
        }
    }

    /// Review 2c, finding 2: the model offers an answer that holds an address, the creator presses it, and the answer waits in
    /// the queue behind another clip's request. Its text is the model's, so the link opens without the address; the same text
    /// typed in the composer keeps it.
    @Test(.timeLimit(.minutes(5))) func anAnswerButtonsTextIsTheModelsEvenAfterItWaitsInTheQueue() async throws {
        let address = "https://example.org/chart"
        let asking: JSONValue = .object([
            "say": .string("Which page?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Which page should go over this?"), "answers": .array([.string("Use \(address)"), .string("Skip")])]),
        ])
        let pointing: JSONValue = .object(["say": .string("Opening Context demo."), "done": .bool(false), "calls": .array([
            .object(["tool": .string("point_to"), "args": .object(["panel": .string("contextDemo"), "url": .string(address)])])])])
        let done: JSONValue = .object(["say": .string("Open Context Demo is ready."), "done": .bool(true), "calls": .array([])])
        let (held, heldStarted) = AsyncStream<Void>.makeStream()
        let (release, releaseHeld) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [
            { _, model in .init(object: asking, model: model, stop: .complete) },
            { _, model in
                heldStarted.yield(())
                for await _ in release { break }
                return .init(object: done, model: model, stop: .complete)
            },
            { _, model in .init(object: pointing, model: model, stop: .complete) },
            { _, model in .init(object: done, model: model, stop: .complete) },
            { _, model in .init(object: pointing, model: model, stop: .complete) },
            { _, model in .init(object: done, model: model, stop: .complete) },
        ])
        let session = try AgentChatSession(project: project(selecting: "clip-2f1c"), shared: SharedResources.locate(),
            connector: connector, model: "fixture")
        defer { releaseHeld.finish() }
        // One slot, so the answer waits while the other clip's request runs.
        session.scheduler = AgentChatScheduler(maxConcurrent: 1)
        await session.send(.init(text: "Put a chart page over this sentence.", aim: .clip("clip-2f1c"), writtenByCreator: true))
        let card = try #require(session.openQuestions.first)
        let other = Task { await session.send(.init(text: "Tighten the other clip.", aim: .clip("clip-9a0b"), writtenByCreator: true)) }
        for await _ in held { break }
        // The button sends the option's text; the session never marks it as the creator's.
        #expect(await session.send(.init(text: "Use \(address)", aim: .clip("clip-2f1c")), answering: card.turn) == nil)
        #expect(session.queuedRequests.map(\.request.text) == ["Use \(address)"])
        #expect(session.isAnswerWaiting(for: card.turn))
        releaseHeld.yield(())
        await other.value
        await session.waitUntilIdle()
        var requests = await connector.requests
        try #require(requests.count == 4)
        #expect(requests[3].instruction.contains("addressLeftOut"))
        let answered = try #require(session.project.agentThread?.turns.last)
        #expect(answered.request.text == "Use \(address)")
        #expect(answered.links?.count == 1 && answered.links?.first?.url == nil)
        // The same words typed in the composer are the creator's.
        await session.send(.init(text: "Use \(address)", aim: .clip("clip-2f1c"), writtenByCreator: true))
        requests = await connector.requests
        try #require(requests.count == 6)
        #expect(!requests[5].instruction.contains("addressLeftOut"))
        #expect(session.project.agentThread?.turns.last?.links?.first?.url == address)
        // Review 3c: only this session's link knows the creator gave the address; the file keeps the address, not that.
        #expect(answered.links?.first?.addressFromCreator == false)
        let live = try #require(session.project.agentThread?.turns.last?.links?.first)
        #expect(live.addressFromCreator)
        let saved = try #require(JSONProjectStore.decode(JSONProjectStore.encode(session.project)).agentThread?.turns.last?.links?.first)
        #expect(saved == live && saved.url == address && !saved.addressFromCreator)
    }

    /// Review 3c: a link made after the creator typed the address in a steer to the running request knows they gave it.
    @Test(.timeLimit(.minutes(5))) func aLinkFromATypedSteerKnowsTheCreatorGaveItsAddress() async throws {
        let address = "https://example.org/steered-chart"
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let reading: JSONValue = .object(["say": .string("Reading the clip."), "done": .bool(false), "calls": .array([read])])
        let pointing: JSONValue = .object(["say": .string("Opening Context demo."), "done": .bool(false), "calls": .array([
            .object(["tool": .string("point_to"), "args": .object(["panel": .string("contextDemo"), "url": .string(address)])])])])
        let done: JSONValue = .object(["say": .string("Open Context Demo is ready."), "done": .bool(true), "calls": .array([])])
        let (held, heldStarted) = AsyncStream<Void>.makeStream()
        let (release, releaseHeld) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [
            { _, model in
                heldStarted.yield(())
                for await _ in release { break }
                return .init(object: reading, model: model, stop: .complete)
            },
            { _, model in .init(object: pointing, model: model, stop: .complete) },
            { _, model in .init(object: done, model: model, stop: .complete) },
        ])
        let session = try AgentChatSession(project: project(selecting: "clip-2f1c"), shared: SharedResources.locate(),
            connector: connector, model: "fixture")
        defer { releaseHeld.finish() }
        let sending = Task { await session.send(.init(text: "Put a chart page over this sentence.", aim: .clip("clip-2f1c"), writtenByCreator: true)) }
        for await _ in held { break }
        #expect(await session.steer(.init(text: "The chart is at \(address)", aim: .clip("clip-2f1c"), writtenByCreator: true)) == nil)
        releaseHeld.yield(())
        await sending.value
        await session.waitUntilIdle()
        let requests = await connector.requests
        try #require(requests.count == 3, "Chat stopped at \(session.status)")
        #expect(!requests[2].instruction.contains("addressLeftOut"))
        let link = try #require(session.project.agentThread?.turns.last?.links?.first)
        #expect(link.url == address && link.addressFromCreator)
    }

    @Test func creatorAddressesFollowTheSharedVectorsAndOutliveTheHistoryWindow() throws {
        let vectors = try FixtureLoader.decode(Addresses.self, at: "fixtures/agent-chat/creator-addresses.json")
        // Exact scalars: Swift's own == would call the composed and decomposed é the same.
        func scalars(_ list: [String]) -> [[Unicode.Scalar]] { list.map { Array($0.unicodeScalars) } }
        for item in vectors.texts {
            #expect(scalars(ContextDemoChatLink.addresses(in: item.text)) == scalars(item.addresses), "\(item.text)")
        }
        for item in vectors.matches {
            #expect(ContextDemoChatLink.isCreators(item.url, in: item.messages) == item.creators, "\(item.messages) \(item.url)")
        }
        let history = vectors.history
        let turns = (1...history.turns).map { number in
            let text = number == history.creatorTurn ? history.creatorText : number == history.runTurn ? history.runText
                : number == history.answerTurn ? history.answerText : "Turn \(number)"
            // Every turn but the answer button's was typed in the composer; a run row's text is its title.
            return AgentTurn(id: "t\(number)", kind: number == history.runTurn ? .run : .agent, createdAt: Date(timeIntervalSince1970: Double(number)),
                             request: .init(text: text, writtenByCreator: number != history.answerTurn), connector: "claude-code", model: "default",
                             summary: number == history.summaryTurn ? history.summaryText : "Done.", state: .kept)
        }
        var project = try project()
        project.agentThread = AgentThread(id: "thread", turns: turns)
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: ScriptedConnector(replies: []),
            model: "fixture")
        let thread = session.history(excluding: "current")
        #expect(thread.count == history.window + 1)
        #expect(thread.first == .object(["creatorAddresses": .array([.string(history.address)])]))
        #expect(thread.dropFirst().first?[ai: "id"].aiString == "t\(history.turns - history.window + 1)")
        // The creator's own messages include the turns the window leaves out, never a run entry or a summary.
        let messages = ContextDemoChatLink.creatorMessages(thread: project.agentThread, request: .init(text: "Put it over 0:08", writtenByCreator: true),
                                                           steers: [.init(text: "steer https://example.com/typed-steer", writtenByCreator: true),
                                                                    .init(text: "chip https://example.com/chip")])
        #expect(ContextDemoChatLink.isCreators(history.address, in: messages))
        #expect(ContextDemoChatLink.isCreators("https://example.com/typed-steer", in: messages))
        #expect(!ContextDemoChatLink.isCreators("https://example.com/run-entry", in: messages))
        #expect(!ContextDemoChatLink.isCreators("https://example.com/agent-summary", in: messages))
        #expect(!ContextDemoChatLink.isCreators("https://example.com/button-answer", in: messages))
        #expect(!ContextDemoChatLink.isCreators("https://example.com/chip", in: messages))
        // Read back from the file, no request can be told apart from an answer button's, so none counts.
        let reloaded = try JSONProjectStore.decode(JSONProjectStore.encode(project))
        #expect(ContextDemoChatLink.creatorMessages(thread: reloaded.agentThread, request: .init(text: "Again"), steers: []).isEmpty)
        // A short thread shows every turn's own text and carries nothing extra.
        project.agentThread = AgentThread(id: "thread", turns: Array(turns.prefix(5)))
        let short = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: ScriptedConnector(replies: []),
            model: "fixture")
        #expect(short.history(excluding: "current").allSatisfy { $0[ai: "creatorAddresses"] == .null })
    }

    @Test func anAddressCountsOnlyWhenTheCreatorWroteIt() {
        let address = "https://example.com/startups/revenue"
        #expect(ContextDemoChatLink.isCreators(address, in: ["Put the chart from \(address) over 0:08 to 0:13"]))
        #expect(ContextDemoChatLink.isCreators(address, in: ["The chart is here (\(address))."]))
        #expect(ContextDemoChatLink.isCreators(address, in: ["chart at example.com/startups/revenue please"]))
        // A plain word is never a host the creator wrote, whatever scheme the model puts in front of it.
        #expect(!ContextDemoChatLink.isCreators("https://chart", in: ["Show the chart here"]))
        #expect(!ContextDemoChatLink.isCreators("http://revenue", in: ["the revenue chart"]))
        #expect(ContextDemoChatLink.isCreators(address, in: ["Show the chart", "steer: \(address)"]))
        #expect(!ContextDemoChatLink.isCreators(address, in: ["Show the chart from that page over 0:08 to 0:13"]))
        #expect(!ContextDemoChatLink.isCreators(address, in: ["\(address)/2026"]))
        #expect(!ContextDemoChatLink.isCreators(address + "?ref=transcript", in: ["Put the chart from \(address) over it"]))
        #expect(!ContextDemoChatLink.isCreators("", in: [""]))
    }

    private func usable(_ placement: ContextDemoChatLink.Placement) throws -> (position: Double, length: Double?) {
        guard case .usable(let position, let length) = placement else {
            Issue.record("unusable: \(placement)")
            throw ContextDemoError.invalidPlacement
        }
        return (position, length)
    }

    private func reason(_ placement: ContextDemoChatLink.Placement) -> String? {
        if case .unusable(let reason) = placement { return reason }
        return nil
    }

    @Test func aRangeOnALateClipWithCutsBeforeItLandsOnTheFullNarration() throws {
        let project = try project()
        // clip-2f1c starts at w10, 5.9 seconds into the take, and w9 before it is cut.
        #expect(project.edits.cutWordIds.contains("w9"))
        let scoped = try RenderCallerInputs.timeline(project: project, clipID: "clip-2f1c")
        let full = try RenderCallerInputs.timeline(project: project)
        let mapped = try usable(ContextDemoChatLink.placement(project: project, clipID: "clip-2f1c", start: 0.5, end: 1.5))
        // As the panel maps the clip-local playhead: through source time into the full edited narration.
        #expect(abs(mapped.position - full.mapTime(scoped.sourceTime(0.5))) < 0.000_001)
        #expect(mapped.position > 5)
        #expect(mapped.position < scoped.sourceTime(0.5) - 0.1)
        #expect(abs((mapped.length ?? 0) - 1) < 0.001)
        let take = try usable(ContextDemoChatLink.placement(project: project, clipID: nil, start: 0.5, end: 1.5))
        #expect(abs(take.position - 0.5) < 0.000_001 && abs((take.length ?? 0) - 1) < 0.001)
        #expect(reason(ContextDemoChatLink.placement(project: project, clipID: "clip-2f1c", start: 2, end: 1)) != nil)
        #expect(reason(ContextDemoChatLink.placement(project: project, clipID: "gone", start: 0, end: 1))?.contains("removed") == true)
    }

    /// Review 2c, findings 6 and 14: a clip ends where its last kept part ends, not where the recording does. An exact or
    /// overshooting end stops there, a start at or past it is a reason, and so is a removed clip, never the full take.
    @Test func aRangeStopsAtTheClipsLastKeptPartAndAStartPastItIsAReason() throws {
        let project = try project()
        let scoped = try RenderCallerInputs.timeline(project: project, clipID: "clip-2f1c")
        let full = try RenderCallerInputs.timeline(project: project)
        let clipEnd = scoped.duration
        #expect(clipEnd > 2 && clipEnd < 5, "w10 to w17 is about 3.3 seconds")
        #expect(full.duration > clipEnd + 5, "the take goes on well past the clip")
        let exact = try usable(ContextDemoChatLink.placement(project: project, clipID: "clip-2f1c", start: 1, end: clipEnd))
        let over = try usable(ContextDemoChatLink.placement(project: project, clipID: "clip-2f1c", start: 1, end: 13))
        #expect(abs((exact.length ?? 0) - (clipEnd - 1)) < 0.000_001)
        #expect(over == exact)
        // The picture ends with the clip's last word on the full narration, not after the rest of the take.
        #expect(abs(over.position + (over.length ?? 0) - full.mapTime(scoped.sourceTime(clipEnd - 0.000_1))) < 0.001)
        for start in [clipEnd, clipEnd + 4] {
            let why = reason(ContextDemoChatLink.placement(project: project, clipID: "clip-2f1c", start: start, end: start + 2))
            #expect(why?.hasSuffix("Use the playhead.") == true && why?.contains("past the end of this clip") == true, "\(start)")
        }
        // The full take has its own clock and end.
        let take = try usable(ContextDemoChatLink.placement(project: project, clipID: nil, start: 8, end: 13))
        #expect(take.position == 8 && take.length == 5)
        #expect(reason(ContextDemoChatLink.placement(project: project, clipID: nil, start: full.duration, end: full.duration + 1)) != nil)
    }

    /// Review 2c, finding 7: a story whose parts play out of order, or forward with a gap, can't take Context demo in preview
    /// or export, so its range is a reason, the renderer's own check says so, and Full Take still works.
    @Test func aStoryThePreviewCannotDrawOverIsAReason() throws {
        var project = try project()
        let reordered = ClipRange(id: "story-back", startWordId: "w18", endWordId: "w23", origin: .manual,
                                  parts: [ClipPart(id: "later", startWordId: "w18", endWordId: "w20"), ClipPart(id: "earlier", startWordId: "w10", endWordId: "w12")])
        let gapped = ClipRange(id: "story-gap", startWordId: "w10", endWordId: "w20", origin: .manual,
                               parts: [ClipPart(id: "first", startWordId: "w10", endWordId: "w12"), ClipPart(id: "second", startWordId: "w18", endWordId: "w20")])
        project.edits.clips += [reordered, gapped]
        for clip in ["story-back", "story-gap"] {
            #expect(throws: (any Error).self, "\(clip)") { _ = try RenderCallerInputs.contextDemoScope(project: project, clipID: clip) }
            #expect(reason(ContextDemoChatLink.placement(project: project, clipID: clip, start: 0.5, end: 1)) == ContextDemoChatLink.unrenderable, "\(clip)")
        }
        #expect(try RenderCallerInputs.contextDemoScope(project: project, clipID: "clip-2f1c").scope.end > 5)
        _ = try usable(ContextDemoChatLink.placement(project: project, clipID: nil, start: 0.5, end: 1))
    }

    /// Review 2c, finding 13: a request sent with words selected on a late clip schedules against the whole project, but the
    /// times in its reply are still on that clip's clock, so the link names the clip.
    @Test func aRangeFromAWordsRequestIsOnTheOpenClipsClock() async throws {
        let call: JSONValue = .object(["tool": .string("point_to"), "args": .object(["panel": .string("contextDemo"), "source": .string("picture"),
                                                                                     "start": .number(1), "end": .number(3)])])
        let connector = ScriptedConnector(replies: [
            .object(["say": .string("Opening Context demo."), "done": .bool(false), "calls": .array([call])]),
            .object(["say": .string("Open Context Demo to add your picture over 0:01–0:03."), "done": .bool(true), "calls": .array([])]),
        ])
        let session = try AgentChatSession(project: project(selecting: "clip-9a0b"), shared: SharedResources.locate(),
            connector: connector, model: "fixture")
        // The clip open in the live view (review 3c: the view's clip, not the first selected one).
        session.context = .init(clipID: "clip-9a0b")
        let request = AgentTurn.Request(text: "Put my chart over 0:01 to 0:03 of this clip.", aim: .words("source", ids: ["w19", "w20"]),
                                        writtenByCreator: true)
        #expect(AgentChatScope.resolve(request: request, in: session.project) == .wholeProject)
        await session.send(request)
        let link = try #require(session.project.agentThread?.turns.last?.links?.first)
        #expect(link.target == "clip-9a0b" && link.start == 1 && link.end == 3 && link.source == "picture")
    }

    private func pointingAtOneToThree() -> ScriptedConnector {
        let call: JSONValue = .object(["tool": .string("point_to"), "args": .object(["panel": .string("contextDemo"), "source": .string("picture"),
                                                                                     "start": .number(1), "end": .number(3)])])
        return ScriptedConnector(replies: [
            .object(["say": .string("Opening Context demo."), "done": .bool(false), "calls": .array([call])]),
            .object(["say": .string("Open Context Demo to add your picture over 0:01–0:03."), "done": .bool(true), "calls": .array([])]),
        ])
    }

    /// Review 3c: a request sent with Full Take open is on Full Take's clock, even with a kept clip selected that starts later,
    /// so 0:01 to 0:03 stays 0:01 to 0:03 of the full take instead of landing on that clip.
    @Test func aRangeAskedForOnFullTakeStaysOnFullTake() async throws {
        let connector = pointingAtOneToThree()
        let session = try AgentChatSession(project: project(selecting: "clip-9a0b"), shared: SharedResources.locate(),
            connector: connector, model: "fixture")
        session.context = .init()
        await session.send(.init(text: "Put my chart over 0:01 to 0:03.", writtenByCreator: true))
        let link = try #require(session.project.agentThread?.turns.last?.links?.first)
        #expect(link.target == nil && link.start == 1 && link.end == 3 && link.unknownClockRange == nil)
    }

    /// Review 3c: nothing says what was open when a request that waited in the saved queue was sent, so its range is never
    /// guessed onto a clip or Full Take. The link holds it in memory only, the tool result says so, and the file keeps the
    /// link without a range.
    @Test(.timeLimit(.minutes(5))) func aRangeFromARequestReopenedFromTheSavedQueueIsNeverGuessed() async throws {
        let connector = pointingAtOneToThree()
        var project = try project(selecting: "clip-9a0b")
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: [
            AgentTurn(id: "t1", createdAt: Date(timeIntervalSince1970: 1_795_790_000),
                      request: .init(text: "Put my chart over 0:01 to 0:03.", aim: .words("source", ids: ["w19", "w20"])),
                      connector: "claude-code", model: "fixture", state: .queued),
        ])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        // What is open now says nothing about when it was sent.
        session.context = .init(clipID: "clip-9a0b")
        try #require(session.queuedRequests.count == 1)
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        let requests = await connector.requests
        try #require(requests.count == 2, "Chat stopped at \(session.status)")
        #expect(requests[1].instruction.contains("rangeUnknown"))
        let link = try #require(session.project.agentThread?.turns.last?.links?.first)
        #expect(link.target == nil && link.start == nil && link.end == nil && link.unknownClockRange == 1...3)
        let saved = try #require(JSONProjectStore.decode(JSONProjectStore.encode(session.project)).agentThread?.turns.last?.links?.first)
        #expect(saved == link && saved.start == nil && saved.unknownClockRange == nil)
    }

    @Test func pointToChecksWhatAContextDemoLinkMayCarry() async throws {
        let fixture = try FixtureLoader.decode(JSONValue.self, at: "fixtures/agent-chat/tool-cases.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture[ai: "project"].aiString ?? ""))
        let shared = try SharedResources.locate()
        let demo = fixture[ai: "pointToContextDemo"]
        let link = try await HarnessTools.call(.pointTo, arguments: demo[ai: "arguments"], project: project, shared: shared)
        #expect(link.fields["label"]?.aiString == demo[ai: "label"].aiString)
        for key in ["panel", "target", "url", "start", "end", "source"] {
            #expect(link.fields[key] == demo[ai: "arguments"][ai: key], "\(key)")
        }
        #expect(link.proposal == nil)
        func refused(_ arguments: [String: JSONValue]) async -> Bool {
            do { _ = try await HarnessTools.call(.pointTo, arguments: .object(arguments), project: project, shared: shared); return false }
            catch { return true }
        }
        #expect(await refused(fixture[ai: "pointToMisplacedSeed"][ai: "arguments"].aiObject ?? [:]))
        let base: [String: JSONValue] = ["panel": .string("contextDemo")]
        #expect(await refused(base.merging(["url": .string("http://example.com/chart")]) { $1 }))
        #expect(await refused(base.merging(["url": .string("https://example.com/chart?token=secret")]) { $1 }))
        #expect(await refused(base.merging(["start": .number(8)]) { $1 }))
        #expect(await refused(base.merging(["start": .number(8), "end": .number(40)]) { $1 }))
        #expect(await refused(base.merging(["start": .number(9), "end": .number(8)]) { $1 }))
        #expect(await refused(base.merging(["source": .string("picture"), "url": .string("https://example.com/chart")]) { $1 }))
        #expect(await refused(base.merging(["target": .string("clip-missing")]) { $1 }))
        #expect(!(await refused(base.merging(["source": .string("picture"), "start": .number(8), "end": .number(13)]) { $1 })))
    }

    /// Picture ids come from a counter of the run, never from its saved steps (review 2 of the finished picture, point 9):
    /// a Continue reloads the saved turn, whose step list is capped, so a step count can come back and with it an id an
    /// earlier picture was given.
    @Test func picturesWithoutARowTakeTheirIDsFromTheRun() async throws {
        struct Placed: Decodable { let recordingHash: String; let companion: MediaReference }
        struct Mark: Decodable { let placed: Placed }
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/context-demo.json")
        let mark = try FixtureLoader.decode(Mark.self, at: "fixtures/\(replay.still.companionFrom)")
        var project = try ContextDemoProject.upgradeToV4(project(selecting: replay.shortClipId, from: replay.shortProject))
        project.media.source.recordingHash = mark.placed.recordingHash
        project.media.additionalSources = [mark.placed.companion]
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: ScriptedConnector(replies: []),
                                           model: "fixture", finishedFrames: { _, _, times in
            times.map { .init(renderedSeconds: $0.seconds, jpeg: "AA==") }
        })
        var run = AgentChatSession.Run(turn: AgentTurn(id: "t1", createdAt: Date(), request: .init(text: replay.still.message, writtenByCreator: true),
                                                       connector: "fixture", model: "fixture"))
        var ids: [String] = []
        for words in [(12.0, 13.0), (15.0, 16.0)] {
            var args = try #require(replay.still.call[ai: "args"].aiObject)
            var effects = try #require(args["effects"]?.aiArray)
            guard case .object(var effect) = effects[0] else { return }
            effect["startWord"] = .number(words.0)
            effect["endWord"] = .number(words.1)
            effects[0] = .object(effect)
            args["effects"] = .array(effects)
            _ = try await session.perform(.init(tool: "propose_timeline", args: .object(args)), run: &run, expectedProposalInputs: session.project)
            let proposed = try #require(run.results.last)
            try #require(proposed[ai: "ok"].aiBool == true, "\(proposed)")
            ids += proposed[ai: "result"][ai: "changes"].aiArray.compactMap { $0[ai: "id"].aiString }
            // As a Continue that reloads a capped step list would leave it.
            run.turn.steps = []
        }
        #expect(ids.count == 2 && Set(ids).count == 2, "\(ids)")
        #expect(Set(run.looks.keys).isSuperset(of: ids))
    }


    /// Review cause 2: a still on an existing clip changes only its footage, which no change row records. The result still
    /// hands out a handle in `changes`, a look with it is accepted while the still is as proposed, and refused once it moved.
    @Test func aStillWithoutAChangeRowHandsOutALookHandle() async throws {
        struct Placed: Decodable { let recordingHash: String; let companion: MediaReference }
        struct Mark: Decodable { let placed: Placed }
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/context-demo.json")
        let mark = try FixtureLoader.decode(Mark.self, at: "fixtures/\(replay.still.companionFrom)")
        var project = try ContextDemoProject.upgradeToV4(project(selecting: replay.shortClipId, from: replay.shortProject))
        project.media.source.recordingHash = mark.placed.recordingHash
        project.media.additionalSources = [mark.placed.companion]
        let drawn = Mutex<[String]>([])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: ScriptedConnector(replies: []),
                                           model: "fixture", finishedFrames: { _, clip, times in
            drawn.withLock { $0.append(clip) }
            return times.map { .init(renderedSeconds: $0.seconds, jpeg: "AA==") }
        })
        var run = AgentChatSession.Run(turn: AgentTurn(id: "t1", createdAt: Date(), request: .init(text: replay.still.message, writtenByCreator: true),
                                                       connector: "fixture", model: "fixture"))
        let call = AgentChatReply.Call(tool: try #require(replay.still.call[ai: "tool"].aiString), args: replay.still.call[ai: "args"])
        _ = try await session.perform(call, run: &run, expectedProposalInputs: session.project)
        let proposed = try #require(run.results.last)
        try #require(proposed[ai: "ok"].aiBool == true, "\(proposed)")
        try #require(session.project.media.footage.contains { $0.kind == .screenshot }, "\(proposed)")
        #expect(run.turn.changes.isEmpty, "\(run.turn.changes.map { $0.patch.map(\.path) })")
        let handle = try #require(proposed[ai: "result"][ai: "changes"].aiArray.first?[ai: "id"].aiString, "\(proposed)")
        let time = try RenderCallerInputs.timeline(project: session.project, clipID: replay.shortClipId).sourceTime(0.5)
        func look() async throws -> JSONValue {
            _ = try await session.perform(.init(tool: "read_frames", args: .object([
                "times": .array([.number(time)]), "picture": .string("finished"), "proposal": .string(handle)])),
                run: &run, expectedProposalInputs: session.project)
            return try #require(run.results.last)
        }
        let looked = try await look()
        #expect(looked[ai: "ok"].aiBool == true, "\(looked)")
        #expect(looked[ai: "result"][ai: "clipId"] == .string(replay.shortClipId))
        #expect(drawn.withLock { $0 } == [replay.shortClipId])
        var moved = session.project
        moved.media.footage = moved.media.footage.map { entry in
            var copy = entry
            copy.end = entry.start + (entry.end - entry.start) / 2
            return copy
        }
        session.updateProject(moved)
        let refused = try await look()
        #expect(refused[ai: "ok"].aiBool == false)
        #expect(refused[ai: "result"][ai: "refusal"]
                == .string("Change \(handle) changed after propose_timeline returned it. Look without proposal at the clip as it is now."))
        #expect(drawn.withLock { $0.count } == 1)
    }
}
