import SwiftUI
import VoxClipCore
import VoxClipMedia

extension AgentChatViewModel {
    private static let deletedStyleKitReason = "Your style kit was deleted. Pick a kit to save to."

    func styleKitSaveReason(_ card: AgentEffectCard) -> String? {
        if let reason = card.actionReason { return reason }
        guard let snapshot = editor.project.styleKit else { return nil }
        do {
            let library = try editor.app.openStyleKitLibrary()
            return try library.kit(id: snapshot.id) == nil ? Self.deletedStyleKitReason : nil
        } catch { return error.localizedDescription }
    }

    func saveToStyleKit(_ card: AgentEffectCard) -> String {
        if let reason = card.actionReason { return reason }
        do {
            let library = try editor.app.openStyleKitLibrary()
            let snapshot = editor.project.styleKit
            guard let id = snapshot?.id ?? library.defaultID, let kit = try library.kit(id: id) else {
                return snapshot == nil ? "This style kit is no longer in the library." : Self.deletedStyleKitReason
            }
            let saved = try library.update(kit.saving(card))
            editor.app.styleKitRevision += 1
            return "Saved to \(saved.name)"
        } catch { return error.localizedDescription }
    }

    func effectCards(for turn: AgentTurn) -> [AgentEffectCard] {
        _ = editor.projectRevision
        return AgentEffectCard.cards(for: turns.first { $0.id == turn.id } ?? turn, in: editor.project)
    }

    var adjustingEffectCard: AgentEffectCard? {
        _ = editor.projectRevision
        guard let key = effectAdjustment else { return nil }
        return AgentEffectCard.actionable(key, in: editor.project)
    }

    func beginEffectAdjustment(_ card: AgentEffectCard, in shell: WorkspaceShell, detectedFaces: [AskClaudeDetection]? = nil) {
        guard effectAdjustmentReason(card) == nil, let live = AgentEffectCard.actionable(card, in: editor.project) else { return }
        effectDetectGeneration &+= 1
        effectDetectTask?.cancel()
        effectDetectTask = nil
        editor.cancelEffectRetrack()
        effectAdjustment = live
        effectFaces = []
        if live.effect?.kind.usesRect == true {
            shell.choose(live.clipID.map(SidebarItem.clip) ?? .fullTake, byClick: false)
            if !shell.viewerShown { shell.toggleViewer() }
            if let timeline = editor.renderTimeline {
                editor.seekPreview(edited: timeline.mapTime(live.start), source: live.start, on: timeline)
            }
        }
        if let detectedFaces { useEffectFaces(detectedFaces); return }
        guard live.effect?.kind.isTracked == true, editor.mediaResolved,
              editor.project.media.source.video != nil, FileManager.default.fileExists(atPath: editor.sourceURL.path) else { return }
        let url = editor.sourceURL
        let generation = effectDetectGeneration
        effectDetectTask = Task { [weak self] in
            let detections = (try? await ClipEffectVision.detect(source: url, start: live.start, end: live.end)) ?? []
            guard let self, !Task.isCancelled, self.effectDetectGeneration == generation,
                  let active = self.adjustingEffectCard, active.turnID == live.turnID, active.path == live.path,
                  active.start == live.start, active.end == live.end else { return }
            self.effectDetectTask = nil
            self.useEffectFaces(detections)
        }
    }

    private func useEffectFaces(_ detections: [AskClaudeDetection]) {
        effectFaces = detections.filter { $0.kind == .face }.sorted { $0.rect.midX < $1.rect.midX }
    }

    func endEffectAdjustment() {
        effectDetectGeneration &+= 1
        effectDetectTask?.cancel()
        effectDetectTask = nil
        editor.cancelEffectRetrack()
        effectAdjustment = nil
        effectFaces = []
    }

    func effectAdjustmentReason(_ card: AgentEffectCard) -> String? {
        if let reason = card.actionReason { return reason }
        if let reason = publishReason(to: "change this proposal") { return reason }
        return editor.capabilities.edit ? nil : "This project can't be edited."
    }

    func chooseEffectTarget(_ label: String?) {
        guard let card = adjustingEffectCard, effectAdjustmentReason(card) == nil, let effect = card.effect else { return }
        let commit: () -> Void = { [weak self] in self?.markEffectRetargeted(card) }
        if let label {
            guard let face = effectFaces.first(where: { $0.label == label }) else { return }
            editor.retrackProjectEffect(effect, tracking: .face, rect: face.rect, agentCard: card, onCommit: commit)
        } else {
            editor.retrackProjectEffect(effect, tracking: .none, rect: effect.rect(at: editor.sourceTime) ?? effect.rect, agentCard: card, onCommit: commit)
        }
    }

    func scaleEffectBox(factor: Double) {
        editAdjustedEffect { effect in
            guard let rect = effect.rect(at: editor.sourceTime) ?? effect.rect else { return }
            effect.rect = ProjectEffectControls.scaled(rect, factor)
        }
    }

