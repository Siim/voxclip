import Foundation
import Testing
@testable import VoxClip

@MainActor struct RewriteSavedProposalTests {
    @Test func anUnpaidDraftIsInvisibleToOlderPaidProposalSweeps() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-draft-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paidURL = try #require(RewriteSavedProposalStore.url(paidRoot: root, projectId: "p1", scope: "clip:c1"))
        let draftURL = try #require(RewriteSavedProposalStore.url(paidRoot: root, projectId: "p1", scope: "clip:c1", draft: true))
        let saved = RewriteSavedProposal(projectId: "p1", scope: "clip:c1", inputs: "x", instruction: "", changes: [], kept: [], pricedAnyway: [],
            voiceRecordID: nil, patchTakes: 0, patchUSD: 0, patchRequests: [], wholeClip: nil, savedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try RewriteSavedProposalStore.write(RewriteSavedProposalStore.encode(saved), to: draftURL)
        let olderSweepCandidates = try FileManager.default.contentsOfDirectory(atPath: draftURL.deletingLastPathComponent().path)
            .filter { $0.hasSuffix(".json") }
        let later = saved.savedAt.addingTimeInterval(61 * 86_400)
        #expect(olderSweepCandidates.isEmpty && paidURL.lastPathComponent.hasSuffix(".json") && RewriteSavedProposalStore.load(draftURL, now: later) == saved)
    }

    private func record(savedAt: Date, usd: Decimal = 0) -> RewriteSavedProposal {
        RewriteSavedProposal(projectId: "p1", scope: "clip:c1", inputs: "x", instruction: "", changes: [], kept: [], pricedAnyway: [],
            voiceRecordID: nil, patchTakes: 1, patchUSD: usd, patchRequests: [], wholeClip: nil, savedAt: savedAt)
    }

