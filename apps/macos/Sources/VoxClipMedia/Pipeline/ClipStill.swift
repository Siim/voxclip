import AVFoundation
import CoreImage
import CoreVideo
import Foundation
import Metal
import VoxClipCore
import VoxClipSceneClient

/// One frame for `FrameCompositor` to draw: AVFoundation's request in preview and export, or a still's captured frames.
protocol CompositorFrame: AnyObject, Sendable {
    var compositionTime: CMTime { get }
    var renderSize: CGSize { get }
    func newPixelBuffer() -> CVPixelBuffer?
    func sourceFrame(byTrackID trackID: CMPersistentTrackID) -> CVPixelBuffer?
    func finish(withComposedVideoFrame composedVideoFrame: CVPixelBuffer)
    func finish(with error: any Error)
    func finishCancelledRequest()
}

extension AVAsynchronousVideoCompositionRequest: CompositorFrame {
    var renderSize: CGSize { renderContext.size }
    func newPixelBuffer() -> CVPixelBuffer? { renderContext.newPixelBuffer() }
}

/// A paused frame of a render, decoded once, for the looks' tiles and the viewer's previews (looks spec 2026-11-28, section
/// 7). `capture` asks AVFoundation for the frames the compositor gets at one rendered time, through the render's own
/// composition, and keeps them; every still is then drawn from them by the same compose as preview and export:
/// - `stillBeforeGrade()` is the framed picture `o` the grade starts from (crop and fill, flip and turns, lip-sync layers,
///   context demo, illustration), for the tiles;
/// - `still(colorOf:)` is the whole frame with other colour controls over the render's framing, captions included, for
///   hover, Compare and drags;
/// - `tile(controls:center:pixels:)` is one look's square tile of `o`, graded by the real kernels.
/// Stills render at the export's output size, so grain and the vignette sit where the export puts them.
public final class ClipStillFrame: @unchecked Sendable {
    let instruction: RenderInstruction
    let frames: [CMPersistentTrackID: CVPixelBuffer]
    /// The frame's rendered time, on the render's frame grid: its grain is the export's at this frame.
    public let renderedTime: CMTime
    /// The export's output size.
    public let size: CGSize

    /// Draws every still, with the same Core Image setup as the export's compositor.
    static let compositor = FrameCompositor()
    static let context: CIContext = {
        let options: [CIContextOption: Any] = [.cacheIntermediates: false, .workingColorSpace: NSNull()]
        return MTLCreateSystemDefaultDevice().map { CIContext(mtlDevice: $0, options: options) } ?? CIContext(options: options)
    }()
    static var colorSpace: CGColorSpace { CGColorSpace(name: CGColorSpace.itur_709)! }

    init(instruction: RenderInstruction, frames: [CMPersistentTrackID: CVPixelBuffer], renderedTime: CMTime, size: CGSize) {
        self.instruction = instruction; self.frames = frames; self.renderedTime = renderedTime; self.size = size
    }

    /// The frame of `graph` at `renderedSeconds` from its start: the frame that contains it (`RenderFrames`).
    public static func capture(_ graph: RenderGraph, renderedSeconds: Double) async throws -> ClipStillFrame {
        try await capture(graph.composition, videoComposition: graph.videoComposition, renderedSeconds: renderedSeconds)
    }

    /// The frame of a render's composition (an export graph's, or the preview item's asset and video composition) at
    /// `renderedSeconds`, the frame that contains it, kept to the frames the writer writes.
    public static func capture(_ asset: AVAsset, videoComposition: AVVideoComposition, renderedSeconds: Double) async throws -> ClipStillFrame {
        try await ClipStillCapturer(asset, videoComposition: videoComposition).frame(at: renderedSeconds)
    }

    /// The whole frame as the export draws it at this time: its own colour, captions, titles, the disclosure and the
    /// clip's graphics, drawn first if the cache lacks them. Graphics that can't be drawn fail it in words, from a
    /// preview's render too (the chat's finished frames, review 4b, 11).
    public func finished() async throws -> CGImage {
        try await prepareScene(inWords: true)
        return try Self.image(try await request().rendered(by: Self.compositor, instruction: instruction))
    }

