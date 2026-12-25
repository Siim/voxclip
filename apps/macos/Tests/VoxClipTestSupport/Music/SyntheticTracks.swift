import CryptoKit
import Foundation
import VoxClipCore

/// Tracks made from closed-form events with a known answer. Rendered in any chunk (random access), so a 30-minute track
/// streams into the analysis without being held.
package struct SyntheticTrack: Sendable {
    package struct Known: Sendable {
        package var bpm: Double?
        package var beats: [Double] = []
        package var beatsPerBar: Int?
        package var downbeats: [Double] = []
        /// (start, bpm) of each tempo section.
        package var sections: [(Double, Double)] = []
        package var drops: [Double] = []
        package var breaks: [Double] = []
        package var stops: [Double] = []
        package var buildUpStart: Double?
        package var fadeStart: Double?
        package var hasBeat: Bool
    }

    enum Sound: Sendable {
        case click(frequency: Double, amplitude: Double)
        case kick(amplitude: Double)
        case snare(amplitude: Double)
        case hat(amplitude: Double)
        case crash(amplitude: Double)
        case blip(frequency: Double, amplitude: Double)
        case note(frequencies: [Double], amplitude: Double, length: Double)
        case riser(amplitude: Double, length: Double)

        var length: Double {
            switch self {
            case .click: 0.04
            case .kick: 0.35
            case .snare: 0.2
            case .hat: 0.06
            case .crash: 1.6
            case .blip: 0.35
            case .note(_, _, let length), .riser(_, let length): length
            }
        }
    }

    struct Event: Sendable {
        let start: Double
        let sound: Sound
    }

    package let name: String
    package let seconds: Double
    package let rate: Double
    package let channels: Int
    package let known: Known
    let events: [Event]
    /// Piecewise linear gain over time (seconds, gain); empty = 1.
    let gain: [(Double, Double)]
    /// Silence over these ranges (seconds).
    let mutes: [ClosedRange<Double>]
    private let maximumLength: Double

    init(name: String, seconds: Double, rate: Double, channels: Int, known: Known, events: [Event],
         gain: [(Double, Double)] = [], mutes: [ClosedRange<Double>] = []) {
        self.name = name; self.seconds = seconds; self.rate = rate; self.channels = channels; self.known = known
        self.events = events.sorted { $0.start < $1.start }; self.gain = gain; self.mutes = mutes
        maximumLength = events.map(\.sound.length).max() ?? 0
    }

    package var frameCount: Int { Int((seconds * rate).rounded()) }

    /// A stand-in for the file's SHA-256: the digest of the track's name and shape.
    package var digest: String {
        SHA256.hash(data: Data("\(name) \(seconds) \(rate) \(channels)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The facts of this track, as the reader would give them for a file of it.
    package func facts() throws -> MusicFacts { try MusicFactsAnalyzer.analyze(features(), sha256: digest) }

    package func with(rate: Double? = nil, channels: Int? = nil, name: String? = nil) -> SyntheticTrack {
        SyntheticTrack(name: name ?? self.name, seconds: seconds, rate: rate ?? self.rate, channels: channels ?? self.channels,
                       known: known, events: events, gain: gain, mutes: mutes)
    }

    /// The same music from `offset` seconds on: every event, gain point and mute moved earlier by `offset`, and the known
    /// times with them.
    package func starting(at offset: Double, name: String) -> SyntheticTrack {
        var known = self.known
        func move(_ times: [Double]) -> [Double] { times.map { $0 - offset }.filter { $0 >= 0 } }
        known.beats = move(known.beats); known.downbeats = move(known.downbeats); known.drops = move(known.drops)
        known.breaks = move(known.breaks); known.stops = move(known.stops)
        known.buildUpStart = known.buildUpStart.map { max(0, $0 - offset) }; known.fadeStart = known.fadeStart.map { $0 - offset }
        known.sections = known.sections.map { (max(0, $0.0 - offset), $0.1) }
        let moved = events.filter { $0.start + $0.sound.length > offset }.map { Event(start: $0.start - offset, sound: $0.sound) }
        return SyntheticTrack(name: name, seconds: seconds - offset, rate: rate, channels: channels, known: known, events: moved,
                              gain: gain.map { ($0.0 - offset, $0.1) }, mutes: mutes.map { ($0.lowerBound - offset)...($0.upperBound - offset) })
    }

    /// Interleaved samples for frames start..<start + count.
    package func render(from start: Int, count: Int) -> [Float] {
        let count = max(0, min(count, frameCount - start))
        var mono = [Double](repeating: 0, count: count)
        guard count > 0 else { return [] }
        let t0 = Double(start) / rate, t1 = Double(start + count) / rate
        // Events overlapping the chunk.
        var low = 0, high = events.count
        let earliest = t0 - maximumLength
        while low < high { let mid = (low + high) / 2; if events[mid].start < earliest { low = mid + 1 } else { high = mid } }
        var index = low
        while index < events.count && events[index].start < t1 {
            let event = events[index]
            let first = max(start, Int((event.start * rate).rounded(.up)))
            let last = min(start + count, Int(((event.start + event.sound.length) * rate).rounded(.down)))
            if first < last { add(event, frames: first..<last, into: &mono, offset: start) }
            index += 1
        }
        var output = [Float](repeating: 0, count: count * channels)
        for frame in 0..<count {
            let t = Double(start + frame) / rate
            var value = mono[frame] * gainAt(t)
            if mutes.contains(where: { $0.contains(t) }) { value = 0 }
            for channel in 0..<channels { output[frame * channels + channel] = Float(value) }
        }
        return output
    }

    package func allSamples() -> [Float] { render(from: 0, count: frameCount) }

    /// Streams the track into an accumulator in one-second chunks.
    package func features(chunkSeconds: Double = 1) throws -> MusicFeatures {
        var accumulator = try MusicFeatureAccumulator(sampleRate: rate, channels: channels, expectedSeconds: seconds)
        let chunk = Int(rate * chunkSeconds)
        var start = 0
        while start < frameCount {
            try accumulator.append(render(from: start, count: chunk))
            start += chunk
        }
        return accumulator.finish()
    }

    func gainAt(_ t: Double) -> Double {
        guard let first = gain.first else { return 1 }
        if t <= first.0 { return first.1 }
        for index in 1..<gain.count where gain[index].0 >= t {
            let (a, ga) = gain[index - 1], (b, gb) = gain[index]
            return ga + (gb - ga) * (t - a) / (b - a)
        }
        return gain.last!.1
    }

    func add(_ event: Event, frames: Range<Int>, into mono: inout [Double], offset: Int) {
        for frame in frames {
            let t = Double(frame) / rate - event.start
            let value: Double
            switch event.sound {
            case .click(let frequency, let amplitude):
                value = amplitude * sin(2 * .pi * frequency * t) * exp(-t / 0.008)
            case .kick(let amplitude):
                let phase = 2 * Double.pi * (50 * t + 70 * 0.03 * (1 - exp(-t / 0.03)))
                value = amplitude * sin(phase) * exp(-t / 0.12) * attack(t)
            case .snare(let amplitude):
                value = amplitude * (noise(frame, 11) * exp(-t / 0.05) + 0.3 * sin(2 * .pi * 190 * t) * exp(-t / 0.04)) * attack(t)
            case .hat(let amplitude):
                value = amplitude * (noise(frame, 23) - noise(frame - 1, 23)) * exp(-t / 0.015) * attack(t)
            case .crash(let amplitude):
                value = amplitude * (noise(frame, 37) - noise(frame - 1, 37)) * exp(-t / 0.5) * attack(t)
            case .blip(let frequency, let amplitude):
                value = amplitude * sin(2 * .pi * frequency * t) * exp(-t / 0.08) * min(1, t / 0.005)
            case .note(let frequencies, let amplitude, let length):
                var sum = 0.0
                for frequency in frequencies { sum += sin(2 * .pi * frequency * t) }
                value = amplitude * sum / Double(frequencies.count) * min(1, t / 0.03) * min(1, (length - t) / 0.03)
            case .riser(let amplitude, let length):
                let u = t / length
                value = amplitude * noise(frame, 51) * u * u
            }
            mono[frame - offset] += value
        }
    }

    func attack(_ t: Double) -> Double { min(1, t / 0.001) }

    /// Uniform noise in [−1, 1) by frame: one SplitMix64 step of the frame number and a salt.
    func noise(_ frame: Int, _ salt: UInt64) -> Double {
        var z = UInt64(bitPattern: Int64(frame)) &* 0x9E37_79B9_7F4A_7C15 &+ salt &* 0xD1B5_4A32_D192_ED03
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return Double(z >> 11) * 0x1.0p-53 * 2 - 1
    }
}

package enum SyntheticTracks {
    /// A metronome: every beat a 40 ms click, the first of each bar louder (0.5 against 0.25) and higher (1500 against
    /// 1000 Hz). Beats start at `offset`.
    package static func click(bpm: Double, beatsPerBar: Int = 4, seconds: Double = 30, offset: Double = 0.25,
                             rate: Double = 48_000, channels: Int = 2) -> SyntheticTrack {
        let beat = 60 / bpm
        var events: [SyntheticTrack.Event] = [], beats: [Double] = [], downbeats: [Double] = []
        var index = 0
        while offset + Double(index) * beat < seconds - 0.05 {
            let t = offset + Double(index) * beat
            let down = index % beatsPerBar == 0
            events.append(.init(start: t, sound: .click(frequency: down ? 1_500 : 1_000, amplitude: down ? 0.5 : 0.25)))
            beats.append(t)
            if down { downbeats.append(t) }
            index += 1
        }
        let known = SyntheticTrack.Known(bpm: bpm, beats: beats, beatsPerBar: beatsPerBar, downbeats: downbeats,
                                         sections: [(offset, bpm)], hasBeat: true)
        return SyntheticTrack(name: "click-\(Int(bpm))-\(beatsPerBar)", seconds: seconds, rate: rate, channels: channels,
                              known: known, events: events)
    }

    /// 100 beats a minute for `slowBeats` beats from 0.25 s, then 130 to the end; accents every 4 beats throughout.
    /// The default: 40 beats (0.25–24.25 s), then 130 to 48 s.
    package static func tempoChange(slowBeats: Int = 40, seconds: Double = 48, accentsAfterChange: Bool = true) -> SyntheticTrack {
        var events: [SyntheticTrack.Event] = [], beats: [Double] = [], downbeats: [Double] = []
        let change = 0.25 + 0.6 * Double(slowBeats)
        var t = 0.25, index = 0
        while t < seconds - 0.1 {
            let down = index % 4 == 0 && (accentsAfterChange || index < slowBeats)
            events.append(.init(start: t, sound: .click(frequency: down ? 1_500 : 1_000, amplitude: down ? 0.5 : 0.25)))
            beats.append(t)
            if down { downbeats.append(t) }
            t += index < slowBeats ? 0.6 : 60.0 / 130
            if index == slowBeats - 1 { t = change }
            index += 1
        }
        let known = SyntheticTrack.Known(bpm: 100, beats: beats, beatsPerBar: 4, downbeats: downbeats,
                                         sections: [(0.25, 100), (change, 130)], hasBeat: true)
        let name = (seconds == 48 ? "tempo-change" : "tempo-change-\(Int(seconds))") + (accentsAfterChange ? "" : "-plain")
        return SyntheticTrack(name: name, seconds: seconds, rate: 48_000,
                              channels: 2, known: known, events: events)
    }

    /// A chord swelling smoothly by 14 dB every 7.7 s, with soft notes at irregular times (0.35–2.75 s apart): no beat,
    /// and no drop (the swells are slow).
    package static func noBeat(seconds: Double = 40) -> SyntheticTrack {
        var events: [SyntheticTrack.Event] = []
        let chord = [220.0, 261.63, 329.63]
        events.append(.init(start: 0, sound: .note(frequencies: chord, amplitude: 0.08, length: seconds)))
        var swell: [(Double, Double)] = []
        var point = 0.0
        while point <= seconds + 0.25 { swell.append((point, 0.6 + 0.4 * sin(2 * .pi * point / 7.7))); point += 0.25 }
        var generator = SyntheticHash(seed: 99)
        var t = 0.4
        let scale = [440.0, 493.88, 587.33, 659.25, 783.99, 880]
        while t < seconds - 0.5 {
            let frequency = scale[Int(generator.unit() * Double(scale.count)) % scale.count]
            events.append(.init(start: t, sound: .blip(frequency: frequency, amplitude: 0.06 + 0.08 * generator.unit())))
            t += 0.35 + 2.4 * generator.unit()
        }
        return SyntheticTrack(name: "no-beat", seconds: seconds, rate: 48_000, channels: 2,
                              known: SyntheticTrack.Known(hasBeat: false), events: events, gain: swell)
    }

    /// 120 beats a minute in 4/4, bars every 2 s from 0. Quiet intro (pad with a chord change every bar, soft hats from 2 s),
    /// a noise riser 6–10 s, the drop at exactly 10.0 s (kick, snare, bass, louder pad, crash), a break 20–24 s (kick, snare
    /// and bass out), the second drop at 24.0 s, and a fade-out over the last 4 s (28–32 s). `stop` silences 9.6–10.0 s.
    package static func drop(stop: Bool = false, seconds: Double = 32, fadeSeconds: Double = 4, rate: Double = 48_000, channels: Int = 2) -> SyntheticTrack {
        var events: [SyntheticTrack.Event] = []
        let chords: [[Double]] = [[220, 261.63, 329.63], [174.61, 220, 261.63], [261.63, 329.63, 392], [196, 246.94, 293.66]]
        let bass = [55.0, 43.65, 65.41, 49.0]
        let beat = 0.5
        var beats: [Double] = [], downbeats: [Double] = []
        func full(_ t: Double) -> Bool { (t >= 10 && t < 20) || (t >= 24) }
        var bar = 0
        while Double(bar) * 2 < seconds {
            let t = Double(bar) * 2
            let chord = chords[bar % 4]
            events.append(.init(start: t, sound: .note(frequencies: chord, amplitude: full(t) ? 0.09 : (t >= 20 && t < 24 ? 0.07 : 0.045), length: 2.02)))
            if full(t) {
                events.append(.init(start: t, sound: .note(frequencies: [bass[bar % 4]], amplitude: 0.28, length: 2.0)))
            }
            if t == 10 || t == 24 { events.append(.init(start: t, sound: .crash(amplitude: 0.22))) }
            bar += 1
        }
        var index = 0
        while Double(index) * beat < seconds - 0.05 {
            let t = Double(index) * beat
            beats.append(t)
            if index % 4 == 0 { downbeats.append(t) }
            if full(t) {
                events.append(.init(start: t, sound: .kick(amplitude: index % 4 == 0 ? 0.6 : 0.5)))
                if index % 2 == 1 { events.append(.init(start: t, sound: .snare(amplitude: 0.22))) }
            }
            if t >= 2 {
                let level = full(t) ? 0.06 : 0.02
                events.append(.init(start: t, sound: .hat(amplitude: level)))
                events.append(.init(start: t + beat / 2, sound: .hat(amplitude: level * 0.7)))
            }
            index += 1
        }
        events.append(.init(start: 6, sound: .riser(amplitude: 0.1, length: 4)))
        let known = SyntheticTrack.Known(bpm: 120, beats: beats, beatsPerBar: 4, downbeats: downbeats, sections: [(0, 120)],
                                         drops: [10, 24].filter { $0 < seconds }, breaks: [20].filter { $0 < seconds }, stops: stop ? [9.6] : [],
                                         buildUpStart: 6, fadeStart: seconds - fadeSeconds, hasBeat: true)
        let name = (stop ? "drop-with-stop" : "drop") + (seconds == 32 ? "" : "-\(Int(seconds))")
        return SyntheticTrack(name: name, seconds: seconds, rate: rate, channels: channels, known: known,
                              events: events, gain: [(0, 1), (seconds - fadeSeconds, 1), (seconds, 0)], mutes: stop ? [9.6...9.9999] : [])
    }

    package static func silence(seconds: Double = 10) -> SyntheticTrack {
        SyntheticTrack(name: "silence", seconds: seconds, rate: 48_000, channels: 2, known: SyntheticTrack.Known(hasBeat: false), events: [])
    }
}

/// A small deterministic generator for test material.
package struct SyntheticHash {
    var state: UInt64
    package init(seed: UInt64) { state = seed }
    package mutating func unit() -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Double((z ^ (z >> 31)) >> 11) * 0x1.0p-53
    }
}
