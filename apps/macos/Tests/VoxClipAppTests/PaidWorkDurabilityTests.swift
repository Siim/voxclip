import AppKit
import Foundation
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import VoxClipCore
@testable import VoxClipMedia
import VoxClipTestSupport
@testable import VoxClip

#if DEBUG // The project and window helpers these tests use exist only in debug builds.
/// Paid work is never lost or charged twice (0.1.0 review A1–A5 and B5): a purchase from the change card keeps its receipt
/// and its audio across a leave, Undo, Redo and Revert, and a version that was paid for is never priced again. The provider
/// is a stand-in: nothing is sent, paid, played or read from the keychain, and no window is shown.
@Suite("Paid work durability", .serialized, .offlineFixtures, .paidVersionsOn)
@MainActor struct PaidWorkDurabilityTests {
    enum Leave: CaseIterable { case switchProject, closeWindow, quit }
    enum Ending: CaseIterable { case failure, chatStop, noticeStop }

    /// A provider request that has gone out and answers when the test lets it.
    private final class Provider: Sendable {
        let calls = Mutex(0)
        private let gate = AsyncStream<Void>.makeStream()
        var count: Int { calls.withLock { $0 } }
        func answer() { gate.continuation.finish() }
        func send() async {
            calls.withLock { $0 += 1 }
            for await _ in gate.stream { break }
        }
    }

    /// Runs `work` for at most a minute. Past that it records the hang, lets the stand-in provider answer and goes on, so a
    /// regression fails here instead of holding the whole run.
    private func bounded(_ provider: Provider, sourceLocation: SourceLocation = #_sourceLocation, _ work: @escaping @MainActor () async -> Void) async {
        var done = false
        let task = Task { await work(); done = true }
        if await TestDeadline.until(timeout: .seconds(60), sourceLocation: sourceLocation, { done }) { return }
        provider.answer()
        task.cancel()
    }

    private func generate(_ id: String, in editor: EditorModel, provider: Provider, sourceLocation: SourceLocation = #_sourceLocation) async {
        await bounded(provider, sourceLocation: sourceLocation) { await editor.agentChat.paidVersions.generateVersion(offerID: id) }
    }

    @MainActor private final class Fixture {
        let root: URL
        let app: AppModel
        let document: VoxClipDocument
        let editor: EditorModel
        let url: URL
        let provider = Provider()
        var takes = 0

