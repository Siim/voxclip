@preconcurrency import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia

/// What a finished read may open and show (review cause 1): the source read's file rule, no outside references, and no
/// footage a source read can't show.
extension HeavyMediaTests {
    /// A two-second project over a copy of the bars-and-tone movie in `directory`, clip "a" over seven words; with
    /// `companion`, that movie is an untranscribed companion recording placed as B-roll over 1.0–1.5 s of the source.
    static func plainProject(in directory: URL, companion: URL? = nil) async throws -> (project: Project, request: RenderRequest) {
        let source = directory.appendingPathComponent("take.mov")
        try FileManager.default.copyItem(at: try await NativeMediaFixtures.shared.file(), to: source)
        func reference(_ url: URL) async throws -> MediaReference {
            let probe = try await AVMediaProbe().probe(url)
            let size = try #require((try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value)
            return MediaReference(absolutePath: url.path, sizeBytes: size, durationSeconds: probe.durationSeconds,
                                  contentKey: try JSONProjectStore.contentKey(for: url), video: probe.video, audio: probe.audio)
        }
        let words = (0..<7).map { TimedWord(id: "w\($0)", text: "word", start: 0.1 + Double($0) * 0.22, end: 0.28 + Double($0) * 0.22) }
        let transcript = Transcript(words: words, durationSeconds: 2, engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
                                    rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
        var project = Project(id: UUID().uuidString.lowercased(), createdAt: Date(), modifiedAt: Date(), savedBy: ProjectWriter(version: "9.8.7"),
            media: ProjectMedia(source: try await reference(source)), transcript: transcript,
            edits: ProjectEdits(clips: [ClipRange(id: "a", startWordId: "w0", endWordId: "w6", title: "A")], activeClipId: "a"))
        project = try ContextDemoProject.upgradeToV4(project)
        if let companion {
            let screen = directory.appendingPathComponent("screen.mp4")
            try FileManager.default.copyItem(at: companion, to: screen)
            let added = try await reference(screen)
            project.media.additionalSources = [added]
            let entry = ClipFootage(id: "cutaway", clipID: "a", kind: .bRoll, start: 1.0, end: 1.5,
                                    footage: .init(sourceKey: added.footageKey, start: 0))
            let placed = project.media.setFootage(entry)
            try #require(placed)
            project = try TimelineEditFields.promoting(project)
        }
        let plan = try RenderCallerInputs.editPlan(project: project, clipID: "a")
        let request = try RenderCallerInputs.prepare(RenderRequest(sourceURL: source, plan: plan,
            output: OutputSpec(size: PixelSize(width: 640, height: 360), fps: 30, videoBitrate: 2_000_000)),
            project: project, clipID: "a", dataRoot: directory)
        return (project, request)
    }

    /// A recording replaced by another movie after the project saved is refused in the source read's words, before any
    /// render is built.
    @Test(.timeLimit(.minutes(3)))
    func aSwappedRecordingIsRefusedBeforeAnythingIsDrawn() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (project, request) = try await Self.plainProject(in: directory)
        let other = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/media/counter-1080p.mp4")
        try FileManager.default.removeItem(at: request.sourceURL)
        try FileManager.default.copyItem(at: other, to: request.sourceURL)
        do {
            _ = try await HarnessFinishedFrames.draw(request, project: project, projectURL: nil, times: [.init(seconds: 0.5, piece: 0..<Double.infinity)])
            Issue.record("a swapped recording was drawn")
        } catch {
            #expect(error.localizedDescription == "The project's source video is missing. Relink it in VoxClip.")
        }
        #expect(HarnessFinishedFrames.openRenders.withLock { $0 } == 0)
    }

