import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore
@testable import VoxClipMedia

/// How the placer shapes a bed (doc/spec/music.md §9.4): cuts on whole bars or quiet spots, repeats before and after the
/// point, the dip and the lift, the level reference. Whole clips of `clipLength` seconds; every exact answer rendered.
@Suite(.serialized, .offlineFixtures) struct MusicPlacementPlanTests {
    let facts = MeasuredTracks.drop
    let render = MusicPlacementTests()

    func place(_ trackSeconds: Double, at clipSeconds: Double, length: Double, rules: MusicPlacementRules = MusicPlacementRules(),
               _ facts: MusicFacts? = nil, track: ProjectMusic? = nil, current: ProjectMusic? = nil) throws -> (MusicPlacement, MusicMomentRequest, Project) {
        let facts = facts ?? self.facts
        let project = try MusicMomentProject.with(current, in: try MusicMomentProject.make(seconds: length))
        let request = MusicMomentRequest(trackSeconds: trackSeconds, clipSeconds: clipSeconds, rules: rules)
        let placement = MusicPlacer.place(request, track: track ?? MusicMomentProject.track(facts), facts: facts, project: project,
                                          clipId: MusicMomentProject.clip)
        return (placement, request, project)
    }

    /// An exact answer is heard where asked; with `noSilence`, the renderer plays something on every bed frame.
    func checked(_ result: (MusicPlacement, MusicMomentRequest, Project), _ facts: MusicFacts? = nil) throws {
        let (placement, request, project) = result
        let facts = facts ?? self.facts
        #expect(placement.quality == .exact, "\(placement.reasons)")
        guard placement.quality == .exact, let entry = placement.entry else { return }
        try render.heard(placement, request, facts, project: project)
        if let segments = entry.segments { #expect(entry.startOffsetSeconds == segments[0].songFromSeconds, "M3: the level reference is the first piece") }
        if request.rules.noSilence {
            let clock = try MusicBedClock.of(project: project, clipId: MusicMomentProject.clip)
            #expect(try MusicMomentRender.silentFrames(entry, clock: clock, trackFrames: facts.frames) == 0)
        }
    }

    func isBar(_ seconds: Double, _ facts: MusicFacts) -> Bool {
        facts.beat.bars.contains { $0.whole && (abs($0.startSeconds - seconds) <= 0.001 || abs($0.startSeconds + $0.seconds - seconds) <= 0.001) }
    }

    @Test func oneBedWhenNothingNeedsCutting() throws {
        let result = try place(20, at: 12, length: 15, rules: MusicPlacementTests.quiet)
        try checked(result)
        #expect(result.0.entry?.startOffsetSeconds == 8 && result.0.entry?.segments == nil)
    }

    @Test func oneSegmentCarriesTheDipAndTheLevelReference() throws {
        let result = try place(20, at: 12, length: 15)
        try checked(result)
        let segments = try #require(result.0.entry?.segments)
        #expect(segments.count == 1 && segments[0].songFromSeconds == 8 && segments[0].anchorSeconds == 0)
        let clock = try MusicBedClock.of(project: result.2, clipId: MusicMomentProject.clip)
        let dip = try MusicMomentRender.heard(try #require(result.0.entry), clock: clock, track: MusicMomentRender.positionTrack(frames: facts.frames),
                                              trackFrame: Int(19.95 * 48_000), near: Int(11.95 * 48_000))
        #expect(dip.count == 1 && dip[0].gainDb < -9, "\(dip)")
    }

    @Test func longClipRepeatsBarsAfterThePoint() throws {
        let result = try place(10, at: 10, length: 40)
        try checked(result)
        let after = result.0.cuts.filter { $0.clipSeconds > 10 }
        #expect(!after.isEmpty)
        for cut in after {
            #expect(isBar(cut.fromTrackSeconds, facts) && isBar(cut.toTrackSeconds, facts))
            #expect(cut.toTrackSeconds > 10, "the drop is not heard twice")
        }
        #expect(result.0.entry?.segments?.allSatisfy { !$0.loop } == true)
    }

    @Test func veryLongClipIsExactOrSaysWhy() throws {
        let result = try place(10, at: 10, length: 120)
        if result.0.quality == .exact { try checked(result) } else {
            #expect(result.0.quality == .failed && result.0.entry == nil && !result.0.reasons.isEmpty)
        }
    }

    /// M4 and M6: no marks and not enough sound before or after the point: failed, with the gap, never a loop.
    @Test func noMarksMeansFailedWithTheGap() throws {
        let facts = MeasuredTracks.noBeat
        let early = try place(5, at: 12, length: 20, facts).0
        if facts.quietSpots.isEmpty {
            #expect(early.quality == .failed && early.entry == nil)
            #expect(early.reasons.contains { $0.contains("come before the point") })
        } else {
            #expect(early.cuts.allSatisfy { $0.on == .quietSpot })
        }
        #expect(early.text.contains("No beat") || early.quality == .failed)
    }

    /// M6: sound from 2 to 8 s of a 10 s track, point 4 on clip 2 of a 16 s clip: never a loop through the silence.
    @Test func neverLoopsThroughSilence() throws {
        let on = level(-20)
        let features = try runs([(2, 0, [0, 0, 0, 0, 0, 0]), (6, on.whole, on.bands), (2, 0, [0, 0, 0, 0, 0, 0])])
        let facts = try MusicFactsAnalyzer.analyze(features, sha256: laneDigest)
        let placement = try place(4, at: 2, length: 16, facts).0
        #expect(placement.quality == .failed)
        #expect(placement.reasons.contains { $0.contains("After the point the track has") })
    }

    /// M5: quiet spots only at 1 and 2 s; point 2.25 on clip 9.25 of 10 s needs seven repeats of [1, 2).
    @Test func allEightSegmentsMayBeUsed() throws {
        let on = level(-20)
        var facts = try MusicFactsAnalyzer.analyze(try runs([(12, on.whole, on.bands)]), sha256: laneDigest)
        facts.quietSpots = [QuietSpot(seconds: 1, levelDb: -40, depthDb: 20), QuietSpot(seconds: 2, levelDb: -40, depthDb: 20)]
        let result = try place(2.25, at: 9.25, length: 10, rules: MusicPlacementRules(cuts: .quietSpots), facts)
        try checked(result, facts)
        #expect(result.0.entry?.segments?.count == 8)
    }

    /// M2: 10 − 9.3 is 0.6999999999999993 in Double; the length is bounded after rounding, as the app checks it. An asset a
    /// little shorter than its facts: the shorter of the two is the track.
    @Test func boundaryLengthPassesTheAppsCheck() throws {
        let facts = try SyntheticTracks.noBeat(seconds: 10).facts()
        try checked(try place(9.5, at: 0.2, length: 0.7, facts), facts)
        var short = MusicMomentProject.track(facts)
        short.asset.durationSeconds = 9.999792
        let answer = try place(5, at: 5, length: 10, facts, track: short)
        if answer.0.quality == .exact { try checked(answer, facts) } else { #expect(!answer.0.reasons.isEmpty) }
    }

    /// M3: the renderer measures the bed's level from the entry's start offset, so it is the first piece's.
    @Test func levelReferenceIsWhereTheMusicStarts() throws {
        let quiet = level(-50), loud = level(-10)
        let facts = try MusicFactsAnalyzer.analyze(try runs([(10, quiet.whole, quiet.bands), (10, loud.whole, loud.bands)]), sha256: laneDigest)
        let placement = try place(15, at: 2, length: 5, facts).0
        #expect(placement.quality == .exact)
        #expect(placement.entry?.startOffsetSeconds == 13 && placement.entry?.segments?.first?.songFromSeconds == 13)
    }

    /// M7: values the app would refuse are refused; a point at the clip's start gets no dip and a valid lift.
    @Test func rulesOutsideTheirRangesAreRefused() throws {
        func rules(_ change: (inout MusicPlacementRules) -> Void) -> MusicPlacementRules { var value = MusicPlacementRules(); change(&value); return value }
        for bad in [rules { $0.liftDb = 13 }, rules { $0.liftDb = 1e30 }, rules { $0.dipDb = -61 }, rules { $0.dipDb = 0 },
                    rules { $0.crossfadeSeconds = -0.1 }, rules { $0.crossfadeSeconds = 3 }, rules { $0.liftSeconds = 0 },
                    rules { $0.dipSeconds = .nan }, rules { $0.fadeInSeconds = 11 }] {
            let placement = try place(10, at: 2, length: 10, rules: bad).0
            #expect(placement.quality == .failed && placement.entry == nil, "\(bad)")
        }
        let atStart = try place(12, at: 0, length: 10)
        try checked(atStart)
        #expect(atStart.0.envelope.first?.t == 0 && atStart.0.envelope.first?.db == 2)
        #expect(atStart.0.reasons.contains { $0.contains("No dip") })
    }

    /// M8: a clip of recording 60–65 s: the anchors are recording times inside its part, which the renderer keeps.
    @Test func anchorsStayInsideTheClipsParts() throws {
        let project = try MusicMomentProject.make(seconds: 100, parts: [120...129])
        let request = MusicMomentRequest(trackSeconds: 20, clipSeconds: 2)
        let placement = MusicPlacer.place(request, track: MusicMomentProject.track(facts), facts: facts, project: project, clipId: MusicMomentProject.clip)
        #expect(placement.quality == .exact)
        try render.heard(placement, request, facts, project: project)
        let segments = try #require(placement.entry?.segments)
        #expect(segments[0].anchorSeconds == 60)
        // Two parts with a seam at clip 2.5 s.
        let story = try MusicMomentProject.make(seconds: 100, parts: [120...124, 140...144])
        let seam = MusicMomentRequest(trackSeconds: 10, clipSeconds: 3)
        let answer = MusicPlacer.place(seam, track: MusicMomentProject.track(facts), facts: facts, project: story, clipId: MusicMomentProject.clip)
        #expect(answer.quality == .exact)
        try render.heard(answer, seam, facts, project: story)
        // A present bed anchored outside the clip's parts is dropped by the renderer, so it plays nothing there.
        var wrong = try #require(placement.entry)
        wrong.segments![0].anchorSeconds = 0
        let replaced = MusicPlacer.place(request, track: MusicMomentProject.track(facts), facts: facts,
                                         project: try MusicMomentProject.with(wrong, in: project), clipId: MusicMomentProject.clip)
        #expect(replaced.quality == .exact && replaced.reasons.contains { $0.contains("does not play that point there") })
    }

    @Test func quietSpotCutsWhenAskedFor() throws {
        let facts = MeasuredTracks.click120
        let result = try place(8.25, at: 14, length: 20, rules: MusicPlacementRules(cuts: .quietSpots), facts)
        try checked(result, facts)
        #expect(!result.0.cuts.isEmpty && result.0.cuts.allSatisfy { $0.on == .quietSpot })
    }

    @Test func silenceAllowedStartsTheMusicLate() throws {
        let facts = MeasuredTracks.noBeat
        let result = try place(5, at: 12, length: 20, rules: MusicPlacementRules(cuts: .quietSpots, noSilence: false), facts)
        try checked(result, facts)
    }

    @Test func speedMovesAnchorsNotTheMusic() throws {
        let project = try MusicMomentProject.make(seconds: 32.5, speed: 1.25)
        let clock = try MusicBedClock.of(project: project, clipId: MusicMomentProject.clip)
        #expect(abs(clock.seconds - 26) < 1e-9)
        let request = MusicMomentRequest(trackSeconds: 10.0, clipSeconds: 10.15)
        let placement = MusicPlacer.place(request, track: MusicMomentProject.track(facts), facts: facts, project: project, clipId: MusicMomentProject.clip)
        #expect(placement.quality == .exact)
        try render.heard(placement, request, facts, project: project)
    }

    /// The bed the clip has already plays the point there (the app's 1 s loop crossfade repeats the track): kept.
    @Test func thePresentBedCanAlreadyBeRight() throws {
        let facts = try SyntheticTracks.noBeat(seconds: 10).facts()
        var current = MusicMomentProject.track(facts)
        current.fadeInSeconds = 0.5; current.fadeOutSeconds = 1.5
        let kept = try place(2, at: 11, length: 15, facts, current: current)
        #expect(kept.0.quality == .alreadyThere, "\(kept.0.reasons)")
        #expect(kept.0.entry == current && kept.0.replaces.isEmpty)
        try render.heard(kept.0, kept.1, facts, project: kept.2)
        let elsewhere = try place(2, at: 12, length: 15, facts, current: current).0
        #expect(elsewhere.quality != .alreadyThere)
    }

    @Test func refusesWhatMakesNoSense() throws {
        for (track, clip) in [(40.0, 1.0), (5, 11), (5, 10), (.nan, 1)] {
            #expect(try place(track, at: clip, length: 10).0.quality == .failed, "\(track) at \(clip)")
        }
        // M4: a point in the track's leading silence.
        let on = level(-20)
        let late = try MusicFactsAnalyzer.analyze(try runs([(2, 0, [0, 0, 0, 0, 0, 0]), (10, on.whole, on.bands)]), sha256: laneDigest)
        let silent = try place(0, at: 3, length: 5, late).0
        #expect(silent.quality == .failed && silent.reasons.contains { $0.contains("outside the track's sound") })
        // Another file's facts.
        var other = MusicMomentProject.track(facts)
        other.asset.sha256 = laneDigest
        #expect(try place(10, at: 1, length: 10, track: other).0.quality == .failed)
        let quiet = MeasuredTracks.facts(SyntheticTracks.silence())
        let refused = try place(5, at: 1, length: 10, quiet).0
        #expect(refused.quality == .failed && refused.reasons == ["The track is silent."])
    }
}
