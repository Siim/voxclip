import Foundation

/// One clock for a render's frames (review 4b, 6 and 12): how many frames a render writes, and which of them a time shows.
/// The writer, the scene, the preview's paused picture, the cover and every still use it, so a time selects the same
/// picture everywhere. Nearest rounding (`ClipGrain.frameIndex`) stays only where a time already comes from a frame
/// number, as the compositor's.
public enum RenderFrames {
    /// The frames a render writes: its whole rendered samples at `sampleRate`, at `fps`, rounded as the writer rounds its
    /// frame limit.
    public static func count(renderedSamples: Int64, sampleRate: Double, fps: Double) -> Int {
        guard sampleRate > 0, fps > 0, renderedSamples > 0 else { return 0 }
        return Int((Double(renderedSamples) / sampleRate * fps).rounded())
    }

    /// The frame that shows rendered time `renderedSeconds`: the one that contains it (frame n shows from n/fps up to
    /// (n+1)/fps), held to the frames written, 0 to `count - 1`. A time a millionth of a frame under a frame's start (a
    /// timescale's rounding) belongs to that frame.
    public static func frame(at renderedSeconds: Double, fps: Double, count: Int) -> Int {
        guard renderedSeconds.isFinite, fps > 0, count > 0 else { return 0 }
        let n = (renderedSeconds * fps + 1e-6).rounded(.down)
        return Int(min(Double(count - 1), max(0, n)))
    }
}

extension RenderRequest {
    /// The frames this render writes (`RenderFrames.count`).
    public var frameCount: Int { RenderFrames.count(renderedSamples: renderedSamples, sampleRate: timeline.sampleRate, fps: output.fps) }
}
