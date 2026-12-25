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

    /// `request`'s frames at `renderedSeconds` (seconds into the finished clip), in order, for `project` saved at
    /// `projectURL`. Every recording and footage file the render opens is first checked by the source read's own rule
    /// (`HarnessMedia.binding`, on an I/O queue) and opened only at the address that rule gives, with outside references
    /// forbidden; a file that fails is refused. A frame showing the creator's own picture or footage a source read can't
    /// show is marked and never composited or encoded.
    public static func draw(_ request: RenderRequest, project: Project, projectURL: URL?, renderedSeconds: [Double],
                            drawn: (@Sendable (Int) async -> Void)? = nil) async throws -> [HarnessFinishedFrame] {
        try Task.checkCancellation()
        let bound = try await MediaIO.run { try HarnessMedia.binding(request, project: project, projectURL: projectURL) }
        return try await render(bound, readableFootage: HarnessMedia.readableFootageKeys(in: project), renderedSeconds: renderedSeconds,
                                drawn: drawn)
    }

    /// The drawing of an already checked request. The render is built once for the call and released when it returns; a
    /// stopped task ends between or inside frames and draws nothing more. `drawn` hears each frame's index once it is done.
    static func render(_ request: RenderRequest, readableFootage: Set<String>, renderedSeconds: [Double],
                       drawn: (@Sendable (Int) async -> Void)? = nil) async throws -> [HarnessFinishedFrame] {
        try Task.checkCancellation()
        let graph = try await CompositionBuilder().build(request)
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
                let image = try await still.finished()
                try Task.checkCancellation()
                jpeg = try FrameJPEG.encode(image, edge: longEdge, quality: quality).base64EncodedString()
            }
            frames.append(.init(renderedSeconds: still.renderedTime.seconds, jpeg: jpeg, showsPrivatePicture: hidden))
            await drawn?(index)
        }
        return withExtendedLifetime(graph) { frames }
    }
}

/// Blocking file work, such as checking and hashing a project's files, off the Swift concurrency pool and the main actor.
enum MediaIO {
    static let queue = DispatchQueue(label: "voxclip.media.io", qos: .userInitiated, attributes: .concurrent)

    static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }
}
