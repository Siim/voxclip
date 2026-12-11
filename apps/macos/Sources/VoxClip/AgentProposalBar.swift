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
    let item: TimelineItemID?
    let lane: TimelineItemLane
    let row: Int
    let time: Double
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
    private var proposalChanges: [(turnID: String, change: AgentChange)] {
        turns.filter(\.isPending).flatMap { turn in
            turn.changes.filter { !turn.isIndividuallyKept($0) }.map { (turn.id, $0) }
        }
    }

    private func proposalIndex(in changes: [(turnID: String, change: AgentChange)]) -> Int {
        changes.firstIndex { $0.turnID == proposalCursor?.turnID && $0.change.id == proposalCursor?.changeID }
            ?? changes.firstIndex { $0.turnID == changes.last?.turnID } ?? 0
    }

    var proposalBar: ProposalBarState? {
        let changes = proposalChanges
        guard let turn = newestProposal, let last = changes.last else { return nil }
        let label = turn.summary.isEmpty ? (turn.changes.first?.label ?? last.change.label) : turn.summary
        return ProposalBarState(title: label, index: proposalIndex(in: changes), changeCount: changes.count, turnCount: pendingCount)
    }

    var proposalKeepReason: String? {
        if isRunning { return "Stop the running turn to keep these changes." }
        guard editor.capabilities.edit else { return "This project can't be edited." }
        // Keep (or Keep All) would resolve a row a Revise turn is still waiting to replace (#114 W3).
        return pendingCount > 1 ? keepAllWaitReason : newestProposal.flatMap { revisionWaitReason($0.id, change: nil) }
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
        let changes = proposalChanges
        let index = proposalIndex(in: changes) + offset
        guard changes.indices.contains(index) else { return }
        let (turnID, change) = changes[index]
        revealProposal(turnID: turnID, change: change)
    }

    func revealProposal(turnID: String, change: AgentChange) {
        let cursor = ProposalCursor(turnID: turnID, changeID: change.id)
        proposalCursor = cursor
        let project = editor.project
        let staged = change.state == .undone ? try? AgentTurns.redo(project, turnId: turnID, changeId: change.id) : nil
        let target = staged ?? project
        // The change's own clip, as on Windows: its row's clip, or the clip of what it touches now or, for an item it deleted,
        // before the change. Before/After then plays that clip whichever clip was active.
        func owner(in display: Project) -> String? {
            display.music.first { change.touches("/music", id: $0.id) }?.clipId
                ?? display.clipEffects.first { change.touches("/clipEffects", id: $0.id) }?.clipId
                ?? display.motionCues.first { change.touches("/motionCues", id: $0.id) }?.clipID
        }
        let earlier = { try? AgentTurns.undo(project, plan: AgentTurns.planUndo(project, turnId: turnID, changeId: change.id)) }
        let scope = change.clipId.flatMap { id in project.edits.clips.contains { $0.id == id } ? id : nil }
            ?? clip(for: change)?.id
            ?? owner(in: target)
            ?? (staged == nil ? earlier().flatMap(owner(in:)) : nil)
            ?? project.edits.clips.first { change.touchesCaptions(in: $0.id) && !change.touchesCaptions(in: nil) }?.id
        if let scope, scope != editor.activeClip?.id,
           let clip = project.edits.clips.first(where: { $0.id == scope }) { editor.activate(clip) }
        let active = editor.activeClip?.id
        let axis = editor.timelineAxis
        let item = editor.itemEditPlan.flatMap { plan in
            TimelineItems.layout(project: project, plan: plan, scope: active, axis: axis).items.first {
                change.touchesItem($0.id, scope: active, project: project)
            }
        }
        let display = item.map { item in
            let story = editor.storyTimeline
            var partRange: Range<Double>?
            if case .part(let id) = item.id, let position = editor.activeClip?.parts?.firstIndex(where: { $0.id == id }) {
                partRange = story?.markers(on: axis, pieces: editor.timelinePieces).first { $0.position == position }?.range
            }
            return editor.timelineItemDisplay(item, axis: axis, story: story, partRange: partRange)
        }
        let ghost = item == nil ? editor.timelineAgentGhost(matching: cursor) : nil
        let speech = item == nil && ghost == nil ? affectedSpeech(for: change) : []
        let anchor = speech.map { (time: editor.timelineTime(source: $0.source, on: axis), wordID: $0.wordID) }
            .min { $0.time < $1.time }
        let lane = item?.lane ?? ghost?.lane ?? (change.touchesCaptions(in: active) ? .captions : change.touches("/music") ? .music
            : change.touches("/clipEffects") || change.touches("/motionCues") ? .effects : .video)
        let time = display?.ranges.first?.start ?? display?.marker ?? ghost?.ranges.first?.start ?? anchor?.time
            ?? editor.timelineTime(source: item?.sourceAnchor ?? editor.scopeSourceRange?.lowerBound ?? editor.sourceTime, on: axis)
        if item != nil { editor.timelineKeyframeFocus = nil }
        editor.selectTimelineItems(item.map { [$0.id] } ?? [])
        proposalFocus = ProposalFocus(item: item?.id, lane: lane, row: item?.row ?? ghost?.row ?? 0, time: time)
        editor.seekTimeline(time, on: axis, exact: true)
        if let wordID = anchor?.wordID {
            editor.selectedWordIDs = Set(speech.compactMap(\.wordID))
            if editor.hasSeveralRecordings, let recording = editor.recordingClock?.region(of: wordID) {
                editor.chooseRecordingTranscript(.recording(recording.key), scrollTo: wordID)
            } else {
                editor.outlineScrollWordID = wordID
                editor.scopeScrollRevision += 1
            }
        }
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
                        .disabled(bar.previousReason != nil)
                    if !compact { Text(bar.countLabel).monospacedDigit().fixedSize() }
                    Button { chat.stepProposal(1) } label: { Image(systemName: "arrowtriangle.right.fill") }
                        .accessibilityLabel("Next change")
                        .disabled(bar.nextReason != nil)
                    Button(bar.turnCount > 1 ? "Keep All" : "Keep") { chat.keepProposal() }
                        .disabled(chat.proposalKeepReason != nil)
                        .help(chat.proposalKeepReason ?? (bar.turnCount > 1 ? "Keep all pending turns" : "Keep this turn"))
                    Button("Undo") { chat.undoProposal() }.disabled(chat.proposalUndoReason != nil)
                }.frame(minHeight: 26)
                ForEach(Set([bar.previousReason, bar.nextReason, chat.proposalKeepReason, chat.proposalUndoReason]
                    .compactMap { $0 }).sorted(), id: \.self) { reason in
                    Text(reason).foregroundStyle(.secondary)
                }
                if let plan = chat.undoConfirmation, let turn = chat.turns.last(where: \.isPending), plan.turnId == turn.id,
                   !chat.changeCardShowsUndo(plan) {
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
