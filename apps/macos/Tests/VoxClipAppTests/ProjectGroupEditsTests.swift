import Foundation
import Testing
import VoxClipCore
@testable import VoxClip

/// Editing manual groups in the Library view (design.md §3.4, #150 package 2), against the table the Windows tests read too:
/// the header's context menu, name checks, delete and move with an inline Undo, and what a drop does and says.
@MainActor @Suite("Project group edits") struct ProjectGroupEditsTests {
    private struct Vector: Decodable {
        struct MenuItem: Decodable { let title: String; let enabled: Bool; let reason: String? }
        struct Menu: Decodable { let name: String; let group: String; let expect: [MenuItem] }
        struct Name: Decodable { let name: String; let input: String; let excluding: String?; let expect: String? }
        struct Edit: Decodable { let name: String; let kind: String; let group: String; let by: Int; let order: [String]; let undo: String }
        struct DropExpect: Decodable { let label: String; let glyph: String?; let changes: Bool; let notice: String? }
        struct Drop: Decodable { let name: String; let project: ShelfReference; let title: String; let source: String?; let target: String?; let expect: DropExpect }
        let schema: String
        let groups: JSONValue
        let collisions: JSONValue
        let menus: [Menu]
        let names: [Name]
        let edits: [Edit]
        let drops: [Drop]
    }

    private func vector() throws -> Vector {
        let url = try SharedResources.locate().root.appendingPathComponent("fixtures/project-groups/group-edits.json")
        return try JSONDecoder().decode(Vector.self, from: Data(contentsOf: url))
    }

    private func makeApp() -> AppModel { AppModel(settingsStore: InMemoryTestSettings()) }

    @Test func theHeaderMenuAndNamesFollowTheSharedTable() throws {
        let vector = try vector()
        #expect(vector.schema == "voxclip-project-group-edits/1")
        let groups = ProjectGroups(vector.groups)
        for menu in vector.menus {
            let items = groups.headerMenu(for: menu.group)
            #expect(items.map(\.title) == menu.expect.map(\.title), "\(menu.name)")
            #expect(items.map(\.enabled) == menu.expect.map(\.enabled), "\(menu.name)")
            #expect(items.map(\.reason) == menu.expect.map(\.reason), "\(menu.name)")
        }
        for name in vector.names {
            #expect(groups.validName(name.input, excluding: name.excluding) == name.expect, "\(name.name)")
        }
    }

    @Test func deleteAndMoveShowAnInlineUndo() throws {
        let vector = try vector()
        let original = ProjectGroups(vector.groups)
        for edit in vector.edits {
            let app = makeApp()
            app.projectGroups = original
            let shell = app.shell
            if edit.kind == "delete" { shell.deleteGroup(edit.group) } else { shell.moveGroup(edit.group, by: edit.by) }
            #expect(app.projectGroups.entries.map(\.id) == edit.order, "\(edit.name)")
            #expect(shell.groupNotice?.text == edit.undo, "\(edit.name)")
            #expect(shell.groupNotice?.canUndo == true, "\(edit.name)")
            // Projects and Recent are untouched: every remaining group keeps its members.
            for group in app.projectGroups.entries {
                #expect(group.projects == original.entries.first { $0.id == group.id }?.projects, "\(edit.name)")
            }
            shell.undoGroupEdit()
            #expect(app.projectGroups == original, "\(edit.name)")
            #expect(shell.groupNotice == nil, "\(edit.name)")
        }
    }

    @Test func theUndoLineGoesAwayOnTheNextChange() throws {
        let app = makeApp()
        app.projectGroups = ProjectGroups(try vector().groups)
        app.shell.deleteGroup("g2")
        #expect(app.shell.groupNotice != nil)
        app.shell.editGroups { $0.create("Night walks") != nil }
        #expect(app.shell.groupNotice == nil)
    }

