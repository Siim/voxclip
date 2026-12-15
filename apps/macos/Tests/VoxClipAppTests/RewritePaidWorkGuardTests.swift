#if DEBUG
import AppKit
import Foundation
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import VoxClipCore
@testable import VoxClipMedia
@testable import VoxClip
import VoxClipTestSupport

/// Closing Rewrite with paid work (design.md R2 "Closing Rewrite"): Close Rewrite, Esc in the panel and the transcript, a
/// Rewrite of another scope, Close Project, Quit and a switch of the video's voice never drop unused paid takes or a
/// whole clip's paid voice unasked. Each asks inline in the Rewrite job, Keep Working the default; Discard goes on. The take
/// and whole-clip fixtures are DEBUG stand-ins: nothing is sent, paid or read from the keychain, and no window is shown.
@Suite("Rewrite paid-work guard", .serialized, .offlineFixtures)
@MainActor struct RewritePaidWorkGuardTests {
    enum Paid { case takes, wholeClip }
    @MainActor private struct Fixture {
        let root: URL
        let app: AppModel
        let shell: WorkspaceShell
        let editor: EditorModel
        let session: RewriteSession
        func close() { editor.close(); try? FileManager.default.removeItem(at: root) }
    }

    private static func fiveQuestions() throws -> Project {
        try DemoEditing.loadFixture(SharedResources.locate().root.appendingPathComponent("fixtures/projects/five-questions.voxclip"))
    }

    /// The five-questions project open in the app's shell, Rewrite of words 12…25 (or `range` on `clip`'s tab) with a reply
    /// in, and `paid` work in it: the take fixture's paid takes, or a whole clip's paid voice and lip sync in Review (≈ $1.61).
    private func fixture(_ paid: Paid = .wholeClip, clip: String? = nil, range: ClosedRange<Int> = 12...25) async throws -> Fixture {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-paid-guard-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        app.settings.values["voiceLab.enabled"] = .bool(true)
        app.settings.values["voiceLab.betaNoticeAccepted"] = .bool(true)
        app.settings.values["voiceLab.providerConsent.elevenlabs"] = .bool(true)
        let shell = app.shell
        await shell.attachForTesting(VoxClipDocument(project: try Self.fiveQuestions(), demo: true), selection: clip.map(SidebarItem.clip) ?? .fullTake)
        let editor = try #require(shell.editor)
        editor.mediaResolved = true
        editor.refresh()
        try #require(editor.project.edits.activeClipId == clip)
        let connector = RewriteConnector(connector: RewriteFixtureConnector(), model: "fixture-local", name: "Fixture", group: "local", plan: "")
        let session = RewriteSession(editor: editor, scope: .selection(range),
            envelope: AudioEnvelope(sampleRate: 48_000, levels: Array(repeating: 0.01, count: 10_000)), connector: connector)
        editor.rewrite = session
        try session.receivePassage("A clearer way to explain what happened in this passage.")
        session.finishRun(seconds: 1)
        switch paid {
        case .takes:
            try DebugRewriteGeneration.install("ready", in: session)
            try #require(session.hasPaidTakes && session.paidTakeCount > 0)
        case .wholeClip:
            let whole = WholeClipRevoiceSession()
            whole.backend = WholeClipRevoiceSessionTests.backend(WholeClipRevoiceSessionTests.Stubs())
            whole.start(); await whole.waitForRun()
            try #require(whole.phase == .review && whole.spent > 0)
            session.wholeClip = whole
            try #require(!session.hasPaidTakes, "a paid whole clip alone is no patch take")
        }
        session.showProposal()
        try #require(session.hasUnusedPaidWork && session.task.confirm == nil)
        return Fixture(root: root, app: app, shell: shell, editor: editor, session: session)
    }

