@preconcurrency import AVFoundation
import Foundation
import Synchronization
import Testing
import VoxClipCore
@testable import VoxClipMedia
import VoxClipSceneClient

// The drawer's log, its helpers' numbers and the controller's test hooks are in test builds only (DEBUG).
#if DEBUG
/// A scene in the preview (scene plan 4b, step 4): the player keeps it through every kind of update, says what it lacks,
/// draws after edits go quiet and only while paused, the playhead first, and shows a paused frame as soon as it is drawn.
/// The recording is the composite tests' (made from an approved generated photo).
@Suite(.serialized, .enabled(if: ScenesHost.canDrawPages, ScenesHost.noWindowServer), .timeLimit(.minutes(30)))
@MainActor struct ScenePreviewTests {
    /// The scenes of the instructions the player's item composes with.
    static func scenes(_ controller: PreviewPlayerController) -> [SceneFrames?] {
        (controller.player.currentItem?.videoComposition?.instructions ?? []).compactMap { $0 as? RenderInstruction }.map(\.scene)
    }

    /// The scene states the controller sends, as they arrive.
    @MainActor final class States {
        private(set) var all: [PreviewSceneState] = []
        private var task: Task<Void, Never>?
        init(_ controller: PreviewPlayerController) {
            task = Task { @MainActor [weak self] in
                for await event in controller.events { if case .scene(let state) = event { self?.all.append(state) } }
            }
        }
        func stop() { task?.cancel() }
    }

