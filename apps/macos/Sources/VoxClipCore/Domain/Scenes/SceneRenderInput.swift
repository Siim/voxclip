import Foundation

/// A clip's scene as one render draws it (scene plan 4b, decisions 1, 6 and 7): the page's folder by digest and the groups
/// of beats it is drawn in, each with the data for the render's shape and its own seconds (`SceneTiming.groups`). Resolved with the other render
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
    /// The beats that play, on the clip's rendered clock.
    public let beats: [SceneBeatTime]
    /// The groups the scene is drawn in, in frame order; each is drawn once wherever it lands.
    public let groups: [SceneGroup]
    /// Frames inside beats, on the rendered clock at the render's frame rate: the groups' frames. Every other frame shows
    /// nothing.
    public var frames: [Range<Int>] { groups.map(\.frames) }
    public let fps: Double
    public let frameCount: Int
    /// The size the page draws at: the shape's own (`ClipShape.size`), whatever size this render is, so preview and export
    /// share one drawing. The compositor scales it to the render.
    public let width: Int
    public let height: Int
    /// Whether VoxClip's own captions stay on this clip (the scene may draw its own words instead).
    public let captions: ProjectScene.Captions
    /// Why the scene can't be shown though the project has it, in words, or nil (review 4b, 10).
    public var problem: String?

    public init(sceneId: String, asset: String, folder: URL, cache: URL, layers: [ProjectScene.Layer], shape: ClipShape,
                beats: [SceneBeatTime], groups: [SceneGroup], fps: Double, frameCount: Int, width: Int, height: Int,
                captions: ProjectScene.Captions) {
        self.sceneId = sceneId; self.asset = asset; self.folder = folder; self.cache = cache; self.layers = layers; self.shape = shape
        self.beats = beats; self.groups = groups; self.fps = fps; self.frameCount = frameCount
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
              let shape = shape(of: output.size), let variant = scene.variant(for: shape), output.fps > 0 else { return nil }
        let duration = speed.rendered(timeline.duration)
        // The frames the writer writes: from the whole rendered samples (review 4b, 6).
        let frameCount = RenderFrames.count(renderedSamples: speed.renderedSamples(of: timeline), sampleRate: timeline.sampleRate, fps: output.fps)
        guard frameCount > 0 else { return nil }
        let beats = SceneTiming.beats(scene, words: SceneTiming.words(of: project), cut: Set(project.edits.cutWordIds), timeline: timeline,
                                      speed: speed, duration: duration, fps: output.fps)
        guard let groups = SceneTiming.groups(scene, shape: shape, beats: beats, fps: output.fps, frameCount: frameCount),
              !groups.isEmpty else { return nil }
        var input = SceneRenderInput(sceneId: scene.id, asset: scene.asset, folder: folder(asset: scene.asset, dataRoot: dataRoot),
                                     cache: dataRoot.appendingPathComponent("Cache", isDirectory: true), layers: scene.layers, shape: shape,
                                     beats: beats, groups: groups, fps: output.fps, frameCount: frameCount,
                                     width: shape.size.width, height: shape.size.height, captions: scene.captions)
        // A file from before the rule may have data whose beats don't match: the clip plays without the scene and says so.
        input.problem = ProjectScenes.beatsProblem(scene, shape: shape.rawValue, data: variant)
        return input
    }

    /// `resolve` with the clip's own timeline and speed, as an export of `clipID` builds them, for a caller without a render
    /// request (the export's fingerprint). Nil at once for a clip without a scene.
    public static func resolve(project: Project, clipID: String, output: OutputSpec, dataRoot: URL) throws -> SceneRenderInput? {
        guard ProjectScenes.scene(of: clipID, in: project) != nil else { return nil }
        let timeline = try RenderCallerInputs.timeline(project: project, clipID: clipID)
        return resolve(project: project, clipID: clipID, timeline: timeline, speed: ClipSpeedTiming(clip: clipID, in: project, timeline: timeline),
                       output: output, dataRoot: dataRoot)
    }

    /// The shapes the scene of `clipID` has variants for, when it is switched on and a render of `output` gets none of
    /// them (its ratio is no shape, or that shape has no variant); empty otherwise.
    public static func madeFor(project: Project, clipID: String?, output: OutputSpec) -> [ClipShape] {
        guard let clipID, let scene = ProjectScenes.scene(of: clipID, in: project), scene.enabled else { return [] }
        if let shape = shape(of: output.size), scene.variant(for: shape) != nil { return [] }
        return scene.shapes
    }

    /// Whether rendered frame `n` shows the scene.
    public func shows(_ frame: Int) -> Bool { group(of: frame) != nil }

    /// The index of the group that shows rendered frame `n`.
    public func group(of frame: Int) -> Int? {
        var lower = 0, upper = groups.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if groups[middle].frames.upperBound <= frame { lower = middle + 1 } else { upper = middle }
        }
        return lower < groups.count && groups[lower].frames.contains(frame) ? lower : nil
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
