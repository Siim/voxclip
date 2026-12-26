import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Vision

/// A test picture with a known answer: people cut out of generated photos with a fixed alpha, laid over a filled-in
/// background, then held still, swayed, zoomed and shaken by closed-form motion. `truth(at:)` is the exact person
/// mask of `picture(at:)`, so every mask can be scored.
public struct TestScene: @unchecked Sendable {
    public struct Person: @unchecked Sendable {
        /// The person, premultiplied by `alpha`, in photo coordinates (origin zero). It already goes on past the
        /// photo's edges where the body does (as below a real frame), so a sway never shows where the photo stops.
        public let picture: CIImage
        /// The alpha as a grey picture (in every channel), in photo coordinates, reaching as far as `picture`.
        public let alpha: CIImage
        /// Photo to output.
        public let place: CGAffineTransform
        /// The centre the person turns about, in photo coordinates.
        public let centre: CGPoint
        /// Shifts this person's sway so two people do not move together.
        public let phase: Double
    }

    public let size: CGSize
    public let background: CIImage
    public let backgroundPlace: CGAffineTransform
    public let people: [Person]
    /// Seconds within each 30 s during which nobody is in the picture.
    public var nobody: [Range<Double>] = [27..<28]
    /// What the camera sees while nobody is there: a strip of the photo no person was in, mirrored across.
    public let empty: CIImage

    public init(size: CGSize, background: CIImage, backgroundPlace: CGAffineTransform, people: [Person], empty: CIImage) {
        self.size = size; self.background = background; self.backgroundPlace = backgroundPlace; self.people = people
        self.empty = empty
    }

    // MARK: Motion (closed form, so any time can be drawn again)

    public struct Pose: Sendable, Equatable {
        public var zoom = 1.0, shakeX = 0.0, shakeY = 0.0
        public var swayX = 0.0, swayY = 0.0, turn = 0.0
    }

    /// Each 8 s: still for 2 s, sway with a slow zoom for 3 s, shake while zooming back for 2 s, still for 1 s.
    public static func pose(at t: Double, phase: Double = 0) -> Pose {
        let u = t.truncatingRemainder(dividingBy: 8)
        var pose = Pose()
        func smooth(_ x: Double) -> Double { let c = min(1, max(0, x)); return c * c * (3 - 2 * c) }
        if u >= 2 && u < 5 { pose.zoom = 1 + 0.12 * smooth((u - 2) / 3) }
        if u >= 5 && u < 7 {
            pose.zoom = 1.12 - 0.12 * smooth((u - 5) / 2)
            pose.shakeX = 6 * sin(2 * .pi * 7.3 * u) + 3 * sin(2 * .pi * 13.1 * u)
            pose.shakeY = 5 * sin(2 * .pi * 9.7 * u + 1)
        }
        if u >= 2 && u < 7 {
            let s = (u - 2) / 5
            pose.swayX = 40 * sin(2 * .pi * (s + phase))
            pose.swayY = 8 * sin(4 * .pi * (s + phase))
            pose.turn = 1.5 * .pi / 180 * sin(2 * .pi * (s + phase))
        }
        return pose
    }

    /// Whether a moment is one of the still stretches (identical pictures).
    public static func isStill(_ t: Double) -> Bool {
        let u = t.truncatingRemainder(dividingBy: 8)
        return u < 2 || u >= 7
    }

    public func present(at t: Double) -> Bool {
        let u = t.truncatingRemainder(dividingBy: 30)
        return !nobody.contains { $0.contains(u) }
    }

    func camera(_ pose: Pose) -> CGAffineTransform {
        CGAffineTransform(translationX: -size.width / 2, y: -size.height / 2)
            .concatenating(CGAffineTransform(scaleX: pose.zoom, y: pose.zoom))
            .concatenating(CGAffineTransform(translationX: size.width / 2 + pose.shakeX, y: size.height / 2 + pose.shakeY))
    }

    func placement(_ person: Person, at t: Double) -> CGAffineTransform {
        let camera = camera(Self.pose(at: t))
        let own = Self.pose(at: t, phase: person.phase)
        let scale = person.place.a
        let sway = CGAffineTransform(translationX: -person.centre.x, y: -person.centre.y)
            .concatenating(CGAffineTransform(rotationAngle: own.turn))
            .concatenating(CGAffineTransform(translationX: person.centre.x + own.swayX / scale, y: person.centre.y + own.swayY / scale))
        return sway.concatenating(person.place).concatenating(camera)
    }

