import SwiftUI
import VoxClipCore

@MainActor struct AgentChatView: View {
    let chat: AgentChatViewModel
    let shell: WorkspaceShell

    var body: some View {
        VStack(spacing: 0) {
            AgentReviewHeader(chat: chat)
            Divider()
            if chat.reviewTab == .changes { AgentReviewInbox(chat: chat) }
            else { thread }
            Divider()
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 8) { suggestions }
                    .padding(.horizontal, 12)
            }
            .padding(.top, 6)
            .accessibilityLabel("Chat suggestions")
            AgentChatComposer(chat: chat)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: chat.reviewTab) { _, tab in
            if tab == .changes, chat.changeCard != nil { chat.closeChangeCard() }
        }
        .onDisappear { chat.endEffectAdjustment() }
        .task(id: chat.turns.flatMap(\.offers).map(\.id)) { await chat.refreshOfferPrerequisites() }
    }

    private var thread: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(chat.turns.enumerated()), id: \.element.id) { index, turn in
                        if chat.transcriptShowsOpen(turn) {
                            AgentChatTurnCard(chat: chat, shell: shell, turn: turn, number: index + 1)
                            TurnQuestion(chat: chat, turn: turn)
                        } else {
                            DisclosureGroup("Turn \(index + 1) · \(title(turn)) · \(state(turn))") {
                                AgentChatTurnCard(chat: chat, shell: shell, turn: turn, number: index + 1)
                                TurnQuestion(chat: chat, turn: turn)
                            }.font(.callout).padding(.leading, 12)
                        }
                    }
                    ForEach(chat.queuedBubbles) { item in
                        AgentQueuedRequestBubble(chat: chat, item: item)
                    }
                    AgentWorkingActivity(chat: chat)
                    ForEach(chat.quote) { entry in
                        AgentQuoteRow(chat: chat, entry: entry)
                    }
                    if let notice = chat.notice {
                        Text(notice).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                .padding(12)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(chat.openChange == nil ? .bottom : nil, for: .sizeChanges)
            .task(id: chat.changeFocusRequest) {
                await Task.yield()
                guard !Task.isCancelled, let cursor = chat.changeCard?.cursor else { return }
                proxy.scrollTo(cursor.turnID, anchor: .center)
                await Task.yield()
                guard !Task.isCancelled, chat.changeCard?.cursor == cursor else { return }
                proxy.scrollTo(cursor, anchor: .center)
            }
            .scrollBounceBehavior(.basedOnSize)
            .accessibilityLabel("Chat thread")
            .padding(.horizontal, 1)
        }
    }

    private var suggestions: some View {
        ForEach(chat.chips, id: \.id) { chip in
            ChatAction(title: chat.chipTitle(chip), reason: chat.chipReason(chip)) {
                Task { await chat.useChip(chip) }
            }
            .frame(maxWidth: 180, alignment: .topLeading)
        }
    }

}

@MainActor private struct AgentWorkingActivity: View {
    let chat: AgentChatViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if chat.showsWorkingActivity {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                activity(at: context.date)
            }
        } else {
            activity(at: .now)
        }
    }

    @ViewBuilder private func activity(at time: Date) -> some View {
        let runningRows = chat.workingRows
        let queuedRows = chat.queuedBubbles
        if let header = chat.workingHeader(at: time, reduceMotion: reduceMotion) {
            VStack(alignment: .leading, spacing: 5) {
                if let title = header.title, let spokenLabel = header.spokenLabel {
                    Label {
                        Text(title).monospacedDigit()
                    } icon: {
                        Image(systemName: "sparkle")
                            .symbolEffect(.pulse, options: .repeating, isActive: header.animates)
                    }
                    .font(.callout.weight(.semibold))
                    .accessibilityLabel(spokenLabel)
                }
                ForEach(runningRows) { row in
                    AgentWorkingTurnRowView(chat: chat, row: row, reduceMotion: reduceMotion)
                }
                if runningRows.isEmpty, let step = header.step { Text(step).font(.callout) }
                if let thought = header.thought { Text(thought).font(.caption).foregroundStyle(.secondary) }
                if let count = header.agentCount { Text(count).font(.caption).foregroundStyle(.secondary) }
                ForEach(header.workers) { worker in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(worker.label).fontWeight(.semibold)
                        Text(worker.state).foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Text(worker.elapsed).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(worker.spokenLabel)
                }
                if !queuedRows.isEmpty, let runOn = chat.queueRunOn {
                    AgentQueueRunOnHeader(chat: chat, runOn: runOn)
                }
                ForEach(queuedRows) { item in
                    AgentQueuedWorkingRowView(chat: chat, item: item)
                }
            }
        }
    }
}

