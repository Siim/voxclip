import SwiftUI
import VoxClipCore
import VoxClipMedia

@MainActor final class FrameMarkComposer {
    struct Entry {
        let aim: AgentAim
        let previous: AgentAim?
        let capture: @MainActor () async throws -> ClipStillFrame
    }

    private var entries: [Entry] = []

    static func showsTool(playing: Bool, hasPicture: Bool) -> Bool { !playing && hasPicture }

    func remember(_ entry: Entry) {
        entries.append(entry)
        if entries.count > 16 { entries.removeFirst() }
    }

    func undo(current: AgentAim?) -> Entry? {
        guard let last = entries.last, last.aim.isSameMark(current) else { return nil }
        return entries.popLast()
    }

    typealias Framing = (controls: ProjectClipControls?, crop: ClipEffect.Rect)

    /// The mark on the viewer: its stored source-space shape drawn through the viewer's current mapping (crop, flip, rotation
    /// and reframing), so it stays on the marked content when that mapping changes.
    static func shown(_ aim: AgentAim?, clip: String?, time: Double, framing: Framing?) -> FrameMark? {
        guard let aim, aim.kind == .mark, aim.clipId == clip, let seconds = aim.seconds, abs(time - seconds) < 0.02,
              let shape = aim.shape, let framing else { return nil }
        return shape.mapped(controls: framing.controls, crop: framing.crop)
    }

    /// The marked picture: the drawn mark's own capture, or for a mark restored from a saved turn the same capture path
    /// run again at Send (`recapture`). Nil when neither can read the frame.
    func image(for aim: AgentAim, recapture: (@MainActor () async throws -> ClipStillFrame)?) async -> LLMImage? {
        guard let capture = entries.last(where: { $0.aim.isSameMark(aim) })?.capture ?? recapture else { return nil }
        do { return try await capture().markedImage(aim) }
        catch { return nil }
    }

    static let keyboardBox = FrameMark.box(.init(x: 0.375, y: 0.375, width: 0.25, height: 0.25))

    static func nudge(_ box: FrameMark, dx: Double, dy: Double, resize: Bool) -> FrameMark {
        guard let rect = box.region else { return keyboardBox }
        if resize { return .box(.init(x: rect.x, y: rect.y, width: rect.width + dx, height: rect.height + dy).clamped) }
        return .box(.init(x: rect.x + dx, y: rect.y + dy, width: rect.width, height: rect.height).clamped)
    }
}

struct PictureMarkTool: View {
    let editor: EditorModel
    @State private var kind: FrameMark.Kind?
    @State private var drawing: FrameMark?
    @State private var points: [FrameMark.Point] = []
    @State private var revision = 0
    @State private var framing: FrameMarkComposer.Framing?
    @FocusState private var focused: Bool

