import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore
@testable import VoxClipMedia

/// "Put track time T on clip time C" (doc/spec/music.md §9.4), on projects built by the app's own code, and every answer
/// that says the point plays there rendered through the renderer's own plan and mix (`MusicMomentRender`). The cases of
/// the second music review (planning/prototypes/music-facts-review-2/Cases.swift) are here by their names.
@Suite(.serialized, .offlineFixtures) struct MusicPlacementTests {
    static let digest = String(repeating: "a", count: 64)

    /// Facts of `lanes` 10 ms frames of one level (−40 dBFS), with digital silence over the frames in `silent`.
    static func constant(_ lanes: Int, silent: Range<Int> = 0..<0, frames: Int? = nil) throws -> MusicFacts {
        let values: [Float] = (0..<lanes).map { silent.contains($0) ? 0 : 0.01 }
        let features = try MusicFeatures(validating: 48_000, hopFrames: 480, sampleFrames: frames ?? lanes * 480, whole: values,
                                         bands: Array(repeating: values, count: 6), peak: 0.1)
        return try MusicFactsAnalyzer.analyze(features, sha256: digest)
    }

    static func segment(_ id: String, _ anchor: Double, _ length: Double, _ from: Double, _ gain: Double = 0, loop: Bool = false) -> MusicSegment {
        MusicSegment(id: id, anchorSeconds: anchor, lengthSeconds: length, songFromSeconds: from, loop: loop, gainDb: gain,
                     fadeInSeconds: 0, fadeOutSeconds: 0, gainPoints: nil)
    }

    static func bed(_ facts: MusicFacts, segments: [MusicSegment]? = nil, offset: Double = 0) -> ProjectMusic {
        var entry = MusicMomentProject.track(facts)
        entry.fadeInSeconds = 0; entry.fadeOutSeconds = 0; entry.startOffsetSeconds = offset
        entry.segments = segments
        return entry
    }

    static let quiet = MusicPlacementRules(fadeInSeconds: 0, fadeOutSeconds: 0, dipDb: nil, liftDb: nil)

    func place(_ request: MusicMomentRequest, _ facts: MusicFacts, project: Project, current: ProjectMusic? = nil) throws -> MusicPlacement {
        let project = try MusicMomentProject.with(current, in: project)
        return MusicPlacer.place(request, track: MusicMomentProject.track(facts), facts: facts, project: project, clipId: MusicMomentProject.clip)
    }

