import AppKit
import SwiftUI
import Observation
import VoxClipCore

// The v2 timeline panel (ux/v2 notes.md §6, impl-plan V7a, V7b and V9): a 28 pt toolbar over the
// AppKit lanes (TimelineCanvas.swift). It fills the shell's bottom panel, which ⌘J hides.

/// The bottom panel: its toolbar and the lanes. F6 stops here (EditorPaneFocus); ← → and
/// Home / End work from the panel as from the lanes.
@MainActor struct TimelinePanel: View {
    let model: EditorModel
    let shell: WorkspaceShell
    @State private var zoom = TimelineZoom()
    @State private var exportsSelected = false
    var body: some View {
        GeometryReader { geometry in
            let compactEdits = geometry.size.height < 175
            VStack(spacing: 0) {
                TimelineToolbar(model: model, shell: shell, zoom: zoom, exportsSelected: $exportsSelected, compactEdits: compactEdits)
                if exportsSelected { TimelineExportsList(model: model) }
                else {
                    if model.timelineItemSelection.isEmpty, !compactEdits { TimelineEditBar(model: model) }
                    AgentProposalBar(chat: model.agentChat, compact: shell.compactChat)
                    if let row = model.agentChat.openChange { ChangeCardHost(card: AgentEditCard(chat: model.agentChat, row: row)) }
                    TimelineCanvas(model: model, shell: shell, zoom: zoom)
                    if let part = model.selectedStoryJoin {
                        StoryJoinInlineRow(model: model, part: part).id(part.id)
                    }
                    if !model.timelineItemSelection.isEmpty {
                        TimelineItemBar(model: model, zoom: zoom)
                    }
                    if let refusal = model.timelineItemRefusal {
                        Text(refusal).font(VCType.small.font()).foregroundStyle(DesignValues.color("text.secondary"))
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 4)
                            .accessibilityIdentifier("voxclip.timeline.refusal")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(DesignValues.color("bg.window"))
        .modifier(EditorPaneFocus(model: model, pane: .timeline, focusNative: {
            guard !exportsSelected, let canvas = zoom.canvas, let window = canvas.window else { return false }
            return window.makeFirstResponder(canvas)
        }))
        .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end], phases: .down) { press in
            guard !exportsSelected else { return .ignored }
            let code: UInt16 = switch press.key {
            case .leftArrow: 123
            case .rightArrow: 124
            case .home: 115
            default: 119
            }
            guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
            let handled = zoom.canvas?.interaction.key(code, shift: press.modifiers.contains(.shift))
                ?? TimelineInteraction.handleKey(code, shift: press.modifiers.contains(.shift), model: model)
            return handled ? .handled : .ignored
        }
    }
}

@MainActor private struct StoryJoinInlineRow: View {
    let model: EditorModel
    let part: ClipPart
    @State private var duration = ""
    @State private var offset = ""
    @FocusState private var focus: Field?
    private enum Field { case duration, offset }