    func moveEffectBox(horizontal: Double, vertical: Double) {
        guard let card = adjustingEffectCard else { return }
        let transform = card.clipID.flatMap { ClipControlsProject.controls(for: $0, in: editor.project) }
        editAdjustedEffect { effect in
            guard let rect = effect.rect(at: editor.sourceTime) ?? effect.rect else { return }
            var shown = transform?.mapRect(rect) ?? rect
            shown.x += horizontal
            shown.y += vertical
            effect.rect = transform?.unmapRect(shown.clamped) ?? shown.clamped
        }
    }

    func nudgeEffectBoundary(start: Bool, steps: Int) {
        editAdjustedEffect { effect in
            let delta = Double(steps) * 0.1
            if start { effect.start += delta }
            else if effect.kind != .sound { effect.end += delta }
        }
    }

    func applyEffectText(_ text: String) {
        editAdjustedEffect { effect in
            if effect.kind.usesText, effect.kind != .sticker { effect.text = text }
        }
    }

    func setEffectPlacement(_ position: ClipEffect.Position) {
        editAdjustedEffect { $0.position = position }
    }

    func setEffectEmojiSize(_ size: Double) {
        editAdjustedEffect {
            if $0.kind == .sticker { $0.scale = min(ClipEffect.scaleRange.upperBound, max(ClipEffect.scaleRange.lowerBound, size)) }
        }
    }

    func chooseBundledEffectSound(_ id: String) {
        guard let sound = AskClaudeValidator.bundledSound(id) else { return }
        editAdjustedEffect { if $0.kind == .sound { $0.sound = sound } }
    }

    private func editAdjustedEffect(_ edit: (inout ClipEffect) -> Void) {
        guard let card = adjustingEffectCard, let effect = card.effect else { return }
        editor.adjustProjectEffect(effect, agentCard: card, edit)
    }

    func editEffectZoom(_ card: AgentEffectCard, in shell: WorkspaceShell) {
        guard effectAdjustmentReason(card) == nil, let live = AgentEffectCard.actionable(card, in: editor.project),
              let motion = live.motion, editor.project.motionCues.contains(where: { $0.id == motion.id }) else { return }
        shell.choose(.clip(motion.clipID), byClick: false)
        guard editor.setScope(motion.clipID), editor.openMotionCueJob(id: motion.id, in: shell) else { return }
        endEffectAdjustment()
    }
}

@MainActor struct AgentChatEffectCardView: View {
    let card: AgentEffectCard
    let chat: AgentChatViewModel
    let shell: WorkspaceShell
    @State private var styleKitNotice: String?