    /// The picture at `t`, origin zero, `size` big.
    public func picture(at t: Double) -> CIImage {
        let bounds = CGRect(origin: .zero, size: size)
        var image = (present(at: t) ? background : empty).clampedToExtent()
            .transformed(by: backgroundPlace.concatenating(camera(Self.pose(at: t))))
        if present(at: t) {
            for person in people { image = person.picture.transformed(by: placement(person, at: t)).composited(over: image) }
        }
        return image.cropped(to: bounds)
    }

    /// The exact person mask of `picture(at:)`, grey in every channel.
    public func truth(at t: Double) -> CIImage {
        let bounds = CGRect(origin: .zero, size: size)
        var image = CIImage(color: .black).cropped(to: bounds)
        if present(at: t) {
            for person in people {
                let alpha = person.alpha.transformed(by: placement(person, at: t))
                // Union of people: max, so overlapping people never add up past one.
                image = alpha.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: image])
            }
        }
        return image.cropped(to: bounds)
    }

    /// The same scene drawn as its own truth: white where the person is, black elsewhere, with the same motion. A video
    /// of it, rendered with the same moves as the real one, shows where those moves put the person.
    public var asTruth: TestScene {
        let black = CIImage(color: .black)
        var truth = TestScene(size: size, background: black, backgroundPlace: backgroundPlace,
                              people: people.map { Person(picture: $0.alpha, alpha: $0.alpha, place: $0.place, centre: $0.centre, phase: $0.phase) },
                              empty: black)
        truth.nobody = nobody
        return truth
    }

    // MARK: Making a scene from photos

    /// A person from `photo`, with its alpha, ready to place.
    public struct Cutout: @unchecked Sendable {
        public let photo: CIImage
        public let alpha: CIImage
        public let filled: CIImage
        public let centre: CGPoint
        /// The photo's widest edge strip with nobody in it, mirrored across the photo's width.
        public let empty: CIImage
    }

    /// One person filling a `size` picture, over the photo's own background with the person filled in. With `headroom`
    /// (a share of the height), the person is that much smaller and stands on the bottom edge, so there is room above
    /// the head; the background still fills the picture.
    public static func single(_ cutout: Cutout, size: CGSize, headroom: CGFloat = 0) -> TestScene {
        let extent = cutout.photo.extent
        let scale = max(size.width / extent.width, size.height / extent.height)
        // Keep the person centred left to right and the head in the picture (crop the bottom).
        let tx = min(0, max(size.width - extent.width * scale, size.width / 2 - cutout.centre.x * scale))
        let ty = size.height - extent.height * scale
        let place = CGAffineTransform(scaleX: scale, y: scale).concatenating(CGAffineTransform(translationX: tx, y: ty))
        // Smaller about the bottom edge under the person's centre (Core Image's origin is at the bottom).
        let x = cutout.centre.x * scale + tx, k = 1 - min(max(headroom, 0), 0.9)
        let smaller = place.concatenating(CGAffineTransform(translationX: -x, y: 0)).concatenating(CGAffineTransform(scaleX: k, y: k))
            .concatenating(CGAffineTransform(translationX: x, y: 0))
        // The photo covers the picture, so its edges stretch outward on every side.
        let person = Person(picture: premultiplied(cutout.photo, cutout.alpha).clampedToExtent(), alpha: cutout.alpha.clampedToExtent(),
                            place: smaller, centre: cutout.centre, phase: 0)
        return TestScene(size: size, background: cutout.filled, backgroundPlace: place, people: [person], empty: cutout.empty)
    }

    /// Two people side by side over the first one's background, standing on the bottom edge.
    public static func pair(_ left: Cutout, _ right: Cutout, size: CGSize) -> TestScene {
        let extent = left.photo.extent
        let scale = max(size.width / extent.width, size.height / extent.height)
        let ty = size.height - extent.height * scale
        let back = CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: (size.width - extent.width * scale) / 2, y: ty))
        func place(_ cutout: Cutout, x: Double) -> CGAffineTransform {
            let s = scale * 0.7
            return CGAffineTransform(scaleX: s, y: s).concatenating(CGAffineTransform(translationX: x - cutout.centre.x * s, y: 0))
        }
        // Each photo is smaller than the picture: its body goes on downward only, never as streaks to the sides.
        func downward(_ image: CIImage) -> CIImage {
            let e = image.extent
            return image.clampedToExtent().cropped(to: CGRect(x: e.minX, y: e.minY - 4 * e.height, width: e.width, height: 5 * e.height))
        }
        let people = [
            Person(picture: downward(premultiplied(left.photo, left.alpha)), alpha: downward(left.alpha),
                   place: place(left, x: size.width * 0.28), centre: left.centre, phase: 0),
            Person(picture: downward(premultiplied(right.photo, right.alpha)), alpha: downward(right.alpha),
                   place: place(right, x: size.width * 0.72), centre: right.centre, phase: 0.37)]
        return TestScene(size: size, background: left.filled, backgroundPlace: back, people: people, empty: left.empty)
    }

    static func premultiplied(_ photo: CIImage, _ alpha: CIImage) -> CIImage {
        // Alpha from the grey picture's red channel, colour multiplied by it.
        let mask = alpha.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 1, y: 0, z: 0, w: 0)])
        return photo.applyingFilter("CIBlendWithAlphaMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: mask])
    }

    /// Cuts the person out of `photo`: the alpha is the mean of three Vision answers on the still photo (accurate
    /// segmentation, person instances and foreground instances, each at full size), so no one method sets the answer.
    /// The background behind the person is filled by push-pull from the rest of the photo. Vision runs on a private
    /// queue. `cache` keeps the alpha as a PNG so a video can be scored later against the same answer.
    public static func cutout(photo url: URL, cache: URL? = nil) async throws -> Cutout {
        guard let photo = CIImage(contentsOf: url) else { throw TestSceneError("cannot read \(url.path)") }
        let image = photo.transformed(by: CGAffineTransform(translationX: -photo.extent.minX, y: -photo.extent.minY))
        let alpha: CIImage
        if let cache, let saved = CIImage(contentsOf: cache) {
            alpha = saved
        } else {
            alpha = try await withCheckedThrowingContinuation { continuation in
                visionQueue.async { continuation.resume(with: Result { try Self.alpha(for: image) }) }
            }
            if let cache { try Self.writePNG(alpha, to: cache) }
        }
        // The answer is crisp, as an in-focus head is: the mean's soft ramp squeezed to a quarter of its width.
        let crisp = alpha.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 4, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 4, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 4, w: 0), "inputBiasVector": CIVector(x: -1.5, y: -1.5, z: -1.5, w: 0)])
            .applyingFilter("CIColorClamp").cropped(to: alpha.extent)
        let centre = Self.centroid(crisp)
        return Cutout(photo: image, alpha: crisp, filled: Self.filled(image, hole: crisp), centre: centre,
                      empty: Self.empty(image, alpha: crisp))
    }

    static let visionQueue = DispatchQueue(label: "person-mask.test-scene.vision")
    static let context = CIContext(options: [.workingColorSpace: NSNull()])

    static func alpha(for image: CIImage) throws -> CIImage {
        let context = Self.context
        let width = Int(image.extent.width), height = Int(image.extent.height)
        guard let cg = context.createCGImage(image, from: image.extent) else { throw TestSceneError("cannot draw photo") }
        let handler = VNImageRequestHandler(cgImage: cg)
        let segmentation = VNGeneratePersonSegmentationRequest()
        segmentation.qualityLevel = .accurate
        segmentation.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let people = VNGeneratePersonInstanceMaskRequest()
        let foreground = VNGenerateForegroundInstanceMaskRequest()
        try handler.perform([segmentation, people, foreground])
        var answers: [CIImage] = []
        if let buffer = segmentation.results?.first?.pixelBuffer {
            let small = CIImage(cvPixelBuffer: buffer)
            let up = CIFilter.edgePreserveUpsample()
            up.inputImage = image
            up.smallImage = small
            answers.append(up.outputImage!.cropped(to: image.extent))
        }
        for observation in [people.results?.first, foreground.results?.first].compactMap({ $0 }) where !observation.allInstances.isEmpty {
            let buffer = try observation.generateScaledMaskForImage(forInstances: observation.allInstances, from: handler)
            answers.append(CIImage(cvPixelBuffer: buffer))
        }
        guard !answers.isEmpty else { throw TestSceneError("nobody in the photo") }
        // Mean of the answers in the red channel, written as grey.
        var sum = [Float](repeating: 0, count: width * height)
        for answer in answers {
            var plane = [Float](repeating: 0, count: width * height)
            context.render(answer.cropped(to: image.extent), toBitmap: &plane, rowBytes: width * 4, bounds: image.extent, format: .Rf, colorSpace: nil)
            for i in 0..<plane.count { sum[i] += plane[i] }
        }
        let bytes = sum.map { UInt8(max(0, min(255, ($0 / Float(answers.count) * 255).rounded()))) }
        return CIImage(bitmapData: Data(bytes), bytesPerRow: width, size: image.extent.size, format: .L8, colorSpace: nil)
    }

    static func centroid(_ alpha: CIImage) -> CGPoint {
        let extent = alpha.extent
        let width = Int(extent.width), height = Int(extent.height)
        var plane = [UInt8](repeating: 0, count: width * height)
        context.render(alpha, toBitmap: &plane, rowBytes: width, bounds: extent, format: .R8, colorSpace: nil)
        var sx = 0.0, sy = 0.0, total = 0.0
        for y in 0..<height { for x in 0..<width {
            let v = Double(plane[y * width + x]); sx += v * Double(x); sy += v * Double(y); total += v
        } }
        guard total > 0 else { return CGPoint(x: extent.midX, y: extent.midY) }
        // Bitmap rows run top down; Core Image's y runs up.
        return CGPoint(x: sx / total, y: Double(height) - sy / total)
    }

    /// The photo with the person (and a margin) filled in from the surroundings: pull down a pyramid of the
    /// premultiplied picture, push back up with source-over.
    static func filled(_ photo: CIImage, hole alpha: CIImage) -> CIImage {
        let extent = photo.extent
        let grown = alpha.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 60]).cropped(to: extent)
        let keep = grown.applyingFilter("CIColorInvert")
        let mask = keep.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 1, y: 0, z: 0, w: 0)])
        var levels = [photo.applyingFilter("CIBlendWithAlphaMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: mask]).cropped(to: extent)]
        while let last = levels.last, last.extent.width > 8 {
            levels.append(last.applyingFilter("CIBoxBlur", parameters: [kCIInputRadiusKey: 2]).cropped(to: last.extent)
                .transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5)))
        }
        var result = levels.last!.applyingFilter("CIUnpremultiply").settingAlphaOne(in: levels.last!.extent)
        for level in levels.dropLast().reversed() {
            let up = result.clampedToExtent().transformed(by: CGAffineTransform(scaleX: 2, y: 2))
                .applyingGaussianBlur(sigma: 2).cropped(to: level.extent)
            result = level.composited(over: up)
        }
        // The whole background a little out of focus, as behind a speaker, so the filled hole leaves no edge.
        result = result.settingAlphaOne(in: extent).clampedToExtent().applyingGaussianBlur(sigma: 10).cropped(to: extent)
        // Render once so later frames don't redo the pyramid.
        guard let cg = context.createCGImage(result, from: extent) else { return result }
        return CIImage(cgImage: cg)
    }

    /// The wider of the left and right edge strips that no person reaches (with a margin), tiled mirrored across.
    static func empty(_ photo: CIImage, alpha: CIImage) -> CIImage {
        let extent = photo.extent
        let width = Int(extent.width), height = Int(extent.height)
        var plane = [UInt8](repeating: 0, count: width * height)
        context.render(alpha, toBitmap: &plane, rowBytes: width, bounds: extent, format: .R8, colorSpace: nil)
        var columns = [Bool](repeating: false, count: width)
        for y in 0..<height { for x in 0..<width where plane[y * width + x] > 8 { columns[x] = true } }
        let left = max(8, (columns.firstIndex(of: true) ?? width) - 40)
        let right = max(8, width - (columns.lastIndex(of: true) ?? 0) - 40)
        let strip = left >= right
            ? photo.cropped(to: CGRect(x: 0, y: 0, width: left, height: height))
            : photo.cropped(to: CGRect(x: width - right, y: 0, width: right, height: height))
        let w = strip.extent.width
        var tiles = strip.transformed(by: CGAffineTransform(translationX: -strip.extent.minX, y: 0))
        var x = w, mirrored = true
        while x < extent.width {
            let piece = mirrored
                ? strip.transformed(by: CGAffineTransform(translationX: -strip.extent.minX, y: 0).concatenating(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: x + w, ty: 0)))
                : strip.transformed(by: CGAffineTransform(translationX: x - strip.extent.minX, y: 0))
            tiles = piece.composited(over: tiles)
            x += w; mirrored.toggle()
        }
        let result = tiles.cropped(to: extent).clampedToExtent().applyingGaussianBlur(sigma: 10).cropped(to: extent)
        guard let cg = context.createCGImage(result, from: extent) else { return result }
        return CIImage(cgImage: cg)
    }

    public static func writePNG(_ image: CIImage, to url: URL) throws {
        try context.writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    }
}

public struct TestSceneError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}