    /// An answer that says the point plays: the renderer plays the track frame within a frame of the clip frame, at the
    /// passage gain the answer claims, never under the floor.
    @discardableResult
    func heard(_ placement: MusicPlacement, _ request: MusicMomentRequest, _ facts: MusicFacts, project: Project) throws -> MusicMomentRender.Heard {
        let entry = try #require(placement.entry)
        let landing = try #require(placement.landing)
        let clock = try MusicBedClock.of(project: project, clipId: MusicMomentProject.clip)
        let trackFrame = Int((request.trackSeconds * 48_000).rounded()), outputFrame = Int((request.clipSeconds * 48_000).rounded())
        #expect(landing.trackFrame == trackFrame)
        // What the renderer gets: the clip's music as the app resolves it for a render.
        let applied = try MusicProject.setting(entry, clipId: MusicMomentProject.clip, in: project)
        let rendered = try #require(MusicRenderInput.resolve(project: applied, clipId: MusicMomentProject.clip,
                                                             dataRoot: FileManager.default.temporaryDirectory)).entry
        let heard = try MusicMomentRender.heard(rendered, clock: clock, track: MusicMomentRender.positionTrack(frames: facts.frames),
                                                trackFrame: trackFrame, near: outputFrame)
        let match = try #require(heard.first { $0.frame == landing.outputFrame }, "heard \(heard), claimed \(landing)")
        #expect(abs(match.frame - outputFrame) <= 1)
        #expect(abs(match.gainDb - landing.gainDb) < 0.01, "rendered \(match.gainDb) dB, claimed \(landing.gainDb) dB")
        #expect(match.gainDb >= MusicPlacer.audibleFloorDb - 0.01)
        return match
    }

    @Test func aWholeClipIsTheRenderedClip() throws {
        let project = try MusicMomentProject.make(seconds: 10)
        let clock = try MusicBedClock.of(project: project, clipId: MusicMomentProject.clip)
        #expect(clock.seconds == 10 && clock.outputFrames == 480_000)
    }

    @Test func dropLandsOnTheWordWithCutsOnBars() throws {
        let facts = MeasuredTracks.drop
        let project = try MusicMomentProject.make(seconds: 26)
        let request = MusicMomentRequest(trackSeconds: 10.0, clipSeconds: 10.15)
        let placement = try place(request, facts, project: project)
        #expect(placement.quality == .exact, "\(placement.reasons)")
        try heard(placement, request, facts, project: project)
        #expect(!placement.cuts.isEmpty && placement.cuts.allSatisfy { $0.on == .bar && $0.clipSeconds < 10.15 })
        #expect(placement.replaces.isEmpty)
    }

    /// Review 2 blocker 3 ("kept", "hop", "sound", "intersection", "clamp", "copy"): no outside number traps; every one is
    /// refused at the door, before a conversion, and a present bed with an extreme anchor is read without trapping.
    @Test func outsideNumbersAreRefusedBeforeAnyConversion() throws {
        let facts = try Self.constant(1_000)
        let project = try MusicMomentProject.make(seconds: 5)
        #expect(MusicFeatures.hop(rate: 1e30) == nil && MusicFeatures.hop(rate: .nan) == nil && MusicFeatures.hop(rate: 48_000) == 480)
        let extremes = [1e30, -1e30, .nan, .infinity, -.infinity, 1e300]
        for value in extremes {
            for request in [MusicMomentRequest(trackSeconds: value, clipSeconds: 1), MusicMomentRequest(trackSeconds: 1, clipSeconds: value)] {
                #expect(try place(request, facts, project: project).quality == .failed, "\(value)")
            }
            for rules in [MusicPlacementRules(fadeInSeconds: value), MusicPlacementRules(dipDb: value), MusicPlacementRules(liftSeconds: value),
                          MusicPlacementRules(quietCrossfadeSeconds: value)] {
                #expect(try place(MusicMomentRequest(trackSeconds: 1, clipSeconds: 1, rules: rules), facts, project: project).quality == .failed)
            }
        }
        // "intersection": an asset shorter than the sound the facts say, the point past it.
        var short = facts
        short.frames = 38_400
        short.durationSeconds = 0.8
        #expect(try place(MusicMomentRequest(trackSeconds: 0.91, clipSeconds: 0.1), short, project: project).quality == .failed)
        // "copy": a present bed anchored at 1e30 is valid for the project and plays nothing; reading it never traps.
        let far = Self.bed(facts, segments: [Self.segment("far", 1e30, 2, 0)])
        let answer = try place(MusicMomentRequest(trackSeconds: 1, clipSeconds: 1, rules: Self.quiet), facts, project: project, current: far)
        #expect(answer.quality == .exact && answer.replaces.contains(.ownCuts))
    }

    /// Review 2 blocker 4 ("end", "mismatch", "after"): the bed's last frame is the renderer's own, from the project's
    /// timeline, its rate and the clip's speed; there is no clip length from outside to disagree with it.
    @Test func theBedsLastFrameIsTheRenderersOwn() throws {
        let facts = try Self.constant(1_000)
        let project = try MusicMomentProject.make(seconds: 44_103.0 / 44_100, rate: 44_100, speed: 1.25)
        let clock = try MusicBedClock.of(project: project, clipId: MusicMomentProject.clip)
        #expect(clock.renderedSamples == 35_282 && clock.outputFrames == 38_402)
        let past = MusicMomentRequest(trackSeconds: 38_402.0 / 48_000, clipSeconds: 38_402.0 / 48_000, rules: Self.quiet)
        #expect(try place(past, facts, project: project).quality == .failed)
        let last = MusicMomentRequest(trackSeconds: 38_401.0 / 48_000, clipSeconds: 38_401.0 / 48_000, rules: Self.quiet)
        let placement = try place(last, facts, project: project)
        #expect(placement.quality == .exact, "\(placement.reasons)")
        try heard(placement, last, facts, project: project)
        // "after": the track's own end is excluded.
        let ten = try MusicMomentProject.make(seconds: 10)
        let end = MusicMomentRequest(trackSeconds: 10, clipSeconds: 9 + 47_999.0 / 48_000, rules: Self.quiet)
        #expect(try place(end, facts, project: ten, current: Self.bed(facts)).quality == .failed)
    }

    /// Review 2 blocker 5 ("blend", "weighted", "overall", "keep"): only the passage that plays the point counts, with its
    /// own weight, envelope and gain; another passage playing over it never lends its level.
    @Test func onlyThePassageThatPlaysThePointCounts() throws {
        var facts = try Self.constant(1_000)
        facts.quietSpots = [QuietSpot(seconds: 3.26, levelDb: -35, depthDb: 15), QuietSpot(seconds: 3.51, levelDb: -35, depthDb: 15)]
        let long = try MusicMomentProject.make(seconds: 10.2)
        let blend = MusicMomentRequest(trackSeconds: 3, clipSeconds: 3,
                                       rules: MusicPlacementRules(cuts: .quietSpots, liftDb: -4, quietCrossfadeSeconds: 1))
        let answer = try place(blend, facts, project: long)
        if answer.quality == .exact { try heard(answer, blend, facts, project: long) }
        let plain = try Self.constant(1_000)
        let five = try MusicMomentProject.make(seconds: 5)
        let current = Self.bed(plain, segments: [Self.segment("left", 0, 3, 0, -40), Self.segment("right", 2, 3, 5)])
        for rules in [Self.quiet, MusicPlacementRules(liftDb: -9), MusicPlacementRules()] {
            let request = MusicMomentRequest(trackSeconds: 2.4, clipSeconds: 2.4, rules: rules)
            let placement = try place(request, plain, project: five, current: current)
            #expect(placement.quality != .alreadyThere, "the −40 dB passage plays 2.4 s; the other passage's level does not count")
            if placement.quality == .exact { try heard(placement, request, plain, project: five) }
        }
    }

    /// Review 2 blocker 6 ("after", "assetstart", "negative", "early", "clamp"): an invalid point is refused before any
    /// fallback, and never as "already there".
    @Test func invalidPointsAreRefusedOnEveryPath() throws {
        let facts = try Self.constant(1_000)
        let five = try MusicMomentProject.make(seconds: 5)
        let open = MusicPlacementRules(noSilence: false)
        for request in [MusicMomentRequest(trackSeconds: -1e30, clipSeconds: 0, rules: open), MusicMomentRequest(trackSeconds: 1e30, clipSeconds: 1, rules: open),
                        MusicMomentRequest(trackSeconds: 10, clipSeconds: 1, rules: open), MusicMomentRequest(trackSeconds: 2, clipSeconds: 5, rules: open)] {
            let answer = try place(request, facts, project: five, current: Self.bed(facts))
            #expect(answer.quality == .failed, "\(request.trackSeconds) at \(request.clipSeconds): \(answer.quality)")
        }
        let one = try MusicMomentProject.make(seconds: 1)
        #expect(try place(MusicMomentRequest(trackSeconds: 2, clipSeconds: 2), facts, project: one, current: Self.bed(facts)).quality == .failed)
        // "assetstart": an asset of 479,990 frames; its end is not a point of it.
        let odd = try Self.constant(1_000, frames: 479_990)
        let whole = try MusicMomentProject.make(seconds: 479_990.0 / 48_000)
        let atEnd = MusicMomentRequest(trackSeconds: 479_990.0 / 48_000, clipSeconds: 479_989.0 / 48_000)
        #expect(try place(atEnd, odd, project: whole, current: Self.bed(odd)).quality == .failed)
    }

    /// Review 2 blocker 7 ("internal"): a point in digital silence measured in the track is refused, whatever the gain.
    @Test func aMeasuredSilenceIsNeverTheMoment() throws {
        let facts = try Self.constant(1_000, silent: 200..<400)
        #expect(facts.silences == [MusicSilence(startSeconds: 2, endSeconds: 4)])
        let five = try MusicMomentProject.make(seconds: 5)
        for rules in [MusicPlacementRules(), MusicPlacementRules(noSilence: false)] {
            let answer = try place(MusicMomentRequest(trackSeconds: 3, clipSeconds: 1, rules: rules), facts, project: five,
                                   current: Self.bed(facts, offset: 2))
            #expect(answer.quality == .failed && answer.text.contains("silence"), "\(answer.text)")
        }
        let after = MusicMomentRequest(trackSeconds: 4.5, clipSeconds: 1, rules: Self.quiet)
        let placement = try place(after, facts, project: five)
        #expect(placement.quality == .exact)
        try heard(placement, after, facts, project: five)
    }

    /// Review 2 blocker 8 ("wrongclock", "speed", "tempogrid"): the clock is the clip's own `ClipSpeedTiming`, so a timed
    /// speed the app drops (outside 0.5–2×) is dropped here too, and a valid one moves the anchor as the renderer does.
    @Test func speedsAreTheClipsOwn() throws {
        let facts = try Self.constant(1_000)
        let request = MusicMomentRequest(trackSeconds: 0.2, clipSeconds: 0.7, rules: MusicPlacementRules(noSilence: false, fadeInSeconds: 0, fadeOutSeconds: 0, dipDb: nil, liftDb: nil))
        let dropped = try MusicMomentProject.make(seconds: 4, timedSpeeds: [(0, 2, 4), (2, 3, 0.4)])
        let clock = try MusicBedClock.of(project: dropped, clipId: MusicMomentProject.clip)
        #expect(clock.timing.spans.isEmpty && clock.seconds == 4)
        let placement = try place(request, facts, project: dropped)
        #expect(placement.quality == .exact)
        #expect(try heard(placement, request, facts, project: dropped).frame == 33_600)
        let timed = try MusicMomentProject.make(seconds: 6, speed: 1.25, timedSpeeds: [(1, 2, 0.5), (3, 4, 2)])
        for clip in [0.7, 1.9, 3.1] {
            let ask = MusicMomentRequest(trackSeconds: 0.3, clipSeconds: clip, rules: request.rules)
            let answer = try place(ask, facts, project: timed)
            #expect(answer.quality == .exact, "\(answer.reasons)")
            try heard(answer, ask, facts, project: timed)
        }
    }

    /// Review 2 "seam": an anchor at a reordered seam plays where the renderer puts it.
    @Test func reorderedPartsKeepTheirSeams() throws {
        let facts = try Self.constant(1_000)
        let project = try MusicMomentProject.make(seconds: 10, parts: [14...17, 2...7])
        let clock = try MusicBedClock.of(project: project, clipId: MusicMomentProject.clip)
        #expect(clock.seconds == 5)
        let request = MusicMomentRequest(trackSeconds: 0.2, clipSeconds: 2.2, rules: MusicPlacementRules(noSilence: false))
        let placement = try place(request, facts, project: project)
        #expect(placement.quality == .exact)
        try heard(placement, request, facts, project: project)
    }

    /// Review 2 blocker 9 ("preserve"): the creator's music is asked first; what a new bed would replace is named.
    @Test func thePresentMusicIsKeptOrNamed() throws {
        let facts = try Self.constant(1_000)
        let five = try MusicMomentProject.make(seconds: 5)
        var current = Self.bed(facts, segments: [Self.segment("first", 0, 2.5, 0), Self.segment("second", 2.5, 2.5, 6, -3)])
        current.fadeInSeconds = 0.2
        let there = MusicMomentRequest(trackSeconds: 1, clipSeconds: 1, rules: Self.quiet)
        let kept = try place(there, facts, project: five, current: current)
        #expect(kept.quality == .alreadyThere && kept.entry == current && kept.replaces.isEmpty)
        try heard(kept, there, facts, project: try MusicMomentProject.with(current, in: five))
        let elsewhere = MusicMomentRequest(trackSeconds: 3, clipSeconds: 1, rules: Self.quiet)
        let replaced = try place(elsewhere, facts, project: five, current: current)
        #expect(replaced.quality == .exact)
        #expect(replaced.replaces == [.ownCuts, .ownLevels, .ownFades], "\(replaced.replaces)")
        #expect(replaced.text.contains("ask first"))
        var other = MusicMomentProject.track(facts, id: "music-other", name: "music-other")
        other.asset.sha256 = String(repeating: "b", count: 64)
        let changed = MusicPlacer.place(there, track: MusicMomentProject.track(facts), facts: facts,
                                        project: try MusicMomentProject.with(other, in: five), clipId: MusicMomentProject.clip)
        #expect(changed.quality == .exact && changed.replaces == [.otherTrack])
    }

    /// Review 2 "singles": near the start, every offset either plays the point or says why.
    @Test func nearTheStartEveryFrameIsHeardOrRefused() throws {
        let facts = try Self.constant(1_000)
        let five = try MusicMomentProject.make(seconds: 5)
        var exact = 0
        for frame in 0..<160 {
            let q = Double(frame) / 48_000 + 0.00001
            let request = MusicMomentRequest(trackSeconds: 1 + q, clipSeconds: q)
            let placement = try place(request, facts, project: five)
            if placement.quality == .exact { exact += 1; try heard(placement, request, facts, project: five) }
            else { #expect(!placement.reasons.isEmpty) }
        }
        #expect(exact == 160)
    }

    /// Review 2 "mark" and decision 7: cached facts whose section or bar numbers make no sense are measured again.
    @Test func oddCachedFactsAreMeasuredAgain() throws {
        for measured in [MeasuredTracks.drop, MeasuredTracks.click120, MeasuredTracks.tempoChange, MeasuredTracks.noBeat] {
            #expect(measured.problem == nil, "\(measured.problem ?? "")")
        }
        var facts = MeasuredTracks.click120
        try #require(!facts.beat.bars.isEmpty)
        let cached = try JSONDecoder().decode(MusicFacts.self, from: facts.json())
        #expect(cached.problem == nil)
        facts.beat.bars[0].section = Int.max
        #expect(facts.problem?.contains("Measure the track again") == true)
        facts = MeasuredTracks.click120
        facts.beat.bars[0].wholeDb = 1e308
        #expect(facts.problem != nil)
        facts = MeasuredTracks.click120
        facts.beat.sections[0].endSeconds = -1
        #expect(facts.problem != nil)
        facts = MeasuredTracks.click120
        facts.silences = [MusicSilence(startSeconds: 2, endSeconds: 1)]
        #expect(facts.problem != nil)
        let project = try MusicMomentProject.make(seconds: 12)
        facts.beat.bars[0].section = -1
        #expect(try place(MusicMomentRequest(trackSeconds: 0.25, clipSeconds: 0.25), facts, project: project).quality == .failed)
    }

    /// Review 3, finding 4: the app opens and times a project whose source says 2 × 10¹⁴ s at 1 Hz; its bed would be
    /// 9.6 × 10¹⁸ frames, more than an Int holds. The 30-minute limit is checked on the bed's seconds before they are
    /// counted in frames, so the answer is a sentence, never a trap.
    @Test func aHugeClipIsRefusedBeforeItsFramesAreCounted() throws {
        var input = try #require(JSONSerialization.jsonObject(with: FixtureLoader.data("fixtures/music/music-project.voxclip")) as? [String: Any])
        var media = try #require(input["media"] as? [String: Any]), source = try #require(media["source"] as? [String: Any])
        source["durationSeconds"] = 2.0e14
        source["audio"] = ["sampleRate": 1, "channels": 1]
        media["source"] = source
        input["media"] = media
        input.removeValue(forKey: "music")
        let project = try ProjectJSON.decode(JSONSerialization.data(withJSONObject: input))
        #expect(try MusicBedClock.of(project: project, clipId: nil).seconds > 1e14)
        let facts = try Self.constant(1_000)
        var track = MusicMomentProject.track(facts)
        track.clipId = nil
        let answer = MusicPlacer.place(MusicMomentRequest(trackSeconds: 2, clipSeconds: 2), track: track, facts: facts, project: project, clipId: nil)
        #expect(answer.quality == .failed)
        #expect(answer.reasons == ["The clip must be 0.2 s to 30 minutes long for music."])
        // The renderer's conversion says so too, instead of trapping, and the clock counts no frames.
        #expect(try MusicBedClock.of(project: project, clipId: nil).outputFrames == 0)
        for seconds in [2.0e14, .infinity, .nan, -1] { #expect(MusicBedLayout.outputFrames(seconds: seconds) == nil, "\(seconds)") }
        #expect(MusicBedLayout.outputFrames(seconds: 1_800) == 86_400_000 && MusicBedLayout.outputFrames(seconds: 0) == 0)
    }
}
