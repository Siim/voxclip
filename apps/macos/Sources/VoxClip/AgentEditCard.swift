import SwiftUI
import VoxClipCore

extension AgentChatViewModel {
    enum ChangeCardSource { case needsYou, changes, turn, timeline }

    var openChange: ReviewRow? { reviewRows.first { $0.cursor == changeCard?.cursor } }

    var revisingChange: ProposalCursor? {
        guard isRunning, let request = turns.last?.request.aim, request.kind == .change,
              let turnID = request.turnId, let changeID = request.changeId else { return nil }
        return ProposalCursor(turnID: turnID, changeID: changeID)
    }

    func activeAlternate(for row: ReviewRow) -> AgentChange.Alternate? {
        guard let alternates = row.change.alternates, alternates.count > 1 else { return nil }
        if changeCard?.cursor == row.cursor, let id = showingAlternateID,
           let matched = alternates.first(where: { $0.id == id }) {
            return matched
        }
        if let chosen = row.change.chosenAlternate,
           let matched = alternates.first(where: { $0.id == chosen }) {
            return matched
        }
        return alternates.first
    }

    func activeAlternateID(for row: ReviewRow) -> String? {
        activeAlternate(for: row)?.id
    }

    func cardCheckReason(for row: ReviewRow) -> String? {
        if row.change.hasAlternates {
            return activeAlternate(for: row)?.check
        }
        return row.change.check
    }

    func keepCardTitle(for row: ReviewRow) -> String {
        if let alt = activeAlternate(for: row) { return "Keep \(alt.id)  K" }
        return "Keep  K"
    }

    func keepCardAccessibilityLabel(for row: ReviewRow) -> String {
        if let alt = activeAlternate(for: row) { return "Keep \(alt.id), K" }
        return "Keep, K"
    }

    func openChangeCard(turnID: String, changeID: String, from source: ChangeCardSource) {
        let cursor = ProposalCursor(turnID: turnID, changeID: changeID)
        guard let row = reviewRows.first(where: { $0.cursor == cursor }) else { return }
        openChangeCard(row, from: source)
    }

    func openChangeCard(_ row: ReviewRow, from source: ChangeCardSource) {
        let cursor = row.cursor
        editor.endChangePreview()
        if editor.agentPreviewMode == .before { editor.setAgentPreviewMode(.proposed) }
        if changeCard?.cursor != cursor { cancelUndo() }
        changeCard = (cursor, source)
        showingAlternateID = row.change.chosenAlternate ?? row.change.alternates?.first?.id
        if !editor.app.shell.timelineShown { editor.app.shell.toggleTimeline() }
        revealProposal(turnID: row.turnID, change: row.change)
        announceCardHold()
    }

    func openTimelineChange(_ changeID: String) {
        guard let row = reviewRows.first(where: { $0.change.id == changeID }) else { return }
        openChangeCard(turnID: row.turnID, changeID: changeID, from: .timeline)
    }

    func closeChangeCard() {
        changeCard = nil
        announcedHold = nil
        showingAlternateID = nil
        proposalCursor = nil
        proposalFocus = nil
        cancelUndo()
        editor.endChangePreview()
    }

    /// While the row's turn can still publish (running, or parked on a question), its versions can't be chosen: its next
    /// save would bring the others back (#114 S6). The pills and Keep stay visible, disabled with this reason.
    func versionWaitReason(for row: ReviewRow) -> String? {
        guard row.change.hasAlternates else { return nil }
        if publishingTurnID == row.turnID { return AgentTurns.waitForTurn }
        return revisionWaitReason(row.turnID, change: row.change.id)
    }

    /// The one gate for keeping, choosing or undoing a row now (#114 T4, W1). While a Revise turn that can still publish is
    /// aimed at this row (or, with no change named, at a row of this turn), its revision replaces the row, so the row waits
    /// for the turn. The card's buttons and keys, the review inbox, the proposal bar and the chat's turn actions all ask it.
    func revisionWaitReason(_ turnID: String, change changeID: String?) -> String? {
        guard revisingAims.contains(where: { $0.turnId == turnID && (changeID == nil || $0.changeId == changeID) }) else { return nil }
        return AgentTurns.waitForTurn
    }

