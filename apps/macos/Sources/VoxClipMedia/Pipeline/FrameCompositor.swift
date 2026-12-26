import Foundation
import AVFoundation
import CoreImage
import CoreVideo
import ImageIO
import Metal
import Synchronization
import VoxClipCore
import VoxClipSceneClient

/// A preview item's compositor failures (design.md §5.4.4 g): the compositor reports each failed or degraded preview frame
/// with its fixed reason, and the item's owner hears about the first one only. Exports never get one.
public final class PreviewFrameFailures: Sendable {
    private let reported = Mutex<[PreviewFailureReason]>([])
    private let onFirst: @Sendable (PreviewFailureReason) -> Void
    public init(onFirst: @escaping @Sendable (PreviewFailureReason) -> Void) { self.onFirst = onFirst }

    /// The reasons reported so far, first first; each reason once.
    public var reasons: [PreviewFailureReason] { reported.withLock { $0 } }

    func report(_ reason: PreviewFailureReason) {
        let first = reported.withLock { reasons -> Bool in
            guard !reasons.contains(reason) else { return false }
            reasons.append(reason)
            return reasons.count == 1
        }
        if first { onFirst(reason) }
    }
}

/// Mutable render resources are confined to renderQueue; generation is protected by Mutex.
public class FrameCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    private let renderQueue = DispatchQueue(label: "com.voxclip.frames", qos: .userInitiated)
    private let generation = Mutex<UInt64>(0)
    private let context: CIContext
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let videoColorSpace = CGColorSpace(name: CGColorSpace.itur_709)!
    private var pending: [UUID: (any CompositorFrame, Task<Void, Never>, CVPixelBuffer)] = [:]

    public var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_32BGRA],
         kCVPixelBufferMetalCompatibilityKey as String: true]
    }
    public var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferMetalCompatibilityKey as String: true]
    }
    public override init() {
        let options: [CIContextOption: Any] = [.cacheIntermediates: false, .workingColorSpace: NSNull()]
        if let device = MTLCreateSystemDefaultDevice() { context = CIContext(mtlDevice: device, options: options) }
        else { context = CIContext(options: options) }
        super.init()
    }
    public func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {
        renderQueue.async { self.context.clearCaches() }
    }

    public func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        let current = generation.withLock { $0 }
        renderQueue.async {
            guard self.generation.withLock({ $0 }) == current else { request.finishCancelledRequest(); return }
            guard let instruction = request.videoCompositionInstruction as? RenderInstruction else {
                request.finish(with: VoxClipError.decodeFailed("Missing render instruction")); return
            }
            self.render(request, instruction: instruction, generation: current)
        }
    }

    public func cancelAllPendingVideoCompositionRequests() {
        generation.withLock { $0 &+= 1 }
        renderQueue.async {
            for (request, task, _) in self.pending.values {
                task.cancel()
                request.finishCancelledRequest()
            }
            self.pending.removeAll()
        }
    }

    /// Stills this compositor drew, for the tests that check a stopped one draws nothing.
    static let drawnStills = Mutex(0)

    /// Renders a still (`ClipStillFrame`) through the same path as preview and export. A still whose caller stopped while
    /// it waited in the queue finishes cancelled without drawing.
    func renderStill(_ request: StillFrameRequest, instruction: RenderInstruction) {
        let current = generation.withLock { $0 }
        renderQueue.async {
            guard !request.isCancelled else { request.finishCancelledRequest(); return }
            Self.drawnStills.withLock { $0 += 1 }
            self.render(request, instruction: instruction, generation: current)
        }
    }

    /// Runs `work` on the compositor's own queue, as a draw would: the tests use it to hold the queue.
    func onRenderQueue(_ work: @escaping @Sendable () -> Void) { renderQueue.async(execute: work) }

    private func render(_ request: any CompositorFrame, instruction: RenderInstruction, generation current: UInt64) {
        autoreleasepool {
            guard generation.withLock({ $0 }) == current else { request.finishCancelledRequest(); return }
            if let capture = instruction.stillCapture {
                // A still's capture keeps the decoded frames and draws nothing (`ClipStillFrame.capture`).
                capture.keep(request, instruction: instruction)
                guard let output = request.newPixelBuffer() else { request.finish(with: VoxClipError.decodeFailed("Cannot allocate video frame")); return }
                request.finish(withComposedVideoFrame: output); return
            }
            guard let output = request.newPixelBuffer() else {
                fail(request, instruction, .frameBuffer, VoxClipError.decodeFailed("Cannot allocate video frame")); return
            }
            let image: CIImage
            do { image = try Self.compose(request, instruction: instruction) }
            catch let failure as FrameFailure { fail(request, instruction, failure.reason, failure.error); return }
            catch { fail(request, instruction, .frameBuffer, error); return }
            let size = request.renderSize
            context.render(image, to: output, bounds: CGRect(origin: .zero, size: size), colorSpace: nil)
            CVBufferSetAttachment(output, kCVImageBufferCGColorSpaceKey, videoColorSpace, .shouldPropagate)
            CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
            drawCaptions(request, instruction: instruction, into: output, generation: current)
        }
    }

    /// A frame that can't be drawn, with the reason a preview reports.
    struct FrameFailure: Error {
        let reason: PreviewFailureReason
        let error: any Error
    }

    /// The framed picture `o`, just before the grade (looks spec 2026-11-28, section 7): the source oriented, cropped and
    /// filled to the output, with any lip-sync layer, context demo and illustration.
    struct FramedPicture {
        let image: CIImage
        let sourceExtent: CGRect
        let crop: CGRect
        let editedTime: Double
        let sourceTime: Double
        /// The camera picture's extent once upright, before the clip's flip and turns: a person mask is laid over it.
        var upright: CGRect = .zero
        /// How much of the camera picture is covered here (0 to 1): a context demo replaces it, an illustration fades over it.
        var cover: Double = 0
    }

    static func framedPicture(_ request: any CompositorFrame, instruction: RenderInstruction) throws -> FramedPicture {
        let size = request.renderSize
        guard let source = request.sourceFrame(byTrackID: instruction.sourceTrackID) else {
            throw FrameFailure(reason: .sourceFrame, error: VoxClipError.decodeFailed("Missing source video frame"))
        }
        let controls = instruction.request.clipControls
        // Captions, motion, effects and Voice Lab layers keep edited times; a clip's speed scales the rendered clock.
        let editedTime = instruction.request.speedTiming.edited(request.compositionTime.seconds)
        let cameraImage = try Self.cameraImage(source, profile: instruction.sourceLogProfile, choice: instruction.sourceLogChoice,
            dLogMLUT: instruction.request.dLogMLUT, library: instruction.request.cameraLUTLibrary)
        let upright = cameraImage.oriented(instruction.orientation)
        var cover = 0.0
        var image = ClipPicture.orient(upright, controls: controls)
        let sourceExtent = image.extent
        let aspectCrop = Self.aspectCrop(source: image.extent, output: size, controls: controls, part: instruction.partReframe)
        var crop = aspectCrop
        if instruction.videoZoom > 1 {
            let anchor = controls?.mapAnchor(x: instruction.videoAnchorX, y: instruction.videoAnchorY)
                ?? (x: instruction.videoAnchorX, y: instruction.videoAnchorY)
            crop = CompositionFrameGeometry.faceCrop(in: image.extent, aspectCrop: crop, scale: instruction.videoZoom,
                faceX: anchor.x, faceY: anchor.y)
        }
        image = CompositionFrameGeometry.fill(image, crop: crop, output: size)
        if let story = instruction.storyLayer, let joined = try story.picture(request, at: editedTime, controls: controls, normalize: { buffer, recordingKey in
            try Self.cameraImage(buffer, profile: instruction.recordingLogProfiles[recordingKey],
                choice: instruction.request.recordingLogChoices[recordingKey], dLogMLUT: instruction.request.dLogMLUT,
                library: instruction.request.cameraLUTLibrary)
        }) {
            image = joined
            // Two pictures move here and no one mask fits both (review 4b, 8): `under` and `behind` go as under any other
            // cover, `front` stays.
            if instruction.scene != nil, story.kind != .cut { cover = 1 }
        }
        if let correction = instruction.colorCorrection {
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: correction.scale, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: correction.scale, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: correction.scale, w: 0),
                "inputBiasVector": CIVector(x: correction.bias, y: correction.bias, z: correction.bias, w: 0)])
        }
        for layers in Dictionary(grouping: instruction.lipsyncLayers, by: \.trackID).values {
            let time = editedTime
            let weighted = layers.map { layer in
                (layer, LipsyncFrameBlend.weight(time: time, start: layer.output.start.seconds,
                    end: layer.output.end.seconds, fps: instruction.request.output.fps))
            }
            guard let (layer, weight) = weighted.max(by: { $0.1 < $1.1 }), weight > 0 else { continue }
            guard let frame = request.sourceFrame(byTrackID: layer.trackID) else {
                throw FrameFailure(reason: .lipsyncFrame, error: LipsyncError.invalidMedia)
            }
            let captured = ClipPicture.orient(try Self.cameraImage(frame).oriented(layer.orientation), controls: controls)
            let replacement = CompositionFrameGeometry.fill(captured,
                crop: Self.aspectCrop(source: captured.extent, output: size, controls: controls, part: instruction.partReframe), output: size)
            image = replacement.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: image, kCIInputTimeKey: 1 - weight])
        }
        if let layer = instruction.demoLayer, !layer.whole {
            // A context demo (a screen recording) keeps its own orientation: the clip's flip and quarter turns correct
            // the camera's picture, and a mirrored or sideways screen would be unreadable (design.md §6.9). It fills the
            // clip's frame, turned or not, like any other shape. The creator's own picture goes on top later (`compose`).
            guard let demo = request.sourceFrame(byTrackID: layer.trackID) else {
                throw FrameFailure(reason: .demoFrame, error: VoxClipError.decodeFailed("Missing context-demo video frame"))
            }
            let captured = CIImage(cvPixelBuffer: demo).oriented(layer.orientation)
            image = CompositionFrameGeometry.fill(captured, crop: Self.centerCrop(source: captured.extent, output: size), output: size)
            cover = 1
        }
        let sourceTime = instruction.request.timeline.sourceTime(editedTime)
        if let illustration = instruction.effects?.illustration(at: sourceTime, output: size, over: image) {
            image = illustration
            if instruction.scene != nil { cover = max(cover, instruction.effects?.illustrationCover(at: sourceTime) ?? 0) }
        }
        return FramedPicture(image: image, sourceExtent: sourceExtent, crop: crop, editedTime: editedTime, sourceTime: sourceTime,
                             upright: upright.extent, cover: cover)
    }

    private static func cameraImage(_ source: CVPixelBuffer, profile: CameraLogProfile? = nil, choice: String? = nil,
                                    dLogMLUT: String? = nil, library: ImportedLUTLibrary? = nil) throws -> CIImage {
        let attachment = CVBufferCopyAttachment(source, kCVImageBufferLogTransferFunctionKey, nil) as? String
        let detected = CameraLogProfile.detect(transfer: attachment, primaries: nil, makerProfile: nil)
        guard let conversion = RecordingLogChoice.resolve(choice, detected: profile ?? detected, dLogMLUT: dLogMLUT) else {
            return CIImage(cvPixelBuffer: source)
        }
        let encoded = CIImage(cvPixelBuffer: source, options: [.colorSpace: NSNull()])
        if conversion != CameraLogProfile.appleLog.rawValue {
            return try ClipPicture.applyImportedLUT(conversion, to: encoded, from: library ?? ImportedLUTLibrary())
        }
        let kernel = try ClipGradeKernels.require().appleLog
        guard let normalized = kernel.apply(extent: encoded.extent, arguments: [encoded]) else {
            throw VoxClipError.decodeFailed("Apple Log could not be converted to standard color")
        }
        return normalized
    }

    /// The whole picture before captions and the disclosure: the framed picture, the grade, Ask Claude's picture effects,
    /// the motion crop, companion footage, the finish (vignette and grain), a scene's `under` and `behind` layers with the
    /// person in front of them, the creator's own picture, the scene's `front` layer and, with `text`, the frame effects
    /// (titles and stickers). Without them it is the picture the text is drawn over, the one `check`'s text-over-face note
    /// measures: a stacked speaker in the top half, a cutaway over the speaker, fades as they are. Doc/spec/scenes.md
    /// section 18 has the scene's rules.
    static func compose(_ request: any CompositorFrame, instruction: RenderInstruction, text: Bool = true) throws -> CIImage {
        let size = request.renderSize
        let framed = try framedPicture(request, instruction: instruction)
        var cover = framed.cover
        var image = framed.image
        let (editedTime, sourceTime, crop) = (framed.editedTime, framed.sourceTime, framed.crop)
        let controls = instruction.request.clipControls
        // The look grades the picture before any Ask Claude effect: censors cover graded pixels, and pointers, titles
        // and stickers keep their own colours. A colour transform per pixel, so it commutes with the motion crop.
        let lookEffect = instruction.request.effects?.lookEffect(at: sourceTime)
        let timedLook = lookEffect?.look
        let opacity = lookEffect?.explicitFadeOpacity(at: sourceTime) ?? 1
        if let controls {
            let library = instruction.request.cameraLUTLibrary ?? ImportedLUTLibrary()
            let graded = try ClipPicture.grade(image, controls: controls, override: timedLook, library: library)
            image = opacity == 1 ? graded : Self.dissolve(graded, over: try ClipPicture.grade(image, controls: controls, library: library), opacity: opacity)
        } else if let timedLook { image = Self.dissolve(ClipPicture.look(image, timedLook), over: image, opacity: opacity) }
        if let effects = instruction.effects {
            image = effects.picture(image, source: framed.sourceExtent, crop: crop, output: size, time: effects.input.pictureTime(sourceTime),
                                    controls: controls)
        }
        // Pan and zoom is part of the video, so the preview shows it under Reduce Motion too (decision 2026-11-28).
        var motionWindow: ClipEffect.Rect?
        let window = Self.normalizedCrop(crop, in: framed.sourceExtent)
        let motion = Self.motionTransform(instruction, sourceTime: sourceTime, crop: window)
        if let motionCrop = Self.motionCrop(motion, size: size) {
            image = CompositionFrameGeometry.fill(image, crop: motionCrop, output: size)
            motionWindow = .init(x: motionCrop.minX / size.width, y: (size.height - motionCrop.maxY) / size.height,
                                 width: motionCrop.width / size.width, height: motionCrop.height / size.height)
        }
        if let layer = instruction.footage {
            let companion = layer.still.map { CIImage(cgImage: $0) } ?? layer.trackID.flatMap { id in
                request.sourceFrame(byTrackID: id).map { CIImage(cvPixelBuffer: $0).oriented(layer.orientation) }
            }
            guard let companion else {
                throw FrameFailure(reason: .sourceFrame, error: VoxClipError.decodeFailed("Missing companion video frame"))
            }
            let cutaway: CIImage
            if let region = layer.region {
                if let shown = window.flatMap({ FrameMark.renderedRegion(region, controls: controls, crop: $0, motion: motionWindow) }) {
                    let target = CGRect(x: shown.x * size.width, y: (1 - shown.y - shown.height) * size.height,
                                        width: shown.width * size.width, height: shown.height * size.height)
                    cutaway = CompositionFrameGeometry.fill(companion, crop: Self.centerCrop(source: companion.extent, output: target.size), output: target.size)
                        .transformed(by: .init(translationX: target.minX, y: target.minY)).composited(over: image)
                } else { cutaway = image }
            } else {
                cutaway = Self.withFootage(companion, camera: image, kind: layer.kind, output: size)
            }
            let opacity = MusicMix.fadeFactor(at: editedTime - layer.output.start.seconds, duration: layer.output.duration.seconds,
                                              fadeIn: layer.fadeIn, fadeOut: layer.fadeOut)
            image = Self.dissolve(cutaway, over: image, opacity: opacity)
            // A cutaway or a stacked video takes the camera's place; one in a marked region leaves the camera shown.
            if layer.region == nil { cover = max(cover, opacity) }
        }
        if let controls {
            // The finish acts on the output frame by pixel and rendered frame index, so a motion cue doesn't zoom it and it
            // runs on across a cutaway; grain skips the context demo's rectangle, mapped through the motion crop.
            let recipe = ClipGradeRecipe(controls: controls)
            if recipe.hasFinish {
                let width = Int(size.width.rounded()), height = Int(size.height.rounded())
                let index = ClipGrain.frameIndex(renderedSeconds: request.compositionTime.seconds, fps: instruction.request.output.fps)
                let hole = instruction.demoLayer.map { _ in
                    ClipGrain.demoHole(width: width, height: height, motion: motion, placement: ClipEffect.Rect(x: 0, y: 0, width: 1, height: 1))
                }
                image = try ClipPicture.finish(image, recipe: recipe, width: width, height: height, frameIndex: index, hole: hole)
            }
        }
        let sceneFrame = instruction.scene?.frame(at: request.compositionTime, size: size)
        if let scene = instruction.scene, let n = sceneFrame, instruction.demoLayer?.whole != true, cover < 1 {
            image = try Self.sceneBehind(image, scene: scene, frame: n, framed: framed, instruction: instruction, size: size,
                                         motionCrop: motionCrop(motion, size: size), visible: 1 - cover)
        }
        if let layer = instruction.demoLayer, layer.whole {
            // The creator's own picture shows whole and as it is: over the clip's look, its zoom, the footage and the finish,
            // before titles, captions and the disclosure, so a chart keeps its colours and its edges (review 2c).
            guard let demo = request.sourceFrame(byTrackID: layer.trackID) else {
                throw FrameFailure(reason: .demoFrame, error: VoxClipError.decodeFailed("Missing context-demo video frame"))
            }
            image = CompositionFrameGeometry.whole(CIImage(cvPixelBuffer: demo).oriented(layer.orientation), output: size)
        }
        if let scene = instruction.scene, let n = sceneFrame, let front = try Self.sceneLayer(scene, .front, frame: n, size: size) {
            // `front` stays over whatever covers the camera.
            image = front.composited(over: image)
        }
        if text, let effects = instruction.effects {
            let timeline = instruction.request.timeline
            // A title, lower third or sticker that can't be drawn is left out of the frame; preview says so.
            image = effects.frame(image, output: size, time: sourceTime, outputTime: editedTime, mapTime: timeline.mapTime,
                                  mapEndTime: timeline.mapEndTime, source: framed.sourceExtent, crop: crop, controls: controls,
                                  motionCrop: motionWindow, caption: instruction.captionBand(at: editedTime, output: size),
                                  overlayFailed: { instruction.previewFailures?.report(.title) })
        }
        return image
    }

    /// One layer of the scene's frame `n`; nil when it shows nothing. A frame not drawn yet is left out of a preview and
    /// fails an export, which draws every frame first.
    static func sceneLayer(_ scene: SceneFrames, _ layer: SceneLayer, frame n: Int, size: CGSize) throws -> CIImage? {
        switch scene.image(layer, frame: n, output: size) {
        case .none: return nil
        case .image(let image): return image
        case .missing:
            if scene.forPreview { scene.noteLacking(n); return nil }
            throw FrameFailure(reason: .frameBuffer, error: VoxClipError.exportFailed("The scene's graphics for frame \(n) are not drawn."))
        }
    }

    /// `under` and `behind` over the finished picture with the person in front of them, faded with the camera
    /// (`visible` is how much of it shows). The mask goes through every move the camera picture went through, none of
    /// its colour steps. Without anybody there the layers are simply on the video; a preview whose mask is not made yet
    /// leaves both out rather than cover the person.
    static func sceneBehind(_ image: CIImage, scene: SceneFrames, frame n: Int, framed: FramedPicture, instruction: RenderInstruction,
                            size: CGSize, motionCrop: CGRect?, visible: Double) throws -> CIImage {
        let under = try sceneLayer(scene, .under, frame: n, size: size), behind = try sceneLayer(scene, .behind, frame: n, size: size)
        guard under != nil || behind != nil else { return image }
        let layer = [under, behind].compactMap { $0 }.reduce(CIImage.empty()) { $1.composited(over: $0) }
        let shown: CIImage
        switch try scene.person(atEdited: framed.editedTime) {
        case .notMade:
            scene.noteLacking(n)
            return image
        case .nobody: shown = layer.composited(over: image).cropped(to: image.extent)
        case .mask(let frame):
            var mask = ClipPicture.orient(frame.image(in: framed.upright), controls: instruction.request.clipControls)
            mask = CompositionFrameGeometry.fill(mask, crop: framed.crop, output: size)
            if let motionCrop { mask = CompositionFrameGeometry.fill(mask, crop: motionCrop, output: size) }
            shown = PersonMaskComposite.behind(video: image, layer: layer, mask: mask)
        }
        return dissolve(shown, over: image, opacity: visible)
    }

    static func dissolve(_ foreground: CIImage, over background: CIImage, opacity: Double) -> CIImage {
        if opacity >= 1 { return foreground }
        if opacity <= 0 { return background }
        return background.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: foreground, kCIInputTimeKey: opacity])
    }

    static func withFootage(_ footage: CIImage, camera: CIImage, kind: ClipFootage.Kind, output: CGSize) -> CIImage {
        func fit(_ input: CIImage, to size: CGSize) -> CIImage {
            CompositionFrameGeometry.fill(input, crop: centerCrop(source: input.extent, output: size), output: size)
        }
        if kind != .videoStack { return fit(footage, to: output) }
        let half = CGSize(width: output.width, height: floor(output.height / 2))
        let lower = fit(footage, to: half)
        let upper = fit(camera, to: half).transformed(by: .init(translationX: 0, y: half.height))
        return upper.composited(over: lower).cropped(to: .init(origin: .zero, size: output))
    }

    private func drawCaptions(_ request: any CompositorFrame, instruction: RenderInstruction,
                              into output: CVPixelBuffer, generation current: UInt64) {
        let time = instruction.request.speedTiming.edited(request.compositionTime.seconds)
        // The disclosure is never left out: a frame that can't carry it fails, in preview with a message.
        @Sendable func finishMarked(_ buffer: CVPixelBuffer) {
            guard generation.withLock({ $0 }) == current else { request.finishCancelledRequest(); return }
            do {
                try instruction.disclosure?.draw(into: buffer, at: time)
                request.finish(withComposedVideoFrame: buffer)
            } catch { fail(request, instruction, .disclosure, error) }
        }
        // A caption that can't be drawn fails an export; preview shows the frame without it and reports why.
        @Sendable func captionFailed(_ reason: PreviewFailureReason, _ error: any Error, frame buffer: CVPixelBuffer) {
            if instruction.request.forPreview, let failures = instruction.previewFailures {
                failures.report(reason)
                finishMarked(buffer)
            } else { request.finish(with: error) }
        }
        if instruction.scene?.hidesCaptions(at: request.compositionTime, size: request.renderSize) == true {
            // The clip's scene draws its own words while its graphics show (doc/spec/scenes.md section 18); the disclosure
            // still shows.
            finishMarked(output)
            return
        }
        if let layout = instruction.request.captionLayout {
            do {
                guard let rasterizer = instruction.rasterizer else {
                    captionFailed(.resources, VoxClipError.sharedResourcesMissing, frame: output); return
                }
                try (instruction.captionDrawHook ?? Self.drawLayout)(rasterizer, layout, time, output,
                    instruction.request.forPreview ? CVPixelBufferGetWidth(output) : nil)
                finishMarked(output)
            } catch { captionFailed(.captionLayout, error, frame: output) }
            return
        }
        guard let page = instruction.page(at: time), let style = instruction.request.style else {
            finishMarked(output)
            return
        }
        guard let rasterizer = instruction.legacyRasterizer ?? instruction.rasterizer else {
            captionFailed(.resources, VoxClipError.sharedResourcesMissing, frame: output); return
        }
        let width = CVPixelBufferGetWidth(output)
        let height = CVPixelBufferGetHeight(output)
        let complete: @Sendable (CaptionRaster, CVPixelBuffer) -> Void = { overlay, buffer in
            guard self.generation.withLock({ $0 }) == current else { request.finishCancelledRequest(); return }
            guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
                captionFailed(.captionRaster, VoxClipError.decodeFailed("Cannot lock caption frame"), frame: buffer); return
            }
            guard overlay.width > 0, overlay.height > 0, overlay.bytesPerRow >= overlay.width * 4,
                  overlay.rgba.count >= overlay.bytesPerRow * overlay.height,
                  let provider = CGDataProvider(data: overlay.rgba as CFData),
                  let caption = CGImage(width: overlay.width, height: overlay.height, bitsPerComponent: 8, bitsPerPixel: 32,
                      bytesPerRow: overlay.bytesPerRow, space: self.colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
                  let graphics = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: self.colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
                CVPixelBufferUnlockBaseAddress(buffer, [])
                captionFailed(.captionRaster, VoxClipError.decodeFailed("Invalid caption raster"), frame: buffer); return
            }
            graphics.draw(caption, in: CGRect(x: 0, y: 0, width: width, height: height))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            finishMarked(buffer)
        }
        let id = UUID()
        let task = Task {
            do {
                let overlay = try await rasterizer.rasterize(CaptionRasterRequest(page: page, style: style, time: time, width: width, height: height))
                try Task.checkCancellation()
                self.renderQueue.async {
                    guard let (_, _, buffer) = self.pending.removeValue(forKey: id) else { return }
                    complete(overlay, buffer)
                }
            } catch {
                self.renderQueue.async {
                    guard let (_, _, buffer) = self.pending.removeValue(forKey: id) else { return }
                    if self.generation.withLock({ $0 }) != current || error is CancellationError { request.finishCancelledRequest() }
                    else { captionFailed(.captionRaster, error, frame: buffer) }
                }
            }
        }
        pending[id] = (request, task, output)
    }

    /// Fails the frame; a preview frame also reports `reason` to its item (design.md §5.4.4 g). Exports only fail.
    private func fail(_ request: any CompositorFrame, _ instruction: RenderInstruction,
                      _ reason: PreviewFailureReason, _ error: any Error) {
        if instruction.request.forPreview { instruction.previewFailures?.report(reason) }
        request.finish(with: error)
    }

    /// The shared rasterizer's caption band over `output`; the preview passes its own width.
    static let drawLayout: CaptionLayoutDraw = { rasterizer, layout, time, output, previewWidth in
        try rasterizer.draw(layout, time: time, into: output, previewWidth: previewWidth)
    }

    /// The output frame's crop of the source: centred, or for a portrait or square frame of a clip that follows the face
    /// (`ProjectClipControls.reframe`, ADR-R48), centred on the measured face, kept inside the picture. The centre is
    /// measured on the picture as filmed, so the clip's flip and quarter turns move it with the picture.
    static func aspectCrop(source: CGRect, output: CGSize, controls: ProjectClipControls?, part: ReframeSettings? = nil) -> CGRect {
        let crop = centerCrop(source: source, output: output)
        guard output.height > 0 else { return crop }
        let aspect = Double(output.width / output.height)
        let center: (x: Double, y: Double)?
        if let part, part.mode == ReframeSettings.faceMode, let x = part.centerX, let y = part.centerY, aspect <= 1 + 1e-9 {
            center = (x, y)
        } else { center = controls?.cropCenter(outputAspect: aspect) }
        guard let center else { return crop }
        let mapped = controls?.mapAnchor(x: center.x, y: center.y) ?? center
        return CompositionFrameGeometry.centered(crop, in: source, x: mapped.x, y: mapped.y)
    }

    static func normalizedCrop(_ crop: CGRect, in source: CGRect) -> ClipEffect.Rect? {
        guard source.width > 0, source.height > 0, crop.width > 0, crop.height > 0 else { return nil }
        return .init(x: (crop.minX - source.minX) / source.width, y: (source.maxY - crop.maxY) / source.height,
                     width: crop.width / source.width, height: crop.height / source.height)
    }

    static func motionTransform(_ instruction: RenderInstruction, sourceTime: Double, crop: ClipEffect.Rect?) -> MotionCropTransform {
        MotionCue.transform(atSourceTime: sourceTime, clipID: instruction.request.motionClipID, cues: instruction.request.motionCues) { region in
            crop.flatMap { FrameMark.renderedRegion(region, controls: instruction.request.clipControls, crop: $0) }
        }
    }

    static func motionCrop(_ motion: MotionCropTransform, size: CGSize) -> CGRect? {
        guard motion != .identity else { return nil }
        return CompositionFrameGeometry.crop(in: CGRect(origin: .zero, size: size),
            scale: motion.scale, anchorX: motion.anchorX, anchorY: motion.anchorY)
    }

    static func centerCrop(source: CGRect, output: CGSize) -> CGRect {
        let crop = OutputSizing.centerCrop(
            source: PixelSize(width: Int(source.width.rounded()), height: Int(source.height.rounded())),
            output: PixelSize(width: Int(output.width.rounded()), height: Int(output.height.rounded())))
        return CGRect(x: source.minX + crop.x, y: source.minY + crop.y,
                      width: crop.width, height: crop.height)
    }
}

