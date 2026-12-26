import AVFoundation
import Foundation
import PersonMaskTestSupport
import Testing
@testable import VoxClipMedia

/// Vision and real video: with the media tests that run one at a time.
extension HeavyMediaTests {
    /// The list of pictures, read from the sample table and edit list, against what the decoder hands out (no Vision).
    @Suite(.serialized) struct PersonMaskPictureListTests {
        let portrait = CGSize(width: 540, height: 960)

        /// The start of every picture the decoder hands out with an image, read off the test's own thread as the app does.
        func decodedStarts(_ recording: Recording) async throws -> [CMTime] {
            try await MediaReadQueue.run {
                var starts: [CMTime] = []
                try recording.read(recording.facts.timeRange) { _, time in starts.append(time); return true }
                return starts
            }
        }

        func check(_ name: String, _ edits: [TestVideo.Edit], pictures: Int, extraDecoded: Int = 0) async throws -> PictureList {
            let source = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
            let url = try await PersonMaskFixtures.shared.edited(name, from: source, edits)
            let recording = try await Recording.open(url, longSide: 1920)
            let list = recording.list
            #expect(list.count == pictures, "\(name): \(list.count) pictures")
            // Shown one after another, never overlapping, each for some time.
            for n in 0..<list.count {
                #expect(CMTimeCompare(list.starts[n], list.ends[n]) < 0)
                if n + 1 < list.count { #expect(CMTimeCompare(list.ends[n], list.starts[n + 1]) <= 0) }
            }
            let decoded = try await decodedStarts(recording)
            let listed = decoded.filter { list.number(startingAt: $0) != nil }
            #expect(decoded.count == list.count + extraDecoded, "\(name): decoded \(decoded.count)")
            #expect(listed.count == list.count && zip(listed, list.starts).allSatisfy { CMTimeCompare($0, $1) == 0 }, "\(name)")
            return list
        }

        @Test func aGapBelongsToNoPicture() async throws {
            let list = try await check("gap", [.part(range(0, 1)), .gap(seconds(1)), .part(range(1, 2))], pictures: 60, extraDecoded: 1)
            #expect(list.ends[29] == seconds(1) && list.starts[30] == seconds(2))
            #expect(list.number(at: seconds(1.5)) == nil && list.number(at: seconds(1.999)) == nil && list.number(at: seconds(2)) == 30)
            #expect(!list.joined(29) && list.joined(28))
        }

        @Test func anEmptyStartBelongsToNoPicture() async throws {
            let list = try await check("empty-start", [.gap(seconds(0.5)), .part(range(0, 1.5))], pictures: 45, extraDecoded: 1)
            #expect(list.starts[0] == seconds(0.5) && list.number(at: seconds(0.2)) == nil)
        }

        @Test func aPartStartingInsideAPicture() async throws {
            let list = try await check("half-picture", [.part(range(0.5 + 1.0 / 60, 1.5)), .part(range(0, 0.5))], pictures: 45)
            #expect(list.starts[0] == .zero && list.ends[0] == CMTime(value: 10, timescale: 600))
            // A cut between the two parts: no smoothing across it.
            let cut = try #require(list.starts.firstIndex { CMTimeCompare($0, CMTime(value: 590, timescale: 600)) == 0 })
            #expect(!list.joined(cut - 1))
        }

        @Test func slowMotionHoldsEachPictureLonger() async throws {
            let list = try await check("slow", [.part(range(0, 0.5)), .scaled(range(0.5, 1), seconds(2)), .part(range(1, 2))], pictures: 60)
            let n = try #require(list.number(at: seconds(1)))
            #expect(abs(CMTimeSubtract(list.ends[n], list.starts[n]).seconds - 4.0 / 30) < 1e-6)
        }

        @Test func oneHeldPictureKeepsItsEnd() async throws {
            let list = try await check("held-edit", [.part(range(0, 1)), .scaled(range(1, 1 + 1.0 / 30), seconds(3)),
                                                     .part(range(1 + 1.0 / 30, 2))], pictures: 60)
            let held = try #require(list.number(at: seconds(2.5)))
            #expect(list.starts[held] == seconds(1) && list.ends[held] == seconds(4))
        }

        @Test func aPartShownTwiceIsTwoRunsOfPictures() async throws {
            let list = try await check("twice", [.part(range(0, 1)), .part(range(0.5, 1)), .part(range(1, 2))], pictures: 75)
            #expect(list.number(at: seconds(1.25)) == 37 && list.edits[30] != list.edits[29])
        }

        /// The test movies themselves: constant, variable and held timing, and the last picture's real end.
        @Test func plainMoviesAreListedAsWritten() async throws {
            let vfr = try await PersonMaskFixtures.shared.video("vfr-2s", size: portrait, seconds: 2, timing: .variable)
            let recording = try await Recording.open(vfr.url, longSide: 1920)
            #expect(recording.list.starts == vfr.times)
            let decoded = try await decodedStarts(recording)
            #expect(decoded == vfr.times)
            let held = try await PersonMaskFixtures.shared.video("held-8s", size: portrait, seconds: 8,
                                                       timing: .custom([seconds(0), seconds(6), seconds(7)], end: seconds(8)))
            let list = try await Recording.open(held.url, longSide: 1920).list
            #expect(list.starts == [seconds(0), seconds(6), seconds(7)] && list.ends == [seconds(6), seconds(7), seconds(8)])
        }
    }
}