    /// What was checked is what was drawn (review 2 of the finished picture, finding A): a recording replaced at the same
    /// path after the check, by an ordinary movie with other pixels, is refused after drawing and before anything is
    /// encoded.
    @Test(.timeLimit(.minutes(3)))
    func aRecordingSwappedAfterTheCheckIsRefusedBeforeItIsEncoded() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (project, request) = try await Self.plainProject(in: directory)
        let bound = try HarnessMedia.binding(request, project: project, projectURL: nil)
        let other = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/media/counter-1080p.mp4")
        try FileManager.default.removeItem(at: request.sourceURL)
        try FileManager.default.copyItem(at: other, to: request.sourceURL)
        do {
            _ = try await HarnessFinishedFrames.render(bound, readableFootage: [], times: [.init(seconds: 0.5, piece: 0..<Double.infinity)])
            Issue.record("a recording swapped after the check was drawn")
        } catch {
            #expect(error.localizedDescription == "A file of the clip changed while the picture was drawn. Look again.")
        }
        #expect(HarnessFinishedFrames.openRenders.withLock { $0 } == 0)
    }

    /// A saved illustration has no key that checks its pixels (finding B): it must be a plain file, not a link to another
    /// picture, and it goes through the same list as the recordings.
    @Test(.timeLimit(.minutes(3)))
    func anIllustrationThatIsALinkIsRefused() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var (project, request) = try await Self.plainProject(in: directory)
        let image = ClipEffectsRenderInput.imageRoot(dataRoot: directory).appendingPathComponent("\(project.id)/illustration-test.png")
        try FileManager.default.createDirectory(at: image.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: image, withDestinationURL:
            try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/frame-faces/no-face.png"))
        project.clipEffects = [ClipEffect(id: "pic", clipId: "a", kind: .illustration, start: 0.2, end: 1.8,
                                          imageFile: "\(project.id)/illustration-test.png")]
        project = try TimelineEditFields.promoting(project)
        request = try RenderCallerInputs.prepare(RenderRequest(sourceURL: request.sourceURL, plan: request.plan, output: request.output),
                                                 project: project, clipID: "a", dataRoot: directory)
        try #require(request.effects?.imageURLs["pic"] == image, "\(String(describing: request.effects?.imageURLs))")
        do {
            _ = try await HarnessFinishedFrames.draw(request, project: project, projectURL: nil, times: [.init(seconds: 0.5, piece: 0..<Double.infinity)])
            Issue.record("an illustration that is a link was drawn")
        } catch {
            #expect(error.localizedDescription == "An illustration on the clip is missing. Make it again in VoxClip.")
        }
        #expect(HarnessFinishedFrames.openRenders.withLock { $0 } == 0)
    }

    /// A movie that points at media outside itself fails closed, though the same movie plays when references are allowed.
    @Test(.timeLimit(.minutes(3)))
    func aMovieThatPointsElsewhereFailsClosed() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var (project, request) = try await Self.plainProject(in: directory)
        let pointer = directory.appendingPathComponent("pointer.mov")
        let target = AVURLAsset(url: request.sourceURL)
        let movie = try AVMutableMovie(settingsFrom: nil, options: nil)
        try movie.insertTimeRange(CMTimeRange(start: .zero, duration: try await target.load(.duration)), of: target, at: .zero, copySampleData: false)
        try movie.writeHeader(to: pointer, fileType: .mov, options: .truncateDestinationToMovieHeaderOnly)
        let size = try #require((try FileManager.default.attributesOfItem(atPath: pointer.path)[.size] as? NSNumber)?.int64Value)
        project.media.source = MediaReference(absolutePath: pointer.path, sizeBytes: size, durationSeconds: project.media.source.durationSeconds,
                                              contentKey: try JSONProjectStore.contentKey(for: pointer), video: project.media.source.video,
                                              audio: project.media.source.audio)
        request.sourceURL = pointer
        request.sourceContentKey = project.media.source.contentKey
        let open = try await HarnessFinishedFrames.render(request, readableFootage: [], times: [.init(seconds: 0.5, piece: 0..<Double.infinity)])
        #expect(open.count == 1 && !open[0].jpeg.isEmpty)
        await #expect(throws: (any Error).self) {
            try await HarnessFinishedFrames.draw(request, project: project, projectURL: nil, times: [.init(seconds: 0.5, piece: 0..<Double.infinity)])
        }
        #expect(HarnessFinishedFrames.openRenders.withLock { $0 } == 0)
    }

    /// Footage from a companion a source read can't show (an untranscribed recording) is withheld like the creator's own
    /// picture: marked, and never composited or encoded; the frames around it come back.
    @Test(.timeLimit(.minutes(3)))
    func footageASourceReadCantShowIsWithheld() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let companion = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/media/counter-1080p.mp4")
        let (project, request) = try await Self.plainProject(in: directory, companion: companion)
        try #require(request.footage.count == 1)
        let frames = try await HarnessFinishedFrames.draw(request, project: project, projectURL: nil, times: [.init(seconds: 0.3, piece: 0..<Double.infinity), .init(seconds: 1.15, piece: 0..<Double.infinity)])
        try #require(frames.count == 2)
        #expect(!frames[0].showsPrivatePicture && !frames[0].jpeg.isEmpty)
        #expect(frames[1].showsPrivatePicture && frames[1].jpeg.isEmpty)
    }

    /// A stretch that starts between output frames shows its own first frame, never the frame before it, which can be
    /// another shot; a stretch shorter than a frame is refused before anything is built or drawn (review cause 3).
    @Test(.timeLimit(.minutes(3)))
    func aStretchStartingBetweenFramesShowsItsOwnFirstFrame() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (_, request) = try await Self.plainProject(in: directory)
        let fps = request.output.fps
        let start = 30.3 / fps
        let frames = try await HarnessFinishedFrames.render(request, readableFootage: [], times: [.init(seconds: start, piece: start..<start + 1)])
        let drawn = try #require(frames.first)
        #expect(abs(drawn.renderedSeconds - 31 / fps) < 0.000_1, "\(drawn.renderedSeconds)")
        let calls = Mutex(0)
        await #expect(throws: HarnessFinishedPicture.Failure.noFrame(0)) {
            try await HarnessFinishedFrames.render(request, readableFootage: [], times: [.init(seconds: start, piece: start..<start + 0.2 / fps)],
                                                   drawn: { _ in calls.withLock { $0 += 1 } })
        }
        #expect(calls.withLock { $0 } == 0)
        #expect(HarnessFinishedFrames.openRenders.withLock { $0 } == 0)
    }
}
