import Foundation
import VoxClipCore

/// Facts of the synthetic tracks, measured once per test process.
package enum MeasuredTracks {
    package static let click87 = facts(SyntheticTracks.click(bpm: 87))
    package static let click120 = facts(SyntheticTracks.click(bpm: 120))
    package static let click174 = facts(SyntheticTracks.click(bpm: 174))
    package static let threeFour = facts(SyntheticTracks.click(bpm: 120, beatsPerBar: 3))
    package static let tempoChange = facts(SyntheticTracks.tempoChange())
    package static let noBeat = facts(SyntheticTracks.noBeat())
    package static let drop = facts(SyntheticTracks.drop())
    package static let dropWithStop = facts(SyntheticTracks.drop(stop: true))

    package static func facts(_ track: SyntheticTrack) -> MusicFacts { try! track.facts() }
}

/// A stand-in digest for hand-made lanes.
package let laneDigest = String(repeating: "ab", count: 32)

/// Features from constant runs of 10 ms frames at 48 kHz: (seconds, whole power, band powers) per run.
package func runs(_ parts: [(seconds: Double, whole: Float, bands: [Float])]) throws -> MusicFeatures {
    var whole: [Float] = [], bands: [[Float]] = Array(repeating: [], count: MusicBands.count)
    for part in parts {
        let count = Int((part.seconds * 100).rounded())
        whole += [Float](repeating: part.whole, count: count)
        for band in 0..<MusicBands.count { bands[band] += [Float](repeating: part.bands[band], count: count) }
    }
    return try MusicFeatures(validating: 48_000, hopFrames: 480, sampleFrames: whole.count * 480, whole: whole, bands: bands,
                             peak: Float(sqrt(Double(whole.max() ?? 0)) * 1.5))
}

/// One constant level, all of it in the 400–1000 Hz band, as a power.
package func level(_ db: Double) -> (whole: Float, bands: [Float]) {
    let power = Float(pow(10, db / 10))
    return (power, [0, 0, power, 0, 0, 0])
}

package func decode<T: Decodable>(_ type: T.Type, _ json: String) -> T { try! JSONDecoder().decode(type, from: Data(json.utf8)) }

/// A scratch folder of this test's own, removed at the end.
package final class Scratch {
    package let url: URL
    package init() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("music-facts-tests-" + UUID().uuidString, isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    package func file(_ name: String) -> URL { url.appendingPathComponent(name) }
    deinit { try? FileManager.default.removeItem(at: url) }
}

package func nearest(_ value: Double, in values: [Double]) -> Double? {
    values.min { abs($0 - value) < abs($1 - value) }
}

/// Every known time inside `range` has a measured one within `tolerance`; returns the share matched and the worst miss.
package func matched(_ known: [Double], _ measured: [Double], tolerance: Double, inside range: ClosedRange<Double>) -> (share: Double, worst: Double) {
    let inside = known.filter { range.contains($0) }
    guard !inside.isEmpty else { return (1, 0) }
    var hits = 0, worst = 0.0
    for time in inside {
        let miss = abs((nearest(time, in: measured) ?? .infinity) - time)
        if miss <= tolerance { hits += 1 }
        worst = max(worst, miss)
    }
    return (Double(hits) / Double(inside.count), worst)
}