    var body: some View {
        HStack(spacing: 10) {
            Picker("Join", selection: Binding(get: { part.transition ?? .cut }, set: { kind in
                var change = part
                change.transition = kind == .cut ? nil : kind
                if kind == .cut { change.transitionSeconds = nil }
                model.updateStoryJoin(change)
            })) {
                Text("Cut").tag(JoinTransition.cut)
                Text("Dissolve").tag(JoinTransition.dissolve)
                Text("Dip to black").tag(JoinTransition.dipBlack)
                Text("Dip to white").tag(JoinTransition.dipWhite)
                Text("Push").tag(JoinTransition.push)
                Text("Whip").tag(JoinTransition.whip)
            }.fixedSize()
            HStack(spacing: 4) {
                Text("Duration (s)")
                TextField("Duration in seconds", text: $duration).labelsHidden().frame(width: 50)
                    .focused($focus, equals: .duration).onSubmit { commit(.duration) }
            }
            .disabled(part.transition == nil || part.transition == .cut)
            .help("Choose a transition to set its duration.")
            HStack(spacing: 4) {
                Text("Audio offset (s)")
                TextField("Audio offset in seconds", text: $offset).labelsHidden().frame(width: 52)
                    .focused($focus, equals: .offset).onSubmit { commit(.offset) }
            }.help("Negative starts the next part's audio early. Positive keeps the previous part's audio longer.")
            Spacer(minLength: 0)
            Button("Done") { if let focus { commit(focus) }; model.storyJoinPartID = nil }
        }
        .controlSize(.small).padding(.horizontal, 10).padding(.vertical, 4)
        .disabled(!model.capabilities.edit)
        .help(model.capabilities.edit ? "Edit the join between these parts." : EditorModel.timelineNotReadyReason)
        .accessibilityIdentifier("voxclip.timeline.join.row")
        .onAppear { reset(part) }
        .onChange(of: part) { _, next in reset(next) }
        .onChange(of: focus) { previous, _ in if let previous { commit(previous) } }
    }

    private func reset(_ value: ClipPart) {
        duration = (value.transitionSeconds ?? 0.4).formatted()
        offset = (value.audioOffsetSeconds ?? 0).formatted()
    }

