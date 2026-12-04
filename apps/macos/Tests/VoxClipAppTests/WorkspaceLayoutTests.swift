import Foundation
import Testing
@testable import VoxClipCore
@testable import VoxClip

/// The v2 shell's layout (ux/v2 notes.md §1, impl-plan V1a, V1b, item 18 and §3.5). Settings stay in
/// memory, except for the launch, which uses a temporary data folder and a settings store
/// that keeps its saves in memory.
@Suite("v2 shell layout", .offlineFixtures)
@MainActor struct WorkspaceLayoutTests {
    @Test func workspaceVariantsRoundTripAndFitSharedWidths() throws {
        struct Vector: Decodable {
            let layout: String
            let width: Double
            let projectsRail: Bool
            let panelMenu: Bool
            let stageBeforeChat: Bool
            let timelineInCanvas: Bool
        }
        let url = try SharedResources.locate().root.appendingPathComponent("fixtures/workspace/layouts.json")
        let vectors = try JSONDecoder().decode([Vector].self, from: Data(contentsOf: url))
        let app = AppModel(settingsStore: InMemoryTestSettings())
        let shell = app.shell
        shell.layout.prefersChatWidth = { true }
        #expect(shell.layout.variant == .chatCentre)
        for vector in vectors {
            let variant = try #require(WorkspaceVariant(rawValue: vector.layout))
            shell.selectWorkspaceVariant(variant)
            shell.windowWidth = vector.width
            #expect(shell.layout.variant == variant)
            #expect((shell.layout.projectsRailThickness > 0) == vector.projectsRail)
            #expect(shell.layout.usesCompactPanelMenu == vector.panelMenu)
            #expect(variant.stageBeforeChat == vector.stageBeforeChat)
            #expect(variant.timelineInCanvas == vector.timelineInCanvas)
            let panes = shell.paneOrder
            let viewer = try #require(panes.firstIndex(of: .viewer))
            let chat = try #require(panes.firstIndex(of: .chat))
            #expect((viewer < chat) == vector.stageBeforeChat)
            #expect(vector.width - shell.layout.projectsNavigationWidth - shell.layout.rightWidth - 1 >= 420)
            let saved = try JSONEncoder().encode(app.settings)
            let reopened = AppModel(settingsStore: InMemoryTestSettings())
            reopened.settings = try JSONDecoder().decode(SettingsDocument.self, from: saved)
            #expect(reopened.shell.layout.variant == variant)
        }
    }

    @Test func importSectionsSurviveRecentEvictionAndSettingsRoundTrip() {
        let day = Date(timeIntervalSince1970: 1_780_000_000)
        let imports = (1...25).map { number in
            ProjectGroups.Imported(reference: .init(id: "card-\(number)", path: "/saved/\(number).voxclip"),
                                   created: day, folder: "/card/Product tips")
        }
        let other = ProjectGroups.Imported(reference: .init(id: "unrelated", path: "/other/new.voxclip"), created: day, folder: nil)
        let restored = ProjectGroups.readImports(ProjectGroups.encodeImports(imports))
        #expect(ProjectGroups.readImports(nil).isEmpty)
        #expect(restored == imports)
        let candidates = ProjectGroups.automaticProjects(imports: restored, recent: [other])
        let sections = ProjectGroups.automatic(candidates, now: day)
        #expect(sections.dropFirst().count == 1)
        #expect(sections.dropFirst().first?.projects.count == 25)
        #expect(sections.first?.projects.count == 26)
    }

    @Test func importSectionsKeepLegacyRecentFoldersAndPreferRecordedFolders() {
        let day = Date(timeIntervalSince1970: 1_780_000_000)
        let indexed = ProjectGroupReference(id: "indexed", path: "/saved/new.voxclip")
        let legacy = ProjectGroupReference(id: "legacy", path: "/saved/old.voxclip")
        let candidates = ProjectGroups.automaticProjects(
            imports: [.init(reference: indexed, created: day, folder: "/card/Recorded")],
            recent: [.init(reference: indexed, created: day, folder: "/copied/Staging"),
                     .init(reference: legacy, created: day, folder: "/card/Legacy")])
        let sections = ProjectGroups.automatic(candidates, now: day).dropFirst()

        #expect(sections.first { $0.name.hasPrefix("Legacy · ") }?.projects == [legacy])
        #expect(sections.first { $0.name.hasPrefix("Recorded · ") }?.projects == [indexed])
        #expect(sections.count == 2)
    }

