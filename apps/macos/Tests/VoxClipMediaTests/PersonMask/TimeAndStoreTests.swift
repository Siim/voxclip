import CoreMedia
import CoreVideo
import CryptoKit
import Foundation
import PersonMaskTestSupport
import Synchronization
import Testing
@testable import VoxClipMedia

extension HeavyMediaTests.PersonMaskTests {
    // MARK: Time: the list of pictures is the only clock

    @Test func aVariableFrameRateGetsExactlyTheShownFrame() async throws {
        let video = try await PersonMaskFixtures.shared.video("vfr-1s", size: portrait, seconds: 1, timing: .variable)
        let masks = try await open(video)
        try await masks.prepare([range(0, 1)])
        let starts = video.times
        let end = masks.facts.timeRange.end
        // Around every picture change (1/600 s before, at, after) and half way: the picture on screen, never a neighbour.
        let tick = CMTime(value: 1, timescale: 600)
        var moments: [CMTime] = []
        for (index, start) in starts.enumerated() {
            let next = index + 1 < starts.count ? starts[index + 1] : end
            moments += [CMTimeSubtract(start, tick), start, CMTimeAdd(start, tick),
                        CMTimeMultiplyByRatio(CMTimeAdd(start, next), multiplier: 1, divisor: 2)]
        }
        for moment in moments where CMTimeCompare(moment, .zero) >= 0 && CMTimeCompare(moment, end) < 0 {
            let shown = try #require(starts.last { CMTimeCompare($0, moment) <= 0 })
            let frame = try #require(masks.mask(at: moment).frame, "no mask at \(moment.seconds)")
            #expect(frame.frameTime.start == shown, "at \(moment.seconds): got \(frame.frameTime.start.seconds), shown \(shown.seconds)")
            if let next = starts.first(where: { CMTimeCompare($0, shown) > 0 }) { #expect(frame.frameTime.end == next) }
        }
        guard case .noPicture = masks.mask(at: end) else { Issue.record("a mask at the end"); return }
        guard case .noPicture = masks.mask(at: CMTime(value: -1, timescale: 600)) else { Issue.record("a mask before 0"); return }
    }

    /// Blocker 2: a picture held for 6 s (a screen recording) has its mask all the way, also when only the middle of
    /// it is asked for, and the same mask either way.
    @Test func aHeldPictureIsFoundAllTheWay() async throws {
        let times = [seconds(0), seconds(6), seconds(7)]
        let video = try await PersonMaskFixtures.shared.video("held-8s", size: portrait, seconds: 8, timing: .custom(times, end: seconds(8)))
        let whole = try await open(video)
        #expect(whole.facts.pictures == 3)
        try await whole.prepare([range(0, 8)])
        let held = try #require(whole.mask(at: seconds(4.5)).frame)
        #expect(held.frameTime == CMTimeRange(start: seconds(0), end: seconds(6)))
        #expect(whole.summary(of: [range(4, 5)]).isComplete)
        // Only the middle, in a fresh folder: the same picture, the same bytes.
        let middle = try await open(video)
        let summary = try await middle.prepare([range(4, 5)])
        #expect(summary.isComplete && abs(summary.masked - 1) < 1e-9)
        #expect(bytes(middle.mask(at: seconds(4.5))) == bytes(whole.mask(at: seconds(4.5))))
        #expect(middle.mask(at: seconds(6.5)).frame?.frameTime.start == seconds(6))
    }

    /// Blocker 6: across an empty edit there is no picture (the decoder's own picture there is dropped), the pictures
    /// either side keep their times, and the median never reaches across.
    @Test func anEditListWithAGap() async throws {
        let source = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let url = try await PersonMaskFixtures.shared.edited("gap", from: source, [.part(range(0, 1)), .gap(seconds(1)), .part(range(1, 2))])
        let masks = try await open(url)
        #expect(masks.facts.pictures == 60)
        let summary = try await masks.prepare([range(0, 3)])
        #expect(summary.isComplete)
        #expect(abs(summary.noPicture - 1) < 1e-9 && abs(summary.masked - 2) < 1e-9, "\(summary)")
        guard case .noPicture = masks.mask(at: seconds(1.5)) else { Issue.record("a mask in the gap"); return }
        let before = try #require(masks.mask(at: seconds(0.99)).frame)
        #expect(before.frameTime.end == seconds(1))
        let after = try #require(masks.mask(at: seconds(2)).frame)
        #expect(after.frameTime.start == seconds(2) && after.picture == before.picture + 1)
        #expect(!masks.list.joined(before.picture))
        // The pictures either side are masked as on their own: the same bytes as the unedited recording's.
        let plain = try await open(source, folder: try await PersonMaskFixtures.shared.copiedMasks(of: source))
        #expect(bytes(plain.mask(at: seconds(1.5))) == bytes(masks.mask(at: seconds(2.5))))
    }

    @Test func noMaskForATimeNotMaskedYet() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let masks = try await open(video)
        let summary = try await masks.prepare([range(1, 1.5)])
        // Whole files: 1–1.5 s makes the file of pictures 30–59 (1–2 s), nothing else.
        #expect(files(masks) == ["1.vxpm"])
        guard case .notMade = masks.mask(at: seconds(0.5)) else { Issue.record("a mask at 0.5 s"); return }
        guard case .notMade = masks.mask(at: CMTime(value: 29, timescale: 30)) else { Issue.record("a mask at 29/30 s"); return }
        guard case .notMade = masks.mask(at: CMTime(value: 60, timescale: 30)) else { Issue.record("a mask at 2 s"); return }
        #expect(masks.mask(at: seconds(1.5)).frame != nil && masks.mask(at: CMTime(value: 59, timescale: 30)).frame != nil)
        #expect(summary.isComplete)
        let wider = masks.summary(of: [range(0, 4)])
        #expect(abs(wider.masked - 1) < 1e-9 && abs(wider.missing - 3) < 1e-9)
    }