    private func commit(_ field: Field) {
        guard var change = model.selectedStoryJoin, change.id == part.id else { return }
        if field == .duration {
            guard let kind = change.transition, kind != .cut,
                  let value = try? Double(duration, format: .number), value.isFinite else { reset(change); return }
            let bounded = min(1, max(0.2, value))
            change.transitionSeconds = bounded == 0.4 ? nil : bounded
        } else {
            guard let value = try? Double(offset, format: .number), value.isFinite else { reset(change); return }
            let bounded = min(1, max(-1, value))
            change.audioOffsetSeconds = bounded == 0 ? nil : bounded
        }
        model.updateStoryJoin(change)
        reset(change)
    }
}

/// The toolbar (notes.md §6, f1): the TIMELINE tab, Edited / Source, the transport ⏮ ▶ ⏭,
/// the timecode readout, the src TC and the selection's length; Hide (⌘J) at the end.
/// Zoom, track height, snapping and Maximize follow notes.md §6; EXPORTS shares the Explorer ledger. When the
/// panel is too narrow the src TC goes first, then the selection's length (impl-plan §3.5).
@MainActor struct TimelineToolbar: View {
    let model: EditorModel
    let shell: WorkspaceShell
    var zoom = TimelineZoom()
    let compactEdits: Bool
    @Binding var exportsSelected: Bool
    init(model: EditorModel, shell: WorkspaceShell, zoom: TimelineZoom = TimelineZoom(), exportsSelected: Binding<Bool> = .constant(false), compactEdits: Bool = false) {
        self.compactEdits = compactEdits
        self.model = model; self.shell = shell; self.zoom = zoom; _exportsSelected = exportsSelected
    }
    var body: some View {
        GeometryReader { geometry in
        HStack(spacing: 6) {
            panelTab("Timeline", selected: !exportsSelected) { exportsSelected = false }
            panelTab("Exports", selected: exportsSelected) { exportsSelected = true }
            if !exportsSelected {
            Spacer().frame(width: 10)
            TimelineAxisPicker(model: model)
            if compactEdits { TimelineEditBar(model: model, compact: true) }
            else { Spacer().frame(width: 14) }
            TimelineToolbarButton(symbol: "backward.end.fill", name: "Go to start", help: "Go to Start (Home)") { model.seekTimelineBoundary(end: false) }
                .accessibilityIdentifier("voxclip.timeline.start")
            TimelineToolbarButton(symbol: model.isPlaying ? "pause.fill" : "play.fill", name: (model.isPlaying ? EditorIconAction.pause : .play).name,
                                  help: model.playbackRecordingHold ?? "Play/Pause (Space)", primary: true) { model.transport(" ") }
                .disabled(model.playbackRecordingHold != nil).accessibilityHint(model.playbackRecordingHold ?? "")
                .accessibilityIdentifier("voxclip.timeline.play")
            TimelineToolbarButton(symbol: "forward.end.fill", name: "Go to end", help: "Go to End (End)") { model.seekTimelineBoundary(end: true) }
                .accessibilityIdentifier("voxclip.timeline.end")
            Spacer().frame(width: 8)
            TimelineReadout(model: model)
            if geometry.size.width >= 920 {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Spacer().frame(width: 10)
                    TimelineSourceReadout(model: model)
                    Spacer().frame(width: 18)
                    TimelineSelectionLength(model: model)
                }
                HStack(spacing: 6) {
                    Spacer().frame(width: 10)
                    TimelineSelectionLength(model: model)
                }
                Color.clear.frame(width: 0, height: 0)
            }
            .layoutPriority(-1)
            }
            Spacer(minLength: 0)
            // A dragged range: ✦ Ask Claude about it (design.md §6.8). The edit bar has it; a shallow timeline shows it here,
            // only while an exact range or a pause-only drag is set and Claude can act.
            if compactEdits, model.timelineAskClaudeTimeRange != nil {
                Button { model.askClaudeOnTimelineRange() } label: {
                    Text("\u{2726} Ask Claude").font(VCType.small.font(.medium)).padding(.horizontal, VCTokens.spacingRowGap).frame(height: 22)
                        .background(DesignValues.color("bg.selectedRow"), in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .help("Ask Claude about the dragged range")
                .accessibilityLabel("Ask Claude about the selected range")
                .accessibilityIdentifier("voxclip.timeline.askClaude")
            }
            if geometry.size.width >= 720 {
                Button { model.toggleTimelineSnapping() } label: {
                    TimelineSnapGlyph().stroke(DesignValues.color(model.timelineSnapping ? "text.primary" : "text.tertiary"), lineWidth: 1)
                        .frame(width: 12, height: 12).frame(width: 24, height: 22)
                        .background(model.timelineSnapping ? DesignValues.color("bg.selectedRow") : .clear, in: RoundedRectangle(cornerRadius: 5))
                }
                    .buttonStyle(.plain).help(model.timelineSnapHint).accessibilityLabel("Snapping")
                    .accessibilityValue(model.timelineSnapping ? "On" : "Off")
                    .accessibilityIdentifier("voxclip.timeline.snapping")
                    .columnLayoutEvidence("timeline.snapping")
            }
            if geometry.size.width >= 840 {
                Menu {
                    ForEach(TrackHeight.allCases, id: \.self) { height in
                        Button { shell.layout.trackHeight = height } label: {
                            if shell.layout.trackHeight == height { Label(height.label, systemImage: "checkmark") } else { Text(height.label) }
                        }
                    }
                } label: {
                    Image(systemName: "line.3.horizontal").font(.system(size: 12)).frame(width: 24, height: 22)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Track Height (S / M / L)")
                .accessibilityLabel("Track height").accessibilityValue(shell.layout.trackHeight.label)
                .columnLayoutEvidence("timeline.trackHeight")
            }
            TimelineZoomControl(zoom: zoom, slider: geometry.size.width >= (compactEdits ? 880 : 800))
            TimelineToolbarButton(symbol: shell.layout.timelineMaximized ? "chevron.down" : "chevron.up", name: shell.layout.timelineMaximized ? "Restore Timeline" : "Maximize Timeline", help: shell.layout.timelineMaximized ? "Restore Timeline" : "Maximize Timeline") { shell.layout.timelineMaximized.toggle() }
                .accessibilityIdentifier("voxclip.timeline.maximize")
                .columnLayoutEvidence("timeline.maximize")
            } else { Spacer(minLength: 0) }
            TimelineToolbarButton(symbol: "chevron.down.square", name: EditorIconAction.hideTimeline.name, help: "Hide Timeline (⌘J)") { shell.toggleTimeline() }
                .disabled(!shell.layout.rightVisible)
                .accessibilityIdentifier("voxclip.timeline.hide")
                .columnLayoutEvidence("timeline.hide")
        }
        .padding(.leading, 10).padding(.trailing, 6)
        }
        .frame(height: TimelineMetrics.toolbar)
        .overlay(alignment: .bottom) { Rectangle().fill(DesignValues.color("line.default")).frame(height: 1) }
    }
    private func panelTab(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title.uppercased()).font(VCType.small.font(.semibold)).tracking(0.55)
                .foregroundStyle(DesignValues.color(selected ? "text.primary" : "text.tertiary"))
                .padding(.horizontal, 6).frame(maxHeight: .infinity)
                .overlay(alignment: .bottom) { if selected { Rectangle().fill(DesignValues.color("text.primary")).frame(height: 1) } }
        }
        .buttonStyle(.plain).accessibilityLabel(title)
        .accessibilityValue(selected ? "Selected" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("voxclip.timeline.tab." + title.lowercased())
    }
}

/// Edited / Source (notes.md §6): one state with Show cuts, so it flips the transcript too.
/// A 22 pt control on `timeline.lane` with a `line.default` outline; the on segment is
/// `bg.selectedRow` with `text.primary`, the other `text.tertiary`, 11 pt. VoiceOver reads it
/// as the two-option picker "Timeline time" (design §5.2).
@MainActor struct TimelineAxisPicker: View {
    let model: EditorModel
    var body: some View {
        let source = model.showsCuts
        HStack(spacing: 0) {
            segment("Edited", on: !source) { model.showsCuts = false }
            segment("Source", on: source) { model.showsCuts = true }
        }
        .padding(.horizontal, 2)
        .background(RoundedRectangle(cornerRadius: 6).fill(DesignValues.color("timeline.lane")))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DesignValues.color("line.default"), lineWidth: 1))
        .fixedSize()
        .accessibilityRepresentation {
            Picker("Timeline time", selection: Binding(get: { model.showsCuts }, set: { model.showsCuts = $0 })) {
                Text("Edited").tag(false)
                Text("Source").tag(true)
            }
            .pickerStyle(.segmented)
        }
        .accessibilityIdentifier("voxclip.timeline.axis")
    }

    /// An 18 pt segment, 8 pt in, inside a 22 pt target.
    private func segment(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(VCType.small.font())
                .foregroundStyle(DesignValues.color(on ? "text.primary" : "text.tertiary"))
                .padding(.horizontal, 8)
                .frame(height: 18)
                .background(on ? DesignValues.color("bg.selectedRow") : .clear, in: RoundedRectangle(cornerRadius: 4))
                .padding(.vertical, 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A 24 × 22 icon button in the toolbar, t3 (t1 for play), named for VoiceOver.
@MainActor private struct TimelineToolbarButton: View {
    let symbol: String
    let name: String
    let help: String
    var primary = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12))
                .foregroundStyle(DesignValues.color(primary ? "text.primary" : "text.tertiary"))
                .frame(width: 24, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(name)
    }
}

