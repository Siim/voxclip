import Foundation

/// A clip's scene as one render draws it (scene plan 4b, decisions 1, 6 and 7): the page's folder by digest, the data for
/// the render's shape with the beats' seconds written in, and the frames inside beats. Resolved with the other render
/// inputs (`RenderCallerInputs.prepare`); the media side reads the drawn frames from the cache, checks the folder and the
/// permission, and draws what is missing before an export. Nil keeps a render exactly as before.
public struct SceneRenderInput: Sendable, Equatable {
    public let sceneId: String
    /// The folder's digest (`ProjectScene.asset`).
    public let asset: String
    /// `<data>/Scenes/<asset>`: where the folder must be; the media side checks it against its digest.
    public let folder: URL
    /// The app's cache folder (`<data>/Cache`): the drawn frames and the recordings' person masks live there.
    public let cache: URL
    public let layers: [ProjectScene.Layer]
    /// The variant the render's shape uses.
    public let shape: ClipShape
    /// The page's data: the shape's variant with the beats' seconds, as compact JSON (`SceneTiming.encoded`).
    public let data: Data
    public let beats: [SceneBeatTime]
    /// Frames inside beats, on the rendered clock at the render's frame rate; every other frame shows nothing.
    public let frames: [Range<Int>]
    public let fps: Double
    public let frameCount: Int
    /// The size the page draws at: the shape's own (`ClipShape.size`), whatever size this render is, so preview and export
    /// share one drawing. The compositor scales it to the render.
    public let width: Int
    public let height: Int
    /// Whether VoxClip's own captions stay on this clip (the scene may draw its own words instead).
    public let captions: ProjectScene.Captions

    public init(sceneId: String, asset: String, folder: URL, cache: URL, layers: [ProjectScene.Layer], shape: ClipShape, data: Data,
                beats: [SceneBeatTime], frames: [Range<Int>], fps: Double, frameCount: Int, width: Int, height: Int,
                captions: ProjectScene.Captions) {
        self.sceneId = sceneId; self.asset = asset; self.folder = folder; self.cache = cache; self.layers = layers; self.shape = shape
        self.data = data; self.beats = beats; self.frames = frames; self.fps = fps; self.frameCount = frameCount
        self.width = width; self.height = height; self.captions = captions
    }

    /// Where a scene's folder lives in app data (scene plan decision 5).
    public static func folder(asset: String, dataRoot: URL) -> URL {
        dataRoot.appendingPathComponent("Scenes", isDirectory: true).appendingPathComponent(asset, isDirectory: true)
    }

    /// The shape of a render of `size`: the one whose sides have the same ratio. Nil for any other ratio (a render at the
    /// recording's own shape, say), which has no variant.
    public static func shape(of size: PixelSize) -> ClipShape? {
        guard size.width > 0, size.height > 0 else { return nil }
        return ClipShape.allCases.first { shape in
            abs(Double(shape.size.width) * Double(size.height) - Double(shape.size.height) * Double(size.width))
                <= Double(max(size.width, size.height)) * 2
        }
    }

    /// What a render of `clipID` gets from its scene. Nil when the clip has no scene, it is switched off, the render's
    /// shape has no variant, or no beat plays.
    public static func resolve(project: Project, clipID: String?, timeline: RenderTimeline, speed: ClipSpeedTiming,
                               output: OutputSpec, dataRoot: URL) -> SceneRenderInput? {
        guard let clipID, let scene = ProjectScenes.scene(of: clipID, in: project), scene.enabled,
              let shape = shape(of: output.size), scene.variant(for: shape) != nil, output.fps > 0 else { return nil }
        let duration = speed.rendered(timeline.duration)
        let frameCount = SceneTiming.frameCount(duration: duration, fps: output.fps)
        guard frameCount > 0 else { return nil }
        let beats = SceneTiming.beats(scene, words: SceneTiming.words(of: project), timeline: timeline, speed: speed,
                                      duration: duration, fps: output.fps)
        let frames = SceneTiming.frames(beats, fps: output.fps, frameCount: frameCount)
        guard !frames.isEmpty, let variant = SceneTiming.data(scene, shape: shape, beats: beats),
              let data = try? SceneTiming.encoded(variant) else { return nil }
        return SceneRenderInput(sceneId: scene.id, asset: scene.asset, folder: folder(asset: scene.asset, dataRoot: dataRoot),
                                cache: dataRoot.appendingPathComponent("Cache", isDirectory: true), layers: scene.layers, shape: shape,
                                data: data, beats: beats, frames: frames, fps: output.fps, frameCount: frameCount,
                                width: shape.size.width, height: shape.size.height, captions: scene.captions)
    }

    /// Whether rendered frame `n` shows the scene.
    public func shows(_ frame: Int) -> Bool {
        var lower = 0, upper = frames.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if frames[middle].upperBound <= frame { lower = middle + 1 } else { upper = middle }
        }
        return lower < frames.count && frames[lower].contains(frame)
    }

    /// The source seconds that rendered `frames` (by default every frame inside a beat) show, as the person masks need
    /// them: each range through the clip's speed and timeline pieces, merged, in source order.
    public func sourceRanges(of frames: [Range<Int>]? = nil, timeline: RenderTimeline, speed: ClipSpeedTiming) -> [Range<Double>] {
        let pieces = TimelinePieces(timeline).pieces
        var ranges: [Range<Double>] = []
        for range in frames ?? self.frames {
            let from = speed.edited(Double(range.lowerBound) / fps), to = speed.edited(Double(range.upperBound) / fps)
            for piece in pieces where piece.edited.lowerBound < to && from < piece.edited.upperBound {
                let a = max(from, piece.edited.lowerBound), b = min(to, piece.edited.upperBound)
                let scale = piece.edited.isEmpty ? 0 : (piece.source.upperBound - piece.source.lowerBound) / (piece.edited.upperBound - piece.edited.lowerBound)
                let s = piece.source.lowerBound + (a - piece.edited.lowerBound) * scale
                let e = piece.source.lowerBound + (b - piece.edited.lowerBound) * scale
                if e > s { ranges.append(s..<e) }
            }
        }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Double>] = []
        for range in ranges {
            if let last = merged.last, range.lowerBound <= last.upperBound + 1e-9 {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else { merged.append(range) }
        }
        return merged
    }
}