        init(root: URL, app: AppModel, document: VoxClipDocument, editor: EditorModel, url: URL) {
            self.root = root; self.app = app; self.document = document; self.editor = editor; self.url = url
        }
        var chat: AgentChatViewModel { editor.agentChat }
        var service: PaidVersionService { chat.paidVersions }
        var paidID: String { get throws { try #require(chat.waitingReviewRows.first.flatMap { chat.activeAlternate(for: $0)?.offerId }) } }
        func close() {
            provider.answer()
            // A document left with a file in the fixture's folder would autosave there after the test.
            document.fileURL = nil
            editor.close()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private static func app(at root: URL) -> AppModel {
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        app.providerKeyStoreOverride = ChatTestKeys()
        return app
    }

    static func wav(in root: URL) throws -> Data {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("sample.wav")
        let file = try PCMFile(url: url, rate: 48_000, channels: 2, float: false)
        try file.append(Data(repeating: 1, count: 384_000))
        try file.finish()
        return try Data(contentsOf: url)
    }

    /// A saved project open in the app's shell with two quoted versions on its change card, its first one selected.
    private func fixture(music: Bool = true, adjusting adjust: (inout Project) -> Void = { _ in }) async throws -> Fixture {
        _ = NSApplication.shared
        let source = try await PaidVersionServiceTests.editorForReplay(music: music)
        var project = source.project
        source.close()
        try? FileManager.default.removeItem(at: source.app.locations.root)
        adjust(&project)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-paid-durability-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let app = Self.app(at: root)
        let document = VoxClipDocument(project: project, demo: true)
        await app.shell.attachForTesting(document)
        let editor = try #require(app.shell.editor)
        editor.mediaResolved = true
        editor.refresh()
        document.undoManager?.groupsByEvent = false
        let fixture = Fixture(root: root, app: app, document: document, editor: editor, url: root.appendingPathComponent("paid.voxclip"))
        document.fileURL = fixture.url
        try await save(document, to: fixture.url)
        try prepare(fixture.editor, provider: fixture.provider, root: root)
        let row = try #require(fixture.chat.waitingReviewRows.first)
        fixture.chat.openReviewRow(row)
        return fixture
    }

    /// The card's music purchase with a stand-in provider: the real quote, budget, receipt and storage run.
    private func prepare(_ editor: EditorModel, provider: Provider, root: URL) throws {
        let service = editor.agentChat.paidVersions
        service.prerequisites = { _ in nil }
        let bytes = try Self.wav(in: root)
        try #require(service.music != nil)
        service.music?.compose = { _, accepted in
            await provider.send()
            await accepted()
            return (bytes, "wav")
        }
    }

    private func save(_ document: VoxClipDocument, to url: URL) async throws {
        let saved = await withTestDeadline(returning: false) { continuation in
            document.save(to: url, ofType: UTType.voxclipProject.identifier, for: .saveOperation) { continuation.resume(returning: $0 == nil) }
        }
        try #require(saved)
    }

    /// The saved file in a new app and a new editor: no cached budget, and a chat that starts from the file alone.
    private func reopen(_ url: URL, root: URL, provider: Provider) throws -> EditorModel {
        let editor = EditorModel(document: try VoxClipDocument(data: Data(contentsOf: url)), app: Self.app(at: root), preview: DemoPreviewEngine())
        editor.mediaResolved = true
        editor.refresh()
        try prepare(editor, provider: provider, root: root)
        if let row = editor.agentChat.waitingReviewRows.first { editor.agentChat.openReviewRow(row) }
        return editor
    }

    private func receipts(_ project: Project) -> [Decimal] {
        (project.agentThread?.turns ?? []).flatMap(\.events).compactMap(AgentTurns.receiptAmount)
    }

    private func edit(_ editor: EditorModel, _ name: String, _ change: (inout Project) -> Void) {
        var project = editor.project
        change(&project)
        editor.undoManager?.beginUndoGrouping()
        editor.replace(project, name: name)
        editor.undoManager?.endUndoGrouping()
    }

    /// The version `id` is paid for: it plays, or it is placed for free. Neither path asks the provider again.
    private func expectPaid(_ id: String, in editor: EditorModel, provider: Provider, placed: Bool? = nil,
                            sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let chat = editor.agentChat
        let offer = chat.turns.flatMap(\.offers).first { $0.id == id }
        #expect(offer?.state == .bought && offer?.assetId != nil, "\(String(describing: offer))", sourceLocation: sourceLocation)
        let row = try #require(chat.waitingReviewRows.first, sourceLocation: sourceLocation)
        let version = try #require(row.change.alternates?.first { $0.offerId == id }, sourceLocation: sourceLocation)
        if let placed { #expect(version.hasBoundPatch == placed, sourceLocation: sourceLocation) }
        #expect(chat.paidVersions.suffix(for: version)?.contains("$") == false, sourceLocation: sourceLocation)
        if !version.hasBoundPatch {
            let action = chat.paidVersions.action(for: id)
            #expect(action?.title == "Place paid track" && action?.reason == nil && action?.topUp == nil,
                    "\(String(describing: action))", sourceLocation: sourceLocation)
            let spent = AgentTurns.spentUSD(in: editor.project)
            await generate(id, in: editor, provider: provider, sourceLocation: sourceLocation)
            #expect(AgentTurns.spentUSD(in: editor.project) == spent, sourceLocation: sourceLocation)
        }
        let now = chat.waitingReviewRows.first?.change.alternates?.first { $0.offerId == id }
        #expect(now?.hasBoundPatch == true, sourceLocation: sourceLocation)
        #expect(provider.count == 1, "one provider call in total", sourceLocation: sourceLocation)
    }

    // MARK: A1, A3: leaving

    /// A1: the project is left while the paid request is with the provider, which then answers. The leave waits for the
    /// receipt and the stored track, and the reopened project places that track for free.
    @Test(.timeLimit(.minutes(5)), arguments: Leave.allCases)
    func aDelayedSuccessAcrossALeaveKeepsItsReceiptAndItsTrack(leave: Leave) async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let id = try fixture.paidID
        let before = try #require(fixture.chat.capLeft)
        let quoted = try #require(fixture.chat.turns.flatMap(\.offers).first { $0.id == id }.flatMap { Decimal(string: $0.quoteUSD) })
        let purchase = Task { await fixture.service.generateVersion(offerID: id) }
        try #require(await TestDeadline.until { fixture.provider.count == 1 })

        var left = false
        var leaving: Task<Void, Never>?
        let delegate = AppDelegate(model: fixture.app)
        var reviewed = false
        delegate.reviewDocuments = { _ in reviewed = true }
        delegate.replyToTermination = { _ in }
        switch leave {
        case .switchProject:
            let other = VoxClipDocument(project: try DemoEditing.loadFixture(SharedResources.locate().root.appendingPathComponent("fixtures/projects/five-questions.voxclip")), demo: true)
            leaving = Task { left = await fixture.app.shell.replaceProject(with: other) }
        case .closeWindow:
            // The window's close button and ⌘W both run this (`MainWindow.performClose`).
            leaving = Task { left = await fixture.app.shell.closeProject() }
        case .quit:
            #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
            leaving = Task { await TestDeadline.until(timeout: .seconds(60)) { reviewed }; left = reviewed }
        }
        // The leave waits: nothing closes and no document is reviewed while the request can still be charged.
        try await Task.sleep(for: .milliseconds(300))
        #expect(!left && !reviewed, "the leave waits for the paid request")
        #expect(fixture.service.action(for: id)?.reason != nil)
        fixture.provider.answer()
        await bounded(fixture.provider) { await leaving?.value }
        await bounded(fixture.provider) { await purchase.value }
        #expect(left)
        if leave == .quit { try await save(fixture.document, to: fixture.url) }

        let reopened = try reopen(fixture.url, root: fixture.root, provider: fixture.provider)
        defer { reopened.close() }
        let paid = receipts(reopened.project)
        #expect(paid.count == 1 && paid.first == quoted, "\(paid)")
        #expect(reopened.videoSpendBudget.remaining == before - quoted)
        try await expectPaid(id, in: reopened, provider: fixture.provider)
        if leave != .quit { await bounded(fixture.provider) { await fixture.app.shell.closeProject() } }
    }

    /// The wait ends without a charge when the provider fails or the creator stops it; the project then leaves.
    @Test(.timeLimit(.minutes(5)), arguments: Ending.allCases) func aFailureOrStopEndsTheWait(ending: Ending) async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let provider = fixture.provider
        fixture.service.music?.compose = { _, _ in
            // Stop cancels the send; the failing provider answers it.
            await provider.send()
            throw VoxClipError.offline
        }
        let id = try fixture.paidID
        let purchase = Task { await fixture.service.generateVersion(offerID: id) }
        try #require(await TestDeadline.until { fixture.service.generatingOfferID == id })
        var left = false
        let leaving = Task { left = await fixture.app.shell.closeProject() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!left)
        let shell = fixture.app.shell
        #expect(shell.notice == WorkspaceShell.finishingPaidVersion && shell.leaveNoticeAction == "Stop Generating")
        #expect(fixture.chat.composerStop == .preflight, "the chat's Stop is there for the paid version alone")
        #expect(fixture.chat.composerShortcut(escape: true, draftEmpty: true) == .none, "Escape never ends a paid request")
        switch ending {
        case .failure: provider.answer()
        case .chatStop: fixture.chat.stopFromComposer()
        case .noticeStop: shell.stopWorkFromLeaveNotice()
        }
        #expect(await TestDeadline.until { left }, "the project closes")
        await bounded(provider) { await leaving.value }
        await bounded(fixture.provider) { await purchase.value }
        let reopened = try reopen(fixture.url, root: fixture.root, provider: provider)
        defer { reopened.close() }
        #expect(receipts(reopened.project).isEmpty)
        #expect(reopened.agentChat.turns.flatMap(\.offers).first { $0.id == id }?.state == .offered)
    }

    /// A voice take is stored in parts. The leave waits past the first stored part for the whole take, then goes on without
    /// waiting for its placement, which can render for a long time.
    @Test(.timeLimit(.minutes(5))) func aLeaveWaitsForTheWholeVoiceTakeButNotItsPlacement() async throws {
        let fixture = try await fixture(music: false)
        defer { fixture.close() }
        let id = try fixture.paidID, provider = fixture.provider
        var whole = false
        fixture.service.voice = VoiceTakeService(generate: { basis, _, _, _, _, _, charge, persist in
            let take = try PaidVersionServiceTests.take("A", on: basis)
            charge(0.03)
            persist("raw-audio")
            await provider.send()
            charge(0.02)
            whole = true
            persist(take.assetID)
            try await Task.sleep(for: .seconds(3_600))
            return take
        }, hasRecoverableAsset: { _, _ in whole })
        let purchase = Task { await fixture.service.generateVersion(offerID: id) }
        try #require(await TestDeadline.until { provider.count == 1 })
        var left = false
        let leaving = Task { left = await fixture.app.shell.closeProject() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!left, "one stored part is not the take")
        provider.answer()
        await bounded(provider) { await leaving.value }
        await bounded(provider) { purchase.cancel(); await purchase.value }
        #expect(left)
        let saved = try VoxClipDocument(data: Data(contentsOf: fixture.url)).project
        #expect(receipts(saved) == [Decimal(string: "0.03"), Decimal(string: "0.02")])
        let offer = saved.agentThread?.turns.flatMap(\.offers).first { $0.id == id }
        let asset = try PaidVersionServiceTests.take("A", on: saved).assetID
        #expect(offer?.state == .bought && offer?.assetId == asset, "\(String(describing: offer))")
        #expect(saved.voiceLab.segments.isEmpty, "placing it is free later")
    }

    /// Cancel in Quit's review: the project stays open and can buy again.
    @Test(.timeLimit(.minutes(5))) func aCancelledQuitTakesPurchasesAgain() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let id = try fixture.paidID
        let delegate = AppDelegate(model: fixture.app)
        var reviewed = false
        var replies: [Bool] = []
        delegate.reviewDocuments = { _ in reviewed = true }
        delegate.replyToTermination = { replies.append($0) }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        try #require(await TestDeadline.until { reviewed })
        #expect(fixture.service.action(for: id)?.reason != nil, "nothing new is bought while the quit is decided")
        await generate(id, in: fixture.editor, provider: fixture.provider)
        #expect(fixture.provider.count == 0)
        delegate.documentsReviewed(false)
        #expect(replies == [false])
        #expect(fixture.service.action(for: id)?.reason == nil)
        fixture.provider.answer()
        await generate(id, in: fixture.editor, provider: fixture.provider)
        try await expectPaid(id, in: fixture.editor, provider: fixture.provider, placed: true)
    }

