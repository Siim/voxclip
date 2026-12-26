import AVFoundation
import CoreImage
import Foundation
import VideoToolbox

/// Writes a `TestScene` to a movie: constant or variable frame rate, H.264 or 10-bit HLG HEVC, upright or stored on
/// its side with a rotation in the track.
public enum TestVideo {
    public enum Timing: Sendable, Equatable {
        case constant(Int32)
        /// Durations cycle through 1/30, 1/24, 1/60, 1/30 and 1/15 s.
        case variable
        /// Pictures at these times, the last one shown until `end` (a screen recording holds a picture for seconds).
        case custom([CMTime], end: CMTime)
    }

    public struct Options: Sendable {
        public var duration: Double
        public var timing: Timing = .constant(30)
        public var hdr = false
        /// Stored as landscape pixels with a 90° turn in the track; the picture is still `scene.size` upright.
        public var rotated = false
        /// The turn's matrix scaled by this (a track matrix (0, 2, −2, 0) still means a right turn).
        public var turnScale: CGFloat = 1
        public var bitsPerSecond = 12_000_000
        /// ProRes 4444: keeps odd sizes, which H.264 and HEVC round down to even.
        public var proRes = false
        public init(duration: Double) { self.duration = duration }
    }

    /// The presentation times the movie will have.
    public static func times(_ options: Options) -> [CMTime] {
        switch options.timing {
        case .constant(let fps):
            let count = Int((options.duration * Double(fps)).rounded())
            return (0..<count).map { CMTime(value: CMTimeValue($0), timescale: fps) }
        case .variable:
            let steps: [CMTimeValue] = [20, 25, 10, 20, 40]
            var times: [CMTime] = [], value: CMTimeValue = 0, index = 0
            while Double(value) / 600 < options.duration {
                times.append(CMTime(value: value, timescale: 600)); value += steps[index % steps.count]; index += 1
            }
            return times
        case .custom(let times, _):
            return times
        }
    }

    /// Writes the movie; Core Image renders on the calling thread, the encoder in hardware.
    @discardableResult
    public static func write(_ scene: TestScene, options: Options, to url: URL) async throws -> [CMTime] {
        try? FileManager.default.removeItem(at: url)
        let width = Int(scene.size.width), height = Int(scene.size.height)
        let stored = options.rotated ? (height, width) : (width, height)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var settings: [String: Any] = [AVVideoWidthKey: stored.0, AVVideoHeightKey: stored.1]
        var compression: [String: Any] = [AVVideoAverageBitRateKey: options.bitsPerSecond, AVVideoExpectedSourceFrameRateKey: 30]
        if options.hdr {
            settings[AVVideoCodecKey] = AVVideoCodecType.hevc
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel
            settings[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
        } else if options.proRes {
            settings[AVVideoCodecKey] = AVVideoCodecType.proRes4444
            settings[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        } else {
            settings[AVVideoCodecKey] = AVVideoCodecType.h264
            settings[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        }
        if !options.proRes { settings[AVVideoCompressionPropertiesKey] = compression }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        if options.rotated {
            input.transform = CGAffineTransform(rotationAngle: .pi / 2).scaledBy(x: options.turnScale, y: options.turnScale)
        }
        let format = options.hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: format, kCVPixelBufferWidthKey as String: stored.0,
            kCVPixelBufferHeightKey as String: stored.1, kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()])
        writer.add(input)
        guard writer.startWriting() else { throw TestSceneError("writer: \(writer.error?.localizedDescription ?? "?")") }
        writer.startSession(atSourceTime: .zero)
        let context = CIContext()
        let output = options.hdr ? CGColorSpace(name: CGColorSpace.itur_2100_HLG)! : CGColorSpace(name: CGColorSpace.itur_709)!
        let times = Self.times(options)
        for time in times {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            guard let pool = adaptor.pixelBufferPool else { throw TestSceneError("writer: no pool (\(writer.error?.localizedDescription ?? "?"))") }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { throw TestSceneError("writer: no buffer") }
            var picture = scene.picture(at: time.seconds)
            // Stored on its side: turned so the track's 90° turn shows it upright.
            if options.rotated { picture = picture.oriented(.left); picture = picture.transformed(by: .init(translationX: -picture.extent.minX, y: -picture.extent.minY)) }
            context.render(picture, to: buffer, bounds: CGRect(x: 0, y: 0, width: stored.0, height: stored.1), colorSpace: output)
            if options.hdr {
                CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
                CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
                CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
            }
            guard adaptor.append(buffer, withPresentationTime: time) else {
                throw TestSceneError("writer: append failed (\(writer.error?.localizedDescription ?? "?"))")
            }
        }
        input.markAsFinished()
        if let last = times.last {
            let end: CMTime
            switch options.timing {
            case .constant(let fps): end = CMTimeAdd(last, CMTime(value: 1, timescale: fps))
            case .variable: end = CMTimeAdd(last, CMTime(value: 20, timescale: 600))
            case .custom(_, let last): end = last
            }
            writer.endSession(atSourceTime: end)
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw TestSceneError("writer: \(writer.error?.localizedDescription ?? "failed")") }
        return times
    }

    /// One entry of an edit list.
    public enum Edit: Sendable {
        /// This part of the source, next on the timeline.
        case part(CMTimeRange)
        /// Nothing shown for this long (an empty edit).
        case gap(CMTime)
        /// This part of the source, shown over another duration (slow motion, or one picture held).
        case scaled(CMTimeRange, CMTime)
    }

    /// Writes a movie whose video track is `edits` of `source`'s, as an edit list over copied samples (like a
    /// QuickTime trim, a slow-motion phone video or a movie with an empty stretch). Returns the edited duration.
    @discardableResult
    public static func edited(_ source: URL, _ edits: [Edit], to url: URL) async throws -> CMTime {
        try? FileManager.default.removeItem(at: url)
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw TestSceneError("no video in \(source.path)") }
        let movie = try AVMutableMovie(settingsFrom: nil, options: nil)
        movie.defaultMediaDataStorage = AVMediaDataStorage(url: url, options: nil)
        guard let out = movie.addMutableTrack(withMediaType: .video, copySettingsFrom: track, options: nil) else {
            throw TestSceneError("cannot add a track")
        }
        var at = CMTime.zero
        for edit in edits {
            switch edit {
            case .part(let range):
                try out.insertTimeRange(range, of: track, at: at, copySampleData: true)
                at = CMTimeAdd(at, range.duration)
            case .gap(let duration):
                out.insertEmptyTimeRange(CMTimeRange(start: at, duration: duration))
                at = CMTimeAdd(at, duration)
            case .scaled(let range, let duration):
                try out.insertTimeRange(range, of: track, at: at, copySampleData: true)
                out.scaleTimeRange(CMTimeRange(start: at, duration: range.duration), toDuration: duration)
                at = CMTimeAdd(at, duration)
            }
        }
        try movie.writeHeader(to: url, fileType: .mov, options: .addMovieHeaderToDestination)
        return at
    }
}
