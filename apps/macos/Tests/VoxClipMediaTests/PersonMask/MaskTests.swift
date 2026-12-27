import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import PersonMaskTestSupport
import Testing
@testable import VoxClipMedia

/// Vision and real video: with the media tests that run one at a time.
extension HeavyMediaTests {
    /// Everything that decodes a video and runs Vision, one test at a time (the Mac is shared).
    @Suite(.serialized) struct PersonMaskTests {
        let portrait = CGSize(width: 540, height: 960)

        func open(_ video: PersonMaskFixtures.Video, key: String = "recording-1", folder: URL? = nil, lanes: Int = 2,
                  shared: Bool = true) async throws -> PersonMasks {
            try await open(video.url, key: key, folder: folder, lanes: lanes, shared: shared)
        }

        func open(_ url: URL, key: String = "recording-1", folder: URL? = nil, lanes: Int = 2, shared: Bool = true) async throws -> PersonMasks {
            let own = if let folder { folder } else { try await PersonMaskFixtures.shared.maskFolder() }
            return try await PersonMasks.open(recording: url, contentKey: key, folder: own, visionLanes: lanes, shared: shared)
        }

        /// Mean distance in pixels between the mask's edge and the known answer's, at the mask's size.
        func contour(_ frame: PersonMaskFrame, _ video: PersonMaskFixtures.Video, facts: RecordingFacts) -> Double? {
            let width = Int(facts.maskSize.width), height = Int(facts.maskSize.height)
            let scale = facts.maskSize.width / facts.uprightSize.width
            let truth = Plane(video.scene.truth(at: frame.frameTime.start.seconds).transformed(by: CGAffineTransform(scaleX: scale, y: scale)),
                              width: width, height: height)
            return MaskScore.edge(mask: Plane(frame.buffer), truth: truth)?.contourDistance
        }

        func bytes(_ answer: PersonMaskLookup) -> [UInt8]? { answer.frame.map { Plane($0.buffer).bytes } }

