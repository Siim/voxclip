import SwiftUI
import VoxClipCore

/// Shared by inline chat effect cards and the timeline. The stored effect is the editing target.
@MainActor struct ProjectEffectControls: View {
    let model: EditorModel
    let effect: ClipEffect
    let title: String
    var viewerHandles = false
    var agentCard: AgentEffectCard? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: VCTokens.spacingRowGap) {
            nudgeRow("Start", effect.start, start: true)
            if effect.kind != .sound {
                nudgeRow("End", effect.end, start: false)
            }
            if effect.kind.usesText, effect.kind != .sticker {
                AskClaudeTextEditor(text: effect.text ?? "") { text in
                    if agentCard != nil { model.agentChat.applyEffectText(text) }
                    else { apply { $0.text = text } }
                }
            }
            if effect.kind.usesPosition {
                Picker("Position", selection: Binding(get: { effect.position ?? .top }, set: { value in
                    if agentCard != nil { model.agentChat.setEffectPlacement(value) }
                    else { apply { $0.position = value } }
                })) {
                    ForEach(Self.positions(effect.kind), id: \.self) { Text(Self.positionName($0)).tag($0) }
                }
                .frame(height: 24).accessibilityIdentifier("voxclip.askClaude.position")
            }
            if effect.kind == .sticker {
                Stepper("Size \(Int(((effect.scale ?? 1) * 100).rounded()))%", value: Binding(get: { effect.scale ?? 1 }, set: { value in
                    if agentCard != nil { model.agentChat.setEffectEmojiSize(value) }
                    else { apply { $0.scale = value } }
                }), in: ClipEffect.scaleRange, step: 0.25)
            }
            if effect.kind.usesRect {
                rectNudges
                if viewerHandles {
                    Text("Drag the box to move it, or drag a corner to resize.").font(.caption)
                }
            }
            if effect.kind.isTracked {
                Picker("Follow", selection: Binding(get: { effect.tracking ?? ClipEffect.Tracking.none }, set: { value in
                    model.retrackProjectEffect(effect, tracking: value, agentCard: agentCard)
                })) {
                    Text("Hold still").tag(ClipEffect.Tracking.none)
                    Text("A face").tag(ClipEffect.Tracking.face)
                    Text("The moving subject").tag(ClipEffect.Tracking.saliency)
                }
                .frame(height: 24).accessibilityIdentifier("voxclip.askClaude.tracking")
                if let progress = model.effectTrackingProgress {
                    HStack(spacing: VCTokens.spacingLabelGap) {
                        ProgressView().controlSize(.small)
                        Text(progress).font(.caption).foregroundStyle(DesignValues.color("text.secondary"))
                    }
                }
            }
            if effect.kind == .sound, let sound = effect.sound, sound.id != nil || agentCard != nil {
                let id = sound.id ?? ""
                Picker("Sound", selection: Binding(get: { id }, set: { value in
                    if agentCard != nil { model.agentChat.chooseBundledEffectSound(value) }
                    else if let bundled = AskClaudeValidator.bundledSound(value) { apply { $0.sound = bundled } }
                })) {
                    if id.isEmpty { Text(sound.title).tag("") }
                    ForEach(ClipEffect.bundledSoundIDs, id: \.self) { Text($0.capitalized).tag($0) }
                }
                .frame(height: 24)
                if agentCard != nil { Text("The end follows the sound’s duration.").font(.caption) }
            }
        }
        .padding(VCTokens.spacingCardPadding)
        .background(DesignValues.color("bg.window"), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Adjust \(title)")
        .accessibilityIdentifier("voxclip.askClaude.adjuster")
    }

    private func apply(_ change: (inout ClipEffect) -> Void) {
        model.adjustProjectEffect(effect, agentCard: agentCard, change)
    }

    private func nudgeRow(_ title: String, _ value: Double, start: Bool) -> some View {
        HStack(spacing: VCTokens.spacingRowGap) {
            Text(title).foregroundStyle(DesignValues.color("text.secondary")).frame(width: 44, alignment: .leading)
            Text(String(format: "%.2f s", value)).font(DesignValues.mono(11)).frame(width: 64, alignment: .leading)
            Button { nudgeTime(start: start, steps: -1) } label: { Image(systemName: "minus") }.buttonStyle(.borderless)
                .accessibilityLabel("\(title) earlier by a tenth of a second")
            Button { nudgeTime(start: start, steps: 1) } label: { Image(systemName: "plus") }.buttonStyle(.borderless)
                .accessibilityLabel("\(title) later by a tenth of a second")
        }
        .frame(height: 24)
    }

    private func nudgeTime(start: Bool, steps: Int) {
        if agentCard != nil { model.agentChat.nudgeEffectBoundary(start: start, steps: steps) }
        else {
            apply {
                if start { $0.start += Double(steps) * 0.1 }
                else { $0.end += Double(steps) * 0.1 }
            }
        }
    }

    private var rectNudges: some View {
        HStack(spacing: VCTokens.spacingLabelGap) {
            Text("Box").foregroundStyle(DesignValues.color("text.secondary")).frame(width: 44, alignment: .leading)
            ForEach([("arrow.left", "left", -0.02, 0.0), ("arrow.right", "right", 0.02, 0.0), ("arrow.up", "up", 0.0, -0.02), ("arrow.down", "down", 0.0, 0.02)], id: \.1) { item in
                Button {
                    if agentCard != nil { model.agentChat.moveEffectBox(horizontal: item.2, vertical: item.3) }
                    else {
                        let transform = effect.clipId.flatMap { ClipControlsProject.controls(for: $0, in: model.project) }
                        apply { current in
                            guard let rect = current.rect(at: model.sourceTime) ?? current.rect else { return }
                            var shown = transform?.mapRect(rect) ?? rect
                            shown.x += item.2
                            shown.y += item.3
                            current.rect = transform?.unmapRect(shown.clamped) ?? shown.clamped
                        }
                    }
                } label: { Image(systemName: item.0) }.buttonStyle(.borderless).accessibilityLabel("Move the box \(item.1)")
            }
            Button {
                if agentCard != nil { model.agentChat.scaleEffectBox(factor: 0.9) }
                else { apply { $0.rect = ($0.rect(at: model.sourceTime) ?? $0.rect).map { Self.scaled($0, 0.9) } } }
            } label: { Image(systemName: "minus.magnifyingglass") }
                .buttonStyle(.borderless).accessibilityLabel("Make the box smaller")
            Button {
                if agentCard != nil { model.agentChat.scaleEffectBox(factor: 1.1) }
                else { apply { $0.rect = ($0.rect(at: model.sourceTime) ?? $0.rect).map { Self.scaled($0, 1.1) } } }
            } label: { Image(systemName: "plus.magnifyingglass") }
                .buttonStyle(.borderless).accessibilityLabel("Make the box bigger")
        }
        .frame(height: 24)
    }

    static func scaled(_ rect: ClipEffect.Rect, _ factor: Double) -> ClipEffect.Rect {
        let width = rect.width * factor, height = rect.height * factor
        return ClipEffect.Rect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height).clamped
    }

    static func positions(_ kind: ClipEffect.Kind) -> [ClipEffect.Position] {
        switch kind {
        case .title: [.top, .center, .bottom]
        case .lowerThird: [.bottom, .bottomLeft, .bottomRight]
        case .progress: [.top, .bottom]
        default: [.topLeft, .topRight, .center, .bottomLeft, .bottomRight]
        }
    }

    static func positionName(_ position: ClipEffect.Position) -> String {
        switch position {
        case .top: "Top"; case .center: "Centre"; case .bottom: "Bottom"; case .topLeft: "Top left"; case .topRight: "Top right"
        case .bottomLeft: "Bottom left"; case .bottomRight: "Bottom right"
        }
    }
}