/// The SF Mono 13 Medium readout (notes.md §2): the playhead on the timeline's axis as
/// HH:MM:SS:FF, its leading zero groups dimmed. Only this view follows the playhead.
@MainActor struct TimelineReadout: View {
    let model: EditorModel
    /// The viewer uses a compact current / length readout.
    var includesLength = false
    var body: some View {
        let axis = model.timelineAxis
        let (time, duration) = includesLength ? model.viewerPlaybackPosition : (model.timelinePlayhead(on: axis), model.timelineLength(on: axis))
        let parts = SMPTETimecode.format(seconds: time)
        // Two fixed-pitch runs side by side read as one timecode.
        Group {
            if includesLength {
                let text = "\(durationLabel(floor(time))) / \(durationLabel(duration))"
                Text(text).foregroundStyle(DesignValues.color("overlay.foreground"))
                    .columnLayoutEvidence("viewer.readout", text: text)
            } else {
                HStack(spacing: 0) {
                    Text(parts.dimPrefix).foregroundStyle(DesignValues.color("text.disabled"))
                    Text(parts.value).foregroundStyle(DesignValues.color("text.primary"))
                }
                .columnLayoutEvidence("timeline.readout", text: parts.dimPrefix + parts.value)
            }
        }
            .font(VCType.body.mono(.medium)).tracking(0.13).fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Playback time")
            .accessibilityValue("\(timecode(floor(time))) of \(timecode(duration))")
            .accessibilityIdentifier("voxclip.timeline.time")
    }
}

