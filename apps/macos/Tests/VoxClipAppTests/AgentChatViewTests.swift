import Foundation
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia
import VoxClipTestSupport
@testable import VoxClip

@MainActor struct AgentChatViewTests {
    private func open(_ connector: ScriptedConnector? = nil, withThreeTakes: Bool = false) throws -> EditorModel {
        let app = AppModel(settingsStore: RegressionSettingsStore())
        if let connector { app.connectorOverride = { _ in connector } }
        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures")
        let project: Project
        if withThreeTakes {
            let vectors = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: fixtures.appendingPathComponent("agent-chat/suggestion-cases.json")))
            project = try ProjectJSON.decode(JSONEncoder().encode(vectors[ai: "projects"][ai: "three"]))
        } else {
            project = try ProjectJSON.decode(Data(contentsOf: fixtures.appendingPathComponent("projects/clip-from-long-take.voxclip")))
        }
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        editor.mediaResolved = true
        editor.refresh()
        if let connector { app.set("llm.connector", .string(connector.id.rawValue)) }
        return editor
    }

    private func call(_ name: String, _ args: [String: JSONValue]) -> JSONValue {
        .object(["tool": .string(name), "args": .object(args)])
    }

    private func proposal(_ title: String, word: Int) -> JSONValue {
        call("propose_timeline", [
            "newClip": .object(["kind": .string("story"), "title": .string(title)]),
            "parts": .array([word + 1, word].map { .object(["startWord": .number(Double($0)), "endWord": .number(Double($0))]) }),
            "reason": .string("Keep the result.")
        ])
    }

    private func reply(_ calls: [JSONValue], done: Bool = true) -> JSONValue {
        .object(["say": .string("Here is the cut."), "calls": .array(calls), "done": .bool(done)])
    }

    @Test(arguments: [false, true])
    func legacyMultiRecordingExportStaysCurrent(withAgentThread: Bool) throws {
        let editor = try open(withThreeTakes: true)
        defer { editor.close() }
        var fixture = editor.project
        if withAgentThread { fixture.agentThread = .init(id: "thread") }
        try #require(ProjectClock.build(fixture).regions.count > 1)
        editor.replace(fixture, name: "Fixture export project")
        let target = ExportTarget.fullEdit
        let legacy = "00769807358ed0b3edb672c365aabeca8d976b6b1b7ddd0133e8b0e4b5d71b39"
        try editor.app.exportLedger.record(.init(projectID: fixture.id, targetID: ExportLedger.targetID(target),
            exportedAt: Date(), planFingerprint: legacy, styleId: fixture.captions.styleId,
            aspect: fixture.export.aspect, outputPath: ""))

        #expect(editor.exportRowStatus(target: target) == .exported)
        if !withAgentThread {
            let current = try ExportFingerprint.value(editor.project, target: target)
            #expect(current == legacy)
        }

        fixture.export.quality = .high
        editor.replace(fixture, name: "Fixture quality change")
        #expect(editor.exportRowStatus(target: target) == .changed)
    }

    @Test func openingChatWithoutAnAgentLeavesTheProjectUnchanged() throws {
        let editor = try open(withThreeTakes: true)
        defer { editor.close() }
        let before = editor.project
        let chat = editor.agentChat
        #expect(chat.turns.isEmpty)
        #expect(chat.chips.count == 4)
        #expect(chat.disabledReason == "Choose an AI in Settings › AI to chat. Start from a recording, the panels and Export work without one.")
        #expect(editor.project == before)
        #expect(!editor.document.isDocumentEdited)
    }

    @Test func askClaudeOpensChatWithTheSelectionRatherThanTheLegacyPanel() throws {
        let editor = try open()
        defer { editor.close() }
        let clip = try #require(editor.project.edits.clips.first)
        editor.openAskClaude(clip: clip.id)
        #expect(editor.app.shell.panelJob(for: editor) == .chat && !editor.askClaude.inView)
        #expect(editor.agentChat.attachments == [.init(kind: .clip, clipId: clip.id)])
        #expect(editor.agentChat.focusRevision == 1)
        let first = try #require(editor.project.transcript?.words.first)
        editor.openAskClaude(.init(scope: .words(0...0), clipID: nil))
        editor.openAskClaude(.init(scope: .time(first.start...max(first.end, first.start + 0.1)), clipID: nil))
        #expect(editor.agentChat.attachments.contains { $0.kind == .words && $0.startWordId == first.id })
        #expect(editor.agentChat.focusRevision == 3)
    }

    @Test func aChipMakesARealTurnThatCanBeKeptAndUndone() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14), proposal("Follow-up", word: 9)])]))
        defer { editor.close() }
        let before = editor.project.edits.clips
        let chat = editor.agentChat
        await chat.send(try #require(chat.chips.first(where: \.enabled)).prompt)
        let turn = try #require(chat.turns.last)
        let failures = turn.steps.filter { !$0.ok }.map(\.digest)
        #expect(failures.isEmpty, "\(failures)")
        #expect(turn.changes.count == 2)
        #expect(turn.state == .pending)
        #expect(editor.project.edits.clips.count == before.count + 2)
        chat.keep(turn.id)
        #expect(chat.turns.last?.state == .kept)
        #expect(editor.project.edits.clips.count == before.count + 2)
        chat.undo(turn.id)
        #expect(chat.turns.last?.state == .undone)
        #expect(editor.project.edits.clips == before)
    }

    @Test func aPendingTurnNamesThePartTrimmedByHand() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14)])]))
        defer { editor.close() }
        await editor.agentChat.send("Make a clip")
        let clip = try #require(editor.project.edits.clips.first { $0.title == "Result" })
        let part = try #require(clip.parts?.first)
        let end = try #require(editor.words.firstIndex { $0.id == part.endWordId }) + 1
        #expect(editor.applyRecordingEdit(.trimPart(clipId: clip.id, partId: part.id, startWordId: part.startWordId, endWordId: editor.words[end].id)))
        let event = try #require(editor.agentChat.turns.last?.events.last)
        #expect(event.kind == .hand && event.undoName == "Trim part")
        #expect(event.target.hasPrefix("part 1"))
    }

    @Test func chatAnnouncesTurnAndDecisionTransitionsOnce() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14)])]))
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Make a clip")
        let turn = try #require(chat.turns.last)
        #expect(editor.announcements.filter { $0 == "Claude is working." }.count == 1)
        #expect(editor.announcements.filter { $0.hasPrefix("Claude proposed ") && $0.hasSuffix("pending. Keep, Undo.") }.count == 1)
        chat.keep(turn.id)
        #expect(editor.lastAnnouncement == "You kept 1 turn.")
        chat.undo(turn.id)
        if let plan = chat.undoConfirmation { chat.applyUndo(plan) }
        #expect(editor.lastAnnouncement?.hasPrefix("You undid ") == true)
    }

    @Test func proposalBarStepsThroughChangesAndKeepsTheTurn() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("First", word: 14), proposal("Second", word: 9)])]))
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Make two clips")
        let turn = try #require(chat.turns.last)
        let first = try #require(chat.clip(for: turn.changes[0]))
        let second = try #require(chat.clip(for: turn.changes[1]))
        #expect(chat.proposalBar?.countLabel == "Change 1 of 2")

        chat.stepProposal(1)
        #expect(chat.proposalBar?.countLabel == "Change 2 of 2")
        #expect(editor.activeClip?.id == second.id)
        #expect(editor.timelineItemSelection == [.part(try #require(second.parts?.first?.id))])
        #expect(chat.proposalFocus?.item == editor.timelineItemSelection.first)

        chat.stepProposal(-1)
        #expect(editor.activeClip?.id == first.id)
        #expect(chat.proposalBar?.countLabel == "Change 1 of 2")
        chat.keepProposal()
        #expect(chat.turns.last?.state == .kept)
        #expect(chat.proposalBar == nil)
    }

    @Test func proposalBarUndoDropsThePendingTurn() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14)])]))
        defer { editor.close() }
        let clips = editor.project.edits.clips
        await editor.agentChat.send("Make a clip")
        editor.agentChat.undoProposal()
        #expect(editor.project.edits.clips == clips)
        #expect(editor.agentChat.turns.last?.state == .undone)
        #expect(editor.agentChat.proposalBar == nil)
    }

    @Test(arguments: [true, false]) func previewPlaysBeforeTheOldestPendingTurnAndResetsOnResolution(_ keep: Bool) async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("First", word: 14)]), reply([proposal("Second", word: 9)])]))
        defer { editor.close() }
        let chat = editor.agentChat
        let baseline = try #require(editor.renderTimeline)
        await chat.send("Make a clip")
        await chat.send("Make a second clip too")
        #expect(chat.pendingCount == 2)
        let clip = try #require(chat.turns.last?.changes.first.flatMap(chat.clip(for:)))
        editor.activate(clip)
        await editor.waitForPendingPreviewForAudit()
        let proposed = try #require(editor.renderTimeline)
        #expect(editor.preview.installedTimeline == proposed)
        #expect(baseline != proposed)
        let project = editor.project

        editor.setAgentPreviewMode(.before)
        await editor.waitForPendingPreviewForAudit()
        #expect(editor.agentPreviewMode == .before)
        #expect(editor.preview.installedTimeline == baseline)
        #expect(editor.project == project)
        editor.setAgentPreviewMode(.proposed)
        await editor.waitForPendingPreviewForAudit()
        #expect(editor.preview.installedTimeline == proposed)
        #expect(editor.project == project)

        editor.setAgentPreviewMode(.before)
        await editor.waitForPendingPreviewForAudit()
        if keep { chat.keepProposal() } else { chat.undoProposal() }
        await editor.waitForPendingPreviewForAudit()
        #expect(editor.agentPreviewMode == .proposed)
        #expect(chat.pendingCount == (keep ? 0 : 1))
        #expect(editor.preview.installedTimeline == editor.renderTimeline)
    }

    @Test func changePlaybackStartsBeforeTheAffectedTime() async throws {
        let editor = try open()
        defer { editor.close() }
        let clip = try #require(editor.activeClip)
        let effect = ClipEffect(id: "late-title", clipId: clip.id, kind: .title, start: 8.6, end: 9, text: "Late title", position: .center)
        var proposed = editor.project
        proposed.clipEffects.append(effect)
        let change = try #require(try AgentTurns.change(from: editor.project, to: proposed, id: effect.id,
                                                        label: "Late title", undoName: "Add title"))
        editor.replace(proposed, name: "Chat proposal", fromAgentChat: true)
        await editor.waitForPendingPreviewForAudit()
        let timeline = try #require(editor.renderTimeline)
        let expected = timeline.mapTime(effect.start) - 1.25
        try #require(expected > 0.5)

        editor.agentChat.play(change, in: WorkspaceShell(app: editor.app))
        let deadline = ContinuousClock.now + .seconds(1)
        while !editor.isPlaying && ContinuousClock.now < deadline { await Task.yield() }
        #expect(editor.isPlaying)
        #expect(abs(editor.preview.editedTime - expected) < 0.1)
    }

    @Test func undoingOneChangeLeavesTheOtherApplied() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14), proposal("Follow-up", word: 9)])]))
        defer { editor.close() }
        let before = editor.project.edits.clips.count
        let chat = editor.agentChat
        await chat.send("Make two clips")
        let turn = try #require(chat.turns.last)
        let change = try #require(turn.changes.last)
        chat.undo(turn.id, change: change.id)
        #expect(chat.turns.last?.changes.map(\.state) == [.applied, .undone])
        #expect(editor.project.edits.clips.count == before + 1)
        #expect(chat.redoReason(turn.id, change: change.id) == nil)
        chat.redo(turn.id, change: change.id)
        #expect(editor.project.edits.clips.count == before + 2)
    }

    @Test(arguments: [false, true]) func redoShowsWhyTheChangeCannotBeReapplied(_ pruned: Bool) async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14)])]))
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Make a clip")
        let turn = try #require(chat.turns.last)
        let change = try #require(turn.changes.first)
        var clip = try #require(chat.clip(for: change))
        chat.undo(turn.id, change: change.id)
        var project = editor.project
        if pruned {
            let turnIndex = try #require(project.agentThread?.turns.firstIndex { $0.id == turn.id })
            project.agentThread?.turns[turnIndex].changes[0].patch = []
        } else {
            clip.title = "Hand edit"
            project.edits.clips.append(clip)
        }
        editor.replace(project, name: pruned ? "Prune checkpoint" : "Restore clip", fromAgentChat: pruned)

        let expected = pruned ? AgentTurns.prunedReason : "You changed this since undoing it. Redo would replace your change."
        #expect(chat.redoReason(turn.id, change: change.id) == expected)
    }

    @Test func stopLeavesAnAppliedProposalPending() async throws {
        let (entered, observe) = AsyncStream<Void>.makeStream()
        let (release, allow) = AsyncStream<Void>.makeStream()
        let first = reply([proposal("Result", word: 14)], done: false)
        let connector = ScriptedConnector(script: [
            { _, model in RawCompletion(object: first, model: model, stop: .complete) },
            { _, model in
                observe.yield(); observe.finish()
                for await _ in release { break }
                return RawCompletion(object: .object(["say": .string("Done."), "done": .bool(true)]), model: model, stop: .complete)
            }
        ])
        let editor = try open(connector)
        defer { editor.close(); allow.finish() }
        let chat = editor.agentChat
        let run = Task { defer { observe.finish() }; await chat.send("Make a clip") }
        for await _ in entered { break }
        #expect(chat.isRunning)
        chat.stop()
        allow.yield(); allow.finish()
        await run.value
        #expect(!chat.isRunning)
        #expect(chat.turns.last?.changes.count == 1)
        #expect(chat.turns.last?.isPending == true)
    }

    @Test func freshProposeThreadQuotesPaidOffersAgainstTheDefaultCap() async throws {
        let connector = ScriptedConnector(replies: [reply([call("offer", ["kind": .string("generateMusic"), "target": .string("clip-2f1c"), "brief": .string("Quiet piano")])])])
        let editor = try open(connector)
        defer { editor.close() }
        #expect(editor.agentChat.mode == .propose)
        #expect(editor.app.settings.values[ClipsMode.capKey] == nil)
        #expect(editor.agentChat.spendCap == 2)
        #expect(editor.agentChat.capLeft == 2)
        let candidate = MusicCandidate(id: "quote", source: .generated, title: "Quiet piano", license: .generated,
            fileExtension: "wav", prompt: "Quiet piano", durationSeconds: 30,
            estimate: .init(provider: "elevenlabs", operation: "musicCompose", units: 30, unit: "second", usd: 0.01, basis: "fixture"))
        editor.musicPanel.services = .init(suggest: { _, _ in .init(candidates: []) }, fetch: { _ in
            Issue.record("An offer must not fetch or generate audio on its own."); return Data()
        }, folder: { nil }, price: { _, _ in .init(candidates: [candidate]) })
        await editor.agentChat.send("Offer music")
        let offer = try #require(editor.agentChat.turns.last?.offers.first)
        #expect(editor.announcements.filter { $0.hasPrefix("Claude offered ") && $0.contains(offer.quoteUSD) && $0.contains("left") }.count == 1)
        #expect(editor.musicPanel.generationChoice(model: editor) == nil)
        #expect(editor.project.music.isEmpty)
        editor.agentChat.openOffer(offer)
        await editor.musicPanel.settled()
        #expect(editor.app.shell.panelJob(for: editor) == .music)
        #expect(editor.musicPanel.prompt == "Quiet piano")
        #expect(editor.musicPanel.generationChoice(model: editor) == candidate)
        #expect(editor.project.music.isEmpty)
    }

    @Test func postableRunUsesTheCeilingShownInChat() async throws {
        let clipID = "clip-2f1c"
        let connector = ScriptedConnector(replies: [reply([call("offer", ["kind": .string("makeItPostable"), "target": .string(clipID)])])])
        let editor = try open(connector)
        defer { editor.close() }
        let remaining = Decimal(1) / 100
        let budget = MakeItBudget(cap: 2, fixed: true)
        budget.charge(2 - remaining)
        editor.claudeMode.budget = budget
        var services = MakeItServices.live
        services.plan = { _, _, _, _ in throw CancellationError() }
        let independent = try #require(editor.makeItCap(clipID: clipID))
        #expect(independent > remaining)
        await editor.agentChat.send("Offer to make this postable")
        let offer = try #require(editor.agentChat.turns.last?.offers.first)
        #expect(Decimal(string: offer.quoteUSD) == remaining)
        editor.agentChat.openOffer(offer)
        editor.makeIt.services = services
        let run = try #require(editor.makeIt.active)
        #expect(run.cap == remaining)
        await run.task?.value
    }

    @Test func postablePurchaseRecordsTheAssetAndActualSpendInChat() async throws {
        let clipID = "clip-2f1c"
        let connector = ScriptedConnector(replies: [reply([call("offer", ["kind": .string("makeItPostable"), "target": .string(clipID)])])])
        let editor = try open(connector)
        defer { editor.close() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let pcm = try PCMFile(url: url, rate: 48_000, channels: 2, float: false)
        try pcm.append(Data(count: 48_000 * 4))
        try pcm.finish()
        let bytes = try Data(contentsOf: url)
        let candidate = MusicCandidate(id: "postable-music", source: .generated, title: "Calm piano", license: .generated,
            fileExtension: "wav", prompt: "Instrumental piano", durationSeconds: 1,
            estimate: .init(provider: "elevenlabs", operation: "musicCompose", units: 1, unit: "second", usd: 0.04, basis: "fixture"))
        editor.musicPanel.services = MusicPanelServices(suggest: { _, _ in .init(candidates: [candidate]) },
            fetch: { _ in bytes }, folder: { nil })
        editor.makeIt.services = MakeItServices(plan: { request, _, _, _ in
            guard case .clip(let range) = request.mode else { throw CancellationError() }
            let plan = ClipAutopilotPlan(startWord: range.lowerBound, endWord: range.upperBound, title: "Ready",
                hook: "Ready", captions: .init(styleId: "vox-bold", font: .init(family: "Roboto", weight: 900), textCase: .upper, wordsPerCaption: 3),
                music: [.init(title: "Calm piano", mood: "calm", prompt: "Instrumental piano", reason: "Quiet", underVoiceDb: 18)],
                musicPick: 0, postText: "Ready", score: 8, verdict: .post)
            return .init(plans: [plan])
        }, voice: { _, _ in .init(result: .unavailable("Not requested")) }, voiceAvailable: { _ in false })
        await editor.agentChat.send("Offer to make this postable")
        let offer = try #require(editor.agentChat.turns.last?.offers.first)
        editor.agentChat.openOffer(offer)
        let run = try #require(editor.makeIt.active)
        await run.task?.value
        let asset = try #require(editor.project.music.first)
        let turn = try #require(editor.agentChat.turns.last)
        let bought = try #require(turn.offers.first)
        #expect(bought.state == .bought)
        #expect(bought.assetId == asset.id)
        #expect(editor.agentChat.offerReason(bought) != nil)
        #expect(editor.agentChat.capLeft == Decimal(string: "1.96"))
        #expect(turn.events.filter { $0.kind == .bought }.count == 1)
    }

    @Test(arguments: ["revoice", "lipSync"])
    func voiceOfferOpensASeededSelectionRewrite(kind: String) async throws {
        let wordIDs = ["w12", "w13"]
        let connector = ScriptedConnector(replies: [reply([call("offer", ["kind": .string(kind),
            "target": .string("clip-2f1c"), "words": .array(wordIDs.map(JSONValue.string)),
            "brief": .string("Sharper results")])])])
        let editor = try open(connector)
        defer { editor.close() }
        await editor.agentChat.send("Offer a different take")
        let offer = try #require(editor.agentChat.turns.last?.offers.first)
        editor.agentChat.openOffer(offer)
        let rewrite = try #require(editor.openRewrite)
        #expect(rewrite.source.map(\.id) == wordIDs)
        #expect(rewrite.changes.flatMap(\.hunk.newTokens) == ["Sharper", "results"])
        #expect(editor.app.shell.panelJob(for: editor) == .rewrite)
        #expect(await connector.requests.count == 1)
    }

    @Test func rewriteSummaryLinkRevealsWithoutStartingAnotherRewrite() throws {
        let editor = try open(ScriptedConnector(replies: []))
        defer { editor.close() }
        let lower = try #require(editor.index("w12"))
        let session = RewriteSession(editor: editor, scope: .selection(lower...lower), envelope: nil, connector: nil)
        editor.openRewrite = session
        try session.receivePassage("Sharper")
        session.showReplyInTranscript()
        session.showProposal()
        let proposal = try #require(editor.proposal?.id)
        let shell = editor.app.shell
        shell.choosePanelJob(.chat, for: editor)
        editor.agentChat.follow(.init(panel: "rewrite", label: "Open Rewrite", target: "clip-2f1c"), in: shell)
        #expect(editor.rewriteOpenTask == nil)
        #expect(editor.openRewrite === session)
        #expect(editor.proposal?.id == proposal)
        #expect(shell.panelJob(for: editor) == .rewrite)
    }

    @Test func keyApprovalIsInlineAndScopedToThisThread() async throws {
        let connector = ScriptedConnector(id: .anthropic, replies: [reply([]), reply([])])
        let editor = try open(connector)
        defer { editor.close() }
        editor.app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        let chat = editor.agentChat
        await chat.send("First attempt")
        guard case .approvalRequired(let approval) = chat.status else { Issue.record("Expected inline API-key approval"); return }
        #expect(approval.estimatedUSD == (Decimal(2) / 100)...(Decimal(6) / 100))
        #expect(await connector.requests.isEmpty)
        await chat.respond(approval, allow: false)
        #expect(await connector.requests.isEmpty)
        await chat.send("First approved request")
        guard case .approvalRequired(let nextApproval) = chat.status else { Issue.record("Declining must not approve the key"); return }
        await chat.respond(nextApproval, allow: true)
        await chat.send("Second approved request")
        #expect(await connector.requests.count == 2)
        #expect(chat.turns.map(\.request.text) == ["First approved request", "Second approved request"])
    }

    @Test func reselectingTheCurrentAgentKeepsKeyApproval() async throws {
        let connector = ScriptedConnector(id: .anthropic, replies: [reply([]), reply([])])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("First request")
        guard case .approvalRequired(let approval) = chat.status else { Issue.record("Expected inline API-key approval"); return }
        await chat.respond(approval, allow: true)
        let provider = try #require(chat.provider)

        chat.selectProvider(provider)
        await chat.send("Second request")

        #expect(await connector.requests.count == 2)
        #expect(chat.turns.map(\.request.text) == ["First request", "Second request"])
    }

    @Test func approvedSendLocksAgentSelectionDuringPreflight() async throws {
        let (preflights, entered) = AsyncStream<Void>.makeStream()
        let (releases, release) = AsyncStream<Void>.makeStream()
        defer { entered.finish(); release.finish() }
        release.yield()
        let result = reply([])
        let connector = ScriptedConnector(id: .anthropic, script: [
            { _, model in RawCompletion(object: result, model: model, stop: .complete) }
        ], availability: {
            entered.yield()
            var wait = releases.makeAsyncIterator()
            _ = await wait.next()
            return .ready
        })
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let replacement = try #require(chat.providers.first { $0.id == ConnectorID.codex.rawValue })
        var preflight = preflights.makeAsyncIterator()
        await chat.send("First request")
        _ = await preflight.next()
        guard case .approvalRequired(let approval) = chat.status else { Issue.record("Expected inline API-key approval"); return }

        let resumed = Task { await chat.respond(approval, allow: true) }
        _ = await preflight.next()
        #expect(chat.isRunning)
        chat.selectProvider(replacement)
        #expect(chat.provider?.id == ConnectorID.anthropic.rawValue)

        release.yield()
        await resumed.value
        #expect(!chat.isRunning)
        #expect(chat.turns.last?.request.text == "First request")
    }

    @Test func transcribingDisablesTheComposerAtTheDisplayedProgress() async throws {
        let connector = ScriptedConnector(replies: [reply([])])
        let editor = try open(connector)
        defer { editor.close() }
        editor.progress = "Transcribing"
        editor.progressStage = .transcribing
        editor.progressFraction = 0.62
        let recording = editor.recordingLabel(editor.project.media.source.contentKey)
        #expect(editor.agentChat.disabledReason == "The chat starts when \(recording) is transcribed · 62%.")
        await editor.agentChat.send("Wait for the words")
        #expect(await connector.requests.isEmpty)
    }

    @Test func composerQueuesReturnAndSteersCommandReturn() async throws {
        let (entered, observe) = AsyncStream<Void>.makeStream()
        let (release, allow) = AsyncStream<Void>.makeStream()
        let active = reply([], done: false), ready = reply([])
        let connector = ScriptedConnector(script: [
            { _, model in
                observe.yield(); observe.finish()
                for await _ in release { break }
                return .init(object: active, model: model, stop: .complete)
            },
            { _, model in .init(object: ready, model: model, stop: .complete) },
            { _, model in .init(object: ready, model: model, stop: .complete) }
        ])
        let editor = try open(connector)
        defer { editor.close(); allow.finish() }
        let chat = editor.agentChat
        chat.draft = "Start"
        let run = Task { defer { observe.finish() }; await chat.submitDraft() }
        for await _ in entered { break }
        #expect(chat.placeholder == "Queue a follow-up…")
        chat.draft = "Queued separately"
        await chat.submitDraft()
        chat.draft = "Change direction"
        await chat.submitDraft(steer: true)
        allow.yield(); allow.finish()
        await run.value
        let requests = await connector.requests
        #expect(requests.count == 3)
        #expect(requests.dropFirst().first?.instruction.contains("Change direction") == true)
        #expect(chat.turns.map(\.request.text) == ["Start", "Queued separately"])
        #expect(chat.draft.isEmpty)
    }
}