    /// Waits up to `seconds` for `condition`.
    static func until(_ seconds: Double, _ condition: () -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > end { return false }
            try await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    /// A fresh data folder that holds the `good` page, allowed unless `allow` is false.
    static func data(allow: Bool = true, page: String = "good") throws -> (root: URL, digest: String) {
        let root = ScenesFixture.temporary("data")
        let assets = SceneAssets(root: root.appendingPathComponent("Scenes", isDirectory: true))
        let digest = try assets.store(ScenesFixture.page(page))
        if allow { try assets.allow(digest) }
        return (root, digest)
    }

    /// The picture the paused player shows, read through `output` once a new one comes (nil if none comes in `seconds`).
    static func pausedPicture(_ output: AVPlayerItemVideoOutput, _ controller: PreviewPlayerController, seconds: Double = 20) async throws -> [UInt8]? {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            let time = controller.player.currentTime()
            var shownAt = CMTime.invalid
            // Only a picture for the time the player is at: an older one may still be waiting in the output.
            if output.hasNewPixelBuffer(forItemTime: time), let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &shownAt),
               abs(shownAt.seconds - time.seconds) < 0.5 / 30 {
                return packed(buffer)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    /// The picture a preview of `request` shows paused on rendered frame `frame`, through a video output of its own, with
    /// the controller still open (its output attached) for more pictures.
    static func paused(_ request: RenderRequest, at frame: Int, quiet: Duration = .seconds(2)) async throws
        -> (controller: PreviewPlayerController, output: AVPlayerItemVideoOutput, picture: [UInt8]) {
        let controller = PreviewPlayerController()
        controller.sceneDrawer.quiet = quiet
        try await controller.load(request)
        let item = try #require(controller.player.currentItem)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(output)
        #expect(try await until(10) { item.status == .readyToPlay })
        try await controller.seek(to: Double(frame) / 30, exact: true)
        let picture = try #require(try await pausedPicture(output, controller))
        return (controller, output, picture)
    }

    /// Pixels of rows `rows` that differ by more than 2 in a channel.
    static func differing(_ a: [UInt8], _ b: [UInt8], rows: Range<Int>) -> Int {
        let w = SceneCompositeTests.size.width
        var n = 0
        for y in rows { for x in 0..<w { let i = (y * w + x) * 4; if (0..<3).contains(where: { abs(Int(a[i + $0]) - Int(b[i + $0])) > 2 }) { n += 1 } } }
        return n
    }

    /// A caption-only edit reuses the composition, and the scene stays in it; a changed scene builds a new item.
    @Test func everyUpdateKeepsTheScene() async throws {
        var request = try await SceneCompositeTests.request(layers: [.front])
        let controller = PreviewPlayerController()
        defer { controller.close() }
        try await controller.load(request)
        let first = try #require(Self.scenes(controller).first ?? nil)
        let item = controller.player.currentItem
        request.placement = CaptionPosition(x: 0.5, y: 0.3)
        try await controller.update(request, debounce: .zero)
        #expect(controller.player.currentItem === item, "a caption-only edit reuses the item")
        #expect(!Self.scenes(controller).isEmpty && Self.scenes(controller).allSatisfy { $0 === first }, "and keeps its scene")
        // Another colour in the scene's data is another scene: a new item with new keys.
        var changed = try await SceneCompositeTests.request(layers: [.front], data: ["run": "update"])
        changed.placement = request.placement
        try await controller.update(changed, debounce: .zero)
        #expect(controller.player.currentItem !== item)
        let next = try #require(Self.scenes(controller).first ?? nil)
        #expect(next.keys != first.keys)
    }

    /// Without a variant, without this Mac's OK, without its folder: the state says so, and no helper starts.
    @Test func thePreviewSaysWhatItLacks() async throws {
        let controller = PreviewPlayerController()
        defer { controller.close() }
        controller.sceneDrawer.quiet = .milliseconds(100)
        var plain = try await SceneCompositeTests.request(layers: [.front])
        plain.scene = nil
        plain.sceneMadeFor = [.portrait]
        try await controller.load(plain)
        #expect(controller.sceneState == .noVariant(madeFor: [.portrait]))
        plain.sceneMadeFor = []
        try await controller.load(plain)
        #expect(controller.sceneState == .none)
        let unallowed = try Self.data(allow: false)
        try await controller.load(SceneCompositeTests.request(layers: [.front], dataFolder: unallowed.root))
        #expect(try await Self.until(10) { controller.sceneState == .needsOK }, "\(controller.sceneState)")
        let gone = try Self.data()
        try FileManager.default.removeItem(at: SceneAssets(root: gone.root.appendingPathComponent("Scenes")).folder(gone.digest))
        try await controller.load(SceneCompositeTests.request(layers: [.front], dataFolder: gone.root))
        #expect(try await Self.until(10) { controller.sceneState == .unavailable("The scene's files are not on this Mac.") }, "\(controller.sceneState)")
        try await Task.sleep(for: .milliseconds(500))
        #expect(controller.sceneDrawer.helperPIDs.isEmpty, "no helper for a scene that can't be shown")
    }

    /// Switching the graphics off says no more what shapes they were made for, also when nothing else changes and the
    /// preview keeps its composition (an update).
    @Test func madeForGoesWhenTheSceneIsSwitchedOff() async throws {
        let controller = PreviewPlayerController()
        defer { controller.close() }
        var plain = try await SceneCompositeTests.request(layers: [.front])
        plain.scene = nil
        plain.sceneMadeFor = [.portrait]
        try await controller.load(plain)
        #expect(controller.sceneState == .noVariant(madeFor: [.portrait]))
        plain.sceneMadeFor = []
        try await controller.update(plain, debounce: .zero)
        #expect(controller.sceneState == .none, "\(controller.sceneState)")
    }

    /// Another writer (an export) draws what the paused preview lacks while its edits are going quiet (review 4b, 15): the
    /// drawer finds nothing left to draw, sees that the paused picture lacked its graphic, and composes it again, without
    /// anyone setting the composition by hand; then it is ready and its session closed.
    @Test func whatAnotherWriterDrewShowsInThePausedPicture() async throws {
        let data = try Self.data()
        let request = try await SceneCompositeTests.request(layers: [.front], dataFolder: data.root)
        var plainRequest = request
        plainRequest.scene = nil
        let plain = try await Self.paused(plainRequest, at: 50)
        plain.controller.close()
        let opened = ContinuousClock.now
        let (controller, output, first) = try await Self.paused(request, at: 50, quiet: .seconds(90))
        defer { controller.close() }
        #expect(Self.differing(first, plain.picture, rows: 850..<900) < 50, "not drawn yet")
        let export = try #require(try await SceneFrames.make(request))
        try await export.prepare()
        try #require(ContinuousClock.now - opened < .seconds(80), "the export drew within the preview's quiet (else this proves nothing)")
        var titled = false
        let end = Date().addingTimeInterval(240)
        while !titled, Date() < end {
            guard let shown = try await Self.pausedPicture(output, controller, seconds: 10) else { continue }
            titled = Self.differing(shown, plain.picture, rows: 850..<900) > 1_000
        }
        #expect(titled, "the paused picture comes again with its graphic: \(controller.sceneDrawer.log)")
        #expect(controller.sceneState == .ready)
        #expect(!controller.sceneDrawer.log.contains { $0.hasPrefix("frame") || $0.hasPrefix("chunk") }, "nothing drawn twice")
        #expect(try await Self.until(10) { controller.sceneDrawer.helperPIDs.allSatisfy { !alive($0) } })
    }

    /// Drawing waits until the edits are quiet and the preview is paused; the paused frame comes first, by itself, and
    /// shows as soon as it is drawn; then its chunk, then the other; the state climbs to ready.
    @Test func aPausedFrameIsDrawnFirstAndShownAtOnce() async throws {
        let data = try Self.data()
        let request = try await SceneCompositeTests.request(layers: [.front], dataFolder: data.root)
        var plainRequest = request
        plainRequest.scene = nil
        let plain = try await Self.paused(plainRequest, at: 50)
        plain.controller.close()
        let before = ContinuousClock.now
        // Frame 50 is frame 35 of the group: its second chunk.
        let (controller, output, first) = try await Self.paused(request, at: 50)
        defer { controller.close() }
        let watch = States(controller)
        defer { watch.stop() }
        // Not drawn yet: the frame as without the scene, never an old picture.
        #expect(Self.differing(first, plain.picture, rows: 0..<960) < 50, "not drawn yet: the plain frame")
        #expect(try await Self.until(600) { controller.sceneDrawer.log.contains("frame 50") }, "\(controller.sceneDrawer.log)")
        let shown = try #require(try await Self.pausedPicture(output, controller), "the paused frame is composed again")
        #expect(Self.differing(shown, plain.picture, rows: 850..<900) > 1_000, "the title shows")
        #expect(Self.differing(shown, plain.picture, rows: 0..<840) < 50, "and nothing else changed")
        #expect(controller.sceneRecomposesForTest >= 1)
        #expect(try await Self.until(600) { controller.sceneState == .ready }, "\(controller.sceneState) \(controller.sceneDrawer.log)")
        #expect(controller.sceneDrawer.log == ["open 0", "frame 50", "chunk 0:1", "chunk 0:0"])
        let started = try #require(controller.sceneDrawer.firstDrawAt)
        #expect(started - before >= .seconds(2), "drawing waited for the quiet: \(started - before)")
        let fractions = watch.all.compactMap { if case .drawing(let f) = $0 { f } else { nil } }
        #expect(fractions.contains(0.5) && zip(fractions, fractions.dropFirst()).allSatisfy { $0 < $1 }, "\(watch.all)")
        #expect(watch.all.last == .ready)
        // The scene is made: the warm session closes.
        #expect(try await Self.until(10) { controller.sceneDrawer.helperPIDs.allSatisfy { !alive($0) } })
    }

    /// A chunk the compositor finds damaged says so to the drawer (review 4b, 14): the state goes back to drawing, the
    /// chunk is drawn again and the paused picture is composed again with its graphic.
    @Test func aDamagedChunkIsDrawnAgain() async throws {
        let data = try Self.data()
        let request = try await SceneCompositeTests.request(layers: [.front], dataFolder: data.root)
        var plainRequest = request
        plainRequest.scene = nil
        let plain = try await Self.paused(plainRequest, at: 40)
        plain.controller.close()
        let (controller, output, _) = try await Self.paused(request, at: 50)
        defer { controller.close() }
        #expect(try await Self.until(600) { controller.sceneState == .ready }, "\(controller.sceneState) \(controller.sceneDrawer.log)")
        let scene = try #require(Self.scenes(controller).first ?? nil)
        // Frame 40 is in the group's first chunk, which nothing has read yet.
        let key = scene.keys[0].value, url = scene.store.file(key, .front, chunk: 0)
        var bytes = try Data(contentsOf: url)
        bytes[0] = UInt8(ascii: "X")
        try FileManager.default.removeItem(at: url)
        try bytes.write(to: url)
        let drawn = controller.sceneDrawer.log.count
        try await controller.seek(to: 40.0 / 30, exact: true)
        #expect(try await Self.until(300) { controller.sceneDrawer.log.count > drawn && controller.sceneState == .ready },
                "\(controller.sceneState) \(controller.sceneDrawer.log)")
        #expect(scene.store.hasChunk(key, .front, chunk: 0), "drawn again")
        // The paused picture comes again with the title, composed by the preview itself.
        var titled = false
        let end = Date().addingTimeInterval(60)
        while !titled, Date() < end, let shown = try await Self.pausedPicture(output, controller, seconds: 10) {
            titled = Self.differing(shown, plain.picture, rows: 850..<900) > 1_000
        }
        #expect(titled, "the title shows again")
    }

    /// Another colour draws new graphics and the old picture never shows again; going back (Undo) shows the first version
    /// at once, from the cache: no drawing, no helper.
    @Test func undoShowsTheFirstVersionAtOnceFromTheCache() async throws {
        let data = try Self.data()
        let first = try await SceneCompositeTests.request(layers: [.front], data: ["run": "undo"], dataFolder: data.root)
        let red = try await SceneCompositeTests.request(layers: [.front], data: ["run": "undo", "colors": ["text": "#ff3030", "accent": "#5167fc"]],
                                                         dataFolder: data.root)
        var plainRequest = first
        plainRequest.scene = nil
        let plain = try await Self.paused(plainRequest, at: 50)
        plain.controller.close()
        let (controller, _, _) = try await Self.paused(first, at: 50, quiet: .milliseconds(100))
        defer { controller.close() }
        let watch = States(controller)
        defer { watch.stop() }
        #expect(try await Self.until(600) { controller.sceneState == .ready }, "\(controller.sceneState)")
        let drawn = try #require(try await Self.freshPicture(controller), "the drawn first version")
        #expect(Self.differing(drawn, plain.picture, rows: 850..<900) > 1_000)
        // The red title: a new item with nothing drawn for it yet, so the plain frame, never the white title.
        controller.sceneDrawer.quiet = .seconds(2)
        try await controller.update(red, debounce: .zero)
        let waiting = try #require(try await Self.freshPicture(controller))
        #expect(Self.differing(waiting, plain.picture, rows: 0..<960) < 50, "not the old picture")
        #expect(try await Self.until(600) { controller.sceneState == .ready }, "\(controller.sceneState)")
        let redTitle = try #require(try await Self.freshPicture(controller))
        #expect(Self.differing(redTitle, drawn, rows: 850..<900) > 1_000, "the red title")
        let (helpers, made, events) = (controller.sceneDrawer.helperPIDs.count, controller.sceneDrawer.log.count, watch.all.count)
        // Undo: the first version again, shown at once from the cache.
        controller.sceneDrawer.quiet = .milliseconds(100)
        try await controller.update(first, debounce: .zero)
        let back = try #require(try await Self.freshPicture(controller))
        #expect(Self.differing(back, drawn, rows: 0..<960) < 50, "the first version, from the cache")
        try await Task.sleep(for: .seconds(2))
        #expect(controller.sceneState == .ready && !watch.all.dropFirst(events).contains { if case .drawing = $0 { true } else { false } },
                "never drawing again: \(watch.all.dropFirst(events))")
        #expect(controller.sceneDrawer.log.count == made && controller.sceneDrawer.helperPIDs.count == helpers,
                "nothing drawn, no helper: \(controller.sceneDrawer.log)")
    }

    /// The paused picture composed afresh (the item's composition set again) and read through a new video output.
    static func freshPicture(_ controller: PreviewPlayerController) async throws -> [UInt8]? {
        let item = try #require(controller.player.currentItem)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(output)
        defer { item.remove(output) }
        #expect(try await until(10) { item.status == .readyToPlay })
        item.videoComposition = item.videoComposition?.mutableCopy() as? AVVideoComposition
        return try await pausedPicture(output, controller)
    }

    /// While the preview plays nothing is drawn; once it is paused the drawing goes on, and a helper that crashes is
    /// started once more.
    @Test func nothingIsDrawnWhilePlayingAndACrashIsSurvived() async throws {
        let data = try Self.data()
        let request = try await SceneCompositeTests.request(layers: [.front], data: ["run": "playing"], dataFolder: data.root)
        let controller = PreviewPlayerController()
        defer { controller.close() }
        controller.sceneDrawer.quiet = .milliseconds(200)
        try await controller.load(request)
        controller.play()
        try await Task.sleep(for: .milliseconds(1_500))
        #expect(controller.isPlaying && controller.sceneDrawer.log.isEmpty, "nothing drawn while playing: \(controller.sceneDrawer.log)")
        #expect(controller.sceneState == .drawing(0))
        controller.pause()
        #expect(try await Self.until(600) { controller.sceneDrawer.helperPIDs.count == 1 })
        let pid = try #require(controller.sceneDrawer.helperPIDs.first)
        #expect(kill(pid, SIGKILL) == 0, "the helper this test's preview started, by its number")
        #expect(try await Self.until(600) { controller.sceneState == .ready }, "\(controller.sceneState) \(controller.sceneDrawer.log)")
        #expect(controller.sceneDrawer.helperPIDs.count == 2, "started once more: \(controller.sceneDrawer.log)")
    }

    /// A page that breaks a limit while the preview draws gives the clip back: the state says why and the scene no
    /// longer hides anything.
    @Test func aPageThatBreaksALimitInThePreviewGivesTheClipBack() async throws {
        let data = try Self.data(page: "runaway")
        var request = try await SceneCompositeTests.request(layers: [.front], dataFolder: data.root)
        let scene = try #require(request.scene)
        request.scene = SceneRenderInput(sceneId: scene.sceneId, asset: data.digest, folder: SceneRenderInput.folder(asset: data.digest, dataRoot: data.root),
                                         cache: scene.cache, layers: [.front], shape: .portrait, beats: scene.beats,
                                         groups: [SceneGroup(frames: 15..<75, beats: [SceneBeatTime(id: "months", start: 0, end: 2)],
                                                             data: ScenesFixture.json(["mode": "loop"]))],
                                         fps: 30, frameCount: 90, width: 1080, height: 1920, captions: .hidden)
        let controller = PreviewPlayerController()
        defer { controller.close() }
        controller.sceneDrawer.quiet = .milliseconds(100)
        try await controller.load(request)
        try await controller.seek(to: 1, exact: true)
        let words = "At frame 15, seek used more than 1 s of processor time. VoxClip stopped the page."
        #expect(try await Self.until(300) { controller.sceneState == .unavailable(words) }, "\(controller.sceneState) \(controller.sceneDrawer.log)")
        let shown = try #require(Self.scenes(controller).first ?? nil)
        #expect(shown.problem == words)
        #expect(!shown.hidesCaptions(at: CMTime(value: 30, timescale: 30), size: CGSize(width: 540, height: 960)), "the captions come back")
        #expect(controller.sceneRecomposesForTest >= 1, "and the paused picture with them")
    }

    /// The scene's folder removed while the project is open (scene plan 4b, Prove): the next build of the preview says so
    /// and gives the clip back, even with every frame in the cache, and shows the paused frame as without the scene.
    @Test func removingTheFolderWhileOpenGivesTheClipBack() async throws {
        let data = try Self.data()
        let request = try await SceneCompositeTests.request(layers: [.front], data: ["run": "folder-gone"], dataFolder: data.root)
        var plainRequest = request
        plainRequest.scene = nil
        let plain = try await Self.paused(plainRequest, at: 45)
        plain.controller.close()
        let (controller, _, _) = try await Self.paused(request, at: 45, quiet: .milliseconds(100))
        defer { controller.close() }
        #expect(try await Self.until(600) { controller.sceneState == .ready }, "\(controller.sceneState) \(controller.sceneDrawer.log)")
        try FileManager.default.removeItem(at: SceneAssets(root: data.root.appendingPathComponent("Scenes")).folder(data.digest))
        // An edit that builds the composition again (a cut, say) checks the folder.
        try await controller.load(request)
        let words = "The scene's files are not on this Mac."
        #expect(try await Self.until(10) { controller.sceneState == .unavailable(words) }, "\(controller.sceneState)")
        #expect(try await Self.until(30) { controller.player.currentItem?.status == .readyToPlay })
        try await controller.seek(to: 45.0 / 30, exact: true)
        // Through a new output, on an item that is ready: moving the old item's output over before that failed once on a
        // hosted runner (2026-12-27), most likely without any picture.
        let shown = try #require(try await Self.freshPicture(controller), "the paused frame is composed")
        #expect(shown == plain.picture, "the frame as without the scene: \(Self.differing(shown, plain.picture, rows: 0..<960)) pixels differ")
        try await Task.sleep(for: .milliseconds(500))
        #expect(controller.sceneDrawer.helperPIDs.count <= 1, "no helper for a scene that can't be shown: \(controller.sceneDrawer.log)")
    }

    /// With `behind`, the paused frame's mask is made right after its graphics, and the picture shows the words behind
    /// the person as the export does.
    @Test func aPausedFrameShowsTheWordsBehindThePerson() async throws {
        let data = try Self.data()
        var request = try await SceneCompositeTests.request(layers: [.behind, .front], dataFolder: data.root)
        request.sourceContentKey = String(repeating: "9", count: 64)
        var plainRequest = request
        plainRequest.scene = nil
        let plain = try await Self.paused(plainRequest, at: 45)
        plain.controller.close()
        let (controller, output, _) = try await Self.paused(request, at: 45, quiet: .milliseconds(100))
        defer { controller.close() }
        #expect(try await Self.until(900) { controller.sceneState == .ready }, "\(controller.sceneState) \(controller.sceneDrawer.log)")
        #expect(controller.sceneDrawer.log == ["open 0", "frame 45", "mask 45", "chunk 0:1", "chunk 0:0", "masks 0"])
        // The words behind the head: changed beside the person, not on the person, in the picture the preview shows by
        // itself once everything is made (nothing composes it again by hand; the graphics and the mask may each bring
        // a new one).
        let mask = try await SceneCompositeTests.mask(at: 1.5, data: data.root, key: String(repeating: "9", count: 64))
        var d = (person: 0, personPixels: 0, outside: 0)
        let end = Date().addingTimeInterval(30)
        while Date() < end, !(d.personPixels > 2_000 && Double(d.person) <= Double(d.personPixels) * 0.002 && d.outside > 1_000) {
            guard let shown = try await Self.pausedPicture(output, controller, seconds: max(0, end.timeIntervalSinceNow)) else { break }
            d = SceneCompositeTests.differences(shown, plain.picture, mask: mask, rows: 40..<120)
        }
        #expect(d.personPixels > 2_000 && Double(d.person) <= Double(d.personPixels) * 0.002 && d.outside > 1_000, "\(d)")
        print("preview frame 45 with behind: \(d), \(controller.sceneDrawer.log)")
    }

    /// A mask lost after the preview was ready (second review, G): a seek to a frame whose mask is gone makes the drawer
    /// read the masks again and make it, instead of keeping the old 100%.
    @Test func aMaskLostAfterReadyIsMadeAgain() async throws {
        let data = try Self.data()
        var request = try await SceneCompositeTests.request(layers: [.behind, .front], dataFolder: data.root)
        let key = String(repeating: "1", count: 64)
        request.sourceContentKey = key
        let (controller, _, _) = try await Self.paused(request, at: 45, quiet: .milliseconds(100))
        defer { controller.close() }
        #expect(try await Self.until(900) { controller.sceneState == .ready }, "\(controller.sceneState)")
        let cache = data.root.appendingPathComponent("Cache", isDirectory: true)
        let folder = try #require(PersonMasks.cacheFolder(contentKey: key, cache: cache, create: false))
        try await SceneFrames.masks(recording: request.sourceURL, contentKey: key, folder: folder).removeAll()
        try await controller.seek(to: 60.0 / 30, exact: true)
        let scene = try #require(Self.scenes(controller).first ?? nil)
        #expect(try await Self.until(300) { scene.masksMade([60..<61]) }, "made again: \(controller.sceneDrawer.log)")
        #expect(try await Self.until(900) { controller.sceneState == .ready }, "\(controller.sceneState)")
    }

    /// A seek inside the paused frame while another writer finishes (second review, I): the drawer's redraw comes while
    /// the seek is on its way and the player can't take it; it is tried again when the seek lands, so the paused picture
    /// gets its graphic.
    @Test func aSeekInsideThePausedFrameKeepsItsRedraw() async throws {
        let data = try Self.data()
        let request = try await SceneCompositeTests.request(layers: [.front], data: ["run": "seek-inside"], dataFolder: data.root)
        var plainRequest = request
        plainRequest.scene = nil
        let plain = try await Self.paused(plainRequest, at: 50)
        plain.controller.close()
        let opened = ContinuousClock.now
        let (controller, output, _) = try await Self.paused(request, at: 50, quiet: .seconds(90))
        defer { controller.close() }
        // The seek lands at once, still without the graphic, and returns only when let go.
        let (gate, open) = AsyncStream<Void>.makeStream()
        controller.seekPlayerForTest = { player, time, tolerance in
            let done = await player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance)
            for await _ in gate { break }
            return done
        }
        let seek = Task { try await controller.seek(to: 50.5 / 30, exact: true) }
        let export = try #require(try await SceneFrames.make(request))
        try await export.prepare()
        try #require(ContinuousClock.now - opened < .seconds(80), "the export drew within the preview's quiet (else this proves nothing)")
        #expect(try await Self.until(240) { controller.sceneState == .ready }, "the drawer settles while the seek is on its way")
        try await Task.sleep(for: .seconds(1))
        open.yield()
        open.finish()
        try await seek.value
        var titled = false
        let end = Date().addingTimeInterval(30)
        while !titled, Date() < end {
            guard let shown = try await Self.pausedPicture(output, controller, seconds: 5) else { continue }
            titled = Self.differing(shown, plain.picture, rows: 850..<900) > 1_000
        }
        #expect(titled, "the paused picture gets its graphic: \(controller.sceneDrawer.log)")
    }

    /// An exact seek tells the drawer the frame the player shows (second review, I): the frame of the whole sample it
    /// seeks to. CMTime keeps 0.999996 s as sample 47,999 (it cuts, it doesn't round), so the player and the drawer are
    /// both on frame 29, as they were before; the review's frame 30 assumed rounding.
    @Test func anExactSeekCountsTheFrameItLandsOn() async throws {
        let request = try await SceneCompositeTests.request(layers: [.front], dataFolder: try Self.data().root)
        let (controller, _, _) = try await Self.paused(request, at: 10)
        defer { controller.close() }
        try await controller.seek(to: 0.999996, exact: true)
        let shown = RenderFrames.frame(at: controller.player.currentTime().seconds, fps: 30, count: request.frameCount)
        #expect(controller.sceneDrawer.paused == shown && shown == 29,
                "drawer \(String(describing: controller.sceneDrawer.paused)), player \(shown)")
    }

    /// What a scene adds to building the preview's composition after an edit, with and without `under`/`behind` (whose
    /// person masks are opened each time): measured, with the load (look notes: it should stay under 10 ms).
    @Test func whatASceneAddsToAPreviewBuild() async throws {
        var plain = try await SceneCompositeTests.request(layers: [.front])
        plain.scene = nil
        var requests = [plain, try await SceneCompositeTests.request(layers: [.front]), try await SceneCompositeTests.request(layers: [.behind, .front])]
        for i in requests.indices { requests[i].forPreview = true }
        func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1_000 + Double(d.components.attoseconds) / 1e15 }
        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        _ = try await SceneFrames.make(requests[2])
        var lines: [String] = []
        for (name, request) in zip(["no scene", "front", "behind+front"], requests) {
            var builds: [Double] = [], scenes: [Double] = []
            for _ in 0..<9 {
                var started = ContinuousClock.now
                _ = try await CompositionBuilder().build(request)
                builds.append(ms(.now - started))
                started = .now
                _ = try await SceneFrames.make(request)
                scenes.append(ms(.now - started))
            }
            lines.append(String(format: "%@: build %.1f ms, its scene %.1f ms (medians of 9)", name, median(builds), median(scenes)))
        }
        print("preview build after an edit (load \(SceneDrawTests.load())): " + lines.joined(separator: "; "))
    }
}
#endif
