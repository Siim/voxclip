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

    /// A removal never runs while a write is renaming a record into place (it holds `replacing`): the removal is skipped,
    /// not waited for, so a reader inside a writer's critical section can't deadlock, and the next read removes it.
    @Test func aRemovalSkipsWhileAWriteIsReplacingTheRecord() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-replacing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try #require(RewriteSavedProposalStore.url(paidRoot: root, projectId: "p1", scope: "clip:c1"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try RewriteSavedProposalStore.write(RewriteSavedProposalStore.encode(record(savedAt: now.addingTimeInterval(-61 * 86_400))), to: url)
        let duringWrite = RewriteSavedProposalStore.replacing.withLock { _ in RewriteSavedProposalStore.load(url, now: now) }
        #expect(duringWrite == nil)
        #expect(FileManager.default.fileExists(atPath: url.path), "nothing is removed while a write is replacing the record")
        #expect(RewriteSavedProposalStore.load(url, now: now) == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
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
