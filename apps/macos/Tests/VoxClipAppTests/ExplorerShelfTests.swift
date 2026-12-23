import AppKit
import Foundation
import SwiftUI
import Testing
@testable import VoxClipCore
@testable import VoxClip

/// The Projects panel's Library view (design.md §3.4, issue #150): expansion kept per stable ID in local
/// settings, Recent by file and members by project, rows that say in words why a project can't open, and the Home panel without
/// the permanent group chrome. Synthetic paths and names only.
@Suite("Projects panel Library view", .offlineFixtures)
@MainActor struct ExplorerShelfTests {
    @Test func pendingAndHiddenReferencesAreNotFirstRun() async throws {
        let app = makeApp()
        let missing = url("Unreachable")
        let cache = app.recentProjects
        cache.shelfExtras = [missing, missing]
        cache.refresh([])
        #expect(cache.libraryState == "checking")
        try await waitUntil { cache.libraryState == "recovery" }
        #expect(cache.fileState(missing) == .projectMissing)
        #expect(app.recent.isEmpty)
        cache.shelfExtras = []
        cache.refresh([])
        #expect(cache.libraryState == "firstRun")
    }
    private func makeApp() -> AppModel { AppModel(settingsStore: InMemoryTestSettings()) }
    private func url(_ name: String) -> URL { URL(fileURLWithPath: "/shelf-tests/\(name).voxclip") }

    @Test func expansionIsKeptPerStableIDForEveryPanel() {
        let app = makeApp()
        let shell = app.shell
        #expect(shell.explorerExpanded(.groups) && !shell.explorerExpanded(.history))
        #expect(!shell.shelfGroupExpanded("g1") && shell.shelfHistoryExpanded("week"))
        shell.setShelfGroupExpanded("g1", true)
        shell.setShelfHistoryExpanded("week", false)
        #expect(app.settings.values["ui.explorer.group.g1"] == .bool(true))
        #expect(app.settings.values["ui.explorer.history.week"] == .bool(false))
        // The overlay and a second window read the same local setting.
        let overlay = WorkspaceShell(app: app)
        #expect(overlay.shelfGroupExpanded("g1") && !overlay.shelfHistoryExpanded("week"))
        #expect(ExplorerSection.groups.title == "Groups" && ExplorerSection.history.title == "Import history")
    }

    @Test func recentIsNeverThinnedByGroups() throws {
        let app = makeApp()
        let shell = app.shell
        let urls = ["a", "b", "c"].map(url)
        app.recent = urls
        var groups = ProjectGroups(nil)
        let created = groups.create("Field recordings")
        let field = try #require(created)
        _ = groups.add(.init(id: "b", path: urls[1].path), to: field)
        app.projectGroups = groups
        var projection = shell.shelfProjection()
        #expect(projection.recent.compactMap(\.path) == urls.map(\.path))
        #expect(projection.groups.map(\.count) == [1] && projection.groups.first?.rows.isEmpty == true)
        shell.setShelfGroupExpanded(field, true)
        projection = shell.shelfProjection()
        #expect(projection.recent.compactMap(\.path) == urls.map(\.path))
        #expect(projection.groups.first?.rows.compactMap(\.path) == [urls[1].path])
        // A collapsed Groups header hides its groups and takes nothing out of Recent.
        shell.setExplorerExpanded(.groups, false)
        #expect(shell.shelfProjection().recent.count == 3)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(25)) }
    }

