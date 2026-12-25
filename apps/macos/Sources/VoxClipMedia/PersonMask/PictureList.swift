import AVFoundation
import CryptoKit

/// Every picture of a recording's video track as it is shown, read from the track's sample table and edit list without
/// decoding: picture `n` is shown from `starts[n]` until `ends[n]` on the recording's timeline. This is the only source
/// of times; the mask files hold none. A gap (an empty edit) belongs to no picture. A held picture (a screen recording,
/// a slow-motion or scaled edit) has its real end, and so has the last one.
struct PictureList: Sendable {
    let starts: [CMTime]
    let ends: [CMTime]
    /// The edit each picture is shown in; a new edit is a cut.
    let edits: [Int32]

    var count: Int { starts.count }

    init(starts: [CMTime], ends: [CMTime], edits: [Int32]) {
        self.starts = starts; self.ends = ends; self.edits = edits
    }

    /// Reads the track's samples once in decode order (`AVSampleCursor`; stepping in presentation order was 13x slower
    /// on an hour at 60 fps), sorts them by presentation time, and walks each non-empty edit: a sample is shown until
    /// the next one in presentation order starts, clipped to its edit and mapped onto the track's timeline. The
    /// decoder delivers exactly these start times (measured on edit lists with gaps, an empty start, a part starting
    /// inside a picture, slow motion, a held picture, a part shown twice, and on reordered HEVC; package 3 report).
    static func read(_ track: AVAssetTrack) async throws -> PictureList {
        let (segments, canCursor) = try await track.load(.segments, .canProvideSampleCursors)
        guard canCursor else { throw PersonMaskError.cannotList("this kind of recording has no sample table to read") }
        guard let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { return PictureList(starts: [], ends: [], edits: []) }
        var samples: [(pts: CMTime, duration: CMTime)] = []
        repeat {
            let pts = cursor.presentationTimeStamp
            guard pts.isNumeric else { throw PersonMaskError.cannotList("a sample without a time") }
            samples.append((pts, cursor.currentSampleDuration))
        } while cursor.stepInDecodeOrder(byCount: 1) == 1
        // Without reordered pictures decode order is presentation order already.
        if !zip(samples, samples.dropFirst()).allSatisfy({ CMTimeCompare($0.pts, $1.pts) < 0 }) { samples.sort { CMTimeCompare($0.pts, $1.pts) < 0 } }
        for (a, b) in zip(samples, samples.dropFirst()) where CMTimeCompare(a.pts, b.pts) == 0 {
            throw PersonMaskError.cannotList("two samples at \(a.pts.seconds) s")
        }
        var starts: [CMTime] = [], ends: [CMTime] = [], edits: [Int32] = []
        for (index, segment) in segments.enumerated() where !segment.isEmpty {
            let source = segment.timeMapping.source, target = segment.timeMapping.target
            guard source.duration.seconds > 0, target.duration.seconds > 0 else { continue }
            // The last sample starting at or before the edit's start (or the first sample).
            var low = 0, high = samples.count
            while low < high {
                let mid = (low + high) / 2
                if CMTimeCompare(samples[mid].pts, source.start) <= 0 { low = mid + 1 } else { high = mid }
            }
            var i = max(0, low - 1)
            while i < samples.count, CMTimeCompare(samples[i].pts, source.end) < 0 {
                let pts = samples[i].pts, duration = samples[i].duration
                // The last sample of the media is shown until its edit ends.
                let end = i + 1 < samples.count ? samples[i + 1].pts
                    : CMTimeMaximum(duration.isNumeric ? CMTimeAdd(pts, duration) : source.end, source.end)
                let from = CMTimeMaximum(pts, source.start), to = CMTimeMinimum(end, source.end)
                if CMTimeCompare(from, to) < 0 {
                    let start = CMTimeMapTimeFromRangeToRange(from, fromRange: source, toRange: target)
                    let stop = CMTimeMapTimeFromRangeToRange(to, fromRange: source, toRange: target)
                    // Rounding in a scaled edit can leave a sliver of no length; it is never shown.
                    if CMTimeCompare(start, stop) < 0 {
                        if let last = ends.last, CMTimeCompare(start, last) < 0 {
                            throw PersonMaskError.cannotList("pictures overlap at \(start.seconds) s")
                        }
                        starts.append(start); ends.append(stop); edits.append(Int32(index))
                    }
                }
                i += 1
            }
        }
        return PictureList(starts: starts, ends: ends, edits: edits)
    }

    /// The picture shown at `time`, or nil in a gap, before the first picture or from the end of the last.
    func number(at time: CMTime) -> Int? {
        guard time.isNumeric else { return nil }
        // The last picture starting at or before `time`.
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if CMTimeCompare(starts[mid], time) <= 0 { low = mid + 1 } else { high = mid }
        }
        let n = low - 1
        return n >= 0 && CMTimeCompare(time, ends[n]) < 0 ? n : nil
    }

    /// The picture a decoded frame is: the one starting at its time (within a millisecond, for rounding), else nil
    /// (the decoder also hands out a picture at the start of an empty edit, which belongs to no picture).
    func number(startingAt time: CMTime) -> Int? {
        guard time.isNumeric else { return nil }
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if CMTimeCompare(starts[mid], time) < 0 { low = mid + 1 } else { high = mid }
        }
        // The nearer of the two around it: a picture can be shown for less than a millisecond before the next one.
        let near = [low - 1, low].filter { $0 >= 0 && $0 < count }.map { ($0, abs(CMTimeSubtract(starts[$0], time).seconds)) }
        guard let best = near.min(by: { $0.1 < $1.1 }), best.1 < 0.001 else { return nil }
        return best.0
    }

    /// The pictures shown at some moment of `range`.
    func numbers(overlapping range: CMTimeRange) -> Range<Int> {
        guard count > 0, range.isValid, range.duration.seconds > 0 else { return 0..<0 }
        // First picture ending after the range starts, first starting at or after it ends.
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if CMTimeCompare(ends[mid], range.start) <= 0 { low = mid + 1 } else { high = mid }
        }
        let first = low
        low = first; high = count
        while low < high {
            let mid = (low + high) / 2
            if CMTimeCompare(starts[mid], range.end) < 0 { low = mid + 1 } else { high = mid }
        }
        return first..<max(first, low)
    }

    /// Whether picture `n + 1` follows picture `n` directly: same edit, no gap between.
    func joined(_ n: Int) -> Bool {
        n >= 0 && n + 1 < count && edits[n] == edits[n + 1] && CMTimeCompare(ends[n], starts[n + 1]) == 0
    }

    /// The time of `numbers` in a fixed form for a file header: which pictures, shown when.
    func digest(_ numbers: Range<Int>) -> [UInt8] {
        var hash = SHA256()
        for n in numbers {
            for time in [starts[n], ends[n]] {
                withUnsafeBytes(of: time.value.littleEndian) { hash.update(bufferPointer: $0) }
                withUnsafeBytes(of: time.timescale.littleEndian) { hash.update(bufferPointer: $0) }
            }
        }
        return Array(hash.finalize())
    }
}