    // MARK: A2/B4: Undo and Redo

    /// A2: ⌘Z of an earlier, unrelated edit after the purchase, and ⇧⌘Z, keep the version paid for and placed, in memory
    /// and in the saved file.
    @Test(arguments: [false, true]) func undoingAnEarlierEditKeepsThePaidVersion(redo: Bool) async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let editor = fixture.editor, id = try fixture.paidID
        edit(editor, "Correct spelling") { $0.edits.corrections["w20"] = "tiny" }
        fixture.provider.answer()
        await generate(id, in: fixture.editor, provider: fixture.provider)
        try await expectPaid(id, in: editor, provider: fixture.provider, placed: true)
        let spent = AgentTurns.spentUSD(in: editor.project)
        let music = editor.project.music

        editor.undoEdit()
        #expect(editor.project.edits.corrections["w20"] == nil)
        if redo {
            editor.redoEdit()
            #expect(editor.project.edits.corrections["w20"] == "tiny")
        }
        try await expectPaid(id, in: editor, provider: fixture.provider, placed: true)
        #expect(editor.project.music == music)
        #expect(AgentTurns.spentUSD(in: editor.project) == spent && receipts(editor.project).count == 1)

        try await save(fixture.document, to: fixture.url)
        let reopened = try reopen(fixture.url, root: fixture.root, provider: fixture.provider)
        defer { reopened.close() }
        #expect(AgentTurns.spentUSD(in: reopened.project) == spent)
        try await expectPaid(id, in: reopened, provider: fixture.provider, placed: true)
    }

