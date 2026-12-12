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
    var reviewQuestion: AgentChatSession.Question? {
        if let first = openQuestions.first { return first.question }
        if case .question(let question) = status { return question }
        return nil
    }
    var needsYouCount: Int {
        let questionCount = openQuestions.isEmpty ? (reviewQuestion == nil ? 0 : 1) : openQuestions.count
        return waitingReviewRows.count + questionCount
    }
    var reviewEditReason: String? { isRunning ? Self.runningEditReason : editor.capabilities.edit ? nil : "This project can't be edited." }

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
        case .kept: return row.keptLabel
        case .undone: return "Undone"
        case .revising: return "Revising…"
        case .needsYou, .applied: break
        }
        let change = row.change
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
                if !chat.openQuestions.isEmpty {
                    ForEach(chat.openQuestions) { paused in
                        AgentChatQuestion(chat: chat, question: paused.question, inbox: true,
                                          turnID: paused.turnID, scopeLabel: chat.scopeLabel(paused.scope))
                    }
                } else if let question = chat.reviewQuestion {
                    AgentChatQuestion(chat: chat, question: question, inbox: true)
                }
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
            HStack {
                heading("Working", running.count)
                if chat.needsResumeQueued, !queued.isEmpty, chat.queueRebindAction == nil {
                    Spacer()
                    ChatAction(title: "Resume", reason: chat.disabledReason) {
                        chat.resumeQueued()
                    }
                    .accessibilityIdentifier("voxclip.chat.working.resume")
                }
            }
            ForEach(running) { item in
                AgentWorkingTurnRowView(chat: chat, row: item, reduceMotion: reduceMotion)
            }
            if chat.queueWaitsForApproval {
                AgentQueueApprovalHeader(chat: chat)
            }
            if !queued.isEmpty, let header = chat.queueRebindHeader, let action = chat.queueRebindAction {
                AgentQueueRebindHeader(chat: chat, header: header, action: action)
            }
            ForEach(queued) { item in
                AgentQueuedWorkingRowView(chat: chat, item: item)
            }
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

/// After Not Now the queue still waits for the thread's spending approval (#112): one line above the queued rows, with the
/// thread's Allow.
@MainActor struct AgentQueueApprovalHeader: View {
    let chat: AgentChatViewModel

    var body: some View {
        HStack(spacing: 6) {
            Text("Waiting for API approval").font(.caption.weight(.medium))
            Text("·").font(.caption).foregroundStyle(.secondary)
            ChatAction(title: "Allow", reason: chat.disabledReason) { Task { await chat.allowWaitingRequests() } }
                .accessibilityIdentifier("voxclip.chat.queue.allow")
            Spacer(minLength: 4)
        }
        .accessibilityElement(children: .contain)
    }
}

/// After a connector switch, the saved queue waits for the creator: one action runs it on the new connector, each request
/// checked there before it goes out (#112).
@MainActor struct AgentQueueRebindHeader: View {
    let chat: AgentChatViewModel
    let header: String
    let action: String

    var body: some View {
        HStack(spacing: 6) {
            Text(header).font(.caption.weight(.medium))
            Text("·").font(.caption).foregroundStyle(.secondary)
            ChatAction(title: action, reason: chat.disabledReason) { chat.resumeQueued() }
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
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(item.workingRowLabel).font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(item.text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    _ = chat.removeQueued(id: item.id)
                } label: {
                    Image(systemName: "xmark").font(.caption2.weight(.semibold))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove \(item.workingRowLabel)")
            }
        }
    }
}

@MainActor struct AgentChatQuestion: View {
    let chat: AgentChatViewModel
    let question: AgentChatSession.Question
    var inbox = false
    var turnID: String? = nil
    var scopeLabel: String = "All"

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                if inbox || turnID != nil {
                    Text(scopeLabel).font(.caption.monospacedDigit()).foregroundStyle(.orange)
                }
                Text(question.text).font(.callout.weight(.medium))
                if inbox { Spacer(); Text("Needs your answer").font(.caption).foregroundStyle(.orange) }
                if let turnID {
                    if !inbox { Spacer(minLength: 4) }
                    // A creator who won't answer can end the turn and free its slot; the transcript stays.
                    Button("Stop") { chat.stopQuestion(turnID: turnID, scopeLabel: scopeLabel) }
                        .controlSize(.small)
                        .accessibilityLabel("Stop \(scopeLabel)")
                }
            }
            ForEach(Array(question.answers.enumerated()), id: \.offset) { index, answer in
                ChatAction(title: "\(String(UnicodeScalar(65 + index) ?? "•")) · \(answer)", reason: chat.disabledReason) {
                    Task {
                        if let turnID { await chat.answerQuestion(turnID: turnID, answer: answer) }
                        else { await chat.send(answer) }
                    }
                }
            }
        }
    }
}
