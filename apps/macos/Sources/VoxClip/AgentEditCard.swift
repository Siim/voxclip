import AppKit
import SwiftUI
import VoxClipCore

extension AgentChatViewModel {
    enum ChangeCardSource { case needsYou, changes, turn, timeline }

    var openChange: ReviewRow? { reviewRows.first { $0.cursor == changeCard?.cursor } }

    /// The changes a Revise is working on: the aims of the requests the session is checking or running, on any clip, never a
    /// previous turn's (#114 Z11, R8; #112).
    var revisingChanges: Set<ProposalCursor> {
        guard isRunning else { return [] }
        return Set(workingAims.compactMap { aim in
            guard aim.kind == .change, let turnID = aim.turnId, let changeID = aim.changeId else { return nil }
            return ProposalCursor(turnID: turnID, changeID: changeID)
        })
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
        if changeCard == nil { changeOrigin = NSApp?.keyWindow?.firstResponder }
        returnChange = nil
        changeCard = (cursor, source)
        showingAlternateID = row.change.chosenAlternate ?? row.change.alternates?.first?.id
        editor.app.shell.layout.chatVisible = true
        editor.wantsTranscriptFocus = false
        reviewTab = .chat
        changeFocusRequest &+= 1
        revealProposal(turnID: row.turnID, change: row.change)
    }

    func openTimelineChange(_ changeID: String) {
        guard let row = reviewRows.first(where: { $0.change.id == changeID }) else { return }
        openChangeCard(turnID: row.turnID, changeID: changeID, from: .timeline)
    }

    func closeChangeCard() {
        let closing = changeCard
        changeCard = nil
        if let closing {
            switch closing.source {
            case .needsYou, .changes:
                returnChange = closing.cursor
                if doneReviewRows.contains(where: { $0.cursor == closing.cursor }) { reviewDoneOpen = true }
                reviewTab = .changes
            case .turn: returnChange = closing.cursor
            case .timeline:
                if let changeOrigin { NSApp?.keyWindow?.makeFirstResponder(changeOrigin) }
            }
        }
        changeOrigin = nil
        showingAlternateID = nil
        proposalCursor = nil
        proposalFocus = nil
        cancelUndo()
        editor.endChangePreview()
    }

    func selectChangeAlternate(_ row: ReviewRow, id alternateID: String) {
        guard let alternates = row.change.alternates, alternates.count > 1,
              let index = alternates.firstIndex(where: { $0.id == alternateID }) else { return }
        showingAlternateID = alternateID
        let alt = alternates[index]
        editor.announce("Version \(alt.id) of \(alternates.count), \(alt.label)")
        if alt.hasBoundPatch, editor.changePreviewReason(for: row.cursor) == nil {
            editor.playChangePreview(row.cursor, change: row.change, alternateID: alternateID, forceAfter: true)
        } else if editor.changePreviewCursor == row.cursor {
            editor.endChangePreview()
        }
    }