    /// The same for a voice take, whose audio files the restored project must know again.
    @Test func undoingAnEarlierEditKeepsThePaidTake() async throws {
        let fixture = try await fixture(music: false)
        defer { fixture.close() }
        let editor = fixture.editor, chat = fixture.chat, id = try fixture.paidID
        fixture.service.voice = VoiceTakeService(generate: { basis, _, _, _, _, _, charge, persist in
            fixture.takes += 1
            let result = try PaidVersionServiceTests.take("A", on: basis)
            charge(0.03); charge(0.02)
            persist(result.assetID)
            return result
        })
        edit(editor, "Correct spelling") { $0.edits.corrections["w20"] = "tiny" }
        await generate(id, in: fixture.editor, provider: fixture.provider)
        let placed = editor.project.voiceLab
        try #require(placed.segments.count == 1 && placed.assets?.count == 1)
        for step in ["undo", "redo", "undo"] {
            if step == "undo" { editor.undoEdit() } else { editor.redoEdit() }
            #expect(editor.project.edits.corrections["w20"] == (step == "undo" ? nil : "tiny"))
            #expect(editor.project.voiceLab == placed, "after \(step)")
            #expect(chat.waitingReviewRows.first?.change.alternates?.first { $0.offerId == id }?.hasBoundPatch == true)
            #expect(fixture.service.action(for: id) == nil && AgentTurns.spentUSD(in: editor.project) == Decimal(string: "0.05"))
        }
        await generate(id, in: fixture.editor, provider: fixture.provider)
        #expect(fixture.takes == 1, "one paid take in total")
    }

