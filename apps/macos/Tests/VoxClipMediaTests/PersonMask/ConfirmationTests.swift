import CoreMedia
import Darwin
import Foundation
import Testing
@testable import VoxClipMedia

/// Vision and real video: with the media tests that run one at a time.
extension HeavyMediaTests {
    /// What the second review found (the second review): no Vision, no video.
    @Suite struct PersonMaskConfirmationTests {
        /// A person as a filled box in an otherwise empty mask.
        private func person(x: Range<Int>, y: Range<Int> = 10..<50) -> SmallMask {
            var mask = SmallMask.empty(width: 97, height: 60)
            for row in y { for column in x { mask.bytes[row * mask.width + column] = 255 } }
            mask.people = 1
            return mask
        }

        @Test func aShotOfOnePictureKeepsItsOwnMask() {
            let left = person(x: 5..<35), right = person(x: 60..<90)
            #expect(SmallMask.median(left, right, left) == right)
            // A cut on one side only: the picture still has its own mask, not a mix.
            #expect(SmallMask.median(left, right, right) == right)
            // Mostly somebody else, with a small overlap in the middle of the frame.
            let nearly = person(x: 30..<60), other = person(x: 45..<75)
            #expect(SmallMask.median(other, nearly, other) == nearly)
        }

        @Test func theSamePersonIsStillSmoothed() {
            let steady = person(x: 20..<60)
            var flicker = steady
            flicker.bytes[30 * flicker.width + 60] = 255   // one pixel outside the edge, in one picture only
            #expect(SmallMask.median(steady, flicker, steady) == steady)
            // Walking a tenth of their own width per picture.
            let a = person(x: 20..<60), b = person(x: 24..<64), c = person(x: 28..<68)
            #expect(SmallMask.median(a, b, c) == b)
        }

        @Test func aSliverNeverTakesTheNextPicturesFrame() {
            func t(_ v: Int64) -> CMTime { CMTime(value: v, timescale: 60_000) }
            // Picture 1 is shown for 0.3 ms before picture 2 starts.
            let list = PictureList(starts: [t(0), t(2_000), t(2_018)], ends: [t(2_000), t(2_018), t(4_000)], edits: [0, 0, 1])
            #expect(list.number(startingAt: t(2_018)) == 2 && list.number(startingAt: t(2_000)) == 1)
            // Rounding still finds the picture; a time that belongs to none doesn't.
            #expect(list.number(startingAt: t(2_020)) == 2 && list.number(startingAt: t(3_000)) == nil)
        }

        @Test(.timeLimit(.minutes(1))) func somethingElseUnderAFilesNameNeverBlocks() throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("person-mask-pipe-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            let list = PictureList(starts: [.zero], ends: [CMTime(value: 1, timescale: 30)], edits: [0])
            let store = try MaskStore.shared(folder: folder, contentKey: "pipe", method: "test", width: 32, height: 32, list: list)
            try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
            try #require(mkfifo(store.url(0).path, 0o600) == 0)
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { _ = store.loaded(0); done.signal() }
            let ended = done.wait(timeout: .now() + 10) == .success
            #expect(ended, "reading waited for the pipe's other end")
            if !ended {   // let the reader go, so the test process can end
                let writer = Darwin.open(store.url(0).path, O_WRONLY | O_NONBLOCK)
                done.wait()
                if writer >= 0 { close(writer) }
            }
            #expect(store.checked(0) == nil)
        }

        @Test func aFileFromAnyTimeCanBeCompared() {
            var early = stat(), late = stat()
            early.st_mtimespec = timespec(tv_sec: -9_223_372_037, tv_nsec: 500_000_000)
            late.st_mtimespec = timespec(tv_sec: .max, tv_nsec: 999_999_999)
            #expect(FileGeneration(early) != FileGeneration(late) && FileGeneration(early) == FileGeneration(early))
        }
    }
}
