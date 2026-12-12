import Foundation
import Testing
@testable import VoxClipCore

/// The timeline's graphics (issue #136, doc/design.md §5.2) from the shared vectors, which the C#
/// `TimelineGraphicsTests` read too: the default lanes, each join's stepped voice edge and ramps,
/// its join-row and spoken text, the closed cuts' seams, the hatch spans and the hit-target floor.
@Suite(.offlineFixtures) struct TimelineGraphicsTests {
    private struct Vectors: Decodable {
        struct Lanes: Decodable { let allTracks: Bool; let keep: [String]; let collapsed: [String] }
        struct Scale: Decodable { let origin: Double; let pointsPerSecond: Double }
        struct Join: Decodable {
            let position: Int, edit: Double
            let transition: JoinTransition?, transitionSeconds: Double?, audioOffsetSeconds: Double?
            let pictureX: Double, voiceX: Double, ramp: [Double]?, label: String, spoken: String
        }
        struct Seams: Decodable {
            struct Seam: Decodable { let time: Double; let removed: Double; let spoken: String }
            let sampleRate: Double, kept: [[Int64]], partSeams: [Int64], expected: [Seam]
        }
        struct Hatch: Decodable { let removed: [[Double]]; let width: Double; let expected: [[Double]] }
        let defaultLanes: [String]
        let minimumHitTarget: [String: Double]
        let lanes: [Lanes]
        let scale: Scale
        let joins: [Join]
        let seams: Seams
        let hatch: Hatch
    }

    private func vectors() throws -> Vectors {
        try FixtureLoader.decode(Vectors.self, at: "fixtures/timeline-graphics/timeline-graphics.json")
    }

    private func lanes(_ names: [String]) throws -> Set<TimelineItemLane> {
        Set(try names.map { try #require(TimelineItemLane(rawValue: $0)) })
    }

    @Test func defaultLanesAreWordsPartsAndVoiceUntilAllTracks() throws {
        let vectors = try vectors()
        #expect(TimelineGraphics.defaultLanes.map(\.rawValue) == vectors.defaultLanes)
        for item in vectors.lanes {
            let collapsed = TimelineGraphics.collapsedLanes(allTracks: item.allTracks, keep: try lanes(item.keep))
            #expect(collapsed == (try lanes(item.collapsed)), "all tracks \(item.allTracks), keep \(item.keep)")
        }
    }

    @Test func joinsStepTheVoiceByTheOffsetAndRampOverTheDuration() throws {
        let vectors = try vectors()
        for item in vectors.joins {
            let part = ClipPart(id: "p\(item.position)", startWordId: "a", endWordId: "b", transition: item.transition,
                                transitionSeconds: item.transitionSeconds, audioOffsetSeconds: item.audioOffsetSeconds)
            let join = TimelineJoinGraphic(part: part, position: item.position, at: item.edit)
            let x = join.xs(origin: vectors.scale.origin, pointsPerSecond: vectors.scale.pointsPerSecond)
            #expect(abs(x.picture - item.pictureX) < 1e-9, "\(item.label)")
            #expect(abs(x.voice - item.voiceX) < 1e-9, "\(item.label)")
            if let ramp = item.ramp {
                let drawn = try #require(x.ramp, "\(item.label)")
                #expect(abs(drawn.lowerBound - ramp[0]) < 1e-9 && abs(drawn.upperBound - ramp[1]) < 1e-9, "\(item.label)")
            } else {
                #expect(x.ramp == nil, "\(item.label)")
            }
            #expect(join.label == item.label)
            #expect(join.accessibilityLabel == item.spoken)
        }
    }

    @Test func closedCutsAreSeamsThatSayWhatTheyRemoved() throws {
        let seams = try vectors().seams
        let kept = seams.kept.map { MediaInterval(startSample: $0[0], endSample: $0[1]) }
        let plan = EditPlan(sampleRate: seams.sampleRate, totalSamples: 1_000, cuts: [], kept: kept, partSeams: seams.partSeams)
        let cuts = TimelineGraphics.closedCuts(TimelinePieces(.legacy(plan)))
        #expect(cuts.count == seams.expected.count)
        for (cut, expected) in zip(cuts, seams.expected) {
            #expect(abs(cut.time - expected.time) < 1e-9)
            #expect(abs(cut.removedSeconds - expected.removed) < 1e-9)
            #expect(cut.accessibilityLabel == expected.spoken)
        }
    }

    @Test func removedRangesHatchOnlyWhatTheLaneShows() throws {
        let vectors = try vectors()
        let removed = vectors.hatch.removed.map { $0[0]..<$0[1] }
        let spans = TimelineGraphics.hatchSpans(removed, origin: vectors.scale.origin,
                                                pointsPerSecond: vectors.scale.pointsPerSecond, width: vectors.hatch.width)
        #expect(spans.count == vectors.hatch.expected.count)
        for (span, expected) in zip(spans, vectors.hatch.expected) {
            #expect(abs(span.lowerBound - expected[0]) < 1e-9 && abs(span.upperBound - expected[1]) < 1e-9, "\(span)")
        }
    }

    @Test func hitTargetsNeverShrinkBelowTheFloor() throws {
        let floor = try #require(try vectors().minimumHitTarget["mac"])
        #expect(TimelineGraphics.minimumHitTarget == floor)
        let narrow = TimelineGraphics.hitSpan(centre: 100, extent: 6)
        #expect(narrow.upperBound - narrow.lowerBound == floor && (narrow.lowerBound + narrow.upperBound) / 2 == 100)
        let wide = TimelineGraphics.hitSpan(centre: 100, extent: 60)
        #expect(wide.upperBound - wide.lowerBound == 60)
    }
}
