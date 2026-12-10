import Foundation
import Testing
import VoxClipCore
@testable import VoxClip

@MainActor struct SkillsSettingsTests {
    @Test func saveAsSkillOpensAnUnsavedRecipeOnlyForAFinishedTurn() async throws {
        struct Replay: Decodable { let message: String; let reply: String; let recipe: String }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let shared = try SharedResources.locate()
        let replay = try JSONDecoder().decode(Replay.self, from: Data(contentsOf: shared.root.appending(path: "fixtures/agent-chat/replays/save-as-skill.json")))
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        app.connectorOverride = { _ in SkillDraftReplayConnector(markdown: replay.recipe) }
        let project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appending(path: "fixtures/projects/clip-from-long-take.voxclip")))
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        defer { editor.close() }
        let chat = editor.agentChat
        var settingsOpened = false
        chat.showSkillSettings = { settingsOpened = true }
        var turn = AgentTurn(id: "save-test", createdAt: Date(timeIntervalSince1970: 0), request: .init(text: replay.message),
                             connector: ConnectorID.claudeCode.rawValue, model: "fixture", summary: replay.reply)
        #expect(chat.skillDraftReason(for: turn) != nil)
        #expect(chat.prepareSkillDraft(turn) == nil)
        #expect(!settingsOpened)
        turn.state = .pending
        turn.completedAt = turn.createdAt
        #expect(chat.skillDraftReason(for: turn) == nil)
        let task = try #require(chat.prepareSkillDraft(turn))
        await task.value
        #expect(settingsOpened && app.skillsSettings.hasUnsaved)
        #expect(app.skillsSettings.markdown == replay.recipe)
        #expect(app.skillsSettings.selected == nil)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "skills").path))
        let viewFile = shared.root.deletingLastPathComponent().appending(path: "apps/macos/Sources/VoxClip/AgentChatView.swift")
        let view = try String(contentsOf: viewFile, encoding: .utf8)
        #expect(view.contains("ChatAction(title: \"Save as skill\", reason: chat.skillDraftReason(for: turn)) { chat.prepareSkillDraft(turn) }"))
    }

    @Test func keepsAnEditWhenStartingAnotherDraft() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SkillEditorStore(shared: root.appending(path: "shared"), data: root.appending(path: "data"))
        let name = try store.save(SkillEditorStore.template, creating: true)
        let model = SkillsSettingsModel()
        model.load(store)
        model.open(name)
        model.markdown += "Keep this edit."
        model.openDraft(SkillEditorStore.template + "Keep this draft too.")
        model.open(name)
        #expect(model.markdown.hasSuffix("Keep this edit."))
        #expect(model.isUnsaved(name))
        let draft = try #require(model.drafts.first)
        model.reopenDraft(draft.id)
        #expect(model.markdown.hasSuffix("Keep this draft too."))
        model.discardCurrentDraft()
        #expect(!model.isEditing && model.drafts.isEmpty && model.isUnsaved(name))
    }

    @Test func reviewsEditsAndUpdatesThePicker() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SkillEditorStore(shared: root.appending(path: "shared"), data: root.appending(path: "data"))
        let model = SkillsSettingsModel()
        model.load(store)
        model.openDraft(SkillEditorStore.template)
        #expect(store.library().entries.isEmpty)
        model.save()
        let entry = try #require(model.matches.first)
        model.search = "no-match"
        #expect(model.matches.isEmpty)
        model.search = "describe"
        #expect(model.matches.first?.name == entry.name)
        model.setPreference(entry, enabled: true, starred: true)
        #expect(store.library().matching("").first?.preference.starred == true)
        model.setPreference(entry, enabled: false, starred: true)
        #expect(store.library().matching("").isEmpty)
        model.markdown = "Invalid"
        model.save()
        #expect(model.error == "This skill has an invalid header.")
        #expect(store.library().entries.first?.markdown == SkillEditorStore.template)
    }

    @Test func restoresAndResetsAnInlineEdit() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let shared = root.appending(path: "shared")
        let file = shared.appending(path: "skills/my-skill/SKILL.md")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SkillEditorStore.template.write(to: file, atomically: true, encoding: .utf8)
        let store = SkillEditorStore(shared: shared, data: root.appending(path: "data"))
        let model = SkillsSettingsModel()
        model.load(store)
        model.open("my-skill")
        model.markdown += "\nKeep the closing beat."
        model.save()
        #expect(model.entry?.isOverride == true)
        model.restore(try #require(model.versions.first?.number))
        #expect(model.markdown == SkillEditorStore.template)
        #expect(model.versions.count == 2)
        model.reset()
        #expect(model.entry?.isOverride == false)
        #expect(model.versions.count == 3)
    }
}

private struct SkillDraftReplayConnector: LLMConnector {
    let id = ConnectorID.claudeCode
    let markdown: String
    func status() async -> ConnectorStatus { .ready }
    func knownCLIAuthMethod() async -> String? { "claude.ai" }
    func models(refresh: Bool) async throws -> [LLMModel] { [] }
    func contextTokens(model: String) async -> Int? { nil }
    func send(_ request: LLMRequest, model: String) async throws -> RawCompletion {
        RawCompletion(object: .object(["markdown": .string(markdown)]), model: model, stop: .complete)
    }
}