/// The take time under the playhead on Edited, beside the readout (notes.md §2, §6): "src"
/// and SF Mono 11 `HH:MM:SS:FF` in `text.tertiary`, leading zero groups `text.disabled`;
/// "src AI voice" while the playhead is in an AI patch. Source view shows take time in the
/// readout, so it has none. It follows the playhead, as the readout does.
@MainActor struct TimelineSourceReadout: View {
    let model: EditorModel
    var body: some View {
        if model.timelineAxis == .edited {
            let ai = model.playheadInAIVoice
            let time = model.sourceTime
            HStack(spacing: 4) {
                Text("src").font(VCType.small.font())
                if ai {
                    Text("AI voice").font(VCType.small.font())
                } else {
                    let parts = SMPTETimecode.format(seconds: time)
                    HStack(spacing: 0) {
                        Text(parts.dimPrefix).foregroundStyle(DesignValues.color("text.disabled"))
                        Text(parts.value)
                    }
                    .font(VCType.small.mono())
                }
            }
            .foregroundStyle(DesignValues.color("text.tertiary"))
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Source time")
            .accessibilityValue(ai ? "AI voice" : timecode(floor(time)))
            .accessibilityIdentifier("voxclip.timeline.sourceTime")
            .columnLayoutEvidence("timeline.sourceReadout")
        }
    }
}

/// "4.4 s selected" (notes.md §2, f1): an 8 pt `tint.default` square, the length on the
/// timeline's axis in SF Mono 11 `text.primary` and "selected" in 11 `text.tertiary`. Only
/// while words are selected. An exact range reads "0.43 s · 12:04.10–12:04.53" (issue #41):
/// its length the same way, then its In and Out in the recording's time in SF Mono 11 `text.tertiary`.
@MainActor struct TimelineSelectionLength: View {
    let model: EditorModel
    var body: some View {
        if let readout = model.timelineRangeReadoutParts, let range = model.timelineRange {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 2).fill(DesignValues.color("tint.default")).frame(width: 8, height: 8)
                HStack(spacing: 3) {
                    Text(readout.length).font(VCType.small.mono()).foregroundStyle(DesignValues.color("text.primary"))
                    Text("· \(readout.span)").font(VCType.small.mono()).foregroundStyle(DesignValues.color("text.tertiary"))
                }
            }
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(format: "Exact range, %.2f seconds, from %@ to %@", locale: Locale(identifier: "en_US_POSIX"),
                                       range.end - range.start, EditorModel.rangeTime(range.start), EditorModel.rangeTime(range.end)))
            .accessibilityIdentifier("voxclip.timeline.selectionLength")
            .columnLayoutEvidence("timeline.selectionLength")
        } else if let selection = model.timelineSelection(on: model.timelineAxis) {
            let length = selection.upperBound - selection.lowerBound
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 2).fill(DesignValues.color("tint.default")).frame(width: 8, height: 8)
                HStack(spacing: 3) {
                    Text(SecondsText.format(length)).font(VCType.small.mono()).foregroundStyle(DesignValues.color("text.primary"))
                    Text("selected").font(VCType.small.font()).foregroundStyle(DesignValues.color("text.tertiary"))
                }
            }
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(format: "%.1f seconds selected", locale: Locale(identifier: "en_US_POSIX"), length))
            .accessibilityIdentifier("voxclip.timeline.selectionLength")
            .columnLayoutEvidence("timeline.selectionLength")
        }
    }
}

