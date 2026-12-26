import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import Synchronization

/// How far `prepare` has come: pictures of the asked ranges whose files are on disk and checked. 100 % comes only
/// after the last file is written and read back.
public struct PersonMaskProgress: Sendable, Equatable {
    public let picturesDone: Int
    public let picturesToDo: Int
    public var fraction: Double { picturesToDo > 0 ? Double(picturesDone) / Double(picturesToDo) : 1 }
}

/// How much of some time ranges has a mask (overlapping ranges counted once), in seconds of the recording.
public struct PersonMaskSummary: Sendable, Equatable {
    public var requested = 0.0
    /// Shown with a mask on disk.
    public var masked = 0.0
    /// Of `masked`: nobody in the picture.
    public var nobody = 0.0
    /// Shown, but no mask yet.
    public var missing = 0.0
    /// No picture at all: an empty edit, or outside the track.
    public var noPicture = 0.0
    /// The share of the shown time with nobody in the picture (the app says so when it is large).
    public var nobodyShare: Double { masked + missing > 0 ? nobody / (masked + missing) : 0 }
    public var isComplete: Bool { missing < 1e-9 }
}

/// One picture's mask, for exactly the picture the video shows at the time asked for.
public struct PersonMaskFrame: @unchecked Sendable {
    /// One channel, 8 bits, rows top down, upright as the recording is shown, `RecordingFacts.maskSize` big.
    /// 255 is a person. All zero exactly when `hasPerson` is false.
    public let buffer: CVPixelBuffer
    /// The picture's number in the recording.
    public let picture: Int
    /// When this picture is on screen, on the recording's own timeline.
    public let frameTime: CMTimeRange
    public let hasPerson: Bool
    /// The share of the picture that is a person.
    public let coverage: Float
    let uprightSize: CGSize

    /// The mask as a grey Core Image picture covering the recording's upright size, origin zero.
    public var image: CIImage { image(in: CGRect(origin: .zero, size: uprightSize)) }

    /// The mask laid over `extent`: pass the extent of the camera picture as the app has it after turning it upright
    /// (`CIImage(cvPixelBuffer:).oriented(_:)`), then give the mask every move that picture gets.
    public func image(in extent: CGRect) -> CIImage {
        let plain = CIImage(cvPixelBuffer: buffer)
        // Grey in every channel, opaque, whatever Core Image makes of a one-channel buffer.
        let grey = plain.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 1, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 1, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
        let sx = extent.width / plain.extent.width, sy = extent.height / plain.extent.height
        return grey.transformed(by: CGAffineTransform(scaleX: sx, y: sy).concatenating(CGAffineTransform(translationX: extent.minX, y: extent.minY)))
            .cropped(to: extent)
    }
}

/// The three answers of `mask(at:)`.
public enum PersonMaskLookup: @unchecked Sendable {
    /// The mask of the picture shown at that time.
    case mask(PersonMaskFrame)
    /// A picture is shown then, but its mask is not made yet (or its file is damaged and will be made again).
    case notMade
    /// No picture is shown then: an empty edit, before the first picture or from the end of the last.
    case noPicture

    public var frame: PersonMaskFrame? { if case .mask(let frame) = self { frame } else { nil } }
}

/// The person masks of one recording: made where they are needed, kept on disk, handed out by time.
///
/// Thread safety: `mask(at:)`, `prefetch(around:)` and `summary(of:)` may be called from any thread, also while
/// `prepare` runs (keep `summary` of long ranges off the main thread: it may read files). `prepare` and `removeAll`
/// of one recording run one after another on that recording's queue, also across several `PersonMasks` objects.
public final class PersonMasks: @unchecked Sendable {
    public let method: PersonMaskMethod
    public let facts: RecordingFacts
    public let contentKey: String
    /// How many pictures are in Vision at once (1...4). Changes speed only, never a mask.
    public let visionLanes: Int
    let recording: Recording
    let store: MaskStore
    private let pool: BufferPool
    private let timings = Mutex(PersonMaskTimings())
    static let maxLanes = 4