    private func fixtureProject() throws -> Project {
        try JSONProjectStore.decode(Data(contentsOf: SharedResources.locate().root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
    }

    @Test func warningRowsSpeakTheirWordsFirst() async throws {
        let app = makeApp()
        let shell = app.shell
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("shelf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let broken = folder.appendingPathComponent("Broken take.voxclip")
        try Data("not a project".utf8).write(to: broken)
        let gone = folder.appendingPathComponent("Gone take.voxclip")
        app.recentProjects.refresh([gone, broken])
        try await waitUntil { app.recentProjects.fileState(gone) != nil && app.recentProjects.fileState(broken) != nil }
        #expect(shell.shelfRow(.init(id: "gone", path: folder.appendingPathComponent("Gone take.voxclip").path)).spokenLabel == "Gone take, project missing")
        #expect(shell.shelfRow(.init(id: "broken", path: broken.path)).spokenLabel == "Broken take, can't read project")
        #expect(shell.shelfRow(.init(id: "draft", path: nil)).spokenLabel == "Untitled project, unsaved project, unavailable")
        // A Recent whose project doesn't decode speaks its warning, not "loading".
        app.recent = [broken]
        app.recentProjects.refresh(app.recent)
        try await waitUntil { app.recentProjects.fileState(broken) != nil }
        #expect(shell.shelfRow(url: broken).spokenLabel == "Broken take, can't read project")
    }

    @Test func aRecentWhoseFileGoesAwaySaysSoAndRecovers() async throws {
        let app = makeApp()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("shelf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Small Hours.voxclip")
        let data = try JSONProjectStore.encode(fixtureProject())
        try data.write(to: file)
        app.recent = [file]
        let recents = app.recentProjects
        recents.refresh(app.recent)
        try await waitUntil { recents.items[file] != nil }
        try FileManager.default.removeItem(at: file)
        try await waitUntil { recents.fileState(file) == .projectMissing }
        #expect(recents.fileState(file) == .projectMissing)
        #expect(app.shell.shelfRow(url: file).line == ShelfLine(kind: .warning, text: "Project missing"))
        try data.write(to: file)
        try await waitUntil { recents.fileState(file) != .projectMissing && recents.fileState(file) != nil }
        #expect(recents.fileState(file) != .projectMissing && recents.fileState(file) != nil)
    }

    @Test func locateVerifiesAndRepairsWithoutOpening() async throws {
        let app = makeApp()
        let shell = app.shell
        let project = try fixtureProject()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { app.recentProjects.cancel(); try? FileManager.default.removeItem(at: folder) }
        let old = folder.appendingPathComponent("old.voxclip")
        let copy = folder.appendingPathComponent("copy.voxclip")
        let found = folder.appendingPathComponent("found.voxclip")
        let bytes = try JSONProjectStore.encode(project)
        try bytes.write(to: copy)
        try bytes.write(to: found)
        let reference = ShelfReference(id: project.id, path: old.path)
        var groups = ProjectGroups(nil)
        for name in ["Field recordings", "Studio diary"] {
            let created = groups.create(name)
            let group = try #require(created)
            _ = groups.add(reference, to: group)
        }
        app.projectGroups = groups
        app.recent = [copy, old]
        let record = ProjectGroups.Imported(reference: reference, created: Date(timeIntervalSince1970: 123), folder: folder.path)
        app.set(ProjectGroups.importsKey, ProjectGroups.encodeImports([record]))
        app.recentProjects.refresh(app.recent)
        try await waitUntil { app.recentProjects.fileState(old) == .projectMissing && app.recentProjects.items[copy] != nil }
        // Both groups follow the verified copy in Recent; Recent and the import record still name the missing file.
        groups = app.projectGroups
        #expect(groups.entries.flatMap(\.projects).map(\.path) == [copy.path, copy.path])
        let row = shell.shelfRow(url: old)
        _ = shell.invokeShelf(.recent(old))
        #expect(shell.repairID == shell.recentIdentifier(old))
        await shell.recover(row, source: "recent", candidate: found)
        #expect(app.recent == [copy, found])
        #expect(app.projectGroups.entries.flatMap(\.projects).map(\.path) == [found.path, found.path])
        #expect(app.projectImports.first?.reference.path == found.path && shell.document == nil)
        await shell.undoRecovery()
        #expect(app.recent == [copy, old] && app.projectGroups == groups && app.projectImports == [record])
        #expect(try Data(contentsOf: found) == bytes)
    }

    #if DEBUG
    @Test func activityUsesLiveJobsWithoutSavingThem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        let project = try fixtureProject()
        let document = VoxClipDocument(project: project, demo: false)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("activity-\(UUID()).voxclip")
        let bytes = try ProjectJSON.encoder().encode(project)
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        document.fileURL = file
        let shell = app.shell
        #expect(shell.projectsView == .library)
        shell.projectsView = .activity
        #expect(WorkspaceShell(app: app).projectsView == .activity)
        await shell.attachForTesting(document, selection: .fullTake, preview: nil)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        #expect(app.projectSummaries.projects[project.id]?.lastOpenedAt != nil)
        editor.mediaResolved = true
        editor.mediaUnreadable = false
        let previousChat = editor.existingAgentChat
        editor.exporting = true
        #expect(shell.activityLanes.first?.kind == .inProgress)
        editor.recordSummary()
        #expect(app.projectSummaries.projects[project.id]?.lastExportState != .unfinished)
        editor.exporting = false
        editor.recordSummary(export: .failed)
        #expect(shell.activityLanes.first?.kind == .needsYou)
        editor.recordSummary(export: .succeeded)
        #expect(shell.activityLanes.first?.kind == .ready)
        #expect(editor.existingAgentChat === previousChat)
        await app.summaryWrite?.value
        let persisted = try await ProjectSummaryFile(dataDirectory: root).load()
        #expect(persisted.projects[project.id]?.lastExportState == .succeeded)
        #expect(persisted.projects[project.id]?.lastOpenedAt != nil)
        let opened = try #require(app.projectSummaries.projects[project.id]?.lastOpenedAt)
        _ = await shell.openProject(at: file)
        #expect((app.projectSummaries.projects[project.id]?.lastOpenedAt ?? .distantPast) > opened)
        document.versionForTesting = true
        editor.recordSummary(transcription: .failed)
        #expect(app.projectSummaries.projects[project.id]?.lastTranscriptionState != .failed)
        document.versionForTesting = false
        let demo = VoxClipDocument(project: project, demo: true)
        demo.fileURL = file
        let demoEditor = EditorModel(document: demo, app: app, preview: nil)
        demoEditor.recordSummary(export: .failed)
        #expect(app.projectSummaries.projects[project.id]?.lastExportState == .succeeded)
        demoEditor.close()
        await app.summaryWrite?.value
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func theOpenMemberRowCancelsItsTranscription() async throws {
        let app = makeApp()
        let project = try fixtureProject()
        let document = VoxClipDocument(project: project, demo: false)
        document.fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("open-\(UUID().uuidString).voxclip")
        await app.shell.attachForTesting(document, selection: .fullTake, preview: nil)
        let editor = try #require(app.shell.editor)
        defer { editor.close() }
        let reference = ShelfReference(id: project.id, path: document.fileURL?.path)
        func cancel() -> String? {
            let row = app.shell.shelfRow(reference)
            let host = NSHostingView(rootView: ProjectShelfRow(row: row, shell: app.shell, emphasized: false, scope: "group.g1", groupID: "g1").environment(app).frame(width: 224))
            host.frame = NSRect(x: 0, y: 0, width: 224, height: 40)
            host.layoutSubtreeIfNeeded()
            return DebugRightColumn.texts(in: host)["explorer.row.group.g1.\(project.id).cancel"]
        }
        #expect(app.shell.shelfRow(reference).isOpen)
        #expect(cancel() == nil)
        editor.progress = "Transcribing"
        #expect(cancel() == "Cancel")
        editor.progress = nil
    }
    #endif

    #if DEBUG
    @Test func twoRecentFilesWithOneProjectIDBothShow() async throws {
        // Duplicate and Save As keep the project ID: Recent is keyed by file, and only the open file leaves it.
        let app = makeApp()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("shelf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = try fixtureProject()
        let data = try JSONProjectStore.encode(project)
        let original = folder.appendingPathComponent("Small Hours.voxclip"), copy = folder.appendingPathComponent("Small Hours copy.voxclip")
        try data.write(to: original)
        try data.write(to: copy)
        app.recent = [original, copy]
        app.recentProjects.refresh(app.recent)
        try await waitUntil { app.recentProjects.items[original] != nil && app.recentProjects.items[copy] != nil }
        #expect(app.shell.shelfRecentRowURLs(app.shell.shelfProjection()) == [original, copy])
        let panel = Panel(app.shell)
        defer { panel.close() }
        for order in [[original, copy], [copy, original]] {
            app.recent = order
            await panel.settle(until: "explorer.row.recent.\(order.last!.path)")
            for file in order {
                #expect(panel.texts["explorer.row.recent.\(file.path)"] != nil)
                #expect(app.shell.groupReference(for: file).id == project.id)
            }
        }
        let document = VoxClipDocument(project: project, demo: false)
        document.fileURL = copy
        await app.shell.attachForTesting(document, selection: .fullTake, preview: nil)
        defer { app.shell.editor?.close() }
        #expect(app.shell.document?.fileURL == copy)
        #expect(app.shell.shelfRecentRowURLs(app.shell.shelfProjection()) == [original])
    }
    #endif

    @Test func failedRecentRecoversOnlyAnUnambiguousSavedIdentity() throws {
        let app = makeApp()
        let file = url("Absent")
        var groups = ProjectGroups(nil)
        let firstID = groups.create("First"), otherID = groups.create("Other")
        let first = try #require(firstID), other = try #require(otherID)
        _ = groups.add(.init(id: "original", path: file.path), to: first)
        app.projectGroups = groups
        #expect(app.shell.groupReference(for: file).id == "original")
        let project = try fixtureProject()
        app.recordProjectImport(project, at: file, folder: file.deletingLastPathComponent())
        let ambiguous = app.shell.groupReference(for: file)
        let addedAmbiguous = groups.add(ambiguous, to: other)
        #expect(!addedAmbiguous)
        app.projectGroups = ProjectGroups(nil)
        #expect(app.shell.groupReference(for: file).id == project.id)
        let addedUnknown = groups.add(app.shell.groupReference(for: url("Never loaded")), to: other)
        #expect(!addedUnknown)
    }

    @Test func aFailedRecentKeepsItsProjectIDAndIsRechecked() async throws {
        let app = makeApp()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("shelf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Small Hours.voxclip")
        let project = try fixtureProject()
        let data = try JSONProjectStore.encode(project)
        try data.write(to: file)
        app.recent = [file]
        let recents = app.recentProjects
        recents.refresh(app.recent)
        try await waitUntil { recents.items[file] != nil }
        #expect(app.shell.groupReference(for: file).id == project.id)
        try FileManager.default.removeItem(at: file)
        try await waitUntil { recents.refresh(app.recent); return recents.fileState(file) == .projectMissing }
        // Membership actions from the warning row still use the project ID.
        #expect(app.shell.groupReference(for: file).id == project.id)
        // Activation or the panel appearing rechecks failed rows, so a restored file clears its warning.
        try data.write(to: file)
        recents.recheckFailed()
        try await waitUntil { recents.fileState(file) != .projectMissing && recents.fileState(file) != nil }
        #expect(recents.fileState(file) != .projectMissing && recents.fileState(file) != nil)
    }

    @Test func fullTakeSpeaksItsLineFirst() {
        #expect(FullTakeRow.spokenName(line: ShelfLine(kind: .job, text: "Exporting 42%"), transcribed: true, transcribing: false,
                                       duration: "2 minutes", export: "Exporting 42%", aiModified: true)
                == "Full take, exporting 42%, 2 minutes after cuts, AI modified")
        // The warning or job first, then the edited length, export state and AI, from the same line the row shows.
        #expect(FullTakeRow.spokenName(line: ShelfLine(kind: .warning, text: "Can't read video"), transcribed: true, transcribing: false,
                                       duration: "2 minutes", export: "Edited since export", aiModified: true)
                == "Full take, can't read video, 2 minutes after cuts, Edited since export, AI modified")
        #expect(FullTakeRow.spokenName(line: ShelfLine(kind: .job, text: "Transcribing 42%"), transcribed: false, transcribing: true,
                                       duration: "0 seconds", export: nil, aiModified: false) == "Full take, transcribing 42%")
        #expect(FullTakeRow.spokenName(line: ShelfLine(kind: .review, text: "Needs review"), transcribed: true, transcribing: false,
                                       duration: "36 seconds", export: nil, aiModified: false) == "Full take, needs review, 36 seconds after cuts")
        #expect(FullTakeRow.spokenName(line: ShelfLine(kind: .meta, text: "Not transcribed"), transcribed: false, transcribing: false,
                                       duration: "0 seconds", export: nil, aiModified: false) == "Full take, not transcribed")
    }

    @Test func theOpenProjectUsesTheSharedPrecedence() {
        // A video that can't be read beats review and the duration; review beats a running job; a job beats the duration.
        #expect(WorkspaceShell.openProjectLine(media: .unreadable, transcribing: false, fraction: nil, exportPercent: nil, needsReview: true, meta: "2:36")
                == ShelfLine(kind: .warning, text: "Can't read video"))
        #expect(WorkspaceShell.openProjectLine(media: .missing, transcribing: false, fraction: nil, exportPercent: 40, needsReview: false, meta: "2:36")
                == ShelfLine(kind: .warning, text: "Video not found"))
        #expect(WorkspaceShell.openProjectLine(media: .none, transcribing: true, fraction: 0.42, exportPercent: nil, needsReview: true, meta: "2:36")
                == ShelfLine(kind: .review, text: "Needs review"))
        #expect(WorkspaceShell.openProjectLine(media: .none, transcribing: true, fraction: 0.42, exportPercent: nil, needsReview: false, meta: "2:36")
                == ShelfLine(kind: .job, text: "Transcribing 42%"))
        #expect(WorkspaceShell.openProjectLine(media: .none, transcribing: false, fraction: nil, exportPercent: 62, needsReview: false, meta: "2:36")
                == ShelfLine(kind: .job, text: "Exporting 62%"))
        #expect(WorkspaceShell.openProjectLine(media: .none, transcribing: false, fraction: nil, exportPercent: nil, needsReview: false, meta: "2:36")
                == ShelfLine(kind: .meta, text: "2:36"))
    }

    @Test func homeCapsRecentAtTwelveAndHidesEmptyImportSections() {
        let app = makeApp()
        let shell = app.shell
        app.recent = (1...14).map { url("take-\($0)") }
        var projection = shell.shelfProjection()
        #expect(projection.recent.count == 12)
        #expect(projection.historyCount == 0 && projection.history.isEmpty)
        let old = ProjectGroups.Imported(reference: .init(id: "old", path: url("old").path), created: Date(timeIntervalSince1970: 1_700_000_000), folder: "/cards/Desktop")
        app.set(ProjectGroups.importsKey, ProjectGroups.encodeImports([old]))
        projection = shell.shelfProjection()
        // "This week" is empty, so only the folder's day is listed, and Import history starts collapsed.
        #expect(projection.historyCount == 1 && !projection.historyExpanded)
        #expect(projection.history.map(\.id) != ["week"] && projection.history.first?.count == 1)
    }

    @Test func rowsSayWhyAProjectCannotOpen() async throws {
        let app = makeApp()
        let shell = app.shell
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("shelf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let broken = folder.appendingPathComponent("DJI_20261205024901_0060_D.voxclip")
        try Data("not a project".utf8).write(to: broken)
        let gone = folder.appendingPathComponent("DJI_20261205021537_0053_D.voxclip")
        app.recentProjects.refresh([gone, broken])
        #expect(shell.shelfRow(.init(id: "gone", path: gone.path)).line.kind != .warning)
        try await waitUntil { app.recentProjects.fileState(gone) != nil && app.recentProjects.fileState(broken) != nil }
        let missing = shell.shelfRow(.init(id: "gone", path: gone.path))
        #expect(missing.title == "DJI_20261205021537_0053_D")
        #expect(missing.line == ShelfLine(kind: .warning, text: "Project missing") && missing.url == nil)
        let unreadable = shell.shelfRow(.init(id: "broken", path: broken.path))
        #expect(unreadable.line == ShelfLine(kind: .warning, text: "Can't read project") && unreadable.url == nil)
        let unsaved = shell.shelfRow(.init(id: "draft", path: nil))
        #expect(unsaved.line == ShelfLine(kind: .warning, text: "Unsaved project") && unsaved.title == "Untitled project")
        #expect(ProjectGroupMembershipMenu.noGroupsHint == "Create a group with + next to Groups.")
    }

    // The panel checks read DEBUG evidence (DebugRightColumn), so they build only with DEBUG, as the release lane compiles tests without it.
    #if DEBUG
    /// The Projects panel rendered offscreen, read through its DEBUG evidence.
    @MainActor final class Panel {
        let host: NSView
        let window: NSWindow
        init(_ shell: WorkspaceShell, size: NSSize = NSSize(width: 224, height: 720)) {
            host = NSHostingView(rootView: ExplorerView(shell: shell).environment(shell.app).frame(width: size.width, height: size.height))
            window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: size.width, height: size.height), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.frame = NSRect(origin: .zero, size: size)
        }
        var texts: [String: String] { DebugRightColumn.texts(in: host) }
        var frames: [String: CGRect] { DebugRightColumn.markers(in: host) }
        func settle(until key: String) async {
            for _ in 0..<120 {
                host.layoutSubtreeIfNeeded()
                if texts[key] != nil { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        func settle(whileShowing key: String) async {
            for _ in 0..<120 {
                host.layoutSubtreeIfNeeded()
                if texts[key] == nil { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        func close() { window.contentView = nil; window.close() }
    }

    @Test func rowIdentifiersAreScopedBySection() async throws {
        // One project in Recent and in an open group: each row has its own identifier.
        let app = makeApp()
        let small = url("Small Hours")
        app.recent = [small]
        var groups = ProjectGroups(nil)
        let created = groups.create("Field recordings")
        let field = try #require(created)
        _ = groups.add(.init(id: "small", path: small.path), to: field)
        app.projectGroups = groups
        app.shell.setShelfGroupExpanded(field, true)
        let panel = Panel(app.shell)
        defer { panel.close() }
        await panel.settle(until: "explorer.row.group.\(field).small")
        #expect(panel.texts["explorer.row.recent.\(small.path)"] == "Small Hours")
        #expect(panel.texts["explorer.row.group.\(field).small"] == "Small Hours")
        #expect(panel.texts["explorer.row.\(small.path)"] == nil)
    }

    /// Home with one Recent project, a manual group "Field recordings" holding it (open) and an empty "Studio diary".
    private func groupsApp() throws -> (AppModel, String, String, URL) {
        let app = makeApp()
        let small = url("Small Hours")
        app.recent = [small]
        var groups = ProjectGroups(nil)
        let fieldID = groups.create("Field recordings"), diaryID = groups.create("Studio diary")
        let field = try #require(fieldID), diary = try #require(diaryID)
        _ = groups.add(.init(id: "small", path: small.path), to: field)
        app.projectGroups = groups
        app.shell.setShelfGroupExpanded(field, true)
        return (app, field, diary, small)
    }

    @Test func anOpenGroupShowsNoEditChrome() async throws {
        let (app, field, _, small) = try groupsApp()
        let panel = Panel(app.shell)
        defer { panel.close() }
        await panel.settle(until: "explorer.row.group.\(field).small")
        let texts = panel.texts
        #expect(texts["voxclip.explorer.group.\(field)"] == "Field recordings")
        #expect(texts["explorer.groupName"] == nil && texts["explorer.groupRename.\(field)"] == nil)
        #expect(texts["explorer.removeTarget"] == nil)
        #expect(Self.placeholders(in: panel.host) == ["Filter projects"])
    }

    @Test func createAndRenameAreInlineRows() async throws {
        let (app, field, _, _) = try groupsApp()
        let shell = app.shell
        let panel = Panel(shell)
        defer { panel.close() }
        shell.beginCreatingGroup()
        await panel.settle(until: "explorer.groupName")
        #expect(panel.texts["explorer.groupName"] == "Group name")
        #expect(panel.texts["explorer.groupNameReason"] == "Enter a unique group name.")
        #expect(abs((panel.frames["explorer.groupName"]?.minX ?? 0) - 16) < 1)
        // Escape, or a click elsewhere, reverts.
        shell.cancelCreatingGroup()
        await panel.settle(whileShowing: "explorer.groupName")
        #expect(panel.texts["explorer.groupName"] == nil && !shell.creatingGroup)
        #expect(!shell.commitNewGroup("field RECORDINGS") && !shell.commitNewGroup("  "))
        shell.beginCreatingGroup()
        #expect(shell.commitNewGroup("Night walks") && !shell.creatingGroup)
        #expect(app.projectGroups.entries.map(\.name) == ["Field recordings", "Studio diary", "Night walks"])
        // Rename edits the header in place; Escape reverts and Return commits.
        shell.beginRenamingGroup(field)
        await panel.settle(until: "explorer.groupRename.\(field)")
        #expect(panel.texts["explorer.groupRename.\(field)"] == "Field recordings")
        #expect(panel.texts["voxclip.explorer.group.\(field)"] == nil)
        shell.cancelGroupRename()
        await panel.settle(whileShowing: "explorer.groupRename.\(field)")
        #expect(panel.texts["voxclip.explorer.group.\(field)"] == "Field recordings")
        shell.beginRenamingGroup(field)
        #expect(!shell.commitGroupRename("studio diary") && shell.renamingGroup == field)
        #expect(shell.commitGroupRename("Field notes") && shell.renamingGroup == nil)
        #expect(app.projectGroups.entries.first?.name == "Field notes")
    }

    @Test func theRemoveTargetShowsOnlyDuringAMemberDrag() async throws {
        let (app, field, _, small) = try groupsApp()
        let shell = app.shell
        let panel = Panel(shell)
        defer { panel.close() }
        await panel.settle(until: "explorer.row.group.\(field).small")
        #expect(panel.texts["explorer.removeTarget"] == nil)
        // A Recent row's drag can't be removed from anything.
        shell.beginProjectDrag(ProjectGroupDrag(project: .init(id: "small", path: small.path), title: "Small Hours"))
        try? await Task.sleep(for: .milliseconds(100))
        panel.host.layoutSubtreeIfNeeded()
        #expect(panel.texts["explorer.removeTarget"] == nil)
        shell.beginProjectDrag(ProjectGroupDrag(project: .init(id: "small", path: small.path), groupID: field, title: "Small Hours"))
        await panel.settle(until: "explorer.removeTarget")
        #expect(panel.texts["explorer.removeTarget"] == "Drop here to remove from Field recordings")
        let idle = try #require(panel.frames["explorer.removeTarget"])
        #expect(abs(idle.minX - 8) < 1 && abs(idle.maxX - 216) < 1)
        shell.dropTarget = .remove
        await panel.settle(until: "explorer.dropTarget")
        #expect(panel.texts["explorer.dropTarget"] == "Remove from Field recordings")
        let targeted = try #require(panel.frames["explorer.dropTarget"])
        #expect(targeted.height == idle.height && targeted.minX == idle.minX)
        shell.deleteGroup(field)
        await panel.settle(whileShowing: "explorer.dropTarget")
        #expect(panel.texts["explorer.dropTarget"] == nil)
        shell.endProjectDrag()
        await panel.settle(whileShowing: "explorer.removeTarget")
        #expect(panel.texts["explorer.removeTarget"] == nil && panel.texts["explorer.dropTarget"] == nil)
    }

    @Test func aTargetedGroupSaysWhatADropDoes() async throws {
        let (app, field, diary, small) = try groupsApp()
        let shell = app.shell
        let panel = Panel(shell)
        defer { panel.close() }
        let drag = ProjectGroupDrag(project: .init(id: "small", path: small.path), title: "Small Hours")
        shell.beginProjectDrag(drag)
        shell.dropTarget = .group(diary)
        await panel.settle(until: "explorer.dropTarget")
        #expect(panel.texts["explorer.dropTarget"] == "Add to Studio diary")
        shell.dropTarget = .group(field)
        for _ in 0..<60 where panel.texts["explorer.dropTarget"] != "Already in Field recordings" {
            panel.host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(panel.texts["explorer.dropTarget"] == "Already in Field recordings")
        // The drop changes nothing and says so in the line under Groups.
        #expect(!shell.drop([drag], title: "Small Hours", on: field))
        shell.endProjectDrag()
        await panel.settle(until: "explorer.groupNotice")
        #expect(panel.texts["explorer.groupNotice"] == "“Small Hours” is already in Field recordings.")
        #expect(panel.texts["explorer.groupUndo"] == nil)
    }

    @Test func theUndoLineFollowsADelete() async throws {
        let (app, _, diary, _) = try groupsApp()
        let shell = app.shell
        let panel = Panel(shell)
        defer { panel.close() }
        shell.deleteGroup(diary)
        await panel.settle(until: "explorer.groupNotice")
        #expect(panel.texts["explorer.groupNotice"] == "Deleted “Studio diary”.")
        #expect(panel.texts["explorer.groupUndo"] == "Undo")
        shell.undoGroupEdit()
        await panel.settle(whileShowing: "explorer.groupNotice")
        #expect(app.projectGroups.entries.map(\.name) == ["Field recordings", "Studio diary"])
    }

    @Test func theSuggestionSitsUnderFullTake() async throws {
        let app = makeApp()
        app.set("llm.connector", .string("claude-code"))
        let project = try fixtureProject()
        let document = VoxClipDocument(project: project, demo: false)
        document.fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("open-\(UUID().uuidString).voxclip")
        await app.shell.attachForTesting(document, selection: .fullTake, preview: nil)
        defer { app.shell.editor?.close() }
        app.shell.showProjectGroupOfferForTesting(ProjectGroupOffer(projectID: project.id, connectorID: "claude-code", name: "Interviews"))
        let panel = Panel(app.shell)
        defer { panel.close() }
        await panel.settle(until: "explorer.groupOffer")
        let frames = panel.frames
        let offer = try #require(frames["explorer.groupOffer"])
        let fullTake = try #require(frames["explorer.header.take"])
        let groups = try #require(frames["explorer.header.groups"])
        #expect(panel.texts["explorer.groupOffer"] == "Add to Interviews")
        // Beneath Full Take in the take section, above Recent and Groups (flipped coordinates: larger y is lower).
        #expect(offer.minY > fullTake.maxY && offer.maxY <= groups.minY)
    }

    @Test func homeShowsTheShelfWithoutPermanentGroupChrome() async throws {
        let app = makeApp()
        let shell = app.shell
        app.recent = [url("Small Hours"), url("DJI_20261205024901_0060_D")]
        var groups = ProjectGroups(nil)
        _ = groups.create("Field recordings")
        app.projectGroups = groups
        let size = NSSize(width: 220, height: 640)
        let host = NSHostingView(rootView: ExplorerView(shell: shell).frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: size.width, height: size.height), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.frame = NSRect(origin: .zero, size: size)
        func settle(until key: String) async {
            for _ in 0..<60 {
                host.layoutSubtreeIfNeeded()
                if DebugRightColumn.texts(in: host)[key] != nil { break }
                await Task.yield()
            }
        }
        await settle(until: "explorer.header.groups")
        var texts = DebugRightColumn.texts(in: host)
        let frames = DebugRightColumn.markers(in: host)
        #expect(texts["explorer.title"] == "Projects")
        #expect(texts["explorer.import"] == "Import video")
        #expect(texts["explorer.header.recent"] == "Recent, 2 items")
        #expect(texts["explorer.header.groups"] == "Groups, 1 item")
        // Each project row is 40 high and a long camera name stays on one line.
        let row = try #require(frames["explorer.row.recent.\(url("DJI_20261205024901_0060_D").path)"])
        #expect(row.height == ExplorerMetrics.libraryRowHeight)
        #expect(frames["explorer.header.recent"]?.height == ExplorerMetrics.rowHeight)
        // The sidebar list adds no system disclosure beside the custom chevrons.
        #expect(Self.disclosures(in: host) == 0)
        #expect(!Self.placeholders(in: host).contains("Group name"))
        // Groups + reveals the name field; nothing else shows it.
        shell.beginCreatingGroup()
        await settle(until: "explorer.groupName")
        texts = DebugRightColumn.texts(in: host)
        #expect(texts["explorer.groupName"] != nil)
    }

    /// Review PNGs for #150, written only when `VOXCLIP_REVIEW_CAPTURES` names a folder: Home with recents and groups, the
    /// editor with a project open, missing rows at 220 pt, and Home in light mode. Synthetic projects over the shared
    /// fixture media; the real ExplorerView in an offscreen window.
    @Test func reviewCaptures() async throws {
        guard let folder = ReviewCaptures.folder else { return }
        let shared = try SharedResources.locate().root
        let base = try JSONProjectStore.decode(Data(contentsOf: shared.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("shelf-captures-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        var urls: [URL] = []
        var projects: [Project] = []
        for (title, media) in [("Small Hours", "bars-1080p.mp4"), ("Room between takes", "counter-1080p.mp4"), ("One good cut", "big-2400x1350.mp4"), ("At the blue hour", "fillers-chirp.mp4")] {
            var project = base
            project.id = UUID().uuidString.lowercased()
            project.title = title
            let file = shared.appendingPathComponent("fixtures/media/\(media)")
            project.media.source.absolutePath = file.path
            project.media.source.relativePath = nil
            project.media.source.sizeBytes = Int64((try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0)
            project.media.source.contentKey = try JSONProjectStore.contentKey(for: file)
            let url = work.appendingPathComponent("\(title).voxclip")
            try JSONProjectStore.encode(project).write(to: url)
            urls.append(url)
            projects.append(project)
        }
        let missing = ["DJI_20261205024901_0060_D", "DJI_20261205021537_0053_D"].map { work.appendingPathComponent("Desktop/\($0).voxclip") }
        let december5 = Date(timeIntervalSince1970: 1_764_900_000)
        let imports = missing.enumerated().map { index, url in
            ProjectGroups.Imported(reference: .init(id: "missing-\(index)", path: url.path), created: december5, folder: work.appendingPathComponent("Desktop").path)
        }

        func render(_ shell: WorkspaceShell, name: String, width: CGFloat, height: CGFloat = 720, appearance: NSAppearance.Name = .darkAqua) async throws {
            let size = NSSize(width: width, height: height)
            let host = NSHostingView(rootView: Group {
                if shell.sidebarOverlay { SidebarOverlay(shell: shell) } else { ExplorerView(shell: shell) }
            }.environment(shell.app).frame(width: size.width, height: size.height))
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: size.width, height: size.height), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            host.frame = NSRect(origin: .zero, size: size)
            for _ in 0..<120 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(25)) }
            // The system draws the selected row with a vibrant selection material, which cacheDisplay paints solid black;
            // the captures leave that one view out rather than show a black pill.
            func hideSelection(_ view: NSView) {
                if let effect = view as? NSVisualEffectView, effect.material == .selection { effect.isHidden = true }
                view.subviews.forEach(hideSelection)
            }
            hideSelection(host)
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
        }
        func loaded(_ app: AppModel) async throws {
            app.recentProjects.refresh(app.recent)
            for _ in 0..<200 where urls.contains(where: { app.recentProjects.items[$0] == nil || app.recentProjects.frames[$0] == nil }) {
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        if ProcessInfo.processInfo.environment["VOXCLIP_ACTIVITY_ONLY"] == "1" {
            let activityApp = makeApp()
            activityApp.recent = urls
            try await loaded(activityApp)
            let activityShell = activityApp.shell
            let waiting = projects[1]
            activityApp.projectSummaries.recordSave(ProjectSummary(projectID: waiting.id, title: waiting.title ?? "Room between takes",
                editedDurationSeconds: 30, sourceDurationSeconds: 30, clipCount: 0, pendingDecisionCount: 1, lastOpenedAt: .now,
                lastModifiedAt: waiting.modifiedAt, lastExportState: .none, lastTranscriptionState: .succeeded, hasAIVoice: false))
            #expect(activityShell.reviewWaiting.count == 1)
            try await render(activityShell, name: "p4-01-home-library-switch-review-jump-dark-224", width: 224)
            let live = VoxClipDocument(project: projects[0], demo: false)
            live.fileURL = urls[0]
            await activityShell.attachForTesting(live, selection: .home, preview: nil)
            let editor = try #require(activityShell.editor)
            defer { editor.close() }
            editor.exporting = true
            editor.activeExportKey = ExportLedger.key(.fullEdit, aspect: editor.project.export.aspect)
            editor.exportProgress = ExportProgress(phase: .encoding, fraction: 0.62)
            activityShell.projectsView = .activity
            #expect(activityShell.reviewWaiting.isEmpty)
            #expect(activityShell.activityLanes.map { $0.rows.count } == [1, 1, 2])
            try await render(activityShell, name: "p4-02-home-activity-dark-224", width: 224)
            try await render(activityShell, name: "p4-03-home-activity-light-224", width: 224, appearance: .aqua)
            activityShell.selection = .fullTake
            try await render(activityShell, name: "p4-04-editor-activity-live-override-dark-224", width: 224)
            activityShell.selection = .home
            let bookmark = ShelfBookmark(focus: nil, offset: nil)
            _ = activityShell.shelfFilter.update("room", bookmark: bookmark)
            try await render(activityShell, name: "p4-05-activity-filtered-dark-224", width: 224)
            _ = activityShell.shelfFilter.update("mountains", bookmark: bookmark)
            try await render(activityShell, name: "p4-06-activity-filter-empty-dark-224", width: 224)
            _ = activityShell.shelfFilter.update("", bookmark: bookmark)
            activityShell.sidebarOverlay = true
            try await render(activityShell, name: "p4-07-activity-overlay-dark-224", width: 224)
            activityShell.sidebarOverlay = false
            activityApp.recent.append(work.appendingPathComponent("DJI_20261205024901_0060_D.voxclip"))
            try await render(activityShell, name: "p4-08-activity-min-width-dark-220", width: 220)
            return
        }

        // Home: four recents, two groups (one open), Import history collapsed.
        let app = makeApp()
        app.recent = urls
        var groups = ProjectGroups(nil)
        let field = groups.create("Field recordings")
        let diary = groups.create("Studio diary")
        if let field { _ = groups.add(.init(id: projects[1].id, path: urls[1].path), to: field); _ = groups.add(.init(id: "missing-0", path: missing[0].path), to: field) }
        if let diary { _ = groups.add(.init(id: projects[2].id, path: urls[2].path), to: diary); _ = groups.add(.init(id: projects[3].id, path: urls[3].path), to: diary) }
        app.projectGroups = groups
        app.set(ProjectGroups.importsKey, ProjectGroups.encodeImports(imports))
        try await loaded(app)
        let stale = makeApp()
        stale.recent = [missing[0]]
        stale.set(ProjectGroups.importsKey, ProjectGroups.encodeImports(imports))
        stale.recentProjects.refresh(stale.recent)
        try await waitUntil { stale.recentProjects.libraryState == "recovery" }
        let repair = stale.shell
        let missingRow = repair.shelfRow(url: missing[0])
        repair.invokeShelf(missingRow, id: repair.recentIdentifier(missing[0]))
        try await render(repair, name: "p3-01-stale-only-dark-220", width: 220)
        await repair.recover(missingRow, source: "recent", candidate: urls[0])
        #expect(repair.repairError == "This is a different project. Choose the original project.")
        try await render(repair, name: "p3-02-wrong-id-light-220", width: 220, appearance: .aqua)
        let broken = work.appendingPathComponent("Broken.voxclip")
        try Data("broken".utf8).write(to: broken)
        stale.recentProjects.resolveParent = { _ in nil }
        stale.recent.append(broken)
        stale.recentProjects.refresh(stale.recent)
        try await waitUntil { stale.recentProjects.fileState(broken) == .projectUnreadable }
        repair.invokeShelf(repair.shelfRow(url: broken), id: repair.recentIdentifier(broken))
        try await render(repair, name: "p3-03-unreadable-no-parent-dark-224", width: 224)
        await repair.recover(missingRow, source: "recent", remove: true)
        try await render(repair, name: "p3-04-remove-undo-light-224", width: 224, appearance: .aqua)
        await repair.undoRecovery()
        var noVideo = projects[0]
        noVideo.media.source.absolutePath = work.appendingPathComponent("gone.mp4").path
        let video = work.appendingPathComponent("Video.voxclip")
        try JSONProjectStore.encode(noVideo).write(to: video)
        stale.recent = [video]
        try await render(repair, name: "p3-05-media-relink-dark-320", width: 320)
        let original = ShelfBookmark(focus: nil, offset: nil)
        var sharedGroups = groups
        if let diary { _ = sharedGroups.add(.init(id: projects[1].id, path: urls[1].path), to: diary) }
        app.projectGroups = sharedGroups
        _ = app.shell.shelfFilter.update("field", bookmark: original)
        try await render(app.shell, name: "p3-06-filter-memberships-light-320", width: 320, appearance: .aqua)
        app.projectGroups = groups
        _ = app.shell.shelfFilter.update("no such film", bookmark: original)
        try await render(app.shell, name: "p3-07-zero-clear-dark-224", width: 224)
        _ = app.shell.shelfFilter.update("", bookmark: original)
        if let field { app.shell.setShelfGroupExpanded(field, true) }
        try await render(app.shell, name: "p3-08-restored-group-light-220", width: 220, appearance: .aqua)
        if let field { app.shell.setShelfGroupExpanded(field, false) }
        stale.recent = [missing[0]]
        repair.invokeShelf(missingRow, id: repair.recentIdentifier(missing[0]))
        repair.sidebarOverlay = true
        repair.layout.rememberExplorerWidth(320)
        try await render(repair, name: "p3-09-overlay-repair-dark-320", width: 320)
        let empty = makeApp()
        try await render(empty.shell, name: "p3-10-first-run-light-224", width: 224, appearance: .aqua)
        try await render(app.shell, name: "01-home-dark-224", width: 224)
        if let field { app.shell.setShelfGroupExpanded(field, true) }
        try await render(app.shell, name: "02-home-group-open-dark-224", width: 224)
        try await render(app.shell, name: "03-home-light-224", width: 224, appearance: .aqua)

        // Package 2: groups without permanent chrome, inline create and rename, drag targets and the Undo line.
        if let field, let diary {
            let shell = app.shell
            try await render(shell, name: "p2-01-home-group-open-dark-224", width: 224)
            shell.beginCreatingGroup()
            try await render(shell, name: "p2-02-create-row-dark-224", width: 224)
            shell.cancelCreatingGroup()
            shell.beginRenamingGroup(field)
            try await render(shell, name: "p2-03-rename-dark-224", width: 224)
            shell.cancelGroupRename()
            shell.beginProjectDrag(ProjectGroupDrag(project: .init(id: projects[0].id, path: urls[0].path), title: "Small Hours"))
            shell.dropTarget = .group(diary)
            try await render(shell, name: "p2-04-drag-targets-group-dark-224", width: 224)
            shell.endProjectDrag()
            shell.beginProjectDrag(ProjectGroupDrag(project: .init(id: projects[1].id, path: urls[1].path), groupID: field, title: "Room between takes"))
            try await render(shell, name: "p2-05-remove-target-dark-224", width: 224)
            shell.dropTarget = .remove
            try await render(shell, name: "p2-06-remove-target-targeted-dark-224", width: 224)
            shell.endProjectDrag()
            shell.deleteGroup(diary)
            try await render(shell, name: "p2-07-undo-after-delete-dark-224", width: 224)
            try await render(shell, name: "p2-08-undo-after-delete-light-224", width: 224, appearance: .aqua)
            shell.undoGroupEdit()
        }

        // The editor with Small Hours open: its take first, Recent without it, then Groups and Import history.
        let editorApp = makeApp()
        editorApp.recent = urls
        editorApp.projectGroups = groups
        editorApp.set(ProjectGroups.importsKey, ProjectGroups.encodeImports(imports))
        try await loaded(editorApp)
        let document = VoxClipDocument(project: projects[0], demo: false)
        document.fileURL = urls[0]
        await editorApp.shell.attachForTesting(document, selection: .fullTake, preview: nil)
        try await render(editorApp.shell, name: "04-editor-dark-224", width: 224)
        // A group open in the editor: the open take and a project Recent lists too, both as full member rows.
        if let field {
            var withOpen = groups
            _ = withOpen.add(.init(id: projects[0].id, path: urls[0].path), to: field)
            editorApp.projectGroups = withOpen
            editorApp.shell.setShelfGroupExpanded(field, true)
            try await loaded(editorApp)
            try await render(editorApp.shell, name: "07-editor-group-open-dark-224", width: 224, height: 960)
        }
        editorApp.shell.editor?.close()

        // Only missing projects, Import history open, at the 220 pt minimum.
        let missingApp = makeApp()
        missingApp.set(ProjectGroups.importsKey, ProjectGroups.encodeImports(imports))
        missingApp.shell.setExplorerExpanded(.history, true)
        try await render(missingApp.shell, name: "05-missing-dark-220", width: 220)
        try await render(missingApp.shell, name: "06-missing-light-220", width: 220, appearance: .aqua)
    }

    @Test func theOverlayKeepsNew() async throws {
        let app = makeApp()
        let host = NSHostingView(rootView: SidebarOverlay(shell: app.shell).frame(width: 224, height: 480))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 224, height: 480), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.frame = NSRect(x: 0, y: 0, width: 224, height: 480)
        for _ in 0..<60 where DebugRightColumn.texts(in: host)["explorer.title"] == nil { host.layoutSubtreeIfNeeded(); await Task.yield() }
        #expect(DebugRightColumn.texts(in: host)["explorer.new"] == "New")
    }

    private static func disclosures(in view: NSView) -> Int {
        let own = (view as? NSButton).map { $0.bezelStyle == .disclosure || String(describing: type(of: $0)).contains("Disclosure") } ?? false
        return (own ? 1 : 0) + view.subviews.reduce(0) { $0 + disclosures(in: $1) }
    }

    private static func placeholders(in view: NSView) -> [String] {
        ((view as? NSTextField)?.placeholderString.map { [$0] } ?? []) + view.subviews.flatMap(placeholders)
    }
    #endif
}