    private func asks(_ fixture: Fixture, _ prefix: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let confirm = fixture.session.task.confirm
        #expect(confirm?.confirm.id == "discardPaidWork" && confirm?.question.hasPrefix(prefix) == true && confirm?.cancel.title == "Keep Working",
                "\(String(describing: confirm?.question))", sourceLocation: sourceLocation)
        #expect(fixture.session.isOpen && fixture.editor.openRewrite === fixture.session, "Rewrite stays open", sourceLocation: sourceLocation)
    }

    @Test func recentDoesNotLockTheProjectWhilePaidTakesAreRunning() async throws {
        let fixture = try await fixture(.takes)
        defer { fixture.close() }
        try DebugRewriteGeneration.install("generating", in: fixture.session)
        let plan = try #require(fixture.session.takePlan)
        try #require(plan.generating && fixture.session.current)
        let missing = fixture.root.appendingPathComponent("Other.voxclip")
        let busy = "Wait for Rewrite to finish saving its results, or stop it in Rewrite."

        #expect(await fixture.shell.openProject(at: missing) == false)
        #expect(fixture.shell.notice == busy)
        #expect(await fixture.shell.closeProject() == false)
        #expect(fixture.shell.notice == busy)
        #expect(fixture.session.task.confirm == nil)
        #expect(fixture.session.current && plan.generating)
    }

    /// Round 3 N3: a paid Wording Fit response in flight keeps the project open, so Recent never locks the editor and turns
    /// the response stale; once the fit settles, the switch goes on to the usual questions.
    @Test func recentWaitsForAPaidWordingFitResponse() async throws {
        let fixture = try await fixture(.takes)
        defer { fixture.close() }
        let missing = fixture.root.appendingPathComponent("Other.voxclip")
        let busy = "Wait for Rewrite to finish saving its results, or stop it in Rewrite."
        fixture.session.wordingFit.running = true

        #expect(await fixture.shell.openProject(at: missing) == false)
        #expect(fixture.shell.notice == busy)
        #expect(fixture.session.current)
        fixture.session.wordingFit.running = false
        #expect(await fixture.shell.openProject(at: missing) == false)
        #expect(fixture.shell.notice != busy)
    }

    @Test(arguments: [false, true]) func projectSwitchWaitsForLipSyncToSettle(cancelled: Bool) async throws {
        let fixture = try await fixture(.takes)
        defer { fixture.close() }
        let plan = try #require(fixture.session.takePlan)
        let lipsync = plan.lipsync
        let release = try await RewriteLipsyncSessionTests.pausePaidResult(in: lipsync)
        defer { release() }
        try #require(lipsync.running)
        if cancelled { lipsync.stop() }
        let missing = fixture.root.appendingPathComponent("Other.voxclip")
        let busy = "Wait for Rewrite to finish saving its results, or stop it in Rewrite."

        #expect(await fixture.shell.openProject(at: missing) == false)
        #expect(fixture.shell.notice == busy)
        release()
        await lipsync.waitForRun()
        #expect(!lipsync.running)
        #expect(await fixture.shell.openProject(at: missing) == false)
        #expect(fixture.shell.notice != busy)
    }

    // MARK: Close Rewrite and Esc

    /// The panel's X (the task's close action, Close Rewrite): asks, and Keep Working changes nothing; Discard and Close
    /// closes. It used to close at once and drop the takes.
    @Test(arguments: [Paid.takes, .wholeClip]) func closeRewriteAsksAndOnlyDiscardCloses(paid: Paid) async throws {
        let fixture = try await fixture(paid)
        defer { fixture.close() }
        let session = fixture.session
        session.task.close.perform()
        asks(fixture, "Close Rewrite and discard ")
        let question = try #require(session.task.confirm?.question)
        #expect(paid == .takes ? question.contains("paid take") : question.contains("the paid whole-clip voice and lip sync (≈ $"), "\(question)")
        #expect(fixture.editor.lastAnnouncement == question)
        session.task.confirm?.cancel.perform()
        #expect(session.task.confirm == nil && session.isOpen && session.hasUnusedPaidWork, "Keep Working keeps the work")
        // Return chooses Keep Working, as Esc does.
        session.task.close.perform()
        #expect(session.task.pressReturn(command: false) && session.task.confirm == nil && session.isOpen)
        #expect(fixture.editor.closeRewrite(returnFocus: false) == false)
        session.task.confirm?.confirm.perform()
        #expect(!session.isOpen && fixture.editor.openRewrite == nil)
    }

    /// Esc in the transcript (keyCode 53) asks as Close Rewrite does.
    @Test func escInTheTranscriptAsks() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let coordinator = TranscriptTextView.Coordinator(model: fixture.editor)
        let scroll = TranscriptTextView.makeScrollView(model: fixture.editor, coordinator: coordinator, width: 652, height: 488)
        let text = try #require(scroll.documentView as? TranscriptNSTextView)
        let escape = String(UnicodeScalar(UInt8(27)))
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                characters: escape, charactersIgnoringModifiers: escape, isARepeat: false, keyCode: 53))
        try #require(fixture.editor.rewrite === fixture.session)
        text.keyDown(with: key)
        asks(fixture, "Close Rewrite and discard ")
    }

    /// Esc in the Rewrite panel (its exit command): the first asks; the second is Keep Working, the question's safe answer.
    @Test func escInThePanelAsksThenKeepsWorking() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 404, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: AnyView(PanelHost(model: fixture.editor, shell: fixture.shell, width: 404, height: 600).environment(fixture.app)))
        host.frame = CGRect(x: 0, y: 0, width: 404, height: 600)
        window.contentView = host
        func settle(_ done: () -> Bool) async {
            for _ in 0..<2_000 {
                host.layoutSubtreeIfNeeded()
                pumpRunLoop()
                if done() { return }
                await Task.yield()
            }
        }
        var paneHasKeyboard: Bool {
            !(window.firstResponder is NSTextView) && (window.firstResponder as? NSView).map { $0.isDescendant(of: host) } == true
        }
        var showsTaskPanel: Bool { DebugRightColumn.markers(in: host)["director.panel"] != nil }
        await settle { showsTaskPanel }
        try #require(showsTaskPanel, "the Rewrite job shows")
        fixture.editor.focusedPane = .panel
        fixture.editor.paneFocusRequest += 1
        await settle { paneHasKeyboard }
        try #require(paneHasKeyboard, "the panel has the keyboard: \(String(describing: window.firstResponder))")
        window.firstResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: nil)
        asks(fixture, "Close Rewrite and discard ")
        // Esc again, while the question waits: its safe answer, Keep Working.
        window.firstResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: nil)
        #expect(fixture.session.task.confirm == nil && fixture.session.isOpen, "Esc answers Keep Working")
    }

    // MARK: Another Rewrite, the AI, the project and Quit

    /// Rewrite on another scope (⇧⌘R, the clip bar, another clip) asks first, and nothing is opened until Discard.
    @Test func aRewriteOfAnotherScopeAsksFirst() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        fixture.editor.runRewrite(scope: .fullTake)
        _ = await fixture.editor.rewriteOpenTask?.value
        asks(fixture, "Start a new Rewrite and discard ")
        #expect(fixture.session.task.confirm?.confirm.title == "Discard and Rewrite")
        fixture.session.task.confirm?.cancel.perform()
        #expect(fixture.session.isOpen && fixture.session.hasUnusedPaidWork && fixture.editor.openRewrite === fixture.session)
    }

    /// Rewrite Again on the same scope with no change edited still asks over a paid whole clip, naming it; it used to send
    /// again and drop the whole clip unasked.
    @Test func rewriteAgainOverAPaidWholeClipAsks() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        fixture.editor.sendRewriteAgain(fixture.session)
        _ = await fixture.editor.rewriteOpenTask?.value
        let confirm = try #require(fixture.session.task.confirm)
        #expect(confirm.confirm.id == "discardPaidWork" && confirm.question.contains("paid whole-clip voice"), "\(confirm.question)")
        #expect(fixture.session.wholeClip?.phase == .review, "nothing was sent again")
    }

    @Test(arguments: [false, true]) func unusableVideoClosesRewriteWithoutForgettingPaidWork(unreadable: Bool) async throws {
        let fixture = try await fixture(.takes)
        defer { fixture.close() }
        fixture.session.persistPaidWork()
        let record = try #require(RewriteSavedProposalStore.load(fixture.session.savedProposalURL))

        if unreadable { fixture.editor.mediaUnreadable = true } else { fixture.editor.mediaResolved = false }

        #expect(fixture.editor.openRewrite == nil && !fixture.session.isOpen)
        #expect(!fixture.editor.mediaUsable)
        #expect(RewriteSavedProposalStore.load(fixture.session.savedProposalURL) == record)
    }

    @Test func replacingTheTranscriptWaitsForTheOpenPaidRewrite() async throws {
        let fixture = try await fixture(.takes)
        defer { fixture.close() }
        let editor = fixture.editor
        let old = try #require(editor.project.transcript)
        var next = old
        next.language = "et"

        editor.replaceTranscript(next)
        #expect(editor.project.transcript?.language == old.language)
        let question = try #require(fixture.session.task.confirm)
        question.cancel.perform()
        #expect(editor.openRewrite === fixture.session && editor.project.transcript?.language == old.language)

        editor.replaceTranscript(next)
        try #require(fixture.session.task.confirm).confirm.perform()
        #expect(editor.openRewrite == nil && editor.project.transcript?.language == next.language)
    }

    @Test func retranscriptionDoesNotStartUntilRewriteCloses() async throws {
        let fixture = try await fixture(.takes)
        defer { fixture.close() }
        let editor = fixture.editor, flow = editor.transcription
        let original = try #require(editor.project.transcript)
        var replacement = original
        replacement.language = "et"
        var runs = 0
        flow.readinessOverride = { _ in .ready }
        flow.runOverride = { _ in runs += 1; return replacement }
        await flow.open(again: true)

        flow.startApprovedRun()
        #expect(!flow.isRunning && runs == 0)
        try #require(fixture.session.task.confirm).cancel.perform()
        #expect(editor.openRewrite === fixture.session && editor.project.transcript == original)

        flow.startApprovedRun()
        try #require(fixture.session.task.confirm).confirm.perform()
        #expect(editor.openRewrite == nil && flow.isRunning)
        await editor.workTask?.value
        #expect(runs == 1 && editor.project.transcript == replacement)
    }

    @Test func aRelinkCandidateWaitsForTheOpenPaidRewrite() async throws {
        let fixture = try await fixture(.takes)
        defer { fixture.close() }
        let editor = fixture.editor
        let original = editor.project.media.source
        let candidate = fixture.root.appendingPathComponent("replacement.mov")
        try Data("different video".utf8).write(to: candidate)
        let probe = MediaProbeResult(durationSeconds: original.durationSeconds, isPlayable: true)

        await editor.prepareMediaRelink(url: candidate, probe: probe)
        #expect(editor.mediaRelinkCandidate == nil && editor.project.media.source == original)
        try #require(fixture.session.task.confirm).cancel.perform()
        #expect(editor.openRewrite === fixture.session && editor.mediaRelinkCandidate == nil)
    }

    /// Close Project (⌘W, the window's close, opening another project) asks inline before anything freezes or saves; a
    /// refused or cancelled close no longer destroys anything. Discard and Close goes on with the same close.
    @Test func closingTheProjectAsksFirstAndACancelledCloseKeepsTheWork() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let shell = fixture.shell
        // Nothing to save, so the document's own close review never shows a prompt here.
        try #require(!fixture.editor.document.isDocumentEdited)
        // The leave's own save prompt is refused (an untitled project's Cancel, a failed save).
        shell.injectSaveFailure = true
        #expect(await shell.closeProject() == false)
        asks(fixture, "Close the project and discard ")
        #expect(!fixture.editor.isLeaving && shell.document != nil)
        fixture.session.task.confirm?.cancel.perform()
        #expect(fixture.session.isOpen && fixture.session.hasUnusedPaidWork, "Keep Working keeps the work")
        // Discard and Close discards the Rewrite at once and runs the close again, which no longer asks; this time the save
        // is refused, so the project stays, and no later leave skips a question (nothing is left to skip it by).
        #expect(await shell.closeProject() == false)
        fixture.session.task.confirm?.confirm.perform()
        #expect(!fixture.session.isOpen && fixture.editor.openRewrite == nil, "Discard and Close discards before the leave runs again")
        #expect(await TestDeadline.until { !shell.injectSaveFailure && !fixture.editor.isLeaving })
        #expect(fixture.editor.openRewrite == nil && shell.document != nil)
    }

    /// A leave started from Home (opening another project, an import, a recovered autosave) asks where the creator can see
    /// it: the question brings the project out of Home. The project that would replace it waits open for the answer, even an
    /// untitled one with no file or autosave: Keep Working refuses it as its caller would, and Discard and Close attaches it.
    /// It used to ask on the hidden editor, and Discard and Close did nothing for an untitled project.
    @Test func aLeaveFromHomeAsksInFrontAndAnUntitledProjectWaitsForTheAnswer() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let shell = fixture.shell
        let opened = fixture.editor.document
        shell.selection = .home
        try #require(shell.showsHome)
        let other = VoxClipDocument(project: try Self.fiveQuestions(), demo: true)
        try #require(other.fileURL == nil && other.autosavedContentsFileURL == nil)
        var refusals = 0
        #expect(await shell.replaceProject(with: other, refused: { refusals += 1 }) == false)
        asks(fixture, "Close the project and discard ")
        #expect(await TestDeadline.until { !shell.showsHome }, "the question comes out of Home")
        #expect(shell.holdsForPaidWork(other) && shell.document === opened && refusals == 0, "the untitled project waits open")
        // Keep Working: the open project and its paid work stay; the waiting project is refused as its caller would.
        fixture.session.task.confirm?.cancel.perform()
        #expect(refusals == 1 && !shell.holdsForPaidWork(other) && shell.document === opened && fixture.session.isOpen)
        // Asked again from Home; Discard and Close attaches this same untitled project.
        shell.selection = .home
        #expect(await shell.replaceProject(with: other, refused: { refusals += 1 }) == false)
        #expect(await TestDeadline.until { !shell.showsHome })
        fixture.session.task.confirm?.confirm.perform()
        #expect(await TestDeadline.until { shell.document === other }, "Discard and Close opens the waiting project")
        #expect(!fixture.session.isOpen && refusals == 1 && !shell.holdsForPaidWork(other))
        #expect(await shell.closeProject())
    }

    // MARK: The Rewrite's clip goes away

    /// Remove on the open Rewrite's own clip asks first, inline on that tab, and nothing is removed before the answer: Keep
    /// Working keeps the clip and the paid takes; Discard and Remove removes it. After that nothing waits on a question: a
    /// Rewrite of Full Take opens. The clip used to go first, leaving a question on no tab that blocked every later Rewrite.
    @Test func removingTheRewritesClipAsksFirstAndNothingWaitsAfterDiscard() async throws {
        let fixture = try await fixture(.takes, clip: "fq-clip-1", range: 12...21)
        defer { fixture.close() }
        let editor = fixture.editor, session = fixture.session
        try #require(editor.rewrite === session && session.project.edits.activeClipId == "fq-clip-1")
        var hasClip: Bool { editor.project.edits.clips.contains { $0.id == "fq-clip-1" } }
        editor.removeClip("fq-clip-1")
        asks(fixture, "Remove this clip and discard ")
        #expect(session.task.confirm?.confirm.title == "Discard and Remove" && hasClip, "nothing is removed before the answer")
        session.task.confirm?.cancel.perform()
        #expect(hasClip && session.isOpen && session.hasUnusedPaidWork, "Keep Working keeps the clip and its takes")
        editor.removeClip("fq-clip-1")
        session.task.confirm?.confirm.perform()
        #expect(!hasClip && !session.isOpen && editor.openRewrite == nil)
        editor.runRewrite(scope: .fullTake)
        _ = await editor.rewriteOpenTask?.value
        #expect(editor.openRewrite != nil && editor.openRewrite !== session, "a new Rewrite opens")
    }

    /// #114 L2, NM1: confirming the discard checks the chat's decision again before anything goes. A chat card's Undo on the
    /// Rewrite's clip asks while chat is idle; a chat turn starts before the answer, so Discard and Remove keeps the question,
    /// the Rewrite, its takes and the clip, and says why. Once the turn ends, confirming removes the clip in one undo step.
    @Test(.timeLimit(.minutes(2))) func confirmingTheDiscardWaitsForAChatTurnThatStartedMeanwhile() async throws {
        let fixture = try await fixture(.takes, clip: "fq-clip-1", range: 12...21)
        defer { fixture.close() }
        let editor = fixture.editor, session = fixture.session
        // The fixture installs takes without the review they were planned from; set it, as a real plan does, so the
        // chat turn's save doesn't see the takes as made for an older review and close the question.
        session.takePlanReview = session.review
        let (running, runStarted) = AsyncStream<Void>.makeStream()
        let (ran, finishRun) = AsyncStream<Void>.makeStream()
        let done: JSONValue = .object(["say": .string("Read it."), "done": .bool(true), "calls": .array([])])
        let connector = ScriptedConnector(script: [{ _, model in
            runStarted.yield(())
            for await _ in ran { break }
            return RawCompletion(object: done, model: model, stop: .complete)
        }])
        editor.app.providerKeyStoreOverride = ChatTestKeys()
        // Chosen for the chat directly in the settings, as the fixture's own settings are, so it doesn't count as the
        // Rewrite's AI changing.
        editor.app.connectorOverride = { _ in connector }
        editor.app.settings.values["llm.connector"] = .string(connector.id.rawValue)
        var hasClip: Bool { editor.project.edits.clips.contains { $0.id == "fq-clip-1" } }
        editor.removeClip("fq-clip-1", fromChatCard: true)
        asks(fixture, "Remove this clip and discard ")
        let sending = Task { await editor.agentChat.send("Read the clips") }
        for await _ in running { break }
        let reason = "Stop the running turn to change this proposal."
        #expect(session.task.confirm?.confirm.id == "discardPaidWork")
        session.task.confirm?.confirm.perform()
        asks(fixture, "Remove this clip and discard ")
        #expect(session.task.confirm?.detail == reason)
        #expect(editor.announcements.last == reason)
        #expect(hasClip && session.hasUnusedPaidWork, "the clip and its takes stay")
        finishRun.yield(())
        finishRun.finish()
        await sending.value
        #expect(editor.chatDecisionReason("fq-clip-1", fromChatCard: true) == nil)
        let undo = UndoManager()
        editor.undoManager = undo
        if session.task.confirm == nil { editor.removeClip("fq-clip-1", fromChatCard: true) }
        asks(fixture, "Remove this clip and discard ")
        session.task.confirm?.confirm.perform()
        #expect(!session.isOpen && editor.openRewrite == nil)
        #expect(!hasClip)
        undo.undo()
        #expect(hasClip, "one undo step brings the clip back")
    }

    /// #114 RM3, P1: the reason under the question is read live. A chat send's check holds the answer; once the check is
    /// stopped nothing runs and the project is unchanged, so the same question stays, without the reason, and confirming it
    /// removes the clip.
    @Test(.timeLimit(.minutes(2))) func theWaitingLineGoesWhenTheCheckIsStopped() async throws {
        let fixture = try await fixture(.takes, clip: "fq-clip-1", range: 12...21)
        defer { fixture.close() }
        let editor = fixture.editor, session = fixture.session
        let (checking, checkStarted) = AsyncStream<Void>.makeStream()
        let (checked, finishCheck) = AsyncStream<Void>.makeStream()
        final class Armed: @unchecked Sendable {
            private let lock = NSLock()
            private var armed = false
            func arm() { lock.lock(); armed = true; lock.unlock() }
            func take() -> Bool { lock.lock(); defer { lock.unlock() }; let was = armed; armed = false; return was }
        }
        let armed = Armed()
        let connector = ScriptedConnector(script: [], availability: {
            guard armed.take() else { return .ready }
            checkStarted.yield(())
            for await _ in checked { break }
            return .ready
        })
        editor.app.providerKeyStoreOverride = ChatTestKeys()
        editor.app.connectorOverride = { _ in connector }
        editor.app.settings.values["llm.connector"] = .string(connector.id.rawValue)
        editor.removeClip("fq-clip-1", fromChatCard: true)
        asks(fixture, "Remove this clip and discard ")
        armed.arm()
        let sending = Task { await editor.agentChat.send("Read the clips") }
        for await _ in checking { break }
        session.task.confirm?.confirm.perform()
        #expect(session.task.confirm?.detail == "Stop the running turn to change this proposal.")
        #expect(session.task.footerDisabledReason != nil)
        editor.agentChat.stop()
        finishCheck.yield(())
        finishCheck.finish()
        await sending.value
        #expect(editor.chatDecisionReason("fq-clip-1", fromChatCard: true) == nil)
        asks(fixture, "Remove this clip and discard ")
        #expect(session.task.confirm?.detail == nil, "the line goes with the wait")
        #expect(session.task.footerDisabledReason == nil)
        session.task.confirm?.confirm.perform()
        #expect(!session.isOpen && !editor.project.edits.clips.contains { $0.id == "fq-clip-1" })
    }

    /// A clip gone without Remove (an Undo, a run's own edit) leaves its Rewrite on no tab where it could ask: it closes, the
    /// status bar says what went with it, and a Rewrite of Full Take or Make it postable's next Rewrite is never held up by a
    /// question nobody can see.
    @Test func aRewriteWhoseClipWentAwayClosesSayingSoAndNothingWaitsOnIt() async throws {
        let fixture = try await fixture(.takes, clip: "fq-clip-1", range: 12...21)
        defer { fixture.close() }
        let editor = fixture.editor, session = fixture.session
        try #require(editor.apply([.removeClip(id: "fq-clip-1"), .setActiveClip(clipId: nil)], name: "Make it postable"))
        #expect(!session.isOpen && editor.openRewrite == nil && session.task.confirm == nil)
        #expect(editor.rewriteNotice?.hasPrefix("Rewrite closed with its clip, discarding ") == true, "\(String(describing: editor.rewriteNotice))")
        editor.runRewrite(scope: .fullTake)
        _ = await editor.rewriteOpenTask?.value
        #expect(editor.openRewrite != nil && editor.openRewrite !== session, "a new Rewrite opens")
    }

    /// The same session, kept open with its clip gone (no tab follows it here), never asks where nobody can see: it asks
    /// nothing before closing (`asksBeforeClosing`), so another Rewrite, Make it postable or a project close goes on.
    @Test func aSessionOnNoTabNeverAsks() async throws {
        let fixture = try await fixture(.takes, clip: "fq-clip-1", range: 12...21)
        defer { fixture.close() }
        let session = fixture.session
        fixture.editor.onClipsChange = nil; fixture.editor.onActiveClipChange = nil
        try #require(fixture.editor.apply([.removeClip(id: "fq-clip-1"), .setActiveClip(clipId: nil)], name: "Make it postable"))
        try #require(session.isOpen && session.hasUnusedPaidWork)
        #expect(!session.canAskAboutPaidWork && !session.asksBeforeClosing)
        #expect(fixture.editor.closeRewrite(returnFocus: false) && !session.isOpen && session.task.confirm == nil)
    }

    /// reloadFromDocument: File › Revert (or a version, or the file changed on disk) reads the project again under the open
    /// Rewrite. With paid work the revert waits and the Rewrite asks; Keep Working keeps everything, Discard and Revert
    /// reverts. It used to discard the Rewrite unasked.
    @Test(arguments: [Paid.takes, .wholeClip]) func aRevertAsksBeforeItDiscardsPaidWork(paid: Paid) async throws {
        let fixture = try await fixture(paid)
        defer { fixture.close() }
        let document = fixture.editor.document
        let url = fixture.root.appendingPathComponent("revert.voxclip")
        let type = UTType.voxclipProject.identifier
        // A plain save to the document's own file: an untitled document's Save As asks AppKit for name suggestions later,
        // which a test process can't answer.
        document.fileURL = url
        let saved = await withTestDeadline(returning: false) { continuation in
            document.save(to: url, ofType: type, for: .saveOperation) { error in continuation.resume(returning: error == nil) }
        }
        try #require(saved)
        // A document left with a file in the fixture's folder would autosave there after the test; it goes back to untitled.
        defer { document.fileURL = nil }
        #expect(throws: CocoaError(.userCancelled)) { try document.revert(toContentsOf: url, ofType: type) }
        asks(fixture, "Revert the project and discard ")
        #expect(fixture.session.task.confirm?.confirm.title == "Discard and Revert")
        fixture.session.task.confirm?.cancel.perform()
        #expect(fixture.session.isOpen && fixture.session.hasUnusedPaidWork, "Keep Working keeps the work and the project")
        #expect(throws: CocoaError(.userCancelled)) { try document.revert(toContentsOf: url, ofType: type) }
        fixture.session.task.confirm?.confirm.perform()
        #expect(!fixture.session.isOpen && fixture.editor.openRewrite == nil, "Discard and Revert reverts")
    }

    /// A revert that lands while another question is up in Rewrite (a price to approve) waits for it: that question stays
    /// and comes forward, the status bar says the revert waits, and once the question is answered the revert asks
    /// ("Revert the project and discard …?"). It used to be dropped, leaving the document out of date with nothing saying so.
    @Test func aRevertWaitsForTheQuestionShownAndAsksAfterIt() async throws {
        let fixture = try await fixture(.takes)
        defer { fixture.close() }
        let session = fixture.session
        let document = fixture.editor.document
        let url = fixture.root.appendingPathComponent("revert-waits.voxclip")
        let type = UTType.voxclipProject.identifier
        // A plain save to the document's own file: an untitled document's Save As asks AppKit for name suggestions later,
        // which a test process can't answer.
        document.fileURL = url
        let saved = await withTestDeadline(returning: false) { continuation in
            document.save(to: url, ofType: type, for: .saveOperation) { error in continuation.resume(returning: error == nil) }
        }
        try #require(saved)
        defer { document.fileURL = nil }
        session.task.ask(PanelConfirm(question: "Send 2 phrases to ElevenLabs?",
            cancel: PanelAction(id: "keepQuote", title: "Cancel") { [weak session] in session?.task.dismissConfirm() },
            confirm: PanelAction(id: "approveQuote", title: "Send") { [weak session] in session?.task.dismissConfirm() }))
        #expect(throws: CocoaError(.userCancelled)) { try document.revert(toContentsOf: url, ofType: type) }
        #expect(session.task.confirm?.confirm.id == "approveQuote", "the question shown stays")
        #expect(fixture.editor.lastAnnouncement == RewriteSession.revertWaitsNotice, "\(String(describing: fixture.editor.lastAnnouncement))")
        // Shown, not only spoken: the status bar's Rewrite notice says the revert waits, until the revert runs again.
        #expect(fixture.editor.rewriteNotice == RewriteSession.revertWaitsNotice, "\(String(describing: fixture.editor.rewriteNotice))")
        #expect(fixture.editor.statusRewriteNotice?.spoken == RewriteSession.revertWaitsNotice)
        session.task.confirm?.cancel.perform()
        #expect(await TestDeadline.until { session.task.confirm?.confirm.id == "discardPaidWork" }, "the revert asks once the question is answered")
        #expect(fixture.editor.rewriteNotice == nil, "the waiting line goes once the revert runs: \(String(describing: fixture.editor.rewriteNotice))")
        asks(fixture, "Revert the project and discard ")
        session.task.confirm?.confirm.perform()
        #expect(!session.isOpen && fixture.editor.openRewrite == nil, "Discard and Revert reverts")
    }

    /// paid-wholeclip-voice-unguarded: the take rows' voice picker locks over paid work, a paid whole clip with no patch
    /// takes included, and the generation refuses another voice then too. Both used to read only the patch's takes.
    @Test func thePickerAndTheGenerationKeepTheVoiceOfAPaidWholeClip() async throws {
        let fixture = try await fixture(.wholeClip)
        defer { fixture.close() }
        let session = fixture.session
        try DebugRewriteGeneration.install("voice", in: session)
        let generation = try #require(session.generation)
        let chosen = try #require(generation.selectedVoiceID)
        #expect(!session.hasPaidTakes && session.hasPaidWork && session.voiceLocked)
        generation.chooseVoice(nil)
        #expect(generation.selectedVoiceID == chosen, "the voice the whole clip was made with stays")
        session.wholeClip = nil
        #expect(!session.hasPaidWork)
        generation.chooseVoice(nil)
        #expect(generation.selectedVoiceID == nil, "with nothing paid the voice can change")
    }

    /// A whole clip restored after a relaunch whose voice isn't the one chosen (none yet here): nothing paid was made with
    /// the voice chosen, so the generation lets it change, and choosing the voice the whole clip was made with puts it back
    /// (its Try Again comes back for the word checks); from then on that voice is kept. The generation used to refuse
    /// every choice over the restored whole clip, so its voice could never be chosen again.
    @Test func aRestoredWholeClipLetsTheVoiceItWasMadeWithBeChosen() async throws {
        let fixture = try await fixture(.wholeClip)
        defer { fixture.close() }
        let session = fixture.session
        try DebugRewriteGeneration.install("voice", in: session)
        let generation = try #require(session.generation)
        let own = try #require(generation.selectedVoiceID)
        session.wholeClip = nil
        generation.chooseVoice(nil)
        try #require(generation.selectedVoiceID == nil)
        let script = WholeClipRevoiceSessionTests.script
        let whole = WholeClipRevoiceSession()
        var backend = WholeClipRevoiceSessionTests.backend(WholeClipRevoiceSessionTests.Stubs())
        backend.voiceKey = { [weak generation] script in generation?.selectedVoiceID.map { .init(script: script.text, recordId: $0, model: "eleven_v4") } }
        whole.backend = backend
        await whole.refreshQuote()
        whole.restore(.init(script: script, baseScript: script, voices: [.init(script: script.text, recordId: own, model: "eleven_v4"): Decimal(string: "0.06")!],
                            lipsyncs: [:], billed: [:], voiceUSD: Decimal(string: "0.01")))
        session.wholeClip = whole
        #expect(session.hasPaidWork && session.restoredVoiceAwaitingChoice && !session.keepsChosenVoice, "nothing paid was made with no voice")
        #expect(!whole.restoredVoiceChosen && whole.stoppedForInputs, "no Try Again over a voice that can't come back")
        #expect(whole.retryUSD == Decimal(string: "1.61"), "never the word checks' price under another voice: \(String(describing: whole.retryUSD))")
        generation.chooseVoice(own)
        #expect(generation.selectedVoiceID == own, "the voice the whole clip was made with can be chosen")
        #expect(whole.restoredVoiceChosen && !whole.stoppedForInputs && !session.restoredVoiceAwaitingChoice && session.keepsChosenVoice)
        #expect(whole.retryUSD == Decimal(string: "1.56"), "Try Again: the word checks and the lip sync still to pay: \(String(describing: whole.retryUSD))")
        generation.chooseVoice(nil)
        #expect(generation.selectedVoiceID == own, "now the paid voice keeps it")
    }

    // MARK: Closes the app starts

    /// A close the app starts (a tab sync, a video that went missing, AI changes until AppModel calls the seam) never
    /// replaces a question already up, such as a price to approve: that one stays. An AI change through the seam leaves a
    /// Rewrite holding paid work open as it is (the AI never makes paid work stale), and closes one with nothing paid.
    @Test func appStartedClosesKeepAQuestionAlreadyUpAndAnAIChangeKeepsPaidWork() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let editor = fixture.editor, session = fixture.session
        session.task.ask(PanelConfirm(question: "Make 3 takes · ≈ $0.12?", cancel: PanelAction(id: "cancelQuote", title: "Cancel") {},
                                      confirm: PanelAction(id: "approveTakeQuote", title: "Make Takes") {}))
        #expect(editor.closeRewrite(returnFocus: false) == false)
        #expect(session.task.confirm?.confirm.id == "approveTakeQuote" && session.isOpen, "the price question stays")
        editor.rewriteConnectorChanged()
        #expect(session.isOpen && editor.openRewrite === session && session.task.confirm?.confirm.id == "approveTakeQuote")
        session.task.dismissConfirm()
        session.wholeClip = nil
        try #require(!session.hasUnusedPaidWork)
        editor.rewriteConnectorChanged()
        #expect(!session.isOpen && editor.openRewrite == nil, "with nothing paid it closes, as before")
    }

    /// Claude mode's whole clip comes to `needsYou`, and its Rewrite stays open, by one predicate: unused paid work. A stop
    /// holding a voice that cost nothing (adopted for free) is no paid work, so it patches and Rewrite closes; a paid one
    /// stays; an unconfirmed lip-sync charge holds the clip too, so no phrase is voiced over it.
    @Test func theWholeClipOutcomeAndItsRewriteFollowOnePredicate() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let session = fixture.session
        let stubs = WholeClipRevoiceSessionTests.Stubs()
        stubs.lipsyncError = WholeClipRevoiceSession.LipsyncFailed(error: LipsyncError.invalidInput, local: true)
        var backend = WholeClipRevoiceSessionTests.backend(stubs)
        let voice = backend.voice
        backend.voice = { script, progress in
            let made = try await voice(script, progress)
            return .init(key: made.key, seconds: made.seconds, parts: made.parts, usd: 0)
        }
        let free = WholeClipRevoiceSession()
        free.backend = backend
        free.start(); await free.waitForRun()
        try #require(free.isStopped && free.voice != nil && free.spent == 0, "\(free.phase) \(free.spent)")
        session.wholeClip = free
        #expect(!free.holdsPaidWork && !session.hasUnusedPaidWork)
        let unpaid = WholeClipAutoOutcome(free, holdsPaidWork: session.hasUnusedPaidWork)
        #expect(unpaid.patches && !unpaid.holdsPaidWork && unpaid == WholeClipAutoOutcome(free), "\(unpaid)")
        let paidStubs = WholeClipRevoiceSessionTests.Stubs()
        paidStubs.failLipsync = true
        let paid = WholeClipRevoiceSession()
        paid.backend = WholeClipRevoiceSessionTests.backend(paidStubs)
        paid.start(); await paid.waitForRun()
        session.wholeClip = paid
        #expect(paid.isStopped && paid.holdsPaidWork && session.hasUnusedPaidWork)
        let kept = WholeClipAutoOutcome(paid, holdsPaidWork: session.hasUnusedPaidWork)
        guard case .needsYou = kept else { Issue.record("\(kept)"); return }
        #expect(kept.holdsPaidWork && !kept.patches)
        #expect(WholeClipAutoOutcome.submissionUnconfirmed("", spent: 1).holdsPaidWork, "an unconfirmed charge holds the clip")
    }

    /// Quit with paid work in an open Rewrite: the quit is cancelled and the question asks in that Rewrite; Discard and Quit
    /// quits again.
    @Test func quitAsksInTheRewriteAndDiscardQuitsAgain() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let delegate = AppDelegate(model: fixture.app)
        var quits = 0
        delegate.requestTermination = { quits += 1 }
        #expect(delegate.rewriteHoldingPaidWork === fixture.session)
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        asks(fixture, "Quit VoxClip and discard ")
        #expect(fixture.session.task.confirm?.confirm.title == "Discard and Quit" && quits == 0)
        fixture.session.task.confirm?.confirm.perform()
        // Discard and Quit discards that Rewrite at once, so the quit it starts again never skips another one's question.
        #expect(quits == 1 && !fixture.session.isOpen && delegate.rewriteHoldingPaidWork == nil)
    }

    // MARK: The video's voice

    private static let anchorID = "11111111-1111-4111-8111-111111111111"
    private static let ownID = "33333333-3333-4333-8333-333333333333"
    private static func voiceRecord(_ id: String) throws -> VoiceConsentRecord {
        let json = try Data(contentsOf: SharedResources.locate().root.appendingPathComponent("fixtures/voice-lab/consent-record-project.json"))
        var object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any]); object["recordId"] = id
        return try JSONDecoder().decode(VoiceConsentRecord.self, from: JSONSerialization.data(withJSONObject: object))
    }

    /// "Match this video" with a paid whole-clip voice keeps the voice it was made with: a switch would make the paid voice
    /// stale. It used to switch, because the guard read only the patch's takes.
    @Test func matchingThisVideoKeepsTheVoiceOfAPaidWholeClip() async throws {
        _ = NSApplication.shared
        let shared = try SharedResources.locate()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-paid-voice-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/voice-lab/passage-render-v3.voxclip")))
        project.id = UUID().uuidString.lowercased()
        project.voiceLab.segments = []; project.voiceLab.assets = []; project.edits = ProjectEdits()
        project.media.source.contentKey = "this-video"
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        app.settings.values["voiceLab.enabled"] = .bool(true)
        app.settings.values["voiceLab.betaNoticeAccepted"] = .bool(true)
        app.settings.values["voiceLab.providerConsent.elevenlabs"] = .bool(true)
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        defer { editor.close() }
        editor.mediaResolved = true
        editor.refresh()
        let session = RewriteSession(editor: editor, scope: .fullTake, envelope: nil, connector: nil)
        editor.rewrite = session
        let word = try #require(project.transcript?.words.first)
        session.receive([RewriteChange(hunk: VoiceLabDiffHunk(kind: .voice, sourceWordIds: [word.id], newTokens: ["Hello"], correctedTexts: [],
            absorbedItemIds: [], bridgeWordIds: [], sourceStartIndex: 0, sourceEndIndex: 1, anchorSeconds: nil))])
        session.finishRun(seconds: 1); session.showProposal()
        let anchor = try Self.voiceRecord(Self.anchorID), own = try Self.voiceRecord(Self.ownID)
        let voiceLab = app.voiceLabSession
        voiceLab.records = [anchor, own]
        var book = VoicePerVideoBook()
        book.videos = [.init(contentKey: "this-video", recordId: own.id, anchorId: anchor.id, anchorReferenceSha256: String(repeating: "a", count: 64),
            title: "DJI_0011", createdAt: "2026-11-19T16:39:19Z", videoSeconds: 40, removesBackgroundNoise: false)]
        voiceLab.perVideoBook = book
        session.configureGeneration(client: ElevenLabsVoiceLab(keys: PaidGuardTestKeys(), region: .default),
            store: VoiceConsentStore(locations: app.locations), speaker: .unavailable)
        let generation = try #require(session.generation)
        generation.prepareQuote = nil
        let model = VoiceLabModel(id: VoiceLabWordingFit.modelID, name: "Eleven v4", languages: ["en"], canSpeak: true, canConvert: false,
            maximumTextLength: 5_000, characterCostMultiplier: 1)
        generation.discoverForTests = { _ in ([model], [anchor, own]) }
        await generation.discover(language: "en")
        try #require(generation.selectedVoiceID == anchor.id && voiceLab.offersVideoVoice(session.project) && session.current,
                     "the anchor, and the video's own voice is ready")
        // The whole clip's voice and lip sync are paid in the anchor's voice, then its lip sync failed: Stopped, voice kept.
        let stubs = WholeClipRevoiceSessionTests.Stubs()
        stubs.failLipsync = true
        let whole = WholeClipRevoiceSession()
        whole.backend = WholeClipRevoiceSessionTests.backend(stubs)
        whole.start(); await whole.waitForRun()
        try #require(whole.isStopped && whole.spent > 0 && whole.voice != nil)
        session.wholeClip = whole
        #expect(session.holdsPaidVoice && !session.hasPaidTakes)
        session.matchThisVideo()
        _ = await session.takesTask?.value
        #expect(generation.selectedVoiceID == anchor.id, "the paid whole clip keeps its voice")
    }

    /// A whole clip still running with nothing paid holds no voice: its own run chooses the video's voice before it pays.
    @Test func aWholeClipWithNothingPaidYetHoldsNoVoice() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let stubs = WholeClipRevoiceSessionTests.Stubs()
        stubs.voiceError = WholeClipRevoiceSession.Unsent(error: WholeClipRevoiceSessionTests.refusal)
        let whole = WholeClipRevoiceSession()
        whole.backend = WholeClipRevoiceSessionTests.backend(stubs)
        whole.start(); await whole.waitForRun()
        fixture.session.wholeClip = whole
        #expect(whole.isStopped && whole.spent == 0 && !fixture.session.holdsPaidVoice && !fixture.session.hasUnusedPaidWork)
        // Nothing paid: Close Rewrite closes at once.
        #expect(fixture.editor.closeRewrite(returnFocus: false) && !fixture.session.isOpen)
    }
}

/// Drains ready AppKit and SwiftUI work without ordering a window on screen.
@MainActor private func pumpRunLoop() {
    _ = RunLoop.current.run(mode: .default, before: Date())
}

private struct PaidGuardTestKeys: KeyProvider {
    func key(for provider: String) async throws -> String? { Issue.record("Guard tests must not ask for credentials"); return nil }
}
#endif