    private init(method: PersonMaskMethod, recording: Recording, contentKey: String, store: MaskStore, visionLanes: Int) {
        self.method = method; self.recording = recording; self.facts = recording.facts; self.contentKey = contentKey
        self.store = store; self.visionLanes = visionLanes
        pool = BufferPool(width: Int(recording.facts.maskSize.width), height: Int(recording.facts.maskSize.height))
    }

    /// Opens a recording's masks: reads the track's facts and its list of pictures (no decoding). `contentKey` names
    /// the recording's content (the app's recording key); `folder` is where its masks live.
    public static func open(recording url: URL, contentKey: String, folder: URL, method: PersonMaskMethod = .standard,
                            visionLanes: Int = 2) async throws -> PersonMasks {
        try await open(recording: url, contentKey: contentKey, folder: folder, method: method, visionLanes: visionLanes, shared: true)
    }

    /// `shared: false` gives a store of its own, as another copy of the app has (for tests).
    static func open(recording url: URL, contentKey: String, folder: URL, method: PersonMaskMethod = .standard,
                     visionLanes: Int = 2, shared: Bool) async throws -> PersonMasks {
        let recording = try await Recording.open(url, longSide: method.longSide)
        let store = try MaskStore.shared(folder: folder, contentKey: contentKey, method: method.version,
                                         width: Int(recording.facts.maskSize.width), height: Int(recording.facts.maskSize.height),
                                         list: recording.list, register: shared)
        return PersonMasks(method: method, recording: recording, contentKey: contentKey, store: store,
                           visionLanes: min(maxLanes, max(1, visionLanes)))
    }

    var list: PictureList { recording.list }

    // MARK: Handing out

    /// The mask of the picture shown at `time` (source time on the recording's own timeline, in `CMTime`). Reads at
    /// most one file from disk (about 1–2 MB) when it is not in memory, and starts reading the next one in the
    /// background, so masks asked for in order are usually in memory already.
    public func mask(at time: CMTime) -> PersonMaskLookup {
        guard let n = list.number(at: time) else { return .noPicture }
        let k = store.file(of: n)
        guard let file = store.loaded(k), let entry = file.entries[safe: n - file.first], let payload = file.payload(n) else {
            return .notMade
        }
        store.prefetch([k + 1], adding: true)
        guard let buffer = pool.make() else { return .notMade }
        guard MaskCodec.decode(payload, into: buffer) else {
            store.unreadable(k)
            return .notMade
        }
        return .mask(PersonMaskFrame(buffer: buffer, picture: n, frameTime: CMTimeRange(start: list.starts[n], end: list.ends[n]),
                                     hasPerson: entry.hasPerson, coverage: entry.coverage, uprightSize: facts.uprightSize))
    }

    /// `time` held to the track's pictures, as a composition holds them where the track is shorter than the clip
    /// (`MediaPipeline`): before the first picture its start, from the end of the last picture that picture's start.
    public func held(_ time: CMTime) -> CMTime {
        guard let first = list.starts.first, let lastStart = list.starts.last, let lastEnd = list.ends.last, time.isNumeric else { return time }
        if CMTimeCompare(time, first) < 0 { return first }
        return CMTimeCompare(time, lastEnd) >= 0 ? lastStart : time
    }

    /// `range` held to the track's pictures, as `held(_:)` holds a time: the pictures a composition shows over it.
    public func held(_ range: CMTimeRange) -> CMTimeRange {
        guard let first = list.starts.first, let lastStart = list.starts.last, let lastEnd = list.ends.last, range.isValid else { return range }
        let tick = CMTime(value: 1, timescale: 600_000)
        if CMTimeCompare(range.end, first) <= 0 { return CMTimeRange(start: first, duration: tick) }
        if CMTimeCompare(range.start, lastEnd) >= 0 { return CMTimeRange(start: lastStart, duration: tick) }
        return CMTimeRange(start: CMTimeMaximum(range.start, first), end: CMTimeMinimum(range.end, lastEnd))
    }