    /// False when there is nothing to cycle: Tab then stays focus traversal.
    @discardableResult
    func cycleChangeAlternate(_ row: ReviewRow) -> Bool {
        guard let alternates = row.change.alternates, alternates.count > 1 else { return false }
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
        guard keepCardReason(row) == nil else { return }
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
        if let version = activeAlternate(for: row), !version.hasBoundPatch {
            return paidVersions.laterReason(version) ?? "Generate this version before keeping it."
        }
        if let reason = publishReason(to: "change this proposal", over: ProposalCursor(turnID: row.turnID, changeID: row.change.id)) {
            return reason
        }
        guard editor.capabilities.edit else { return "This project can't be edited." }
        if row.state == .undone { return "This change is undone." }
        if row.change.hasAlternates {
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

    func selectedContext(_ row: ReviewRow) -> AgentChangeContext {
        var change = row.change
        var project = editor.project
        if let alternate = activeAlternate(for: row) {
            change.patch = alternate.patch
            if alternate.id != change.chosenAlternate,
               let preview = try? AgentTurns.previewAlternate(project, turnId: row.turnID, changeId: change.id, alternateId: alternate.id) {
                project = preview
            }
        }
        return AgentChangeContext.build(change, in: project)
    }

    func canSwitchVersions(_ row: ReviewRow) -> Bool {
        row.change.alternates?.contains { !$0.hasBoundPatch } == true || editor.changePreviewReason(for: row.cursor) == nil
    }

    func compareChangeCard(_ row: ReviewRow) {
        let altID = activeAlternateID(for: row)
        guard editor.changePreviewReason(for: row.cursor) == nil else { return }
        editor.playChangePreview(row.cursor, change: row.change, alternateID: altID)
    }

    func handleChangeKey(_ key: String, editingText: Bool = false, focusInCard: Bool = false, isRepeat: Bool = false) -> Bool {
        guard !editingText, let row = openChange else { return false }
        if key == "tab" {
            guard focusInCard, row.change.hasAlternates, canSwitchVersions(row) else { return false }
            return isRepeat ? true : cycleChangeAlternate(row)
        }
        if isRepeat && key != "up" && key != "down" { return false }
        // A hidden card never takes a decision.
        if key == "k" || key == "x", !editor.app.shell.layout.chatVisible { return false }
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
        case generate, raiseCap
        case row(String), replay, close, compare, nextVersion, revise, undo, keep, undoConfirmation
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
        let reasons: [String] = actionReasons(compareReason: compareReason)
        let undoPlan: AgentTurns.UndoPlan? = chat.undoConfirmation.flatMap { plan in
            plan.turnId == row.turnID && plan.changeId == row.change.id ? plan : nil
        }
        ChangeCardLayout(spacing: 5) {
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 5) {
                        headerView(alternates: alternates, activeID: activeID)
                        if row.displayState == .revising {
                            Text("Revising…").foregroundStyle(DesignValues.marginMeta).accessibilityIdentifier("agent-change-revising")
                        }
                        if hasAlternates {
                            alternatesBody(alternates: alternates, activeID: activeID)
                            if let id = chat.activeAlternate(for: row)?.offerId, let action = chat.paidVersions.action(for: id) {
                                purchaseControls(id: id, action: action)
                            }
                        }
                        let context = chat.selectedContext(row)
                        line("Before", context.before)
                        line(activeID.map { "After \($0)" } ?? "After", context.after)
                        if let reason = checkReason {
                            Text("Review: \(reason)")
                                .foregroundStyle(DesignValues.marginDecision)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(DesignValues.marginDecisionSurface, in: RoundedRectangle(cornerRadius: 4))
                                .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(DesignValues.marginEdge, lineWidth: 1) }
                        }
                        // Why an action is unavailable, said once here rather than under each pinned button (#114 X9).
                        ForEach(reasons, id: \.self) { reason in Text(reason).foregroundStyle(DesignValues.marginMeta) }
                        if let undoPlan {
                            VStack(alignment: .leading, spacing: 3) {
                                AgentUndoConfirmation(chat: chat, plan: undoPlan,
                                                      agent: chat.turns.first { $0.id == row.turnID }?.displayAgent ?? "the agent")
                            }
                            .focused($focusedControl, equals: .undoConfirmation)
                            .id(Self.undoConfirmationID)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: undoPlan != nil) { _, shown in
                    if shown { proxy.scrollTo(Self.undoConfirmationID, anchor: .bottom) }
                }
            }
            controlsRow(hasAlternates: hasAlternates, mode: mode, compareReason: compareReason)
        }
        .font(.caption)
        .padding(8)
        .marginCard(in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 6)
        .accessibilityIdentifier("agent-change-card")
        .task(id: chat.changeFocusRequest) {
            await Task.yield()
            guard !Task.isCancelled, chat.changeCard?.cursor == row.cursor else { return }
            focusedControl = activeID.map(CardFocus.row) ?? (compareReason == nil ? .compare : .close)
        }
    }

    private static let undoConfirmationID = "agent-undo-confirmation"

