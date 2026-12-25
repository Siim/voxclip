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

    private func record(savedAt: Date) -> RewriteSavedProposal {
        RewriteSavedProposal(projectId: "p1", scope: "clip:c1", inputs: "x", instruction: "", changes: [], kept: [], pricedAnyway: [],
            voiceRecordID: nil, patchTakes: 1, patchUSD: 0.42, patchRequests: [], wholeClip: nil, savedAt: savedAt)
    }

    /// A record that can't be used (60 days unused, damaged, of another schema; a draft damaged or of another schema)
    /// reads as nothing, and its file stays exactly as it was (review 3b): no read and no launch sweep removes a record,
    /// so none can take one written meanwhile, by this copy of the app or another. The sweep takes only temporary files
    /// left an hour ago or more.
    @Test func aRecordThatCannotBeUsedReadsAsNothingAndStays() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-ignored-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var otherSchema = try #require(JSONSerialization.jsonObject(with: RewriteSavedProposalStore.encode(record(savedAt: now))) as? [String: Any])
        otherSchema["schema"] = "voxclip-rewrite-proposal/0"
        let kinds: [(String, Data)] = [
            ("expired", try RewriteSavedProposalStore.encode(record(savedAt: now.addingTimeInterval(-61 * 86_400)))),
            ("damaged", Data("{".utf8)),
            ("another schema", try JSONSerialization.data(withJSONObject: otherSchema)),
        ]
        var files: [(name: String, url: URL, data: Data)] = []
        for (index, (kind, data)) in kinds.enumerated() {
            let paid = try #require(RewriteSavedProposalStore.url(paidRoot: root, projectId: "p1", scope: "clip:c\(index)"))
            try RewriteSavedProposalStore.write(data, to: paid)
            files.append(("paid, \(kind)", paid, data))
            // A draft has no lifetime: only a damaged one or one of another schema can't be used.
            guard kind != "expired" else { continue }
            let draft = try #require(RewriteSavedProposalStore.url(paidRoot: root, projectId: "p1", scope: "clip:c\(index)", draft: true))
            try RewriteSavedProposalStore.write(data, to: draft)
            files.append(("draft, \(kind)", draft, data))
        }
        let folder = files[0].url.deletingLastPathComponent()
        let crashed = folder.appendingPathComponent(".x.json.crashed.partial"), writing = folder.appendingPathComponent(".x.json.writing.partial")
        try Data([1]).write(to: crashed); try Data([1]).write(to: writing)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-2 * 3_600)], ofItemAtPath: crashed.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-600)], ofItemAtPath: writing.path)

        for file in files { #expect(RewriteSavedProposalStore.load(file.url, now: now) == nil, "\(file.name) reads as nothing") }
        #expect(RewriteSavedProposalStore.draftNotices(paidRoot: root, projectId: "p1").isEmpty, "no draft is offered")
        #expect(RewriteSavedProposalStore.sweepStale(paidRoot: root, now: now) == 1, "the sweep takes only the old temporary file")
        for file in files { #expect((try? Data(contentsOf: file.url)) == file.data, "\(file.name) stays as it was") }
        #expect(!FileManager.default.fileExists(atPath: crashed.path) && FileManager.default.fileExists(atPath: writing.path))
    }
}
