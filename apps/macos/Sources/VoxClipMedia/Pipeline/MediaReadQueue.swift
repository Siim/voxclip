import AVFoundation
import Dispatch

/// Where every AVAssetReader pull runs. `copyNextSampleBuffer` is synchronous: it blocks its thread until the reader
/// hands a buffer back, and the reader's own work that delivers it needs a free Swift concurrency thread. The async
/// `outputProvider(for:)` `next()` calls `copyNextSampleBuffer` on whatever thread awaits it. So a pull from a task holds a
/// cooperative thread, and once every cooperative thread holds one (three on a 3-core CI runner) no reader gets its buffer
/// and the process stops for good.
/// - CI 42828823833 (2026-11-10): all three cooperative threads of the Media test process sat in `copyNextSampleBuffer`,
///   two from `MP4CoverEmbedTests.samples` and one from `FalShapedResult.writeAAC24k`'s `provider.next()`.
/// - Locally (14 cores), 13 readers on the pool finish and 14 never do; the same 14 through this queue take 0.3 s.
/// A one-thread pool (`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`) does NOT reproduce it: a lone reader there finishes, since
/// the work it waits on runs at another QoS. Same family as `VisionQueue`.
/// `MediaReadQueueTests` fails when `copyNextSampleBuffer` or a provider's `next()` appears anywhere else.
package enum MediaReadQueue {
    package static let queue = DispatchQueue(label: "voxclip.media.read", qos: .userInitiated, attributes: .concurrent)

    /// A synchronous reader loop (`copyNext`) on `queue`, off the cooperative pool and the main thread. `work` gets everything it reads
    /// handed over (`sending`): the caller doesn't touch the reader, asset or track while it runs, and gets the result back
    /// on its own executor.
    package static func run<Result>(_ work: sending @escaping () throws -> sending Result) async throws -> sending Result {
        let job = Handoff(work)
        let done = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Handoff<Result>, any Error>) in
            queue.async { continuation.resume(with: Swift.Result { Handoff(try job.value()) }) }
        }
        return done.value
    }

    /// `run` that a Stop leaves at once (doc/spec/music.md §9.2): `work` gets a flag to check between two pulls and cancels
    /// its own reader there, on `queue`; Stop itself only sets the flag and never touches the reader. When the calling task
    /// is cancelled the caller gets `CancellationError` straight away, once, and what `work` returns later is dropped.
    /// `whenDone` runs on `queue` when the work is over (at once when Stop came before it started).
    package static func runStoppable<Result>(_ work: sending @escaping (MediaReadStop) throws -> sending Result,
                                             whenDone: @escaping @Sendable () -> Void = {}) async throws -> sending Result {
        let stop = MediaReadStop()
        let job = Handoff(work)
        let answer = StoppableAnswer<Handoff<Result>>()
        let done = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Handoff<Result>, any Error>) in
                guard answer.wait(continuation) else { whenDone(); return }
                queue.async {
                    answer.give(Swift.Result { Handoff(try job.value(stop)) })
                    whenDone()
                }
            }
        } onCancel: {
            stop.set()
            answer.give(.failure(CancellationError()))
        }
        return done.value
    }

    /// The next buffer of a synchronous reader loop; call it only inside `run`. A debug build (every test run) stops at once
    /// when it runs anywhere but `queue`, so a new loop fails its test instead of hanging the 3-core runner now and then.
    package static func copyNext(_ output: AVAssetReaderOutput) -> CMSampleBuffer? {
        #if DEBUG
        dispatchPrecondition(condition: .onQueue(queue))
        #endif
        return output.copyNextSampleBuffer()
    }

    /// One pull from an async output provider, with `queue` as the task's preferred executor, so the provider's
    /// synchronous `copyNextSampleBuffer` runs there instead of on the caller's cooperative thread.
    package static func next(_ provider: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>) async throws -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent>? {
        try await withTaskExecutorPreference(queue) {
            try await provider.next()
        }
    }

    /// Frames a `run` loop decoded, handed back to the caller. The compiler can't tell they are free of the reader (they
    /// come from its buffers), but the loop's reader is gone when `run` returns, so nothing else touches them.
    package struct DecodedFrames: @unchecked Sendable {
        package let buffers: [CVPixelBuffer]
        package init(_ buffers: [CVPixelBuffer]) { self.buffers = buffers }
    }

    /// What crosses to `queue` and back; `run`'s `sending` contract is what makes it safe.
    private struct Handoff<Value>: @unchecked Sendable {
        let value: Value
        init(_ value: consuming Value) { self.value = value }
    }
}

/// Stop for a `MediaReadQueue.runStoppable` job: set from any thread, read by the job between two pulls.
package final class MediaReadStop: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    package var isStopped: Bool { lock.withLock { stopped } }
    func set() { lock.withLock { stopped = true } }
}

/// The one answer a `runStoppable` caller gets: whichever of Stop and the job's result comes first; the other is dropped.
private final class StoppableAnswer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?
    private var given: Result<Value, any Error>?

    /// False when the answer came first (a Stop before the job started); `continuation` has it then.
    func wait(_ continuation: CheckedContinuation<Value, any Error>) -> Bool {
        lock.lock()
        if let given {
            lock.unlock()
            continuation.resume(with: given)
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func give(_ result: Result<Value, any Error>) {
        lock.lock()
        guard given == nil else { lock.unlock(); return }
        given = result
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(with: result)
    }
}