    @Test func aRangeAtTheVeryEnd() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let masks = try await open(video, folder: try await PersonMaskFixtures.shared.copiedMasks(of: video))
        let end = masks.facts.timeRange.end
        let summary = try await masks.prepare([CMTimeRange(start: CMTimeSubtract(end, seconds(0.5)), end: end)])
        #expect(summary.isComplete && abs(summary.requested - 0.5) < 1e-9)
        let last = try #require(masks.mask(at: CMTimeSubtract(end, CMTime(value: 1, timescale: 600))).frame)
        #expect(last.frameTime.start == video.times.last! && last.frameTime.end == end)
        guard case .noPicture = masks.mask(at: end) else { Issue.record("a mask at the end"); return }
    }

    @Test func twoRangesThatTouch() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let masks = try await open(video)
        try await masks.prepare([range(0, 1)])
        #expect(masks.lastTimings.frames == 30)
        try await masks.prepare([range(1, 2)])
        #expect(masks.lastTimings.frames == 30)
        #expect(masks.summary(of: [range(0, 2)]).isComplete && files(masks) == ["0.vxpm", "1.vxpm"])
        #expect(masks.mask(at: CMTime(value: 30, timescale: 30)).frame?.picture == 30)
        #expect(masks.mask(at: CMTime(value: 899, timescale: 900)).frame?.picture == 29)
    }

    /// Blocker 1: two ranges in one call that need the same picture (and the same file).
    @Test func twoCloseRangesInOneCall() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let masks = try await open(video)
        let a = CMTimeRange(start: .zero, duration: CMTime(value: 10, timescale: 1000))
        let b = CMTimeRange(start: CMTime(value: 20, timescale: 1000), duration: CMTime(value: 10, timescale: 1000))
        let summary = try await masks.prepare([a, b])
        #expect(summary.isComplete && abs(summary.requested - 0.02) < 1e-9)
        #expect(masks.lastTimings.frames == 30 && files(masks) == ["0.vxpm"])
        #expect(masks.mask(at: CMTime(value: 5, timescale: 1000)).frame?.picture == 0)
        #expect(masks.mask(at: CMTime(value: 25, timescale: 1000)).frame?.picture == 0)
        // The file is whole: another copy of the app reads it.
        let other = try await open(video, folder: masks.store.directory.deletingLastPathComponent().deletingLastPathComponent(), shared: false)
        #expect(other.summary(of: [range(0, 1)]).isComplete)
    }

    // MARK: Store

    @Test func whatIsThereIsNotMadeAgain() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let folder = try await PersonMaskFixtures.shared.copiedMasks(of: video, files: [0, 1])
        let masks = try await open(video, folder: folder)
        try await masks.prepare([range(0, 2)])
        // Another object on the same folder (as preview and export would be) finds the masks too.
        let again = try await open(video, folder: folder)
        try await again.prepare([range(0, 2)])
        #expect(again.lastTimings.frames == 0)
        try await again.prepare([range(1, 3)])
        #expect(again.lastTimings.frames == 30)
    }

    /// Blocker 3: what another copy of the app writes into the folder is seen, and two writing the same file at once
    /// both succeed with the same bytes.
    @Test func aSecondWriterIsSeen() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let folder = try await PersonMaskFixtures.shared.copiedMasks(of: video, files: [0])
        let a = try await open(video, folder: folder, shared: false)
        try await a.prepare([range(0, 0.5)])
        #expect(a.mask(at: seconds(0.25)).frame != nil)
        let b = try await open(video, folder: folder, shared: false)
        try await b.prepare([range(0.5, 1)])
        #expect(b.lastTimings.frames == 0)
        #expect(a.mask(at: seconds(0.75)).frame != nil)
        try await b.prepare([range(1, 1.5)])
        #expect(a.mask(at: seconds(1.25)).frame != nil && a.summary(of: [range(0, 2)]).isComplete)
        // Both make 2–3 s at the same time.
        let c = try await open(video, folder: folder, shared: false)
        async let first = a.prepare([range(2, 3)])
        async let second = c.prepare([range(2, 3)])
        let (x, y) = try await (first, second)
        #expect(x.isComplete && y.isComplete)
        let d = try await open(video, folder: folder, shared: false)
        #expect(d.summary(of: [range(0, 3)]).isComplete && bytes(d.mask(at: seconds(2.5))) == bytes(a.mask(at: seconds(2.5))))
    }

    /// Blocker 5 and review 8: a damaged payload (same length) is found before `prepare` skips the file; reading never
    /// deletes it; `prepare` replaces it with the same bytes as before.
    @Test func aDamagedFileIsMadeAgainBeforeItIsRead() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let folder = try await PersonMaskFixtures.shared.copiedMasks(of: video, files: [0])
        let masks = try await open(video, folder: folder)
        try await masks.prepare([range(0, 1)])
        let good = try #require(bytes(masks.mask(at: seconds(0.5))))
        let file = masks.store.url(0)
        var data = try Data(contentsOf: file)
        data[data.count / 2] ^= 0xFF
        try data.write(to: file)
        // A fresh copy of the app: prepare first, before any mask is asked for.
        let fresh = try await open(video, folder: folder, shared: false)
        #expect(!fresh.summary(of: [range(0, 1)]).isComplete)
        guard case .notMade = fresh.mask(at: seconds(0.5)) else { Issue.record("a mask from a damaged file"); return }
        #expect(FileManager.default.fileExists(atPath: file.path))
        try await fresh.prepare([range(0, 1)])
        #expect(fresh.lastTimings.frames == 30)
        #expect(bytes(fresh.mask(at: seconds(0.5))) == good)
    }

    @Test func aHalfWrittenFileIsIgnored() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let folder = try await PersonMaskFixtures.shared.copiedMasks(of: video, files: [0])
        let masks = try await open(video, folder: folder)
        try await masks.prepare([range(0, 1)])
        let file = masks.store.url(0)
        let data = try Data(contentsOf: file)
        for cut in [3, 40, data.count / 3, data.count - 1] {
            try data.prefix(cut).write(to: file)
            let reopened = try await open(video, folder: folder, shared: false)
            guard case .notMade = reopened.mask(at: CMTime(value: 3, timescale: 30)) else { Issue.record("a mask cut at \(cut)"); continue }
            try data.write(to: file)
        }
        // A left-over temporary file is never read.
        try data.prefix(100).write(to: file.deletingLastPathComponent().appendingPathComponent(".0.left-over.tmp"))
        let clean = try await open(video, folder: folder, shared: false)
        #expect(clean.mask(at: CMTime(value: 3, timescale: 30)).frame != nil)
    }

    /// Blocker 4: files whose checksum is right but whose lengths are not (too long, overflowing, not filling the file),
    /// a file too big to be one, and things that are not files: none crashes, none is used, `prepare` replaces them.
    @Test func invalidLengthsNeverCrash() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let folder = try await PersonMaskFixtures.shared.copiedMasks(of: video, files: [0])
        let masks = try await open(video, folder: folder)
        try await masks.prepare([range(0, 1)])
        let file = masks.store.url(0)
        let good = try Data(contentsOf: file)
        let e = masks.store.expected(0)
        let lengths = e.headerSize - e.count * 9
        func sealed(_ body: Data) -> Data { var d = body; d.append(contentsOf: SHA256.hash(data: body)); return d }
        func withLength(_ index: Int, _ value: UInt32) -> Data {
            var body = good.prefix(good.count - 32)
            let at = body.startIndex + lengths + index * 9 + 5
            withUnsafeBytes(of: value.littleEndian) { for (i, byte) in $0.enumerated() { body[at + i] = byte } }
            return sealed(Data(body))
        }
        let cases: [(String, Data)] = [
            ("a length of 4 GiB", withLength(0, .max)),
            ("lengths past the end", withLength(29, 1 << 30)),
            ("a length of zero", withLength(3, 0)),
            ("a mask too short to fill the file", withLength(5, 2)),
            ("too big to be a file of masks", sealed(Data(count: e.maxSize + 1))),
            ("bytes after the masks", sealed(good.prefix(good.count - 32) + Data(count: 10))),
        ]
        for (name, data) in cases {
            try data.write(to: file)
            let fresh = try await open(video, folder: folder, shared: false)
            guard case .notMade = fresh.mask(at: seconds(0.5)) else { Issue.record("used a file with \(name)"); continue }
            #expect(!fresh.summary(of: [range(0, 1)]).isComplete, "\(name)")
        }
        // A folder and a link where the file should be.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let withFolder = try await open(video, folder: folder, shared: false)
        guard case .notMade = withFolder.mask(at: seconds(0.5)) else { Issue.record("used a folder"); return }
        try FileManager.default.removeItem(at: file)
        let elsewhere = folder.appendingPathComponent("elsewhere.vxpm")
        try good.write(to: elsewhere)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
        let withLink = try await open(video, folder: folder, shared: false)
        guard case .notMade = withLink.mask(at: seconds(0.5)) else { Issue.record("followed a link"); return }
        // `prepare` puts a real file in place of the link, and it is the good one.
        try await withLink.prepare([range(0, 1)])
        let replaced = try Data(contentsOf: file)
        #expect(withLink.lastTimings.frames == 30 && replaced == good)
    }

    /// Review 19: keys are always hashed, so a huge key cannot trap and keys that differ only in case never share.
    @Test func masksOfAnotherRecordingOrMethodAreNeverHandedOut() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let folder = try await PersonMaskFixtures.shared.copiedMasks(of: video, files: [0])
        let masks = try await open(video, key: "recording-1", folder: folder)
        try await masks.prepare([range(0, 1)])
        let other = try await open(video, key: "Recording-1", folder: folder)
        guard case .notMade = other.mask(at: seconds(0.1)) else { Issue.record("a mask of another key"); return }
        let otherMethod = try await PersonMasks.open(recording: video.url, contentKey: "recording-1", folder: folder,
            method: PersonMaskMethod(engine: .segmentationAccurate, upscale: .bilinear, smoothing: false))
        guard case .notMade = otherMethod.mask(at: seconds(0.1)) else { Issue.record("a mask of another method"); return }
        // A file copied under the other key's folder is refused by its header.
        try FileManager.default.copyItem(at: masks.store.url(0), to: other.store.url(0))
        let copied = try await open(video, key: "Recording-1", folder: folder, shared: false)
        guard case .notMade = copied.mask(at: seconds(0.1)) else { Issue.record("a copied file was used"); return }
        #expect(MaskStore.folderName("abc") .count == 64 && MaskStore.folderName("abc") != MaskStore.folderName("ABC"))
        let huge = try await open(video, key: String(repeating: "k", count: 65_536), folder: folder)
        try await huge.prepare([range(3.9, 4)])
        #expect(huge.mask(at: seconds(3.95)).frame != nil)
    }

    // MARK: Stop

    /// Blocker 7 (review 11): stopped from the progress callback, every picture counted is on disk, and going on
    /// makes only the rest.
    @Test func stopKeepsWhatItCounted() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-2s", size: portrait, seconds: 2)
        let masks = try await open(video)
        let counted = Mutex(0)
        let handle = Mutex<Task<PersonMaskSummary, any Error>?>(nil)
        let task = Task {
            try await masks.prepare([range(0, 2)]) { progress in
                counted.withLock { $0 = progress.picturesDone }
                if progress.picturesDone >= 30 { handle.withLock { $0?.cancel() } }
            }
        }
        handle.withLock { $0 = task }
        let started = Date()
        await #expect(throws: CancellationError.self) { try await task.value }
        let pictures = masks.pictures(overlapping: range(0, 2))
        let onDisk = pictures.filter { masks.mask(at: $0.start).frame != nil }.count
        let reported = counted.withLock { $0 }
        #expect(reported >= 30 && onDisk >= reported && onDisk < 60, "counted \(reported), on disk \(onDisk)")
        #expect(Date().timeIntervalSince(started) < 120)
        try await masks.prepare([range(0, 2)])
        #expect(masks.lastTimings.frames == 60 - onDisk)
    }

    @Test func cancelledBeforeStartingDoesNothing() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let masks = try await open(video)
        let task = Task { try await masks.prepare([range(0, 4)]) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(masks.summary(of: [range(0, 4)]).masked == 0)
    }

    /// Review 10: a call still waiting for its recording's queue ends at once when cancelled, and a call on another
    /// recording never waits for this one.
    @Test func aWaitingCallStopsAtOnce() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let folder = try await PersonMaskFixtures.shared.maskFolder()
        let running = try await open(video, folder: folder)
        let started = Mutex(false)
        let long = Task { try await running.prepare([range(0, 4)]) { _ in started.withLock { $0 = true } } }
        while !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        let waiting = try await open(video, folder: folder)
        let queued = Task { try await waiting.prepare([range(0, 4)]) }
        try await Task.sleep(for: .milliseconds(50))
        let cancelled = Date()
        queued.cancel()
        await #expect(throws: CancellationError.self) { try await queued.value }
        #expect(Date().timeIntervalSince(cancelled) < 0.5, "a waiting call took \(Date().timeIntervalSince(cancelled)) s to stop")
        // Another recording (another key) runs beside it: cancelling it does not wait for the long one either.
        let beside = try await open(video, key: "recording-2", folder: folder)
        let besideTask = Task { try await beside.prepare([range(0, 1)]) }
        try await Task.sleep(for: .milliseconds(200))
        let cancelledBeside = Date()
        besideTask.cancel()
        _ = try? await besideTask.value
        #expect(Date().timeIntervalSince(cancelledBeside) < 2, "took \(Date().timeIntervalSince(cancelledBeside)) s")
        long.cancel()
        _ = try? await long.value
    }

    /// Review 10: cancelled during the last progress callback, the call does not report success.
    @Test func cancelDuringTheLastProgressIsNotSuccess() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let masks = try await open(video)
        let handle = Mutex<Task<PersonMaskSummary, any Error>?>(nil)
        let task = Task {
            try await masks.prepare([range(0, 1)]) { progress in
                if progress.picturesDone == progress.picturesToDo { handle.withLock { $0?.cancel() } }
            }
        }
        handle.withLock { $0 = task }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(masks.summary(of: [range(0, 1)]).isComplete)
    }

    /// Review 12: 100 % only once everything asked for is on disk and readable.
    @Test func progressReachesTheEndOnlyWhenOnDisk() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let masks = try await open(video)
        let seen = Mutex<[(fraction: Double, complete: Bool)]>([])
        try await masks.prepare([range(0.5, 1.5)]) { progress in
            let complete = masks.summary(of: [range(0, 2)]).isComplete
            seen.withLock { $0.append((progress.fraction, complete)) }
        }
        let calls = seen.withLock { $0 }
        #expect(calls.map(\.fraction) == [0, 0.5, 1])
        #expect(calls.allSatisfy { $0.fraction < 1 || $0.complete } && !calls[1].complete)
    }

    /// Review 9: removing during `prepare` stops it first; nothing comes back afterwards.
    @Test func removeAllDuringPrepare() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let masks = try await open(video)
        let first = Mutex(false)
        let task = Task { try await masks.prepare([range(0, 4)]) { p in if p.picturesDone >= 30 { first.withLock { $0 = true } } } }
        while !first.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        try await masks.removeAll()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: masks.store.directory.path))
        guard case .notMade = masks.mask(at: seconds(0.5)) else { Issue.record("a mask after removing"); return }
        #expect(masks.summary(of: [range(0, 4)]).masked == 0)
        // And making again works.
        try await masks.prepare([range(0, 1)])
        #expect(masks.mask(at: seconds(0.5)).frame != nil)
    }

    // MARK: People

    @Test func nobodyInThePictureGivesAnEmptyMaskAndIsCounted() async throws {
        let video = try await PersonMaskFixtures.shared.video("nobody-2s", size: portrait, seconds: 2, nobody: [0.5..<1.5])
        let masks = try await open(video)
        let summary = try await masks.prepare([range(0, 2)])
        let empty = try #require(masks.mask(at: seconds(1)).frame)
        #expect(!empty.hasPerson && Plane(empty.buffer).bytes.allSatisfy { $0 == 0 })
        let someone = try #require(masks.mask(at: seconds(0.25)).frame)
        #expect(someone.hasPerson && someone.coverage > 0.1)
        #expect(abs(summary.nobody - 1) <= 2.0 / 30 + 1e-6, "nobody \(summary.nobody) s")
        #expect(abs(summary.nobodyShare - 1.0 / 2) < 0.03)
    }

    @Test func everyoneInThePictureCounts() async throws {
        let video = try await PersonMaskFixtures.shared.video("pair-1s", photo: "long-hair", pair: "short-hair",
                                                     size: CGSize(width: 960, height: 540), seconds: 1)
        let masks = try await open(video)
        try await masks.prepare([range(0, 1)])
        let frame = try #require(masks.mask(at: video.times[10]).frame)
        let plane = Plane(frame.buffer)
        let left = (0..<plane.height).reduce(0) { sum, y in sum + (0..<plane.width / 2).filter { plane.bytes[y * plane.width + $0] > 127 }.count }
        let right = (0..<plane.height).reduce(0) { sum, y in sum + (plane.width / 2..<plane.width).filter { plane.bytes[y * plane.width + $0] > 127 }.count }
        #expect(left > plane.bytes.count / 20 && right > plane.bytes.count / 20, "left \(left) right \(right)")
        let d = try #require(contour(frame, video, facts: masks.facts))
        #expect(d < 5)
    }

    /// Review 17: someone in one picture between two empty ones keeps their mask, and "has a person" agrees with it.
    @Test func aPersonForOnePictureKeepsTheirMask() async throws {
        let video = try await PersonMaskFixtures.shared.video("one-picture-1s", size: portrait, seconds: 1, nobody: [0..<0.49, 0.51..<30])
        let masks = try await open(video)
        try await masks.prepare([range(0, 1)])
        for n in 13...17 {
            let frame = try #require(masks.mask(at: video.times[n]).frame)
            let pixels = Plane(frame.buffer).bytes.contains { $0 > 127 }
            #expect(frame.hasPerson == pixels, "picture \(n): has a person \(frame.hasPerson), pixels \(pixels)")
            #expect(frame.hasPerson == (n == 15), "picture \(n)")
        }
    }

    #if DEBUG // The failing picture exists in debug builds only.
    /// Review 13: when Vision fails on a neighbour, the file is not made (no mask without its neighbour), and the
    /// error is reported.
    @Test func aNeighbourThatFailsIsAnError() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let masks = try await open(video)
        RawJob.failingPictureForTesting = 30
        defer { RawJob.failingPictureForTesting = nil }
        await #expect(throws: PersonMaskError.self) { try await masks.prepare([range(0, 1)]) }
        guard case .notMade = masks.mask(at: seconds(0.5)) else { Issue.record("file 0 was made without its neighbour"); return }
        RawJob.failingPictureForTesting = nil
        try await masks.prepare([range(0, 1)])
        #expect(masks.mask(at: seconds(0.5)).frame != nil)
    }
    #endif

    // MARK: Reading

    /// Review 16: prefetching reads the files around the playhead in the background; reading in order reads ahead.
    @Test func prefetchReadsAroundThePlayhead() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let folder = try await PersonMaskFixtures.shared.copiedMasks(of: video)
        let reader = try await open(video, folder: folder, shared: false)
        reader.prefetch(around: seconds(1.5))
        for _ in 0..<200 where Set(reader.store.cachedFileNumbers) != [0, 1, 2] { try await Task.sleep(for: .milliseconds(10)) }
        #expect(Set(reader.store.cachedFileNumbers) == [0, 1, 2])
        _ = reader.mask(at: seconds(2.5))
        for _ in 0..<200 where !reader.store.cachedFileNumbers.contains(3) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reader.store.cachedFileNumbers.contains(3))
    }
}
