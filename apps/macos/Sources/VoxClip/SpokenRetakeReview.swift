import SwiftUI
import VoxClipCore

extension EditorModel {
    func applyImportedSpokenRetakes() {
        var next = project
        let cutWordIds = Set(next.edits.cutWordIds)
        let proposal = SpokenEditCommands.propose(words: next.transcript?.words ?? [], alreadyCut: cutWordIds)
        guard !proposal.cutWordIds.isEmpty else { return }
        next.edits.cutWordIds = cutWordIds.union(proposal.cutWordIds).sorted()
        replace(next, name: "Cut spoken retakes")
        if !claudeModeOn { spokenRetakeReview = proposal }
    }

    var spokenRetakeUndoReason: String? {
        guard let review = spokenRetakeReview else { return nil }
        if !capabilities.edit { return "The transcript isn’t editable right now." }
        if review.cutWordIds.isDisjoint(with: project.edits.cutWordIds) { return "These cuts have already been undone." }
        return nil
    }

    func keepSpokenRetakes() { spokenRetakeReview = nil }

    func undoSpokenRetakes() {
        guard let review = spokenRetakeReview, spokenRetakeUndoReason == nil else { return }
        var next = project
        next.edits.cutWordIds.removeAll { review.cutWordIds.contains($0) }
        replace(next, name: "Undo spoken retake cuts")
        spokenRetakeReview = nil
    }
}

@MainActor struct SpokenRetakeReviewRow: View {
    let model: EditorModel
    let review: SpokenEditCommands.Proposal

    var body: some View {
        let count = review.commandCount
        let reason = model.spokenRetakeUndoReason
        HStack(spacing: VCTokens.spacing3) {
            Text(count == 1 ? "Cut 1 spoken “cut this” retake" : "Cut \(count) spoken “cut this” retakes")
            Spacer()
            Button("Keep", action: model.keepSpokenRetakes).buttonStyle(.borderedProminent)
            Button("Undo", action: model.undoSpokenRetakes)
                .disabled(reason != nil).help(reason ?? "").accessibilityHint(reason ?? "")
        }
        .controlSize(.small)
        .font(VCType.small.font())
        .padding(.horizontal, VCTokens.spacingPanePaddingMacos)
        .padding(.vertical, VCTokens.spacing2)
    }
}