@MainActor private struct AgentQueuedRequestBubble: View {
    let chat: AgentChatViewModel
    let item: AgentChatViewModel.QueuedBubble

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let skill = item.skillName {
                    Text("/\(skill)").font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                if let kit = item.styleKitName {
                    Text("@\(kit)").font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                Text(item.text).font(.callout)
                Spacer(minLength: 4)
                Button {
                    _ = chat.removeQueued(id: item.id)
                } label: {
                    Image(systemName: "xmark").font(.caption2.weight(.semibold))
                }
                .buttonStyle(.plain)
                .disabled(chat.removeQueuedReason(id: item.id) != nil)
                .help(chat.removeQueuedReason(id: item.id) ?? "Remove queued request")
                .accessibilityLabel("Remove queued request")
                .accessibilityHint(chat.removeQueuedReason(id: item.id) ?? "")
            }
            HStack(spacing: 6) {
                Text(item.statusLabel).font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text("·").font(.caption).foregroundStyle(.secondary)
                Text(item.scopeLabel).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }
}

@MainActor private struct AgentChatTurnCard: View {
    let chat: AgentChatViewModel
    let shell: WorkspaceShell
    let turn: AgentTurn
    let number: Int

    private var agent: String { turn.displayAgent }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if turn.kind != .run { message }
            Text(turn.kind == .run ? turn.request.text : "✦ \(agent)").font(.callout.weight(.semibold))
            if !turn.summary.isEmpty { Text(turn.summary).font(.callout).textSelection(.enabled) }
            if let learning = chat.learning(for: turn) {
                AgentLearningLine(learnings: chat.editor.app.learnings, learning: learning) { chat.reviewLearning(learning) }
            }
            ForEach(Array((turn.links ?? []).enumerated()), id: \.offset) { _, link in
                Button(link.label) { chat.follow(link, in: shell) }.buttonStyle(.link)
            }
            steps
            ForEach(chat.clipCards(for: turn)) { card in AgentChatClipCardView(card: card, chat: chat, shell: shell) }
            let effects = chat.effectCards(for: turn)
            ForEach(effects) { card in AgentChatEffectCardView(card: card, chat: chat, shell: shell) }
            if effects.count > 1 {
                let active = effects.filter { $0.actionReason == nil }
                HStack(alignment: .top) {
                    Text(active.isEmpty ? "No effects from this turn remain in chat" : "\(active.filter { $0.state == .kept }.count) kept · \(active.filter { $0.state == .preview }.count) in preview")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    ChatAction(title: "Undo all", reason: chat.effectUndoReason(active)) { chat.undoAllEffects(in: turn) }
                }
            }
            if !effects.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if chat.canRedoEffectUndo(for: turn.id) && effects.contains(where: { $0.state == .undone }) {
                        Button("Edit \u{203A} Redo") { chat.redoEffectUndo() }.buttonStyle(.link).font(.caption)
                    }
                    Button("Ask again") { chat.askAgain(for: turn, in: shell) }.buttonStyle(.link).font(.caption)
                    if chat.adjustingEffectCard?.turnID == turn.id {
                        Button("Done") { chat.endEffectAdjustment() }.buttonStyle(.borderless).font(.caption)
                    }
                }
            }
            if !turn.changes.isEmpty || !turn.offers.isEmpty || turn.check != nil { proposal }
            if turn.kind == .agent { skillDraftActions }
            ForEach(Array(turn.events.enumerated()), id: \.offset) { index, event in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(eventCopy(event)).font(.caption).foregroundStyle(.secondary)
                    if event.kind == .hand {
                        ChatAction(title: "Undo", reason: chat.handEditUndoReason(turn.id, at: index, event: event)) {
                            chat.undoHandEdit(turn.id, at: index, event: event)
                        }
                    }
                }
                .padding(.leading, 7)
                .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 2) }
            }
        }
    }

    private var message: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(turn.request.text).textSelection(.enabled)
            if let aim = turn.request.aim, let label = chat.aimLabel(aim) {
                Text("about \(label)").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array(turn.request.context.enumerated()), id: \.offset) { _, context in
                Text(chat.attachmentLabel(context)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(8)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityLabel("Your message: \(turn.request.text)")
    }

    private var steps: some View {
        let presentation = chat.stepPresentation(for: turn, compact: shell.compactChat)
        return VStack(alignment: .leading, spacing: 4) {
            if let label = presentation.foldedLabel {
                DisclosureGroup {
                    ForEach(Array(presentation.folded.enumerated()), id: \.offset) { _, step in stepLine(step) }
                } label: {
                    Text(label).monospacedDigit().accessibilityLabel(presentation.spokenLabel ?? label)
                }.font(.caption).foregroundStyle(.secondary).padding(.leading, 12)
            }
            ForEach(Array(presentation.visible.enumerated()), id: \.offset) { _, step in stepLine(step) }
        }
    }

    private func stepLine(_ step: AgentTurn.Step) -> some View {
        Text("\(step.ok ? "✓" : "✗") \(step.tool) · \(step.digest)")
            .font(.caption).foregroundStyle(step.ok ? Color.secondary : Color.orange)
    }

    private var proposal: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Turn \(number) · \(title(turn))").font(.callout.weight(.semibold))
                Spacer(minLength: 4)
                Text(state(turn)).font(.caption).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }
            if let row = chat.openChange, row.turnID == turn.id {
                ChangeCardHost(card: AgentEditCard(chat: chat, row: row))
                    .frame(maxHeight: 360)
                    .id(row.cursor)
            }
            let effectPaths = Set(chat.effectCards(for: turn).map(\.path))
            ForEach(turn.changes, id: \.id) { change in
                if change.patch.isEmpty || change.patch.contains(where: { !effectPaths.contains($0.path) }) { changeRow(change) }
            }
            if let check = turn.check {
                ForEach(Array(check.lines.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption).foregroundStyle(check.ok ? Color.secondary : Color.orange)
                }
            }
            let versionIDs = Set(turn.changes.flatMap { $0.alternates?.compactMap(\.offerId) ?? [] })
            let standalone = turn.offers.filter { !versionIDs.contains($0.id) }
            ForEach(standalone, id: \.id) { offer in
                let presentation = AgentOffers.presentation(offer, capLeft: chat.capLeft)
                ChatAction(title: presentation.title, reason: chat.offerReason(offer)) { chat.openOffer(offer, in: shell) }
                if let topUp = chat.topUp(for: offer), offer.state == .offered {
                    ChatAction(title: "Continue · \(EditorModel.makeItDollars(topUp))", reason: chat.offerReason(offer, ignoringCap: true)) {
                        chat.approveTopUp(for: offer, amount: topUp, in: shell)
                    }
                }
                if offer.kind == .generateMusic, chat.hasMusicKey == false, offer.state == .offered {
                    Button("Add ElevenLabs Key…") { openVoxClipSettings(pane: "ai") }.controlSize(.small)
                }
            }
            if !standalone.isEmpty { Text("\(agent) offered this. It runs only if you click it.").font(.caption).foregroundStyle(.secondary) }
            turnActions
        }
        .padding(9)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary) }
    }

    private var turnActions: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top) {
                ChatAction(title: "Keep turn", reason: chat.reviewEditReason ?? (turn.isPending ? nil : "This turn isn't pending.")) {
                    chat.keep(turn.id)
                }
                ChatAction(title: chat.undoTitle(turn.id) == "Undo" ? "Undo turn" : "Undo Both", reason: chat.undoReason(turn.id)) { chat.undo(turn.id) }
                ChatAction(title: "▶ Play", reason: chat.editor.renderTimeline == nil ? "There's nothing to play yet." : nil) {
                    chat.play(turn.changes.first { $0.state == .applied }, in: shell)
                }
            }
            if chat.pendingCount > 1 { ChatAction(title: "Keep all turns", reason: chat.reviewEditReason) { chat.keepAll() } }
            if chat.exportTurn?.id == turn.id, let title = chat.editor.pendingExportTitle(AgentChatViewModel.proposalExportAspects) {
                ChatAction(title: "\(title) · Pending turns", reason: chat.proposalExportReason) { chat.exportProposal() }
                if let line = chat.editor.pendingExportLine { Text(line).font(.caption).foregroundStyle(.secondary) }
            }
            if let plan = chat.undoConfirmation, plan.turnId == turn.id, !chat.changeCardShowsUndo(plan) {
                AgentUndoConfirmation(chat: chat, plan: plan, agent: agent)
            }
        }
    }

    private var skillDraftActions: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let offer = chat.skillDraftOffer(for: turn) {
                // The draft's own binding asks first, here on its row (#112); Save as skill then shows the price. The click
                // grants exactly the binding shown here.
                ChatAction(title: "Allow \(chat.pricedLabel(for: turn.connector, model: turn.model)) for This Thread", reason: chat.writeReason) {
                    chat.allowPriced(offer, row: turn.id)
                }
                .accessibilityIdentifier("voxclip.chat.allow-skill-draft")
            }
            if let refused = chat.allowRefusalReason(row: turn.id, for: turn.connector, model: turn.model) {
                Text(refused).font(.caption).foregroundStyle(.secondary)
            }
            ChatAction(title: "Save as skill", reason: chat.skillDraftReason(for: turn)) { chat.prepareSkillDraft(turn) }
                .accessibilityIdentifier("voxclip.chat.save-as-skill")
            if chat.skillDraftTurn == turn.id {
                if chat.skillDraftBusy { Text("Drafting skill…").font(.caption).foregroundStyle(.secondary) }
                if let price = chat.skillDraftQuote?.maximumUSD {
                    Text("Billed to your key. Review the draft before saving it.").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        ChatAction(title: "Draft skill · up to \(EditorModel.makeItDollars(price))", reason: chat.skillDraftPriceReason) {
                            chat.confirmSkillDraft()
                        }
                        Button("Not now") { chat.cancelSkillDraftQuote() }.controlSize(.small)
                    }
                }
                if let error = chat.skillDraftError { Text(error).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }

    @FocusState private var returnedRow: ProposalCursor?

    private func changeRow(_ change: AgentChange) -> some View {
        let cursor = ProposalCursor(turnID: turn.id, changeID: change.id)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 6) {
                Text(change.state == .applied ? "✓" : "–").foregroundStyle(.secondary)
                Button {
                    chat.openChangeCard(turnID: turn.id, changeID: change.id, from: .turn)
                } label: { Text(change.label).strikethrough(change.state == .undone) }
                .buttonStyle(.plain)
                .focused($returnedRow, equals: cursor)
                .onChange(of: chat.returnChange, initial: true) { _, target in
                    if target == cursor { returnedRow = cursor }
                }
                .help("Review \(change.label)")
                Spacer(minLength: 0)
                ChatAction(title: "▶", reason: chat.editor.renderTimeline == nil ? "There's nothing to play yet." : nil) { chat.play(change, in: shell) }
                    .accessibilityLabel("Play \(change.label)")
                if change.state == .undone {
                    ChatAction(title: "Redo", reason: chat.redoReason(turn.id, change: change.id)) { chat.redo(turn.id, change: change.id) }
                } else {
                    ChatAction(title: chat.undoTitle(turn.id, change: change.id), reason: chat.undoReason(turn.id, change: change.id)) { chat.undo(turn.id, change: change.id) }
                        .accessibilityLabel("Undo \(change.label)")
                }
            }
            if let clip = chat.clip(for: change), let parts = clip.parts, !parts.isEmpty {
                partsList(parts)
            }
        }.font(.caption)
    }

    private func partsList(_ parts: [ClipPart]) -> some View {
        let clock = ProjectClock.build(chat.editor.project)
        let colors: [Color] = [.blue, .teal, .purple, .orange, .pink]
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 2) {
                ForEach(parts, id: \.id) { part in
                    let region = clock.region(of: part.startWordId)
                    let index = clock.regions.firstIndex { $0.key == region?.key } ?? 0
                    RoundedRectangle(cornerRadius: 2).fill(colors[index % colors.count]).frame(height: 5)
                }
            }.accessibilityHidden(true)
            DisclosureGroup("Why") {
                ForEach(Array(parts.enumerated()), id: \.element.id) { index, part in
                    let label = clock.region(of: part.startWordId).map { chat.editor.recordingLabel($0.key) } ?? "Recording"
                    Text("\(index + 1) · \(label)\(part.takeReason.map { " · " + $0 } ?? "")")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.foregroundStyle(.secondary)
    }

    private func eventCopy(_ event: AgentTurn.Event) -> String {
        switch event.kind {
        case .hand where event.undoName == "Trim part": "You trimmed \(event.target) · \(event.undoName)"
        case .hand: "You edited \(event.target) · \(event.undoName)"
        case .keep: "You kept \(event.target)"
        case .undo: "You undid \(event.target)"
        case .redo: "You redid \(event.target)"
        case .bought: "Bought: \(event.target) · \(AgentChatViewModel.purchaseAmount(event).map(EditorModel.makeItDollars) ?? event.undoName)"
        }
    }
}

