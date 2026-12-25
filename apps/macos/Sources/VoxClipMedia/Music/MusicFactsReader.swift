@preconcurrency import AVFoundation
import CryptoKit
import Darwin
import Foundation
import VoxClipCore

/// Measures a music file (doc/spec/music.md §9.1): decodes it at 48 kHz stereo Float32, as `MusicBedRenderer` reads tracks,
/// and streams every buffer into `MusicFeatureAccumulator`, so memory holds one decode buffer and the 10 ms features,
/// never the track. The caller names the file by its digest (the app's immutable asset copy); the digest is checked before
/// decoding and again after, so the facts are of exactly that file. A decoder error gives no facts. A PCM file holding
/// less audio than its header promises, read to its end, gives facts with `cutOff` set.
///
/// Stop: every read runs on `MediaReadQueue`, which owns its file and its AVAssetReader. Stop only sets a flag; the job
/// cancels its own reader between two pulls. The caller gets `CancellationError` at once and the job's late result is
/// dropped. Only regular files are read, checked on the opened descriptor, opened so that nothing waits (`O_NONBLOCK`).
/// At most two files are measured at the same time.
package enum MusicFactsReader {
    package static let rate = MusicBedLayout.rate

    package struct Measured: Sendable {
        package let features: MusicFeatures
        package let cutOff: MusicFacts.CutOff?
        /// What AVFoundation says the length is.
        package let declaredSeconds: Double?
    }

    /// The facts of a track the app holds: kept ones when they can be used and the file is still the one the project
    /// names (checked with the same stoppable digest pass, in a measuring slot), else measured from the asset's file and
    /// kept beside it (`MusicFactsStore`). A missing or changed file is refused either way.
    package static func facts(for asset: MusicAsset, in locations: DataLocations) async throws -> MusicFacts {
        let url = MusicRenderInput.url(for: asset, dataRoot: locations.root)
        if let kept = MusicFactsStore.kept(for: asset, in: locations) {
            let lease = try await slot(for: url, sha256: asset.sha256)
            defer { lease.end() }
            _ = try await check(url, sha256: asset.sha256, lease: lease)
            return kept
        }
        let facts = try await facts(of: url, sha256: asset.sha256)
        try MusicFactsStore.keep(facts, for: asset, in: locations)
        return facts
    }

    package static func facts(of url: URL, sha256: String) async throws -> MusicFacts {
        let measured = try await features(of: url, sha256: sha256)
        try Task.checkCancellation()
        return try MusicFactsAnalyzer.analyze(measured.features, sha256: sha256, cutOff: measured.cutOff)
    }

    /// Throws `MusicFactsError` (`notTheGivenFile`, `tooLong`, `unreadable`, `invalidFormat`) or `CancellationError`.
    package static func features(of url: URL, sha256: String) async throws -> Measured {
        let lease = try await slot(for: url, sha256: sha256)
        defer { lease.end() }
        let before = try await check(url, sha256: sha256, lease: lease)
        let asset = AVURLAsset(url: url)
        let tracks: [AVAssetTrack]
        do { tracks = try await asset.loadTracks(withMediaType: .audio) } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw MusicFactsError.unreadable(error.localizedDescription)
        }
        guard let track = tracks.first else { throw MusicFactsError.unreadable("no audio track") }
        let range = try? await track.load(.timeRange)
        try Task.checkCancellation()
        let declared = range.map { $0.end.seconds }.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        if let declared, declared > ProjectMusic.maximumDuration { throw MusicFactsError.tooLong(seconds: declared) }
        lease.begin()
        let features = try await MediaReadQueue.runStoppable({ stop in
            try decode(asset: asset, track: track, declared: declared, stop: stop)
        }, whenDone: { lease.end() })
        try Task.checkCancellation()
        guard features.sampleFrames > 0 else { throw MusicFactsError.unreadable("the file holds no audio") }
        _ = try await check(url, sha256: sha256, lease: lease)
        var cutOff: MusicFacts.CutOff?
        switch before.header {
        case .cutOff(let promised, _):
            cutOff = MusicFacts.CutOff(promisedSeconds: promised, heldSeconds: features.durationSeconds)
        case .complete:
            break
        case .unknown:
            if let declared, features.durationSeconds < declared - 0.25 {
                cutOff = MusicFacts.CutOff(promisedSeconds: declared, heldSeconds: features.durationSeconds)
            }
        }
        return Measured(features: features, cutOff: cutOff, declaredSeconds: declared)
    }

    struct Checked: Sendable {
        let digest: String
        let header: ContainerLength.Status
    }

    /// A measuring slot for the file `sha256` names, after the two are checked; the caller ends it.
    static func slot(for url: URL, sha256: String) async throws -> MusicFactsSlots.Lease {
        guard MusicFacts.isDigest(sha256) else { throw MusicFactsError.invalidFormat("the digest is not 64 lowercase hex digits") }
        guard url.isFileURL else { throw MusicFactsError.unreadable("not a local file") }
        try Task.checkCancellation()
        return try await MusicFactsSlots.shared.lease()
    }

    /// One digest pass, with the header's promise, on the read queue: the file must be the one `sha256` names.
    static func check(_ url: URL, sha256: String, lease: MusicFactsSlots.Lease) async throws -> Checked {
        lease.begin()
        let checked = try await MediaReadQueue.runStoppable({ stop in try check(url, stop: stop) }, whenDone: { lease.end() })
        guard checked.digest == sha256 else { throw MusicFactsError.notTheGivenFile }
        return checked
    }

    /// SHA-256 of a regular file in 1 MiB reads, stopping between two reads; the header read from the same descriptor.
    static func check(_ url: URL, stop: MediaReadStop) throws -> Checked {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in path.map { open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) } ?? -1 }
        guard descriptor >= 0 else { throw MusicFactsError.unreadable("the file cannot be opened") }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw MusicFactsError.unreadable("the file cannot be read") }
        guard status.st_mode & S_IFMT == S_IFREG else { throw MusicFactsError.unreadable("not a regular file") }
        let size = UInt64(max(0, status.st_size))
        let header = ContainerLength.check(size: size) { offset, count in
            var bytes = [UInt8](repeating: 0, count: count)
            let read = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, count, off_t(offset)) }
            return read == count ? bytes : nil
        }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            if stop.isStopped { throw CancellationError() }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw MusicFactsError.unreadable("the file cannot be read (\(errno))")
            }
            if count == 0 { break }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
        }
        return Checked(digest: hasher.finalize().map { String(format: "%02x", $0) }.joined(), header: header)
    }

    /// Frames copied out of a decoded buffer at a time, into one scratch buffer.
    static let sliceFrames = 8_192

    /// The synchronous reader loop; runs on `MediaReadQueue` and owns its reader: a Stop is seen between two pulls and
    /// the reader is cancelled here, on this thread.
    static func decode(asset: AVURLAsset, track: AVAssetTrack, declared: Double?, stop: MediaReadStop) throws -> MusicFeatures {
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw MusicFactsError.unreadable(error.localizedDescription) }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: MediaSupport.pcm(rate: rate, channels: 2))
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw MusicFactsError.unreadable("the audio cannot be decoded") }
        reader.add(output)
        var accumulator = try MusicFeatureAccumulator(sampleRate: rate, channels: 2, expectedSeconds: declared)
        if stop.isStopped { throw CancellationError() }
        guard reader.startReading() else {
            throw MusicFactsError.unreadable(reader.error?.localizedDescription ?? "the reader did not start")
        }
        var scratch = [Float](repeating: 0, count: 2 * sliceFrames)
        do {
            while true {
                if stop.isStopped { throw CancellationError() }
                guard let sample = MediaReadQueue.copyNext(output) else { break }
                if stop.isStopped { throw CancellationError() }
                let frames = CMSampleBufferGetNumSamples(sample)
                guard frames > 0 else { continue }
                guard let block = CMSampleBufferGetDataBuffer(sample) else { throw MusicFactsError.unreadable("a decoded buffer holds no audio data") }
                let bytes = CMBlockBufferGetDataLength(block)
                guard bytes == frames * 2 * MemoryLayout<Float>.size else {
                    throw MusicFactsError.unreadable("a decoded buffer is not whole stereo frames (\(bytes) bytes for \(frames) frames)")
                }
                guard frames <= accumulator.maximumFrames - accumulator.framesRead else {
                    throw MusicFactsError.tooLong(seconds: Double(accumulator.framesRead + frames) / rate)
                }
                var offset = 0
                while offset < bytes {
                    let length = min(scratch.count * MemoryLayout<Float>.size, bytes - offset)
                    let status = scratch.withUnsafeMutableBytes {
                        CMBlockBufferCopyDataBytes(block, atOffset: offset, dataLength: length, destination: $0.baseAddress!)
                    }
                    guard status == noErr else { throw MusicFactsError.unreadable("cannot copy decoded audio (\(status))") }
                    try scratch.withUnsafeBufferPointer { try accumulator.append(UnsafeBufferPointer(rebasing: $0[0..<(length / MemoryLayout<Float>.size)])) }
                    offset += length
                }
            }
        } catch {
            reader.cancelReading()
            throw error
        }
        switch reader.status {
        case .completed:
            return accumulator.finish()
        case .failed:
            throw MusicFactsError.unreadable("decoding failed after \(String(format: "%.1f", accumulator.secondsRead)) s: \(reader.error?.localizedDescription ?? "no reason given")")
        default:
            throw MusicFactsError.unreadable("decoding did not finish")
        }
    }
}

