#if DEBUG
import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import VoxClip
@testable import VoxClipCore

/// A recent project's poster frame keeps its old picture while a refresh reads the project and its frame again, so Home
/// never blinks blank; every refresh still loads the frame, so a cancelled load never pins an old picture (review 1).
@Suite(.serialized, .timeLimit(.minutes(2)), .offlineFixtures)
@MainActor struct RecentProjectsFrameTests {
    /// The poster seam's calls: what the tile showed when each began, and a call that waits until its load is cancelled.
    private final class Posters: Sendable {
        private struct State {
            var calls = 0
            var shownAtCall: [Bool] = []
            var waiting: CheckedContinuation<Void, Never>?
            var cancelled = false
        }
        private let state = Mutex(State())
        var calls: Int { state.withLock { $0.calls } }
        var shownAtCall: [Bool] { state.withLock { $0.shownAtCall } }
        func begin(shown: Bool) -> Int {
            state.withLock { $0.calls += 1; $0.shownAtCall.append(shown); return $0.calls }
        }
        /// Returns once the calling load is cancelled.
        func waitForCancellation() async {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let resume: Bool = state.withLock { state in
                        if state.cancelled { return true }
                        state.waiting = continuation
                        return false
                    }
                    if resume { continuation.resume() }
                }
            } onCancel: {
                state.withLock { state in
                    state.cancelled = true
                    let waiting = state.waiting
                    state.waiting = nil
                    return waiting
                }?.resume()
            }
        }
    }

    private func image(_ gray: CGFloat) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: gray, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        return try #require(context.makeImage())
    }

    /// A `.voxclip` with video, bound to a copy of `bars-1080p.mp4` in `folder`, so its media resolves.
    private func makeProject(in folder: URL) throws -> (url: URL, project: Project) {
        let shared = try SharedResources.locate().root
        let video = folder.appendingPathComponent("take.mp4")
        try FileManager.default.copyItem(at: shared.appendingPathComponent("fixtures/media/bars-1080p.mp4"), to: video)
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        project.id = UUID().uuidString.lowercased()
        project.title = "Take"
        project.media.source.absolutePath = video.path
        project.media.source.relativePath = video.lastPathComponent
        project.media.source.sizeBytes = (try FileManager.default.attributesOfItem(atPath: video.path)[.size] as? NSNumber)?.int64Value ?? 0
        project.media.source.contentKey = try JSONProjectStore.contentKey(for: video)
        project.media.source.durationSeconds = 2
        project.media.source.video = MediaVideo(width: 1920, height: 1080, frameRate: 30)
        let url = folder.appendingPathComponent("take.voxclip")
        try JSONProjectStore.encode(project).write(to: url)
        return (url, project)
    }

    private func makeApp(in folder: URL) -> AppModel {
        let app = AppModel(settingsStore: InMemoryTestSettings(),
                           locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": folder.appendingPathComponent("Data").path]))
        app.voiceRecoveryForTests = {}
        return app
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("recent-frames-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func aRefreshOfAnUnchangedProjectNeverBlanksItsPicture() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = makeApp(in: folder)
        let recent = app.recentProjects
        defer { recent.cancel() }
        let (url, _) = try makeProject(in: folder)
        let picture = try image(0.5)
        let posters = Posters()
        recent.loadPoster = { [weak recent] item, _ in
            _ = posters.begin(shown: await MainActor.run { recent?.frames[item.url] != nil })
            return .frame(picture)
        }
        recent.refresh([url])
        try #require(await TestDeadline.until(timeout: .seconds(50)) { recent.frames[url] === picture })
        // The first load's task is over once its frame is in; a refresh reads the project and its frame again.
        recent.refresh([url])
        try #require(await TestDeadline.until(timeout: .seconds(50)) { posters.calls == 2 })
        try #require(await TestDeadline.until(timeout: .seconds(50)) { recent.frames[url] === picture })
        #expect(posters.shownAtCall == [false, true], "the picture stays while the refresh loads it again")
        #expect(recent.status(url) == .none)
    }

    /// A save while the new picture loads cancels that load; the next read loads it again, so the picture that lands is the
    /// new one and never the one from before the edits.
    @Test func aChangedPictureArrivesAfterACancelledLoad() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = makeApp(in: folder)
        let recent = app.recentProjects
        defer { recent.cancel() }
        var (url, project) = try makeProject(in: folder)
        let old = try image(0.2), stale = try image(0.4), new = try image(0.8)
        let posters = Posters()
        recent.loadPoster = { [weak recent] item, _ in
            switch posters.begin(shown: await MainActor.run { recent?.frames[item.url] != nil }) {
            case 1: return .frame(old)
            case 2:
                await posters.waitForCancellation()
                return .frame(stale)
            default: return .frame(new)
            }
        }
        recent.refresh([url])
        try #require(await TestDeadline.until(timeout: .seconds(50)) { recent.frames[url] === old })
        // An edit on disk: the file watch reads the project again, and its new frame is held while loading.
        project.title = "Edited"
        try JSONProjectStore.encode(project).write(to: url)
        try #require(await TestDeadline.until(timeout: .seconds(50)) { posters.calls >= 2 })
        #expect(recent.frames[url] === old, "the old picture stays while the new one loads")
        // A second save cancels that load (the second call returns only when cancelled); the read after it loads the frame
        // again. One save can reach the watch as more than one event, so a call more is allowed.
        project.title = "Edited again"
        try JSONProjectStore.encode(project).write(to: url)
        try #require(await TestDeadline.until(timeout: .seconds(50)) { recent.frames[url] === new && recent.items[url]?.title == "Edited again" })
        #expect(posters.calls >= 3)
        #expect(posters.shownAtCall.first == false && posters.shownAtCall.dropFirst().allSatisfy { $0 }, "never blank between the pictures")
    }
}
#endif