    /// The creator's own Context demo picture or recording is drawn in this frame.
    public var showsContextDemo: Bool { instruction.demoLayer != nil }

    /// The footage key of the companion recording drawn over the speaker in this frame (B-roll, a screenshot or a stack).
    public var footageKey: String? { instruction.footage?.sourceKey }

    /// What `check`'s text-over-face note measures in this frame (scene plan, package 2, item 3), on the finished geometry:
    /// each text box of `kinds` (effects by id, and the caption page) as drawn, normalized to the output frame from the top
    /// left, with the boxes the tools' moves would draw; and the compositor's own picture before text, for the face, scaled
    /// to at most `faceEdge` pixels: with the stack, the cutaway's region and its fade as they are, so a speaker a cutaway
    /// covers isn't measured and a stacked one is. No picture when the creator's own picture fills the frame.
    func textGeometry(kinds: [TextOverFace.Key: TextOverFace.Kind]) throws -> (boxes: [TextOverFace.Box], camera: StillPicture?) {
        let request = request()
        let framed: FrameCompositor.FramedPicture
        do { framed = try FrameCompositor.framedPicture(request, instruction: instruction) }
        catch let failure as FrameCompositor.FrameFailure { throw failure.error }
        let window = FrameCompositor.normalizedCrop(framed.crop, in: framed.sourceExtent)
        let motionCrop = FrameCompositor.motionCrop(FrameCompositor.motionTransform(instruction, sourceTime: framed.sourceTime, crop: window), size: size)
        let motionWindow = motionCrop.map {
            ClipEffect.Rect(x: $0.minX / size.width, y: (size.height - $0.maxY) / size.height, width: $0.width / size.width, height: $0.height / size.height)
        }
        func normalized(_ extent: CGRect) -> ClipEffect.Rect {
            ClipEffect.Rect(x: extent.minX / size.width, y: (size.height - extent.maxY) / size.height,
                            width: extent.width / size.width, height: extent.height / size.height)
        }
        var boxes: [TextOverFace.Box] = []
        let caption = instruction.captionBand(at: framed.editedTime, output: size)
        if let effects = instruction.effects {
            let timeline = instruction.request.timeline
            let controls = instruction.request.clipControls
            func placed(_ positions: [String: ClipEffect.Position] = [:]) -> [EffectFrames.PlacedOverlay] {
                effects.placed(output: size, time: framed.sourceTime, outputTime: framed.editedTime, mapTime: timeline.mapTime,
                               mapEndTime: timeline.mapEndTime, source: framed.sourceExtent, crop: framed.crop, controls: controls,
                               motionCrop: motionWindow, caption: caption, positions: positions)
            }
            for overlay in placed() {
                let id = overlay.effect.id
                guard let kind = kinds[.effect(id)] else { continue }
                var moves: [TextOverFace.Move: ClipEffect.Rect] = [:]
                for (move, position) in Self.moves(kind, from: overlay.effect.position) {
                    if let moved = placed([id: position]).first(where: { $0.effect.id == id }) { moves[move] = normalized(moved.image.extent) }
                }
                boxes.append(.init(item: id, rect: normalized(overlay.image.extent), moves: moves.isEmpty ? nil : moves))
            }
        }
        if kinds[.captions] != nil, let caption { boxes.append(.init(key: .captions, rect: caption)) }
        guard instruction.demoLayer?.whole != true else { return (boxes, nil) }
        let camera: CIImage
        do { camera = try FrameCompositor.compose(request, instruction: instruction, text: false) }
        catch let failure as FrameCompositor.FrameFailure { throw failure.error }
        return (boxes, StillPicture(image: camera, size: size))
    }