final class LogFrameCompositor: FrameCompositor, @unchecked Sendable {
    override var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
          kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_32BGRA],
         kCVPixelBufferMetalCompatibilityKey as String: true]
    }
}

/// Draws a caption layout's band into a frame: (rasterizer, layout, edited time, frame, preview width).
typealias CaptionLayoutDraw = @Sendable (CoreTextCaptionRasterizer, CaptionLayoutResult, Double, CVPixelBuffer, Int?) throws -> Void

/// All instruction snapshots are immutable; no AVFoundation object graph is retained.
public final class RenderInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    public let timeRange: CMTimeRange
    public let sourceTrackID: CMPersistentTrackID
    public let request: RenderRequest
    public let enablePostProcessing = false
    public let containsTweening = true
    public var requiredSourceTrackIDs: [NSValue]? {
        var ids: [CMPersistentTrackID] = [sourceTrackID]
        if let demoLayer { ids.append(demoLayer.trackID) }
        ids.append(contentsOf: lipsyncLayers.map(\.trackID))
        if let track = footage?.trackID { ids.append(track) }
        if let storyLayer { ids += [storyLayer.outgoing.trackID, storyLayer.incoming.trackID] }
        return Array(Set(ids)).map { NSNumber(value: $0) }
    }
    public let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid
    let orientation: CGImagePropertyOrientation
    let sourceLogProfile: CameraLogProfile?
    let sourceLogChoice: String?
    let recordingLogProfiles: [String: CameraLogProfile]
    let rasterizer: CoreTextCaptionRasterizer?
    let legacyRasterizer: (any CaptionRasterizer)?
    let disclosure: VoiceLabDisclosureOverlay?
    let demoLayer: CompositionDemoLayer?
    let lipsyncLayers: [LipsyncVideoLayer]
    let colorCorrection: (scale: Double, bias: Double)?
    let contextDemoLease: ContextDemoCompositionLease?
    let videoZoom: Double
    let videoAnchorX: Double
    let videoAnchorY: Double
    let partReframe: ReframeSettings?
    /// The render's picture effects (ai.md §18.5), shared by every instruction of one composition; nil without effects.
    let effects: EffectFrames?
    /// Where a preview item hears about failed or degraded frames; nil for exports.
    let previewFailures: PreviewFrameFailures?
    /// Tests only: replaces the caption layout's draw, to force a failure.
    let captionDrawHook: CaptionLayoutDraw?
    let footage: FootageLayer?
    let storyLayer: StoryPictureLayer?
    /// A still's capture (`ClipStillFrame.capture`): the compositor keeps the decoded frames and draws nothing.
    let stillCapture: ClipStillCapture?
    /// The clip's scene, shared by every instruction of one composition; nil without one.
    let scene: SceneFrames?

    public convenience init(timeRange: CMTimeRange, sourceTrackID: CMPersistentTrackID, request: RenderRequest) {
        self.init(timeRange: timeRange, sourceTrackID: sourceTrackID, request: request, orientation: .up, rasterizer: nil)
    }
    init(timeRange: CMTimeRange, sourceTrackID: CMPersistentTrackID, request: RenderRequest,
         orientation: CGImagePropertyOrientation, rasterizer: CoreTextCaptionRasterizer?,
         sourceLogProfile: CameraLogProfile? = nil, sourceLogChoice: String? = nil, recordingLogProfiles: [String: CameraLogProfile] = [:],
         legacyRasterizer: (any CaptionRasterizer)? = nil, disclosure: VoiceLabDisclosureOverlay? = nil,
         demoLayer: CompositionDemoLayer? = nil, contextDemoLease: ContextDemoCompositionLease? = nil,
         videoZoom: Double = 1, videoAnchorX: Double = 0.5, videoAnchorY: Double = 0.5, partReframe: ReframeSettings? = nil,
         lipsyncLayers: [LipsyncVideoLayer] = [], colorCorrection: (scale: Double, bias: Double)? = nil, effects: EffectFrames? = nil,
         previewFailures: PreviewFrameFailures? = nil, captionDrawHook: CaptionLayoutDraw? = nil, footage: FootageLayer? = nil,
         stillCapture: ClipStillCapture? = nil, storyLayer: StoryPictureLayer? = nil, scene: SceneFrames? = nil) {
        self.timeRange = timeRange; self.sourceTrackID = sourceTrackID; self.request = request
        self.orientation = orientation; self.rasterizer = rasterizer; self.legacyRasterizer = legacyRasterizer
        self.disclosure = disclosure; self.demoLayer = demoLayer; self.contextDemoLease = contextDemoLease
        self.videoZoom = videoZoom; self.videoAnchorX = videoAnchorX; self.videoAnchorY = videoAnchorY
        self.partReframe = partReframe
        self.lipsyncLayers = lipsyncLayers
        self.colorCorrection = colorCorrection
        self.effects = effects
        self.previewFailures = previewFailures
        self.captionDrawHook = captionDrawHook
        self.footage = footage
        self.storyLayer = storyLayer
        self.stillCapture = stillCapture
        self.scene = scene
        self.sourceLogProfile = sourceLogProfile
        self.sourceLogChoice = sourceLogChoice
        self.recordingLogProfiles = recordingLogProfiles
        super.init()
    }

    /// This instruction for a still: another request (a still's controls in place of the clip's) or a capture, and no
    /// preview failure reports, so a still never marks the player's item as failed.
    func forStill(request: RenderRequest? = nil, capture: ClipStillCapture? = nil) -> RenderInstruction {
        RenderInstruction(timeRange: timeRange, sourceTrackID: sourceTrackID, request: request ?? self.request, orientation: orientation,
            rasterizer: rasterizer, sourceLogProfile: sourceLogProfile, sourceLogChoice: sourceLogChoice, recordingLogProfiles: recordingLogProfiles,
            legacyRasterizer: legacyRasterizer, disclosure: disclosure, demoLayer: demoLayer,
            contextDemoLease: contextDemoLease, videoZoom: videoZoom, videoAnchorX: videoAnchorX, videoAnchorY: videoAnchorY,
            partReframe: partReframe, lipsyncLayers: lipsyncLayers, colorCorrection: colorCorrection, effects: effects,
            previewFailures: nil, captionDrawHook: captionDrawHook, footage: footage, stillCapture: capture, storyLayer: storyLayer,
            scene: scene)
    }

    func captionBand(at time: Double, output: CGSize) -> ClipEffect.Rect? {
        let layout = request.captionLayout
        guard layout != nil || request.style != nil, let rect = page(at: time)?.visual,
              rect.width > 0, rect.height > 0 else { return nil }
        let width = layout.map { Double($0.input.frame.width) } ?? Double(output.width)
        let height = layout.map { Double($0.input.frame.height) } ?? Double(output.height)
        guard width > 0, height > 0 else { return nil }
        return .init(x: rect.x / width, y: rect.y / height, width: rect.width / width, height: rect.height / height)
    }

    func page(at time: Double) -> CaptionPage? {
        if let layout = request.captionLayout { return layout.page(at: time) }
        let pages = request.captions.pages
        var lower = 0
        var upper = pages.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if pages[middle].end <= time { lower = middle + 1 } else { upper = middle }
        }
        guard lower < pages.count, pages[lower].start <= time, time < pages[lower].end else { return nil }
        return pages[lower]
    }
}