    var body: some View {
        let canSaveToStyleKit = StyleKit.effectPart(card) != nil
        let saveReason = canSaveToStyleKit ? chat.styleKitSaveReason(card) : nil
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(card.title, systemImage: icon).font(.callout.weight(.semibold))
                Spacer(minLength: 4)
                Text(card.state.rawValue.capitalized).font(.caption)
            }
            Text(range).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Text(detail).font(.caption)
            if card.effect?.kind.isTracked == true {
                let changeReason = chat.effectAdjustmentReason(card)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(targetAnnotation).font(.caption).foregroundStyle(.secondary)
                        Button("Change Claude’s choice") { chat.beginEffectAdjustment(card, in: shell) }
                            .buttonStyle(.link).font(.caption).disabled(changeReason != nil)
                            .help(changeReason ?? "Choose a detected face or a free box.")
                    }
                    if let changeReason, changeReason != card.actionReason {
                        Text(changeReason).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 8) { actions }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 6) { actions }
            }
            if isAdjusting && !chat.turnCanPublish && chat.editor.capabilities.edit { inlineControls }
            else if card.motion != nil { motionLink }
            if canSaveToStyleKit {
                Button("Save this to my style") {
                    styleKitNotice = chat.saveToStyleKit(card)
                }.buttonStyle(.link).font(.caption).disabled(saveReason != nil)
                    .help(saveReason ?? "Save the settings of this effect to the current kit.")
                if let notice = saveReason ?? styleKitNotice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }

    private var range: String { "\(timeLabel(card.start))–\(timeLabel(card.end))" }

    @ViewBuilder private var actions: some View {
        let blocked = card.actionReason
        let unavailable: String? = chat.publishReason(to: "edit effects")
            ?? (!chat.editor.capabilities.edit ? "This project can't be edited." : nil)
        let scope: ExportTarget = card.clipID.map(ExportTarget.clip) ?? .fullEdit
        let playReason = blocked ?? chat.editor.recordingRenderReason(for: scope) ?? chat.editor.playbackRecordingHold ??
            (!chat.editor.capabilities.media ? "Locate the recording to play this effect." : chat.editor.renderTimeline == nil ? "There's nothing to play yet." : nil)
        let keepReason = blocked ?? unavailable ?? (card.state == .kept ? "This effect is kept." : nil)
        let undoReason = blocked ?? unavailable ?? chat.effectUndoReason([card])
        let adjustReason = isAdjusting ? nil : chat.effectAdjustmentReason(card)
        ChatAction(title: "▶ Play", reason: playReason == blocked ? nil : playReason) {
            chat.playEffect(card, in: shell)
        }.disabled(blocked != nil).help(blocked ?? "").accessibilityLabel("Play \(card.title)")
        ChatAction(title: "Keep", reason: keepReason == blocked ? nil : keepReason) {
            chat.keepEffect(card)
        }.disabled(blocked != nil).help(blocked ?? "")
        ChatAction(title: "Undo", reason: undoReason == blocked ? nil : undoReason) {
            chat.undoEffect(card)
        }.disabled(blocked != nil).help(blocked ?? "")
        ChatAction(title: isAdjusting ? "Done" : "Adjust", reason: adjustReason == blocked ? nil : adjustReason) {
            if isAdjusting { chat.endEffectAdjustment() }
            else { chat.beginEffectAdjustment(card, in: shell) }
        }.disabled(!isAdjusting && blocked != nil).help(!isAdjusting ? (blocked ?? "") : "")
    }

    private var isAdjusting: Bool {
        chat.adjustingEffectCard?.turnID == card.turnID && chat.adjustingEffectCard?.id == card.id
    }

    @ViewBuilder private var inlineControls: some View {
        if let effect = card.effect {
            if effect.kind.isTracked {
                Picker("Target", selection: Binding(get: { chosenFace?.label }, set: { chat.chooseEffectTarget($0) })) {
                    Text("Free box").tag(String?.none)
                    ForEach(Array(chat.effectFaces.enumerated()), id: \.element.label) { index, face in
                        Text(faceName(index)).tag(Optional(face.label))
                    }
                }.controlSize(.small)
            }
            ProjectEffectControls(model: chat.editor, effect: effect, title: card.title,
                                  viewerHandles: effect.kind.usesRect, agentCard: card).id(card.id)
        }
        if card.motion != nil {
            Text("Zoom framing and movement are edited in Motion.").font(.caption)
            motionLink
        }
    }

    private var motionLink: some View {
        let reason = chat.effectAdjustmentReason(card)
        return VStack(alignment: .leading, spacing: 2) {
            Button("Edit the zoom in Motion ↗") { chat.editEffectZoom(card, in: shell) }.buttonStyle(.link)
                .disabled(reason != nil).help(reason ?? "Open the existing Motion panel.")
            if let reason, reason != card.actionReason {
                Text(reason).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private var chosenFace: AskClaudeDetection? {
        guard let effect = card.effect, let rect = effect.rect, effect.tracking == .face || !chat.hasRetargetedEffect(card) else { return nil }
        return chat.effectFaces.first { face in
            abs(face.rect.x - rect.x) < 0.02 && abs(face.rect.y - rect.y) < 0.02 &&
            abs(face.rect.width - rect.width) < 0.02 && abs(face.rect.height - rect.height) < 0.02
        }
    }

    private var targetAnnotation: String {
        let choice: String
        if isAdjusting, let chosenFace, let index = chat.effectFaces.firstIndex(of: chosenFace) { choice = "the \(faceName(index).lowercased())" }
        else { choice = card.effect?.tracking == .face ? "a face" : "a box" }
        return chat.hasRetargetedEffect(card) ? "Target: \(choice) ·" : "Claude chose \(choice) ·"
    }

    private func faceName(_ index: Int) -> String {
        switch chat.effectFaces.count {
        case 1: "Face"
        case 2: index == 0 ? "Left face" : "Right face"
        default: "Face \(index + 1)"
        }
    }

    private func timeLabel(_ seconds: Double) -> String {
        let tenths = Int((max(0, seconds.isFinite ? seconds : 0) * 10).rounded())
        return String(format: "%d:%02d.%d", tenths / 600, (tenths / 10) % 60, tenths % 10)
    }

    private var detail: String {
        if card.state == .undone { return "Removed from this turn. Use Edit › Redo to bring it back." }
        if let reason = card.actionReason { return reason }
        if let look = card.catalogueLook { return "\(look.id) · \(look.amount)%" }
        if let effect = card.effect {
            if effect.kind.isTracked {
                switch effect.tracking ?? .none {
                case .face: return "Tracks the face across \(range)"
                case .saliency: return "Tracks the moving subject across \(range)"
                case .none: return "Holds the box still across \(range)"
                }
            }
            if let text = effect.text, let position = effect.position { return "\(text) · \(ProjectEffectControls.positionName(position))" }
            if let sound = effect.sound { return "\(sound.title) · \(sound.source == .bundled ? "Bundled sound" : "Sound")" }
        }
        return card.motion == nil ? "Overlays the selected range" : "Pushes in on the selected range"
    }

    private var icon: String {
        switch card.effect?.kind {
        case .blur, .pixelate: "square.dashed"
        case .sticker: "face.smiling"
        case .sound: "waveform"
        case .title, .lowerThird: "textformat"
        default: "plus.magnifyingglass"
        }
    }
}