    @Test func projectGroupsAdvanceAtLocalMondayMidnightAndRezone() throws {
        let formatter = ISO8601DateFormatter()
        let sunday = try #require(formatter.date(from: "2026-03-08T23:59:55Z"))
        let sundayProject = ProjectGroups.Imported(reference: .init(id: "sunday", path: nil), created: sunday, folder: nil)
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        let east = try #require(TimeZone(secondsFromGMT: 7200))
        let midnight = ProjectGroups.nextLocalMidnight(after: sunday, timeZone: utc)
        #expect(midnight.timeIntervalSince(sunday) == 5)
        #expect(ProjectGroups.automatic([sundayProject], now: sunday, timeZone: utc)[0].projects.count == 1)
        #expect(ProjectGroups.automatic([sundayProject], now: midnight, timeZone: utc)[0].projects.isEmpty)
        #expect(ProjectGroups.nextLocalMidnight(after: sunday, timeZone: east).timeIntervalSince(sunday) == 79_205)
    }

    @Test func groupedMissingFileDoesNotUseStaleProjectPath() {
        let project = ProjectGroupReference(id: "first", path: "/old/first.voxclip")
        #expect(ProjectGroups.memberFile(project, resolvedPath: nil) == .missing)
        #expect(ProjectGroups.memberFile(project, resolvedPath: "/new/first.voxclip") == .available("/new/first.voxclip"))
        #expect(ProjectGroups.memberFile(.init(id: "unsaved", path: nil), resolvedPath: nil) == .unsaved)
    }

    @Test func groupedProjectResolvesMovedPathByIDAndRepairsMembership() throws {
        var groups = ProjectGroups(nil)
        let created = groups.create("Interviews")
        let group = try #require(created)
        let original = ProjectGroupReference(id: "first", path: "/old/first.voxclip")
        let moved = ProjectGroupReference(id: "first", path: "/new/first.voxclip")
        let unrelated = ProjectGroupReference(id: "other", path: "/new/other.voxclip")
        let added = groups.add(original, to: group)
        #expect(added)
        func projectID(_ path: String) -> String? { path == moved.path ? moved.id : nil }
        #expect(ProjectGroups.resolvePath(original, known: [unrelated, moved], projectIDAtPath: projectID) == moved.path)
        let repaired = groups.repairPaths(from: [unrelated, moved], projectIDAtPath: projectID)
        #expect(repaired)
        #expect(groups.entries[0].projects == [moved])
        #expect(ProjectGroups.resolvePath(original, known: [unrelated], projectIDAtPath: projectID) == nil)
    }

