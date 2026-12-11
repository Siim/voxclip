import SwiftUI
import VoxClipCore

extension AgentChatViewModel {
    enum ChangeCardSource { case needsYou, changes, turn, timeline }

    var openChange: ReviewRow? { reviewRows.first { $0.cursor == changeCard?.cursor } }

    /// The changes a running Revise targets. With parallel turns that is any running turn, not only the newest (#112).
    var revisingChanges: Set<ProposalCursor> {
        guard isRunning else { return [] }
        return Set(turns.filter { $0.state == .running }.compactMap { turn in
            guard let aim = turn.request.aim, aim.kind == .change, let turnID = aim.turnId, let changeID = aim.changeId else { return nil }
            return ProposalCursor(turnID: turnID, changeID: changeID)
        })
    }

    func openChangeCard(turnID: String, changeID: String, from source: ChangeCardSource) {
        let cursor = ProposalCursor(turnID: turnID, changeID: changeID)
        guard let row = reviewRows.first(where: { $0.cursor == cursor }) else { return }
        openChangeCard(row, from: source)
    }

    func openChangeCard(_ row: ReviewRow, from source: ChangeCardSource) {
        let cursor = row.cursor
        if changeCard?.cursor != cursor { editor.endChangePreview(); cancelUndo() }
        changeCard = (cursor, source)
        if !editor.app.shell.timelineShown { editor.app.shell.toggleTimeline() }
        revealProposal(turnID: row.turnID, change: row.change)
    }

    func openTimelineChange(_ changeID: String) {
        guard let row = reviewRows.first(where: { $0.change.id == changeID }) else { return }
        openChangeCard(turnID: row.turnID, changeID: changeID, from: .timeline)
    }

    func closeChangeCard() {
        changeCard = nil
        proposalCursor = nil
        proposalFocus = nil
        cancelUndo()
        editor.endChangePreview()
    }

    func changeCardShowsUndo(_ plan: AgentTurns.UndoPlan) -> Bool {
        guard let cursor = changeCard?.cursor else { return false }
        return cursor.turnID == plan.turnId && cursor.changeID == plan.changeId
    }

    func stepChangeCard(_ direction: Int) {
        guard let card = changeCard else { return }
        let rows: [ReviewRow] = switch card.source {
        case .needsYou: reviewRows.filter { $0.state == .needsYou || $0.cursor == card.cursor }
        case .turn: reviewRows.filter { $0.turnID == card.cursor.turnID }
        case .changes: visibleReviewRows
        case .timeline: reviewRows.filter { $0.cursor == card.cursor || editor.timelineAgentGhost(matching: $0.cursor) != nil }
        }
        guard let index = rows.firstIndex(where: { $0.cursor == card.cursor }), rows.indices.contains(index + direction) else { return }
        let next = rows[index + direction]
        openChangeCard(turnID: next.turnID, changeID: next.change.id, from: card.source)
    }

    func keepChangeCard(_ row: ReviewRow) {
        guard keepCardReason(row) == nil else { return }
        let waiting = waitingReviewRows
        let index = waiting.firstIndex { $0.cursor == row.cursor }
        keepReviewRow(row)
        guard let index, !waitingReviewRows.contains(where: { $0.cursor == row.cursor }) else { closeChangeCard(); return }
        let remaining = waitingReviewRows
        guard !remaining.isEmpty else { closeChangeCard(); return }
        let next = remaining[min(index, remaining.count - 1)]
        openChangeCard(turnID: next.turnID, changeID: next.change.id, from: changeCard?.source == .changes ? .changes : .needsYou)
    }

    func keepCardReason(_ row: ReviewRow) -> String? {
        if runningTurnBlocks(row.turnID, change: row.change.id) { return Self.runningEditReason }
        guard editor.capabilities.edit else { return "This project can't be edited." }
        return row.state == .kept ? "You already kept this change." : row.state == .undone ? "This change is undone." : nil
    }

    func reviseCardReason(_ row: ReviewRow) -> String? {
        if let reason = undoReason(row.turnID, change: row.change.id) { return reason }
        if AgentTurns.revisionClipID(row.change, in: editor.project) == nil { return AgentTurns.olderRevisionReason }
        if (try? AgentTurns.planUndo(editor.project, turnId: row.turnID, changeId: row.change.id))?.requiresConfirmation == true {
            return "A later edit overlaps this change."
        }
        return nil
    }

    func reviseChangeCard(_ row: ReviewRow) {
        guard reviseCardReason(row) == nil else { return }
        aim = .change(row.turnID, change: row.change.id)
        editor.app.shell.focusChat(for: editor, includeSelection: false)
    }

