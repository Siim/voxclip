import AVFoundation
import CoreImage
import Foundation
import ImageIO
import VoxClipCore

struct CompositionVideoSpan: Sendable {
    let source: CMTimeRange
    let output: CMTimeRange
    let zoom: Double
    let anchorX: Double
    let anchorY: Double
    var partReframe: ReframeSettings?
    var recordingKey: String?
    var recordingOffset: Int64 = 0

    var localSource: CMTimeRange {
        CMTimeRange(start: source.start - CMTime(value: recordingOffset, timescale: source.start.timescale), duration: source.duration)
    }

    static func build(_ request: RenderRequest) throws -> [CompositionVideoSpan] {
        let spans = try baseSpans(request)
        let routed = request.recordings.isEmpty ? [] : request.spanSources
        let legacy = if case .legacy = request.timeline { true } else { false }
        guard !legacy || request.recordings.isEmpty || routed.count == spans.count else {
            throw VoxClipError.exportFailed("Invalid recording span")
        }
        return try spans.enumerated().map { index, span in
            var result = span
            let source = span.source.start.seconds + span.source.duration.seconds / 2
            result.partReframe = request.partReframes.first { $0.source.start <= source && source < $0.source.end }?.reframe
            if !request.recordings.isEmpty {
                let rate = Int32(request.timeline.sampleRate)
                let start = CMTimeConvertScale(span.source.start, timescale: rate, method: .roundHalfAwayFromZero).value
                let end = CMTimeConvertScale(span.source.end, timescale: rate, method: .roundHalfAwayFromZero).value
                guard let recording = request.recordings.first(where: {
                    (!legacy || routed[index] == $0.key) && $0.region.offsetSamples <= start && end <= $0.region.endSample
                }) else {
                    throw VoxClipError.exportFailed("Invalid recording span")
                }
                result.recordingKey = recording.key
                result.recordingOffset = Int64(recording.region.offsetSamples)
            }
            return result
        }
    }

    private static func baseSpans(_ request: RenderRequest) throws -> [CompositionVideoSpan] {
        let timeline = request.timeline
        guard timeline.sampleRate.isFinite, timeline.sampleRate >= 1,
              timeline.sampleRate <= Double(Int32.max), timeline.sampleRate.rounded() == timeline.sampleRate,
              timeline.outputSamples > 0 else {
            throw VoxClipError.exportFailed("Invalid video sample grid")
        }
        let rate = Int32(timeline.sampleRate)
        func range(_ start: Int64, _ end: Int64) -> CMTimeRange {
            CMTimeRange(start: CMTime(value: start, timescale: rate), end: CMTime(value: end, timescale: rate))
        }
        switch timeline {
        case .legacy(let plan):
            var cursor: Int64 = 0
            return plan.kept.map { interval in
                defer { cursor += interval.count }
                return CompositionVideoSpan(source: range(interval.startSample, interval.endSample),
                    output: range(cursor, cursor + interval.count), zoom: 1, anchorX: 0.5, anchorY: 0.5)
            }
        case .voiceLab(let plan):
            var cursor: Int64 = 0
            return try plan.pieces.flatMap { piece -> [CompositionVideoSpan] in
                guard piece.sourceStartSample >= 0, piece.sourceEndSample > piece.sourceStartSample,
                      piece.sourceEndSample <= plan.totalSourceSamples, piece.outputStartSample == cursor,
                      piece.outputEndSample > cursor else {
                    throw VoxClipError.exportFailed("Invalid video output piece")
                }
                let sourceCount = piece.sourceEndSample - piece.sourceStartSample
                let outputCount = piece.outputEndSample - piece.outputStartSample
                var zoom = 1.0, anchorX = 0.5, anchorY = 0.5
                if piece.kind == .synth {
                    guard let selected = request.voiceLab?.prepared.selectedSegmentRecipes.first(where: {
                        $0.segmentId == piece.segmentId && $0.piece == piece
                    }) else { throw VoiceLabProjectError.staleRenderContract }
                    let recipe = selected.recipe.video.mode == .lipsync ? selected.recipe.video.lipsyncBase : selected.recipe.video
                    guard recipe.sourceStartSample == piece.sourceStartSample,
                          recipe.sourceEndSample == piece.sourceEndSample, recipe.outputSamples == outputCount else {
                        throw VoiceLabProjectError.staleRenderContract
                    }
                    switch recipe.mode {
                    case .cut:
                        guard VoiceLabNaturalPacing.validCuts(recipe, sampleRate: timeline.sampleRate), let cuts = recipe.cuts else {
                            throw VoiceLabProjectError.videoModeUnsupported
                        }
                        // A pause's jump cut punches in after its first span; the clip's own cuts under a whole-clip
                        // layout (zoom 1) don't, and a cut at either edge leaves no span there.
                        let punch = recipe.zoom ?? VoiceLabNaturalPacing.CUT_PUNCH_IN
                        // A whole clip's sped-up picture (ADR-R46) plays its kept source evenly faster: each span's output
                        // edge is its kept offset scaled by output ÷ kept, and the last ends on the piece's own end.
                        let scale = VoiceLabOutputPlan.cutScale(piece, cuts: cuts)
                        func shown(_ kept: Int64) -> Int64 {
                            guard scale.kept != scale.output else { return kept }
                            let scaled: Double = Double(kept) * Double(scale.output) / Double(scale.kept)
                            return Int64(scaled.rounded())
                        }
                        var spans: [CompositionVideoSpan] = []
                        var sourceStart = piece.sourceStartSample, kept: Int64 = 0
                        for cut in cuts {
                            let count = cut.startSample - sourceStart
                            if count > 0, shown(kept + count) > shown(kept) {
                                spans.append(CompositionVideoSpan(source: range(sourceStart, cut.startSample),
                                    output: range(piece.outputStartSample + shown(kept), piece.outputStartSample + shown(kept + count)),
                                    zoom: spans.isEmpty ? 1 : punch, anchorX: 0.5, anchorY: 0.5))
                            }
                            sourceStart = cut.endSample; kept += max(0, count)
                        }
                        if piece.sourceEndSample > sourceStart {
                            spans.append(CompositionVideoSpan(source: range(sourceStart, piece.sourceEndSample),
                                output: range(piece.outputStartSample + shown(kept), piece.outputEndSample), zoom: punch, anchorX: 0.5, anchorY: 0.5))
                        }
                        cursor = piece.outputEndSample
                        return spans
                    case .source:
                        guard sourceCount == outputCount else { throw VoiceLabProjectError.videoModeUnsupported }
                    case .zoomCover:
                        let factor = Double(sourceCount) / Double(outputCount)
                        guard (0.80...1.25).contains(factor), let declared = recipe.retimeFactor,
                              declared.isFinite, abs(factor - declared) <= 1e-6,
                              let crop = recipe.zoom, crop.isFinite, abs(crop - 1.12) <= 1e-9,
                              let faceX = recipe.faceX, faceX.isFinite, (0...1).contains(faceX),
                              let faceY = recipe.faceY, faceY.isFinite, (0...1).contains(faceY) else {
                            throw VoiceLabProjectError.videoModeUnsupported
                        }
                        zoom = crop; anchorX = faceX; anchorY = faceY
                    case .retimed, .lipsync:
                        throw VoiceLabProjectError.videoModeUnsupported
                    }
                } else if sourceCount != outputCount { throw VoiceLabProjectError.videoModeUnsupported }
                cursor = piece.outputEndSample
                return [CompositionVideoSpan(source: range(piece.sourceStartSample, piece.sourceEndSample),
                    output: range(piece.outputStartSample, piece.outputEndSample), zoom: zoom,
                    anchorX: anchorX, anchorY: anchorY)]
            }
        }
    }
}

