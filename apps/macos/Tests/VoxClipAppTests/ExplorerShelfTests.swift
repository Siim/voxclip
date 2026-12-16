import AppKit
import Foundation
import SwiftUI
import Testing
@testable import VoxClipCore
@testable import VoxClip

/// The Projects panel's Library view (design.md §3.4, issue #150 package 1): expansion kept per stable ID in local
/// settings, each project once per view, rows that say in words why a project can't open, and the Home panel without
/// the permanent group chrome. Synthetic paths and names only.
@Suite("Projects panel Library view", .offlineFixtures)
@MainActor struct ExplorerShelfTests {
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

    @Test func anExpandedGroupClaimsItsMembersAheadOfRecent() throws {
        let app = makeApp()
        let shell = app.shell
        let urls = ["a", "b", "c"].map(url)
        app.recent = urls
        var groups = ProjectGroups(nil)
        let created = groups.create("Field recordings")
        let field = try #require(created)
        _ = groups.add(.init(id: urls[1].path, path: urls[1].path), to: field)
        app.projectGroups = groups
        var projection = shell.shelfProjection()
        #expect(projection.recent.compactMap(\.path) == urls.map(\.path))
        #expect(projection.groups.map(\.count) == [1] && projection.groups.first?.rows.isEmpty == true)
        shell.setShelfGroupExpanded(field, true)
        projection = shell.shelfProjection()
        #expect(projection.recent.compactMap(\.path) == [urls[0].path, urls[2].path])
        #expect(projection.groups.first?.rows.compactMap(\.path) == [urls[1].path])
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

    @Test func rowsSayWhyAProjectCannotOpen() throws {
        let app = makeApp()
        let shell = app.shell
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("shelf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let broken = folder.appendingPathComponent("DJI_20261205024901_0060_D.voxclip")
        try Data("not a project".utf8).write(to: broken)
        let missing = shell.shelfRow(.init(id: "gone", path: folder.appendingPathComponent("DJI_20261205021537_0053_D.voxclip").path))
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
        let row = try #require(frames["explorer.row.\(url("DJI_20261205024901_0060_D").path)"])
        #expect(row.height == ExplorerMetrics.libraryRowHeight)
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

        func render(_ shell: WorkspaceShell, name: String, width: CGFloat, appearance: NSAppearance.Name = .darkAqua) async throws {
            let size = NSSize(width: width, height: 720)
            let host = NSHostingView(rootView: ExplorerView(shell: shell).environment(shell.app).frame(width: size.width, height: size.height))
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
        try await render(app.shell, name: "01-home-dark-224", width: 224)
        if let field { app.shell.setShelfGroupExpanded(field, true) }
        try await render(app.shell, name: "02-home-group-open-dark-224", width: 224)
        try await render(app.shell, name: "03-home-light-224", width: 224, appearance: .aqua)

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
        editorApp.shell.editor?.close()

        // Only missing projects, Import history open, at the 220 pt minimum.
        let missingApp = makeApp()
        missingApp.set(ProjectGroups.importsKey, ProjectGroups.encodeImports(imports))
        missingApp.shell.setExplorerExpanded(.history, true)
        try await render(missingApp.shell, name: "05-missing-dark-220", width: 220)
        try await render(missingApp.shell, name: "06-missing-light-220", width: 220, appearance: .aqua)
    }

    private static func placeholders(in view: NSView) -> [String] {
        ((view as? NSTextField)?.placeholderString.map { [$0] } ?? []) + view.subviews.flatMap(placeholders)
    }
    #endif
}
