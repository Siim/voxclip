import AppKit
import Foundation
import SwiftUI
import Testing
@testable import VoxClipCore
@testable import VoxClip

@MainActor struct HomeStartTests {
    @Test func firstRunAndWorkspacePresentApprovedCopyAndSteps() {
        #expect(HomeStartView.eyebrow == "VoxClip Home")
        #expect(HomeStartView.headline == "Drop a video. Get a post.")
        #expect(HomeStartView.promise == "Start with one take. You keep control of the cut.")
        #expect(HomeStartView.bringFootageEyebrow == "01 / Source video")
        #expect(HomeStartView.bringFootageTitle == "Bring your footage.")
        #expect(HomeStartView.bringFootageDetail == "Drop a video or folder here, or choose a movie from your computer.")
        #expect(HomeStartView.formats == "MOV, MP4, M4V")
        #expect(HomeStartView.stepsTitle == "From take to clip")
        #expect(HomeStartView.steps.map(\.number) == ["01", "02", "03"])
        #expect(HomeStartView.steps.map(\.title) == ["Import a take", "Review the cut", "Export a clip"])
        #expect(HomeStartView.claudeTitle == "Claude does it all")
        #expect(HomeStartView.claudeDetail == "In Claude mode, Claude picks the structure and makes the first cut. Review it before you post.")

        #expect(HomeView.workspaceEyebrow == "VoxClip Home")
        #expect(HomeView.workspaceHeadline == "Your workspace")
        #expect(HomeView.workspaceSubtitle == "Pick up a cut or start with a new take.")
        #expect(HomeView.continueEyebrow == "Continue editing")
        #expect(HomeView.recentSectionTitle == "Recent projects")
        #expect(HomeFileAction.allCases.map(\.title) == ["Import video…", "Open project…"])
    }

    @Test func workspaceFeaturesTopRecentAndSearchFiltersEveryProject() {
        let projects = ["Small Hours", "Room between takes", "One good cut", "At the blue hour"].map { name in
            (url: URL(fileURLWithPath: "/\(name).voxclip"), title: name)
        }
        let idle = HomeView.workspaceProjects(projects, query: "", sortByName: false)
        #expect(idle.featured == projects[0].url)
        #expect(idle.grid == [projects[1].url, projects[2].url, projects[3].url])

        let named = HomeView.workspaceProjects(projects, query: "", sortByName: true)
        #expect(named.featured == projects[0].url)
        #expect(named.grid == [projects[3].url, projects[2].url, projects[1].url])

        let searchFeatured = HomeView.workspaceProjects(projects, query: " small ", sortByName: false)
        #expect(searchFeatured.featured == nil)
        #expect(searchFeatured.grid == [projects[0].url])

        let noMatch = HomeView.workspaceProjects(projects, query: "absent", sortByName: false)
        #expect(noMatch.featured == nil)
        #expect(noMatch.grid.isEmpty)

        let single = HomeView.workspaceProjects([projects[0]], query: "", sortByName: false)
        #expect(single.featured == projects[0].url)
        #expect(single.grid.isEmpty)
    }

    @Test func noteRecentRecordsOpenOnlyWhenOpenedAndMovesLocalLastOpenedAt() {
        let app = AppModel(settingsStore: InMemoryTestSettings())
        let first = URL(fileURLWithPath: "/tmp/small-hours.voxclip")
        let renamed = URL(fileURLWithPath: "/tmp/small-hours-cut.voxclip")
        let openedAt = Date(timeIntervalSince1970: 1_792_944_000)

        #expect(app.lastOpenedAt(for: first) == nil)
        // Registering a save or unopened batch copy adds to Recent without stamping lastOpenedAt.
        app.noteRecent(first, at: openedAt.addingTimeInterval(-60))
        #expect(app.recent.first == first)
        #expect(app.lastOpenedAt(for: first) == nil)

        app.noteRecent(first, opened: true, at: openedAt)
        #expect(app.lastOpenedAt(for: first) == openedAt)
        #expect(app.settings.values[RecentOpenHistory.settingsKey] != nil)

        // A later save must not overwrite the recorded open timestamp.
        app.noteRecent(first, at: openedAt.addingTimeInterval(60))
        #expect(app.lastOpenedAt(for: first) == openedAt)

        let movedAt = openedAt.addingTimeInterval(300)
        app.moveRecent(from: first, to: renamed, at: movedAt)
        #expect(app.lastOpenedAt(for: first) == nil)
        #expect(app.lastOpenedAt(for: renamed) == movedAt)

        app.forgetRecentOpenedAt(renamed)
        #expect(app.lastOpenedAt(for: renamed) == nil)
    }

    @Test func dragOverShowsTheInsetPrompt() {
        #expect(HomeStartView.dropPrompt(targeted: false) == nil)
        let prompt = HomeStartView.dropPrompt(targeted: true)
        #expect(prompt?.title == "Drop your source video")
        #expect(prompt?.detail == "Import the take · MOV, MP4, M4V.")
    }