/// The overlay text editor: commits on Return, as one undo step.
@MainActor private struct AskClaudeTextEditor: View {
    let text: String
    let commit: (String) -> Void
    @State private var draft: String
    init(text: String, commit: @escaping (String) -> Void) {
        self.text = text; self.commit = commit; _draft = State(initialValue: text)
    }
    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool { !trimmed.isEmpty && trimmed.unicodeScalars.count <= ClipEffect.maximumTitleScalars && !trimmed.unicodeScalars.contains { $0.properties.generalCategory == .control } }
    private func apply() { if valid { commit(trimmed); draft = trimmed } }
    var body: some View {
        HStack {
            TextField("Title text", text: $draft).textFieldStyle(.roundedBorder).onSubmit(apply)
                .accessibilityLabel("Overlay text").accessibilityIdentifier("voxclip.askClaude.text")
            Button("Apply", action: apply).disabled(!valid || trimmed == text)
        }
        .onChange(of: text) { _, value in draft = value }
    }
}

/// While a blur, pixelate, arrow or circle is being adjusted in chat, its box draws on the viewer and drags to move or
/// resizes from its corners (one undo step on release). The box maps through the open clip's flip and quarter turns
/// (`ProjectClipControls.mapRect`) and the same crop as the export, so it sits on the rendered effect; a drag maps back
/// to the rect as filmed, which is what is stored.
@MainActor struct AskClaudeRectOverlay: View {
    let model: EditorModel
    let stage: CGSize
    @State private var offset: CGSize = .zero
    @State private var resizing: (Corner, CGSize)?
    @FocusState private var boxFocused: Bool