    @Test func duplicateDropDoesNotReplaceUndoOrRestartItsDeadline() throws {
        let app = makeApp()
        let original = ProjectGroups(try vector().groups)
        app.projectGroups = original
        app.shell.deleteGroup("g2")
        let notice = try #require(app.shell.groupNotice)
        let drag = ProjectGroupDrag(project: .init(id: "a", path: "/p/a.voxclip"), groupID: "g1")
        #expect(!app.shell.drop([drag], title: "A", on: "g1"))
        #expect(app.shell.groupNotice?.id == notice.id)
        app.shell.undoGroupEdit()
        #expect(app.projectGroups == original)
    }

    @Test func undoCannotOverwriteAnotherWindow() throws {
        let app = makeApp()
        app.projectGroups = ProjectGroups(try vector().groups)
        app.shell.deleteGroup("g2")
        var external = app.projectGroups
        _ = external.create("Another window")
        app.projectGroups = external
        #expect(app.shell.groupNotice == nil)
        app.shell.undoGroupEdit()
        #expect(app.projectGroups == external)
    }

    @Test func automaticPathRepairRebasesUndo() throws {
        let app = makeApp()
        app.projectGroups = ProjectGroups(try vector().groups)
        app.shell.deleteGroup("g2")
        app.shell.repairGroupPaths { $0.repairMembers { $0.id == "a" ? "/new/a.voxclip" : nil } }
        #expect(app.shell.groupNotice?.canUndo == true)
        app.shell.undoGroupEdit()
        #expect(app.projectGroups.entries.map(\.id) == ["g1", "g2", "g3"])
        #expect(app.projectGroups.entries.first?.projects.first?.path == "/new/a.voxclip")
    }

    @Test func changingEditingModeClosesRename() throws {
        let app = makeApp()
        app.projectGroups = ProjectGroups(try vector().groups)
        app.shell.beginRenamingGroup("g2")
        app.shell.beginCreatingGroup()
        #expect(app.shell.renamingGroup == nil)
        app.shell.beginRenamingGroup("g2")
        app.shell.deleteGroup("g2")
        #expect(app.shell.renamingGroup == nil)
    }

    @Test func dropsFollowTheSharedTable() throws {
        let vector = try vector()
        let original = ProjectGroups(vector.groups)
        for drop in vector.drops {
            let outcome = original.dropOutcome(drop.project, title: drop.title, source: drop.source, target: drop.target)
            #expect(outcome.label == drop.expect.label, "\(drop.name)")
            #expect(outcome.glyph == drop.expect.glyph, "\(drop.name)")
            #expect(outcome.changes == drop.expect.changes, "\(drop.name)")
            #expect(outcome.notice == drop.expect.notice, "\(drop.name)")
            // Doing the drop changes the groups only when the outcome says so, and says why when it doesn't.
            let app = makeApp()
            app.projectGroups = original
            let item = ProjectGroupDrag(project: drop.project, groupID: drop.source)
            let changed = app.shell.drop([item], title: drop.title, on: drop.target)
            #expect(changed == drop.expect.changes, "\(drop.name)")
            #expect((app.projectGroups != original) == drop.expect.changes, "\(drop.name)")
            #expect(app.shell.groupNotice?.text == drop.expect.notice, "\(drop.name)")
            if drop.target == nil, let source = drop.source {
                // The remove target takes the project out of its source group only.
                #expect(app.projectGroups.entries.first { $0.id == source }?.projects.contains { $0.id == drop.project.id } == false, "\(drop.name)")
            }
        }
    }

    @Test func duplicateGroupIDsSurviveAnUnrelatedEdit() throws {
        let stored = try vector().collisions
        var groups = ProjectGroups(stored)
        #expect(groups.entries.map(\.id) == ["g1", "g1-3", "g1-2"])
        let created = groups.create("Other")
        #expect(created != nil)
        let saved = ProjectGroups(groups.value).entries
        #expect(saved.map(\.name) == ["Field recordings", "Copy", "Reserved", "Other"])
        #expect(saved.map { $0.projects.map(\.id) } == [["a"], ["b"], [], []])
        #expect(Array(saved.prefix(3)) == ProjectGroups(stored).entries)
    }
}
