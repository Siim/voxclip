@preconcurrency import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia

/// A look and the check's note are cheap and stoppable (scene plan, package 2, review cause 6): the picture is built
/// without sound, and a stopped look leaves the compositor without drawing and without touching another call.
extension HeavyMediaTests {

    /// A look builds the picture alone: no sound track, the full build's timing and the same pixels.
    @Test(.timeLimit(.minutes(3)))
    func aPictureOnlyBuildHasNoSoundAndTheSamePicture() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (_, request) = try await Self.plainProject(in: directory)
        let full = try await CompositionBuilder().build(request)
        let picture = try await CompositionBuilder().build(request, pictureOnly: true)
        #expect(!full.composition.tracks(withMediaType: .audio).isEmpty)
        #expect(picture.composition.tracks(withMediaType: .audio).isEmpty)
        #expect(picture.audioTrack == nil && picture.musicTrack == nil && picture.effectsTrack == nil)
        #expect(try await picture.composition.load(.duration) == (try await full.composition.load(.duration)))
        #expect(picture.frameDuration == full.frameDuration && picture.renderSize == full.renderSize)
        for seconds in [0.2, 1.1] {
            let one = try await ClipStillCapturer(full).frame(at: seconds).finished()
            let other = try await ClipStillCapturer(picture).frame(at: seconds).finished()
            #expect(one.dataProvider?.data == other.dataProvider?.data, "\(seconds)")
        }
        withExtendedLifetime((full, picture)) {}
    }

    /// A still stopped while it waits in the compositor's queue leaves it without drawing; the still queued beside it, a
    /// second look's, is drawn as before.
    @Test(.timeLimit(.minutes(3)))
    func aStillStoppedInTheQueueIsNeverDrawnAndTheOtherIs() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (_, request) = try await Self.plainProject(in: directory)
        let graph = try await CompositionBuilder().build(request, pictureOnly: true)
        let capturer = try ClipStillCapturer(graph)
        let stopped = try await capturer.frame(at: 0.3), kept = try await capturer.frame(at: 0.6)
        let hold = DispatchSemaphore(value: 0)
        let (held, holding) = AsyncStream<Void>.makeStream()
        ClipStillFrame.compositor.onRenderQueue {
            holding.yield(())
            _ = hold.wait(timeout: .now() + 60)
        }
        var heldNow = held.makeAsyncIterator()
        _ = await heldNow.next()
        let before = FrameCompositor.drawnStills.withLock { $0 }
        let stopping = Task { try await stopped.finished() }
        let drawing = Task { try await kept.finished() }
        try await Task.sleep(for: .milliseconds(200))
        stopping.cancel()
        await #expect(throws: CancellationError.self) { try await stopping.value }
        hold.signal()
        let image = try await drawing.value
        #expect(image.width > 0)
        #expect(FrameCompositor.drawnStills.withLock { $0 } - before == 1)
        withExtendedLifetime(graph) {}
    }

    /// Two looks at once: stopping one ends it, the other draws all its frames, and neither leaves a render open.
    @Test(.timeLimit(.minutes(3)))
    func twoLooksAtOnceStopOneAndTheOtherFinishes() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (_, request) = try await Self.plainProject(in: directory)
        let times = [0.2, 0.6, 1.0, 1.4].map { HarnessFinishedTime(seconds: $0, piece: 0..<Double.infinity) }
        let (entered, started) = AsyncStream<Void>.makeStream()
        let stopping = Task {
            try await HarnessFinishedFrames.render(request, readableFootage: [], times: times) { _ in started.yield(()) }
        }
        let finishing = Task { try await HarnessFinishedFrames.render(request, readableFootage: [], times: times) }
        var firsts = entered.makeAsyncIterator()
        _ = await firsts.next()
        stopping.cancel()
        await #expect(throws: CancellationError.self) { try await stopping.value }
        let frames = try await finishing.value
        #expect(frames.count == 4 && frames.allSatisfy { !$0.jpeg.isEmpty })
        #expect(HarnessFinishedFrames.openRenders.withLock { $0 } == 0)
    }

    /// Stopped before its render is built, a look builds and draws nothing and leaves no render open.
    @Test(.timeLimit(.minutes(3)))
    func aLookStoppedBeforeItsBuildDrawsNothing() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (_, request) = try await Self.plainProject(in: directory)
        let before = FrameCompositor.drawnStills.withLock { $0 }
        let drawn = Mutex(0)
        let look = Task {
            try await HarnessFinishedFrames.render(request, readableFootage: [], times: [.init(seconds: 0.5, piece: 0..<Double.infinity)]) { _ in
                drawn.withLock { $0 += 1 }
            }
        }
        look.cancel()
        await #expect(throws: CancellationError.self) { try await look.value }
        #expect(drawn.withLock { $0 } == 0)
        #expect(FrameCompositor.drawnStills.withLock { $0 } == before)
        #expect(HarnessFinishedFrames.openRenders.withLock { $0 } == 0)
    }

    /// The time one look of four pictures takes, picture only and with its sound built, and the note on a clip with captions
    /// and a title, printed with the machine's load (never asserted).
    @Test(.timeLimit(.minutes(5)))
    func timeOneLookAndOneNote() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (_, request) = try await Self.plainProject(in: directory)
        let times = [0.2, 0.6, 1.0, 1.4].map { HarnessFinishedTime(seconds: $0, piece: 0..<Double.infinity) }
        func load() -> String {
            var loads = [Double](repeating: 0, count: 3)
            return getloadavg(&loads, 3) == 3 ? loads.map { String(format: "%.0f", $0) }.joined(separator: " ") : "?"
        }
        let clock = ContinuousClock()
        func timed(_ request: RenderRequest) async throws -> (look: Duration, full: Duration) {
            let look = try await clock.measure { _ = try await HarnessFinishedFrames.render(request, readableFootage: [], times: times) }
            let full = try await clock.measure {
                let graph = try await CompositionBuilder().build(request)
                let capturer = try ClipStillCapturer(graph)
                for time in times { _ = try await capturer.frame(at: time.seconds).finished() }
            }
            return (look, full)
        }
        let (look, full) = try await timed(request)
        // A sped-up clip is where the sound costs: its voice is staged at the new speed before the picture can play.
        var faster = request
        faster.clipControls = ProjectClipControls(clipId: "render", speed: 1.5)
        let (fastLook, fastFull) = try await timed(faster)
        let face = try await Self.photoMovie("face-a.jpg", in: directory)
        let plan = EditPlan(sampleRate: 48_000, totalSamples: 96_000, kept: [MediaInterval(startSample: 0, endSample: 96_000)])
        var noted = RenderRequest(sourceURL: face, plan: plan, output: OutputSpec(size: PixelSize(width: 960, height: 540), fps: 30, videoBitrate: 8_000_000))
        noted.effects = ClipEffectsRenderInput(effects: [
            ClipEffect(id: "fx-title-1", clipId: "a", kind: .title, start: 0, end: 2, text: "Over the face", position: .center)], soundURLs: [:])
        let note = try await clock.measure {
            _ = try await TextOverFaceCheck.lines(project: try Self.checkProject(), clipID: "a") { [noted] _, _ in noted }
        }
        print("timing: look of 4 pictures, picture only: \(look); with its sound built: \(full); at 1.5x speed: \(fastLook) and \(fastFull); note: \(note); load \(load())")
    }
}