    private enum Corner: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight

        var left: Bool { self == .topLeft || self == .bottomLeft }
        var top: Bool { self == .topLeft || self == .topRight }
        var label: String { "\(top ? "top" : "bottom") \(left ? "left" : "right")" }
    }

    private var chatCard: AgentEffectCard? {
        guard let card = model.agentChat.adjustingEffectCard, card.effect?.kind.usesRect == true,
              card.clipID == model.renderedActiveClipID, model.agentChat.effectAdjustmentReason(card) == nil else { return nil }
        return card
    }

    var body: some View {
        if let card = chatCard, let effect = card.effect,
           let rect = effect.rect(at: model.sourceTime) ?? effect.rect,
           let frame = Self.frame(resizing.map { resized(rect, corner: $0.0, by: $0.1) } ?? rect, project: model.project, stage: stage, clipToStage: resizing == nil) {
            Rectangle()
                .strokeBorder(DesignValues.color("accent.text"), style: StrokeStyle(lineWidth: 2, dash: [6, 3]))
                .background(Color.white.opacity(0.001))
                .frame(width: frame.width, height: frame.height)
                .focusable(true)
                .focused($boxFocused)
                .onTapGesture { boxFocused = true }
                .onMoveCommand(perform: nudge)
                .position(x: frame.midX + offset.width, y: frame.midY + offset.height)
                .gesture(DragGesture()
                    .onChanged { offset = $0.translation; boxFocused = true }
                    .onEnded { value in
                        offset = .zero
                        let moved = Self.dragged(rect, by: value.translation, project: model.project, stage: stage)
                        model.adjustProjectEffect(effect, name: "Move effect box", agentCard: card) { $0.rect = moved }
                    })
                .accessibilityLabel("Effect box; drag to move it")
                .accessibilityIdentifier("voxclip.agentChat.effectBox")
            ForEach(Corner.allCases, id: \.self) { corner in
                Circle().fill(DesignValues.color("accent.text")).frame(width: 8, height: 8)
                    .frame(width: 22, height: 22).contentShape(Rectangle())
                    .position(x: (corner.left ? frame.minX : frame.maxX) + offset.width, y: (corner.top ? frame.minY : frame.maxY) + offset.height)
                    .gesture(DragGesture(coordinateSpace: .global)
                        .onChanged { resizing = (corner, $0.translation); boxFocused = true }
                        .onEnded { value in
                            let result = resized(rect, corner: corner, by: value.translation)
                            resizing = nil
                            model.adjustProjectEffect(effect, name: "Resize effect box", agentCard: card) { $0.rect = result }
                        })
                    .accessibilityLabel("Resize effect box from the \(corner.label)")
            }
        }
    }

    private func nudge(_ direction: MoveCommandDirection) {
        guard chatCard != nil else { return }
        let step = 0.02
        switch direction {
        case .left: model.agentChat.moveEffectBox(horizontal: -step, vertical: 0)
        case .right: model.agentChat.moveEffectBox(horizontal: step, vertical: 0)
        case .up: model.agentChat.moveEffectBox(horizontal: 0, vertical: -step)
        case .down: model.agentChat.moveEffectBox(horizontal: 0, vertical: step)
        @unknown default: break
        }
    }

    private func resized(_ rect: ClipEffect.Rect, corner: Corner, by translation: CGSize) -> ClipEffect.Rect {
        let transform = Self.controls(model.project)
        let scale = Self.pictureScale(project: model.project, stage: stage)
        guard scale.width > 0, scale.height > 0 else { return rect }
        let shown = transform?.mapRect(rect) ?? rect
        let minimum = ClipEffect.minimumRectSide
        let dx = translation.width / scale.width, dy = translation.height / scale.height
        let right = shown.x + shown.width, bottom = shown.y + shown.height
        let x = corner.left ? min(right - minimum, max(0, shown.x + dx)) : shown.x
        let y = corner.top ? min(bottom - minimum, max(0, shown.y + dy)) : shown.y
        let endX = corner.left ? right : max(x + minimum, min(1, right + dx))
        let endY = corner.top ? bottom : max(y + minimum, min(1, bottom + dy))
        let resized = ClipEffect.Rect(x: x, y: y, width: endX - x, height: endY - y)
        return (transform?.unmapRect(resized) ?? resized).clamped
    }

    /// The open clip's controls, which flip and turn the picture the viewer shows; nil on Full Take.
    static func controls(_ project: Project) -> ProjectClipControls? {
        project.edits.activeClipId.flatMap { ClipControlsProject.controls(for: $0, in: project) }
    }

    /// Stage points per unit of picture space: the export crop of the oriented source, turned as the clip turns it, scaled
    /// to the stage.
    static func pictureScale(project: Project, stage: CGSize) -> CGSize {
        let oriented = project.media.source.video.map(OutputSizing.orientedSize) ?? PixelSize(width: 1920, height: 1080)
        let source = controls(project)?.isQuarterTurn == true ? PixelSize(width: oriented.height, height: oriented.width) : oriented
        let ratio = ViewerSection.ratio(project)
        let sourceWidth = Double(source.width), sourceHeight = Double(source.height)
        let cropWidth = sourceWidth / sourceHeight > ratio ? sourceHeight * ratio : sourceWidth
        let cropHeight = sourceWidth / sourceHeight > ratio ? sourceHeight : sourceWidth / ratio
        return CGSize(width: stage.width * sourceWidth / cropWidth, height: stage.height * sourceHeight / cropHeight)
    }

    /// A rect of the source as filmed on the stage, top-left origin, where the render draws it; nil when it falls outside
    /// the shown crop (unless `clipToStage` is false during an active corner resize).
    static func frame(_ filmed: ClipEffect.Rect, project: Project, stage: CGSize, clipToStage: Bool = true) -> CGRect? {
        guard stage.width > 0, stage.height > 0 else { return nil }
        let rect = controls(project)?.mapRect(filmed) ?? filmed
        let scale = pictureScale(project: project, stage: stage)
        // The crop is centred, so picture 0.5 sits at the stage's centre.
        let x = stage.width / 2 + (rect.x - 0.5) * scale.width, y = stage.height / 2 + (rect.y - 0.5) * scale.height
        let frame = CGRect(x: x, y: y, width: rect.width * scale.width, height: rect.height * scale.height)
        return !clipToStage || frame.intersects(CGRect(origin: .zero, size: stage)) ? frame : nil
    }

    /// The rect as filmed after its box is dragged by `translation` stage points on the flipped and turned picture,
    /// kept inside the frame.
    static func dragged(_ filmed: ClipEffect.Rect, by translation: CGSize, project: Project, stage: CGSize) -> ClipEffect.Rect {
        let controls = controls(project)
        let scale = pictureScale(project: project, stage: stage)
        guard scale.width > 0, scale.height > 0 else { return filmed }
        var shown = controls?.mapRect(filmed) ?? filmed
        shown.x += translation.width / scale.width
        shown.y += translation.height / scale.height
        return (controls?.unmapRect(shown.clamped) ?? shown.clamped).clamped
    }
}
