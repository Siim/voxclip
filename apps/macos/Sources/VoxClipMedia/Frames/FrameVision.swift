import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Vision
import VoxClipCore

/// Looks at one decoded frame. The seam between the analyzer and Apple Vision, so tests count and stub it.
public protocol FrameObserving: Sendable {
    func observe(_ image: CGImage, time: Double) throws -> FrameObservation
}

/// Apple Vision, on device (ADR-R48): the largest face's rect, capture quality, eye aspect ratios and head angles; text
/// boxes from the fast recognizer (positions only: the strings are dropped here); and rectangles, which with dense text
/// make a screen.
///
/// Faces come from `VNDetectFaceRectanglesRequest` revision 3, which reports continuous yaw, pitch and roll. Its largest
/// face is handed to the landmarks and capture-quality requests (`inputFaceObservations`), so all three describe the
/// same face box. Landmarks run alone use an internal revision-2 detector instead ("creating VNFaceBBoxAligner from
/// VNFaceDetectorRevision2"), whose yaw is 0 or ±π/4 and whose pitch is nil (ADR-R48, 2026-11-08).
public struct AppleFrameVision: FrameObserving {
    public init() {}

    /// Synchronous Vision: `FrameAnalyzer.look` runs it on `VisionQueue`.
    public func observe(_ image: CGImage, time: Double) throws -> FrameObservation {
        VisionQueue.assertOnQueue()
        let faces = Self.faceRequest()
        let text = VNRecognizeTextRequest()
        text.recognitionLevel = .fast
        text.usesLanguageCorrection = false
        let rectangles = VNDetectRectanglesRequest()
        rectangles.maximumObservations = 6
        rectangles.minimumAspectRatio = 0.3
        rectangles.maximumAspectRatio = 1
        rectangles.minimumSize = 0.1
        rectangles.minimumConfidence = 0.6
        rectangles.quadratureTolerance = 25
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([faces, text, rectangles])
        let found = faces.results ?? []
        let largest = found.max { area($0.boundingBox) < area($1.boundingBox) }
        let size = CGSize(width: image.width, height: image.height)
        var face: FrameFace?
        if let largest {
            let landmarks = VNDetectFaceLandmarksRequest()
            landmarks.inputFaceObservations = [largest]
            let capture = VNDetectFaceCaptureQualityRequest()
            capture.inputFaceObservations = [largest]
            try handler.perform([landmarks, capture])
            let regions = landmarks.results?.first?.landmarks
            let quality = (capture.results?.first?.faceCaptureQuality).map(Double.init)
            face = FrameFace(rect: Self.rect(largest.boundingBox), captureQuality: quality,
                             leftEyeAspect: Self.eyeAspect(regions?.leftEye, size: size),
                             rightEyeAspect: Self.eyeAspect(regions?.rightEye, size: size),
                             yaw: largest.yaw?.doubleValue, pitch: largest.pitch?.doubleValue)
        }
        // Only where text is: the recognised strings never leave this function.
        let texts = (text.results ?? []).map { Self.rect($0.boundingBox) }
        let boxes = (rectangles.results ?? []).map { Self.rect($0.boundingBox) }
        return FrameObservation(time: time, faceCount: found.count, face: face, textRects: texts,
                                screens: FrameScreens.detect(rectangles: boxes, texts: texts))
    }

    /// The eyes and the mouth of the largest face in `image` (picture space, top-left origin): the box around Vision's eye
    /// and outer-lip landmarks, from the same revision-3 detector and landmarks request `observe` uses; without those
    /// landmarks, the part of the face box `TextOverFace.featureBand` names. Nil without a face. Runs on `VisionQueue`.
    public static func faceFeatures(_ image: CGImage) throws -> ClipEffect.Rect? { try faceAndFeatures(image)?.features }

    /// The largest face's box and its eyes-and-mouth box, normalized from the top left (scene plan package 5, step 4: the
    /// forehead lies between them).
    static func faceAndFeatures(_ image: CGImage) throws -> (face: ClipEffect.Rect, features: ClipEffect.Rect)? {
        VisionQueue.assertOnQueue()
        let faces = faceRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([faces])
        guard let largest = (faces.results ?? []).max(by: { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }) else {
            return nil
        }
        let landmarks = VNDetectFaceLandmarksRequest()
        landmarks.inputFaceObservations = [largest]
        try handler.perform([landmarks])
        let size = CGSize(width: image.width, height: image.height)
        let regions = landmarks.results?.first?.landmarks
        let points = [regions?.leftEye, regions?.rightEye, regions?.outerLips].compactMap { $0 }
            .flatMap { $0.pointsInImage(imageSize: size) }
        let face = rect(largest.boundingBox)
        guard regions?.leftEye != nil || regions?.rightEye != nil, regions?.outerLips != nil, !points.isEmpty else {
            return (face, TextOverFace.features(inFace: face))
        }
        let xs = points.map(\.x), ys = points.map(\.y)
        // Vision's image points have their origin at the bottom left.
        return (face, ClipEffect.Rect(x: Double(xs.min()! / size.width), y: Double(1 - ys.max()! / size.height),
                                      width: Double((xs.max()! - xs.min()!) / size.width), height: Double((ys.max()! - ys.min()!) / size.height)).clamped)
    }

    /// The person in `image` as a picture of the same size, white where the person is (scene plan package 5, step 4: a clip
    /// without graphics has no drawn mask yet). Vision's accurate person segmentation, the method the person masks use.
    static func personMask(_ image: CGImage) throws -> CGImage? {
        VisionQueue.assertOnQueue()
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        guard let buffer = request.results?.first?.pixelBuffer else { return nil }
        let mask = CIImage(cvPixelBuffer: buffer)
        let scaled = mask.transformed(by: CGAffineTransform(scaleX: CGFloat(image.width) / mask.extent.width, y: CGFloat(image.height) / mask.extent.height))
        return ClipStillFrame.context.createCGImage(scaled, from: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }

    /// The face detector, pinned to revision 3: continuous yaw, pitch and roll.
    static func faceRequest() -> VNDetectFaceRectanglesRequest {
        let request = VNDetectFaceRectanglesRequest()
        request.revision = VNDetectFaceRectanglesRequestRevision3
        return request
    }

    /// Vision's bottom-left normalized box as a picture-space rect.
    static func rect(_ box: CGRect) -> ClipEffect.Rect {
        ClipEffect.Rect(x: Double(box.minX), y: Double(1 - box.maxY), width: Double(box.width), height: Double(box.height)).clamped
    }

    static func eyeAspect(_ region: VNFaceLandmarkRegion2D?, size: CGSize) -> Double? {
        guard let region, region.pointCount >= 3 else { return nil }
        let points = region.pointsInImage(imageSize: size).map { (x: Double($0.x), y: Double($0.y)) }
        return EyeAspect.ratio(points)
    }

    private func area(_ box: CGRect) -> CGFloat { box.width * box.height }
}