@MainActor struct AgentUndoConfirmation: View {
    let chat: AgentChatViewModel
    let plan: AgentTurns.UndoPlan
    let agent: String

    var body: some View {
        let reason = chat.undoConfirmReason(plan)
        Text(plan.conflictingPaths.isEmpty ? "Later changes depend on this turn. Undo Both takes them back too." :
            "You changed this after \(agent) did. Undo Both takes back \(agent)'s change and yours.")
            .font(.caption)
        ForEach(plan.conflictingPaths, id: \.self) { path in
            Text("Current value: \(plan.conflictValue(for: path))").font(.caption)
        }
        HStack {
            Button("Undo Both", role: .destructive) { chat.applyUndo(plan) }
                .disabled(reason != nil)
                .help(reason ?? "")
                .accessibilityHint(reason ?? "")
            Button("Cancel") { chat.cancelUndo() }
        }.controlSize(.small)
        if let reason { Text(reason).font(.caption).foregroundStyle(.secondary) }
    }
}

@MainActor struct ChatAction: View {
    let title: String
    let reason: String?
    /// False where the reason is shown once elsewhere, as on the change card's pinned action row (#114 X9).
    var showsReason = true
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button(action: action) { Text(title).fixedSize(horizontal: false, vertical: true) }
                .controlSize(.small).disabled(reason != nil)
            if showsReason, let reason { Text(reason).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

/// The question a turn ended with sits under that turn, which stays unfolded while the question is open (#114 round 8,
/// r17 R8). Whether it answers follows `questionReason`: another clip's run leaves it answerable, while a run or a waiting
/// request on its own scope blocks it with the reason shown (#112, r17 R5).
@MainActor private struct TurnQuestion: View {
    let chat: AgentChatViewModel
    let turn: AgentTurn

    var body: some View {
        if let card = chat.questionCard(for: turn) { AgentChatQuestion(chat: chat, card: card, scopeLabel: chat.scopeLabel(card.scope)) }
    }
}

private func title(_ turn: AgentTurn) -> String { turn.changes.first?.label ?? turn.offers.first?.label ?? "Chat" }

private func state(_ turn: AgentTurn) -> String {
    switch turn.state {
    case .partial: "partly undone"
    case .stopped where turn.isPending: "pending"
    default: turn.state.rawValue
    }
}

func contextLabel(_ context: AgentTurn.Context) -> String {
    switch context.kind {
    case .part: "Part \(context.part ?? 1)"
    case .line: "Line \(context.line ?? 1)"
    case .words: "Selected words"
    case .clip: "Clip"
    case .recording: "Recording"
    case .panel: context.panel?.capitalized ?? "Panel"
    case .laneItem: context.itemKind?.capitalized ?? "Timeline item"
    case .timeRange: "Time range"
    }
}

/// One request the chat didn't send (#112): its text, which the creator can select and copy, its reason, and its own Edit
/// and Dismiss. Edit stays visible, disabled with its reason, while the composer holds a draft. The quote stays through
/// later notices, Keep and Discard.
struct AgentQuoteRow: View {
    let chat: AgentChatViewModel
    let entry: AgentChatViewModel.QuoteEntry
    private enum Action: Hashable { case edit, dismiss }
    @FocusState private var focusedAction: Action?
    @AccessibilityFocusState private var spokenAction: Action?

    var body: some View {
        let editReason = chat.quoteEditReason
        VStack(alignment: .leading, spacing: 4) {
            // #114's notice text and styling (#114 X1, C3) on #112's entry with its own Edit and Dismiss.
            Text(AgentChatSession.notSentNotice([entry.request.text])).font(.caption).foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text(entry.reason).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("Edit") { chat.editQuoted(key: entry.key) }
                    .disabled(editReason != nil)
                    .help(editReason ?? "Put this request back in the composer")
                    .accessibilityLabel("Edit: \(entry.request.text)")
                    .focused($focusedAction, equals: .edit)
                    .accessibilityFocused($spokenAction, equals: .edit)
                Button("Dismiss") { chat.dismissQuoted(key: entry.key) }
                    .accessibilityLabel("Dismiss: \(entry.request.text)")
                    .focused($focusedAction, equals: .dismiss)
                    .accessibilityFocused($spokenAction, equals: .dismiss)
            }
            // The entry before this one was dismissed (#112): its Edit takes focus, or its Dismiss while Edit waits.
            .onChange(of: chat.quoteFocusRevision) { _, _ in
                guard chat.quoteFocusKey == entry.key else { return }
                let action: Action = editReason == nil ? .edit : .dismiss
                focusedAction = action
                spokenAction = action
            }
            .buttonStyle(.link)
            .font(.caption)
            if let editReason {
                Text(editReason).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}
