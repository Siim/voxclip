import CoreGraphics
import Foundation
import Synchronization
import VoxClipCore

/// `read_frames`' finished picture (scene plan, package 2): a clip's frames as its export draws them. The render request is
/// the export's own (each host builds it as its export does); the frames come from `ClipStillFrame` through
/// `FrameCompositor`, the one compose path of preview and export, so captions, titles, stickers, the look, zooms, B-roll,
/// lip sync, the creator's own picture and the disclosure are all in them.
public enum HarnessFinishedFrames {
    /// The source thumbnails' limits (`HarnessFrameDecoder`): 480 px on the long edge, JPEG quality 0.72.
    public static let longEdge = 480
    public static let quality = 0.72

    /// Renders built by `draw` and not yet let go of; a finished or stopped call leaves none.
    static let openRenders = Mutex(0)

    /// `request`'s frames at `times`, in order, for `project` saved at `projectURL`: each the first output frame at or
    /// after its moment inside its stretch (`HarnessFinishedTime.frame(fps:)`). Every recording and footage file the render opens is first checked by the source read's own rule
    /// (`HarnessMedia.binding`, on an I/O queue) and opened only at the address that rule gives, with outside references
    /// forbidden; a file that fails is refused. A frame showing the creator's own picture or footage a source read can't
    /// show is marked and never composited or encoded.
    public static func draw(_ request: RenderRequest, project: Project, projectURL: URL?, times: [HarnessFinishedTime],
                            drawn: (@Sendable (Int) async -> Void)? = nil) async throws -> [HarnessFinishedFrame] {
        try Task.checkCancellation()
        _ = try frames(times, fps: request.output.fps)
        let bound = try await MediaIO.run { try HarnessMedia.binding(request, project: project, projectURL: projectURL) }
        return try await render(bound, readableFootage: HarnessMedia.readableFootageKeys(in: project), times: times, drawn: drawn)
    }

    /// The output frame each moment shows, on the render's own frame grid; a stretch without a frame of its own is refused
    /// before anything is built or drawn.
    static func frames(_ times: [HarnessFinishedTime], fps: Double) throws -> [Double] {
        try times.enumerated().map { index, time in
            guard let frame = time.frame(fps: fps) else { throw HarnessFinishedPicture.Failure.noFrame(index) }
            return frame
        }
    }

    /// The drawing of an already checked request. The render is built once for the call and released when it returns; a
    /// stopped task ends between or inside frames and draws nothing more. `drawn` hears each frame's index once it is done.
    static func render(_ request: RenderRequest, readableFootage: Set<String>, times: [HarnessFinishedTime],
                       drawn: (@Sendable (Int) async -> Void)? = nil) async throws -> [HarnessFinishedFrame] {
        try Task.checkCancellation()
        let renderedSeconds = try frames(times, fps: request.output.fps)
        let graph = try await CompositionBuilder().build(request, pictureOnly: true)
        openRenders.withLock { $0 += 1 }
        defer { openRenders.withLock { $0 -= 1 } }
        let capturer = try ClipStillCapturer(graph)
        var frames: [HarnessFinishedFrame] = []
        for (index, seconds) in renderedSeconds.enumerated() {
            try Task.checkCancellation()
            let still = try await capturer.frame(at: seconds)
            let hidden = still.showsContextDemo || still.footageKey.map { !readableFootage.contains($0) } ?? false
            var jpeg = ""
            if !hidden || HarnessFinishedPicture.showsPrivatePictures {
                let image = Drawn(image: try await still.finished())
                try Task.checkCancellation()
                // The JPEG is encoded on a media queue, never on a Swift worker.
                jpeg = try await MediaIO.run { try FrameJPEG.encode(image.image, edge: longEdge, quality: quality).base64EncodedString() }
            }
            frames.append(.init(renderedSeconds: still.renderedTime.seconds, jpeg: jpeg, showsPrivatePicture: hidden))
            await drawn?(index)
        }
        return withExtendedLifetime(graph) { frames }
    }
}

/// A drawn frame on its way to the JPEG encoder; only that queue reads it.
private struct Drawn: @unchecked Sendable { let image: CGImage }

/// Blocking file work, such as checking and hashing a project's files, off the Swift concurrency pool and the main actor.
enum MediaIO {
    static let queue = DispatchQueue(label: "voxclip.media.io", qos: .userInitiated, attributes: .concurrent)

    static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }
}