    /// A record read as too old, of another schema or damaged is removed only if it is still the file that was read: a
    /// newer record written to the same path between the read and the removal (a saved Rewrite holding paid work) stays.
    @Test(arguments: ["old", "damaged"]) func aRemovalNeverTakesARecordWrittenAfterTheRead(_ kind: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-reread-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try #require(RewriteSavedProposalStore.url(paidRoot: root, projectId: "p1", scope: "clip:c1"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stale = kind == "old" ? try RewriteSavedProposalStore.encode(record(savedAt: now.addingTimeInterval(-61 * 86_400))) : Data("{".utf8)
        try RewriteSavedProposalStore.write(stale, to: url)
        let fresh = record(savedAt: now, usd: 0.42)
        var reads = 0
        #expect(RewriteSavedProposalStore.load(url, now: now, afterReading: { read in
            reads += 1
            try? RewriteSavedProposalStore.write(RewriteSavedProposalStore.encode(fresh), to: read)
        }) == nil)
        #expect(reads == 1)
        #expect(RewriteSavedProposalStore.load(url, now: now) == fresh, "the record written after the read is kept")
        // With nothing written in between, the stale record still goes.
        try RewriteSavedProposalStore.write(stale, to: url)
        #expect(RewriteSavedProposalStore.load(url, now: now) == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    /// The lock every copy of the app on this data folder shares, opened as another copy would open it.
    private func otherCopysLock(_ root: URL) throws -> Int32 {
        let descriptor = open(root.appendingPathComponent(".rewrite-records.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(descriptor >= 0)
        return descriptor
    }

    /// Whether another copy of the app could take the records lock right now.
    private func anotherCopyCouldLock(_ root: URL) -> Bool {
        let descriptor = open(root.appendingPathComponent(".rewrite-records.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { Issue.record("the lock file can't be opened"); return true }
        defer { close(descriptor) }
        return flock(descriptor, LOCK_EX | LOCK_NB) == 0
    }

    /// A removal never runs while a write is renaming a record into place, in this copy of the app or another: both take
    /// one lock file in the Voice Lab folder. While another copy holds it the removal is skipped, not waited for, so a
    /// reader inside a writer's critical section can't deadlock, and the next read removes the record.
    @Test func aRemovalSkipsWhileAnotherCopyHoldsTheLock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-replacing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try #require(RewriteSavedProposalStore.url(paidRoot: root, projectId: "p1", scope: "clip:c1"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try RewriteSavedProposalStore.write(RewriteSavedProposalStore.encode(record(savedAt: now.addingTimeInterval(-61 * 86_400))), to: url)
        let other = try otherCopysLock(root)
        try #require(flock(other, LOCK_EX) == 0)
        #expect(RewriteSavedProposalStore.load(url, now: now) == nil)
        #expect(FileManager.default.fileExists(atPath: url.path), "nothing is removed while another copy holds the lock")
        close(other)
        #expect(RewriteSavedProposalStore.load(url, now: now) == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    /// From its identity check to its unlink a removal holds the shared lock, so another copy's write can't rename a new
    /// record into place in between; a write holds it around its rename.
    @Test func aRemovalAndAWriteHoldTheSharedLock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-records-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try #require(RewriteSavedProposalStore.url(paidRoot: root, projectId: "p1", scope: "clip:c1"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var renames = 0
        try RewriteSavedProposalStore.write(RewriteSavedProposalStore.encode(record(savedAt: now.addingTimeInterval(-61 * 86_400))), to: url,
                                            whileRenaming: { renames += 1; #expect(!anotherCopyCouldLock(root), "a write renames under the lock") })
        #expect(renames == 1)
        var removals = 0, lockedWhileRemoving = false
        let loaded = RewriteSavedProposalStore.load(url, now: now, whileRemoving: { _ in
            removals += 1
            lockedWhileRemoving = !anotherCopyCouldLock(root)
        })
        #expect(loaded == nil)
        #expect(lockedWhileRemoving, "a removal holds the lock from its check to its unlink")
        #expect(removals == 1 && !FileManager.default.fileExists(atPath: url.path))
        #expect(anotherCopyCouldLock(root), "both let go")
    }

    /// When the lock can't be made (here a folder stands in its place), a write still goes ahead, as before the lock, and
    /// nothing is removed: a write is never lost over a lock.
    @Test func withoutTheLockAWriteGoesAheadAndNothingIsRemoved() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-no-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try #require(RewriteSavedProposalStore.url(paidRoot: root, projectId: "p1", scope: "clip:c1"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".rewrite-records.lock"), withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let fresh = record(savedAt: now, usd: 0.42)
        try RewriteSavedProposalStore.write(RewriteSavedProposalStore.encode(fresh), to: url)
        #expect(RewriteSavedProposalStore.load(url, now: now) == fresh)
        try RewriteSavedProposalStore.write(RewriteSavedProposalStore.encode(record(savedAt: now.addingTimeInterval(-61 * 86_400))), to: url)
        #expect(RewriteSavedProposalStore.load(url, now: now) == nil)
        #expect(FileManager.default.fileExists(atPath: url.path), "a removal without the lock is skipped")
    }

    /// The launch sweep removes through the same check, so a Rewrite saved while it runs survives it.
    @Test func theLaunchSweepKeepsARecordWrittenWhileItRuns() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-sweep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try #require(RewriteSavedProposalStore.url(paidRoot: root, projectId: "p1", scope: "clip:c1"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try RewriteSavedProposalStore.write(RewriteSavedProposalStore.encode(record(savedAt: now.addingTimeInterval(-61 * 86_400))), to: url)
        let fresh = record(savedAt: now, usd: 0.42)
        let removed = RewriteSavedProposalStore.sweepStale(paidRoot: root, now: now, afterReading: { read in
            try? RewriteSavedProposalStore.write(RewriteSavedProposalStore.encode(fresh), to: read)
        })
        #expect(removed == 0)
        #expect(RewriteSavedProposalStore.load(url, now: now) == fresh)
    }
}
