import CoreGraphics
import Foundation
import ImageIO
import Testing
import Vision
@testable import VoxClipCore
@testable import VoxClipMedia

/// The title-over-face limits on the approved example photos (fictional people, `shared/fixtures/clip-frames/faces/`):
/// a title the app's height that touches the chin or the hair is fine, one over the eyes or the mouth covers the face.
@Suite(.offlineFixtures) struct TextOverFaceVisionTests {
    static let photos = ["face-a.jpg", "face-b.jpg", "face-g.jpg"]

    static func photo(_ name: String) throws -> CGImage {
        let url = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/clip-frames/faces/\(name)")
        return try #require(CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
    }

    /// The largest face's box, from the same detector.
    static func faceBox(_ image: CGImage) throws -> ClipEffect.Rect? {
        VisionQueue.assertOnQueue()
        let request = AppleFrameVision.faceRequest()
        try VNImageRequestHandlerBox.perform(image, request)
        return request.results?.max { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }
            .map { AppleFrameVision.rect($0.boundingBox) }
    }

    /// A centred title box the height the app draws a one-line title in a 16:9 frame (7.5% of the short side, 1.81 lines).
    static func title(centredAt y: Double) -> ClipEffect.Rect {
        let height = 0.075 * 1.81
        return ClipEffect.Rect(x: 0.2, y: y - height / 2, width: 0.6, height: height)
    }

    /// Vision's `perform` waits inside on work that needs a free Swift concurrency thread, so called from a task it can hold
    /// the last free thread of the cooperative pool and stop the process (`VisionQueue`); every look here goes through
    /// `VisionQueue.run`, and `faceFeatures` asserts it is on that queue.
    @Test(arguments: photos)
    func aTitleAtTheChinOrInTheHairIsFineAndOneOverTheEyesOrMouthIsNot(_ name: String) async throws {
        let image = try Self.photo(name)
        let (features, box) = try await VisionQueue.run(image) { image in
            (try AppleFrameVision.faceFeatures(image), try Self.faceBox(image))
        }
        let eyesAndMouth = try #require(features, "no face in \(name)")
        let face = try #require(box)
        // Half over the chin (the face box's bottom edge) or the hairline (its top edge), and on the eyes or the mouth.
        let chin = TextOverFace.cover(Self.title(centredAt: face.y + face.height), face: eyesAndMouth)
        let hair = TextOverFace.cover(Self.title(centredAt: face.y), face: eyesAndMouth)
        let eyes = TextOverFace.cover(Self.title(centredAt: eyesAndMouth.y + eyesAndMouth.height * 0.12), face: eyesAndMouth)
        let mouth = TextOverFace.cover(Self.title(centredAt: eyesAndMouth.y + eyesAndMouth.height * 0.88), face: eyesAndMouth)
        // The fallback band for a face without landmarks is within 0.06 of where these landmarks put the eyes and mouth.
        let band = TextOverFace.features(inFace: face)
        for (fallback, measured) in zip([band.x, band.y, band.x + band.width, band.y + band.height],
                                        [eyesAndMouth.x, eyesAndMouth.y, eyesAndMouth.x + eyesAndMouth.width, eyesAndMouth.y + eyesAndMouth.height]) {
            #expect(abs(fallback - measured) <= 0.06 * max(face.width, face.height), "\(name): band \(band) vs \(eyesAndMouth)")
        }
        #expect(chin < TextOverFace.coverLimit, "\(name): chin covers \(chin)")
        #expect(hair < TextOverFace.coverLimit, "\(name): hair covers \(hair)")
        #expect(eyes >= TextOverFace.coverLimit, "\(name): eyes cover \(eyes)")
        #expect(mouth >= TextOverFace.coverLimit, "\(name): mouth covers \(mouth)")
    }
}

/// `VNImageRequestHandler` for one request, for the face box above.
private enum VNImageRequestHandlerBox {
    static func perform(_ image: CGImage, _ request: VNDetectFaceRectanglesRequest) throws {
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
    }
}
