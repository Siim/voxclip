import AppKit
import Foundation
import SwiftUI
import Testing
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

    private func fixture(authMethod: String = CLISignIn.plan.rawValue, edits: [JSONValue] = []) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let shared = try SharedResources.locate()
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        let connector = LearningEditReplayConnector(edits: edits)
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
        let learning = try LearningsStore(data: root).add(offer, projectId: project.id, turnId: "t1", connector: ConnectorID.claudeCode.rawValue,
                                                          model: "fixture", at: Date())
        app.learnings.reload()
        return Fixture(root: root, app: app, editor: editor, learning: learning)
    }

    private func render(_ app: AppModel) {
        let host = NSHostingView(rootView: SettingsView().environment(app))
        host.frame = NSRect(x: 0, y: 0, width: 700, height: 560)
        host.layoutSubtreeIfNeeded()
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
        render(fixture.app)
    }

    @Test func approveWithAnAPIKeyNeedsTheProjectAndKeyApproval() throws {
        let fixture = try fixture(authMethod: CLISignIn.apiKey.rawValue)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        #expect(fixture.app.learnings.approveReason(fixture.learning) == AgentSkillDraft.keyApprovalReason)
        #expect(fixture.app.learnings.approve(fixture.learning) == nil)
        fixture.editor.close()
        #expect(fixture.app.learnings.approveReason(fixture.learning) == "Open the project this rule came from to approve it with an API key.")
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