    @Test func groupedProjectRejectsReusedPathAndFindsVerifiedMove() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let old = folder.appendingPathComponent("old.voxclip")
        let moved = folder.appendingPathComponent("moved.voxclip")
        try Data(#"{"id":"replacement"}"#.utf8).write(to: old)
        try Data(#"{"id":"original"}"#.utf8).write(to: moved)
        let original = ProjectGroupReference(id: "original", path: old.path)
        let relocated = ProjectGroupReference(id: original.id, path: moved.path)

        #expect(ProjectGroups.resolvePath(original, known: []) == nil)
        #expect(ProjectGroups.resolvePath(original, known: [original, relocated]) == moved.path)
    }

    @Test func projectGroupsRoundTripWithoutChangingOtherSettings() throws {
        let legacy = SettingsDocument(values: ["general.recentProjects": .array([.string("/takes/first.voxclip")])])
        var groups = ProjectGroups(legacy.values[ProjectGroups.key])
        #expect(groups.entries.isEmpty)
        let createdFirst = groups.create(" Product tips ")
        let createdSecond = groups.create("Interviews")
        let first = try #require(createdFirst)
        let second = try #require(createdSecond)
        let duplicate = groups.create("product TIPS")
        #expect(duplicate == nil)
        let moved = groups.move(second, by: -1)
        let renamed = groups.rename(second, to: "Weekly Q&A")
        #expect(moved && renamed)
        let take = ProjectGroupReference(id: "first", path: "/takes/first.voxclip")
        let draft = ProjectGroupReference(id: "second", path: nil)
        let added = groups.add(take, to: first)
        let repeatAdd = groups.add(take, to: first)
        let addedDraft = groups.add(draft, to: first)
        let resolvedDraft = groups.updatePath(for: "second", to: "/takes/second.voxclip")
        let addedToOther = groups.add(take, to: second)
        #expect(added && !repeatAdd && addedDraft && resolvedDraft && addedToOther)
        let app = AppModel(settingsStore: InMemoryTestSettings())
        app.settings = legacy
        app.projectGroups = groups
        #expect(app.settings.values["general.recentProjects"] == legacy.values["general.recentProjects"])
        #expect(app.projectGroups.entries.map(\.name) == ["Weekly Q&A", "Product tips"])
        #expect(app.projectGroups.entries.last?.projects.map(\.path) == ["/takes/first.voxclip", "/takes/second.voxclip"])
        let removed = groups.remove("second", from: first)
        let deleted = groups.delete(first)
        #expect(removed && deleted)
        #expect(groups.entries.first?.projects == [take])
    }

    @Test func automaticProjectSectionsUseCreationWeekAndImportFolderDay() throws {
        struct Vector: Decodable {
            let now: Date
            let projects: [ProjectGroups.Imported]
            let names: [String]
            let members: [[String]]
        }
        let url = try SharedResources.locate().root.appendingPathComponent("fixtures/project-groups/automatic-sections.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let vector = try decoder.decode(Vector.self, from: Data(contentsOf: url))
        let sections = ProjectGroups.automatic(vector.projects, now: vector.now, timeZone: TimeZone(secondsFromGMT: 0)!)
        #expect(sections.map { $0.projects.map(\.id) } == vector.members)
        #expect(sections.map(\.name) == vector.names)
    }

    @Test func projectsKeepsNavigationAt960AndDocksAt1280And1440() {
        let shell = WorkspaceShell(app: AppModel(settingsStore: InMemoryTestSettings()))
        shell.layout.prefersChatWidth = { true }
        for width in [960.0, 1280, 1440] {
            shell.windowWidth = width
            let projectsWidth = shell.layout.projectsNavigationWidth
            #expect(projectsWidth == (width == 960 ? 56 : shell.layout.explorerWidth))
            #expect(shell.layout.usesCompactPanelMenu == (width == 960))
            #expect(shell.layout.rightVisible)
            #expect(width - projectsWidth - shell.layout.rightWidth >= WorkspaceLayout.chatMinimum)
        }
    }

    @Test func chatKeepsTheRightColumnAtNarrowWidths() {
        let shell = WorkspaceShell(app: AppModel(settingsStore: InMemoryTestSettings()))
        shell.layout.prefersChatWidth = { true }
        shell.windowWidth = 1280
        #expect(shell.layout.rightWidth == 380 && shell.layout.explorerVisible)
        for width in [1199.0, 1039, 960] {
            shell.windowWidth = width
            #expect(!shell.layout.explorerVisible && shell.layout.rightVisible)
            #expect(shell.layout.rightWidth == 360)
        }
        shell.toggleSidebar()
        #expect(shell.sidebarOverlay && shell.layout.rightVisible)
        shell.windowWidth = 1200
        #expect(shell.layout.explorerVisible && !shell.sidebarOverlay)
    }

    @Test func theRightColumnFollowsTheV2Formula() {
        #expect(VCTokens.sizeSidebarIdeal == 224 && VCTokens.sizeRightColumnIdeal == 404)
        #expect(WorkspaceLayout.rightColumnWidth(windowWidth: 1280) == 404)
        #expect(WorkspaceLayout.rightColumnWidth(windowWidth: 1440) == 444)
        // Narrowed so the editor keeps 604 beside a 224 Explorer, and wider without it.
        #expect(WorkspaceLayout.rightColumnWidth(windowWidth: 1180) == 352)
        #expect(WorkspaceLayout.rightColumnWidth(windowWidth: 1128) == 300)
        #expect(WorkspaceLayout.rightColumnWidth(windowWidth: 1024) == 300)
        #expect(WorkspaceLayout.rightColumnWidth(windowWidth: 1024, explorer: 0) == 340)
        #expect(WorkspaceLayout.rightColumnWidth(windowWidth: 960, explorer: 0) == 324)
        #expect(WorkspaceLayout.rightColumnWidth(windowWidth: 2400) == 560)
    }

    @Test func aFreshWindowHasTheNotesSizes() {
        let shell = WorkspaceShell(app: AppModel())
        shell.windowWidth = 1280
        #expect(shell.layout.explorerWidth == 224 && shell.rightWidth == 404 && shell.layout.timelineHeight == 310)
        #expect(shell.layout.explorerVisible && shell.layout.rightVisible && shell.layout.timelineVisible)
    }

    @Test func theOldRightColumnWidthIsIgnored() {
        let app = AppModel()
        app.settings.values[WorkspaceLayout.retiredRightWidthKey] = .number(500)
        let shell = WorkspaceShell(app: app)
        shell.windowWidth = 1280
        #expect(shell.rightWidth == 404)
    }

    #if DEBUG
    /// Launch (`AppModel.start`) drops the pre-v2 width from the loaded settings, keeps the
    /// rest, and the settings are saved without it.
    @Test func launchRetiresTheOldRightColumnWidth() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-shell-launch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = InMemoryTestSettings(values: [
            "update.autoCheck": .bool(false), "export.folder": .string(root.appendingPathComponent("Exports").path),
            WorkspaceLayout.retiredRightWidthKey: .number(500), WorkspaceLayout.rightWidthKey: .number(420)
        ])
        let app = AppModel(settingsStore: store, locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        app.voiceRecoveryForTests = {}
        app.cacheEviction = CacheEvictionScheduler(store: CacheStore(locations: app.locations), log: app.log, limitBytes: { .max }, sleep: { _ in throw CancellationError() })
        await app.start()
        #expect(app.settingsLoaded)
        #expect(app.settings.values[WorkspaceLayout.retiredRightWidthKey] == nil)
        #expect(app.settings.values[WorkspaceLayout.rightWidthKey] == .number(420))
        await app.flushSettings()
        let saved = try #require(await store.saved.last)
        #expect(saved.values[WorkspaceLayout.retiredRightWidthKey] == nil)
        #expect(saved.values[WorkspaceLayout.rightWidthKey] == .number(420))
    }
    #endif

    /// A dragged size is stored rounded and clamped, and every window starts with it. Where
    /// the editor would drop under its minimum beside the Explorer, the right column narrows,
    /// and a wider window gives the dragged width back (V1b, impl-plan §3.5).
    @Test func draggedSizesAreKeptForEveryWindowAndClamped() {
        let app = AppModel()
        let layout = WorkspaceLayout(app: app)
        layout.windowWidth = 1440
        layout.rememberRightWidth(420.4)
        layout.rememberExplorerWidth(400)
        layout.rememberTimelineHeight(10)
        #expect(app.settings.values[WorkspaceLayout.rightWidthKey] == .number(420))
        #expect(layout.rightWidth == 420 && layout.explorerWidth == 320 && layout.timelineHeight == 72)
        let other = WorkspaceLayout(app: app)
        other.windowWidth = 1440
        #expect(other.rightWidth == 420)
        // At 1280 beside the 320 Explorer the editor keeps 604: 1280 − 320 − 604 = 356.
        other.windowWidth = 1280
        #expect(other.rightWidth == 356)
        other.explorerVisible = false
        #expect(other.rightWidth == 420)
    }

    @Test func togglesAndTheWidthRuleStoreNoSize() {
        let app = AppModel()
        let shell = WorkspaceShell(app: app)
        shell.windowWidth = 1440
        shell.toggleViewer(); shell.toggleViewer()
        shell.toggleSidebar(); shell.toggleSidebar()
        shell.toggleTimeline(); shell.toggleTimeline()
        shell.windowWidth = 1024
        #expect(shell.layout.rightVisible && !shell.layout.explorerVisible && shell.rightWidth == 340)
        shell.windowWidth = 1180
        #expect(shell.layout.rightVisible && shell.layout.explorerVisible && shell.rightWidth == 352)
        shell.windowWidth = 900
        #expect(!shell.layout.explorerVisible && !shell.layout.rightVisible)
        shell.toggleSidebar()
        #expect(shell.sidebarOverlay && !shell.layout.explorerVisible)
        shell.toggleViewer()
        #expect(shell.rightOverlay && !shell.layout.rightVisible)
        shell.windowWidth = 1440
        #expect(shell.layout.explorerVisible && shell.layout.rightVisible && shell.layout.timelineVisible && !shell.sidebarOverlay && !shell.rightOverlay)
        for key in [WorkspaceLayout.explorerWidthKey, WorkspaceLayout.rightWidthKey, WorkspaceLayout.timelineHeightKey] {
            #expect(app.settings.values[key] == nil)
        }
    }

    /// Until V4's hover transport the timeline panel carries play and the timecode while the
    /// right column is hidden (notes.md §1), so it shows then.
    @Test func theTimelineShowsWhileTheRightColumnIsHidden() {
        let shell = WorkspaceShell(app: AppModel())
        shell.windowWidth = 1280
        shell.toggleTimeline()
        #expect(!shell.layout.timelineVisible)
        shell.toggleViewer()
        #expect(!shell.layout.rightVisible && shell.layout.timelineVisible)
        shell.toggleTimeline()
        #expect(shell.layout.timelineVisible)
        shell.toggleViewer()
        shell.toggleTimeline()
        #expect(shell.layout.rightVisible && !shell.layout.timelineVisible)
        // The width rule hides the right column the same way, below 904.
        shell.windowWidth = 900
        #expect(!shell.layout.rightVisible && shell.layout.timelineVisible)
    }

    #if DEBUG
    @Test func compactProjectsRailRemainsAnF6Stop() {
        let shell = WorkspaceShell(app: AppModel(settingsStore: RegressionSettingsStore()))
        shell.layout.prefersChatWidth = { true }
        shell.windowWidth = 960
        #expect(shell.layout.projectsRailThickness > 0)
        #expect(shell.paneOrder.contains(.sidebar))
        #expect(shell.paneOrder.contains(.clipStrip))
    }
    #endif

    @Test func aHiddenPaneIsNoF6Stop() {
        #expect(EditorPane.order(explorerVisible: true, viewerVisible: true, timelineVisible: true) == [.sidebar, .tabs, .chat, .viewer, .panel, .transcript, .clipStrip, .timeline, .status])
        #expect(EditorPane.order(explorerVisible: true, viewerVisible: false, timelineVisible: true) == [.sidebar, .tabs, .chat, .transcript, .clipStrip, .timeline, .status])
        #expect(EditorPane.order(explorerVisible: true, viewerVisible: true, timelineVisible: false) == [.sidebar, .tabs, .chat, .viewer, .panel, .transcript, .clipStrip, .status])
        #expect(EditorPane.order(explorerVisible: false, viewerVisible: true, timelineVisible: true) == [.tabs, .chat, .viewer, .panel, .transcript, .clipStrip, .timeline, .status])
        let shell = WorkspaceShell(app: AppModel())
        shell.windowWidth = 900
        #expect(shell.paneOrder == [.tabs, .chat, .clipStrip, .timeline, .status])
        shell.toggleSidebar(); shell.toggleViewer()
        #expect(shell.paneOrder == [.sidebar, .tabs, .chat, .viewer, .panel, .clipStrip, .timeline, .status])
    }

    /// impl-plan §3.5: below 1,128 the Explorer collapses first, below 904 the right column;
    /// each comes back as the window widens unless the user hid it.
    @Test func theExplorerCollapsesBelow1128AndTheRightColumnBelow904() {
        let shell = WorkspaceShell(app: AppModel())
        shell.windowWidth = 1128
        #expect(shell.explorerCollapseWidth == 1128 && WorkspaceShell.rightCollapseWidth == 904)
        #expect(shell.layout.explorerVisible && shell.layout.rightVisible && shell.rightWidth == 300)
        shell.windowWidth = 1127
        #expect(!shell.layout.explorerVisible && shell.layout.rightVisible)
        shell.windowWidth = 904
        #expect(shell.layout.rightVisible && shell.rightWidth == 300)
        shell.windowWidth = 903
        #expect(!shell.layout.rightVisible && !shell.rightOverlay)
        shell.toggleViewer()
        #expect(shell.rightOverlay && shell.viewerShown && shell.rightWidth == 300)
        shell.windowWidth = 1280
        #expect(shell.layout.explorerVisible && shell.layout.rightVisible && !shell.rightOverlay && shell.rightWidth == 404)
        // The user hid the Explorer: a narrow resize and back leaves it hidden.
        shell.toggleSidebar()
        shell.windowWidth = 1000; shell.windowWidth = 1280
        #expect(!shell.layout.explorerVisible)
    }

    /// A docked Explorer hides at any width. A stored Explorer width this window has no room
    /// for (320, dragged in a wider window) puts the threshold past the window's width; ⌃⌘S
    /// and Find Clips must still act on the docked pane, not open the overlay over it.
    @Test func aDockedExplorerHidesAtAnyWidthAndFindClipsLeavesIt() {
        let shell = WorkspaceShell(app: AppModel())
        shell.windowWidth = 1200
        #expect(shell.layout.explorerVisible && shell.explorerMaximumWidth == 296)
        shell.layout.rememberExplorerWidth(320)
        #expect(shell.explorerCollapseWidth > shell.windowWidth && shell.layout.explorerVisible)
        shell.revealSidebar()
        #expect(shell.layout.explorerVisible && !shell.sidebarOverlay)
        shell.toggleSidebar()
        #expect(!shell.layout.explorerVisible && !shell.sidebarOverlay && !shell.sidebarShown)
        // Shown again here it has no room beside both columns, so it opens over the editor.
        shell.toggleSidebar()
        #expect(!shell.layout.explorerVisible && shell.sidebarOverlay)
        // The Explorer's drag limit keeps 904 beside it, within its own 220–320.
        shell.windowWidth = 1440
        #expect(shell.explorerMaximumWidth == 320)
        shell.windowWidth = 1000
        #expect(shell.explorerMaximumWidth == 220)
    }

    /// An overlay the user asked for at a narrow width docks when its column fits again, even
    /// where the user had hidden the column before: showing it was the last request.
    @Test func anOverlayDocksWhenItsColumnFitsAgain() {
        let shell = WorkspaceShell(app: AppModel())
        shell.windowWidth = 1000
        shell.toggleViewer()
        #expect(!shell.layout.rightVisible)
        shell.windowWidth = 800
        shell.toggleViewer()
        #expect(shell.rightOverlay)
        shell.windowWidth = 1280
        #expect(shell.layout.rightVisible && !shell.rightOverlay && shell.viewerShown)
        // The Explorer the same way: hidden by the user at 1280, shown over the editor at 1000.
        shell.toggleSidebar()
        #expect(!shell.layout.explorerVisible)
        shell.windowWidth = 1000
        shell.toggleSidebar()
        #expect(shell.sidebarOverlay)
        shell.windowWidth = 1280
        #expect(shell.layout.explorerVisible && !shell.sidebarOverlay)
        // An overlay hidden again before the window widens leaves the hidden column hidden.
        shell.toggleSidebar()
        shell.windowWidth = 1000
        shell.toggleSidebar(); shell.toggleSidebar()
        shell.windowWidth = 1280
        #expect(!shell.layout.explorerVisible && !shell.sidebarOverlay)
    }

    @Test func theEightLaneTimelineStartsWithinFortyPercentOfTheWorkArea() {
        let app = AppModel()
        let layout = WorkspaceLayout(app: app)
        layout.workHeight = 776
        #expect(layout.timelineHeight == 310)
        #expect(WorkspaceLayout.defaultTimelineHeight(workHeight: 676, rightWidth: 404) == 270)
        #expect(WorkspaceLayout.defaultTimelineHeight(workHeight: 576, rightWidth: 324) == 230)
        layout.workHeight = 456
        #expect(layout.timelineHeight == 182)
        layout.rememberTimelineHeight(260)
        #expect(layout.timelineHeight == 260)
    }

    @Test func nativeAuditReferencesMatchChatCentreAndItsCollapseOrder() {
        let at1280 = Dictionary(uniqueKeysWithValues: ShellRegion.allCases.map { ($0, $0.reference) })
        #expect(at1280[.explorer] == CGRect(x: 0, y: 0, width: 224, height: 776))
        #expect(at1280[.tabBar] == CGRect(x: 224, y: 0, width: 676, height: 38))
        #expect(at1280[.rightTitle] == CGRect(x: 900, y: 0, width: 380, height: 38))
        #expect(at1280[.viewer] == CGRect(x: 900, y: 38, width: 380, height: 198))
        #expect(at1280[.panelHeader] == CGRect(x: 900, y: 236, width: 380, height: 30))
        #expect(at1280[.panelBody] == CGRect(x: 900, y: 266, width: 380, height: 160))
        #expect(at1280[.transcript] == at1280[.panelBody])
        #expect(at1280[.chat] == CGRect(x: 224, y: 72, width: 676, height: 354))
        #expect(at1280[.clipStrip] == CGRect(x: 224, y: 426, width: 1056, height: 40))
        #expect(ShellRegion.projectsRail.reference(in: CGSize(width: 1280, height: 800)) == nil)
        #expect(at1280[.timeline] == CGRect(x: 224, y: 466, width: 1056, height: 310))
        #expect(at1280[.statusBar] == CGRect(x: 0, y: 776, width: 1280, height: 24))

        let wide = CGSize(width: 1440, height: 900)
        #expect(ShellRegion.rightTitle.reference(in: wide) == CGRect(x: 1060, y: 0, width: 380, height: 38))
        #expect(ShellRegion.viewer.reference(in: wide) == CGRect(x: 1060, y: 38, width: 380, height: 214))
        #expect(ShellRegion.chat.reference(in: wide) == CGRect(x: 224, y: 72, width: 836, height: 418))
        #expect(ShellRegion.transcript.reference(in: wide) == CGRect(x: 1060, y: 282, width: 380, height: 208))
        #expect(ShellRegion.clipStrip.reference(in: wide) == CGRect(x: 224, y: 490, width: 1216, height: 40))
        #expect(ShellRegion.viewer.reference(in: CGSize(width: 1280, height: 700)) == CGRect(x: 900, y: 38, width: 380, height: 138))
        #expect(ShellRegion.tabBar.reference(in: CGSize(width: 1128, height: 800)) == CGRect(x: 56, y: 0, width: 712, height: 38))

        let narrow = CGSize(width: 960, height: 600)
        #expect(ShellRegion.explorer.reference(in: narrow) == nil)
        #expect(ShellRegion.projectsRail.reference(in: narrow) == CGRect(x: 0, y: 0, width: 56, height: 576))
        #expect(ShellRegion.chat.reference(in: narrow) == CGRect(x: 56, y: 72, width: 544, height: 234))
        #expect(ShellRegion.viewer.reference(in: narrow) == CGRect(x: 600, y: 38, width: 360, height: 78))
        #expect(ShellRegion.panelHeader.reference(in: narrow) == CGRect(x: 600, y: 116, width: 360, height: 30))
        #expect(ShellRegion.transcript.reference(in: narrow) == CGRect(x: 600, y: 146, width: 360, height: 160))
        #expect(ShellRegion.panelBody.reference(in: narrow) == ShellRegion.transcript.reference(in: narrow))
        #expect(ShellRegion.clipStrip.reference(in: narrow) == CGRect(x: 56, y: 306, width: 904, height: 40))

        let splitView = CGSize(width: 800, height: 600)
        #expect(ShellRegion.viewer.reference(in: splitView) == nil)
        #expect(ShellRegion.rightTitle.reference(in: splitView) == nil)
        #expect(ShellRegion.transcript.reference(in: splitView) == nil)
        #expect(ShellRegion.chat.reference(in: splitView) == CGRect(x: 56, y: 72, width: 744, height: 234))
        #expect(ShellRegion.timeline.reference(in: splitView) == CGRect(x: 56, y: 346, width: 744, height: 230))
    }
}
