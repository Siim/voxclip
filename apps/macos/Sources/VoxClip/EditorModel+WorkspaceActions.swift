import VoxClipCore

extension EditorModel {
    var workspaceEditBlock: String? {
        if !capabilities.writable { return "This project isn't editable." }
        if !capabilities.transcript { return "Transcribe the video first." }
        if !capabilities.media { return "Locate the recording first." }
        return nil
    }

    func workspaceEditReason(_ action: AgentSuggestions.WorkspaceAction, selection: Bool = false) -> String? {
        if let workspaceEditBlock { return workspaceEditBlock }
        if selection && timelineRange != nil { return Self.timelineCutRangeReason }
        let available: Bool = if selection { workspaceSelectionEdit(action) != nil } else {
            switch action {
            case .cutFillers: summary.canCutFillers
            case .tightenPauses: summary.canTighten
            case .tightenScope: canTighten
            case .restoreCuts: summary.hasEdits
            case .findClips, .makeItPostable: false
            }
        }
        if available { return nil }
        return switch action {
        case .cutFillers: "No uncut fillers here."
        case .tightenPauses: "No pauses to tighten here."
        case .tightenScope: "No fillers or pauses to tighten here."
        default: "No cuts to restore here."
        }
    }

    private func workspaceSelectionEdit(_ action: AgentSuggestions.WorkspaceAction) -> EditCommand? {
        func selects(_ pause: Pause) -> Bool {
            if selectedPauseIDs.contains(pause.id) { return true }
            return words.indices.contains(pause.afterIndex) && words.indices.contains(pause.afterIndex + 1)
                && selectedWordIDs.contains(words[pause.afterIndex].id) && selectedWordIDs.contains(words[pause.afterIndex + 1].id)
        }
        let targets: [String]
        switch action {
        case .cutFillers:
            let corrections = project.edits.corrections
            targets = words.filter {
                selectedWordIDs.contains($0.id) && !cutWordIDs.contains($0.id) && isFiller($0, correctedText: corrections[$0.id])
            }.map(\.id)
        case .tightenPauses:
            targets = pauses.filter { selects($0) && !transcriptCutPauseIDs.contains($0.id) }.map(\.id)
        case .restoreCuts:
            let pauses = transcriptPauseIndex.values.filter { selects($0) && transcriptCutPauseIDs.contains($0.id) }
            targets = selectedIDs.filter { cutWordIDs.contains($0) } + pauses.map(\.id).sorted()
        case .tightenScope, .findClips, .makeItPostable:
            return nil
        }
        guard !targets.isEmpty else { return nil }
        return action == .restoreCuts ? .restoreSelection(ids: targets) : .cutSelection(ids: targets)
    }

    func runWorkspaceEdit(_ action: AgentSuggestions.WorkspaceAction, selection: Bool = false) {
        guard workspaceEditReason(action, selection: selection) == nil else { return }
        if action == .tightenScope {
            tighten(scope: project.edits.activeClipId)
            return
        }
        guard let command = selection ? workspaceSelectionEdit(action) : action.edit else { return }
        apply(command, name: action.label)
    }
}
