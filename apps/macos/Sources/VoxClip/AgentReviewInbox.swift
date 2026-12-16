import SwiftUI
import VoxClipCore

extension AppModel {
    var agentReviewLevel: AgentReviewLevel {
        get { AgentReviewLevel(rawValue: string("llm.reviewLevel")) ?? .balanced }
        set { set("llm.reviewLevel", .string(newValue.rawValue)) }
    }
}

extension AgentChatViewModel {
    struct ReviewRow: Identifiable {
        let turnID: String
        let change: AgentChange
        let state: AgentChange.Review
        var revising = false
        var displayState: AgentChange.Review { revising ? .revising : state }
        var keptLabel: String { change.reviewVersion > 1 ? "Kept · v\(change.reviewVersion)" : "Kept" }

        var id: String { "\(turnID)/\(change.id)" }
        var cursor: ProposalCursor { .init(turnID: turnID, changeID: change.id) }

        func accessibilityLabel(time: String, marker: String) -> String {
            let status = switch displayState {
            case .needsYou: "Needs you"
            case .applied: "Applied"
            case .kept: keptLabel
            case .undone: "Undone"
            case .revising: "Revising…"
            }
            return [time, change.label, status, marker == status ? nil : marker, change.check]
                .compactMap { $0 }.joined(separator: ", ")
        }
    }

    var reviewRows: [ReviewRow] {
        turns.flatMap { turn in
            turn.changes.map { change in
                ReviewRow(turnID: turn.id, change: change, state: turn.reviewState(for: change),
                          revising: revisingChanges.contains(ProposalCursor(turnID: turn.id, changeID: change.id)))
            }
        }
    }

    var safeReviewRows: [ReviewRow] { reviewRows.filter { $0.state == .applied && $0.change.check == nil } }
    var waitingReviewRows: [ReviewRow] { reviewRows.filter { $0.state == .needsYou } }
    var doneReviewRows: [ReviewRow] { reviewRows.filter { $0.state != .needsYou && ($0.state != .applied || $0.change.check != nil) } }
    var visibleReviewRows: [ReviewRow] { waitingReviewRows + safeReviewRows + (reviewDoneOpen ? doneReviewRows : []) }
    /// The question cards the review inbox renders, one per question the creator can answer now (#114 V7, r17 R7). One the
    /// chat can't answer now, such as an answer waiting for Allow or held by Stop, stays in the transcript, disabled with its
    /// reason, and isn't listed here.
    var inboxQuestions: [AgentChatActivity.OpenQuestion] { answerableQuestions }
    /// The inbox counts the cards it renders, beside the rows waiting for review (#114 V7, #112).
    var needsYouCount: Int { waitingReviewRows.count + inboxQuestions.count }
    /// Why the creator can't keep, undo or choose now: a turn that can still publish, or a project that can't be edited.
    var reviewEditReason: String? {
        publishReason(to: "change this proposal") ?? (editor.capabilities.edit ? nil : "This project can't be edited.")
    }

    func openReviewRow(_ row: ReviewRow) {
        openChangeCard(row, from: .changes)
    }

    func reviewTime(_ row: ReviewRow) -> String {
        guard let timeline = editor.renderTimeline, let time = affectedTime(for: row.change, on: timeline), time.isFinite else { return "All" }
        let seconds = Int(max(0, time))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    func reviewMarker(_ row: ReviewRow) -> String {
        switch row.displayState {
        case .kept:
            let others = row.change.otherVersionCount
            if others > 0 { return others == 1 ? "1 other version" : "\(others) other versions" }
            return row.keptLabel
        case .undone: return "Undone"
        case .revising: return "Revising…"
        case .needsYou, .applied: break
        }
        let change = row.change
        if change.hasAlternates, let count = change.alternates?.count { return "\(count) versions" }
        if change.reviewVersion > 1 { return "v\(change.reviewVersion)" }
        if change.touches("/motionCues") { return "Zoom" }
        if change.touches("/music") { return "Music" }
        if change.touches("/clipEffects") { return "Effect" }
        let words = change.changedIDs(at: "/edits/cutWordIds")
        let duration = editor.words.filter { words.contains($0.id) }.reduce(0.0) { $0 + $1.end - $1.start }
        if duration > 0 { return String(format: "−%.1f s", duration) }
        return row.state == .needsYou ? "Review" : "Applied"
    }
}

@MainActor struct AgentReviewLevelPicker: View {
    let app: AppModel

    var body: some View {
        Picker("Check with me", selection: Binding(get: { app.agentReviewLevel }, set: { app.agentReviewLevel = $0 })) {
            ForEach(AgentReviewLevel.allCases, id: \.self) { level in Text(level.rawValue.capitalized).tag(level) }
        }
        .pickerStyle(.segmented)
        .controlSize(.small)
    }
}

@MainActor struct AgentReviewHeader: View {
    let chat: AgentChatViewModel