struct CompositionDemoLayer: Sendable {
    let trackID: CMPersistentTrackID
    let output: CMTimeRange
    let orientation: CGImagePropertyOrientation
    /// The creator's own picture, shown whole instead of filling the frame (spec/context-demo.md, "Your own picture").
    var whole = false
}

enum ContextDemoCompositionRoute {
    static func validate(_ request: RenderRequest) throws {
        guard let input = request.contextDemo else { return }
        try input.verifyRenderedTimeline(request.timeline)
        if let voiceLab = request.voiceLab, voiceLab.project.id != input.projectId {
            throw ContextDemoCompositionError.invalidBinding
        }
        if !input.placements.isEmpty {
            guard let contentKey = request.sourceContentKey, contentKey == input.sourceContentKey,
                  request.sourceURL.isFileURL,
                  try JSONProjectStore.contentKey(for: request.sourceURL) == contentKey else {
                throw ContextDemoCompositionError.invalidBinding
            }
        }
        guard input.placements.isEmpty || request.contextDemoRoot?.isFileURL == true else {
            throw ContextDemoCompositionError.unsafePath
        }
    }

    static func insert(_ request: RenderRequest, into composition: AVMutableComposition,
                       scratchRoot: URL, isolation: isolated (any Actor)? = #isolation) async throws
        -> (layers: [CompositionDemoLayer], lease: ContextDemoCompositionLease?) {
        try validate(request)
        guard let input = request.contextDemo, !input.placements.isEmpty else { return ([], nil) }
        guard let root = request.contextDemoRoot else { throw ContextDemoCompositionError.unsafePath }
        let lease = try await ContextDemoCompositionAssets.prepare(input.assets, projectId: input.projectId,
            root: root, scratchRoot: scratchRoot)
        var layers: [CompositionDemoLayer] = []
        let rate = Int32(request.timeline.sampleRate)
        func time(_ seconds: Double) throws -> CMTime {
            let value = seconds * Double(rate)
            guard value.isFinite, value >= 0, value <= 9_007_199_254_740_991,
                  abs(value - EditingPrimitives.jsRound(value)) <= 0.000_001 else {
                throw ContextDemoCompositionError.invalidPlacement
            }
            return CMTime(value: Int64(EditingPrimitives.jsRound(value)), timescale: rate)
        }
        for placement in input.placements {
            try Task.checkCancellation()
            guard let record = input.assets.first(where: { $0.id == placement.assetId }),
                  let url = lease.urls[placement.assetId] else { throw ContextDemoCompositionError.missingAsset }
            let source = try CMTimeRange(start: time(placement.source.start), end: time(placement.source.end))
            let output = try CMTimeRange(start: time(placement.output.start), end: time(placement.output.end))
            guard source.duration > .zero, source.duration == output.duration,
                  output.end <= CMTime(value: request.timeline.outputSamples, timescale: rate),
                  layers.last.map({ $0.output.end <= output.start }) ?? true else {
                throw ContextDemoCompositionError.invalidPlacement
            }
            let captured = try await ContextDemoCompositionAssets.video(record, url: url)
            let (range, transform) = try await captured.track.load(.timeRange, .preferredTransform)
            guard source.start >= range.start, source.end <= range.end else {
                throw ContextDemoCompositionError.invalidPlacement
            }
            guard let track = composition.addMutableTrack(withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw VoxClipError.exportFailed("Cannot create context-demo video track")
            }
            // AVAssetTrack does not retain its source asset through insertion.
            try withExtendedLifetime(captured.asset) {
                try track.insertTimeRange(source, of: captured.track, at: output.start)
            }
            layers.append(CompositionDemoLayer(trackID: track.trackID, output: output,
                orientation: MediaSupport.orientation(transform), whole: ContextDemoOwnPicture.isPicture(record.target)))
        }
        try Task.checkCancellation()
        return (layers, lease)
    }
}

enum CompositionFrameGeometry {
    static func faceCrop(in source: CGRect, aspectCrop: CGRect, scale: Double, faceX: Double, faceY: Double) -> CGRect {
        let width = aspectCrop.width / scale, height = aspectCrop.height / scale
        let centerX = source.minX + source.width * faceX
        let centerY = source.maxY - source.height * faceY
        return CGRect(x: min(source.maxX - width, max(source.minX, centerX - width / 2)),
            y: min(source.maxY - height, max(source.minY, centerY - height / 2)), width: width, height: height)
    }

