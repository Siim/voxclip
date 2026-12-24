#if DEBUG
import AppKit
import CoreGraphics
import Foundation
import Observation
import Testing
@testable import VoxClip
@testable import VoxClipCore

/// RecentProjects skips re-decoding unchanged `.voxclip` files across refreshes and
/// `recheckFailed()`, never clears loaded poster frames to blank, and still updates when
/// a file changes, fails/recovers, its media moves/returns, or card display settings change.
@Suite("Recent projects caching", .serialized, .timeLimit(.minutes(2)), .offlineFixtures)
@MainActor struct RecentProjectsCachingTests {
    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("recent-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func makeApp(root: URL) -> AppModel {
        let app = AppModel(
            settingsStore: InMemoryTestSettings(),
            locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.appendingPathComponent("Data", isDirectory: true).path])
        )
        app.voiceRecoveryForTests = {}
        return app
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<800 where !condition() { try await Task.sleep(for: .milliseconds(25)) }
    }

    /// Creates a `.voxclip` bound to a copied `bars-1080p.mp4` video in `folder`.
    private func makeProjectWithVideo(in folder: URL, name: String, styleId: String = "vox-bold", title: String = "Initial Take") throws -> (projectURL: URL, videoURL: URL) {
        let shared = try SharedResources.locate().root
        let sourceVideo = shared.appendingPathComponent("fixtures/media/bars-1080p.mp4", isDirectory: false)
        let videoURL = folder.appendingPathComponent("\(name).mp4", isDirectory: false)
        try FileManager.default.copyItem(at: sourceVideo, to: videoURL)
        let size = (try FileManager.default.attributesOfItem(atPath: videoURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let contentKey = try JSONProjectStore.contentKey(for: videoURL)
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.appendingPathComponent("fixtures/projects/interview-take.voxclip", isDirectory: false)))
        project.id = UUID().uuidString.lowercased()
        project.title = title
        project.captions.styleId = styleId
        project.media.source.absolutePath = videoURL.path
        project.media.source.relativePath = videoURL.lastPathComponent
        project.media.source.sizeBytes = size
        project.media.source.contentKey = contentKey
        project.media.source.durationSeconds = 2
        project.media.source.video = MediaVideo(width: 1920, height: 1080, frameRate: 30, rotationDegrees: 0)
        let projectURL = folder.appendingPathComponent("\(name).voxclip", isDirectory: false)
        try JSONProjectStore.encode(project).write(to: projectURL)
        return (projectURL, videoURL)
    }

    @Test func unchangedRefreshAndRecheckDoNotRedecodeOrClearFrame() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = makeApp(root: folder)
        let cache = app.recentProjects
        defer { cache.cancel() }

        let (projectURL, _) = try makeProjectWithVideo(in: folder, name: "take-one")
        app.recent = [projectURL]
        cache.refresh(app.recent)
        try await waitUntil { cache.items[projectURL] != nil && cache.frames[projectURL] != nil && cache.cards[projectURL] != nil }
        try #require(cache.decodeCount == 1)
        let firstFrame = try #require(cache.frames[projectURL])
        let firstCard = try #require(cache.cards[projectURL])

        var frameCleared = false
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                await withCheckedContinuation { continuation in
                    withObservationTracking {
                        if cache.frames[projectURL] == nil { frameCleared = true }
                    } onChange: {
                        continuation.resume()
                    }
                }
                if cache.frames[projectURL] == nil { frameCleared = true }
            }
        }
        defer { watcher.cancel() }

        cache.refresh(app.recent)
        try await Task.sleep(for: .milliseconds(250))
        cache.recheckFailed()
        try await Task.sleep(for: .milliseconds(250))

        #expect(cache.decodeCount == 1, "Unchanged refresh/recheck decoded project \(cache.decodeCount) times")
        #expect(!frameCleared, "Loaded poster frame was cleared to nil during unchanged refresh")
        #expect(cache.frames[projectURL] === firstFrame)
        #expect(cache.cards[projectURL] === firstCard)
    }

    @Test func togglingPlaceholderWordsRedrawsCardWithoutRedecodingOrClearingFrame() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = makeApp(root: folder)
        let cache = app.recentProjects
        defer { cache.cancel() }

        let (projectURL, _) = try makeProjectWithVideo(in: folder, name: "words-toggle")
        app.recent = [projectURL]
        cache.refresh(app.recent)
        try await waitUntil { cache.items[projectURL] != nil && cache.frames[projectURL] != nil && cache.cards[projectURL] != nil }
        try #require(cache.decodeCount == 1)
        let beforeCard = try #require(cache.cards[projectURL])
        let beforeFrame = try #require(cache.frames[projectURL])

        app.settings.values["general.showPlaceholderWords"] = .bool(false)
        cache.refresh(app.recent)
        try await waitUntil { cache.cards[projectURL] != nil && cache.cards[projectURL] !== beforeCard }

        #expect(cache.decodeCount == 1, "Toggling placeholder words re-decoded project (\(cache.decodeCount))")
        #expect(cache.cards[projectURL] !== beforeCard)
        #expect(cache.frames[projectURL] === beforeFrame)
    }

    @Test func modifiedProjectAndMovedOrRestoredMediaStillUpdate() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = makeApp(root: folder)
        let cache = app.recentProjects
        defer { cache.cancel() }

        let (projectURL, videoURL) = try makeProjectWithVideo(in: folder, name: "mutable", title: "First Title")
        app.recent = [projectURL]
        cache.refresh(app.recent)
        try await waitUntil { cache.items[projectURL]?.title == "First Title" && cache.frames[projectURL] != nil }
        let baselineDecodes = cache.decodeCount
        try #require(baselineDecodes == 1)

        // Modifying the `.voxclip` file triggers one re-decode and updates the title without blinking the frame blank.
        var edited = try JSONProjectStore.decode(Data(contentsOf: projectURL))
        edited.title = "Renamed Title"
        try JSONProjectStore.encode(edited).write(to: projectURL)
        cache.recheckFailed()
        try await waitUntil { cache.items[projectURL]?.title == "Renamed Title" }
        #expect(cache.decodeCount == baselineDecodes + 1)
        #expect(cache.frames[projectURL] != nil)

        // Moving the video away marks media missing; a repeat recheck while still missing does not re-decode.
        let parked = folder.appendingPathComponent("parked.mp4", isDirectory: false)
        try FileManager.default.moveItem(at: videoURL, to: parked)
        cache.recheckFailed()
        try await waitUntil { cache.status(projectURL) == .missing }
        #expect(cache.frames[projectURL] == nil)
        let missingDecodes = cache.decodeCount
        cache.recheckFailed()
        try await Task.sleep(for: .milliseconds(250))
        #expect(cache.decodeCount == missingDecodes, "Repeat recheck with unchanged missing media re-decoded project")

        // Moving the video back restores `.none` status and reloads the poster frame.
        try FileManager.default.moveItem(at: parked, to: videoURL)
        cache.recheckFailed()
        try await waitUntil { cache.status(projectURL) == .none && cache.frames[projectURL] != nil }
        #expect(cache.status(projectURL) == .none)
        #expect(cache.frames[projectURL] != nil)
    }

    @Test func failedRowStillRetriesAndRecovers() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = makeApp(root: folder)
        let cache = app.recentProjects
        defer { cache.cancel() }

        let projectURL = folder.appendingPathComponent("appears-later.voxclip", isDirectory: false)
        app.recent = [projectURL]
        cache.refresh(app.recent)
        try await waitUntil { cache.fileState(projectURL) == .projectMissing }

        let shared = try SharedResources.locate().root
        let fixture = try Data(contentsOf: shared.appendingPathComponent("fixtures/projects/interview-take.voxclip", isDirectory: false))
        try fixture.write(to: projectURL)
        cache.recheckFailed()
        try await waitUntil { cache.items[projectURL] != nil && cache.failed[projectURL] == nil }
        #expect(cache.items[projectURL] != nil)
        #expect(cache.failed[projectURL] == nil)
    }

    @Test func defaultStyleChangeRedecodesOffStyleWithoutClearingFrame() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = makeApp(root: folder)
        let cache = app.recentProjects
        defer { cache.cancel() }

        let (projectURL, _) = try makeProjectWithVideo(in: folder, name: "off-style", styleId: "off")
        app.settings.values["captions.defaultStyleId"] = .string("vox-highlight")
        app.recent = [projectURL]
        cache.refresh(app.recent)
        try await waitUntil { cache.items[projectURL]?.styleId == "vox-highlight" && cache.frames[projectURL] != nil }
        let beforeFrame = try #require(cache.frames[projectURL])
        let beforeDecodes = cache.decodeCount

        app.settings.values["captions.defaultStyleId"] = .string("vox-bold")
        cache.refresh(app.recent)
        try await waitUntil { cache.items[projectURL]?.styleId == "vox-bold" }

        #expect(cache.decodeCount == beforeDecodes + 1)
        #expect(cache.frames[projectURL] === beforeFrame)
    }

    @Test func inPlaceWriteSeenByFileWatchStillRedecodesEvenWithSameSizeAndMtime() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = makeApp(root: folder)
        let cache = app.recentProjects
        defer { cache.cancel() }

        let (projectURL, _) = try makeProjectWithVideo(in: folder, name: "watched", title: "Title AAAA")
        app.recent = [projectURL]
        cache.refresh(app.recent)
        try await waitUntil { cache.items[projectURL]?.title == "Title AAAA" && cache.frames[projectURL] != nil }
        let initialDecodes = cache.decodeCount
        let attrs = try FileManager.default.attributesOfItem(atPath: projectURL.path)
        let originalMtime = try #require(attrs[.modificationDate] as? Date)
        let originalSize = (attrs[.size] as? NSNumber)?.intValue ?? 0

        // Overwrite in place with exact same byte length and restore original modification date.
        var edited = try JSONProjectStore.decode(Data(contentsOf: projectURL))
        edited.title = "Title BBBB"
        let bytes = try JSONProjectStore.encode(edited)
        try #require(bytes.count == originalSize)
        let handle = try FileHandle(forWritingTo: projectURL)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: bytes)
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: originalMtime], ofItemAtPath: projectURL.path)

        try await waitUntil { cache.items[projectURL]?.title == "Title BBBB" }
        #expect(cache.items[projectURL]?.title == "Title BBBB")
        #expect(cache.decodeCount == initialDecodes + 1)
    }
}
#endif
