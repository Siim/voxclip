import Darwin
import Foundation
import Synchronization
import Testing
@testable import VoxClipCore

/// The first save into a new Voice Lab folder creates its lock files, and several paid takes can arrive together.
@Suite struct VoiceLabPaidRootLockTests {
    /// macOS answers ENOENT to some of several writers creating one file at the same moment (hosted runs 42502992046 and
    /// 51801680584; about one in five in a tight loop). Every writer must still get the lock file.
    @Test(.timeLimit(.minutes(5))) func everyWriterGetsALockFileThatIsJustBeingCreated() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-lock-race-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: base) }
        let refused = Mutex<[Int32]>([])
        for round in 0..<200 {
            let folder = base.appendingPathComponent("\(round)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let arrived = Atomic(0)
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                let root = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                guard root >= 0 else { Issue.record("could not open the folder: \(errno)"); return }
                // Start together, but never wait for a thread that a small machine has not started yet.
                arrived.add(1, ordering: .relaxed)
                let start = ContinuousClock.now
                while arrived.load(ordering: .relaxed) < 8, start.duration(to: .now) < .milliseconds(2) {}
                let lock = VoiceLabPaidRoot.openLock(".asset-write.lock", in: root)
                if lock < 0 { let reason = errno; refused.withLock { $0.append(reason) } } else { Darwin.close(lock) }
                Darwin.close(root)
            }
        }
        #expect(refused.withLock { $0 } == [])
    }

    @Test func aDeletedRootStillFails() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-lock-gone-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let root = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(root >= 0)
        defer { Darwin.close(root) }
        try FileManager.default.removeItem(at: folder)
        #expect(VoiceLabPaidRoot.openLock(".asset-write.lock", in: root) == -1)
    }

    @Test func aLinkInPlaceOfTheLockFileIsRefused() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-lock-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("lock"), withDestinationURL: folder.appendingPathComponent("other"))
        let root = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(root >= 0)
        defer { Darwin.close(root) }
        #expect(VoiceLabPaidRoot.openLock("lock", in: root) == -1)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("other").path))
    }
}