    /// `crop` moved so its centre sits at `x`, `y` of `source` (normalized, top-left origin), and kept inside it.
    static func centered(_ crop: CGRect, in source: CGRect, x: Double, y: Double) -> CGRect {
        let centerX = source.minX + source.width * x, centerY = source.maxY - source.height * y
        let originX = min(source.maxX - crop.width, max(source.minX, centerX - crop.width / 2))
        let originY = min(source.maxY - crop.height, max(source.minY, centerY - crop.height / 2))
        return CGRect(x: originX, y: originY, width: crop.width, height: crop.height)
    }

    static func crop(in frame: CGRect, scale: Double, anchorX: Double, anchorY: Double) -> CGRect {
        let width = frame.width / scale, height = frame.height / scale
        return CGRect(x: frame.minX + (frame.width - width) * anchorX,
            y: frame.minY + (frame.height - height) * (1 - anchorY), width: width, height: height)
    }

    /// The whole picture, as large as fits and centred on black (`ContextDemoOwnPicture.fit`): nothing of it is cropped.
    static func whole(_ image: CIImage, output: CGSize) -> CIImage {
        let source = image.extent
        let bounds = CGRect(origin: .zero, size: output)
        let frame = ContextDemoOwnPicture.fit(pictureWidth: source.width, pictureHeight: source.height,
                                              outputWidth: output.width, outputHeight: output.height)
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: bounds)
        guard frame.width > 0, frame.height > 0, source.width > 0, source.height > 0 else { return black }
        let placed = image
            .transformed(by: CGAffineTransform(translationX: -source.minX, y: -source.minY))
            .applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: frame.height / source.height,
                kCIInputAspectRatioKey: (frame.width / source.width) / (frame.height / source.height)])
            // Core Image's origin is bottom-left; the frame's is top-left.
            .transformed(by: CGAffineTransform(translationX: frame.x, y: output.height - frame.y - frame.height))
            .cropped(to: CGRect(x: frame.x, y: output.height - frame.y - frame.height, width: frame.width, height: frame.height))
        return placed.composited(over: black).cropped(to: bounds)
    }

    static func fill(_ image: CIImage, crop: CGRect, output: CGSize) -> CIImage {
        image.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: output.height / crop.height,
                kCIInputAspectRatioKey: (output.width / crop.width) / (output.height / crop.height)])
            .cropped(to: CGRect(origin: .zero, size: output))
    }
}