    var body: some View {
        @Bindable var chat = chat
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Picker("Chat view", selection: $chat.reviewTab) {
                    Text("Chat").tag(AgentChatViewModel.ReviewTab.chat)
                    Text("Changes \(chat.needsYouCount)").tag(AgentChatViewModel.ReviewTab.changes)
                        .accessibilityLabel("Changes, \(chat.needsYouCount) need you")
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                if let title = chat.editor.activeClip?.title {
                    Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            AgentReviewLevelPicker(app: chat.editor.app)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .onChange(of: chat.needsYouCount) { _, count in
            chat.editor.announce("Changes: \(count) need you.", priority: .low)
        }
    }
}

@MainActor struct AgentReviewInbox: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var chat: AgentChatViewModel
    @FocusState private var returnedRow: ProposalCursor?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                heading("Needs you", chat.needsYouCount)
                if chat.needsYouCount == 0 {
                    Text("Nothing waits on you.").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(chat.waitingReviewRows) { row($0) }
                ForEach(chat.inboxQuestions) { card in
                    AgentChatQuestion(chat: chat, card: card, inbox: true, scopeLabel: chat.scopeLabel(card.scope))
                }
                Divider()
                HStack {
                    heading("Safe · Applied", chat.safeReviewRows.count)
                    Spacer()
                    ChatAction(title: "Keep safe · \(chat.safeReviewRows.count)",
                               reason: chat.reviewEditReason ?? (chat.safeReviewRows.isEmpty ? "No safe changes to keep." : nil)) {
                        chat.keepSafeReviewRows()
                    }
                }
                ForEach(chat.safeReviewRows) { row($0) }
                workingSection
                DisclosureGroup(isExpanded: $chat.reviewDoneOpen) {
                    ForEach(chat.doneReviewRows) { row($0) }
                } label: { heading("Done", chat.doneReviewRows.count) }
                if let notice = chat.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            }
            .padding(12)
        }
        .accessibilityLabel("Changes")
        .onKeyPress(.upArrow) { step(-1) }
        .onKeyPress(.downArrow) { step(1) }
    }