    /// The gate's action side: a keep, choice or undo on a held row changes nothing and says why, whatever started it (#114 W1).
    func waitsForRevision(_ turnID: String, change changeID: String?) -> Bool {
        guard let reason = revisionWaitReason(turnID, change: changeID) else { return false }
        editor.announce(reason)
        return true
    }

    /// The gate over several turns at once: the first held row's reason (#114 W3).
    func turnsWaitReason(_ turnIDs: [String]) -> String? {
        turnIDs.lazy.compactMap { self.revisionWaitReason($0, change: nil) }.first
    }

    /// Why the open card waits for a turn: its row is being revised, or its versions' turn can still publish.
    func cardWaitReason(_ row: ReviewRow) -> String? {
        versionWaitReason(for: row) ?? revisionWaitReason(row.turnID, change: row.change.id)
    }

    /// Says once that the open card waits for a turn when it starts to, and not again while it stays held. The inline reason
    /// stays on the card (#114 W2).
    func announceCardHold() {
        let held = openChange.flatMap { cardWaitReason($0) == nil ? nil : $0.cursor }
        guard held != announcedHold else { return }
        announcedHold = held
        if held != nil { editor.announce(AgentTurns.waitForTurn) }
    }

    func selectChangeAlternate(_ row: ReviewRow, id alternateID: String) {
        guard let alternates = row.change.alternates, alternates.count > 1,
              let index = alternates.firstIndex(where: { $0.id == alternateID }) else { return }
        if let reason = versionWaitReason(for: row) { editor.announce(reason); return }
        showingAlternateID = alternateID
        let alt = alternates[index]
        editor.announce("Version \(alt.id) of \(alternates.count), \(alt.label)")
        if editor.changePreviewReason(for: row.cursor) == nil {
            editor.playChangePreview(row.cursor, change: row.change, alternateID: alternateID, forceAfter: true)
        } else if editor.changePreviewCursor == row.cursor {
            editor.endChangePreview()
        }
    }

    /// False when there is nothing to cycle, or cycling waits for a turn (#114 B5): Tab then stays focus traversal.
    @discardableResult
    func cycleChangeAlternate(_ row: ReviewRow) -> Bool {
        guard let alternates = row.change.alternates, alternates.count > 1, versionWaitReason(for: row) == nil else { return false }
        let currentID = activeAlternateID(for: row) ?? alternates[0].id
        let currentIndex = alternates.firstIndex(where: { $0.id == currentID }) ?? 0
        let nextIndex = (currentIndex + 1) % alternates.count
        selectChangeAlternate(row, id: alternates[nextIndex].id)
        return true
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
        guard keepCardReason(row) == nil else {
            if let reason = cardWaitReason(row) { editor.announce(reason) }
            return
        }
        let waiting = waitingReviewRows
        let index = waiting.firstIndex { $0.cursor == row.cursor }
        if row.change.hasAlternates, let altID = activeAlternateID(for: row) {
            keepAlternateRow(row, alternateID: altID)
        } else {
            keepReviewRow(row)
        }
        guard let index, !waitingReviewRows.contains(where: { $0.cursor == row.cursor }) else { closeChangeCard(); return }
        let remaining = waitingReviewRows
        guard !remaining.isEmpty else { closeChangeCard(); return }
        let next = remaining[min(index, remaining.count - 1)]
        openChangeCard(turnID: next.turnID, changeID: next.change.id, from: changeCard?.source == .changes ? .changes : .needsYou)
    }