    func compareChangeCard(_ row: ReviewRow) {
        guard editor.changePreviewReason(for: row.cursor) == nil else { return }
        editor.playChangePreview(row.cursor, change: row.change)
    }

    func handleChangeKey(_ key: String, editingText: Bool = false) -> Bool {
        guard !editingText, let row = openChange else { return false }
        switch key {
        case "k": keepChangeCard(row)
        case "r": reviseChangeCard(row)
        case "x": undo(row.turnID, change: row.change.id)
        case "\\": compareChangeCard(row)
        case "up": stepChangeCard(-1)
        case "down": stepChangeCard(1)
        case "escape": closeChangeCard()
        default: return false
        }
        return true
    }
}

@MainActor struct AgentEditCard: View {
    let chat: AgentChatViewModel
    let row: AgentChatViewModel.ReviewRow

    var body: some View {
        let context = AgentChangeContext.build(row.change, in: chat.editor.project)
        let mode = chat.editor.changePreviewCursor == row.cursor ? chat.editor.agentPreviewMode : .proposed
        let marker = chat.reviewMarker(row)
        let clip = chat.editor.activeClip.flatMap { active in chat.editor.project.edits.clips.firstIndex { $0.id == active.id } }
        let title = (["\(chat.reviewTime(row)) \(row.change.changedIDs(at: "/edits/cutWordIds").isEmpty ? row.change.label : "Cut")"]
            + (marker.hasSuffix(" s") ? [marker] : []) + (clip.map { ["Clip \($0 + 1)"] } ?? [])).joined(separator: " · ")
        let compareReason = chat.editor.changePreviewReason(for: row.cursor)
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                if row.displayState == .revising { Text("Revising…").foregroundStyle(.secondary) }
                if row.change.reviewVersion > 1 { Text("v\(row.change.reviewVersion)").foregroundStyle(.secondary) }
                Spacer()
                Text("↑ ↓ step · Esc closes").foregroundStyle(.secondary)
            }
            line("Before", context.before)
            line("After", context.after)
            if let reason = row.change.check { Text("Review: \(reason)").foregroundStyle(.orange) }
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Button { chat.compareChangeCard(row) } label: {
                        HStack(spacing: 4) {
                            side("Before", selected: mode == .before)
                            side("After", selected: mode != .before)
                            Text("\\").monospaced().foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .disabled(compareReason != nil)
                    .help(compareReason ?? "Compare this change (\\)")
                    .accessibilityLabel("Before and After, \(mode == .before ? "Before" : "After") selected, backslash")
                    if let compareReason { Text(compareReason).foregroundStyle(.secondary) }
                }
                Spacer()
                ChatAction(title: "Revise  R", reason: chat.reviseCardReason(row)) { chat.reviseChangeCard(row) }
                    .help("Revise this change (R)")
                ChatAction(title: "Undo  X", reason: chat.undoReason(row.turnID, change: row.change.id)) { chat.undo(row.turnID, change: row.change.id) }
                    .help("Undo this change (X)")
                ChatAction(title: "Keep  K", reason: chat.keepCardReason(row)) { chat.keepChangeCard(row) }
                    .help("Keep this change (K)")
            }
            if let plan = chat.undoConfirmation, plan.turnId == row.turnID, plan.changeId == row.change.id {
                AgentUndoConfirmation(chat: chat, plan: plan, agent: chat.turns.first { $0.id == row.turnID }?.displayAgent ?? "the agent")
            }
        }
        .font(.caption)
        .padding(8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 6)
        .accessibilityIdentifier("agent-change-card")
    }

    private func side(_ title: String, selected: Bool) -> some View {
        Text(title).fontWeight(selected ? .semibold : .regular)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(selected ? Color.primary.opacity(0.13) : .clear, in: Capsule())
    }

    private func line(_ label: String, _ segments: [AgentChangeContext.Segment]) -> some View {
        var styled = AttributedString()
        for segment in segments {
            if !styled.characters.isEmpty { styled += AttributedString(" ") }
            var text = AttributedString(segment.text)
            if segment.mark == .removed { text.foregroundColor = .red }
            styled += text
        }
        let spoken = segments.map { segment in
            segment.mark == .removed ? "removed \(segment.text)" : segment.mark == .added ? "added \(segment.text)" : segment.text
        }.joined(separator: " ")
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label).foregroundStyle(.secondary).frame(width: 42, alignment: .leading)
            Text(segments.isEmpty ? AttributedString("—") : styled).lineLimit(2)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label): \(spoken)")
    }
}