    /// The positions the tools can give a text instead of `current`: a title to the bottom or the top (a region picks the
    /// nearest), a lower third to the other side. A sticker has none: the timeline tool can't change its corner. Captions
    /// and graphics have none either.
    static func moves(_ kind: TextOverFace.Kind, from current: ClipEffect.Position?) -> [(TextOverFace.Move, ClipEffect.Position)] {
        switch kind {
        case .title:
            let position = current ?? .top
            let row: Int = switch position { case .top, .topLeft, .topRight: 0; case .center: 1; default: 2 }
            return (row < 2 ? [(.down, .bottom)] : []) + (row > 0 ? [(.up, .top)] : [])
        case .lowerThird:
            return [(.otherSide, current == .bottomRight ? .bottomLeft : .bottomRight)]
        case .sticker, .graphic, .captions:
            return []
        }
    }

    /// The framed picture `o` just before the grade, at the export's output size (Core Image coordinates from the origin).
    public func stillBeforeGrade() throws -> CIImage {
        do { return try FrameCompositor.framedPicture(request(), instruction: instruction).image }
        catch let failure as FrameCompositor.FrameFailure { throw failure.error }
    }

    /// The frame's picture mapping: the clip's controls and the visible source window a source-space mark is drawn through.
    public func markFraming() throws -> (controls: ProjectClipControls?, crop: ClipEffect.Rect) {
        (instruction.request.clipControls, try markGeometry())
    }

    public func markAim(_ shown: FrameMark, clipId: String?, seconds: Double) throws -> AgentAim? {
        let geometry = try markGeometry()
        let source = shown.unmapped(controls: instruction.request.clipControls, crop: geometry)
        return source.region == nil ? nil : .mark(clipId, seconds: seconds, shape: source)
    }

    public func markedImage(_ aim: AgentAim) async throws -> LLMImage? {
        guard let shape = aim.shape, let seconds = aim.seconds else { return nil }
        let shown = shape.mapped(controls: instruction.request.clipControls, crop: try markGeometry())
        // A marked frame goes to the chat, which looks at the frame as it will be: it waits for the scene.
        try await prepareScene()
        let image = try await Self.image(request().rendered(by: Self.compositor, instruction: instruction))
        let jpeg = try FrameJPEG.encode(image, edge: 320) { context, size in Self.draw(shown, in: context, size: size) }
        return Self.markedImage(jpeg, seconds: seconds)
    }

    private static func markedImage(_ jpeg: Data, seconds: Double) -> LLMImage? {
        guard let dimensions = FrameJPEG.size(jpeg) else { return nil }
        return .init(label: "Marked frame at \(AgentAim.time(seconds))", mediaType: "image/jpeg", data: jpeg,
                     width: dimensions.width, height: dimensions.height)
    }