    func keepCardReason(_ row: ReviewRow) -> String? {
        if let reason = revisionWaitReason(row.turnID, change: row.change.id) { return reason }
        if let reason = reviewEditReason { return reason }
        if row.state == .undone { return "This change is undone." }
        if row.change.hasAlternates {
            if let reason = versionWaitReason(for: row) { return reason }
            if let altID = activeAlternateID(for: row), altID != row.change.chosenAlternate,
               (try? AgentTurns.planUndo(editor.project, turnId: row.turnID, changeId: row.change.id))?.requiresConfirmation == true {
                return "A later edit overlaps this change."
            }
            return nil
        }
        return row.state == .kept ? "You already kept this change." : nil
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
        let altID = activeAlternateID(for: row)
        guard editor.changePreviewReason(for: row.cursor) == nil else { return }
        editor.playChangePreview(row.cursor, change: row.change, alternateID: altID)
    }

    func handleChangeKey(_ key: String, editingText: Bool = false, focusInCard: Bool = false, isRepeat: Bool = false) -> Bool {
        guard !editingText, let row = openChange else { return false }
        if key == "tab" {
            guard focusInCard, row.change.hasAlternates, versionWaitReason(for: row) == nil else { return false }
            return isRepeat ? true : cycleChangeAlternate(row)
        }
        if isRepeat && key != "up" && key != "down" { return false }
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
    private enum CardFocus: Hashable {
        case pill(String), row(String), compare, nextVersion, revise, undo, keep, undoConfirmation
    }

    let chat: AgentChatViewModel
    let row: AgentChatViewModel.ReviewRow
    @FocusState private var focusedControl: CardFocus?

    var body: some View {
        let alternates = row.change.alternates ?? []
        let hasAlternates = alternates.count > 1
        let activeAlt = chat.activeAlternate(for: row)
        let activeID = activeAlt?.id
        let mode = chat.editor.changePreviewCursor == row.cursor ? chat.editor.agentPreviewMode : .proposed
        let compareReason = chat.editor.changePreviewReason(for: row.cursor)
        let checkReason = chat.cardCheckReason(for: row)
        ChangeCardLayout(spacing: 5) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 5) {
                    headerView(alternates: alternates, activeID: activeID)
                    if hasAlternates {
                        alternatesBody(alternates: alternates, activeID: activeID)
                    } else {
                        let context = AgentChangeContext.build(row.change, in: chat.editor.project)
                        line("Before", context.before)
                        line("After", context.after)
                    }
                    if let reason = checkReason { Text("Review: \(reason)").foregroundStyle(.orange) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            controlsRow(hasAlternates: hasAlternates, mode: mode, compareReason: compareReason)
            if let plan = chat.undoConfirmation, plan.turnId == row.turnID, plan.changeId == row.change.id {
                AgentUndoConfirmation(chat: chat, plan: plan, agent: chat.turns.first { $0.id == row.turnID }?.displayAgent ?? "the agent")
                    .focused($focusedControl, equals: .undoConfirmation)
            }
        }
        .font(.caption)
        .padding(8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 6)
        .accessibilityIdentifier("agent-change-card")
    }

    private func cardTitle(alternatesCount: Int) -> String {
        let time = chat.reviewTime(row)
        if alternatesCount > 1 {
            return "\(time) \(row.change.label) · \(alternatesCount) versions"
        }
        let marker = chat.reviewMarker(row)
        let clip = chat.editor.activeClip.flatMap { active in chat.editor.project.edits.clips.firstIndex { $0.id == active.id } }
        let baseLabel = row.change.changedIDs(at: "/edits/cutWordIds").isEmpty ? row.change.label : "Cut"
        var parts = ["\(time) \(baseLabel)"]
        if marker.hasSuffix(" s") { parts.append(marker) }
        if let clip { parts.append("Clip \(clip + 1)") }
        return parts.joined(separator: " · ")
    }

    private func headerView(alternates: [AgentChange.Alternate], activeID: String?) -> some View {
        HStack {
            Text(cardTitle(alternatesCount: alternates.count)).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            if row.displayState == .revising { Text("Revising…").foregroundStyle(.secondary) }
            if row.change.reviewVersion > 1 { Text("v\(row.change.reviewVersion)").foregroundStyle(.secondary) }
            Spacer()
            if alternates.count > 1 {
                HStack(spacing: 4) {
                    ForEach(Array(alternates.enumerated()), id: \.element.id) { index, alt in
                        versionPill(alt, index: index, total: alternates.count, selected: alt.id == activeID)
                    }
                }
            } else {
                Text("↑ ↓ step · Esc closes").foregroundStyle(.secondary)
            }
        }
    }

    private func versionPill(_ alt: AgentChange.Alternate, index: Int, total: Int, selected: Bool) -> some View {
        Button { chat.selectChangeAlternate(row, id: alt.id) } label: {
            Text(alt.id)
                .fontWeight(selected ? .semibold : .regular)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(selected ? Color.primary.opacity(0.16) : Color.primary.opacity(0.05), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(chat.versionWaitReason(for: row) != nil)
        .focused($focusedControl, equals: .pill(alt.id))
        .help(chat.versionWaitReason(for: row) ?? versionHelpText(alt: alt, total: total))
        .accessibilityLabel(versionSpokenLabel(alt: alt, total: total))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("agent-change-version-\(alt.id)")
    }

    private func alternatesBody(alternates: [AgentChange.Alternate], activeID: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(alternates, id: \.id) { alt in
                let selected = alt.id == activeID
                Button { chat.selectChangeAlternate(row, id: alt.id) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(alt.id)
                            .fontWeight(.semibold)
                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                            .frame(width: 14, alignment: .leading)
                        Text(alt.label)
                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(chat.versionWaitReason(for: row) != nil)
                .focused($focusedControl, equals: .row(alt.id))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(versionSpokenLabel(alt: alt, total: alternates.count))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            if let reason = chat.versionWaitReason(for: row) {
                Text(reason).foregroundStyle(.secondary).accessibilityIdentifier("agent-change-version-wait")
            }
        }
    }

    private func controlsRow(hasAlternates: Bool, mode: AgentPreviewMode, compareReason: String?) -> some View {
        let compareSpoken = compareAccessibilityLabel(mode: mode)
        let keepTitle = chat.keepCardTitle(for: row)
        let keepSpoken = chat.keepCardAccessibilityLabel(for: row)
        return ChangeCardActionsLayout(spacing: 8) {
            HStack(spacing: 6) {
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
                    .focused($focusedControl, equals: .compare)
                    .help(compareReason ?? "Compare this change (\\)")
                    .accessibilityLabel(compareSpoken)
                    if let compareReason { Text(compareReason).foregroundStyle(.secondary) }
                }
                if hasAlternates {
                    Button { chat.cycleChangeAlternate(row) } label: {
                        HStack(spacing: 3) {
                            Text("Tab").monospaced()
                            Text("next version").foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(chat.versionWaitReason(for: row) != nil)
                    .focused($focusedControl, equals: .nextVersion)
                    .help(chat.versionWaitReason(for: row) ?? "Switch to the next version (Tab)")
                    .accessibilityLabel("Next version, Tab")
                    .accessibilityIdentifier("agent-change-next-version")
                }
            }
            HStack {
                ChatAction(title: "Revise  R", reason: chat.reviseCardReason(row)) { chat.reviseChangeCard(row) }
                    .focused($focusedControl, equals: .revise)
                    .help("Revise this change (R)")
                    .accessibilityLabel("Revise, R")
                ChatAction(title: "Undo  X", reason: chat.undoReason(row.turnID, change: row.change.id)) { chat.undo(row.turnID, change: row.change.id) }
                    .focused($focusedControl, equals: .undo)
                    .help("Undo this change (X)")
                    .accessibilityLabel("Undo, X")
                ChatAction(title: keepTitle, reason: chat.keepCardReason(row)) { chat.keepChangeCard(row) }
                    .focused($focusedControl, equals: .keep)
                    .help(keepSpoken)
                    .accessibilityLabel(keepSpoken)
            }
        }
    }

    private func versionSpokenLabel(alt: AgentChange.Alternate, total: Int) -> String {
        var text = "Version "
        text += alt.id
        text += " of "
        text += String(total)
        text += ", "
        text += alt.label
        return text
    }

    private func versionHelpText(alt: AgentChange.Alternate, total: Int) -> String {
        var text = "Version "
        text += alt.id
        text += " of "
        text += String(total)
        return text
    }

    private func compareAccessibilityLabel(mode: AgentPreviewMode) -> String {
        let selected = mode == .before ? "Before" : "After"
        return "Before and After, \(selected) selected, backslash"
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

/// The change card in its own AppKit host, so the key monitor can tell from the first responder's ancestry alone that focus
/// is inside the card (#114 B2): Tab cycles versions only there.
struct ChangeCardHost: NSViewControllerRepresentable {
    static let identifier = NSUserInterfaceItemIdentifier("agent-change-card")
    let card: AgentEditCard

    func makeNSViewController(context: Context) -> NSHostingController<AgentEditCard> {
        let controller = NSHostingController(rootView: card)
        controller.sizingOptions = []
        controller.view.identifier = Self.identifier
        return controller
    }

    func updateNSViewController(_ controller: NSHostingController<AgentEditCard>, context: Context) {
        controller.rootView = card
    }

    /// The card takes the offered width and at most the offered height: a card taller than its pane scrolls its body and
    /// keeps its action row in view, and the timeline canvas below keeps its room (#114 W4).
    func sizeThatFits(_ proposal: ProposedViewSize, nsViewController: NSHostingController<AgentEditCard>, context: Context) -> CGSize? {
        nsViewController.sizeThatFits(in: CGSize(width: proposal.width ?? .greatestFiniteMagnitude,
                                                 height: proposal.height ?? .greatestFiniteMagnitude))
    }
}

/// The change card's body over its action row (#114 W4). The body takes its own height when the card has room and otherwise
/// the space above the action row, where it scrolls; the action row (Keep, Revise, Undo, Next version) and any undo
/// confirmation stay at the bottom.
struct ChangeCardLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let body = subviews.first else { return .zero }
        let footer = subviews.dropFirst().map { $0.sizeThatFits(.init(width: proposal.width, height: nil)) }
        let footerHeight: CGFloat = footer.reduce(0) { $0 + $1.height + spacing }
        let ideal = body.sizeThatFits(.init(width: proposal.width, height: nil))
        let room: CGFloat = proposal.height.map { max(0, $0 - footerHeight) } ?? ideal.height
        let widths: [CGFloat] = [ideal.width] + footer.map { $0.width }
        let width: CGFloat = proposal.width ?? widths.max() ?? 0
        return CGSize(width: width, height: min(ideal.height, room) + footerHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let body = subviews.first else { return }
        var bottom = bounds.maxY
        for subview in subviews.dropFirst().reversed() {
            let height = subview.sizeThatFits(.init(width: bounds.width, height: nil)).height
            bottom -= height
            subview.place(at: CGPoint(x: bounds.minX, y: bottom), proposal: .init(width: bounds.width, height: height))
            bottom -= spacing
        }
        body.place(at: bounds.origin, proposal: .init(width: bounds.width, height: max(0, bottom - bounds.minY)))
    }
}

/// The card's action row: the preview controls lead and Revise, Undo and Keep trail. When both groups don't fit the card's
/// width, the trailing actions take a row of their own, still at the trailing edge, so a narrow Stage never clips them (#114 W4).
struct ChangeCardActionsLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let oneRow = sizes.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(0, sizes.count - 1))
        let width = proposal.width ?? oneRow
        let tallest: CGFloat = sizes.map { $0.height }.max() ?? 0
        let stacked: CGFloat = sizes.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, sizes.count - 1))
        let height: CGFloat = oneRow <= width ? tallest : stacked
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let oneRow = sizes.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(0, sizes.count - 1))
        var y = bounds.minY
        for (index, subview) in subviews.enumerated() {
            let size = sizes[index]
            let leads = index == 0
            let x = leads ? bounds.minX : bounds.maxX - size.width
            if oneRow <= bounds.width {
                subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(size))
            } else {
                subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                y += size.height + spacing
            }
        }
    }
}
