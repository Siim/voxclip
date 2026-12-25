import SwiftUI
import VoxClipCore

enum AgentPreviewMode: String, CaseIterable {
    case before = "Before"
    case proposed = "Proposed"
}

struct AgentPreviewScope {
    let clipID: String?
}

extension EditorModel {
    var changePlaybackLabel: String? {
        guard let row = agentChat.openChange else { return nil }
        if agentPreviewMode == .before { return "Before" }
        if changePreviewCursor == row.cursor, let version = changePreviewAlternateID { return "Preview \(version)" }
        if row.state == .undone { return "Undone" }
        let version = row.change.chosenAlternate.map { " \($0)" } ?? ""
        return (row.state == .kept ? "Kept" : version.isEmpty ? "Proposed" : "Provisional") + version
    }

    var hasAgentPreviewComparison: Bool {
        _ = projectRevision
        return changePreviewCursor != nil || project.agentThread?.turns.contains(where: \.isPending) == true
    }

    var agentPreviewMode: AgentPreviewMode { hasAgentPreviewComparison ? agentPreviewChoice : .proposed }

    var agentPreviewDisabledReason: String? {
        mediaResolved && renderTimeline != nil ? nil : "Locate the recording to compare the preview."
    }

    func setAgentPreviewMode(_ mode: AgentPreviewMode) {
        if changePreviewCursor != nil { endChangePreview() }
        guard hasAgentPreviewComparison, agentPreviewMode != mode else { return }
        if mode == .before {
            guard agentPreviewDisabledReason == nil else { return }
            do { _ = try agentBeforeSnapshot() }
            catch { noteAgentPreviewUnavailable(); return }
        }
        agentPreviewNote = nil
        agentPreviewChoice = mode
        schedulePreviewUpdate(mediaChanged: false)
    }

    func resetAgentPreviewMode() {
        changePreviewCursor = nil
        changePreviewAlternateID = nil
        agentPreviewChoice = .proposed
        agentPreviewNote = nil
    }

    func noteAgentPreviewUnavailable() {
        agentPreviewChoice = .proposed
        agentPreviewNote = "The earlier preview is no longer available."
    }

    func rememberAgentPreviewScopes(in next: Project) {
        let current = Set((project.agentThread?.turns ?? []).filter(\.isPending).map(\.id))
        let nextIDs = Set((next.agentThread?.turns ?? []).filter(\.isPending).map(\.id))
        agentPreviewScopes = agentPreviewScopes.filter { nextIDs.contains($0.key) }
        for id in nextIDs.subtracting(current) {
            agentPreviewScopes[id] = AgentPreviewScope(clipID: project.edits.activeClipId)
        }
    }

    func agentBeforeSnapshot() throws -> EditorRenderSnapshot {
        let current = project
        var before = current
        let pending = (current.agentThread?.turns ?? []).filter(\.isPending)
        if let cursor = changePreviewCursor {
            before = try AgentTurns.undo(current, plan: AgentTurns.planUndo(current, turnId: cursor.turnID, changeId: cursor.changeID))
        } else {
            for turn in pending.reversed() {
                guard before.agentThread?.turns.first(where: { $0.id == turn.id })?.isPending == true else { continue }
                let undo = try AgentTurns.planUndo(before, turnId: turn.id)
                before = try AgentTurns.undo(before, plan: undo, confirmed: true)
            }
        }
        let clipIDs = Set(before.edits.clips.map(\.id))
        let originalScope = pending.first.flatMap { agentPreviewScopes[$0.id] }
        let recovered = originalScope.map(\.clipID) ?? before.edits.activeClipId
        let scope = current.edits.activeClipId.flatMap { clipIDs.contains($0) ? $0 : nil }
            ?? recovered.flatMap { clipIDs.contains($0) ? $0 : nil }
        before = before.scoped(to: scope)
        let plan = try RenderCallerInputs.editPlan(project: before, clipID: scope)
        guard plan.outputSamples > 0 else { throw VoxClipError.everythingCut }
        return EditorRenderSnapshot(project: before, state: editState(in: before), plan: plan,
                                    reduceMotion: EditorAccessibilityPolicy.system.reduceMotion)
    }

    func agentAlternateSnapshot(cursor: ProposalCursor, alternateID: String) throws -> EditorRenderSnapshot {
        let current = project
        var preview = try AgentTurns.previewAlternate(current, turnId: cursor.turnID, changeId: cursor.changeID, alternateId: alternateID)
        let clipIDs = Set(preview.edits.clips.map(\.id))
        let scope = current.edits.activeClipId.flatMap { clipIDs.contains($0) ? $0 : nil } ?? preview.edits.activeClipId
        preview = preview.scoped(to: scope)
        let plan = try RenderCallerInputs.editPlan(project: preview, clipID: scope)
        guard plan.outputSamples > 0 else { throw VoxClipError.everythingCut }
        return EditorRenderSnapshot(project: preview, state: editState(in: preview), plan: plan,
                                    reduceMotion: EditorAccessibilityPolicy.system.reduceMotion)
    }

    /// The export's render request for `clipID` of the chat's `project` (read_frames' finished picture): the same snapshot
    /// and target an export of that clip uses, for a project the editor never shows or saves.
    func finishedRenderRequest(project: Project, clipID: String) async throws -> RenderRequest {
        let scoped = project.scoped(to: clipID)
        let plan = try RenderCallerInputs.editPlan(project: scoped, clipID: clipID)
        guard plan.outputSamples > 0 else { throw VoxClipError.everythingCut }
        let snapshot = EditorRenderSnapshot(project: scoped, state: editState(in: scoped), plan: plan,
                                            reduceMotion: EditorAccessibilityPolicy.system.reduceMotion)
        let styleID = scoped.captionSettings(forClip: clipID).styleId
        guard styleID == "off" || app.styles.contains(where: { $0.id == styleID }) else { throw HarnessFinishedPicture.Failure.captionStyle }
        return try await renderRequest(target: .clip(clipID), snapshot: snapshot, bindsFilesLater: true)
    }

    func changePreviewReason(for cursor: ProposalCursor) -> String? {
        if let row = agentChat.openChange, row.cursor == cursor,
           let version = agentChat.activeAlternate(for: row), !version.hasBoundPatch {
            return agentChat.paidVersions.laterReason(version) ?? "Generate to hear this version first."
        }
        if let reason = agentPreviewDisabledReason { return reason }
        guard let plan = try? AgentTurns.planUndo(project, turnId: cursor.turnID, changeId: cursor.changeID),
              !plan.requiresConfirmation else { return "This change can't be compared on its own." }
        return nil
    }
}

@MainActor struct AgentPreviewComparison: View {
    let model: EditorModel

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Picker("Preview comparison", selection: Binding(get: { model.agentPreviewMode }, set: { model.setAgentPreviewMode($0) })) {
                ForEach(AgentPreviewMode.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .disabled(model.agentPreviewMode == .proposed && model.agentPreviewDisabledReason != nil)
            if let reason = model.agentPreviewDisabledReason ?? model.agentPreviewNote {
                Text(reason).font(.caption).foregroundStyle(DesignValues.marginMeta)
            }
        }
        .controlSize(.small)
        .padding(4)
        .marginCard(in: RoundedRectangle(cornerRadius: 6))
        .padding(8)
    }
}