    @ViewBuilder private var workingSection: some View {
        let running = chat.workingRows
        let queued = chat.queuedBubbles
        if !running.isEmpty || !queued.isEmpty {
            heading("Working", running.count)
            AgentActivityRows(chat: chat, reduceMotion: reduceMotion)
        } else if case .running(let label, _) = chat.status {
            heading("Working", 1)
            HStack {
                Text("All").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                AgentShimmerText(text: label.isEmpty ? "Working…" : label, reduceMotion: reduceMotion)
                Spacer()
                ProgressView().controlSize(.small)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func heading(_ title: String, _ count: Int) -> some View {
        Text("\(title) \(count)").font(.caption.weight(.semibold)).textCase(.uppercase).accessibilityAddTraits(.isHeader)
    }

    private func step(_ offset: Int) -> KeyPress.Result {
        let rows = chat.visibleReviewRows
        let selected = rows.firstIndex { $0.cursor == chat.proposalCursor }
        let next = selected.map { $0 + offset } ?? (offset > 0 ? 0 : rows.count - 1)
        guard rows.indices.contains(next) else { return .ignored }
        chat.openReviewRow(rows[next])
        return .handled
    }

    private func row(_ row: AgentChatViewModel.ReviewRow) -> some View {
        let selected = row.cursor == chat.proposalCursor
        let marker = chat.reviewMarker(row)
        let time = chat.reviewTime(row)
        return VStack(alignment: .leading, spacing: 4) {
            Button { chat.openReviewRow(row) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(time).font(.caption.monospacedDigit())
                            .foregroundStyle(row.state == .needsYou ? Color.orange : Color.secondary)
                            .frame(width: 38, alignment: .leading)
                        Text(row.change.label).lineLimit(1)
                        Spacer()
                        Text(marker).font(.caption).foregroundStyle(.secondary)
                    }
                    if let reason = row.change.check {
                        Text(reason).font(.caption).foregroundStyle(.secondary).padding(.leading, 46)
                    }
                }
                .padding(5).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($returnedRow, equals: row.cursor)
            .onAppear { if chat.returnChange == row.cursor { returnedRow = row.cursor } }
            .accessibilityLabel(row.accessibilityLabel(time: time, marker: marker))
            .help(row.change.previousLabel.map { "v\(row.change.reviewVersion - 1) · \($0)" } ?? row.change.label)
        }
        .background(selected ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }
}

@MainActor struct AgentShimmerText: View {
    let text: String
    let reduceMotion: Bool

    var body: some View {
        Text(text).font(.callout)
            .foregroundStyle(reduceMotion ? Color.primary : Color.secondary)
            .overlay {
                if !reduceMotion {
                    GeometryReader { geometry in
                        LinearGradient(colors: [.clear, .primary, .clear],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: geometry.size.width / 2)
                            .phaseAnimator([false, true]) { stripe, arrived in
                                stripe.offset(x: geometry.size.width * (arrived ? 1 : -0.5))
                            } animation: { arrived in
                                arrived ? .linear(duration: 1.7) : .linear(duration: 0)
                            }
                    }
                    .mask { Text(text).font(.callout) }
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                }
            }
    }
}

/// The one activity list Chat and Changes both show. Focus stays on the next row after ×, or returns to the composer.
@MainActor struct AgentActivityRows: View {
    let chat: AgentChatViewModel
    let reduceMotion: Bool
    @FocusState private var focusedRow: String?

    var body: some View {
        ForEach(chat.activityList) { item in
            row(item)
                .focused($focusedRow, equals: item.id)
        }
        .onChange(of: chat.activityFocus) { _, focus in
            switch focus {
            case .row(let id): focusedRow = id
            case .composer: chat.focusComposer(includeSelection: false)
            case nil: break
            }
        }
    }

    @ViewBuilder private func row(_ item: AgentChatViewModel.ActivityItem) -> some View {
        switch item.body {
        case .running(let running):
            AgentWorkingTurnRowView(chat: chat, row: running, reduceMotion: reduceMotion)
        case .waiting(let waiting):
            AgentQueuedWorkingRowView(chat: chat, item: waiting)
        case .runOn(let runOn):
            AgentQueueRunOnHeader(chat: chat, runOn: runOn)
        }
    }
}

@MainActor struct AgentWorkingTurnRowView: View {
    let chat: AgentChatViewModel
    let row: AgentChatViewModel.WorkingTurnRow
    let reduceMotion: Bool

    var body: some View {
        HStack(spacing: 6) {
            Text(row.scopeLabel).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            AgentShimmerText(text: row.label, reduceMotion: reduceMotion)
                .lineLimit(1)
            Spacer(minLength: 4)
            ProgressView().controlSize(.small)
            Button(row.stopping ? "Stopping…" : "Stop") {
                chat.stop(turnID: row.id)
            }
            .controlSize(.small)
            .disabled(row.stopping)
            .accessibilityLabel("Stop \(row.scopeLabel)")
        }
        .accessibilityElement(children: .contain)
    }
}

/// The saved queue waits for the creator (#112): one line above the queued rows names the agent it would run on, with one
/// action that runs it there. The action carries the binding this line showed, so an agent changed since is refused.
@MainActor struct AgentQueueRunOnHeader: View {
    let chat: AgentChatViewModel
    let runOn: AgentChatViewModel.QueueRunOn

    var body: some View {
        HStack(spacing: 6) {
            if let header = runOn.header {
                Text(header).font(.caption.weight(.medium))
                Text("·").font(.caption).foregroundStyle(.secondary)
            }
            ChatAction(title: runOn.action, reason: chat.disabledReason) { chat.resumeQueued(binding: runOn.binding) }
                .accessibilityIdentifier("voxclip.chat.queue.runOn")
            Spacer(minLength: 4)
        }
        .accessibilityElement(children: .contain)
    }
}

@MainActor struct AgentQueuedWorkingRowView: View {
    let chat: AgentChatViewModel
    let item: AgentChatViewModel.QueuedBubble

    var body: some View {
        let reason = chat.removeQueuedReason(id: item.id)
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let skill = item.skillName {
                    Text("/\(skill)").font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                if let kit = item.styleKitName {
                    Text("@\(kit)").font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                Text(item.text).font(.callout).lineLimit(2)
                Spacer(minLength: 4)
                Button {
                    _ = chat.removeQueued(id: item.id)
                } label: {
                    Image(systemName: "xmark").font(.caption2.weight(.semibold))
                }
                .buttonStyle(.plain)
                .disabled(reason != nil)
                .help(reason ?? "Remove \(item.statusLabel) \(item.scopeLabel)")
                .accessibilityLabel("Remove \(item.statusLabel) \(item.scopeLabel)")
                .accessibilityHint(reason ?? "")
                .accessibilityIdentifier("voxclip.chat.activity.\(item.id).remove")
            }
            HStack(spacing: 6) {
                Text(item.statusLabel).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Text("·").font(.caption).foregroundStyle(.secondary)
                Text(item.scopeLabel).font(.caption).foregroundStyle(.secondary)
            }
            if let reason {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voxclip.chat.activity.\(item.id)")
    }
}

@MainActor struct AgentChatQuestion: View {
    let chat: AgentChatViewModel
    /// The open question this card answers: each card answers its own question, on its own clip (#114, #112).
    let card: AgentChatActivity.OpenQuestion
    var inbox = false
    var scopeLabel: String = "All"

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                // The clip label always shows, so two clips' questions are told apart (#112).
                Text(scopeLabel).font(.caption.monospacedDigit()).foregroundStyle(.orange)
                Text(card.question.text).font(.callout.weight(.medium))
                if inbox { Spacer(); Text("Needs your answer").font(.caption).foregroundStyle(.orange) }
            }
            ForEach(Array(card.question.answers.enumerated()), id: \.offset) { index, answer in
                // An answer is an ordinary request that carries its question; the card answers only while its question is open
                // and nothing waits on its scope (#114 R2, round 8; #112).
                ChatAction(title: "\(String(UnicodeScalar(65 + index) ?? "•")) · \(answer)", reason: chat.questionReason(for: card)) {
                    Task { await chat.answer(answer, to: card.turn) }
                }
            }
        }
    }
}
