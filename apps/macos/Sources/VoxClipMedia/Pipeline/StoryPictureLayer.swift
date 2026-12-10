@preconcurrency import AVFoundation
import CoreImage
import ImageIO
import VoxClipCore

struct StoryPictureLayer {
    struct Side {
        let trackID: CMPersistentTrackID
        let orientation: CGImagePropertyOrientation
        let reframe: ReframeSettings?
    }

    let output: CMTimeRange
    let kind: JoinTransition
    let outgoing: Side
    let incoming: Side

    static func insert(_ request: RenderRequest, spans: [CompositionVideoSpan], sources: [String: CompositionRecording],
                       primaryKey: String, into composition: AVMutableComposition) throws -> [Self] {
        let scale = Int32(request.plan.sampleRate)
        let timing = request.speedTiming
        return try request.storyPictureJoins.compactMap { join in
            guard join.halfLength > 0 else { return nil }
            let seam = CMTime(value: join.seam, timescale: scale)
            let half = CMTime(value: join.halfLength, timescale: scale)
            guard let before = spans.last(where: { $0.output.end == seam }), let after = spans.first(where: { $0.output.start == seam }),
                  let left = sources[before.recordingKey ?? primaryKey], let right = sources[after.recordingKey ?? primaryKey] else { return nil }
            let output = CMTimeRange(start: seam - half, duration: half + half)
            let outgoingRange = CMTimeRange(start: before.localSource.end - half, duration: output.duration)
            let incomingRange = CMTimeRange(start: after.localSource.start - half, duration: output.duration)
            guard left.videoRange.start <= outgoingRange.start, left.videoRange.end >= outgoingRange.end,
                  right.videoRange.start <= incomingRange.start, right.videoRange.end >= incomingRange.end else { return nil }
            let placement = CMTime(seconds: timing.rendered(output.start.seconds), preferredTimescale: scale)
            let end = CMTime(seconds: timing.rendered(output.end.seconds), preferredTimescale: scale)
            func add(_ source: CompositionRecording, _ range: CMTimeRange, _ reframe: ReframeSettings?) throws -> Side {
                guard let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    throw VoxClipError.exportFailed("Cannot add the story transition footage")
                }
                try track.insertTimeRange(range, of: source.video, at: placement)
                if end - placement != range.duration {
                    track.scaleTimeRange(CMTimeRange(start: placement, duration: range.duration), toDuration: end - placement)
                }
                return Side(trackID: track.trackID, orientation: source.orientation, reframe: reframe)
            }
            return try .init(output: output, kind: join.kind, outgoing: add(left, outgoingRange, before.partReframe),
                             incoming: add(right, incomingRange, after.partReframe))
        }
    }

    func picture(_ request: any CompositorFrame, at editedTime: Double, controls: ProjectClipControls?) -> CIImage? {
        guard let left = request.sourceFrame(byTrackID: outgoing.trackID), let right = request.sourceFrame(byTrackID: incoming.trackID) else { return nil }
        let size = request.renderSize
        func framed(_ buffer: CVPixelBuffer, side: Side) -> CIImage {
            let image = ClipPicture.orient(CIImage(cvPixelBuffer: buffer).oriented(side.orientation), controls: controls)
            let crop = FrameCompositor.aspectCrop(source: image.extent, output: size, controls: controls, part: side.reframe)
            return CompositionFrameGeometry.fill(image, crop: crop, output: size)
        }
        let first = framed(left, side: outgoing)
        let second = framed(right, side: incoming)
        let progress = min(1, max(0, (editedTime - output.start.seconds) / output.duration.seconds))
        return Self.composite(first, second, kind: kind, progress: progress)
    }

    static func composite(_ first: CIImage, _ second: CIImage, kind: JoinTransition, progress: Double) -> CIImage {
        switch kind {
        case .cut: return second
        case .dissolve: return FrameCompositor.dissolve(second, over: first, opacity: progress)
        case .dipBlack, .dipWhite:
            let color: CIColor = kind == .dipBlack ? .black : .white
            let solid = CIImage(color: color).cropped(to: first.extent)
            return progress < 0.5 ? FrameCompositor.dissolve(solid, over: first, opacity: 2 * progress) :
                FrameCompositor.dissolve(second, over: solid, opacity: 2 * progress - 1)
        case .push, .whip:
            let width = first.extent.width
            let shift = (width * Self.offset(kind, progress)).rounded()
            let movedOut = first.transformed(by: .init(translationX: -shift, y: 0))
            let movedIn = second.transformed(by: .init(translationX: width - shift, y: 0))
            return movedIn.composited(over: movedOut).cropped(to: first.extent)
        }
    }

    static func offset(_ kind: JoinTransition, _ progress: Double) -> Double {
        kind == .whip ? progress * progress * progress * (10 + progress * (-15 + progress * 6)) :
            progress * progress * (3 - 2 * progress)
    }
}
