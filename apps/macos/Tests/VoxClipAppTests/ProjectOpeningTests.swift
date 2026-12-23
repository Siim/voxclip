import AppKit
import Foundation
import Synchronization
import Testing
import UniformTypeIdentifiers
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

    @Test func aMemberWhoseFileNameWasReusedShowsItsVerifiedCopy() async throws {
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
        #expect(paths(app) == [original.path, kept.path])
        // The project comes back under its own name, and so does the row.
        try bytes(id: "a").write(to: original)
        app.recentProjects.recheckFailed()
        try await waitUntil { app.recentProjects.items[original]?.importedProject?.reference.id == id("a") }
        #expect(app.shell.shelfRow(ShelfReference(id: id("a"), path: original.path)).url == original)
    }

    private func paths(_ app: AppModel) -> [String?] { app.projectGroups.entries.map { $0.projects[0].path } }

    @Test func aMemberOnAnUnpluggedDriveKeepsItsPathAndComesBack() async throws {
        let app = makeApp(), cache = app.recentProjects, folder = try folder()
        defer { cache.cancel(); try? FileManager.default.removeItem(at: folder) }
        let drive = folder.appendingPathComponent("Drive", isDirectory: true), ejected = folder.appendingPathComponent("Ejected", isDirectory: true)
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        let original = drive.appendingPathComponent("a.voxclip", isDirectory: false), copy = folder.appendingPathComponent("local a.voxclip", isDirectory: false)
        for file in [original, copy] { try bytes(id: "a").write(to: file) }
        // The folder stands for a drive: without it, no parent of its files is reachable.
        cache.resolveParent = { url in
            !url.path.hasPrefix(drive.path + "/") || FileManager.default.fileExists(atPath: drive.path) ? RecentProjects.parent(url) : nil
        }
        try FileManager.default.moveItem(at: drive, to: ejected)
        let member = ShelfReference(id: id("a"), path: original.path)
        try group(app, "Interviews", [member])
        app.recent = [copy]
        cache.refresh(app.recent)
        try await waitUntil { cache.fileState(original) != nil && cache.items[copy] != nil }
        var row = app.shell.shelfRow(member)
        #expect(row.file == .projectUnreadable && row.line.text == "Can't read project" && row.url == nil)
        #expect(paths(app) == [original.path])
        try FileManager.default.moveItem(at: ejected, to: drive)
        cache.recheckFailed()
        try await waitUntil { cache.items[original] != nil }
        row = app.shell.shelfRow(member)
        #expect(row.url == original && row.file != .projectUnreadable && paths(app) == [original.path])
    }

    @Test func aFileOnAVolumeThatIsNotMountedCantBeRead() async throws {
        let app = makeApp(), shell = app.shell
        defer { app.recentProjects.cancel() }
        let absent = URL(fileURLWithPath: "/Volumes/VoxClip test \(UUID().uuidString)/a.voxclip", isDirectory: false)
        #expect(await app.recentProjects.readProject(absent).read == "readError")
        app.recent = [absent]
        app.recentProjects.refresh(app.recent)
        try await waitUntil { app.recentProjects.fileState(absent) != nil }
        #expect(app.recentProjects.fileState(absent) == .projectUnreadable)
        #expect(shell.shelfRow(url: absent).line.text == "Can't read project")
    }

    /// Lets a test hold one file's check, for at most a minute.
    private final class Hold: Sendable {
        private let held = Mutex(true)
        func release() { held.withLock { $0 = false } }
        func wait() { for _ in 0..<12_000 where held.withLock({ $0 }) { usleep(5_000) } }
    }

    @Test(.timeLimit(.minutes(5))) func aStaleMismatchNeverMovesAMember() async throws {
        let app = makeApp(), cache = app.recentProjects, folder = try folder(), hold = Hold()
        defer { hold.release(); cache.cancel(); try? FileManager.default.removeItem(at: folder) }
        let original = folder.appendingPathComponent("a.voxclip", isDirectory: false), copy = folder.appendingPathComponent("a copy.voxclip", isDirectory: false)
        try bytes(id: "b").write(to: original)
        let member = ShelfReference(id: id("a"), path: original.path)
        try group(app, "Interviews", [member])
        cache.refresh([])
        try await waitUntil { cache.items[original] != nil }
        // The real file is back and a copy joins Recent; the copy's check ends first.
        try bytes(id: "a").write(to: original)
        try bytes(id: "a").write(to: copy)
        cache.resolveParent = { url in
            if url.lastPathComponent == "a.voxclip" { hold.wait() }
            return RecentProjects.parent(url)
        }
        app.recent = [copy]
        cache.refresh(app.recent)
        try await waitUntil { cache.items[copy] != nil }
        #expect(cache.items[original]?.importedProject?.reference.id == id("b"))
        #expect(paths(app) == [original.path])
        hold.release()
        try await waitUntil { cache.items[original]?.importedProject?.reference.id == id("a") }
        #expect(app.shell.shelfRow(member).url == original && paths(app) == [original.path])
    }

    #if DEBUG
    /// Opens `file` in the window, as a click or Finder does.
    private func open(_ app: AppModel, _ file: URL, id name: String) async throws -> EditorModel {
        let document = VoxClipDocument(project: try JSONProjectStore.decode(bytes(id: name)), demo: false)
        document.fileURL = file
        await app.shell.attachForTesting(document, selection: .fullTake, preview: nil)
        return try #require(app.shell.editor)
    }

    private actor Log {
        private(set) var files: [String] = []
        func add(_ file: String) { files.append(file) }
    }

    /// Notes each finished read of a project file outside the list's own checks.
    private func logReads(_ app: AppModel) -> Log {
        let log = Log(), read = app.recentProjects.readProject
        app.recentProjects.readProject = { url in
            let result = await read(url)
            await log.add(url.lastPathComponent)
            return result
        }
        return log
    }

    @Test func openingAMovedProjectSavesItsPathInItsGroups() async throws {
        let folder = try folder(), store = InMemoryTestSettings(values: ["update.autoCheck": .bool(false),
            "export.folder": .string(folder.appendingPathComponent("Exports", isDirectory: true).path)])
        defer { try? FileManager.default.removeItem(at: folder) }
        func launch(opening file: URL? = nil) async throws -> AppModel {
            let app = AppModel(settingsStore: store, locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": folder.path]))
            app.voiceRecoveryForTests = {}
            app.cacheEviction = CacheEvictionScheduler(store: CacheStore(locations: app.locations), log: app.log, limitBytes: { .max }, sleep: { _ in throw CancellationError() })
            if let file { _ = try await open(app, file, id: "a") }
            await app.start()
            return app
        }
        let app = try await launch()
        let moved = folder.appendingPathComponent("moved.voxclip", isDirectory: false), reused = folder.appendingPathComponent("reused.voxclip", isDirectory: false)
        let healthy = folder.appendingPathComponent("healthy.voxclip", isDirectory: false)
        for file in [moved, healthy] { try bytes(id: "a").write(to: file) }
        try bytes(id: "b").write(to: reused)
        let gone = folder.appendingPathComponent("gone.voxclip", isDirectory: false).path
        let absent = "/Volumes/VoxClip test \(UUID().uuidString)/a.voxclip"
        for (name, path) in [("Gone", gone), ("Reused", reused.path), ("Healthy", healthy.path), ("Unplugged", absent)] { try group(app, name, [.init(id: id("a"), path: path)]) }
        try group(app, "Draft", [.init(id: id("a"), path: nil)])
        let log = logReads(app)
        let editor = try await open(app, moved, id: "a")
        defer { editor.close() }
        try await waitUntil { paths(app)[0] == moved.path && paths(app)[1] == moved.path }
        for _ in 0..<2_400 where await log.files.count < 4 { try await Task.sleep(for: .milliseconds(25)) }
        for _ in 0..<20 { await Task.yield() }
        let expected = [moved.path, moved.path, healthy.path, absent, moved.path]
        #expect(paths(app) == expected)
        await app.flushSettings()
        #expect(paths(try await launch()) == expected)
        // The project moves again, and a double-click in Finder launches the app: it opens before the settings have loaded.
        let again = folder.appendingPathComponent("again.voxclip", isDirectory: false)
        try FileManager.default.moveItem(at: moved, to: again)
        let relaunched = try await launch(opening: again)
        defer { relaunched.shell.editor?.close() }
        try await waitUntil { paths(relaunched)[4] == again.path }
        #expect(paths(relaunched) == [again.path, again.path, healthy.path, absent, again.path])
    }

    @Test func aMemberChangedDuringItsCheckIsLeftAlone() async throws {
        let app = makeApp(), folder = try folder(), reads = Reads()
        defer { app.recentProjects.cancel(); try? FileManager.default.removeItem(at: folder) }
        app.recentProjects.readProject = { await reads.read($0) }
        let copy = folder.appendingPathComponent("copy.voxclip", isDirectory: false)
        try bytes(id: "a").write(to: copy)
        for name in ["located", "stale"] { try group(app, name, [.init(id: id("a"), path: "/listed-tests/\(name).voxclip")]) }
        let editor = try await open(app, copy, id: "a")
        defer { editor.close() }
        for _ in 0..<2_400 where await reads.started.count < 2 { try await Task.sleep(for: .milliseconds(25)) }
        #expect(await Set(reads.started) == ["located.voxclip", "stale.voxclip"])
        // Locate finds the first one before its check ends.
        app.shell.repairGroupPaths { $0.repairMembers { $0.path == "/listed-tests/located.voxclip" ? "/found/a.voxclip" : nil } }
        await reads.finish("located.voxclip", ("notFound", nil))
        await reads.finish("stale.voxclip", ("notFound", nil))
        try await waitUntil { paths(app)[1] == copy.path }
        #expect(paths(app) == ["/found/a.voxclip", copy.path])
    }
    #endif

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

    @Test func aLaterClickThatOnlyShowsRepairCancelsAPendingOpen() async throws {
        let app = makeApp(), shell = app.shell, reads = Reads()
        app.recentProjects.readProject = { await reads.read($0) }
        let slow = URL(fileURLWithPath: "/listed-tests/slow.voxclip", isDirectory: false), gone = URL(fileURLWithPath: "/listed-tests/gone.voxclip", isDirectory: false)
        app.recent = [slow, gone]
        app.recentProjects.fail(gone, read: "notFound")
        func click(_ url: URL) { shell.invokeShelf(shell.shelfRow(url: url), id: shell.recentIdentifier(url)) }
        func settle(_ count: Int) async throws { for _ in 0..<2_400 where await reads.started.count < count { try await Task.sleep(for: .milliseconds(25)) } }
        // Repair, then a click on Home: each takes back the open.
        for (count, later) in [(1, { click(gone) }), (2, { shell.choose(.home, byClick: true) })] {
            shell.repairID = nil
            click(slow)
            try await settle(count)
            later()
            await reads.finish("slow.voxclip", ("read", id("slow")))
            // AppKit can't open a document in the test host, so an open that went ahead leaves its error here.
            for _ in 0..<40 where shell.notice == nil { try await Task.sleep(for: .milliseconds(25)) }
            #expect(shell.notice == nil && shell.document == nil)
            #expect(shell.repairID == (count == 1 ? shell.recentIdentifier(gone) : nil))
        }
        // The file can still be opened.
        click(slow)
        try await settle(3)
        await reads.finish("slow.voxclip", ("read", id("slow")))
        try await waitUntil { shell.notice != nil }
        #expect(shell.notice != nil)
    }

    #if DEBUG
    @Test(.timeLimit(.minutes(5))) func aLaterClickWinsWhileTheOutgoingProjectSaves() async throws {
        let app = makeApp(), shell = app.shell, folder = try folder()
        defer { app.recentProjects.cancel(); try? FileManager.default.removeItem(at: folder) }
        let kept = folder.appendingPathComponent("c.voxclip", isDirectory: false), local = folder.appendingPathComponent("a.voxclip", isDirectory: false)
        let gone = folder.appendingPathComponent("b.voxclip", isDirectory: false)
        // C is open behind Home with an unsaved edit, and its drive is slow to save.
        let outgoing = VoxClipDocument(project: try JSONProjectStore.decode(bytes(id: "c")), demo: false)
        let type = UTType.voxclipProject.identifier
        let saved = await withCheckedContinuation { continuation in outgoing.save(to: kept, ofType: type, for: .saveOperation) { continuation.resume(returning: $0 == nil) } }
        try #require(saved)
        await shell.attachForTesting(outgoing, selection: .home, preview: nil)
        let editor = try #require(shell.editor)
        defer { shell.editor?.close() }
        outgoing.markEdited()
        let barrier = VoxClipDocument.WriteBarrier()
        outgoing.installWriteBarrier(barrier)
        app.recent = [local, gone]
        app.recentProjects.fail(gone, read: "notFound")
        // The second half of a click on A: its file is read, and it replaces C once C has saved.
        let incoming = VoxClipDocument(project: try JSONProjectStore.decode(bytes(id: "a")), demo: false)
        incoming.fileURL = local
        var opened: Bool?
        let click = Task { opened = await shell.replaceProject(with: incoming, refused: {}) }
        shell.openingListed = (local, click)
        let saving = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: barrier.arrived.wait(timeout: .now() + 60) == .success) }
        }
        #expect(saving && editor.isLeaving)
        // B is missing, so the click on it only shows its repair. Then the save succeeds.
        shell.invokeShelf(shell.shelfRow(url: gone), id: shell.recentIdentifier(gone))
        outgoing.installWriteBarrier(nil)
        barrier.release.signal()
        await click.value
        #expect(opened == false && shell.document === outgoing && shell.editor === editor && shell.showsHome)
        #expect(shell.repairID == shell.recentIdentifier(gone) && shell.notice == nil)
        #expect(!outgoing.isDocumentEdited, "the save went through")
        // C is as usable as before the click: nothing is frozen, it can be charged for, and the next switch goes ahead.
        #expect(!editor.isLeaving && !editor.projectSwitchLocked && !shell.holdsForPaidWork(incoming))
        let charge = editor.agentChat.holdCharge(.init(dispatch: AgentSkillDraft.Dispatch(), capture: {}, withdrawn: {}))
        #expect(charge != nil)
        if let charge { editor.agentChat.releaseCharge(charge) }
        #expect(await shell.replaceProject(with: incoming) && shell.document === incoming)
    }
    #endif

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
        try bytes(id: "a").write(to: URL(fileURLWithPath: original, isDirectory: false))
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

    /// `URL(fileURLWithPath:)` asks the disk whether the path is a folder, which hangs its thread on a share that stopped answering.
    @Test func everyFileURLSaysWhetherItIsAFolder() throws {
        let sources = try SharedResources.locate().root.deletingLastPathComponent().appendingPathComponent("apps/macos/Sources", isDirectory: true)
        var calls = 0
        for tree in ["VoxClip", "VoxClipCore"] {
            let files = try #require(FileManager.default.enumerator(at: sources.appendingPathComponent(tree, isDirectory: true), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                var from = text.startIndex
                while let call = text.range(of: "fileURLWithPath:", range: from..<text.endIndex) {
                    from = call.upperBound
                    calls += 1
                    // The rest of the call, up to its closing parenthesis.
                    var depth = 1
                    let rest = text[from...].prefix { character in
                        if character == "(" { depth += 1 } else if character == ")" { depth -= 1 }
                        return depth > 0
                    }
                    let line = text[..<from].count { $0 == "\n" } + 1
                    #expect(rest.contains("isDirectory:"), "\(file.lastPathComponent):\(line)")
                }
                #expect(!text.contains(".checkFileSystem"), "\(file.lastPathComponent)")
            }
        }
        #expect(calls > 50)
        // The list code Home draws from joins paths the same way.
        for file in ["HomeView", "RecentProjects", "ShelfRecovery", "ProjectGroups", "ProjectGroupsSection", "ExplorerView", "ExplorerOutline", "ExplorerActivity", "ExplorerLibrary", "ExportsList"] {
            let text = try String(contentsOf: sources.appendingPathComponent("VoxClip/\(file).swift", isDirectory: false), encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() where line.contains(".appendingPathComponent(") {
                #expect(line.contains("isDirectory:"), "\(file).swift:\(index + 1)")
            }
        }
        let library = try String(contentsOf: sources.appendingPathComponent("VoxClip/ExplorerLibrary.swift", isDirectory: false), encoding: .utf8)
        #expect(!library.contains("hasFile = row.outputURL.map { FileManager.default.fileExists"))
    }

    @Test(.timeLimit(.minutes(5))) func anOpeningProjectsMediaCheckPassesAStalledThumbnailCheck() async throws {
        let store = makeApp().projectStore, folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("p.voxclip", isDirectory: false)
        // Opening a pipe waits for its other end, like a file on a share that stopped answering.
        let stalled = folder.appendingPathComponent("stalled.mov", isDirectory: false), movie = folder.appendingPathComponent("movie.mov", isDirectory: false)
        try #require(mkfifo(stalled.path, 0o600) == 0)
        try Data([1, 2, 3, 4]).write(to: movie)
        var listed = try JSONProjectStore.decode(bytes(id: "listed")), opening = listed
        listed.media.source.absolutePath = stalled.path
        listed.media.source.sizeBytes = 0
        opening.media.source.absolutePath = movie.path
        opening.media.source.sizeBytes = 4
        opening.media.source.contentKey = try JSONProjectStore.contentKey(for: movie)
        let thumbnail = Task { [listed] in try? await store.resolveSource(for: listed, projectURL: project) }
        try await Task.sleep(for: .milliseconds(500))
        var found: URL?
        let editor = Task { [opening] in found = try? await store.resolveSource(for: opening, projectURL: project) }
        try await waitUntil { found != nil }
        #expect(found == movie)
        close(Darwin.open(stalled.path, O_WRONLY | O_NONBLOCK))
        _ = await thumbnail.value
        await editor.value
    }

    // MARK: C6

    /// The descriptors this process holds on files inside `folder`.
    private func watched(in folder: URL) -> [String] {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return (0..<min(getdtablesize(), 10_000)).compactMap { descriptor in
            guard fcntl(descriptor, F_GETFD) >= 0, fcntl(descriptor, F_GETPATH, &buffer) == 0 else { return nil }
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

    @Test(.timeLimit(.minutes(5))) func replacingWatchesKeepsUnderTheLimit() async throws {
        let folder = try folder(), watches = ShelfWatches()
        defer { watches.releaseAll(); try? FileManager.default.removeItem(at: folder) }
        // Each project has two files: its own and its video.
        func files(_ project: URL) -> [URL] { [project, project.appendingPathExtension("mov")] }
        let projects = (0..<61).map { folder.appendingPathComponent("p\($0).voxclip", isDirectory: false) }
        for file in projects.flatMap(files) { try Data().write(to: file) }
        // The open project and 20 Recent files, then every other listed project.
        watches.priority = Set(projects.prefix(21))
        for project in projects { await watches.watch(project, files: files(project)) { true } }
        let steady = watched(in: folder).count
        var peak = 0
        for round in 0..<4 {
            // Four projects are read at once, and each opens its new watches before it gives up the old ones.
            let reading = (0..<4).map { projects[(round * 4 + $0) % 21] }.map { project in
                Task { await watches.watch(project, files: files(project)) { peak = max(peak, watched(in: folder).count); return true } }
            }
            for task in reading { await task.value }
            // Closing is asynchronous.
            try await waitUntil { watched(in: folder).count <= steady }
        }
        #expect(steady > 42 && peak > steady && peak <= ShelfWatches.limit, "\(steady), then \(peak) descriptors")
        let held = Set(watched(in: folder).map { URL(filePath: $0).lastPathComponent })
        #expect(projects.prefix(21).flatMap(files).allSatisfy { held.contains($0.lastPathComponent) })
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
