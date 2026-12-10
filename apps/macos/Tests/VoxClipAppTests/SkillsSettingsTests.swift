import Foundation
import Testing
import VoxClipCore
@testable import VoxClip

@MainActor struct SkillsSettingsTests {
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
