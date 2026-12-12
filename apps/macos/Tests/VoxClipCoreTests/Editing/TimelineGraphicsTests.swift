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
            let pictureX: Double, voiceX: Double, ramp: [Double]?, label: String, row: String, spoken: String
        }
        struct Seams: Decodable {
            struct Seam: Decodable { let time: Double; let removed: Double; let spoken: String }
            let sampleRate: Double, kept: [[Int64]], partSeams: [Int64], expected: [Seam]
        }
        struct Hatch: Decodable { let removed: [[Double]]; let width: Double; let expected: [[Double]] }
        struct StoryJoins: Decodable {
            struct Part: Decodable { let transition: JoinTransition?, transitionSeconds: Double?, audioOffsetSeconds: Double? }
            struct Case: Decodable { let name: String; let kept: [[Double]]; let joins: [[Double]] }
            let parts: [Part], cases: [Case]
        }
        struct DenseSeams: Decodable {
            struct Mark: Decodable { let time: Double, x: Double, removed: Double, hidden: Int, spoken: String }
            struct Hit: Decodable { let x: Double; let time: Double? }
            let sampleRate: Double, kept: [[Int64]], origin: Double, pointsPerSecond: Double, width: Double
            let expected: [Mark], reach: Double, hits: [Hit]
        }
        struct GuardGaps: Decodable { let removed: [[Double]]; let gaps: [[Double]]; let expected: [[Double]] }
        struct JoinRow: Decodable {
            struct Control: Decodable { let centre: Double, width: Double, short: Double }
            struct Slot: Decodable { let left: Double, width: Double, line: Int, short: Bool }
            let laneWidth: Double, controls: [Control], expected: [Slot]
        }
        struct CommaDecimal: Decodable {
            let seconds: [[Value]], spoken: String
            enum Value: Decodable {
                case number(Double), text(String)
                init(from decoder: Decoder) throws {
                    let container = try decoder.singleValueContainer()
                    if let number = try? container.decode(Double.self) { self = .number(number) } else { self = .text(try container.decode(String.self)) }
                }
            }
        }
        let defaultLanes: [String]
        let minimumHitTarget: [String: Double]
        let lanes: [Lanes]
        let scale: Scale
        let joins: [Join]
        let seams: Seams
        let hatch: Hatch
        let storyJoins: StoryJoins
        let denseSeams: DenseSeams
        let guardGaps: GuardGaps
        let joinRow: JoinRow
        let commaDecimal: CommaDecimal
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
            #expect(join.rowLabel == item.row)
            #expect(join.accessibilityLabel == item.spoken)
        }
    }

    /// G11: a fully removed part makes no join, first, middle or last; joins come only from adjacent kept parts.
    @Test func onlyAdjacentKeptPartsJoin() throws {
        let vectors = try vectors().storyJoins
        let parts = vectors.parts.enumerated().map { index, part in
            ClipPart(id: "p\(index)", startWordId: "a\(index)", endWordId: "b\(index)", transition: part.transition,
                     transitionSeconds: part.transitionSeconds, audioOffsetSeconds: part.audioOffsetSeconds)
        }
        for item in vectors.cases {
            let kept = item.kept.map { (position: Int($0[0]), time: $0[1]) }
            let joins = TimelineGraphics.joins(parts: parts, kept: kept)
            #expect(joins.map(\.position) == item.joins.map { Int($0[0]) }, "\(item.name)")
            #expect(joins.map(\.pictureTime) == item.joins.map { $0[1] }, "\(item.name)")
            for join in joins {
                #expect(join.audioOffset == (parts[join.position].audioOffsetSeconds ?? 0), "\(item.name)")
            }
        }
    }

    /// G18: one rule picks the seams a lane draws and a double-click restores: in view first, then 4 points apart.
    @Test func denseSeamsDrawAndRestoreOnlyTheCutTheyName() throws {
        let dense = try vectors().denseSeams
        let kept = dense.kept.map { MediaInterval(startSample: $0[0], endSample: $0[1]) }
        let plan = EditPlan(sampleRate: dense.sampleRate, totalSamples: 1_000, cuts: [], kept: kept, partSeams: [])
        let marks = TimelineGraphics.seamMarks(TimelinePieces(.legacy(plan)), origin: dense.origin,
                                               pointsPerSecond: dense.pointsPerSecond, width: dense.width)
        #expect(marks.count == dense.expected.count)
        for (mark, expected) in zip(marks, dense.expected) {
            #expect(abs(mark.cut.time - expected.time) < 1e-9 && abs(mark.x - expected.x) < 1e-9, "\(expected.time)")
            #expect(abs(mark.cut.removedSeconds - expected.removed) < 1e-9, "\(expected.time)")
            #expect(mark.hidden == expected.hidden, "\(expected.time)")
            #expect(mark.accessibilityLabel == expected.spoken)
        }
        for hit in dense.hits {
            let mark = TimelineGraphics.seamMark(near: hit.x, in: marks, reach: dense.reach)
            #expect(mark.map { abs($0.cut.time - (hit.time ?? -1)) < 1e-9 } ?? (hit.time == nil), "x \(hit.x)")
        }
    }

    /// G12: a gap between recordings holds no take, so no removed range covers it.
    @Test func guardGapsAreNeverRemovedTake() throws {
        let vectors = try vectors().guardGaps
        let removed = TimelineGraphics.removed(vectors.removed.map { $0[0]..<$0[1] }, excluding: vectors.gaps.map { $0[0]..<$0[1] })
        #expect(removed == vectors.expected.map { $0[0]..<$0[1] })
    }

    /// G3 and G9: join controls never overlap; a crowded one takes its short text or the next line.
    @Test func joinControlsTakeTheFirstLineTheyClear() throws {
        let row = try vectors().joinRow
        let slots = TimelineGraphics.joinRow(row.controls.map { .init(centre: $0.centre, width: $0.width, short: $0.short) }, laneWidth: row.laneWidth)
        #expect(slots == row.expected.map { .init(left: $0.left, width: $0.width, line: $0.line, short: $0.short) })
        for (index, slot) in slots.enumerated() {
            for other in slots[..<index] where other.line == slot.line {
                #expect(other.left + other.width + TimelineGraphics.joinGap <= slot.left || slot.left + slot.width <= other.left)
            }
            #expect(slot.left >= 0 && slot.left + slot.width <= row.laneWidth && slot.width >= TimelineGraphics.minimumHitTarget)
        }
    }

    /// G10: whole templates, so a translation can reorder a sentence, and seconds in the user's locale.
    @Test func speechFollowsTheLocaleAndItsTemplates() throws {
        let comma = try vectors().commaDecimal
        let estonian = Locale(identifier: "et_EE")
        for pair in comma.seconds {
            guard case .number(let value) = pair[0], case .text(let text) = pair[1] else { Issue.record("bad vector"); continue }
            #expect(TimelineGraphics.seconds(value, locale: estonian) == text)
        }
        let join = TimelineJoinGraphic(part: ClipPart(id: "p1", startWordId: "a", endWordId: "b", audioOffsetSeconds: -0.4), position: 1, at: 6)
        let speech = TimelineSpeech(templates: TimelineSpeech.englishTemplates, seconds: { TimelineGraphics.seconds($0, locale: estonian) })
        #expect(join.accessibilityLabel(speech) == comma.spoken)
        var templates = TimelineSpeech.englishTemplates
        templates[.spokenJ] = "Part {part}: J {offset}"
        #expect(join.accessibilityLabel(TimelineSpeech(templates: templates, seconds: speech.seconds)) == "Part 2: J 0,4 s")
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