        func files(_ masks: PersonMasks) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: masks.store.directory.path)) ?? []).filter { $0.hasSuffix(".vxpm") }.sorted()
        }

        // MARK: Accuracy and orientation

        @Test func masksMatchTheKnownAnswer() async throws {
            let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
            // The masks made once per process (the same code and method): this checks them, not the making.
            let masks = try await open(video, folder: try await PersonMaskFixtures.shared.copiedMasks(of: video))
            let summary = try await masks.prepare([range(0, 4)])
            #expect(summary.isComplete)
            #expect(masks.facts.maskSize == portrait && masks.facts.pictures == 120)
            var distances: [Double] = []
            for (index, time) in video.times.enumerated() {
                let frame = try #require(masks.mask(at: time).frame)
                #expect(frame.frameTime.start == time && frame.picture == index)
                if index % 6 == 0, let d = contour(frame, video, facts: masks.facts) { distances.append(d) }
            }
            let mean = distances.reduce(0, +) / Double(distances.count)
            #expect(mean < 3, "mean edge distance \(mean) px at 540x960")
        }

        @Test func aRotatedRecordingIsMaskedUpright() async throws {
            let video = try await PersonMaskFixtures.shared.video("rotated-2s", size: portrait, seconds: 2, rotated: true)
            let masks = try await open(video)
            #expect(masks.facts.orientation == .right)
            #expect(masks.facts.storedSize == CGSize(width: 960, height: 540))
            #expect(masks.facts.uprightSize == portrait)
            try await masks.prepare([range(0, 2)])
            for time in video.times.enumerated().filter({ $0.offset % 10 == 0 }).map(\.element) {
                let frame = try #require(masks.mask(at: time).frame)
                let d = try #require(contour(frame, video, facts: masks.facts))
                #expect(d < 5, "rotated: \(d) px at \(time.seconds)")
            }
        }

        /// Review 15: a turn written with a scale, (0, 2, −2, 0), is still a right turn (the app reads the angle).
        @Test func aScaledTurnIsStillATurn() async throws {
            let video = try await PersonMaskFixtures.shared.video("turned-scaled-1s", size: portrait, seconds: 1, rotated: true, turnScale: 2)
            let masks = try await open(video)
            #expect(masks.facts.orientation == .right)
            #expect(masks.facts.uprightSize == portrait)
            try await masks.prepare([range(0, 1)])
            let frame = try #require(masks.mask(at: video.times[10]).frame)
            let d = try #require(contour(frame, video, facts: masks.facts))
            #expect(d < 5, "scaled turn: \(d) px")
        }

        @Test func anHDRRecordingIsMasked() async throws {
            let video = try await PersonMaskFixtures.shared.video("hdr-2s", size: portrait, seconds: 2, hdr: true)
            let masks = try await open(video)
            try await masks.prepare([range(0, 2)])
            for time in video.times.enumerated().filter({ $0.offset % 10 == 0 }).map(\.element) {
                let frame = try #require(masks.mask(at: time).frame)
                let d = try #require(contour(frame, video, facts: masks.facts))
                #expect(d < 5, "HDR: \(d) px at \(time.seconds)")
            }
        }

        @Test func anOddSizeKeepsItsSize() async throws {
            let size = CGSize(width: 541, height: 963)
            let video = try await PersonMaskFixtures.shared.video("odd-1s", size: size, seconds: 1, proRes: true)
            let masks = try await open(video)
            #expect(masks.facts.maskSize == size)
            try await masks.prepare([range(0, 1)])
            let frame = try #require(masks.mask(at: video.times[15]).frame)
            #expect(CVPixelBufferGetWidth(frame.buffer) == 541 && CVPixelBufferGetHeight(frame.buffer) == 963)
            #expect(frame.image.extent == CGRect(origin: .zero, size: size))
            let d = try #require(contour(frame, video, facts: masks.facts))
            #expect(d < 5)
        }

        /// Review 20: a recording above the 1920 limit is decoded smaller and masked at 1920x1080; its mask sits where the
        /// same scene's mask at 1920x1080 does, and laid back over the full 2400x1350 picture it is as close to the answer
        /// (allowing for the 1.25 scale), also off centre.
        @Test func aBigRecordingIsMaskedSmallerAndLaidBack() async throws {
            let size = CGSize(width: 2400, height: 1350), small = CGSize(width: 1920, height: 1080)
            let video = try await PersonMaskFixtures.shared.video("big-1s", size: size, seconds: 1)
            let plain = try await PersonMaskFixtures.shared.video("plain-1080-1s", size: small, seconds: 1)
            let masks = try await open(video), reference = try await open(plain)
            #expect(masks.facts.uprightSize == size && masks.facts.maskSize == small && reference.facts.maskSize == small)
            try await masks.prepare([range(0, 1)])
            try await reference.prepare([range(0, 1)])
            let frame = try #require(masks.mask(at: video.times[12]).frame)
            let plainFrame = try #require(reference.mask(at: plain.times[12]).frame)
            // Same scene, same mask size: where the 1920x1080 recording's mask is.
            let between = try #require(MaskScore.edge(mask: Plane(frame.buffer), truth: Plane(plainFrame.buffer))?.contourDistance)
            #expect(between < 1, "against the 1920x1080 recording's mask: \(between) px")
            let atMaskSize = try #require(contour(frame, video, facts: masks.facts))
            let plainDistance = try #require(contour(plainFrame, plain, facts: reference.facts))
            #expect(atMaskSize < plainDistance + 0.5, "at 1920x1080: \(atMaskSize) px, the 1920x1080 recording \(plainDistance) px")
            // Laid back over the full picture.
            let restored = Plane(frame.image, width: 2400, height: 1350)
            let truth = Plane(video.scene.truth(at: frame.frameTime.start.seconds), width: 2400, height: 1350)
            let full = try #require(MaskScore.edge(mask: restored, truth: truth)?.contourDistance)
            #expect(full < 1.25 * (plainDistance + 0.5), "laid back at 2400x1350: \(full) px")
            // Off centre: the right third alone (the shoulder, far from the centre).
            func third(_ p: Plane) -> Plane {
                let x0 = p.width * 2 / 3, w = p.width - x0
                return Plane(width: w, height: p.height, bytes: (0..<p.height).flatMap { y in p.bytes[(y * p.width + x0)..<(y * p.width + p.width)] })
            }
            if let side = MaskScore.edge(mask: third(restored), truth: third(truth))?.contourDistance {
                #expect(side < 1.25 * (plainDistance + 1), "right third at 2400x1350: \(side) px")
            }
            // Laid over an extent given by the app, the same mask.
            let laidOnExtent = Plane(frame.image(in: CGRect(x: 0, y: 0, width: 2400, height: 1350)), width: 2400, height: 1350)
            #expect(laidOnExtent.bytes == restored.bytes)
        }

        // MARK: The same picture, the same mask

        /// Review 18: a mask does not depend on the range it was made in, the lanes, or what a lane saw before.
        @Test func theSameFrameGivesTheSameMask() async throws {
            let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
            // The first and last pictures of a file (their neighbours are in other files) and one in the middle.
            let probes = [video.times[60], video.times[75], video.times[89]]
            let first = try await open(video, lanes: 1)
            try await first.prepare([range(2.2, 2.4)])
            let a = try probes.map { try #require(bytes(first.mask(at: $0))) }
            // Made again from scratch with three lanes, inside a longer range that starts elsewhere.
            let second = try await open(video, lanes: 3)
            try await second.prepare([range(0.4, 4)])
            let b = try probes.map { try #require(bytes(second.mask(at: $0))) }
            for (index, probe) in probes.enumerated() { #expect(a[index] == b[index], "picture at \(probe.seconds) s") }
            #expect(bytes(second.mask(at: probes[0])) == b[0])
        }
    }
}
