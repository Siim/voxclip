import AVFoundation
import CoreImage
import ImageIO

/// The facts about a recording's video track that the masks depend on.
public struct RecordingFacts: Sendable, Equatable {
    /// The decoded raster's size, as stored (the camera picture the app's compositor gets).
    public let storedSize: CGSize
    /// How the stored pixels turn upright: the app's own `MediaSupport.orientation` of the track's preferred transform,
    /// so the mask turns exactly as the camera picture does.
    public let orientation: CGImagePropertyOrientation
    /// The picture as it is shown, before any crop, zoom or colour: what the masks cover.
    public let uprightSize: CGSize
    /// The stored mask's size: `uprightSize`, made smaller to the method's longer side.
    public let maskSize: CGSize
    /// The track's time range on the recording's timeline.
    public let timeRange: CMTimeRange
    /// How many pictures the track shows.
    public let pictures: Int
}

/// Opens a recording's first video track: its facts, its list of pictures, and decoding at the mask's size in
/// presentation order. Decoding runs only on a masking queue.
final class Recording: @unchecked Sendable {
    let asset: AVURLAsset
    let track: AVAssetTrack
    let facts: RecordingFacts
    let list: PictureList
    /// The size the decoder is asked for, in stored orientation: the mask's size turned back (or the stored size).
    let decodeSize: CGSize

    private init(asset: AVURLAsset, track: AVAssetTrack, facts: RecordingFacts, list: PictureList, decodeSize: CGSize) {
        self.asset = asset; self.track = track; self.facts = facts; self.list = list; self.decodeSize = decodeSize
    }

    static func open(_ url: URL, longSide: Int) async throws -> Recording {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw PersonMaskError.noVideo }
        let (transform, range, formats) = try await track.load(.preferredTransform, .timeRange, .formatDescriptions)
        // The decoded raster (not `naturalSize`, which can include a pixel aspect or a clean aperture): the camera
        // picture the compositor turns and crops is this raster.
        guard let format = formats.first else { throw PersonMaskError.noVideo }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        let stored = CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
        let orientation = MediaSupport.orientation(transform)
        let turned = [.left, .right, .leftMirrored, .rightMirrored].contains(orientation)
        let upright = turned ? CGSize(width: stored.height, height: stored.width) : stored
        guard upright.width >= 2, upright.height >= 2 else { throw PersonMaskError.noVideo }
        let scale = min(1, CGFloat(longSide) / max(upright.width, upright.height))
        let mask = CGSize(width: max(2, (upright.width * scale).rounded()), height: max(2, (upright.height * scale).rounded()))
        let decode = turned ? CGSize(width: mask.height, height: mask.width) : mask
        let list = try await PictureList.read(track)
        return Recording(asset: asset, track: track, facts: RecordingFacts(storedSize: stored, orientation: orientation,
            uprightSize: upright, maskSize: mask, timeRange: range, pictures: list.count), list: list, decodeSize: decode)
    }

    /// Decodes the pictures shown during `range`, in presentation order, at `decodeSize` (the decoder scales a big
    /// recording down itself, so a 4K picture is never held). `body` gets each decoded picture with its presentation
    /// time; returning false stops. `stop` is checked between pictures. It holds its thread: call it on a queue (the store's
    /// `decodeQueue`, `MediaReadQueue`), never on a task's own thread.
    func read(_ range: CMTimeRange, stop: StopFlag? = nil, body: (CVPixelBuffer, CMTime) throws -> Bool) throws {
        let reader = try AVAssetReader(asset: asset)
        var settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true]
        if decodeSize != facts.storedSize {
            settings[kCVPixelBufferWidthKey as String] = Int(decodeSize.width)
            settings[kCVPixelBufferHeightKey as String] = Int(decodeSize.height)
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw PersonMaskError.cannotDecode("reader output") }
        reader.add(output)
        reader.timeRange = range
        guard reader.startReading() else { throw PersonMaskError.cannotDecode(reader.error?.localizedDescription ?? "start") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        while true {
            if stop?.isSet == true { throw CancellationError() }
            let more: Bool = try autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else { return false }
                guard let buffer = CMSampleBufferGetImageBuffer(sample) else { return true }
                return try body(buffer, CMSampleBufferGetPresentationTimeStamp(sample))
            }
            if !more { break }
        }
        if reader.status == .failed { throw PersonMaskError.cannotDecode(reader.error?.localizedDescription ?? "read") }
    }
}

public enum PersonMaskError: Error, Equatable, Sendable {
    case noVideo
    /// The recording's pictures cannot be listed (no sample table, overlapping pictures).
    case cannotList(String)
    case cannotDecode(String)
    case vision(String)
    case storage(String)
}