    /// The distinct reasons the card's actions are unavailable, in action order.
    private func actionReasons(compareReason: String?) -> [String] {
        let all: [String?] = [compareReason, chat.reviseCardReason(row), chat.undoReason(row.turnID, change: row.change.id),
                              chat.keepCardReason(row)]
        var reasons: [String] = []
        for reason in all.compactMap({ $0 }) where !reasons.contains(reason) { reasons.append(reason) }
        return reasons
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

    @ViewBuilder private func headerView(alternates: [AgentChange.Alternate], activeID: String?) -> some View {
        HStack {
            Text(cardTitle(alternatesCount: alternates.count)).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            if row.change.reviewVersion > 1 { Text("v\(row.change.reviewVersion)").foregroundStyle(.secondary) }
            Spacer()
            Button("Close") { chat.closeChangeCard() }
                .focused($focusedControl, equals: .close)
                .frame(minHeight: 24)
                .help("Close change (Esc)")
        }
        if let stored = row.change.chosenAlternate {
            let status = row.state == .undone ? "Undone" : row.state == .kept ? "Kept" : "Provisional"
            Text("\(status) \(stored) · Selected \(activeID ?? stored)")
        } else if row.state == .kept || row.state == .undone {
            Text(row.state == .kept ? "Kept" : "Undone")
        }
    }

    private func purchaseControls(id: String, action: PaidVersionService.Action) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if chat.turns.contains(where: { $0.offers.contains { $0.id == id && $0.state == .bought } }), action.reason == nil {
                Text("Already paid. Place the saved audio at no extra cost.").foregroundStyle(.secondary)
            }
            ChatAction(title: action.title, reason: action.reason, showsReason: action.reason != "") {
                Task { await chat.paidVersions.generateVersion(offerID: id) }
            }
            .buttonStyle(.borderedProminent)
            .focused($focusedControl, equals: .generate)
            if let extra = action.topUp {
                ChatAction(title: "Raise cap by \(EditorModel.makeItDollars(extra)) & Generate", reason: nil) {
                    Task { await chat.paidVersions.generateVersion(offerID: id, topUp: extra) }
                }
                .focused($focusedControl, equals: .raiseCap)
            }
        }
    }

    private func alternatesBody(alternates: [AgentChange.Alternate], activeID: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(alternates, id: \.id) { alt in
                let selected = alt.id == activeID
                Button { chat.selectChangeAlternate(row, id: alt.id) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected ? DesignValues.marginAim : DesignValues.marginMeta)
                        Text(alt.id)
                            .fontWeight(.semibold)
                            .foregroundStyle(selected ? DesignValues.marginInk : DesignValues.marginMeta)
                            .frame(width: 14, alignment: .leading)
                        Text(alt.label)
                            .foregroundStyle(selected ? DesignValues.marginInk : DesignValues.marginMeta)
                            .fixedSize(horizontal: false, vertical: true)
                        if let suffix = chat.paidVersions.suffix(for: alt) {
                            Text(suffix).font(.caption).foregroundStyle(DesignValues.marginMeta)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focused($focusedControl, equals: .row(alt.id))
                .accessibilityIdentifier("agent-change-version-\(alt.id)")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(versionSpokenLabel(alt: alt, total: alternates.count))
                .accessibilityAddTraits(selected ? .isSelected : [])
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
                    if let active = chat.activeAlternateID(for: row) {
                        Button("Replay \(active)") { chat.selectChangeAlternate(row, id: active) }
                            .disabled(compareReason != nil)
                            .focused($focusedControl, equals: .replay)
                            .frame(minHeight: 24)
                    }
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
                }
                if hasAlternates {
                    Button { chat.cycleChangeAlternate(row) } label: {
                        HStack(spacing: 3) {
                            Text("Tab").monospaced()
                            Text("next version").foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!chat.canSwitchVersions(row))
                    .focused($focusedControl, equals: .nextVersion)
                    .help("Switch to the next version (Tab)")
                    .accessibilityLabel("Next version, Tab")
                    .accessibilityIdentifier("agent-change-next-version")
                }
            }
            HStack {
                ChatAction(title: "Revise  R", reason: chat.reviseCardReason(row), showsReason: false) { chat.reviseChangeCard(row) }
                    .focused($focusedControl, equals: .revise)
                    .help("Revise this change (R)")
                    .accessibilityLabel("Revise, R")
                ChatAction(title: "Undo  X", reason: chat.undoReason(row.turnID, change: row.change.id), showsReason: false) {
                    chat.undo(row.turnID, change: row.change.id)
                }
                    .focused($focusedControl, equals: .undo)
                    .help("Undo this change (X)")
                    .accessibilityLabel("Undo, X")
                keepButton(title: keepTitle, spoken: keepSpoken)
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
        if let suffix = chat.paidVersions.suffix(for: alt) { text += ", " + suffix }
        return text
    }

    private func compareAccessibilityLabel(mode: AgentPreviewMode) -> String {
        let selected = mode == .before ? "Before" : "After"
        return "Before and After, \(selected) selected, backslash"
    }

    private func keepButton(title: String, spoken: String) -> some View {
        let reason = chat.keepCardReason(row)
        let enabled = reason == nil
        return Button { chat.keepChangeCard(row) } label: {
            Text(title).fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.plain)
        .controlSize(.small)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .frame(minHeight: 24)
        .foregroundStyle(enabled ? DesignValues.marginOnAction : DesignValues.marginMeta)
        .background(enabled ? DesignValues.marginAction : DesignValues.marginCard, in: Capsule())
        .overlay { Capsule().strokeBorder(DesignValues.marginEdge, lineWidth: enabled ? 0 : 1) }
        .disabled(!enabled)
        .focused($focusedControl, equals: .keep)
        .help(spoken)
        .accessibilityLabel(spoken)
    }

    private func side(_ title: String, selected: Bool) -> some View {
        Text(title).fontWeight(selected ? .semibold : .regular)
            .foregroundStyle(selected ? DesignValues.marginAim : DesignValues.marginMeta)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(selected ? DesignValues.marginAimSurface : Color.clear, in: Capsule())
            .overlay { Capsule().strokeBorder(DesignValues.marginEdge, lineWidth: selected ? 1 : 0) }
    }

    private func line(_ label: String, _ segments: [AgentChangeContext.Segment]) -> some View {
        var styled = AttributedString()
        for segment in segments {
            if !styled.characters.isEmpty { styled += AttributedString(" ") }
            var text = AttributedString(segment.text)
            if segment.mark == .removed {
                text.foregroundColor = DesignValues.marginRemoval
                text.strikethroughStyle = .single
            }
            styled += text
        }
        let spoken = segments.map { segment in
            segment.mark == .removed ? "removed \(segment.text)" : segment.mark == .added ? "added \(segment.text)" : segment.text
        }.joined(separator: " ")
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label).foregroundStyle(DesignValues.marginMeta).fixedSize()
            Text(segments.isEmpty ? AttributedString("—") : styled).fixedSize(horizontal: false, vertical: true)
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

/// The change card's scrolling body over its action row (#114 W4, X9). Only the action row (Compare, Next version, Revise,
/// Undo, Keep) is pinned at the bottom; the body takes its own height when the card has room and otherwise the space above
/// the action row, where it scrolls with any undo confirmation, its current values and the actions' reasons.
struct ChangeCardLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let body = subviews.first else { return .zero }
        let footer: [CGSize] = subviews.dropFirst().map { $0.sizeThatFits(.init(width: proposal.width, height: nil)) }
        let footerHeight: CGFloat = footer.reduce(0) { $0 + $1.height + spacing }
        let ideal: CGSize = body.sizeThatFits(.init(width: proposal.width, height: nil))
        let room: CGFloat = proposal.height.map { max(0, $0 - footerHeight) } ?? ideal.height
        let widths: [CGFloat] = [ideal.width] + footer.map { $0.width }
        let width: CGFloat = proposal.width ?? widths.max() ?? 0
        // The action row's own height is the card's least: the body gives way first.
        return CGSize(width: width, height: min(ideal.height, room) + footerHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let body = subviews.first else { return }
        var bottom: CGFloat = bounds.maxY
        for subview in subviews.dropFirst().reversed() {
            let height: CGFloat = subview.sizeThatFits(.init(width: bounds.width, height: nil)).height
            bottom = max(bounds.minY, bottom - height)
            subview.place(at: CGPoint(x: bounds.minX, y: bottom), proposal: .init(width: bounds.width, height: height))
            bottom -= spacing
        }
        body.place(at: bounds.origin, proposal: .init(width: bounds.width, height: max(0, bottom - bounds.minY)))
    }
}

/// The card's action row: the preview controls lead and Revise, Undo and Keep trail. When both groups don't fit the card's
/// width, each takes a row of its own, measured and placed at that width, the trailing one at the trailing edge, so a
/// narrow Stage never clips them or moves them past the card's leading edge (#114 W4, X9).
struct ChangeCardActionsLayout: Layout {
    var spacing: CGFloat

    private func ideal(_ subviews: Subviews) -> (sizes: [CGSize], oneRow: CGFloat) {
        let sizes: [CGSize] = subviews.map { $0.sizeThatFits(.unspecified) }
        let gaps: CGFloat = spacing * CGFloat(max(0, sizes.count - 1))
        let oneRow: CGFloat = sizes.reduce(0) { $0 + $1.width } + gaps
        return (sizes, oneRow)
    }

    /// Each group's size when it takes a row of its own at `width`.
    private func stacked(_ subviews: Subviews, ideal sizes: [CGSize], width: CGFloat) -> [CGSize] {
        subviews.indices.map { index in
            let offered: CGFloat = min(sizes[index].width, width)
            let size: CGSize = subviews[index].sizeThatFits(.init(width: offered, height: nil))
            return CGSize(width: min(size.width, width), height: size.height)
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (sizes, oneRow) = ideal(subviews)
        let width: CGFloat = proposal.width ?? oneRow
        let tallest: CGFloat = sizes.map { $0.height }.max() ?? 0
        if oneRow <= width { return CGSize(width: width, height: tallest) }
        let rows: [CGSize] = stacked(subviews, ideal: sizes, width: width)
        let height: CGFloat = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (sizes, oneRow) = ideal(subviews)
        if oneRow <= bounds.width {
            for (index, subview) in subviews.enumerated() {
                let size: CGSize = sizes[index]
                let x: CGFloat = index == 0 ? bounds.minX : bounds.maxX - size.width
                subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(size))
            }
            return
        }
        var y: CGFloat = bounds.minY
        for (index, size) in stacked(subviews, ideal: sizes, width: bounds.width).enumerated() {
            let x: CGFloat = index == 0 ? bounds.minX : max(bounds.minX, bounds.maxX - size.width)
            subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            y += size.height + spacing
        }
    }
}
