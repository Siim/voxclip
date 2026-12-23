import AppKit
import Foundation
import SwiftUI
import Synchronization
import Testing
import UniformTypeIdentifiers
import VoxClipTestSupport
@testable import VoxClip
@testable import VoxClipCore

/// #113: the learning line under an agent turn and Settings → Learnings.
@MainActor @Suite(.serialized) struct LearningsSettingsTests {
    @MainActor private struct Fixture {
        let root: URL
        let app: AppModel
        let editor: EditorModel
        let learning: Learning
        var chat: AgentChatViewModel { editor.agentChat }
    }

    private func fixture(authMethod: String = CLISignIn.plan.rawValue, edits: [JSONValue] = [], connector custom: (any LLMConnector)? = nil,
                         model: String = "fixture", root: URL? = nil) throws -> Fixture {
        let root = root ?? FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let shared = try SharedResources.locate()
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        app.providerKeyStoreOverride = LearningTestKeys()
        let connector: any LLMConnector = custom ?? LearningEditReplayConnector(edits: edits)
        app.connectorOverride = { _ in connector }
        app.knownCLIAuthMethods["claude-code:"] = authMethod
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appending(path: "fixtures/projects/clip-from-long-take.voxclip")))
        project.agentThread = try JSONProjectStore.decode(Data(contentsOf: shared.root.appending(path: "fixtures/learnings/project.voxclip"))).agentThread
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        _ = editor.agentChat
        let offer = try #require(AgentLearning.Offer(rule: "Keep music at least 12 dB under my voice.", skill: "music-bed", evidence: [
            .init(kind: .said, turnId: "t1", summary: "From now on keep the music at least 12 dB under my voice."),
            .init(kind: .undid, turnId: "t2", changeId: "t2-c1", summary: "Music · louder bed"),
        ]))
        let learning = try LearningsStore(data: root).add(offer, projectId: project.id, turnId: "t1", connector: connector.id.rawValue,
                                                          model: model, at: Date())
        app.learnings.reload()
        return Fixture(root: root, app: app, editor: editor, learning: learning)
    }

    private func render(_ app: AppModel) {
        let host = NSHostingView(rootView: SettingsView().environment(app))
        host.frame = NSRect(x: 0, y: 0, width: 700, height: 560)
        host.layoutSubtreeIfNeeded()
    }

    /// KK5: Allow on a learning line, and the first Approve, wait on the same write reason as the priced confirmation.
    @Test func allowAndTheFirstApproveWaitWhileTheProjectCantBeWritten() async throws {
        let fixture = try fixture(authMethod: CLISignIn.apiKey.rawValue)
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        fixture.editor.mediaUnreadable = true
        let learning = try #require(fixture.app.learnings.learnings.first { $0.id == fixture.learning.id })
        let model = fixture.app.learnings
        #expect(model.approveReason(learning) == EditorModel.chatRecordingMissingReason)
        let needed = try #require(model.neededApproval(learning))
        await model.allow(learning, offer: needed.offer)
        #expect(model.neededApproval(learning) != nil)
        #expect(fixture.chat.keyApproved(needed.offer.binding) == false)
    }

    @Test func theLineUnderTheTurnReviewsDeclinesAndUndoes() throws {
        let fixture = try fixture()
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        let chat = fixture.chat
        let turn = try #require(chat.turns.first { $0.id == "t1" })
        let other = try #require(chat.turns.first { $0.id == "t2" })
        #expect(chat.learning(for: turn)?.id == fixture.learning.id)
        #expect(chat.learning(for: other) == nil)
        #expect(LearningsModel.lineLabel(fixture.learning) == "Learned for music-bed: Keep music at least 12 dB under my voice.")
        let line = NSHostingView(rootView: AgentLearningLine(learnings: fixture.app.learnings, learning: fixture.learning) {})
        line.layoutSubtreeIfNeeded()
        #expect(line.fittingSize.height > 0)

        var opened = false
        chat.showSkillSettings = { opened = true }
        chat.reviewLearning(fixture.learning)
        #expect(opened && fixture.app.settingsPane == "learnings" && fixture.app.learnings.focused == fixture.learning.id)

        fixture.app.learnings.decline(fixture.learning.id, fromChat: true)
        #expect(chat.learning(for: turn)?.state == .declined)
        #expect(fixture.app.learnings.declinedHere.contains(fixture.learning.id))
        fixture.app.learnings.undoDecline(fixture.learning.id)
        #expect(chat.learning(for: turn)?.state == .offered)

        fixture.app.learnings.decline(fixture.learning.id)
        #expect(chat.learning(for: turn) == nil)
        #expect(fixture.editor.project.agentThread?.turns.count == 4)
        let saved = String(decoding: try JSONEncoder().encode(fixture.editor.project), as: UTF8.self)
        #expect(!saved.contains(fixture.learning.rule))
    }

    @Test func theLearningsTabShowsRowsBadgeAndEvidence() throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.app.learnings
        #expect(model.tabTitle == "Learnings 1" && model.offeredCount == 1)
        #expect(fixture.app.openChat(project: fixture.learning.projectId) === fixture.chat)
        #expect(model.skillNames.contains("music-bed") && model.skillNames.contains("captions"))
        fixture.app.settingsPane = "learnings"
        render(fixture.app)

        model.reword(fixture.learning.id, "  Keep music at least 15 dB under my voice. ")
        #expect(model.learnings.first?.rule == "Keep music at least 15 dB under my voice.")
        model.reword(fixture.learning.id, String(repeating: "x", count: 201))
        #expect(model.rowErrors[fixture.learning.id] != nil)
        model.retarget(fixture.learning.id, skill: "captions")
        #expect(model.learnings.first?.skill == "captions" && model.rowErrors[fixture.learning.id] == nil)
        model.decline(fixture.learning.id)
        #expect(model.tabTitle == "Learnings" && model.offeredCount == 0)
        render(fixture.app)

        fixture.editor.close()
        #expect(fixture.app.openChat(project: fixture.learning.projectId) == nil)
        render(fixture.app)
    }

    @Test func approveWorksTheRuleIntoTheSkillOrSaysWhyNot() async throws {
        let replay = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: SharedResources.locate().root
            .appending(path: "fixtures/agent-chat/replays/learnings.json")))
        let fixture = try fixture(edits: [replay[ai: "notSaved"][ai: "edit"], replay[ai: "approve"][ai: "edit"]])
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.app.learnings
        #expect(model.approveReason(fixture.learning) == nil)
        await model.approve(fixture.learning)?.value
        #expect(model.learnings.first?.state == .notSaved)
        #expect(model.learnings.first?.reason == replay[ai: "notSaved"][ai: "reason"].aiString)
        let current = try #require(model.learnings.first)
        await model.approve(current)?.value
        #expect(model.learnings.first?.state == .approved)
        let skills = SkillEditorStore(shared: try SharedResources.locate().root, data: fixture.root)
        let recipe = try #require(skills.library().entries.first { $0.name == "music-bed" })
        #expect(recipe.isOverride && recipe.markdown.contains(replay[ai: "approve"][ai: "expectedContains"].aiString ?? "-"))
        #expect(try skills.history("music-bed").count == 1)
        let approved = try #require(model.learnings.first)
        #expect(model.approveReason(approved) != nil)
        #expect(approved.version == 2 && approved.passage == "Keep music at least 12 dB under my voice")
        // Frame 7: the skill editor marks the learned passage beside its line, and VoiceOver reads it.
        let editor = fixture.app.skillsSettings
        editor.load(skills)
        editor.open("music-bed")
        let note = try #require(editor.learnedNotes(model.learnings).first)
        #expect(note.text.hasSuffix("Keep music at least 12 dB under my voice  ← learned, approved today"))
        #expect(note.spoken.hasSuffix("Keep music at least 12 dB under my voice Learned, approved today."))
        render(fixture.app)
    }

    /// N9: the editor's note sits on the line the approval changed, not on an earlier copy of the same text.
    @Test func theEditorNoteSitsWhereTheApprovalChangedTheSkill() async throws {
        let edit = JSONValue.object(["replace": .array([.object(["old": .string("Lift the bed."), "new": .string("Duck the bed.")])]), "append": .null])
        let fixture = try fixture(edits: [edit])
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        let skills = SkillEditorStore(shared: try SharedResources.locate().root, data: fixture.root)
        let shipped = try #require(skills.library().entries.first { $0.name == "music-bed" }?.markdown)
        let header = shipped.components(separatedBy: "---\n").prefix(2).joined(separator: "---\n") + "---\n"
        _ = try skills.save(header + "## Intro\nDuck the bed.\n## Outro\nLift the bed.\n", editing: "music-bed")
        await fixture.app.learnings.approve(fixture.learning)?.value
        #expect(fixture.app.learnings.learnings.first?.state == .approved)
        let editor = fixture.app.skillsSettings
        editor.load(skills)
        editor.open("music-bed")
        #expect(editor.learnedNotes(fixture.app.learnings.learnings).map(\.text) == ["Line 9: Duck the bed.  ← learned, approved today"])
    }

    @Test func rewordingAfterThePriceNeedsANewPriceAndApproveSendsTheNewRule() async throws {
        let replay = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: SharedResources.locate().root
            .appending(path: "fixtures/agent-chat/replays/learnings.json")))
        let connector = ScriptedConnector(id: .anthropic, script: [
            { _, model in RawCompletion(object: .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)]), model: model, stop: .complete) },
            { _, model in RawCompletion(object: replay[ai: "reword"][ai: "edit"], model: model, stop: .complete) },
        ])
        let fixture = try fixture(connector: connector, model: "claude-sonnet-5-5")
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        fixture.editor.mediaResolved = true
        fixture.editor.refresh()
        fixture.app.set("llm.connector", .string(ConnectorID.anthropic.rawValue))
        fixture.app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        await fixture.chat.send("Approve the key for this thread.")
        guard case .approvalRequired(let approval) = fixture.chat.status else { Issue.record("Expected key approval"); return }
        await fixture.chat.respond(approval, allow: true)
        let model = fixture.app.learnings
        await model.approve(fixture.learning)?.value
        #expect(model.quote?.id == fixture.learning.id && model.quote?.rule == fixture.learning.rule)

        let rule = try #require(replay[ai: "reword"][ai: "rule"].aiString)
        model.reword(fixture.learning.id, rule)
        // The creator presses the Approve the row now shows.
        if model.quote?.id == fixture.learning.id {
            await model.confirmQuote()?.value
        } else {
            await model.approve(try #require(model.learnings.first))?.value
            #expect(model.quote?.rule == rule)
            await model.confirmQuote()?.value
        }
        let sent = await connector.requests.last
        #expect(sent?.tag == "learn-into-skill-v1")
        #expect(sent?.instruction.contains(rule) == true && sent?.instruction.contains(fixture.learning.rule) == false)
        #expect(model.learnings.first?.rule == rule && model.learnings.first?.state == .approved)
    }

    /// N3: the price is for the recipe it quoted. If the skill changes before the creator confirms, nothing is sent.
    @Test func aSkillChangedAfterThePriceSendsNothing() async throws {
        let connector = ScriptedConnector(id: .anthropic, script: [
            { _, model in RawCompletion(object: .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)]), model: model, stop: .complete) },
        ])
        let fixture = try fixture(connector: connector, model: "claude-sonnet-5-5")
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        fixture.editor.mediaResolved = true
        fixture.editor.refresh()
        fixture.app.set("llm.connector", .string(ConnectorID.anthropic.rawValue))
        fixture.app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        await fixture.chat.send("Approve the key for this thread.")
        guard case .approvalRequired(let approval) = fixture.chat.status else { Issue.record("Expected key approval"); return }
        await fixture.chat.respond(approval, allow: true)
        let model = fixture.app.learnings
        await model.approve(fixture.learning)?.value
        #expect(model.quote?.id == fixture.learning.id)
        // The creator edits the skill in Settings → Skills while the price is shown.
        let skills = SkillEditorStore(shared: try SharedResources.locate().root, data: fixture.root)
        let recipe = try #require(skills.library().entries.first { $0.name == "music-bed" }?.markdown)
        _ = try skills.save(recipe + "Fade the bed out under the last line.\n", editing: "music-bed")
        await model.confirmQuote()?.value
        #expect(await connector.requests.filter { $0.tag == "learn-into-skill-v1" }.isEmpty)
        #expect(model.rowErrors[fixture.learning.id] == LearningsStore.recipeChanged)
        #expect(model.learnings.first?.state == .offered)
    }

    /// VoxClip stopped after saving the skill but before marking the offer: the skill has the rule and the offer a pending mark.
    private func cutOffAfterTheSkillWasSaved(_ fixture: Fixture) throws -> SkillEditorStore {
        let edit = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: SharedResources.locate().root
            .appending(path: "fixtures/agent-chat/replays/learnings.json")))[ai: "approve"][ai: "edit"]
        let store = LearningsStore(data: fixture.root)
        let skills = SkillEditorStore(shared: try SharedResources.locate().root, data: fixture.root)
        let recipe = try #require(skills.library().entries.first { $0.name == "music-bed" }?.markdown)
        let saved = try SkillPassages.apply(edit, to: recipe)
        let request = try #require(try store.begin(fixture.learning.id, rule: fixture.learning.rule, skill: "music-bed",
                                                   recipe: SkillPassages.hash(recipe), skills: skills).request)
        _ = try store.record(fixture.learning.id, request: request, reply: edit)
        _ = try store.update(fixture.learning.id) { $0.pending = .init(skill: "music-bed", sha256: SkillPassages.hash(saved)) }
        _ = try skills.save(saved, editing: "music-bed")
        return skills
    }

    /// N7: Decline on the row loaded before the cut-off finds the approval, so the rule can't be declined while it's in the skill.
    @Test func declineAfterTheSkillWasSavedFindsTheApproval() throws {
        let fixture = try fixture()
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        let skills = try cutOffAfterTheSkillWasSaved(fixture)
        let model = fixture.app.learnings
        model.decline(fixture.learning.id)
        #expect(model.learnings.first?.state == .approved)
        #expect(model.rowErrors[fixture.learning.id] == LearningsStore.alreadyApproved)
        #expect(try skills.history("music-bed").count == 1)
    }

    /// P5: a rule whose save may already be in its skill changes only after recovery. While recovery can't finish (here
    /// learnings.json can't be written), the row is read-only with the reason, and Decline and Reword change nothing. Once
    /// the file is writable again, the next Reword runs recovery first and finds the approval.
    @Test func aRuleWhoseSaveCantBeCheckedStaysReadOnly() throws {
        let fixture = try fixture()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.root.path)
            fixture.editor.close()
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let skills = try cutOffAfterTheSkillWasSaved(fixture)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: fixture.root.path)
        let model = fixture.app.learnings
        model.reload()
        let row = try #require(model.learnings.first)
        #expect(row.state == .approving && row.pending != nil)
        #expect(model.approveReason(row) == LearningsStore.checking)
        #expect(model.checkingReason(row) == LearningsStore.checking)
        model.decline(fixture.learning.id)
        model.reword(fixture.learning.id, "Keep music low under my voice.")
        let unchanged = try #require(model.learnings.first)
        #expect(unchanged.state == .approving && unchanged.pending != nil && unchanged.rule == fixture.learning.rule)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.root.path)
        model.reword(fixture.learning.id, "Keep music low under my voice.")
        #expect(model.learnings.first?.state == .approved && model.learnings.first?.pending == nil)
        #expect(model.learnings.first?.rule == fixture.learning.rule)
        #expect(model.rowErrors[fixture.learning.id] == LearningsStore.alreadyApproved)
        #expect(model.checkingReason(try #require(model.learnings.first)) == nil)
        #expect(try skills.history("music-bed").count == 1)
    }

    /// N7: reopening Learnings finishes an approval cut off after the skill was saved.
    @Test func reopeningFinishesAnApprovalCutOffAfterTheSkillWasSaved() throws {
        let fixture = try fixture()
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        _ = try cutOffAfterTheSkillWasSaved(fixture)
        fixture.app.learnings.reload()
        #expect(fixture.app.learnings.learnings.first?.state == .approved)
        #expect(fixture.app.learnings.learnings.first?.pending == nil)
    }

    /// N1: a priced approval whose connector fails after the request went out is Interrupted, never resent on its own. Try
    /// again is a fresh priced click with a new request.
    @Test func aFailureAfterDispatchIsInterruptedAndTryAgainIsAFreshPricedClick() async throws {
        let replay = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: SharedResources.locate().root
            .appending(path: "fixtures/agent-chat/replays/learnings.json")))
        let connector = ScriptedConnector(id: .anthropic, script: [
            { _, model in RawCompletion(object: .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)]), model: model, stop: .complete) },
            { request, _ in
                request.skillDraftDispatch?.markSent()
                throw URLError(.networkConnectionLost)
            },
            { request, model in
                request.skillDraftDispatch?.markSent()
                return RawCompletion(object: replay[ai: "approve"][ai: "edit"], model: model, stop: .complete)
            },
        ])
        let fixture = try fixture(connector: connector, model: "claude-sonnet-5-5")
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        fixture.editor.mediaResolved = true
        fixture.editor.refresh()
        fixture.app.set("llm.connector", .string(ConnectorID.anthropic.rawValue))
        fixture.app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        await fixture.chat.send("Approve the key for this thread.")
        guard case .approvalRequired(let approval) = fixture.chat.status else { Issue.record("Expected key approval"); return }
        await fixture.chat.respond(approval, allow: true)
        let model = fixture.app.learnings
        await model.approve(fixture.learning)?.value
        await model.confirmQuote()?.value
        let interrupted = try #require(model.learnings.first)
        #expect(interrupted.state == .approving && interrupted.request != nil)
        #expect(model.isInterrupted(interrupted))
        #expect(model.approveTitle(interrupted) == "Try again")

        await model.approve(interrupted)?.value
        #expect(await connector.requests.count == 2, "Try again shows a price before anything is sent")
        #expect(model.approveTitle(interrupted).hasPrefix("Try again · up to $"))
        await model.confirmQuote()?.value
        #expect(await connector.requests.count == 3)
        #expect(model.learnings.first?.state == .approved)
        // P2: each request is recorded once, when it is sent: the interrupted one and the fresh Try again.
        #expect(fixture.editor.project.agentThread?.turns.flatMap(\.events).compactMap(AgentChatViewModel.purchaseAmount).count == 2)
    }

    /// r24 D3 (TEARDOWN1, GG1): the project closes between a priced Approve and the request going out, and its editor is
    /// released. The request is withdrawn and never goes out: nothing traps, nothing is charged, no receipt is owed, and the
    /// learning says why it wasn't sent.
    @Test(.timeLimit(.minutes(5))) func closingTheProjectBeforeAPricedApproveGoesOutWithdrawsIt() async throws {
        actor Probe {
            private var open = false
            private var waiters: [CheckedContinuation<Void, Never>] = []
            func wait() async {
                if open { return }
                await withCheckedContinuation { waiters.append($0) }
            }
            func release() {
                open = true
                waiters.forEach { $0.resume() }
                waiters = []
            }
        }
        let replay = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: SharedResources.locate().root
            .appending(path: "fixtures/agent-chat/replays/learnings.json")))
        // The connector's own wait before anything goes out (the CLI's login-shell PATH probe), which ignores cancellation.
        let probe = Probe()
        let sent = Mutex(false)
        let connector = ScriptedConnector(id: .anthropic, script: [
            { _, model in RawCompletion(object: .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)]), model: model, stop: .complete) },
            { request, model in
                await probe.wait()
                guard request.skillDraftDispatch?.beginSend() != false else { throw CancellationError() }
                request.skillDraftDispatch?.markSent()
                sent.withLock { $0 = true }
                return RawCompletion(object: replay[ai: "approve"][ai: "edit"], model: model, stop: .complete)
            },
        ])
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        weak var closedEditor: EditorModel?
        let app: AppModel
        let learningID: String
        let approving: Task<Void, Never>
        do {
            let fixture = try fixture(connector: connector, model: "claude-sonnet-5-5", root: root)
            app = fixture.app
            learningID = fixture.learning.id
            fixture.editor.mediaResolved = true
            fixture.editor.refresh()
            app.set("llm.connector", .string(ConnectorID.anthropic.rawValue))
            app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
            await fixture.chat.send("Approve the key for this thread.")
            guard case .approvalRequired(let approval) = fixture.chat.status else { Issue.record("Expected key approval"); return }
            await fixture.chat.respond(approval, allow: true)
            await app.learnings.approve(fixture.learning)?.value
            approving = try #require(app.learnings.confirmQuote())
            try #require(await TestDeadline.until(timeout: .seconds(10)) { await connector.requests.count == 2 })
            fixture.editor.close()
            closedEditor = fixture.editor
        }
        try #require(await TestDeadline.until(timeout: .seconds(10)) { closedEditor == nil })
        await probe.release()
        await approving.value
        #expect(!sent.withLock { $0 })
        let learning = try #require(app.learnings.learnings.first { $0.id == learningID })
        #expect(learning.state == .notSaved && learning.reason == LearningsModel.closedBeforeSent)
    }

    #if DEBUG
    /// r25 E2 (CHARGES1, JJ3's Mac side): the project starts to close while a priced Approve is going out. The leave boundary
    /// settles it before the last save, so the receipt is written into the project then: the saved file and a reopen hold
    /// it exactly once, and the request's own end writes nothing more. The Mac's chat belongs to one project, so JJ3's switch
    /// race (a late receipt landing in the next project) can't happen here; the receipt writer still names its project.
    @Test(.timeLimit(.minutes(5)), arguments: [false, true])
    func aPricedApproveGoingOutAsTheProjectClosesIsSavedOnce(started: Bool) async throws {
        actor Probe {
            private var open = false
            private var waiters: [CheckedContinuation<Void, Never>] = []
            func wait() async {
                if open { return }
                await withCheckedContinuation { waiters.append($0) }
            }
            func release() {
                open = true
                waiters.forEach { $0.resume() }
                waiters = []
            }
        }
        let replay = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: SharedResources.locate().root
            .appending(path: "fixtures/agent-chat/replays/learnings.json")))
        let probe = Probe()
        let launch = Mutex<AgentSkillDraft.Dispatch?>(nil)
        let connector = ScriptedConnector(authMethod: "api_key", script: [
            { request, model in
                guard let dispatch = request.skillDraftDispatch, dispatch.beginSend() else { throw CancellationError() }
                launch.withLock { $0 = dispatch }
                await probe.wait()
                guard started else { dispatch.failedToStart(); throw LLMError.cliFailed("Launch failed") }
                dispatch.markSent()
                return RawCompletion(object: replay[ai: "approve"][ai: "edit"], model: model, stop: .complete)
            },
        ])
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try fixture(authMethod: "api_key", connector: connector, root: root)
        let app = fixture.app
        fixture.editor.mediaResolved = true
        fixture.editor.refresh()
        let needed = try #require(app.learnings.neededApproval(fixture.learning))
        await app.learnings.allow(fixture.learning, offer: needed.offer)
        await app.learnings.approve(fixture.learning)?.value
        let price = try #require(app.learnings.quote?.prepared.maximumUSD)
        let cap = fixture.editor.videoSpendBudget.remaining
        let approving = try #require(app.learnings.confirmQuote())
        try #require(await TestDeadline.until(timeout: .seconds(10)) { launch.withLock { $0 != nil } })
        let receipts = { (project: Project) in (project.agentThread?.turns ?? []).flatMap(\.events).filter { $0.kind == .bought }.count }
        let before = receipts(fixture.editor.project)

        let dispatch = try #require(launch.withLock { $0 })
        let leave = Task { await fixture.chat.settleChargesAsync() }
        try #require(await TestDeadline.until(timeout: .seconds(10)) { dispatch.isWithdrawRequested })
        #expect(receipts(fixture.editor.project) == before)
        await probe.release()
        await leave.value
        fixture.editor.isLeaving = true
        let saved = try ProjectJSON.decode(ProjectJSON.encode(fixture.editor.project))
        let expected = before + (started ? 1 : 0)
        #expect(receipts(saved) == expected, "the receipt is in the last save")
        await approving.value
        if !started { #expect(app.learnings.learnings.first?.reason == LearningsModel.closedBeforeSent) }
        #expect(receipts(fixture.editor.project) == expected, "the request's end writes no second receipt")
        fixture.editor.close()
        let reopened = EditorModel(document: VoxClipDocument(project: saved, demo: true), app: app, preview: DemoPreviewEngine())
        defer { reopened.close() }
        #expect(receipts(reopened.project) == expected)
        #expect(reopened.videoSpendBudget.remaining == cap - (started ? price : 0))
    }

    /// r26 F1 (CHARGES1, WRITABILITY1, KK1): a project switch locks project A before it starts leaving. A priced Approve
    /// already going out is captured under that lock: when its sent mark lands while B opens, or when the leave boundary
    /// settles it. The receipt still reaches A, so A's last save holds it exactly once, and so does a reopen. If B fails to
    /// open and A stays, A's file has it too.
    @Test(.timeLimit(.minutes(5)), arguments: [CaptureDuringSwitch.sentWhileOpening, .settledAtLeave, .openFailed])
    func aReceiptCapturedDuringAProjectSwitchIsSaved(_ when: CaptureDuringSwitch) async throws {
        actor Probe {
            private var open = false
            private var waiters: [CheckedContinuation<Void, Never>] = []
            func wait() async {
                if open { return }
                await withCheckedContinuation { waiters.append($0) }
            }
            func release() {
                open = true
                waiters.forEach { $0.resume() }
                waiters = []
            }
        }
        let replay = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: SharedResources.locate().root
            .appending(path: "fixtures/agent-chat/replays/learnings.json")))
        let probe = Probe()
        let handedOff = Mutex(false)
        let connector = ScriptedConnector(id: .anthropic, script: [
            { _, model in RawCompletion(object: .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)]), model: model, stop: .complete) },
            { request, model in
                guard request.skillDraftDispatch?.beginSend() != false else { throw CancellationError() }
                handedOff.withLock { $0 = true }
                await probe.wait()
                request.skillDraftDispatch?.markSent()
                return RawCompletion(object: replay[ai: "approve"][ai: "edit"], model: model, stop: .complete)
            },
        ])
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try fixture(connector: connector, model: "claude-sonnet-5-5", root: root)
        let app = fixture.app
        fixture.editor.mediaResolved = true
        fixture.editor.refresh()
        app.set("llm.connector", .string(ConnectorID.anthropic.rawValue))
        app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        await fixture.chat.send("Approve the key for this thread.")
        guard case .approvalRequired(let approval) = fixture.chat.status else { Issue.record("Expected key approval"); return }
        await fixture.chat.respond(approval, allow: true)
        await app.learnings.approve(fixture.learning)?.value
        let approving = try #require(app.learnings.confirmQuote())
        try #require(await TestDeadline.until(timeout: .seconds(10)) { handedOff.withLock { $0 } })
        let receipts = { (project: Project) in (project.agentThread?.turns ?? []).flatMap(\.events).filter { $0.kind == .bought }.count }
        let before = receipts(fixture.editor.project)

        // File › Open of B starts: A is locked for the switch before it starts leaving.
        fixture.editor.projectSwitchLocked = true
        if when != .settledAtLeave {
            // The sent mark lands while B is still opening.
            await probe.release()
            await approving.value
        }
        switch when {
        case .sentWhileOpening, .settledAtLeave:
            let release = Task { await probe.release() }
            await fixture.chat.settleChargesAsync()
            await release.value
            fixture.editor.isLeaving = true
        case .openFailed:
            fixture.editor.projectSwitchLocked = false
        }
        let url = root.appendingPathComponent("switch.voxclip")
        let document = fixture.editor.document
        document.fileURL = url
        let wrote = await withTestDeadline(returning: false) { continuation in
            document.save(to: url, ofType: UTType.voxclipProject.identifier, for: .autosaveInPlaceOperation) { error in
                continuation.resume(returning: error == nil)
            }
        }
        document.fileURL = nil
        try #require(wrote)
        let saved = try await JSONProjectStore().load(from: url)
        #expect(receipts(saved) == before + 1, "the receipt is in A's save")
        await probe.release()
        await approving.value
        #expect(receipts(fixture.editor.project) == before + 1, "no second receipt")
        fixture.editor.close()
        let reopened = EditorModel(document: VoxClipDocument(project: saved, demo: true), app: app, preview: DemoPreviewEngine())
        defer { reopened.close() }
        #expect(receipts(reopened.project) == before + 1)
    }

    enum CaptureDuringSwitch: Sendable, CustomTestStringConvertible {
        case sentWhileOpening, settledAtLeave, openFailed
        var testDescription: String {
            switch self {
            case .sentWhileOpening: "sent while B opens"
            case .settledAtLeave: "settled at the leave"
            case .openFailed: "B fails to open"
            }
        }
    }

    /// r25 E1 (MERGE2): a priced Approve waits while its project's recording is missing, since its receipt goes into that
    /// project. The price's Approve stays in sight, disabled with the chat's reason, and nothing is sent or charged; once the
    /// recording is back it can go. A close holds it the same way.
    @Test(.timeLimit(.minutes(5))) func aPricedApproveWaitsWhileItsProjectCantBeWritten() async throws {
        let connector = ScriptedConnector(id: .anthropic, script: [
            { _, model in RawCompletion(object: .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)]), model: model, stop: .complete) },
        ])
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try fixture(connector: connector, model: "claude-sonnet-5-5", root: root)
        defer { fixture.editor.close() }
        let app = fixture.app
        fixture.editor.mediaResolved = true
        fixture.editor.refresh()
        app.set("llm.connector", .string(ConnectorID.anthropic.rawValue))
        app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        await fixture.chat.send("Approve the key for this thread.")
        guard case .approvalRequired(let approval) = fixture.chat.status else { Issue.record("Expected key approval"); return }
        await fixture.chat.respond(approval, allow: true)
        await app.learnings.approve(fixture.learning)?.value
        try #require(app.learnings.quote != nil && app.learnings.priceReason(fixture.learning) == nil)

        fixture.editor.markMediaCheckedForAudit()
        fixture.editor.mediaResolved = false
        #expect(app.learnings.priceReason(fixture.learning) == EditorModel.chatRecordingMissingReason)
        #expect(app.learnings.confirmQuote() == nil)
        #expect(app.learnings.quote != nil, "the price stays, waiting")
        #expect(await connector.requests.count == 1, "nothing was sent")
        fixture.editor.mediaResolved = true
        #expect(app.learnings.priceReason(fixture.learning) == nil)
        fixture.editor.isLeaving = true
        #expect(app.learnings.priceReason(fixture.learning) == EditorModel.chatLeavingReason)
        fixture.editor.isLeaving = false
    }
    #endif

    /// r25 E3 (CHARGES2, REGRESSIONS2, II5): a priced Approve whose CLI never starts sent nothing. The claim is given back,
    /// so nothing is charged and no receipt is written, and the learning says it wasn't saved, not that it may have been
    /// charged.
    @Test(.timeLimit(.minutes(5))) func aPricedApproveWhoseCLINeverStartsChargesNothing() async throws {
        let connector = ScriptedConnector(id: .anthropic, script: [
            { _, model in RawCompletion(object: .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)]), model: model, stop: .complete) },
            { request, _ in
                guard request.skillDraftDispatch?.beginSend() != false else { throw CancellationError() }
                // The process runner's own step when the CLI doesn't spawn.
                request.skillDraftDispatch?.failedToStart()
                throw LLMError.cliMissing
            },
        ])
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try fixture(connector: connector, model: "claude-sonnet-5-5", root: root)
        defer { fixture.editor.close() }
        let app = fixture.app
        fixture.editor.mediaResolved = true
        fixture.editor.refresh()
        app.set("llm.connector", .string(ConnectorID.anthropic.rawValue))
        app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        await fixture.chat.send("Approve the key for this thread.")
        guard case .approvalRequired(let approval) = fixture.chat.status else { Issue.record("Expected key approval"); return }
        await fixture.chat.respond(approval, allow: true)
        await app.learnings.approve(fixture.learning)?.value
        await try #require(app.learnings.confirmQuote()).value
        let learning = try #require(app.learnings.learnings.first { $0.id == fixture.learning.id })
        #expect(learning.state == .notSaved)
        #expect(learning.reason != LearningsModel.interruptedText)
        let receipts = (fixture.editor.project.agentThread?.turns ?? []).flatMap(\.events).filter { $0.kind == .bought }
        #expect(receipts.isEmpty)
    }

    /// How the learnings store fails while a paid reply is on its way.
    enum Blocked: CaseIterable, Sendable {
        case unwritable, unreadable, inaccessible
        func apply(_ root: URL) throws {
            if self == .unreadable {
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: root.appending(path: "learnings.json").path)
            }
            try FileManager.default.setAttributes([.posixPermissions: self == .inaccessible ? 0 : 0o555], ofItemAtPath: root.path)
        }
        static func lift(_ root: URL) throws {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: root.appending(path: "learnings.json").path)
        }
    }

    /// 0.1.0 review R6: learnings.json can't take a paid reply, and perhaps its row can't be loaded either. The quit is
    /// cancelled once, and Settings shows the rule, why, and Claude's text. Quitting again saves it if that works by now,
    /// and goes ahead either way. One request.
    @Test(.timeLimit(.minutes(5)), arguments: Blocked.allCases, [false, true])
    func aPaidReplyThatCantBeSavedStopsTheQuitOnce(blocked: Blocked, lifted: Bool) async throws {
        let replay = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: SharedResources.locate().root
            .appending(path: "fixtures/agent-chat/replays/learnings.json")))
        try await checkBlockedQuit(edit: replay[ai: "approve"][ai: "edit"], blocked: blocked, lifted: lifted,
                                   shows: .init(added: "Keep music at least 12 dB under my voice", removed: ""))
    }

    /// An edit that only takes a passage out shows that passage, so there is something to read and copy.
    @Test(.timeLimit(.minutes(5)), arguments: [false, true]) func aHeldDeletionShowsWhatItRemoves(lifted: Bool) async throws {
        let passage = "Keep music well\nunder the voice"
        let edit = JSONValue.object(["replace": .array([.object(["old": .string(passage), "new": .string("")])]), "append": .null])
        try await checkBlockedQuit(edit: edit, blocked: .unreadable, lifted: lifted, shows: .init(added: "", removed: passage))
    }

    private func checkBlockedQuit(edit: JSONValue, blocked: Blocked, lifted: Bool, shows preview: SkillPassages.Preview) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let connector = ScriptedConnector(id: .anthropic, script: [
            { _, model in RawCompletion(object: .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)]), model: model, stop: .complete) },
            { request, model in
                request.skillDraftDispatch?.markSent()
                try blocked.apply(root)
                return RawCompletion(object: edit, model: model, stop: .complete)
            },
        ])
        let fixture = try fixture(connector: connector, model: "claude-sonnet-5-5", root: root)
        defer { fixture.editor.close(); try? Blocked.lift(root); try? FileManager.default.removeItem(at: root) }
        fixture.editor.mediaResolved = true
        fixture.editor.refresh()
        fixture.app.set("llm.connector", .string(ConnectorID.anthropic.rawValue))
        fixture.app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        await fixture.chat.send("Approve the key for this thread.")
        guard case .approvalRequired(let approval) = fixture.chat.status else { Issue.record("Expected key approval"); return }
        await fixture.chat.respond(approval, allow: true)
        let model = fixture.app.learnings
        await model.approve(fixture.learning)?.value
        try #require(model.confirmQuote() != nil)

        let delegate = AppDelegate(model: fixture.app)
        var reviews = 0, shown = 0
        var replies: [Bool] = []
        delegate.reviewDocuments = { _ in reviews += 1 }
        delegate.replyToTermination = { replies.append($0) }
        delegate.showSettings = { shown += 1 }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        try #require(await TestDeadline.until { !replies.isEmpty || reviews > 0 })
        #expect(replies == [false] && reviews == 0 && shown == 1)
        #expect(fixture.app.settingsPane == "learnings" && model.focused == fixture.learning.id)
        #expect(model.learnings.isEmpty == (blocked != .unwritable), "the row can't be loaded")
        // What Settings shows, from the reply itself.
        let held = try #require(model.heldReplies.first)
        #expect(model.heldReplies.count == 1 && held.id == fixture.learning.id)
        #expect(held.rule == fixture.learning.rule && held.skill == "music-bed" && held.preview == preview)
        model.reload()
        #expect(model.heldReplies.map(\.request) == [held.request], "opening Settings keeps it")
        render(fixture.app)

        if lifted {
            try Blocked.lift(root)
            // Without its row, the reply has its own Approve. With it, quitting again tries the save.
            if blocked != .unwritable { model.saveHeld(held.id) }
        }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        try #require(await TestDeadline.until { reviews == 1 || replies.count == 2 })
        #expect(reviews == 1 && replies == [false] && shown == 1)
        #expect((model.learnings.first?.state == .approved) == lifted && model.heldReplies.isEmpty == lifted)
        #expect(await connector.requests.count == 2, "one paid request")
    }

    /// P3 parity: an evidence line shows a chat message that spans lines with its line breaks collapsed to spaces, as on Windows.
    @Test func aTwoLineMessageShowsOnOneEvidenceLine() {
        let said = Learning.Evidence(kind: .said, turnId: "t1", summary: "Keep the music low.\nAnd no drums\r\nunder my voice.")
        #expect(LearningsModel.evidenceLabel(said) == "You said: “Keep the music low. And no drums under my voice.”")
        #expect(LearningsModel.evidenceLabel(.init(kind: .undid, turnId: "t2", changeId: "t2-c1", summary: "Music · louder bed"))
            == "You undid: Music · louder bed")
    }

    /// P2: a paid learning request is recorded as a purchase on the turn that offered the rule when it is sent, so a reopened
    /// editor still counts an interrupted one against the video's cap. With earlier purchases leaving just this price, Try
    /// again is over the cap after reopening.
    @Test func anInterruptedChargeStillCountsAfterReopening() async throws {
        let connector = ScriptedConnector(id: .anthropic, script: [
            { _, model in RawCompletion(object: .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)]), model: model, stop: .complete) },
            { request, _ in
                request.skillDraftDispatch?.markSent()
                throw URLError(.networkConnectionLost)
            },
        ])
        let fixture = try fixture(connector: connector, model: "claude-sonnet-5-5")
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        fixture.editor.mediaResolved = true
        fixture.editor.refresh()
        fixture.app.set("llm.connector", .string(ConnectorID.anthropic.rawValue))
        fixture.app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        await fixture.chat.send("Approve the key for this thread.")
        guard case .approvalRequired(let approval) = fixture.chat.status else { Issue.record("Expected key approval"); return }
        await fixture.chat.respond(approval, allow: true)
        let model = fixture.app.learnings
        await model.approve(fixture.learning)?.value
        let price = try #require(model.quote?.prepared.maximumUSD)
        await model.confirmQuote()?.value
        #expect(model.isInterrupted(try #require(model.learnings.first)))
        let turn = try #require(fixture.editor.project.agentThread?.turns.first { $0.id == fixture.learning.turnId })
        #expect(turn.events.compactMap(AgentChatViewModel.purchaseAmount) == [price])

        var project = fixture.editor.project
        let cap = Decimal(fixture.app.settings.clipsAutopilot.capUSD)
        project.agentThread?.turns[0].events.append(.init(kind: .bought, undoName: "$" + NSDecimalNumber(decimal: cap - price).stringValue,
                                                          target: "Earlier purchase", at: Date()))
        fixture.editor.close()
        let reopened = EditorModel(document: VoxClipDocument(project: project, demo: true), app: fixture.app, preview: DemoPreviewEngine())
        defer { reopened.close() }
        #expect(reopened.videoSpendBudget.remaining == 0)
        #expect(reopened.videoSpendBudget.reservePurchase(price, extra: 0) == nil)
    }

    /// N1: reopening Learnings after VoxClip stopped before the reply shows the row as Interrupted.
    @Test func anApprovalCutOffBeforeItsReplyIsInterruptedAfterReopening() throws {
        let fixture = try fixture()
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        let skills = SkillEditorStore(shared: try SharedResources.locate().root, data: fixture.root)
        let recipe = try #require(skills.library().entries.first { $0.name == "music-bed" }?.markdown)
        _ = try LearningsStore(data: fixture.root).begin(fixture.learning.id, rule: fixture.learning.rule, skill: "music-bed",
                                                         recipe: SkillPassages.hash(recipe), skills: skills)
        let model = fixture.app.learnings
        model.reload()
        let row = try #require(model.learnings.first)
        #expect(model.isInterrupted(row) && model.approveTitle(row) == "Try again")
        #expect(model.approveReason(row) == nil)
    }

    /// N10: Approve saves the draft shown first. A draft that won't save stops Approve: the error stays and nothing is sent.
    @Test func aDraftThatWontSaveStopsApprove() async throws {
        let connector = ScriptedConnector(script: [{ _, model in
            RawCompletion(object: .object(["replace": .array([]), "append": .string("Never use Arial.")]), model: model, stop: .complete)
        }])
        let fixture = try fixture(connector: connector)
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.app.learnings
        await model.approve(fixture.learning.id, draft: "Use Roboto. Never use Arial.")?.value
        #expect(await connector.requests.isEmpty)
        #expect(model.rowErrors[fixture.learning.id] == "Write the rule as one sentence on one line, in at most 200 characters.")
        #expect(model.learnings.first?.state == .offered && model.learnings.first?.rule == fixture.learning.rule)
    }

    @Test func declineWhileTheConnectorWaitsEndsDeclined() async throws {
        let replay = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: SharedResources.locate().root
            .appending(path: "fixtures/agent-chat/replays/learnings.json")))
        let connector = GatedLearningConnector(edit: replay[ai: "approve"][ai: "edit"])
        let fixture = try fixture(connector: connector)
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        let model = fixture.app.learnings
        let task = model.approve(fixture.learning)
        await connector.waitForRequest()
        model.decline(fixture.learning.id, fromChat: true)
        await connector.release()
        await task?.value
        #expect(model.learnings.first?.state == .declined)
        #expect(model.busy == nil)
        let skills = SkillEditorStore(shared: try SharedResources.locate().root, data: fixture.root)
        #expect(try skills.history("music-bed").isEmpty)
        #expect(skills.library().entries.first { $0.name == "music-bed" }?.isOverride == false)
    }

    @Test func aReplyLearningsCantStoreIsSavedOnRetryWithoutASecondRequest() async throws {
        let replay = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: SharedResources.locate().root
            .appending(path: "fixtures/agent-chat/replays/learnings.json")))
        let edit = replay[ai: "approve"][ai: "edit"]
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let connector = ScriptedConnector(script: [{ _, model in
            // After dispatch, learnings.json can't be replaced; skills/ stays writable.
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
            return RawCompletion(object: edit, model: model, stop: .complete)
        }])
        let fixture = try fixture(connector: connector, root: root)
        try FileManager.default.createDirectory(at: root.appending(path: "skills"), withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
            fixture.editor.close()
            try? FileManager.default.removeItem(at: root)
        }
        let model = fixture.app.learnings
        let skills = SkillEditorStore(shared: try SharedResources.locate().root, data: root)
        await model.approve(fixture.learning)?.value
        #expect(model.heldReplies.map(\.id) == [fixture.learning.id])
        #expect(model.learnings.first?.state == .approving)
        #expect(try skills.history("music-bed").isEmpty)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        let retry = try #require(model.learnings.first)
        #expect(model.approveReason(retry) == nil)
        await model.approve(retry)?.value
        #expect(await connector.requests.count == 1)
        #expect(model.learnings.first?.state == .approved && model.rowErrors[fixture.learning.id] == nil)
        #expect(try skills.history("music-bed").count == 1)
    }

    /// P4: a draft that won't save leaves the reply already paid for. Restoring the wording saves that reply with no new request.
    @Test func aDraftThatWontSaveKeepsTheHeldReply() async throws {
        let replay = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: SharedResources.locate().root
            .appending(path: "fixtures/agent-chat/replays/learnings.json")))
        let edit = replay[ai: "approve"][ai: "edit"]
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let connector = ScriptedConnector(script: [{ _, model in
            // After dispatch, learnings.json can't be replaced; skills/ stays writable.
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
            return RawCompletion(object: edit, model: model, stop: .complete)
        }])
        let fixture = try fixture(connector: connector, root: root)
        try FileManager.default.createDirectory(at: root.appending(path: "skills"), withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
            fixture.editor.close()
            try? FileManager.default.removeItem(at: root)
        }
        let model = fixture.app.learnings
        let skills = SkillEditorStore(shared: try SharedResources.locate().root, data: root)
        await model.approve(fixture.learning)?.value
        #expect(model.heldReplies.map(\.id) == [fixture.learning.id])

        await model.approve(fixture.learning.id, draft: "Use Roboto. Never use Arial.")?.value
        #expect(model.rowErrors[fixture.learning.id] == "Write the rule as one sentence on one line, in at most 200 characters.")
        let kept = try #require(model.learnings.first)
        #expect(kept.state == .approving && kept.rule == fixture.learning.rule && !model.isInterrupted(kept))

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        await model.approve(fixture.learning.id, draft: fixture.learning.rule)?.value
        #expect(await connector.requests.count == 1)
        #expect(model.learnings.first?.state == .approved && model.rowErrors[fixture.learning.id] == nil)
        #expect(try skills.history("music-bed").count == 1)
    }

    @Test func anAllowedKeyCoversOnlyItsAgentSoAChangedPathAsksAgainEverywhere() async throws {
        let done: JSONValue = .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)])
        let connector = ScriptedConnector(authMethod: CLISignIn.apiKey.rawValue, replies: [done])
        let fixture = try fixture(authMethod: CLISignIn.apiKey.rawValue, connector: connector)
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        fixture.app.set("llm.connector", .string(connector.id.rawValue))
        // The chat runs on the learning's own model, so one Allow covers both (#112).
        fixture.app.set("llm.model.claude-code", .string(fixture.learning.model))
        let chat = fixture.chat
        await chat.send("Tighten the open clip")
        guard case .approvalRequired(let approval) = chat.status else { Issue.record("Expected key approval, got \(chat.status) \(chat.disabledReason ?? "-")"); return }
        await chat.respond(approval, allow: true)
        await chat.waitUntilIdle()
        let turn = try #require(chat.turns.last { $0.request.text == "Tighten the open clip" })
        // Allowed for Claude Code at its path: a learning and a skill draft on it need no new approval.
        #expect(fixture.app.learnings.approveReason(fixture.learning) == nil)
        #expect(chat.skillDraftReason(for: turn) != AgentSkillDraft.keyApprovalReason)

        // Idle, the CLI path changes in Settings: that's another agent, so the chat, a learning and a skill draft ask again.
        fixture.app.set("llm.cliPath.claude-code", .string("/opt/other/claude"))
        fixture.app.knownCLIAuthMethods["claude-code:/opt/other/claude"] = CLISignIn.apiKey.rawValue
        #expect(fixture.app.learnings.approveReason(fixture.learning) == AgentSkillDraft.keyApprovalReason)
        #expect(chat.skillDraftReason(for: turn) == AgentSkillDraft.keyApprovalReason)
        await chat.send("Trim the pause")
        guard case .approvalRequired = chat.status else { Issue.record("Expected key approval again"); return }
        #expect(await connector.requests.count == 1)
    }

    @Test func aPricedDraftOrLearningFromAnotherModelsTurnAsksForThatModelAndSendsNothing() async throws {
        let done: JSONValue = .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)])
        let connector = ScriptedConnector(authMethod: CLISignIn.apiKey.rawValue, replies: [done])
        // The learning and the saved turn t1 ran on model X ("default"); the chat now runs on Y.
        let fixture = try fixture(authMethod: CLISignIn.apiKey.rawValue, connector: connector, model: "default")
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        fixture.app.set("llm.connector", .string(connector.id.rawValue))
        fixture.app.set("llm.model.claude-code", .string("model-y"))
        let chat = fixture.chat
        await chat.send("Tighten the open clip")
        guard case .approvalRequired(let approval) = chat.status else { Issue.record("Expected key approval, got \(chat.status)"); return }
        await chat.respond(approval, allow: true)
        await chat.waitUntilIdle()
        #expect(chat.keyApproved(chat.requestBinding(for: connector.id.rawValue, model: "model-y")))
        let onX = try #require(chat.turns.first { $0.id == "t1" })
        #expect(onX.model == "default")

        // Allow was for Y (#112). A learning or a skill draft from an X turn sends to X, so each asks for X's approval first.
        #expect(fixture.app.learnings.approveReason(fixture.learning) == AgentSkillDraft.keyApprovalReason)
        #expect(chat.skillDraftReason(for: onX) == AgentSkillDraft.keyApprovalReason)
        #expect(fixture.app.learnings.approve(fixture.learning) == nil)
        #expect(chat.prepareSkillDraft(onX) == nil)
        // The Core's own guard: a quote for X never goes out on Y's approval.
        let quote = try await AgentSkillDraft.prepare(onX, shared: try SharedResources.locate(), connector: connector,
                                                      binding: chat.requestBinding(for: onX.connector, model: onX.model))
        #expect(quote.maximumUSD != nil && !chat.keyApproved(quote))
        let refused = await #expect(throws: SkillEditorStore.EditError.self) { _ = try await chat.sendEdit(quote, dispatch: .init()) }
        #expect(refused?.message == AgentSkillDraft.keyApprovalReason)
        #expect(await connector.requests.count == 1)
    }

    /// One recorded model per request, so a test can say which binding a send went to.
    private actor Models { var sent: [String] = []; func add(_ model: String) { sent.append(model) } }

    @Test(.timeLimit(.minutes(5)), arguments: [false, true])
    func pricedSkillSurvivesLeave(switching: Bool) async throws {
        struct Replay: Decodable { let recipe: String }
        let shared = try SharedResources.locate()
        let replay = try JSONDecoder().decode(Replay.self, from: Data(contentsOf: shared.root.appending(path: "fixtures/agent-chat/replays/save-as-skill.json")))
        let handedOff = Mutex(false)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let connector = ScriptedConnector(id: .anthropic, script: [
            { _, model in RawCompletion(object: .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)]), model: model, stop: .complete) },
            { request, model in
                guard request.skillDraftDispatch?.beginSend() == true else { throw CancellationError() }
                handedOff.withLock { $0 = true }
                for await _ in gate.stream { break }
                try Task.checkCancellation()
                request.skillDraftDispatch?.markSent()
                return RawCompletion(object: .object(["markdown": .string(replay.recipe)]), model: model, stop: .complete)
            },
        ])
        let fixture = try fixture(connector: connector, model: "claude-sonnet-5-5")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let chat = fixture.chat, app = fixture.app
        chat.showSkillSettings = {}
        fixture.editor.mediaResolved = true
        fixture.editor.refresh()
        app.set("llm.connector", .string(ConnectorID.anthropic.rawValue))
        app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        await chat.send("Tighten the open clip")
        guard case .approvalRequired(let approval) = chat.status else { Issue.record("Expected key approval"); return }
        await chat.respond(approval, allow: true)
        await chat.waitUntilIdle()
        let turn = try #require(chat.turns.last)
        await chat.prepareSkillDraft(turn)?.value
        let price = try #require(chat.skillDraftQuote?.maximumUSD)
        let before = try #require(chat.capLeft)
        chat.confirmSkillDraft()
        try #require(await TestDeadline.until(timeout: .seconds(10)) { handedOff.withLock { $0 } })
        if switching { fixture.editor.isLeaving = true }
        fixture.editor.close()
        let saved = try ProjectJSON.decode(ProjectJSON.encode(fixture.editor.project))
        gate.continuation.finish()
        try #require(await TestDeadline.until(timeout: .seconds(10)) { !chat.skillDraftBusy })
        let reopened = EditorModel(document: VoxClipDocument(project: saved, demo: true), app: app, preview: DemoPreviewEngine())
        defer { reopened.close() }
        #expect(reopened.videoSpendBudget.remaining == before - price)
        #expect(saved.agentThread?.turns.last?.events.compactMap(AgentChatViewModel.purchaseAmount) == [price])
        #expect(app.skillsSettings.markdown == replay.recipe)
        let settings = SkillsSettingsModel()
        settings.load(SkillEditorStore(shared: shared.root, data: fixture.root))
        #expect(settings.drafts.map(\.markdown) == [replay.recipe])
    }

    @Test func aPricedDraftFromAnotherModelsTurnAllowsThatModelOnItsRowThenPricesAndSendsOnce() async throws {
        struct Replay: Decodable { let recipe: String }
        let shared = try SharedResources.locate()
        let replay = try JSONDecoder().decode(Replay.self, from: Data(contentsOf: shared.root.appending(path: "fixtures/agent-chat/replays/save-as-skill.json")))
        let done: JSONValue = .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)])
        let models = Models()
        let connector = ScriptedConnector(authMethod: CLISignIn.apiKey.rawValue, script: [
            { _, model in await models.add(model); return RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in await models.add(model); return RawCompletion(object: .object(["markdown": .string(replay.recipe)]), model: model, stop: .complete) },
        ])
        let fixture = try fixture(authMethod: CLISignIn.apiKey.rawValue, connector: connector, model: "default")
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        fixture.app.set("llm.connector", .string(connector.id.rawValue))
        fixture.app.set("llm.model.claude-code", .string("model-y"))
        let chat = fixture.chat
        chat.showSkillSettings = {}
        await chat.send("Tighten the open clip")
        guard case .approvalRequired(let approval) = chat.status else { Issue.record("Expected key approval, got \(chat.status)"); return }
        await chat.respond(approval, allow: true)
        await chat.waitUntilIdle()
        let onX = try #require(chat.turns.first { $0.id == "t1" })

        // Allow was for Y. The X turn's row offers Allow for X itself (#112), then the price, then one send to X.
        guard case .needsApproval(let binding) = chat.pricedBinding(for: onX.connector, model: onX.model) else {
            Issue.record("Expected X to need its own approval"); return
        }
        #expect(binding.model == "default")
        #expect(chat.prepareSkillDraft(onX) == nil)
        #expect(chat.allowPriced(try #require(chat.skillDraftOffer(for: onX)), row: onX.id))
        #expect(chat.pricedBinding(for: onX.connector, model: onX.model) == .ready(binding))
        #expect(chat.skillDraftReason(for: onX) == nil)
        await chat.prepareSkillDraft(onX)?.value
        let quote = try #require(chat.skillDraftQuote)
        #expect(quote.maximumUSD != nil && quote.binding == binding)
        chat.confirmSkillDraft()
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await models.sent.count == 2 && !chat.skillDraftBusy })
        #expect(await models.sent == ["model-y", "default"])
    }

    @Test func aCheckThatFoundTheKeyLetsTheLearningsAllowLeadToItsPrice() async throws {
        let connector = ScriptedConnector(authMethod: CLISignIn.apiKey.rawValue, replies: [])
        let fixture = try fixture(authMethod: CLISignIn.apiKey.rawValue, connector: connector, model: "default")
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        fixture.app.set("llm.connector", .string(connector.id.rawValue))
        // The app's probe couldn't tell how the CLI is signed in.
        fixture.app.knownCLIAuthMethods["claude-code:"] = nil
        let chat = fixture.chat
        let model = fixture.app.learnings
        #expect(model.neededApproval(fixture.learning) == nil && model.approveReason(fixture.learning) != nil)

        // The chat's check finds the key; Not Now. The line's Allow and Approve read that same answer (#112): Allow, then the
        // price.
        await chat.send("Tighten the open clip")
        let approval = try #require(chat.approvalBanner)
        await chat.respond(approval, allow: false)
        let needed = try #require(model.neededApproval(fixture.learning))
        #expect(model.approveReason(fixture.learning) == AgentSkillDraft.keyApprovalReason)
        await model.allow(fixture.learning, offer: needed.offer)
        #expect(model.neededApproval(fixture.learning) == nil && model.approveReason(fixture.learning) == nil)
        await model.approve(fixture.learning)?.value
        #expect(model.quote?.id == fixture.learning.id)
        #expect(await connector.requests.isEmpty)
    }

    @Test func aLearningsAllowGrantsTheOfferItsButtonShowed() async throws {
        let connector = ScriptedConnector(authMethod: CLISignIn.apiKey.rawValue, replies: [])
        let fixture = try fixture(authMethod: CLISignIn.apiKey.rawValue, connector: connector, model: "default")
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        fixture.app.set("llm.connector", .string(connector.id.rawValue))
        let chat = fixture.chat
        let model = fixture.app.learnings
        let shown = try #require(model.neededApproval(fixture.learning))

        // The idle chat changes mode, and the pane refreshes: the line's label is the same, its binding isn't (#112). The button
        // grants only the offer it showed, so nothing is granted and the line shows what it needs now.
        chat.setMode(chat.mode == .claude ? .propose : .claude)
        let refreshed = try #require(model.neededApproval(fixture.learning))
        #expect(refreshed.label == shown.label && refreshed.offer.binding.key != shown.offer.binding.key)
        await model.allow(fixture.learning, offer: shown.offer)
        #expect(!chat.keyApproved(shown.offer.binding) && !chat.keyApproved(refreshed.offer.binding))
        let now = try #require(model.neededApproval(fixture.learning))
        await model.allow(fixture.learning, offer: now.offer)
        #expect(chat.keyApproved(now.offer.binding) && model.neededApproval(fixture.learning) == nil)
    }

    @Test func aPricedLearningFromAnotherModelsTurnAllowsThatModelOnItsLineThenPricesAndSendsOnce() async throws {
        let done: JSONValue = .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)])
        let edit = JSONValue.object(["replace": .array([.object(["old": .string("Lift the bed."), "new": .string("Duck the bed.")])]), "append": .null])
        let models = Models()
        let connector = ScriptedConnector(authMethod: CLISignIn.apiKey.rawValue, script: [
            { _, model in await models.add(model); return RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in await models.add(model); return RawCompletion(object: edit, model: model, stop: .complete) },
        ])
        let fixture = try fixture(authMethod: CLISignIn.apiKey.rawValue, connector: connector, model: "default")
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        fixture.app.set("llm.connector", .string(connector.id.rawValue))
        fixture.app.set("llm.model.claude-code", .string("model-y"))
        let chat = fixture.chat
        await chat.send("Tighten the open clip")
        guard case .approvalRequired(let approval) = chat.status else { Issue.record("Expected key approval, got \(chat.status)"); return }
        await chat.respond(approval, allow: true)
        await chat.waitUntilIdle()

        // The rule's line asks for X itself (#112); after Allow, Approve shows the price, then sends once to X.
        let model = fixture.app.learnings
        #expect(model.approveReason(fixture.learning) == AgentSkillDraft.keyApprovalReason)
        #expect(model.neededApproval(fixture.learning) != nil)
        // Declined, the rule can't be approved from here, so its line offers no Allow; Undo brings it back (#112).
        model.decline(fixture.learning.id)
        let declined = try #require(model.learnings.first { $0.id == fixture.learning.id })
        #expect(declined.state == .declined && model.neededApproval(declined) == nil)
        model.undoDecline(fixture.learning.id)
        let needed = try #require(model.neededApproval(fixture.learning))
        await model.allow(fixture.learning, offer: needed.offer)
        #expect(model.neededApproval(fixture.learning) == nil && model.approveReason(fixture.learning) == nil)
        await model.approve(fixture.learning)?.value
        #expect(model.quote?.id == fixture.learning.id && model.quote?.prepared.binding?.model == "default")
        await model.confirmQuote()?.value
        #expect(await models.sent == ["model-y", "default"])
    }

    @Test func aPricedLearningWhoseProjectIsClosedSaysToOpenItAndStoresNoQuote() async throws {
        let fixture = try fixture(authMethod: CLISignIn.apiKey.rawValue)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.editor.close()
        let model = fixture.app.learnings
        #expect(model.approveReason(fixture.learning) == LearningsModel.openProjectReason)
        #expect(model.approve(fixture.learning) == nil)
        #expect(model.quote == nil && model.neededApproval(fixture.learning) == nil)
    }

    @Test func aDraftOrLearningOnAConnectorNoLongerOfferedSaysItIsUnavailable() async throws {
        let fixture = try fixture(authMethod: CLISignIn.apiKey.rawValue, model: "default")
        defer { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }
        var gone = fixture.learning
        gone.connector = "retired-agent"
        let chat = fixture.chat
        #expect(chat.pricedBinding(for: "retired-agent", model: "default") == .unavailable("retired-agent · default isn’t available now."))
        #expect(fixture.app.learnings.approveReason(gone) == "The connector that offered this rule is unavailable.")
        var turn = try #require(chat.turns.first { $0.id == "t1" })
        turn.connector = "retired-agent"
        #expect(chat.skillDraftReason(for: turn) == "retired-agent · default isn’t available now.")
        #expect(chat.prepareSkillDraft(turn) == nil && chat.skillDraftQuote == nil)
    }

    @Test func approveWithAnAPIKeyNeedsTheProjectAndKeyApproval() throws {
        let fixture = try fixture(authMethod: CLISignIn.apiKey.rawValue)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        #expect(fixture.app.learnings.approveReason(fixture.learning) == AgentSkillDraft.keyApprovalReason)
        #expect(fixture.app.learnings.approve(fixture.learning) == nil)
        fixture.editor.close()
        #expect(fixture.app.learnings.approveReason(fixture.learning) == LearningsModel.openProjectReason)
    }
}