/// The lanes in SwiftUI.
@MainActor struct TimelineCanvas: NSViewRepresentable {
    let model: EditorModel
    var shell: WorkspaceShell? = nil
    var zoom: TimelineZoom? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceWorkerMotion
    func makeNSView(context: Context) -> TimelineCanvasView {
        let view = TimelineCanvasView(model: model, shell: shell)
        zoom?.attach(view)
        return view
    }
    func updateNSView(_ view: TimelineCanvasView, context: Context) {
        view.compactChat = shell?.compactChat == true
        view.setChatAim(model.agentChat.currentAim)
        view.overview.reduceWorkerMotion = reduceWorkerMotion
    }
    static func dismantleNSView(_ view: TimelineCanvasView, coordinator: ()) { view.tearDown() }
}


/// Window-local zoom state shared by the native canvas and the toolbar. No undo or save.
@MainActor @Observable final class TimelineZoom {
    var value = 0.0
    weak var canvas: TimelineCanvasView?
    func attach(_ canvas: TimelineCanvasView) {
        self.canvas = canvas
        value = canvas.zoomValue
        canvas.onZoom = { [weak self] value in if self?.value != value { self?.value = value } }
    }
    func step(_ direction: Double) { canvas?.zoom(by: pow(1.4, direction)) }
    func set(_ value: Double) { canvas?.setZoom(value) }
}

@MainActor private struct TimelineZoomControl: View {
    let zoom: TimelineZoom
    let slider: Bool
    var body: some View {
        HStack(spacing: 2) {
            TimelineToolbarButton(symbol: "minus", name: "Zoom timeline out", help: "Zoom Timeline Out (⌘−)") { zoom.step(-1) }
                .columnLayoutEvidence("timeline.zoom.out")
            if slider {
                Slider(value: Binding(get: { zoom.value }, set: { zoom.set($0) }), in: 0...1)
                    .controlSize(.mini).frame(width: 64)
                    .accessibilityLabel("Timeline zoom")
                    .accessibilityIdentifier("voxclip.timeline.zoom")
                    .columnLayoutEvidence("timeline.zoom.slider")
            }
            TimelineToolbarButton(symbol: "plus", name: "Zoom timeline in", help: "Zoom Timeline In (⌘=)") { zoom.step(1) }
                .columnLayoutEvidence("timeline.zoom.in")
            Button("Fit") { zoom.canvas?.fitClip() }
                .buttonStyle(.plain).font(VCType.small.font()).padding(.horizontal, 4)
                .help("Fit Timeline (⇧Z)").accessibilityIdentifier("voxclip.timeline.fit")
        }
    }
}


/// The U-shaped magnet in the approved toolbar; no dependency on a newer SF Symbol.
private struct TimelineSnapGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 2, y: 1))
        path.addLine(to: CGPoint(x: 2, y: 7))
        path.addCurve(to: CGPoint(x: 10, y: 7), control1: CGPoint(x: 2, y: 12), control2: CGPoint(x: 10, y: 12))
        path.addLine(to: CGPoint(x: 10, y: 1))
        path.addLine(to: CGPoint(x: 7, y: 1))
        path.addLine(to: CGPoint(x: 7, y: 7))
        path.addQuadCurve(to: CGPoint(x: 5, y: 7), control: CGPoint(x: 6, y: 9))
        path.addLine(to: CGPoint(x: 5, y: 1))
        path.closeSubpath()
        path.move(to: CGPoint(x: 2, y: 4)); path.addLine(to: CGPoint(x: 5, y: 4))
        path.move(to: CGPoint(x: 7, y: 4)); path.addLine(to: CGPoint(x: 10, y: 4))
        return path
    }
}