    /// When each picture shown during `range` is on screen, in order (for export: the source pictures an output needs).
    public func pictures(overlapping range: CMTimeRange) -> [CMTimeRange] {
        list.numbers(overlapping: range).map { CMTimeRange(start: list.starts[$0], end: list.ends[$0]) }
    }

    /// Reads the files around `time` into memory in the background (for preview: call it when the playhead moves).
    /// An earlier prefetch that has not started yet is dropped.
    public func prefetch(around time: CMTime) {
        guard let n = list.number(at: time) ?? list.numbers(overlapping: CMTimeRange(start: time, duration: CMTime(value: 1, timescale: 1))).first
        else { return }
        let k = store.file(of: n)
        store.prefetch([k, k + 1, k - 1])
    }

    /// How much of `ranges` is masked, missing, without anybody, or without any picture.
    public func summary(of ranges: [CMTimeRange]) -> PersonMaskSummary {
        var summary = PersonMaskSummary()
        var checked: [Int: [MaskFile.Entry]?] = [:]
        for range in Self.merged(ranges) {
            summary.requested += range.duration.seconds
            var shown = 0.0
            for n in list.numbers(overlapping: range) {
                let overlap = CMTimeRangeGetIntersection(range, otherRange: CMTimeRange(start: list.starts[n], end: list.ends[n])).duration.seconds
                shown += overlap
                let k = store.file(of: n)
                if checked[k] == nil { checked[k] = .some(store.checked(k)) }
                if let entries = checked[k] ?? nil, let entry = entries[safe: n - store.pictures(inFile: k).lowerBound] {
                    summary.masked += overlap
                    if !entry.hasPerson { summary.nobody += overlap }
                } else {
                    summary.missing += overlap
                }
            }
            summary.noPicture += max(0, range.duration.seconds - shown)
        }
        return summary
    }

    /// Valid ranges, sorted, with overlapping and touching ones merged (so no time is counted twice).
    static func merged(_ ranges: [CMTimeRange]) -> [CMTimeRange] {
        let valid = ranges.filter { $0.isValid && !$0.isIndefinite && $0.start.isNumeric && $0.duration.isNumeric && $0.duration.seconds > 0 }
            .sorted { CMTimeCompare($0.start, $1.start) < 0 }
        var out: [CMTimeRange] = []
        for range in valid {
            if let last = out.last, CMTimeCompare(range.start, last.end) <= 0 {
                out[out.count - 1] = CMTimeRange(start: last.start, end: CMTimeMaximum(last.end, range.end))
            } else {
                out.append(range)
            }
        }
        return out
    }

