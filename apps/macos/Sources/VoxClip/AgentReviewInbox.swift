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
                          revising: revisingChange == ProposalCursor(turnID: turn.id, changeID: change.id))
            }
        }
    }

    var safeReviewRows: [ReviewRow] { reviewRows.filter { $0.state == .applied && $0.change.check == nil } }
    var waitingReviewRows: [ReviewRow] { reviewRows.filter { $0.state == .needsYou } }
    var doneReviewRows: [ReviewRow] { reviewRows.filter { $0.state != .needsYou && ($0.state != .applied || $0.change.check != nil) } }
    var visibleReviewRows: [ReviewRow] { waitingReviewRows + safeReviewRows + (reviewDoneOpen ? doneReviewRows : []) }
    var reviewQuestion: AgentChatSession.Question? { if case .question(let question) = status { question } else { nil } }
    var needsYouCount: Int { waitingReviewRows.count + (reviewQuestion == nil ? 0 : 1) }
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                heading("Needs you", chat.needsYouCount)
                if chat.needsYouCount == 0 {
                    Text("Nothing waits on you.").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(chat.waitingReviewRows) { row($0) }
                if let question = chat.reviewQuestion { AgentChatQuestion(chat: chat, question: question, inbox: true) }
                Divider()
                HStack {
                    heading("Safe · Applied", chat.safeReviewRows.count)
                    Spacer()
                    ChatAction(title: "Keep all \(chat.safeReviewRows.count)",
                               reason: chat.reviewEditReason ?? (chat.safeReviewRows.isEmpty ? "No safe changes to keep." : nil)) {
                        chat.keepSafeReviewRows()
                    }
                }
                ForEach(chat.safeReviewRows) { row($0) }
                if case .running(let label, _) = chat.status {
                    heading("Working", 1)
                    HStack {
                        Text("All").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text(label).font(.callout)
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
                                    .mask { Text(label).font(.callout) }
                                    .accessibilityHidden(true)
                                    .allowsHitTesting(false)
                                }
                            }
                        Spacer()
                        ProgressView().controlSize(.small)
                    }
                    .accessibilityElement(children: .combine)
                }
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
            .accessibilityLabel(row.accessibilityLabel(time: time, marker: marker))
            .help(row.change.previousLabel.map { "v\(row.change.reviewVersion - 1) · \($0)" } ?? row.change.label)
        }
        .background(selected ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }
}

@MainActor struct AgentChatQuestion: View {
    let chat: AgentChatViewModel
    let question: AgentChatSession.Question
    var inbox = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                if inbox { Text("All").font(.caption.monospacedDigit()).foregroundStyle(.orange) }
                Text(question.text).font(.callout.weight(.medium))
                if inbox { Spacer(); Text("Needs your answer").font(.caption).foregroundStyle(.orange) }
            }
            ForEach(Array(question.answers.enumerated()), id: \.offset) { index, answer in
                ChatAction(title: "\(String(UnicodeScalar(65 + index) ?? "•")) · \(answer)", reason: chat.disabledReason) {
                    // The answer goes to the question this card shows, once (#114 R2).
                    let turnID = chat.pausedTurnID
                    Task { await chat.answer(answer, toQuestionOf: turnID) }
                }
            }
            // Stop ends the parked turn and keeps its transcript, so the changes waiting on it can be decided (#114 X3).
            ChatAction(title: "Stop", reason: nil) { chat.stop() }
                .accessibilityIdentifier(inbox ? "agent-question-stop-inbox" : "agent-question-stop")
        }
    }
}
