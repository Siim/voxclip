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
}
