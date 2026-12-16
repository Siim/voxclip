import AppKit
import Foundation
import Synchronization
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia
import VoxClipTestSupport
@testable import VoxClip

/// Regression tests for #138: running-turn block on Editor Undo/Redo, open offers (Music, Rewrite purchase closure,
/// Illustration), and open Undo Both confirmations, plus receipt preservation across undo/redo.
@MainActor final class RunningTurnBlockTests {
    private let dataRoot: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-138-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    deinit { try? FileManager.default.removeItem(at: dataRoot) }

    private static let doneReply: JSONValue = .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)])

    private func held(_ reply: JSONValue, entered: AsyncStream<Void>.Continuation,
                      released: AsyncStream<Void>) -> ScriptedConnector.Reply {
        { _, model in
            entered.yield(())
            for await _ in released { break }
            return RawCompletion(object: reply, model: model, stop: .complete)
        }
    }

    private func reply(_ calls: [JSONValue], say: String = "Ready.") -> JSONValue {
        .object(["say": .string(say), "calls": .array(calls), "done": .bool(true)])
    }

    private func call(_ tool: String, _ args: [String: JSONValue]) -> JSONValue {
        .object(["tool": .string(tool), "args": .object(args)])
    }

    private func open(_ connector: ScriptedConnector, demo: Bool = true,
                      adjusting adjust: (inout Project) throws -> Void = { _ in }) throws -> (EditorModel, VoxClipDocument) {
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": dataRoot.path]))
        app.providerKeyStoreOverride = ChatTestKeys()
        app.connectorOverride = { _ in connector }
        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures")
        var project = try ProjectJSON.decode(Data(contentsOf: fixtures.appendingPathComponent("projects/clip-from-long-take.voxclip")))
        try adjust(&project)
        let document = VoxClipDocument(project: project, demo: demo)
        let editor = EditorModel(document: document, app: app, preview: DemoPreviewEngine())
        editor.undoManager = document.undoManager
        editor.mediaResolved = true
        editor.refresh()
        app.set("llm.connector", .string(connector.id.rawValue))
        return (editor, document)
    }

    /// #138 (Gap 2 + Receipts): Editor Undo and Redo wait while a turn can publish, report the running-turn reason, refuse
    /// direct undo/redo calls during the run, work again once the turn ends, and never discard receipts for charges already made.
    @Test func editorUndoAndRedoWaitForTheRunningTurnAndNeverDiscardReceipts() async throws {
        let (entered1, start1) = AsyncStream<Void>.makeStream()
        let (released1, release1) = AsyncStream<Void>.makeStream()
        let (entered2, start2) = AsyncStream<Void>.makeStream()
        let (released2, release2) = AsyncStream<Void>.makeStream()
        let addClip = reply([call("propose_timeline", [
            "newClip": .object(["kind": .string("stretch"), "title": .string("Copper")]),
            "parts": .array([.object(["startWord": .number(1), "endWord": .number(3)])]),
            "reason": .string("Copper"),
        ])], say: "Proposed a clip.")
        let connector = ScriptedConnector(script: [
            { _, model in RawCompletion(object: addClip, model: model, stop: .complete) },
            held(Self.doneReply, entered: start1, released: released1),
            held(Self.doneReply, entered: start2, released: released2),
        ])
        let (editor, document) = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let undo = try #require(document.undoManager)
        undo.groupsByEvent = false

        // Proposal arrives and creator keeps it (creating an undoable chat decision).
        await chat.send("Add a title.")
        let pendingTurn = try #require(chat.turns.last)
        #expect(pendingTurn.isPending)
        let turnID = pendingTurn.id
        undo.beginUndoGrouping()
        chat.keep(turnID)
        undo.endUndoGrouping()
        #expect(chat.turns.last?.isPending == false)

        // Record a paid charge receipt on the project (must NEVER be discarded by Undo/Redo).
        let receipt = AgentTurn.Event(kind: .bought, undoName: "$0.15", target: "Test charge", at: Date())
        let charged = AgentTurns.recordCharge(receipt, sourceTurnId: turnID, in: editor.project, mode: chat.mode)
        undo.beginUndoGrouping()
        editor.replace(charged, name: "Record chat purchase", fromAgentChat: true)
        undo.endUndoGrouping()
        #expect(AgentTurns.spentUSD(in: editor.project) == Decimal(string: "0.15"))

        // Also make a hand edit so Undo has a clear step on top of the stack.
        var edited = editor.project
        edited.edits.cutWordIds.append("w13")
        undo.beginUndoGrouping()
        editor.replace(edited, name: "Cut word")
        undo.endUndoGrouping()
        #expect(editor.project.edits.cutWordIds.contains("w13"))

        // Start a turn and hold it running.
        let run1 = Task { await chat.send("Read the clip.") }
        for await _ in entered1 { break }

        #expect(chat.turnCanPublish)
        #expect(editor.undoReason == "Stop the running turn to undo.")
        #expect(editor.redoReason == "Stop the running turn to redo.")
        #expect(!editor.canUndoEdit)

        // Direct undoEdit and undoManager.undo() must both be refused without popping the stack or touching Keep/receipts.
        editor.undoEdit()
        undo.undo()
        #expect(editor.project.edits.cutWordIds.contains("w13"))
        #expect(chat.turns.first { $0.id == turnID }?.isPending == false)
        #expect(AgentTurns.spentUSD(in: editor.project) == Decimal(string: "0.15"))
        #expect(undo.canUndo)

        // End turn 1 -> Undo now works, restores the edit, and preserves the paid receipt even when undoing past the charge.
        release1.yield(())
        release1.finish()
        await run1.value

        #expect(!chat.turnCanPublish)
        #expect(editor.undoReason == nil)
        #expect(editor.canUndoEdit)
        editor.undoEdit()
        #expect(!editor.project.edits.cutWordIds.contains("w13"))
        #expect(AgentTurns.spentUSD(in: editor.project) == Decimal(string: "0.15"))

        // Undo past the paid charge step itself -> receipt MUST still survive.
        editor.undoEdit()
        #expect(AgentTurns.spentUSD(in: editor.project) == Decimal(string: "0.15"))

        // Start turn 2 while Redo is available -> Redo must be blocked with the running-turn reason.
        #expect(undo.canRedo)
        let run2 = Task { await chat.send("Read again.") }
        for await _ in entered2 { break }

        #expect(chat.turnCanPublish)
        #expect(editor.redoReason == "Stop the running turn to redo.")
        #expect(!editor.canRedoEdit)
        editor.redoEdit()
        undo.redo()
        #expect(!editor.project.edits.cutWordIds.contains("w13"))
        #expect(undo.canRedo)

        // End turn 2 -> Redo works again and receipt is still intact.
        release2.yield(())
        release2.finish()
        await run2.value

        #expect(editor.redoReason == nil)
        #expect(editor.canRedoEdit)
        editor.redoEdit()
        editor.redoEdit()
        #expect(editor.project.edits.cutWordIds.contains("w13"))
        #expect(AgentTurns.spentUSD(in: editor.project) == Decimal(string: "0.15"))
    }

    /// #138 (Gap 3 - Rewrite): an already-opened Rewrite offer (including its purchase closure) cannot approve or reserve
    /// spend while a turn runs, shows the running-turn reason, preserves existing receipts, and works again after the turn ends.
    @Test func openRewriteOfferCannotReserveSpendWhileATurnRunsAndPreservesReceipts() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let wordIDs = ["w12", "w13"]
        let offerReply = reply([call("offer", ["kind": .string("revoice"),
            "target": .string("clip-2f1c"), "words": .array(wordIDs.map(JSONValue.string)),
            "brief": .string("Sharper results")])])
        let connector = ScriptedConnector(script: [
            { _, model in RawCompletion(object: offerReply, model: model, stop: .complete) },
            held(Self.doneReply, entered: started, released: released),
        ])
        let (editor, _) = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let budget = MakeItBudget(cap: 0.50)
        editor.claudeMode.budget = budget

        await chat.send("Offer a different take")
        let offer = try #require(chat.turns.last?.offers.first)
        chat.openOffer(offer)
        let rewrite = try #require(editor.openRewrite)
        let reserve = try #require(rewrite.reserveChatPurchase)
        let bill = try #require(rewrite.onChatPurchase)

        // Make one earlier partial charge before the next turn starts so we verify receipts survive.
        let prior = try reserve(0.05)
        bill(nil, 0.05, prior.capture(0.05))
        prior.release()
        let remainingBeforeRun = budget.remaining
        #expect(AgentTurns.spentUSD(in: editor.project) == Decimal(string: "0.05"))

        // Start a chat turn while the Rewrite offer is already open.
        let running = Task { await chat.send("Read the clip.") }
        for await _ in entered { break }

        #expect(chat.turnCanPublish)
        #expect(chat.openOfferReason == "Stop the running turn to approve this offer.")
        #expect(rewrite.chatOfferDisabledReason == "Stop the running turn to approve this offer.")
        #expect(chat.reservePurchase(offer.id, amount: 0.05) == nil)
        do {
            _ = try reserve(0.05)
            Issue.record("Expected Rewrite purchase closure to throw while a turn runs")
        } catch let failure as ClipTakePlan.Failure {
            #expect(ClipTakePlan.copy(failure) == "Stop the running turn to approve this offer.")
        }
        #expect(budget.remaining == remainingBeforeRun)
        #expect(AgentTurns.spentUSD(in: editor.project) == Decimal(string: "0.05"))

        // End the turn -> the open Rewrite offer can reserve spend again and prior receipt stays.
        release.yield(())
        release.finish()
        await running.value

        #expect(chat.openOfferReason == nil)
        #expect(rewrite.chatOfferDisabledReason == nil)
        let after = try reserve(0.05)
        after.release()
        #expect(AgentTurns.spentUSD(in: editor.project) == Decimal(string: "0.05"))
    }

    /// #138 (Gap 3 - Music): an already-opened Music offer disables with the running-turn reason and refuses to reserve spend
    /// or generate while a turn runs, then works once the turn ends.
    @Test func openMusicOfferDisablesAndRefusesSpendWhileATurnRuns() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let offerReply = reply([call("offer", ["kind": .string("generateMusic"),
            "target": .string("clip-2f1c"), "brief": .string("Calm piano")])])
        let connector = ScriptedConnector(script: [
            { _, model in RawCompletion(object: offerReply, model: model, stop: .complete) },
            held(Self.doneReply, entered: started, released: released),
        ])
        let (editor, _) = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let budget = MakeItBudget(cap: 0.50)
        editor.claudeMode.budget = budget

        let wavURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }
        let pcm = try PCMFile(url: wavURL, rate: 48_000, channels: 2, float: false)
        try pcm.append(Data(count: 48_000 * 4))
        try pcm.finish()
        let bytes = try Data(contentsOf: wavURL)
        let fetched = Mutex(0)
        let candidate = MusicCandidate(id: "offer-music", source: .generated, title: "Calm piano", license: .generated,
            fileExtension: "wav", prompt: "Calm piano", durationSeconds: 1,
            estimate: .init(provider: "elevenlabs", operation: "musicCompose", units: 1, unit: "second", usd: Decimal(string: "0.01")!, basis: "fixture"))
        editor.musicPanel.services = MusicPanelServices(suggest: { _, _ in .init(candidates: []) },
            fetch: { _ in throw CancellationError() }, folder: { nil },
            generate: { _, accepted in fetched.withLock { $0 += 1 }; await accepted(); return bytes },
            price: { _, _ in .init(candidates: [candidate]) })

        await chat.send("Offer music.")
        let offer = try #require(chat.turns.last?.offers.first)
        chat.openOffer(offer)
        await editor.musicPanel.settled()
        #expect(chat.matchingMusicOffer?.id == offer.id)
        #expect(chat.musicQuoteReason(candidate) == nil)

        // Start a chat turn while the Music offer is already open.
        let running = Task { await chat.send("Read the clip.") }
        for await _ in entered { break }

        #expect(chat.musicQuoteReason(candidate) == "Stop the running turn to approve this offer.")
        editor.musicPanel.use(candidate, model: editor)
        await editor.musicPanel.settled()
        #expect(fetched.withLock { $0 } == 0)
        #expect(budget.remaining == Decimal(string: "0.50"))
        #expect(editor.musicPanel.generationNote == "Stop the running turn to approve this offer.")

        // End the turn -> Music offer works and records its receipt.
        release.yield(())
        release.finish()
        await running.value

        #expect(chat.musicQuoteReason(candidate) == nil)
        editor.musicPanel.use(candidate, model: editor)
        await editor.musicPanel.settled()
        #expect(fetched.withLock { $0 } == 1)
        #expect(AgentTurns.spentUSD(in: editor.project) == Decimal(string: "0.01"))
    }

    /// #138 (Gap 3 - Illustration): an already-opened Illustration offer disables while a turn runs and re-enables once it ends.
    @Test func openIllustrationOfferDisablesWhileATurnRuns() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let offerReply = reply([call("offer", ["kind": .string("illustration"),
            "target": .string("clip-2f1c"), "words": .array(["w10", "w11", "w12", "w13", "w14", "w15"].map(JSONValue.string)),
            "brief": .string("Warm diagram")])])
        let connector = ScriptedConnector(script: [
            { _, model in RawCompletion(object: offerReply, model: model, stop: .complete) },
            held(Self.doneReply, entered: started, released: released),
        ])
        let (editor, _) = try open(connector) { $0.edits.activeClipId = "clip-2f1c" }
        defer { editor.close() }
        let chat = editor.agentChat

        await chat.send("Offer an illustration.")
        let offer = try #require(chat.turns.last?.offers.first)
        chat.openOffer(offer)
        let cutaway = IllustrativeCutawaySession(model: editor)
        cutaway.reviewSelection(expected: editor.contextDemoSession?.illustrationReviewRequest)
        #expect(cutaway.canOpenSheet)
        #expect(cutaway.offerBlockReason == nil)

        let running = Task { await chat.send("Read the clip.") }
        for await _ in entered { break }

        #expect(cutaway.offerBlockReason == "Stop the running turn to approve this offer.")
        #expect(!cutaway.canOpenSheet)
        cutaway.openSheet(supported: true)
        #expect(cutaway.sheetRequest == nil)

        release.yield(())
        release.finish()
        await running.value

        #expect(cutaway.offerBlockReason == nil)
        chat.openOffer(offer)
        cutaway.reviewSelection(expected: editor.contextDemoSession?.illustrationReviewRequest)
        #expect(cutaway.canOpenSheet)
        cutaway.openSheet(supported: true)
        #expect(cutaway.sheetRequest != nil)
    }

    /// #138 (Gap 4 - Undo Both): an open Undo Both confirmation disables during a running turn with the running-turn reason,
    /// keeps the confirmation open instead of clearing it, and commits cleanly once the turn ends.
    @Test func openUndoBothConfirmationDisablesAndStaysOpenWhileATurnRuns() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let speedReply = reply([call("propose_timeline", [
            "clipId": .string("clip-2f1c"),
            "reason": .string("Speed up clip"),
            "speed": .object(["rate": .number(1.15)]),
        ])], say: "Sped up the clip.")
        let connector = ScriptedConnector(script: [
            { _, model in RawCompletion(object: speedReply, model: model, stop: .complete) },
            held(Self.doneReply, entered: started, released: released),
        ])
        let (editor, _) = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat

        // Turn 1 changes clip speed.
        await chat.send("Speed up the clip.")
        let turn = try #require(chat.turns.last)
        let change = try #require(turn.changes.first)
        #expect(editor.project.clipControls.first { $0.clipId == "clip-2f1c" }?.speed == 1.15)

        // Conflicting hand edit on the same clip's speed so Undo requires Undo Both confirmation.
        var hand = editor.project
        let controlIndex = try #require(hand.clipControls.firstIndex { $0.clipId == "clip-2f1c" })
        hand.clipControls[controlIndex].speed = 1.5
        editor.replace(hand, name: "Hand speed")
        #expect(editor.project.clipControls[controlIndex].speed == 1.5)

        // Open Undo Both confirmation BEFORE the next turn starts.
        chat.undo(turn.id, change: change.id)
        let plan = try #require(chat.undoConfirmation)
        #expect(plan.requiresConfirmation)
        #expect(chat.undoConfirmReason(plan) == nil)

        // Start a chat turn while Undo Both confirmation is open.
        let running = Task { () -> Bool in
            defer { started.yield(()) }
            return await chat.send("Read the clip.")
        }
        for await _ in entered { break }

        #expect(chat.turnCanPublish)
        #expect(chat.undoConfirmReason(plan) == "Stop the running turn to undo a change.")

        // Pressing Undo Both during the run must NOT clear the confirmation or modify the project.
        chat.applyUndo(plan)
        #expect(chat.undoConfirmation == plan)
        #expect(editor.project.clipControls.first { $0.clipId == "clip-2f1c" }?.speed == 1.5)

        // End the turn -> Undo Both re-enables and commits cleanly.
        release.yield(())
        release.finish()
        #expect(await running.value)

        #expect(chat.undoConfirmReason(plan) == nil)
        chat.applyUndo(plan)
        #expect(chat.undoConfirmation == nil)
        #expect(editor.project.clipControls.first { $0.clipId == "clip-2f1c" }?.speed == nil)
    }
}
