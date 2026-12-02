import SwiftUI
import VoxClipCore

extension AgentTurn {
    var displayAgent: String {
        connector == ConnectorID.codex.rawValue || connector == ConnectorID.openai.rawValue ? "Codex" : "Claude"
    }
}

struct ProposalCursor: Equatable {
    let turnID: String
    let changeID: String
}

struct ProposalFocus {
    let token = UUID()
    let changeID: String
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

    var proposalUndoReason: String? {
        guard editor.capabilities.edit else { return "This project can't be edited." }
        return newestProposal.flatMap { undoReason($0.id) }
    }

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
        let project = editor.project
        let scope = clip(for: change)?.id
            ?? project.music.first { change.touches("/music", id: $0.id) }?.clipId
            ?? project.clipEffects.first { change.touches("/clipEffects", id: $0.id) }?.clipId
            ?? project.edits.clips.first { change.touchesCaptions(in: $0.id) && !change.touchesCaptions(in: nil) }?.id
        if let scope, scope != editor.activeClip?.id,
           let clip = project.edits.clips.first(where: { $0.id == scope }) { editor.activate(clip) }
        let active = editor.activeClip?.id
        let item = editor.itemEditPlan.flatMap { plan in
            TimelineItems.layout(project: project, plan: plan, scope: active, axis: editor.timelineAxis).items.first {
                change.touchesItem($0.id, scope: active, project: project)
            }
        }
        let lane = item?.lane ?? (change.touchesCaptions(in: active) ? .captions : change.touches("/music") ? .music
            : change.touches("/clipEffects") || change.touches("/motionCues") ? .effects : .video)
        let source = item?.sourceAnchor ?? editor.scopeSourceRange?.lowerBound ?? editor.sourceTime
        editor.selectTimelineItems(item.map { [$0.id] } ?? [])
        proposalFocus = ProposalFocus(changeID: change.id, item: item?.id, lane: lane, source: source)
        editor.seek(source: source)
    }
}

@MainActor struct AgentProposalBar: View {
    let chat: AgentChatViewModel
    var compact = false

    var body: some View {
        if let bar = chat.proposalBar {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkle").foregroundStyle(DesignValues.color("ai.tint"))
                        .accessibilityHidden(true)
                    Text(compact ? "\(bar.turnCount) \(bar.turnCount == 1 ? "turn" : "turns") · \(EditorModel.clock(chat.editor.duration))"
                         : (bar.turnCount > 1 ? "Pending · \(bar.turnCount) turns · \(bar.title)" : "Pending · \(bar.title)"))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Button { chat.stepProposal(-1) } label: { Image(systemName: "arrowtriangle.left.fill") }
                        .accessibilityLabel("Previous change")
                        .keyboardShortcut("j", modifiers: [.option, .shift])
                        .disabled(bar.previousReason != nil)
                    if !compact { Text(bar.countLabel).monospacedDigit().fixedSize() }
                    Button { chat.stepProposal(1) } label: { Image(systemName: "arrowtriangle.right.fill") }
                        .accessibilityLabel("Next change")
                        .keyboardShortcut("k", modifiers: [.option, .shift])
                        .disabled(bar.nextReason != nil)
                    Button(bar.turnCount > 1 ? "Keep All" : "Keep") { chat.keepProposal() }
                        .disabled(chat.proposalKeepReason != nil)
                    Button("Undo") { chat.undoProposal() }.disabled(chat.proposalUndoReason != nil)
                }.frame(minHeight: 26)
                ForEach(Set([bar.previousReason, bar.nextReason, chat.proposalKeepReason, chat.proposalUndoReason]
                    .compactMap { $0 }).sorted(), id: \.self) { reason in
                    Text(reason).foregroundStyle(.secondary)
                }
                if let plan = chat.undoConfirmation, let turn = chat.turns.last(where: \.isPending), plan.turnId == turn.id {
                    AgentUndoConfirmation(chat: chat, plan: plan, agent: turn.displayAgent)
                }
            }
            .padding(.horizontal, 8)
            .font(.caption)
            .controlSize(.small)
            .background(DesignValues.color("bg.surface"))
        }
    }
}