    @Test func fileActionsUseTheExistingPickerModes() {
        var choices: [[Bool]] = []
        for action in HomeFileAction.allCases {
            action.perform { projectsOnly, moviesOnly in choices.append([projectsOnly, moviesOnly]) }
        }
        #expect(choices == [[false, true], [true, false]])
    }

    @Test func projectsSidebarDropFindsTheFirstSupportedVideo() {
        let project = URL(fileURLWithPath: "/synthetic.voxclip")
        let video = URL(fileURLWithPath: "/synthetic.MOV")
        var opened: [URL] = []
        #expect(!ExplorerView.acceptProjectVideoDrop([project]) { opened.append($0) })
        #expect(ExplorerView.acceptProjectVideoDrop([project, video]) { opened.append($0) })
        #expect(opened == [video])
    }

    @Test func dropForwardsTheFirstURLToTheExistingFileRouter() {
        let movie = URL(fileURLWithPath: "/take.mov")
        let folder = URL(fileURLWithPath: "/card", isDirectory: true)
        var opened: [URL] = []
        #expect(!WorkspaceView.acceptDrop([]) { opened.append($0) })
        #expect(WorkspaceView.acceptDrop([movie, folder]) { opened.append($0) })
        #expect(WorkspaceView.acceptDrop([folder]) { opened.append($0) })
        #expect(opened == [movie, folder])
    }

    #if DEBUG
    /// Offscreen dark & light Home renders for issue #151, written only when `VOXCLIP_REVIEW_CAPTURES` names a folder.
    @Test func homeReviewCaptures() async throws {
        guard let folder = ReviewCaptures.folder else { return }
        let shared = try SharedResources.locate().root
        let base = try JSONProjectStore.decode(Data(contentsOf: shared.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("home-captures-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        func render(_ shell: WorkspaceShell, name: String, appearance: NSAppearance.Name) async throws {
            let size = NSSize(width: 1056, height: 780)
            let host = NSHostingView(rootView: HomeView(shell: shell).environment(shell.app).frame(width: size.width, height: size.height))
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: size.width, height: size.height),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            host.frame = NSRect(origin: .zero, size: size)
            for _ in 0..<80 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(25)) }
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
        }

        // First run (no projects)
        let firstRunApp = AppModel(settingsStore: InMemoryTestSettings())
        firstRunApp.recent = []
        try await render(firstRunApp.shell, name: "i151-home-first-run-dark", appearance: .darkAqua)
        try await render(firstRunApp.shell, name: "i151-home-first-run-light", appearance: .aqua)

        // Your workspace (4 synthetic projects over shared fixture media)
        let specs: [(String, String, Int, Double)] = [
            ("Small Hours", "bars-1080p.mp4", 3, 0),
            ("Room between takes", "counter-1080p.mp4", 5, 0),
            ("One good cut", "big-2400x1350.mp4", 2, 1),
            ("At the blue hour", "fillers-chirp.mp4", 4, 4),
        ]
        var urls: [URL] = []
        let now = Date()
        let workspaceApp = AppModel(settingsStore: InMemoryTestSettings())
        for (title, media, clips, daysAgo) in specs {
            var project = base
            project.id = UUID().uuidString.lowercased()
            project.title = title
            let file = shared.appendingPathComponent("fixtures/media/\(media)")
            project.media.source.absolutePath = file.path
            project.media.source.relativePath = nil
            project.media.source.sizeBytes = Int64((try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0)
            project.media.source.contentKey = try JSONProjectStore.contentKey(for: file)
            if let words = project.transcript?.words, !words.isEmpty {
                project.edits.clips = (0..<clips).map { idx in
                    let word = words[idx % words.count].id
                    return ClipRange(id: "clip-\(idx)", startWordId: word, endWordId: word, title: "Clip \(idx + 1)")
                }
            }
            let url = work.appendingPathComponent("\(title).voxclip")
            try JSONProjectStore.encode(project).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-daysAgo * 86_400)], ofItemAtPath: url.path)
            urls.append(url)
        }
        workspaceApp.recent = urls
        workspaceApp.noteRecent(urls[0], opened: true, at: now)
        workspaceApp.noteRecent(urls[1], opened: true, at: now.addingTimeInterval(-3_600))
        workspaceApp.noteRecent(urls[2], opened: true, at: now.addingTimeInterval(-86_400))
        workspaceApp.noteRecent(urls[3], opened: true, at: now.addingTimeInterval(-4 * 86_400))
        workspaceApp.recent = urls
        workspaceApp.recentProjects.refresh(urls)
        for _ in 0..<240 where urls.contains(where: { workspaceApp.recentProjects.items[$0] == nil || workspaceApp.recentProjects.frames[$0] == nil }) {
            try await Task.sleep(for: .milliseconds(50))
        }
        try await render(workspaceApp.shell, name: "i151-home-workspace-dark", appearance: .darkAqua)
        try await render(workspaceApp.shell, name: "i151-home-workspace-light", appearance: .aqua)
    }
    #endif
}
