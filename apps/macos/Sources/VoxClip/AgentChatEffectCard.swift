import SwiftUI
import VoxClipCore
import VoxClipMedia

extension AgentChatViewModel {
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
        Task { [weak self] in
            let detections = (try? await ClipEffectVision.detect(source: url, start: live.start, end: live.end)) ?? []
            guard let self, self.effectAdjustment == live else { return }
            self.useEffectFaces(detections)
        }
    }

    private func useEffectFaces(_ detections: [AskClaudeDetection]) {
        effectFaces = detections.filter { $0.kind == .face }.sorted { $0.rect.midX < $1.rect.midX }
    }

    func endEffectAdjustment() {
        effectAdjustment = nil
        effectFaces = []
    }

    func effectAdjustmentReason(_ card: AgentEffectCard) -> String? {
        if let reason = card.actionReason { return reason }
        if isRunning { return Self.runningEditReason }
        return editor.capabilities.edit ? nil : "This project can't be edited."
    }

    func chooseEffectTarget(_ label: String?) {
        guard let card = adjustingEffectCard, effectAdjustmentReason(card) == nil, let effect = card.effect else { return }
        if let label {
            guard let face = effectFaces.first(where: { $0.label == label }) else { return }
            editor.retrackProjectEffect(effect, tracking: .face, rect: face.rect, agentCard: card)
        } else {
            editor.retrackProjectEffect(effect, tracking: .none, rect: effect.rect(at: editor.sourceTime) ?? effect.rect, agentCard: card)
        }
    }

    func moveEffectBox(horizontal: Double, vertical: Double) {
        let transform = AskClaudeRectOverlay.controls(editor.project)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(card.title, systemImage: icon).font(.callout.weight(.semibold))
                Spacer(minLength: 4)
                Text(card.state.rawValue.capitalized).font(.caption)
            }
            Text(range).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Text(detail).font(.caption)
            if card.effect?.kind.isTracked == true {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(targetAnnotation).font(.caption).foregroundStyle(.secondary)
                    Button("Change Claude’s choice") { chat.beginEffectAdjustment(card, in: shell) }
                        .buttonStyle(.link).font(.caption).disabled(chat.effectAdjustmentReason(card) != nil)
                        .help(chat.effectAdjustmentReason(card) ?? "Choose a detected face or a free box.")
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 8) { actions }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 6) { actions }
            }
            if isAdjusting { inlineControls }
            else if card.motion != nil { motionLink }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }

    private var range: String { "\(timeLabel(card.start))–\(timeLabel(card.end))" }

    @ViewBuilder private var actions: some View {
        let blocked = card.actionReason
        let unavailable = chat.isRunning ? "Stop the running turn to edit effects."
            : !chat.editor.capabilities.edit ? "This project can't be edited." : nil
        ChatAction(title: "▶ Play", reason: blocked ?? chat.editor.playbackRecordingHold ?? (chat.editor.renderTimeline == nil ? "There's nothing to play yet." : nil)) {
            chat.playEffect(card, in: shell)
        }.accessibilityLabel("Play \(card.title)")
        ChatAction(title: "Keep", reason: blocked ?? unavailable ?? (card.state == .kept ? "This effect is kept." : nil)) {
            chat.keepEffect(card)
        }
        ChatAction(title: "Undo", reason: blocked ?? unavailable ?? chat.effectUndoReason([card])) { chat.undoEffect(card) }
        ChatAction(title: isAdjusting ? "Done" : "Adjust", reason: chat.effectAdjustmentReason(card)) {
            if isAdjusting { chat.endEffectAdjustment() }
            else { chat.beginEffectAdjustment(card, in: shell) }
        }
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
        Button("Edit the zoom in Motion ↗") { chat.editEffectZoom(card, in: shell) }.buttonStyle(.link)
            .disabled(chat.effectAdjustmentReason(card) != nil).help(chat.effectAdjustmentReason(card) ?? "Open the existing Motion panel.")
    }

    private var chosenFace: AskClaudeDetection? {
        guard let effect = card.effect, effect.tracking == .face || effect.track == nil else { return nil }
        return chat.effectFaces.first { $0.rect == effect.rect }
    }

    private var targetAnnotation: String {
        let choice: String
        if isAdjusting, let chosenFace, let index = chat.effectFaces.firstIndex(of: chosenFace) { choice = "the \(faceName(index).lowercased())" }
        else { choice = card.effect?.tracking == .face ? "a face" : "a box" }
        return card.effect?.track == nil ? "Claude chose \(choice) ·" : "Target: \(choice) ·"
    }

    private func faceName(_ index: Int) -> String {
        switch chat.effectFaces.count {
        case 1: "Face"
        case 2: index == 0 ? "Left face" : "Right face"
        default: "Face \(index + 1)"
        }
    }

    private func timeLabel(_ seconds: Double) -> String {
        String(format: "%d:%04.1f", Int(seconds) / 60, seconds.truncatingRemainder(dividingBy: 60))
    }

    private var detail: String {
        if card.state == .undone { return "Removed from this turn. Use Edit › Redo to bring it back." }
        if let reason = card.actionReason { return reason }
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