    var body: some View {
        GeometryReader { geometry in
            let shown = drawing ?? FrameMarkComposer.shown(editor.agentChat.aim, clip: editor.renderedActiveClipID, time: editor.playhead, framing: framing)
            ZStack(alignment: .topLeading) {
                if let shown {
                    let path = path(for: shown, size: geometry.size)
                    path.stroke(.black.opacity(0.9), style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                        .overlay { path.stroke(.yellow, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)) }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                if kind != nil {
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { drag in draw(drag, in: geometry.size) }
                            .onEnded { _ in
                                if let drawing { commit(drawing) }
                                points = []
                                drawing = nil
                            })
                        .focusable()
                        .focused($focused)
                        .accessibilityLabel("Mark the picture")
                        .accessibilityHint("Use Return to draw or finish a box, arrow keys to move it, and Shift with arrow keys to resize.")
                        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, .return, .escape, "z"], phases: [.down, .repeat], action: keyPress)
                }
                HStack(spacing: 2) {
                    tool(.box, icon: "rectangle.dashed", name: "Mark with a box")
                    tool(.arrow, icon: "arrow.up.right", name: "Mark with an arrow")
                    tool(.scribble, icon: "scribble", name: "Mark freehand")
                    Button {
                        revision += 1
                        drawing = nil
                        kind = nil
                        if editor.agentChat.aim?.kind == .mark { editor.agentChat.clearAim() }
                    } label: { Image(systemName: "delete.left").frame(width: 26, height: 26) }
                    .accessibilityLabel("Clear picture mark")
                    .accessibilityIdentifier("voxclip.viewer.mark.clear")
                    .disabled(drawing == nil && editor.agentChat.aim?.kind != .mark)
                }
                .buttonStyle(.plain)
                .foregroundStyle(DesignValues.color("overlay.foreground"))
                .padding(2)
                .background(DesignValues.color("overlay.transportOpaque"), in: RoundedRectangle(cornerRadius: 6))
                .padding(8)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Picture mark tools")
            }
        }
        .task(id: framingKey) { await readFraming() }
    }

    /// Whatever moves the picture mapping or the marked frame: a new preview render (crop, flip, rotation or reframing),
    /// the playhead, the clip and the mark.
    private var framingKey: String {
        let aim = editor.agentChat.aim
        guard aim?.kind == .mark else { return "" }
        return "\(editor.previewInstalls)|\(editor.playhead)|\(editor.renderedActiveClipID ?? "")|\(aim?.recordingKey ?? "")|\(aim?.sourceSeconds ?? -1)"
    }

    private func readFraming() async {
        guard let aim = editor.agentChat.aim, aim.kind == .mark, let seconds = aim.seconds, abs(editor.playhead - seconds) < 0.02,
              let capture = editor.nativePreview?.stillCapture() else { framing = nil; return }
        let read = try? await capture().markFraming()
        guard !Task.isCancelled else { return }
        framing = read
    }

    private func tool(_ shape: FrameMark.Kind, icon: String, name: String) -> some View {
        Button {
            revision += 1
            kind = kind == shape ? nil : shape
            drawing = nil
            points = []
            focused = kind != nil
        } label: {
            Image(systemName: icon)
                .frame(width: 26, height: 26)
                .background(kind == shape ? .white.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 4))
        }
        .disabled(!editor.canAskClaude)
        .help(editor.canAskClaude ? name : "Transcribe to mark the picture")
        .accessibilityLabel(name)
        .accessibilityIdentifier("voxclip.viewer.mark.\(shape.rawValue)")
    }

    private func draw(_ drag: DragGesture.Value, in size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        func point(_ location: CGPoint) -> FrameMark.Point {
            .init(x: min(1, max(0, location.x / size.width)), y: min(1, max(0, location.y / size.height)))
        }
        let start = point(drag.startLocation), end = point(drag.location)
        switch kind {
        case .box: drawing = .box(.init(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y)))
        case .arrow: drawing = .arrow(start, end)
        case .scribble:
            if points.isEmpty { points.append(start) }
            if points.count == FrameMark.maximumPoints { points = points.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? $0.element : nil } }
            if points.last != end { points.append(end) }
            drawing = .scribble(points)
        case nil: break
        }
    }

    private func keyPress(_ press: KeyPress) -> KeyPress.Result {
        if press.key == "z", press.modifiers.contains(.command) { editor.agentChat.undoMark(); return .handled }
        if press.key == .escape { kind = nil; drawing = nil; return .handled }
        guard kind == .box else { return .ignored }
        switch press.key {
        case .return:
            if let drawing { commit(drawing); self.drawing = nil } else { drawing = FrameMarkComposer.keyboardBox }
        case .upArrow, .downArrow, .leftArrow, .rightArrow:
            let dx: Double = press.key == .leftArrow ? -0.02 : press.key == .rightArrow ? 0.02 : 0
            let dy: Double = press.key == .upArrow ? -0.02 : press.key == .downArrow ? 0.02 : 0
            drawing = FrameMarkComposer.nudge(drawing ?? FrameMarkComposer.keyboardBox, dx: dx, dy: dy, resize: press.modifiers.contains(.shift))
        default: return .ignored
        }
        return .handled
    }

    private func commit(_ shape: FrameMark) {
        guard let capture = editor.nativePreview?.stillCapture() else { return }
        revision += 1
        let ticket = revision, clip = editor.renderedActiveClipID, time = editor.playhead, project = editor.projectRevision
        let previous = editor.agentChat.aim
        Task { @MainActor in
            guard let still = try? await capture(), let source = try? still.markAim(shape, clipId: clip, seconds: time)?.shape,
                  let aim = AgentAim.mark(clip, seconds: time, shape: source, project: editor.project),
                  ticket == revision, !editor.isPlaying, clip == editor.renderedActiveClipID, time == editor.playhead,
                  project == editor.projectRevision, editor.agentChat.aim == previous else { return }
            let chat = editor.agentChat
            chat.frameMarks.remember(.init(aim: aim, previous: previous, capture: capture))
            chat.aim = aim
            if let label = chat.aimLabel(aim) { AccessibilityNotification.Announcement(label).post() }
            editor.app.shell.focusChat(for: editor, includeSelection: false)
        }
    }

    private func path(for mark: FrameMark, size: CGSize) -> Path {
        Path { path in
            for stroke in mark.strokes {
                path.addLines(stroke.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) })
            }
        }
    }
}
