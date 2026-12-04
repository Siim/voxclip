import SwiftUI
import VoxClipCore

struct AgentChatClipCard: Identifiable {
    let id: String
    let title: String
    let meta: String
    let verdict: String?
    let outline: [String]
    let spokenLabel: String
    let actionReason: String?
    let keepReason: String?
    let undoReason: String?
    let playReason: String?
}

extension AgentChatViewModel {
    func clipCards(for turn: AgentTurn) -> [AgentChatClipCard] {
        let turn = turns.first(where: { $0.id == turn.id }) ?? turn
        return (turn.proposedClips ?? []).map { reference in
            guard let clip = editor.project.edits.clips.first(where: { $0.id == reference.id }) else {
                let title = "Clip \(reference.number) · \(reference.title)"
                let reason = "This clip was removed."
                return .init(id: reference.id, title: title, meta: "Removed", verdict: nil, outline: [],
                             spokenLabel: "\(title), removed", actionReason: reason, keepReason: reason, undoReason: reason, playReason: reason)
            }
            let number = editor.clipNumber(clip.id) ?? reference.number
            let title = "Clip \(number) · \(clip.title ?? "Untitled clip")"
            let duration = editor.editedDuration(clip)
            let aspect = editor.project.export.aspect == .source ? "Source" : editor.project.export.aspect.rawValue
            let partCount = clip.playParts.count
            let parts = partCount == 1 ? "1 continuous part" : "\(partCount) parts"
            let pending = editor.isSuggestion(clip.id) || (turn.isPending && reference.wasKept != true)
            let state = editor.workspaceClipState(clip.id, pending: pending).rawValue
            let verdict = clip.listenThrough.map { $0.holdsTogether ? "\($0.label) ✓" : $0.label } ?? "Not checked"
            let words = editor.words
            let outline = (clip.parts ?? []).enumerated().compactMap { offset, part -> String? in
                guard let start = editor.index(part.startWordId), let end = editor.index(part.endWordId), start <= end else { return nil }
                let excerpt = words[start...min(end, start + 7)].map(\.text).joined(separator: " ")
                return "Part \(offset + 1) · \(durationLabel(words[start].start))–\(durationLabel(words[end].end)) · \(part.takeReason ?? excerpt)"
            }
            let editReason = isRunning ? "Stop the running turn to change this proposal." : editor.capabilities.edit ? nil : "This project can't be edited."
            return .init(id: clip.id, title: title, meta: "\(durationLabel(duration)) · \(aspect) · \(parts) · \(state)",
                         verdict: verdict, outline: outline,
                         spokenLabel: "Clip \(number), \(clip.title ?? "Untitled clip"), \(SidebarStyle.spokenDuration(duration)), \(aspect), \(parts), \(state), \(verdict)",
                         actionReason: nil, keepReason: editReason ?? (pending ? nil : "This clip is already kept."),
                         undoReason: editReason,
                         playReason: editor.recordingRenderReason(for: .clip(clip.id)) ?? editor.playbackRecordingHold ??
                            (editor.capabilities.media ? nil : "Locate the recording to play this clip."))
        }
    }

    func keepClip(_ card: AgentChatClipCard) {
        guard card.keepReason == nil, !isRunning, editor.capabilities.edit else { return }
        if let next = editor.project.keepingPendingAgentClip(card.id) {
            if editor.replace(next, name: "Keep clip", fromAgentChat: true) != nil { editor.announce("Clip kept.") }
        } else if editor.isSuggestion(card.id) {
            editor.keep(card.id)
        }
    }

    func undoClip(_ card: AgentChatClipCard) {
        guard card.undoReason == nil, !isRunning, editor.capabilities.edit,
              editor.project.edits.clips.contains(where: { $0.id == card.id }) else { return }
        if editor.isSuggestion(card.id) { editor.dismiss(card.id) } else { editor.removeClip(card.id) }
    }

    func askAboutClip(_ id: String) {
        guard editor.project.edits.clips.contains(where: { $0.id == id }) else { return }
        attach(.init(kind: .clip, clipId: id))
        focusComposer(includeSelection: false)
    }

    func playClip(_ card: AgentChatClipCard, in shell: WorkspaceShell? = nil) {
        guard card.playReason == nil, editor.playbackRecordingHold == nil,
              editor.project.edits.clips.contains(where: { $0.id == card.id }) else { return }
        if let shell {
            if !shell.viewerPaneShown { shell.toggleViewerPane() }
            shell.choose(.clip(card.id), byClick: false)
        }
        editor.playProposedClip(card.id)
    }
}

@MainActor struct AgentChatClipCardView: View {
    let card: AgentChatClipCard
    let chat: AgentChatViewModel
    let shell: WorkspaceShell

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 3) {
                Text(card.title).font(.callout.weight(.semibold))
                Text(card.meta).font(.caption).foregroundStyle(.secondary)
                if let verdict = card.verdict { Text(verdict).font(.caption) }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(card.spokenLabel)
            if !card.outline.isEmpty {
                DisclosureGroup("Story outline") {
                    ForEach(Array(card.outline.enumerated()), id: \.offset) { _, line in Text(line).font(.caption) }
                }
            }
            HStack(alignment: .top, spacing: 8) {
                ChatAction(title: "Keep", reason: card.keepReason) { chat.keepClip(card) }
                ChatAction(title: "Undo", reason: card.undoReason == card.actionReason ? nil : card.undoReason) { chat.undoClip(card) }
                    .disabled(card.actionReason != nil)
                ChatAction(title: "▶ Play", reason: card.playReason == card.actionReason ? nil : card.playReason) {
                    chat.playClip(card, in: shell)
                }
                .disabled(card.actionReason != nil)
            }
            ChatAction(title: "✦ Ask about this clip", reason: nil) { chat.askAboutClip(card.id) }
                .disabled(card.actionReason != nil)
            .help(card.actionReason ?? "")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }
}