    /// Removes this recording's masks for this method (for example when the recording's content changed). Stops any
    /// `prepare` of this recording first (running or waiting; they end with `CancellationError`), runs on the
    /// recording's queue, and throws when a file could not be removed.
    public func removeAll() async throws {
        store.stopAll()
        let store = self.store
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            store.queue.async { continuation.resume(with: Result { try store.removeAll() }) }
        }
    }

    /// The last run's time per step (for the measuring tool).
    public var lastTimings: PersonMaskTimings { timings.withLock { $0 } }

    // MARK: Making

    /// Masks every picture shown during `ranges` whose file is not on disk (whole files of 30 pictures, so a little
    /// around the ranges too), then says how much is covered. Cancel the task to stop: a call still waiting for the
    /// queue ends at once; a running one stops between pictures and between files. Every file finished before that
    /// stays on disk; the half-made one is dropped (at most 30 pictures of work). `progress` is called on the
    /// recording's queue after each file (throttle it for the screen; do not wait for the queue from it).
    @discardableResult
    public func prepare(_ ranges: [CMTimeRange], progress: (@Sendable (PersonMaskProgress) -> Void)? = nil) async throws -> PersonMaskSummary {
        let stop = StopFlag()
        let call = QueuedCall<PersonMaskSummary>()
        store.register(stop)
        defer { store.unregister(stop) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<PersonMaskSummary, any Error>) in
                guard call.wait(continuation, stopped: stop.isSet) else { return }
                store.queue.async {
                    guard call.start(), !stop.isSet else { call.finish(.failure(CancellationError())); return }
                    call.finish(Result { try self.make(ranges, stop: stop, progress: progress) })
                }
            }
        } onCancel: {
            stop.set()
            call.cancelIfWaiting()
        }
    }

    /// The files the ranges need, in order.
    func neededFiles(_ ranges: [CMTimeRange]) -> [Int] {
        var files = Set<Int>()
        for range in Self.merged(ranges) {
            let numbers = list.numbers(overlapping: range)
            guard let first = numbers.first, let last = numbers.last else { continue }
            for k in store.file(of: first)...store.file(of: last) { files.insert(k) }
        }
        return files.sorted()
    }

    /// Missing files in runs: one decoding pass reads through up to two files that are already there rather than
    /// starting the decoder again.
    static func runs(_ missing: [Int]) -> [[Int]] {
        var runs: [[Int]] = []
        for k in missing {
            if let last = runs.last?.last, k - last <= 3 { runs[runs.count - 1].append(k) } else { runs.append([k]) }
        }
        return runs
    }

    private func make(_ ranges: [CMTimeRange], stop: StopFlag, progress: (@Sendable (PersonMaskProgress) -> Void)?) throws -> PersonMaskSummary {
        MaskQueue.assertOnQueue()
        let started = MaskClock.now
        var spent = PersonMaskTimings()
        defer {
            spent.total = MaskClock.since(started)
            timings.withLock { $0 = spent }
        }
        let files = neededFiles(ranges)
        let toDo = files.reduce(0) { $0 + store.pictures(inFile: $1).count }
        var done = 0
        var missing: [Int] = []
        for k in files {
            if stop.isSet { throw CancellationError() }
            if store.checked(k) != nil { done += store.pictures(inFile: k).count } else { missing.append(k) }
        }
        progress?(PersonMaskProgress(picturesDone: done, picturesToDo: toDo))
        for run in Self.runs(missing) {
            try makeRun(run, stop: stop, spent: &spent) { written in
                done += written
                progress?(PersonMaskProgress(picturesDone: done, picturesToDo: toDo))
            }
        }
        if stop.isSet { throw CancellationError() }
        // Everything asked for is on disk and readable, or this says which file is not.
        for k in files where store.checked(k) == nil {
            throw PersonMaskError.storage("\(store.url(k).lastPathComponent) is not on disk after making it")
        }
        if stop.isSet { throw CancellationError() }
        return summary(of: ranges)
    }

    /// Decodes and masks one run of missing files (plus each end's neighbour, for the median), writing every file as
    /// soon as its last picture is finished.
    private func makeRun(_ files: [Int], stop: StopFlag, spent: inout PersonMaskTimings, written: (Int) -> Void) throws {
        let list = self.list, store = self.store
        let making = Set(files)
        let first = store.pictures(inFile: files.first!).lowerBound
        let last = store.pictures(inFile: files.last!).upperBound - 1
        @Sendable func made(_ n: Int) -> Bool { n >= 0 && n < list.count && making.contains(store.file(of: n)) }
        // A picture is decoded for its own mask or as a made picture's neighbour (same edit, no gap between).
        @Sendable func wanted(_ n: Int) -> Bool { made(n) || (list.joined(n) && made(n + 1)) || (list.joined(n - 1) && made(n - 1)) }
        let from = list.joined(first - 1) ? first - 1 : first
        let to = list.joined(last) ? last + 1 : last
        let span = CMTimeRange(start: list.starts[from], end: list.ends[to])
        let preparer = FramePreparer(facts: facts, method: method)
        let lanes = (0..<visionLanes).map { VisionLane(queue: MaskQueue.lanes[$0], engine: MaskEngine(method: method, facts: facts)) }
        let finishers = (0..<visionLanes).map { VisionLane(queue: MaskQueue.finishLanes[$0], engine: MaskEngine(method: method, facts: facts)) }

        // Decoding (and turning upright) runs on its own queue, a few pictures ahead.
        let handoff = Handoff(capacity: 4)
        let producer = DispatchGroup()
        let producerTimes = ProducerTimes()
        let recording = self.recording
        producer.enter()
        store.decodeQueue.async {
            defer { producer.leave() }
            var latest = -1
            var t = MaskClock.now
            do {
                try recording.read(span, stop: stop) { decoded, time in
                    producerTimes.decode += MaskClock.since(t)
                    defer { t = MaskClock.now }
                    // The decoder also hands out a picture at the start of an empty edit: it belongs to no picture.
                    guard let n = list.number(startingAt: time), n >= from, n <= to else { return true }
                    guard n > latest else { throw PersonMaskError.cannotDecode("picture \(n) came twice or out of order") }
                    latest = n
                    guard wanted(n) else { return true }
                    let p = MaskClock.now
                    let picture = try preparer.upright(decoded)
                    producerTimes.prepare += MaskClock.since(p)
                    return handoff.put(.picture(n, picture))
                }
                handoff.put(.end(nil))
            } catch {
                handoff.put(.end(error))
            }
        }
        defer {
            handoff.close()
            producer.wait()
            spent.decode += producerTimes.decode; spent.prepare += producerTimes.prepare
        }

        var raws: [Int: RawJob] = [:]
        var finishing: [(n: Int, job: FinishJob)] = []
        var results: [Int: [MaskFile.Made]] = [:]
        var nextVision = 0, nextFinish = 0
        func nextWanted(after n: Int) -> Int? {
            var m = n + 1
            while m <= to { if wanted(m) { return m }; m += 1 }
            return nil
        }
        var expected = wanted(from) ? from : nextWanted(after: from)
        func schedule(_ p: Int) {
            let previous = list.joined(p - 1) ? raws[p - 1] : nil
            let next = list.joined(p) ? raws[p + 1] : nil
            precondition(raws[p] != nil && (previous != nil) == list.joined(p - 1) && (next != nil) == list.joined(p),
                         "a made picture without its neighbours")
            finishing.append((p, FinishJob(finishers[nextFinish], previous: previous, current: raws[p]!, next: next,
                                           smoothing: method.smoothing, stop: stop)))
            nextFinish = (nextFinish + 1) % finishers.count
        }
        func drain(keeping limit: Int) throws {
            while finishing.count > limit {
                let (p, job) = finishing.removeFirst()
                let result = try job.result(unless: stop)
                spent.vision += result.vision; spent.smoothing += result.smoothing; spent.upscale += result.upscale
                spent.store += result.pack; spent.frames += 1
                let k = store.file(of: p)
                results[k, default: []].append(result.made)
                if results[k]!.count == store.pictures(inFile: k).count {
                    // A file is written only when nobody asked to stop: a stopped run drops its half-made file.
                    if stop.isSet { throw CancellationError() }
                    let t = MaskClock.now
                    try store.write(k, results.removeValue(forKey: k)!)
                    spent.store += MaskClock.since(t)
                    written(store.pictures(inFile: k).count)
                }
            }
        }
        while true {
            guard let item = handoff.take(unless: stop) else { throw CancellationError() }
            guard case .picture(let n, let picture) = item else {
                if case .end(let error?) = item { throw error }
                break
            }
            // Every picture to mask comes, in order; one the decoder left out is an error, never a neighbour's mask.
            guard n == expected else {
                let missing = expected.map { "picture \($0) at \(list.starts[$0].seconds) s" } ?? "no picture"
                throw PersonMaskError.cannotDecode("\(missing) was not decoded (got picture \(n))")
            }
            expected = nextWanted(after: n)
            raws[n] = RawJob(lanes[nextVision], picture: picture, number: n, stop: stop)
            nextVision = (nextVision + 1) % lanes.count
            if made(n - 1), list.joined(n - 1) { schedule(n - 1) }
            if made(n), !list.joined(n) { schedule(n) }
            raws.removeValue(forKey: n - 2)
            try drain(keeping: 2 * lanes.count + 2)
        }
        if let expected {
            throw PersonMaskError.cannotDecode("picture \(expected) at \(list.starts[expected].seconds) s was not decoded")
        }
        try drain(keeping: 0)
        guard results.isEmpty else { throw PersonMaskError.cannotDecode("a file was left unfinished") }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

// MARK: The pipeline's parts

enum Decoded: @unchecked Sendable {
    case picture(Int, CVPixelBuffer)
    case end((any Error)?)
}

/// Decoded pictures from the decode queue to the recording's queue, a few at a time.
final class Handoff: @unchecked Sendable {
    private let condition = NSCondition()
    private var items: [Decoded] = []
    private var closed = false
    private let capacity: Int
    init(capacity: Int) { self.capacity = capacity }

    /// Waits for room; false once the taker has closed it.
    @discardableResult
    func put(_ item: Decoded) -> Bool {
        condition.lock(); defer { condition.unlock() }
        while items.count >= capacity && !closed { condition.wait() }
        guard !closed else { return false }
        items.append(item)
        condition.broadcast()
        return true
    }

    /// Waits for an item; nil once closed and empty, or as soon as `stop` is set.
    func take(unless stop: StopFlag) -> Decoded? {
        condition.lock(); defer { condition.unlock() }
        while items.isEmpty && !closed {
            if stop.isSet { return nil }
            condition.wait(until: Date(timeIntervalSinceNow: 0.005))
        }
        if stop.isSet { return nil }
        guard !items.isEmpty else { return nil }
        let item = items.removeFirst()
        condition.broadcast()
        return item
    }

    func close() {
        condition.lock(); closed = true; items.removeAll(); condition.broadcast(); condition.unlock()
    }
}

final class VisionLane: @unchecked Sendable {
    let queue: DispatchQueue
    let engine: MaskEngine
    init(queue: DispatchQueue, engine: MaskEngine) { self.queue = queue; self.engine = engine }
}

/// Vision's own answer for one picture, from a Vision lane. Vision lanes never wait on anything.
final class RawJob: @unchecked Sendable {
    private let finished = DispatchSemaphore(value: 0)
    private var value: Result<SmallMask, any Error>?
    private(set) var seconds = 0.0

    #if DEBUG
    /// For tests: Vision fails on this picture. Set only by a test before it starts the run, read when a job is made.
    nonisolated(unsafe) static var failingPictureForTesting: Int?
    #endif

    init(_ lane: VisionLane, picture: CVPixelBuffer, number: Int, stop: StopFlag) {
        nonisolated(unsafe) let picture = picture
        #if DEBUG
        let fails = RawJob.failingPictureForTesting == number
        #else
        let fails = false
        #endif
        lane.queue.async {
            let start = MaskClock.now
            autoreleasepool {
                // A cancelled job returns at once.
                self.value = stop.isSet ? .failure(CancellationError())
                    : fails ? .failure(PersonMaskError.vision("made to fail for a test"))
                    : Result { try lane.engine.find(picture, time: .invalid) }
            }
            self.seconds = MaskClock.since(start)
            self.finished.signal()
        }
    }

    func result() throws -> SmallMask {
        finished.wait()
        finished.signal()
        return try value!.get()
    }
}

/// One picture's finished mask, on a finishing lane: the median with its neighbours (when the method smooths and all
/// three have someone), scaled up, settled, packed and checked to unpack. A neighbour's failure is this picture's
/// failure: a mask is never made without the neighbour it should have had.
final class FinishJob: @unchecked Sendable {
    struct Result: Sendable {
        let made: MaskFile.Made
        let vision: Double
        let smoothing: Double
        let upscale: Double
        let pack: Double
    }

    private let finished = DispatchSemaphore(value: 0)
    private var value: Swift.Result<Result, any Error>?

    init(_ lane: VisionLane, previous: RawJob?, current: RawJob, next: RawJob?, smoothing: Bool, stop: StopFlag) {
        lane.queue.async { autoreleasepool {
            self.value = Swift.Result {
                if stop.isSet { throw CancellationError() }
                let small = try current.result()
                let before = try previous?.result(), after = try next?.result()
                if stop.isSet { throw CancellationError() }
                var t = MaskClock.now
                let smoothed = smoothing ? SmallMask.median(before, small, after) : small
                let smoothTime = MaskClock.since(t)
                t = MaskClock.now
                let mask = try lane.engine.finish(smoothed)
                let (people, coverage) = MaskEngine.settle(mask)
                let upscale = MaskClock.since(t)
                t = MaskClock.now
                guard let payload = MaskCodec.encode(mask), MaskCodec.unpacks(payload, to: mask) else {
                    throw PersonMaskError.storage("a mask did not pack")
                }
                return Result(made: MaskFile.Made(hasPerson: people, coverage: coverage, payload: payload), vision: current.seconds,
                              smoothing: smoothTime, upscale: upscale, pack: MaskClock.since(t))
            }
            self.finished.signal()
        } }
    }

    /// Gives up as soon as `stop` is set; the lane then finishes the picture on its own.
    func result(unless stop: StopFlag) throws -> Result {
        while finished.wait(timeout: .now() + .milliseconds(5)) == .timedOut {
            if stop.isSet { throw CancellationError() }
        }
        finished.signal()
        return try value!.get()
    }
}

/// Written by the decode queue only, read after it has finished.
final class ProducerTimes: @unchecked Sendable {
    var decode = 0.0
    var prepare = 0.0
}

final class StopFlag: Sendable {
    private let value = Atomic(false)
    func set() { value.store(true, ordering: .relaxed) }
    var isSet: Bool { value.load(ordering: .relaxed) }
}

/// One `prepare` call's continuation, resumed exactly once: by a cancel while the call still waits for the queue,
/// or by the queue when the call has run.
final class QueuedCall<Value: Sendable>: @unchecked Sendable {
    private enum State { case new, waiting(CheckedContinuation<Value, any Error>), running(CheckedContinuation<Value, any Error>), done }
    private let state = Mutex<State>(.new)

    /// Takes the continuation; false (and resumed with a cancellation) when the call was stopped already.
    func wait(_ continuation: CheckedContinuation<Value, any Error>, stopped: Bool) -> Bool {
        let resumeNow: Bool = state.withLock { s in
            guard case .new = s else { return true }
            if stopped { s = .done; return true }
            s = .waiting(continuation)
            return false
        }
        if resumeNow { continuation.resume(throwing: CancellationError()) }
        return !resumeNow
    }

    /// The queue starts the call; false when it was cancelled while waiting (already resumed).
    func start() -> Bool {
        state.withLock { s in
            guard case .waiting(let c) = s else { return false }
            s = .running(c)
            return true
        }
    }

    func finish(_ result: Swift.Result<Value, any Error>) {
        let continuation: CheckedContinuation<Value, any Error>? = state.withLock { s in
            switch s {
            case .running(let c), .waiting(let c): s = .done; return c
            default: return nil
            }
        }
        continuation?.resume(with: result)
    }

    func cancelIfWaiting() {
        let continuation: CheckedContinuation<Value, any Error>? = state.withLock { s in
            switch s {
            case .waiting(let c): s = .done; return c
            case .new: s = .done; return nil
            default: return nil
            }
        }
        continuation?.resume(throwing: CancellationError())
    }
}

/// Mask buffers for `mask(at:)`; Core Video pools are thread-safe.
final class BufferPool: @unchecked Sendable {
    private let pool: CVPixelBufferPool?
    init(width: Int, height: Int) {
        var pool: CVPixelBufferPool?
        let attributes: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_OneComponent8,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true]
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        self.pool = pool
    }
    func make() -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        if let pool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) }
        return buffer
    }
}

/// Seconds on the uptime clock, for the timings (not Swift's `Clock`).
enum MaskClock {
    static var now: UInt64 { DispatchTime.now().uptimeNanoseconds }
    static func since(_ start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9 }
}