    /// Redo of an edit undone before the purchase restores a snapshot from before it, as Undo does.
    @Test func redoingAnEditUndoneBeforeThePurchaseKeepsThePaidVersion() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let editor = fixture.editor, id = try fixture.paidID
        edit(editor, "Correct spelling") { $0.edits.corrections["w20"] = "tiny" }
        editor.undoEdit()
        fixture.provider.answer()
        await generate(id, in: fixture.editor, provider: fixture.provider)
        try #require(editor.canRedoEdit)
        editor.redoEdit()
        #expect(editor.project.edits.corrections["w20"] == "tiny")
        try await expectPaid(id, in: editor, provider: fixture.provider, placed: true)
        #expect(receipts(editor.project).count == 1)
    }

    /// An earlier edit the placed track was built on can't come off under it: the version is offered for free placement.
    @Test func undoingAnEditThePaidTrackWasBuiltOnOffersFreePlacement() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let editor = fixture.editor, id = try fixture.paidID
        let clip = try #require(fixture.chat.turns.flatMap(\.offers).first { $0.id == id }?.target)
        // A bed of the creator's own, which the paid track then takes the place of.
        var bed = try #require(editor.project.music.first { $0.clipId == "clip-other" })
        bed.id = "track-main"
        bed.clipId = clip
        edit(editor, "Add music") { $0.music.append(bed) }
        fixture.provider.answer()
        await generate(id, in: fixture.editor, provider: fixture.provider)
        try #require(!editor.project.music.contains(bed))
        editor.undoEdit()
        #expect(!editor.project.music.contains { $0.clipId == clip })
        try await expectPaid(id, in: editor, provider: fixture.provider, placed: false)
        #expect(receipts(editor.project).count == 1)
    }

    /// Undo to before the proposal takes its turn away; the charge still counts, and Redo brings the paid version back.
    @Test func undoingToBeforeTheProposalKeepsTheCharge() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let editor = fixture.editor, id = try fixture.paidID
        // The proposal joined the edit before it, so that edit's snapshot has no chat at all.
        let proposed = editor.project
        var earlier = proposed
        earlier.agentThread = nil
        fixture.document.replaceProject(earlier)
        editor.refresh()
        edit(editor, "Correct spelling") { $0 = proposed; $0.edits.corrections["w20"] = "tiny" }
        fixture.provider.answer()
        await generate(id, in: fixture.editor, provider: fixture.provider)
        let spent = AgentTurns.spentUSD(in: editor.project)
        try #require(spent > 0)
        editor.undoEdit()
        #expect(editor.project.agentThread?.turns.flatMap(\.offers).isEmpty == true)
        #expect(AgentTurns.spentUSD(in: editor.project) == spent)
        editor.redoEdit()
        #expect(AgentTurns.spentUSD(in: editor.project) == spent)
        try await expectPaid(id, in: editor, provider: fixture.provider, placed: true)
    }

    // MARK: A4: receipts

    /// A4: a hand edit between two charges of one voice take, then Undo, save and reopen. The spend is their exact sum.
    @Test func anEditBetweenTwoChargesNeverCountsOneTwice() async throws {
        let fixture = try await fixture(music: false)
        defer { fixture.close() }
        let editor = fixture.editor, chat = fixture.chat, id = try fixture.paidID
        let before = try #require(chat.capLeft)
        fixture.service.voice = VoiceTakeService(generate: { _, _, _, _, _, _, charge, _ in
            charge(0.03)
            self.edit(editor, "Correct spelling") { $0.edits.corrections["w20"] = "tiny" }
            charge(0.02)
            throw VoiceTakeServiceError.noUsableTake("No take passed.")
        })
        await generate(id, in: fixture.editor, provider: fixture.provider)
        #expect(receipts(editor.project).reduce(0, +) == Decimal(string: "0.05"))
        editor.undoEdit()
        #expect(editor.project.edits.corrections["w20"] == nil)
        #expect(AgentTurns.spentUSD(in: editor.project) == Decimal(string: "0.05"), "\(receipts(editor.project))")
        editor.redoEdit()
        #expect(AgentTurns.spentUSD(in: editor.project) == Decimal(string: "0.05"), "\(receipts(editor.project))")
        editor.undoEdit()
        try await save(fixture.document, to: fixture.url)
        let reopened = try reopen(fixture.url, root: fixture.root, provider: fixture.provider)
        defer { reopened.close() }
        #expect(AgentTurns.spentUSD(in: reopened.project) == Decimal(string: "0.05"))
        #expect(reopened.videoSpendBudget.remaining == before - Decimal(string: "0.05")!)
        #expect(reopened.agentChat.turns.flatMap(\.offers).first { $0.id == id }?.state == .bought)
    }

    // MARK: A5: Undo during generation

    /// A5: Undo and Redo wait, with the reason, while the paid version generates; they work again once it is in.
    @Test func undoAndRedoWaitForThePaidVersion() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let editor = fixture.editor, id = try fixture.paidID
        edit(editor, "Correct spelling") { $0.edits.corrections["w20"] = "tiny" }
        edit(editor, "Correct spelling") { $0.edits.corrections["w21"] = "plus" }
        editor.undoEdit()
        try #require(editor.canUndoEdit && editor.canRedoEdit)
        let purchase = Task { await fixture.service.generateVersion(offerID: id) }
        try #require(await TestDeadline.until { fixture.provider.count == 1 })
        #expect(editor.undoReason == "Wait for the paid version to finish.")
        #expect(editor.redoReason == "Wait for the paid version to finish.")
        #expect(!editor.canUndoEdit && !editor.canRedoEdit)
        editor.undoEdit(); editor.redoEdit()
        editor.undoManager?.undo(); editor.undoManager?.redo()
        #expect(editor.project.edits.corrections == ["w20": "tiny"])
        fixture.provider.answer()
        await bounded(fixture.provider) { await purchase.value }
        #expect(editor.undoReason == nil && editor.redoReason == nil)
        editor.undoEdit()
        #expect(editor.project.edits.corrections.isEmpty)
        #expect(receipts(editor.project).count == 1)
        try await expectPaid(id, in: editor, provider: fixture.provider, placed: true)
    }

    // MARK: B5: Revert

    /// B5: File › Revert to a version from before the purchase, an edit, a save and a reopen with no cached budget. The cap
    /// still counts the charge and the version is placed for free; the older version's own edits are as they were.
    @Test func aRevertKeepsTheChargeAndThePaidVersion() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let editor = fixture.editor, document = fixture.document, id = try fixture.paidID
        let before = try #require(fixture.chat.capLeft)
        let older = try Data(contentsOf: fixture.url)
        let version = try VoxClipDocument(data: older).project
        edit(editor, "Correct spelling") { $0.edits.corrections["w20"] = "tiny" }
        fixture.provider.answer()
        await generate(id, in: fixture.editor, provider: fixture.provider)
        let spent = AgentTurns.spentUSD(in: editor.project)
        try #require(spent > 0)
        try await save(document, to: fixture.url)

        // Browse All Versions puts the older file in place, then has the document read it again.
        try older.write(to: fixture.url, options: .atomic)
        try document.revert(toContentsOf: fixture.url, ofType: UTType.voxclipProject.identifier)
        #expect(document.isDocumentEdited, "what the revert kept is saved")
        try #require(await TestDeadline.until { editor.project.edits.corrections["w20"] == nil && fixture.chat.turns.count == 1 })
        #expect(editor.project.edits == version.edits && editor.project.music == version.music && editor.project.voiceLab == version.voiceLab)
        editor.mediaResolved = true
        editor.refresh()
        edit(editor, "Correct spelling") { $0.edits.corrections["w21"] = "plus" }
        try await save(document, to: fixture.url)

        let reopened = try reopen(fixture.url, root: fixture.root, provider: fixture.provider)
        defer { reopened.close() }
        #expect(reopened.project.edits.corrections == ["w21": "plus"])
        #expect(receipts(reopened.project) == [spent])
        #expect(reopened.videoSpendBudget.remaining == before - spent)
        try await expectPaid(id, in: reopened, provider: fixture.provider, placed: false)
    }

    /// A Revert waits for a paid version that is still generating, as Undo does.
    @Test func aRevertWaitsForThePaidVersion() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let id = try fixture.paidID
        let purchase = Task { await fixture.service.generateVersion(offerID: id) }
        try #require(await TestDeadline.until { fixture.provider.count == 1 })
        #expect(throws: CocoaError(.userCancelled)) {
            try fixture.document.revert(toContentsOf: fixture.url, ofType: UTType.voxclipProject.identifier)
        }
        #expect(fixture.chat.notice == "Wait for the paid version to finish.")
        fixture.provider.answer()
        await bounded(fixture.provider) { await purchase.value }
        try await expectPaid(id, in: fixture.editor, provider: fixture.provider, placed: true)
    }

    // MARK: Stored audio

    /// A paid track whose details file can't be written is still stored: the card says so, and the track can be placed for
    /// free from its own bytes.
    @Test func aTrackWithoutItsDetailsFileCanStillBePlaced() async throws {
        let fixture = try await fixture()
        defer { fixture.close() }
        let editor = fixture.editor, id = try fixture.paidID
        let offer = try #require(fixture.chat.turns.flatMap(\.offers).first { $0.id == id })
        let brief = try #require(offer.brief)
        let stored = try MusicAssetStore.store(try Self.wav(in: fixture.root), title: MusicBedService.trackTitle(for: brief), fileExtension: "wav",
                                               projectId: editor.project.id, dataRoot: fixture.root)
        // A folder where the details file goes, so its write fails.
        try FileManager.default.createDirectory(at: stored.url.appendingPathExtension("generated.json"), withIntermediateDirectories: true)
        fixture.provider.answer()
        await generate(id, in: fixture.editor, provider: fixture.provider)
        #expect(fixture.chat.notice == PaidVersionService.detailsNotSaved)
        let asset = try #require(fixture.chat.turns.flatMap(\.offers).first { $0.id == id }?.assetId)
        #expect(MusicBedService.hasStoredTrack(assetID: asset, projectID: editor.project.id, dataRoot: fixture.root))
        let clip = try #require(offer.target)
        let basis = try AgentTurns.alternateBasis(editor.project, offerId: id).basis
        let placed = try await MusicBedService.placeStoredTrack(assetID: asset, in: basis, clipID: clip, musicShape: offer.musicShape,
                                                                brief: brief, dataRoot: fixture.root)
        #expect(placed.entry.id == asset && placed.entry.prompt == brief)
        try await expectPaid(id, in: editor, provider: fixture.provider, placed: true)
    }

    /// A take paid for and not placed yet is never cleaned up with the project's unused audio.
    @Test func anUnplacedPaidTakeKeepsItsFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-paid-files-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let basis = try ProjectJSON.decode(JSONEncoder().encode(PaidVersionServiceTests.replay()[ai: "project"]))
        let take = try PaidVersionServiceTests.take("A", on: basis)
        let asset = try #require(take.assets.first)
        let file = root.appendingPathComponent("VoiceLab").appendingPathComponent(asset.file)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0]).write(to: file)
        #expect(VoiceTakeService.recoverableFiles(projectID: basis.id, dataRoot: root).isEmpty)
        try VoiceTakeService.saveRecovery(.init(assetID: asset.id, segments: take.segments, assets: take.assets, voice: nil, videoAssets: [],
                                                cutWordIDs: [], corrections: [:], clipID: "clip-main"), projectID: basis.id, dataRoot: root)
        #expect(VoiceTakeService.recoverableFiles(projectID: basis.id, dataRoot: root) == [asset.file])
    }

    // MARK: Save as skill

    /// A3: ⌘Q while a paid Save as skill reply is pending. The quit waits for the draft before any document is reviewed, and
    /// the draft is in Settings after a relaunch.
    /// A finished chat turn whose paid Save as skill is quoted and not sent yet.
    @MainActor private final class SkillFixture {
        let root: URL, app: AppModel, editor: EditorModel, provider: Provider, connector: ScriptedConnector, recipe: String, price: Decimal
        var chat: AgentChatViewModel { editor.agentChat }
        init(root: URL, app: AppModel, editor: EditorModel, provider: Provider, connector: ScriptedConnector, recipe: String, price: Decimal) {
            self.root = root; self.app = app; self.editor = editor; self.provider = provider
            self.connector = connector; self.recipe = recipe; self.price = price
        }
        /// What a relaunch finds: the draft files, read by a new Settings model.
        func storedDrafts() throws -> [String] {
            let settings = SkillsSettingsModel()
            settings.load(SkillEditorStore(shared: try SharedResources.locate().root, data: root))
            return settings.drafts.map(\.markdown)
        }
        func close() {
            provider.answer()
            editor.document.fileURL = nil
            editor.close()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func skillFixture() async throws -> SkillFixture {
        struct Replay: Decodable { let recipe: String }
        _ = NSApplication.shared
        let shared = try SharedResources.locate()
        let replay = try JSONDecoder().decode(Replay.self, from: Data(contentsOf: shared.root.appending(path: "fixtures/agent-chat/replays/save-as-skill.json")))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-paid-skill-" + UUID().uuidString, isDirectory: true)
        let provider = Provider()
        let connector = ScriptedConnector(id: .anthropic, script: [
            { _, model in RawCompletion(object: .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)]), model: model, stop: .complete) },
            { request, model in
                guard request.skillDraftDispatch?.beginSend() == true else { throw CancellationError() }
                request.skillDraftDispatch?.markSent()
                await provider.send()
                try Task.checkCancellation()
                return RawCompletion(object: .object(["markdown": .string(replay.recipe)]), model: model, stop: .complete)
            },
        ])
        let app = Self.app(at: root)
        app.connectorOverride = { _ in connector }
        app.set("llm.connector", .string(ConnectorID.anthropic.rawValue))
        app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        let project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appending(path: "fixtures/projects/clip-from-long-take.voxclip")))
        await app.shell.attachForTesting(VoxClipDocument(project: project, demo: true))
        let editor = try #require(app.shell.editor)
        editor.mediaResolved = true
        editor.refresh()
        let chat = editor.agentChat
        chat.showSkillSettings = {}
        await bounded(provider) { await chat.send("Tighten the open clip") }
        guard case .approvalRequired(let approval) = chat.status else { throw TestDeadlineFailure.timedOut("key approval, got \(chat.status)") }
        await bounded(provider) {
            await chat.respond(approval, allow: true)
            await chat.waitUntilIdle()
        }
        let turn = try #require(chat.turns.last)
        await bounded(provider) { await chat.prepareSkillDraft(turn)?.value }
        let price = try #require(chat.skillDraftQuote?.maximumUSD)
        return SkillFixture(root: root, app: app, editor: editor, provider: provider, connector: connector, recipe: replay.recipe, price: price)
    }

    @Test(.timeLimit(.minutes(5))) func quittingKeepsAPaidSkillDraft() async throws {
        let fixture = try await skillFixture()
        defer { fixture.close() }
        fixture.chat.confirmSkillDraft()
        try #require(await TestDeadline.until { fixture.provider.count == 1 })

        let delegate = AppDelegate(model: fixture.app)
        var reviewed = false
        var spentAtReview: Decimal?
        delegate.reviewDocuments = { _ in reviewed = true; spentAtReview = AgentTurns.spentUSD(in: fixture.editor.project) }
        delegate.replyToTermination = { _ in }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!reviewed, "the quit waits for the paid draft")
        fixture.provider.answer()
        try #require(await TestDeadline.until { reviewed })
        #expect(spentAtReview == fixture.price)
        #expect(try fixture.storedDrafts() == [fixture.recipe])
    }

    /// R6: the paid draft's file can't be written. The quit is cancelled once, the chat buys again, and Settings shows the
    /// draft with its text and why. Quitting again stores it if that works by now, and goes ahead either way. One request.
    @Test(.timeLimit(.minutes(5)), arguments: [false, true]) func aPaidSkillDraftThatCantBeSavedStopsTheQuitOnce(writable: Bool) async throws {
        let fixture = try await skillFixture()
        defer { fixture.close() }
        let skills = fixture.root.appendingPathComponent("skills", isDirectory: true)
        try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
        let blocked = skills.appendingPathComponent(".drafts")
        try Data().write(to: blocked)
        fixture.chat.confirmSkillDraft()
        try #require(await TestDeadline.until { fixture.provider.count == 1 })

        let delegate = AppDelegate(model: fixture.app)
        var reviews = 0, shown = 0
        var replies: [Bool] = []
        delegate.reviewDocuments = { _ in reviews += 1 }
        delegate.replyToTermination = { replies.append($0) }
        delegate.showSettings = { shown += 1 }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        fixture.provider.answer()
        try #require(await TestDeadline.until { !replies.isEmpty || reviews > 0 })
        #expect(replies == [false] && reviews == 0 && shown == 1)
        #expect(!fixture.chat.purchasesHeld)
        let settings = fixture.app.skillsSettings
        #expect(fixture.app.settingsPane == "skills" && settings.isEditing && settings.markdown == fixture.recipe)
        #expect(settings.error == "VoxClip couldn't resolve the skills folder.")
        #expect(AgentTurns.spentUSD(in: fixture.editor.project) == fixture.price)

        if writable { try FileManager.default.removeItem(at: blocked) }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        try #require(await TestDeadline.until { reviews == 1 || replies.count == 2 })
        #expect(reviews == 1 && replies == [false] && shown == 1)
        #expect(try fixture.storedDrafts() == (writable ? [fixture.recipe] : []))
        #expect(await fixture.connector.requests.count == 2, "one paid request")
    }

    /// R2: buy, save, edit, revert to that paid save without closing, save and reopen. The live receipt's time is finer than
    /// the file's, and it is still the same receipt.
    @Test(.timeLimit(.minutes(5)), arguments: [false, true]) func aRevertToThePaidSaveCountsTheChargeOnce(skill: Bool) async throws {
        var cleanup: () -> Void = {}
        defer { cleanup() }
        let editor: EditorModel, url: URL, spent: Decimal
        if skill {
            let fixture = try await skillFixture()
            cleanup = { fixture.close() }
            editor = fixture.editor
            url = fixture.root.appendingPathComponent("paid.voxclip")
            editor.document.fileURL = url
            fixture.chat.confirmSkillDraft()
            fixture.provider.answer()
            try #require(await TestDeadline.until { fixture.chat.paidSkillDraft == nil && !fixture.chat.skillDraftBusy })
            spent = fixture.price
        } else {
            let fixture = try await fixture()
            cleanup = { fixture.close() }
            editor = fixture.editor
            url = fixture.url
            let id = try fixture.paidID
            fixture.provider.answer()
            await generate(id, in: editor, provider: fixture.provider)
            spent = AgentTurns.spentUSD(in: editor.project)
        }
        let paid = receipts(editor.project)
        try #require(spent > 0 && paid.reduce(0, +) == spent)
        try await save(editor.document, to: url)
        let edits = editor.project.edits
        edit(editor, "Cut a word") { project in
            project.edits.cutWordIds.append(project.transcript?.words.last { $0.kind == .word }?.id ?? "")
        }
        try #require(editor.project.edits != edits)
        try editor.document.revert(toContentsOf: url, ofType: UTType.voxclipProject.identifier)
        try #require(await TestDeadline.until { editor.project.edits == edits })
        #expect(!editor.document.isDocumentEdited, "nothing had to be kept")
        #expect(receipts(editor.project) == paid)
        try await save(editor.document, to: url)
        #expect(receipts(try VoxClipDocument(data: Data(contentsOf: url)).project) == paid)
    }
}
#endif
