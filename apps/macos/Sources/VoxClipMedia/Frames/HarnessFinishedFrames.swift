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

    /// `request`'s frames at `renderedSeconds` (seconds into the finished clip), in order. The render is built once for the
    /// call and released when it returns; a stopped task ends between or inside frames and draws nothing more.
    /// `drawn` hears each frame's index once it is encoded (tests).
    public static func draw(_ request: RenderRequest, renderedSeconds: [Double],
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
            let image = try await still.finished()
            try Task.checkCancellation()
            let jpeg = try FrameJPEG.encode(image, edge: longEdge, quality: quality)
            frames.append(.init(renderedSeconds: still.renderedTime.seconds, jpeg: jpeg.base64EncodedString(),
                                showsContextDemo: still.showsContextDemo))
            await drawn?(index)
        }
        return withExtendedLifetime(graph) { frames }
    }
}