/// At most `count` files measured at the same time. A file holds its slot until its last read job has ended, even when
/// its caller was stopped and left before; a Stop while waiting for a slot leaves the line at once.
package actor MusicFactsSlots {
    package static let shared = MusicFactsSlots(count: 2)

    private var free: Int
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
    /// The most slots that were held at once, for tests.
    private(set) var mostHeld = 0
    private let count: Int

    init(count: Int) { self.count = count; free = count }

    /// Slots held now, and callers waiting for one.
    var held: Int { count - free }
    var waitingCount: Int { waiting.count }

    /// A slot, held by the caller (one `end`) and by each read job it starts (`begin`, then `end` when the job is over).
    package func lease() async throws -> Lease {
        if free > 0 {
            free -= 1
        } else {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) } else { waiting.append((id, continuation)) }
                }
            } onCancel: {
                Task { await self.leave(id) }
            }
        }
        mostHeld = max(mostHeld, count - free)
        return Lease(slots: self)
    }

    private func leave(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    fileprivate func release() {
        if waiting.isEmpty { free += 1 } else { waiting.removeFirst().continuation.resume() }
    }

    package final class Lease: @unchecked Sendable {
        private let lock = NSLock()
        private var holders = 1
        private let slots: MusicFactsSlots

        fileprivate init(slots: MusicFactsSlots) { self.slots = slots }

        package func begin() { lock.withLock { holders += 1 } }

        package func end() {
            let last = lock.withLock { holders -= 1; return holders == 0 }
            if last { Task { await slots.release() } }
        }
    }
}