private actor LearningEditReplayConnector: LLMConnector {
    nonisolated let id = ConnectorID.claudeCode
    private var edits: [JSONValue]
    init(edits: [JSONValue]) { self.edits = edits }
    func status() async -> ConnectorStatus { .ready }
    func knownCLIAuthMethod() async -> String? { "claude.ai" }
    func models(refresh: Bool) async throws -> [LLMModel] { [] }
    func contextTokens(model: String) async -> Int? { nil }
    func send(_ request: LLMRequest, model: String) async throws -> RawCompletion {
        #expect(request.tag == "learn-into-skill-v1")
        guard !edits.isEmpty else { throw LLMError.invalidOutput(reason: "No scripted edit left.") }
        return RawCompletion(object: edits.removeFirst(), model: model, stop: .complete)
    }
}

private struct LearningTestKeys: ProviderKeyStore {
    func hasKey(for provider: String) async -> Bool { false }
    func save(_ value: String, for provider: String) async throws { throw SecretError.disabled }
}

/// Holds the Approve request until the test releases it, as a connector still thinking does.
private actor GatedLearningConnector: LLMConnector {
    nonisolated let id = ConnectorID.claudeCode
    private let edit: JSONValue
    private var sent = 0
    private var arrived: CheckedContinuation<Void, Never>?
    private var waiting: CheckedContinuation<Void, Never>?
    init(edit: JSONValue) { self.edit = edit }
    func status() async -> ConnectorStatus { .ready }
    func knownCLIAuthMethod() async -> String? { "claude.ai" }
    func models(refresh: Bool) async throws -> [LLMModel] { [] }
    func contextTokens(model: String) async -> Int? { nil }
    func send(_ request: LLMRequest, model: String) async throws -> RawCompletion {
        sent += 1
        arrived?.resume()
        arrived = nil
        await withCheckedContinuation { waiting = $0 }
        return RawCompletion(object: edit, model: model, stop: .complete)
    }
    func waitForRequest() async {
        guard sent == 0 else { return }
        await withCheckedContinuation { arrived = $0 }
    }
    func release() {
        waiting?.resume()
        waiting = nil
    }
}
