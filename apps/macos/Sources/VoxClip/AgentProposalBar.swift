import SwiftUI
import VoxClipCore

struct ProposalCursor: Equatable {
    let turnID: String
    let changeID: String
}

struct ProposalFocus {
    let item: TimelineItemID?
    let lane: TimelineItemLane
    let source: Double
}

struct ProposalBarState: Equatable {
    let title: String
    let index: Int
    let changeCount: Int
    let turnCount: Int

    var countLabel: String { "Change \(index + 1) of \(changeCount)" }
    var previousReason: String? { index > 0 ? nil : "This is the first change." }
    var nextReason: String? { index + 1 < changeCount ? nil : "This is the last change." }
}

extension AgentChatViewModel {
    private var newestProposal: AgentTurn? { turns.last(where: \.isPending) }
    private var proposalIndex: Int {
        guard let turn = newestProposal, proposalCursor?.turnID == turn.id else { return 0 }
        return turn.changes.firstIndex { $0.id == proposalCursor?.changeID } ?? 0
    }

    var proposalBar: ProposalBarState? {
        guard let turn = newestProposal, !turn.changes.isEmpty else { return nil }
        let label = turn.summary.isEmpty ? turn.changes[0].label : turn.summary
        return ProposalBarState(title: label, index: proposalIndex, changeCount: turn.changes.count, turnCount: pendingCount)
    }

    var proposalKeepReason: String? {
        if isRunning { return "Stop the running turn to keep these changes." }
        return editor.capabilities.edit ? nil : "This project can't be edited."
    }

    var proposalUndoReason: String? { newestProposal.flatMap { undoReason($0.id) } }

    func keepProposal() {
        guard let turn = newestProposal, proposalKeepReason == nil else { return }
        if pendingCount > 1 { keepAll() } else { keep(turn.id) }
    }

    func undoProposal() {
        guard let turn = newestProposal, proposalUndoReason == nil else { return }
        undo(turn.id)
    }

    func stepProposal(_ offset: Int) {
        guard let turn = newestProposal, turn.changes.indices.contains(proposalIndex + offset) else { return }
        let change = turn.changes[proposalIndex + offset]
        proposalCursor = ProposalCursor(turnID: turn.id, changeID: change.id)
        let clip = clip(for: change)
        if let clip, clip.id != editor.activeClip?.id { editor.activate(clip) }
        let part = clip?.parts?.first { part in change.patch.contains { $0.path.contains("[id=\(part.id)]") } }
            ?? clip?.parts?.first
        let item = part.map { TimelineItemID.part($0.id) } ?? clip.map { .clip($0.id) }
        let wordID = part?.startWordId ?? clip?.startWordId
        let source = wordID.flatMap(editor.index).map { editor.words[$0].start } ?? editor.sourceTime
        editor.selectTimelineItems(item.map { [$0] } ?? [])
        proposalFocus = ProposalFocus(item: item, lane: .video, source: source)
        editor.seek(source: source)
    }
}

@MainActor struct AgentProposalBar: View {
    let chat: AgentChatViewModel

    var body: some View {
        if let bar = chat.proposalBar {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkle").foregroundStyle(DesignValues.color("ai.tint"))
                        .accessibilityHidden(true)
                    Text(bar.turnCount > 1 ? "Pending · \(bar.turnCount) turns · \(bar.title)" : "Pending · \(bar.title)")
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Button { chat.stepProposal(-1) } label: { Image(systemName: "arrowtriangle.left.fill") }
                        .accessibilityLabel("Previous change")
                        .keyboardShortcut("j", modifiers: [.option, .shift])
                        .disabled(bar.previousReason != nil)
                    Text(bar.countLabel).monospacedDigit().fixedSize()
                    Button { chat.stepProposal(1) } label: { Image(systemName: "arrowtriangle.right.fill") }
                        .accessibilityLabel("Next change")
                        .keyboardShortcut("k", modifiers: [.option, .shift])
                        .disabled(bar.nextReason != nil)
                    Button(bar.turnCount > 1 ? "Keep All" : "Keep") { chat.keepProposal() }
                        .disabled(chat.proposalKeepReason != nil)
                    Button("Undo") { chat.undoProposal() }.disabled(chat.proposalUndoReason != nil)
                }.frame(minHeight: 26)
                ForEach([bar.previousReason, bar.nextReason, chat.proposalKeepReason, chat.proposalUndoReason]
                    .compactMap { $0 }, id: \.self) { reason in
                    Text(reason).foregroundStyle(.secondary)
                }
                if let plan = chat.undoConfirmation, let turn = chat.turns.last(where: \.isPending), plan.turnId == turn.id {
                    AgentUndoConfirmation(chat: chat, plan: plan, agent: turn.connector)
                }
            }
            .padding(.horizontal, 8)
            .font(.caption)
            .controlSize(.small)
            .background(DesignValues.color("bg.surface"))
        }
    }
}