    private static func draw(_ shape: FrameMark, in context: CGContext, size: CGSize) {
        let path = CGMutablePath()
        for stroke in shape.strokes {
            path.addLines(between: stroke.map { CGPoint(x: $0.x * size.width, y: (1 - $0.y) * size.height) })
        }
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 0.9)
        context.setLineWidth(4)
        context.addPath(path)
        context.strokePath()
        context.setStrokeColor(red: 1, green: 0.83, blue: 0.12, alpha: 1)
        context.setLineWidth(2)
        context.addPath(path)
        context.strokePath()
    }

    private func markGeometry() throws -> ClipEffect.Rect {
        let picture = try FrameCompositor.framedPicture(request(), instruction: instruction)
        guard var result = FrameCompositor.normalizedCrop(picture.crop, in: picture.sourceExtent) else {
            throw VoxClipError.decodeFailed("Cannot map the marked frame")
        }
        let transform = FrameCompositor.motionTransform(instruction, sourceTime: picture.sourceTime, crop: result)
        if let motion = FrameCompositor.motionCrop(transform, size: size) {
            result.x += result.width * motion.minX / size.width
            result.y += result.height * (size.height - motion.maxY) / size.height
            result.width *= motion.width / size.width
            result.height *= motion.height / size.height
        }
        return result
    }

    /// The whole frame as preview and export draw it at this time, with the colour state of `colorOf` (its look, adjustments
    /// and grade) in place of the clip's: byte for byte the export's frame with that colour, captions and titles included.
    /// The framing stays the render's own (shape, flip, quarter turns, reframe), whatever `colorOf` holds; nil removes the
    /// colour state, for Compare's As filmed. A still that only helps the hand (hover, Compare, drags) shows the scene as
    /// far as it is drawn; `waitsForScene` (the chat's finished frames, an exported still) draws what it lacks first.
    public func still(colorOf controls: ProjectClipControls?, waitsForScene: Bool = false) async throws -> CGImage {
        var render = instruction.request
        render.clipControls = Self.colour(of: controls, over: render.clipControls)
        if waitsForScene { try await prepareScene() }
        let buffer = try await request().rendered(by: Self.compositor, instruction: instruction.forStill(request: render))
        return try Self.image(buffer)
    }

    /// A still that waits shows the clip's scene as the export does (look change 2): its one frame is drawn if the cache
    /// lacks it, and its person mask is made. A preview's still that can't make them shows what is drawn; an export's
    /// fails, and so does any still `inWords`, with the reason.
    private func prepareScene(inWords: Bool = false) async throws {
        guard let scene = instruction.scene, let n = scene.beatFrame(at: renderedTime, size: size) else { return }
        if inWords, let problem = scene.problem { throw VoxClipError.exportFailed("This clip's graphics can't be drawn: \(problem)") }
        guard scene.frame(at: renderedTime, size: size) != nil else { return }
        do { try await scene.prepare(still: n) } catch {
            if scene.forPreview, !inWords, !(error is CancellationError) { return }
            throw error
        }
    }

    /// `framing` with the look, adjustments and grade of `colour` (none when nil); nil when nothing is left to render.
    static func colour(of colour: ProjectClipControls?, over framing: ProjectClipControls?) -> ProjectClipControls? {
        var merged = framing ?? ProjectClipControls(clipId: colour?.clipId ?? "")
        merged.look = colour?.look ?? .original
        merged.colorAdjustments = colour?.colorAdjustments
        merged.colorGrade = colour?.colorGrade
        return merged.isDefault ? nil : merged
    }

    /// One look's tile: `o` graded with `controls` (P, L, A, T and the mix) as the export grades it, then the square centred
    /// on `center` (the face anchor in the output frame, normalised from the top left; nil for the middle) and kept inside
    /// it, scaled to `pixels` × `pixels` by the compositor's scaler, then the vignette at the tile's own size. Grading before
    /// scaling keeps the tile the export's frame scaled down (the grade isn't linear, so scaling first would differ at
    /// edges); the colour kernels only run where the scaler reads. Grain is left out: its cells vanish at tile size.
    public func tile(controls: ProjectClipControls, center: (x: Double, y: Double)?, pixels: Int) throws -> CGImage {
        try Self.tile(of: try stillBeforeGrade(), size: size, controls: controls, center: center, pixels: pixels,
                      library: instruction.request.cameraLUTLibrary ?? ImportedLUTLibrary())
    }

    /// One look's tile of a picture that is no frame of the clip: the looks' test card while a still is missing or can't be
    /// read (looks spec section 7). `image` stands for `o` and is graded, cut, scaled and vignetted as `tile` does, with no
    /// colour management, as the compositor reads frames.
    public static func tile(of image: CGImage, controls: ProjectClipControls, center: (x: Double, y: Double)?, pixels: Int) throws -> CGImage {
        let picture = CIImage(cgImage: image, options: [.colorSpace: NSNull()])
        return try tile(of: picture, size: CGSize(width: image.width, height: image.height), controls: controls, center: center, pixels: pixels)
    }

    private static func tile(of picture: CIImage, size: CGSize, controls: ProjectClipControls, center: (x: Double, y: Double)?,
                             pixels: Int, library: ImportedLUTLibrary = ImportedLUTLibrary()) throws -> CGImage {
        let side = min(size.width, size.height), output = CGSize(width: pixels, height: pixels)
        let square = CompositionFrameGeometry.centered(CGRect(x: 0, y: 0, width: side, height: side), in: CGRect(origin: .zero, size: size),
                                                       x: center?.x ?? 0.5, y: center?.y ?? 0.5)
        let recipe = ClipGradeRecipe(controls: controls)
        let graded = try ClipPicture.grade(picture, recipe: recipe, library: library)
        let scaled = CompositionFrameGeometry.fill(graded, crop: square, output: output)
        let finished = try ClipPicture.finish(scaled, recipe: recipe, width: pixels, height: pixels, frameIndex: 0, hole: nil, grain: false)
        return try Self.image(finished, size: output)
    }

    private func request() -> StillFrameRequest {
        StillFrameRequest(compositionTime: renderedTime, renderSize: size, frames: frames)
    }

    /// A compositor frame as an image, its bytes as drawn (BGRA, tagged Rec. 709 like the frame).
    static func image(_ buffer: CVPixelBuffer) throws -> CGImage {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { throw VoxClipError.decodeFailed("Cannot read the still") }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw VoxClipError.decodeFailed("Cannot read the still") }
        var data = Data(count: 4 * width * height)
        data.withUnsafeMutableBytes { target in
            for row in 0..<height {
                memcpy(target.baseAddress! + 4 * width * row, base + stride * row, 4 * width)
            }
        }
        return try image(data, width: width, height: height,
                         info: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    /// A Core Image picture as a BGRA image through the stills' context, unmanaged like the compositor's.
    static func image(_ picture: CIImage, size: CGSize) throws -> CGImage {
        let width = Int(size.width), height = Int(size.height)
        var data = Data(count: 4 * width * height)
        data.withUnsafeMutableBytes { target in
            context.render(picture, toBitmap: target.baseAddress!, rowBytes: 4 * width, bounds: CGRect(origin: .zero, size: size),
                           format: .BGRA8, colorSpace: nil)
        }
        return try image(data, width: width, height: height,
                         info: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    private static func image(_ data: Data, width: Int, height: Int, info: UInt32) throws -> CGImage {
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4 * width,
                                  space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil,
                                  shouldInterpolate: true, intent: .defaultIntent) else {
            throw VoxClipError.decodeFailed("Cannot make the still's image")
        }
        return image
    }
}

/// What the person notes of a page measure in one frame (scene plan package 5, step 4), at the export's output size: the
/// scene's layers as drawn, the person's mask moved as the camera picture is, the camera picture before anything is drawn
/// over it (for the face), and the captions' place, normalized from the top left.
struct SceneFrameMeasure: @unchecked Sendable {
    let size: CGSize
    let under: CIImage?
    let behind: CIImage?
    let front: CIImage?
    let mask: CIImage?
    let camera: StillPicture?
    let captions: ClipEffect.Rect?
    /// The drawn mask says nobody is in the picture; without it, `mask` nil means no mask was drawn.
    var nobody = false
}

extension ClipStillFrame {
    /// This frame's picture and, when it shows the clip's scene, the scene drawn first if the cache lacks it, with the
    /// person mask it is drawn with. Without a scene, only the camera picture and the captions' place. The camera picture
    /// and the mask both get the clip's motion cue, as the compositor draws them (review 5, cause 6).
    func pictureMeasure() async throws -> SceneFrameMeasure {
        let request = request()
        guard let scene = instruction.scene, let n = scene.frame(at: renderedTime, size: size) else {
            let framed: FrameCompositor.FramedPicture
            do { framed = try FrameCompositor.framedPicture(request, instruction: instruction) }
            catch let failure as FrameCompositor.FrameFailure { throw failure.error }
            return .init(size: size, under: nil, behind: nil, front: nil, mask: nil,
                         camera: instruction.demoLayer?.whole == true ? nil : StillPicture(image: moved(framed.image, framed), size: size),
                         captions: instruction.captionBand(at: framed.editedTime, output: size))
        }
        try await prepareScene()
        let framed: FrameCompositor.FramedPicture
        do { framed = try FrameCompositor.framedPicture(request, instruction: instruction) }
        catch let failure as FrameCompositor.FrameFailure { throw failure.error }
        func layer(_ layer: SceneLayer) -> CIImage? {
            if case .image(let image) = scene.image(layer, frame: n, output: size) { return image }
            return nil
        }
        var mask: CIImage?
        var nobody = false
        switch try scene.person(atEdited: framed.editedTime) {
        case .mask(let frame):
            let picture = ClipPicture.orient(frame.image(in: framed.upright), controls: instruction.request.clipControls)
            mask = moved(CompositionFrameGeometry.fill(picture, crop: framed.crop, output: size), framed)
        case .nobody: nobody = true
        case .notMade: break
        }
        let captions = scene.hidesCaptions(at: renderedTime, size: size) ? nil : instruction.captionBand(at: framed.editedTime, output: size)
        let camera = instruction.demoLayer?.whole == true ? nil : StillPicture(image: moved(framed.image, framed), size: size)
        return .init(size: size, under: layer(.under), behind: layer(.behind), front: layer(.front), mask: mask, camera: camera, captions: captions,
                     nobody: nobody)
    }

    /// `image`, filled to the output size, moved by the clip's motion cue at this frame as the compositor moves the picture.
    private func moved(_ image: CIImage, _ framed: FrameCompositor.FramedPicture) -> CIImage {
        let window = FrameCompositor.normalizedCrop(framed.crop, in: framed.sourceExtent)
        guard let motion = FrameCompositor.motionCrop(FrameCompositor.motionTransform(instruction, sourceTime: framed.sourceTime, crop: window),
                                                      size: size) else { return image }
        return CompositionFrameGeometry.fill(image, crop: motion, output: size)
    }
}

/// A still's picture not drawn yet: `bitmap` draws it, at most `edge` pixels on its long edge, where the caller runs it
/// (the Vision queue), never on a Swift worker.
struct StillPicture: @unchecked Sendable {
    let image: CIImage
    let size: CGSize

    func bitmap(edge: Int) throws -> CGImage {
        let scale = min(1, Double(edge) / Double(max(size.width, size.height)))
        let scaled = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let picture = image.transformed(by: CGAffineTransform(scaleX: scaled.width / size.width, y: scaled.height / size.height))
        return try ClipStillFrame.image(picture, size: scaled)
    }
}

/// Takes stills of one render's composition with one image generator, one time after another, so a caller that needs
/// several frames builds the render once and holds one frame's buffers at a time. A cancelled task cancels the generator.
public final class ClipStillCapturer: @unchecked Sendable {
    private let asset: AVAsset
    private let capture: ClipStillCapture
    private let generator: AVAssetImageGenerator
    private let frameDuration: CMTime
    private let fps: Double
    /// The frames the writer writes for this render (`RenderRequest.frameCount`).
    private let written: Int?

    public convenience init(_ graph: RenderGraph) throws {
        try self.init(graph.composition, videoComposition: graph.videoComposition)
    }

    public init(_ asset: AVAsset, videoComposition: AVVideoComposition) throws {
        let capture = ClipStillCapture()
        var instructions: [RenderInstruction] = []
        for item in videoComposition.instructions {
            guard let instruction = item as? RenderInstruction else { throw VoxClipError.decodeFailed("A still needs the shared frame compositor") }
            instructions.append(instruction.forStill(capture: capture))
        }
        guard let fps = instructions.first?.request.output.fps, fps > 0 else { throw VoxClipError.decodeFailed("A still needs a frame rate") }
        let frameDuration = videoComposition.frameDuration
        let config = AVVideoComposition.Configuration(colorPrimaries: AVVideoColorPrimaries_ITU_R_709_2,
            colorTransferFunction: AVVideoTransferFunction_ITU_R_709_2, colorYCbCrMatrix: AVVideoYCbCrMatrix_ITU_R_709_2,
            customVideoCompositorClass: videoComposition.customVideoCompositorClass, frameDuration: frameDuration, instructions: instructions,
            renderSize: videoComposition.renderSize)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.videoComposition = AVVideoComposition(configuration: config)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        self.asset = asset; self.capture = capture; self.generator = generator; self.frameDuration = frameDuration; self.fps = fps
        written = instructions.first?.request.frameCount
    }

    /// The frame at `renderedSeconds` from the render's start: the one that contains it, kept to the frames written.
    public func frame(at renderedSeconds: Double) async throws -> ClipStillFrame {
        let duration = try await asset.load(.duration)
        // The frame that contains the time, held to the last one the writer writes and the composition has (review 4b, 6 and 12).
        let frames = max(0, Int((duration.seconds / frameDuration.seconds - 1e-6).rounded(.up)))
        let index = RenderFrames.frame(at: renderedSeconds, fps: fps, count: min(frames, written ?? frames))
        capture.reset()
        nonisolated(unsafe) let generator = generator
        _ = try await withTaskCancellationHandler {
            try await generator.image(at: CMTimeMultiply(frameDuration, multiplier: Int32(clamping: index)))
        } onCancel: { generator.cancelAllCGImageGeneration() }
        try Task.checkCancellation()
        guard let captured = capture.taken else { throw VoxClipError.decodeFailed("Cannot read the still's frame") }
        return ClipStillFrame(instruction: captured.instruction, frames: captured.frames, renderedTime: captured.time, size: captured.size)
    }
}

/// Keeps the frames the compositor was given for a still's capture.
final class ClipStillCapture: @unchecked Sendable {
    struct Captured {
        let instruction: RenderInstruction
        let frames: [CMPersistentTrackID: CVPixelBuffer]
        let time: CMTime
        let size: CGSize
    }

    private let lock = NSLock()
    private var captured: Captured?

    func keep(_ request: any CompositorFrame, instruction: RenderInstruction) {
        var frames: [CMPersistentTrackID: CVPixelBuffer] = [:]
        for value in instruction.requiredSourceTrackIDs ?? [] {
            guard let id = (value as? NSNumber)?.int32Value, let frame = request.sourceFrame(byTrackID: id) else { continue }
            frames[id] = frame
        }
        let kept = Captured(instruction: instruction.forStill(), frames: frames, time: request.compositionTime, size: request.renderSize)
        lock.withLock { captured = kept }
    }

    var taken: Captured? { lock.withLock { captured } }

    /// Forgets the last capture, before the next one is asked for.
    func reset() { lock.withLock { captured = nil } }
}

/// A still's frame for the compositor: the captured source frames, and the drawn frame handed back.
final class StillFrameRequest: CompositorFrame, @unchecked Sendable {
    let compositionTime: CMTime
    let renderSize: CGSize
    private let frames: [CMPersistentTrackID: CVPixelBuffer]
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Drawn, any Error>?
    private var stopped = false

    /// The caller stopped: the queued draw finishes cancelled without drawing.
    var isCancelled: Bool { lock.withLock { stopped } }

    struct Drawn: @unchecked Sendable { let buffer: CVPixelBuffer }

    init(compositionTime: CMTime, renderSize: CGSize, frames: [CMPersistentTrackID: CVPixelBuffer]) {
        self.compositionTime = compositionTime; self.renderSize = renderSize; self.frames = frames
    }

    func rendered(by compositor: FrameCompositor, instruction: RenderInstruction) async throws -> CVPixelBuffer {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Drawn, any Error>) in
                let queued = lock.withLock { () -> Bool in
                    guard !stopped else { return false }
                    self.continuation = continuation
                    return true
                }
                guard queued else { continuation.resume(throwing: CancellationError()); return }
                compositor.renderStill(self, instruction: instruction)
            }.buffer
        } onCancel: {
            // Only this still: the compositor's other work, and its generation, stay as they are.
            lock.withLock { stopped = true }
            finishCancelledRequest()
        }
    }

    func newPixelBuffer() -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferMetalCompatibilityKey as String: true, kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        CVPixelBufferCreate(kCFAllocatorDefault, Int(renderSize.width), Int(renderSize.height), kCVPixelFormatType_32BGRA,
                            attributes as CFDictionary, &buffer)
        return buffer
    }

    func sourceFrame(byTrackID trackID: CMPersistentTrackID) -> CVPixelBuffer? { frames[trackID] }

    func finish(withComposedVideoFrame composedVideoFrame: CVPixelBuffer) { resume(.success(Drawn(buffer: composedVideoFrame))) }

    func finish(with error: any Error) { resume(.failure(error)) }

    func finishCancelledRequest() { resume(.failure(CancellationError())) }

    private func resume(_ result: Result<Drawn, any Error>) {
        let waiting = lock.withLock { () -> CheckedContinuation<Drawn, any Error>? in
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: result)
    }
}
