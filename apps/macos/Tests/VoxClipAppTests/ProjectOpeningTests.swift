import AppKit
import Foundation
import Testing
@testable import VoxClipCore
@testable import VoxClip

/// Listed projects open, repair themselves and stay fresh without holding the main thread or the process's descriptors
/// (design.md §3.4 and §7). Synthetic projects in a temporary folder only.
@Suite("Opening and repairing listed projects", .offlineFixtures)
@MainActor struct ProjectOpeningTests {
    private func makeApp() -> AppModel { AppModel(settingsStore: InMemoryTestSettings()) }

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<800 where !condition() { try await Task.sleep(for: .milliseconds(25)) }
    }

    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("listed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// A valid project ID that spells `name` (at most six characters).
    private func id(_ name: String) -> String {
        "00000000-0000-4000-8000-" + String(repeating: "0", count: 12 - name.utf8.count * 2) + name.utf8.map { String(format: "%02x", $0) }.joined()
    }

    private func bytes(id name: String) throws -> Data {
        var project = try JSONProjectStore.decode(Data(contentsOf: SharedResources.locate().root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        project.id = id(name)
        return try JSONProjectStore.encode(project)
    }

    private func group(_ app: AppModel, _ name: String, _ members: [ShelfReference]) throws {
        var groups = app.projectGroups
        let created = groups.create(name)
        let id = try #require(created)
        for member in members { _ = groups.add(member, to: id) }
        app.projectGroups = groups
    }

    // MARK: C3

    @Test func aMemberWhoseFileNameWasReusedFollowsItsVerifiedCopy() async throws {
        let app = makeApp(), folder = try folder()
        defer { app.recentProjects.cancel(); try? FileManager.default.removeItem(at: folder) }
        let original = folder.appendingPathComponent("a.voxclip", isDirectory: false), copy = folder.appendingPathComponent("a copy.voxclip", isDirectory: false)
        let kept = folder.appendingPathComponent("kept.voxclip", isDirectory: false)
        for file in [copy, kept] { try bytes(id: "a").write(to: file) }
        // Another valid project now has the original's name.
        try bytes(id: "b").write(to: original)
        app.recent = [original, copy]
        try group(app, "Interviews", [.init(id: id("a"), path: original.path)])
        try group(app, "Keepers", [.init(id: id("a"), path: kept.path)])
        app.recentProjects.refresh(app.recent)
        try await waitUntil { [original, copy, kept].allSatisfy { app.recentProjects.items[$0] != nil } }
        let row = app.shell.shelfRow(ShelfReference(id: id("a"), path: original.path))
        #expect(row.url == copy && row.expectedProjectID == id("a"))
        try await waitUntil { app.projectGroups.entries[0].projects[0].path == copy.path }
        #expect(app.projectGroups.entries.map { $0.projects.map(\.path) } == [[copy.path], [kept.path]])
    }

    // MARK: C4

    #if DEBUG
    @Test func aRecentFileOpensWhileItsRowIsStillLoading() async throws {
        let app = makeApp(), shell = app.shell, folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("local.voxclip", isDirectory: false), other = folder.appendingPathComponent("other.voxclip", isDirectory: false)
        try bytes(id: "local").write(to: file)
        try bytes(id: "other").write(to: other)
        // The test bundle declares no document types, so AppKit can't open a file here: the project is open behind Home, and a click on
        // its Recent row goes the whole way through `openProject`.
        let document = VoxClipDocument(project: try JSONProjectStore.decode(bytes(id: "local")), demo: false)
        document.fileURL = file
        await shell.attachForTesting(document, selection: .home, preview: nil)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        // The thumbnail workers haven't reached either file, so Home and File › Open Recent list them without a loaded project.
        app.recent = [file, other]
        #expect(shell.showsHome && app.recentProjects.items.isEmpty && app.lastOpenedAt(for: file) == nil)
        shell.invokeShelf(shell.shelfRow(url: file), id: "home." + shell.recentIdentifier(file))
        try await waitUntil { !shell.showsHome }
        #expect(shell.selection == .fullTake && app.lastOpenedAt(for: file) != nil && shell.notice == nil)
        // Another file reaches AppKit's document opening too, which reports the missing document type.
        shell.invokeRecentShortcut(other)
        try await waitUntil { shell.notice != nil }
        #expect(shell.notice != nil && shell.repairID == nil)
    }
    #endif

    @Test func aMissingRecentFileShowsRepairWhileItsRowIsStillLoading() async throws {
        let app = makeApp(), folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("gone.voxclip", isDirectory: false)
        app.recent = [file]
        let id = "home." + app.shell.recentIdentifier(file)
        app.shell.invokeShelf(app.shell.shelfRow(url: file), id: id)
        try await waitUntil { app.shell.repairID != nil }
        #expect(app.shell.repairID == id && app.shell.shelfRow(url: file).file == .projectMissing)
        #expect(app.shell.document == nil)
    }

    /// Holds each read of a project file until the test lets it finish.
    private actor Reads {
        private(set) var started: [String] = []
        private var waiting: [String: CheckedContinuation<ProjectRead, Never>] = [:]
        func read(_ url: URL) async -> ProjectRead {
            started.append(url.lastPathComponent)
            return await withCheckedContinuation { waiting[url.lastPathComponent] = $0 }
        }
        func finish(_ name: String, _ result: ProjectRead) { waiting.removeValue(forKey: name)?.resume(returning: result) }
    }

    @Test func aSecondClickIsIgnoredAndALaterFileWins() async throws {
        let app = makeApp(), shell = app.shell, reads = Reads()
        app.recentProjects.readProject = { await reads.read($0) }
        let slow = URL(fileURLWithPath: "/listed-tests/slow.voxclip", isDirectory: false), local = URL(fileURLWithPath: "/listed-tests/local.voxclip", isDirectory: false)
        app.recent = [slow, local]
        func click(_ url: URL) { shell.invokeShelf(shell.shelfRow(url: url), id: shell.recentIdentifier(url)) }
        func settle(_ count: Int) async throws { for _ in 0..<400 where await reads.started.count < count { try await Task.sleep(for: .milliseconds(10)) } }
        click(slow)
        click(slow)
        try await settle(1)
        click(local)
        try await settle(2)
        #expect(await reads.started == ["slow.voxclip", "local.voxclip"])
        await reads.finish("local.voxclip", ("notFound", nil))
        try await waitUntil { shell.repairID != nil }
        #expect(shell.repairID == shell.recentIdentifier(local) && app.recentProjects.fileState(local) == .projectMissing)
        // The first file's read ends later: it changes nothing, and that file can be clicked again.
        await reads.finish("slow.voxclip", ("notFound", nil))
        for _ in 0..<20 { await Task.yield() }
        #expect(shell.repairID == shell.recentIdentifier(local) && app.recentProjects.fileState(slow) == nil)
        click(slow)
        try await settle(3)
        #expect(await reads.started.count == 3)
        await reads.finish("slow.voxclip", ("readError", nil))
        try await waitUntil { app.recentProjects.fileState(slow) != nil }
        #expect(app.recentProjects.fileState(slow) == .projectUnreadable)
    }

    @Test func aMemberNeverOpensTheProjectThatTookItsFileName() async throws {
        let app = makeApp(), shell = app.shell
        app.recentProjects.readProject = { _ in ("read", "other") }
        let member = ShelfReference(id: id("a"), path: "/listed-tests/a.voxclip")
        try group(app, "Interviews", [member])
        let row = shell.shelfRow(member)
        #expect(row.url != nil && row.expectedProjectID == id("a"))
        shell.invokeShelf(row, id: "explorer.row.group.g.member")
        try await waitUntil { shell.repairID != nil }
        #expect(shell.repairID == "explorer.row.group.g.member" && shell.document == nil && shell.notice == nil)
    }

    #if DEBUG
    @Test func savingACopyInPlaceLeavesTheHealthyOriginalInItsGroup() async throws {
        let app = makeApp(), folder = try folder()
        defer { app.recentProjects.cancel(); try? FileManager.default.removeItem(at: folder) }
        let project = try JSONProjectStore.decode(bytes(id: "a"))
        let document = VoxClipDocument(project: project, demo: false)
        document.fileURL = folder.appendingPathComponent("copy.voxclip", isDirectory: false)
        let original = folder.appendingPathComponent("original.voxclip", isDirectory: false).path
        try group(app, "Interviews", [.init(id: id("a"), path: original)])
        try group(app, "Keepers", [.init(id: id("a"), path: document.fileURL?.path)])
        await app.shell.attachForTesting(document, selection: .fullTake, preview: nil)
        let editor = try #require(app.shell.editor)
        defer { editor.close() }
        func paths() -> [String?] { app.projectGroups.entries.map { $0.projects[0].path } }
        app.shell.documentRestorationChanged(document)
        #expect(paths() == [original, folder.path + "/copy.voxclip"])
        // Save As moves the membership that named the file it was saved from.
        document.fileURL = folder.appendingPathComponent("saved.voxclip", isDirectory: false)
        app.shell.documentRestorationChanged(document)
        #expect(paths() == [original, folder.path + "/saved.voxclip"])
    }
    #endif

    @Test func removeAndLocateCarryTheLastOpenedDate() async throws {
        let app = makeApp(), shell = app.shell, folder = try folder()
        defer { app.recentProjects.cancel(); try? FileManager.default.removeItem(at: folder) }
        let old = folder.appendingPathComponent("old.voxclip", isDirectory: false), found = folder.appendingPathComponent("found.voxclip", isDirectory: false)
        try bytes(id: "a").write(to: found)
        app.set(ProjectGroups.importsKey, ProjectGroups.encodeImports([.init(reference: .init(id: id("a"), path: old.path), created: .now, folder: folder.path)]))
        let date = Date(timeIntervalSince1970: 1_792_944_000)
        app.noteRecent(old, opened: true, at: date)
        await shell.recover(shell.shelfRow(url: old), source: "recent", candidate: found)
        #expect(app.recent == [found] && app.lastOpenedAt(for: found) == date && app.lastOpenedAt(for: old) == nil)
        // The located file is still loading, and Undo works at once.
        await shell.undoRecovery()
        #expect(app.recent == [old] && app.lastOpenedAt(for: old) == date && app.lastOpenedAt(for: found) == nil)
        await shell.recover(shell.shelfRow(url: old), source: "recent", remove: true)
        #expect(app.recent.isEmpty && app.lastOpenedAt(for: old) == nil)
        await shell.undoRecovery()
        #expect(app.recent == [old] && app.lastOpenedAt(for: old) == date)
    }

    // MARK: C1

    @Test func storedPathsAreNeverLookedUpToBuildTheirURLs() async throws {
        let app = makeApp(), folder = try folder()
        defer { app.recentProjects.cancel(); try? FileManager.default.removeItem(at: folder) }
        // A folder stands at each stored path: only a URL made by asking the disk would come back as a directory URL.
        let paths = ["group", "import", "media"].map { folder.appendingPathComponent($0 + ".voxclip", isDirectory: true) }
        for path in paths { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
        try group(app, "Interviews", [.init(id: id("a"), path: paths[0].path)])
        app.set(ProjectGroups.importsKey, ProjectGroups.encodeImports([.init(reference: .init(id: id("b"), path: paths[1].path), created: .now, folder: folder.path)]))
        let cache = app.recentProjects
        cache.refresh([])
        try await waitUntil { cache.diagnoses.count == 2 }
        #expect(cache.diagnoses.count == 2 && cache.diagnoses.keys.allSatisfy { !$0.hasDirectoryPath })
        #expect(cache.libraryState == "recovery")
    }

    @Test func mainThreadProjectListCodeNamesFilesAndFoldersExplicitly() throws {
        // `URL(fileURLWithPath:)` and `appendingPathComponent(_:)` ask the disk whether the path is a folder, which hangs the main
        // thread on an unresponsive share.
        let sources = try SharedResources.locate().root.deletingLastPathComponent().appendingPathComponent("apps/macos/Sources", isDirectory: true)
        let files = ["VoxClip/HomeView", "VoxClip/RecentProjects", "VoxClip/ShelfRecovery", "VoxClip/ProjectGroups", "VoxClip/ProjectGroupsSection", "VoxClip/ExplorerView",
                     "VoxClip/ExplorerOutline", "VoxClip/ExplorerActivity", "VoxClip/ExplorerLibrary", "VoxClip/ExportsList", "VoxClipCore/Domain/Shared/RecentOpenHistory"]
        for file in files {
            let text = try String(contentsOf: sources.appendingPathComponent(file + ".swift", isDirectory: false), encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where line.contains("URL(fileURLWithPath:") || line.contains(".appendingPathComponent(") {
                #expect(line.contains("isDirectory:"), "\(file).swift:\(index + 1)")
            }
        }
        // The other checks Home and the panel make when they draw run off the main thread too.
        let library = try String(contentsOf: sources.appendingPathComponent("VoxClip/ExplorerLibrary.swift", isDirectory: false), encoding: .utf8)
        #expect(!library.contains("hasFile = row.outputURL.map { FileManager.default.fileExists"))
        let shell = try String(contentsOf: sources.appendingPathComponent("VoxClip/WorkspaceShell.swift", isDirectory: false), encoding: .utf8)
        #expect(!shell.contains("URL(fileURLWithPath: path).deletingPathExtension()"))
    }

    // MARK: C6

    /// The descriptors this process holds on files inside `folder`.
    private func watched(in folder: URL) -> [String] {
        (0..<min(getdtablesize(), 10_000)).compactMap { descriptor in
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else { return nil }
            let path = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            return path.hasPrefix(folder.path) || path.hasPrefix("/private" + folder.path) ? path : nil
        }
    }

    @Test(.timeLimit(.minutes(5))) func aLargeLibraryHoldsFewDescriptorsAndStillRefreshes() async throws {
        let app = makeApp(), folder = try folder()
        defer { app.recentProjects.cancel(); try? FileManager.default.removeItem(at: folder) }
        var members: [ShelfReference] = []
        for index in 0..<300 {
            let file = folder.appendingPathComponent("p\(index).voxclip", isDirectory: false)
            try bytes(id: "p\(index)").write(to: file)
            members.append(ShelfReference(id: id("p\(index)"), path: file.path))
        }
        try group(app, "Everything", members)
        app.recent = (280..<300).map { folder.appendingPathComponent("p\($0).voxclip", isDirectory: false) }
        let cache = app.recentProjects
        cache.refresh(app.recent)
        try await waitUntil { cache.items.count == 300 }
        try #require(cache.items.count == 300)
        try await waitUntil { Set(app.recent.map(\.lastPathComponent)).isSubset(of: watched(in: folder).map { URL(filePath: $0).lastPathComponent }) }
        let held = watched(in: folder)
        #expect(held.count <= 100, "\(held.count) descriptors")
        let names = Set(held.map { URL(filePath: $0).lastPathComponent })
        #expect(Set(app.recent.map(\.lastPathComponent)).isSubset(of: names))
        // A project without a watch shows its change once Home or the panel appears, or the app becomes active.
        let unwatched = try #require(members.compactMap(\.path).map { URL(fileURLWithPath: $0, isDirectory: false) }.last { !names.contains($0.lastPathComponent) })
        try FileManager.default.removeItem(at: unwatched)
        cache.recheckFailed()
        try await waitUntil { cache.fileState(unwatched) == .projectMissing }
        #expect(cache.fileState(unwatched) == .projectMissing)
        #expect(watched(in: folder).count <= 100)
    }

    // MARK: Activity

    @Test func activityListsEveryMissingFile() async throws {
        let app = makeApp(), folder = try folder()
        defer { app.recentProjects.cancel(); try? FileManager.default.removeItem(at: folder) }
        app.recent = ["one", "two", "three"].map { folder.appendingPathComponent($0 + ".voxclip", isDirectory: false) }
        app.recentProjects.refresh(app.recent)
        try await waitUntil { app.recent.allSatisfy { app.recentProjects.fileState($0) == .projectMissing } }
        app.shell.projectsView = .activity
        let rows = app.shell.activityLanes.flatMap(\.rows)
        #expect(rows.compactMap(\.row.reference.path) == app.recent.map(\.path))
        #expect(Set(rows.map(\.id)).count == 3)
    }
}
