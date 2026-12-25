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

    /// The card seam's calls. While holding, a call waits for `release` whatever cancellation says, as a drawing already
    /// under way does; `returned` counts the held calls that came back.
    private final class Renders: Sendable {
        private struct State {
            var holding = false, released = false
            var held = 0, returned = 0
            var waiting: [CheckedContinuation<Void, Never>] = []
        }
        private let state = Mutex(State())
        var held: Int { state.withLock { $0.held } }
        var returned: Int { state.withLock { $0.returned } }
        func hold(_ holding: Bool) { state.withLock { $0.holding = holding } }
        func draw(_ image: CGImage) async -> CGImage? {
            let waits = state.withLock { state in
                guard state.holding, !state.released else { return false }
                state.held += 1
                return true
            }
            guard waits else { return image }
            await withCheckedContinuation { continuation in
                let resume = state.withLock { state in
                    if state.released { return true }
                    state.waiting.append(continuation)
                    return false
                }
                if resume { continuation.resume() }
            }
            state.withLock { $0.returned += 1 }
            return image
        }
        func release() {
            let waiting = state.withLock { state in
                state.released = true
                defer { state.waiting = [] }
                return state.waiting
            }
            for continuation in waiting { continuation.resume() }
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

    /// A refresh cancelled while its card is still being drawn never clears the picture a later refresh put in: the
    /// audio-only version's load, let go last, leaves the restored video's poster (review 2b B10).
    @Test func aCancelledAudioOnlyRefreshNeverClearsANewerPicture() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = makeApp(in: folder)
        app.loadCatalogue()
        let recent = app.recentProjects
        defer { recent.cancel() }
        let (url, project) = try makeProject(in: folder)
        let picture = try image(0.5), card = try image(0.7)
        let renders = Renders()
        recent.loadPoster = { _, _ in .frame(picture) }
        recent.drawCardImage = { _ in await renders.draw(card) }
        recent.refresh([url])
        try #require(await TestDeadline.until(timeout: .seconds(50)) { recent.frames[url] === picture && recent.cards[url] != nil })
        // The project becomes audio-only: its refresh takes the picture away, and its card is held mid-drawing.
        renders.hold(true)
        var audioOnly = project
        audioOnly.media.source.video = nil
        audioOnly.title = "Audio only"
        try JSONProjectStore.encode(audioOnly).write(to: url)
        try #require(await TestDeadline.until(timeout: .seconds(50)) { renders.held >= 1 })
        #expect(recent.frames[url] == nil, "an audio-only project shows no picture")
        // The video comes back: that refresh cancels the held one and puts the picture back.
        renders.hold(false)
        try JSONProjectStore.encode(project).write(to: url)
        try #require(await TestDeadline.until(timeout: .seconds(50)) { recent.frames[url] === picture && recent.items[url]?.hasVideo == true })
        // The cancelled drawing ends last.
        let held = renders.held
        renders.release()
        try #require(await TestDeadline.until(timeout: .seconds(50)) { renders.returned == held })
        for _ in 0..<20 { await Task.yield() }
        #expect(recent.frames[url] === picture, "the cancelled audio-only refresh left the newer picture")
    }
}
#endif
