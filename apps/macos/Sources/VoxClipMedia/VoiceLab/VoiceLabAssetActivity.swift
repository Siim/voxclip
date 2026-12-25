import Darwin
import Foundation
import VoxClipCore

public final class VoiceLabAssetActivity: Sendable {
    private let descriptor: Int32
    public init(paidRoot: URL) throws {
        let root = try VoiceLabPaidRoot.open(paidRoot)
        defer { close(root) }
        // Kept only once it is locked: `deinit` closes the property, also after a throw, and must not close it a second time.
        let opened = try Self.open(root)
        while flock(opened, LOCK_SH) != 0 {
            guard errno == EINTR else { close(opened); throw VoiceLabAssetStoreError.unwritable("asset activity") }
        }
        descriptor = opened
    }
    deinit { close(descriptor) }
    static func exclusive(_ root: Int32) throws -> Int32? {
        let descriptor = try open(root)
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(descriptor)
            if busy { return nil }
            throw VoiceLabAssetStoreError.unwritable("asset activity")
        }
        return descriptor
    }
    private static func open(_ root: Int32) throws -> Int32 {
        let descriptor = VoiceLabPaidRoot.openLock(".asset-activity.lock", in: root)
        guard descriptor >= 0 else { throw VoiceLabAssetStoreError.unwritable("asset activity") }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
            close(descriptor); throw VoiceLabAssetStoreError.unsafePath("asset activity")
        }
        return descriptor
    }
}
