import SwiftUI
import VoxClipCore

@MainActor struct TimelineItemBar: View {
    let model: EditorModel
    let zoom: TimelineZoom
    @State private var dipItem: TimelineItemID?

    private var items: [TimelineItemDisplay] {
        _ = model.projectRevision
        return zoom.canvas?.content.items.filter { model.timelineItemSelection.contains($0.item.id) } ?? []
    }

    var body: some View {
        bar
            .onChange(of: model.timelineItemSelection) { dipItem = nil }
            .onChange(of: model.itemEditScope) { dipItem = nil }
            .onChange(of: model.projectRevision) { dipItem = nil }
    }

    @ViewBuilder private var bar: some View {
        let items = items
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                if items.count == 1, let item = items.first {
                    fields(item).id(item.item.id)
                    if let audio = item.audio {
                        ClipStyleFlowLayout(spacing: 6) {
                            audioDetails(audio, item: item, disabledReason: model.timelineFieldDisabledReason(item))
                        }.id(item.item.id)
                    }
                }
                if let dipItem, items.count == 1, let item = items.first, item.item.id == dipItem, let audio = item.audio {
                    TimelineDipEditor(length: audio.length, disabledReason: model.timelineFieldDisabledReason(item)) { draft in
                        guard model.timelineItemSelection == [dipItem], let command = draft.edit(on: dipItem, length: audio.length) else { return false }
                        return commit(command)
                    } close: { dismissal in
                        self.dipItem = nil
                        if dismissal == .explicit, let canvas = zoom.canvas { canvas.window?.makeFirstResponder(canvas) }
                    }
                } else { actions(items) }
            }
            .padding(.horizontal, 10).padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .font(VCType.small.font())
            .background(DesignValues.color("bg.window"))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Selected timeline items")
        }
    }

    private func fields(_ item: TimelineItemDisplay) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                Text(item.title).fontWeight(.semibold).lineLimit(1)
                let disabledReason = model.timelineFieldDisabledReason(item)
                if let span = model.timelineItemSpan(item.item.id) {
                    let start = item.ranges.first?.start ?? item.marker ?? span.lowerBound
                    let length = item.ranges.last.map { $0.end - start } ?? span.upperBound - span.lowerBound
                    let startReason = disabledReason ?? (item.item.lane == .video ? "Drag a story part to reorder it." : nil)
                    TimelineExactField(label: "Start", value: start, disabledReason: startReason) { time in
                        guard let canvas = zoom.canvas else { return false }
                        return commit(.move(items: [item.item.id], toAnchor: canvas.itemSourceTime(time)))
                    }
                    if let startReason, disabledReason == nil { Text(startReason).foregroundStyle(.secondary) }
                    if let word = model.word(at: span.lowerBound, nearest: true) {
                        Text("on “\(model.text(word))”").foregroundStyle(.secondary).lineLimit(1)
                    }
                    TimelineExactField(label: "Length", value: length, disabledReason: disabledReason) { length in
                        guard let canvas = zoom.canvas else { return false }
                        return commit(.trim(item: item.item.id, edge: .end, toSource: canvas.itemSourceTime(start + length)))
                    }
                }
                if let reason = disabledReason ?? item.item.reason { Text(reason).foregroundStyle(.secondary) }
                if let fades = item.fades {
                    TimelineExactField(label: "Fade in", value: fades.fadeIn, disabledReason: disabledReason) { value in
                        commit(.fade(item: item.item.id, edge: .start, seconds: value))
                    }
                    TimelineExactField(label: "Fade out", value: fades.fadeOut, disabledReason: disabledReason) { value in
                        commit(.fade(item: item.item.id, edge: .end, seconds: value))
                    }
                }
                if let from = item.recordingStart {
                    TimelineExactField(label: "Recording from", value: from, disabledReason: disabledReason) { value in
                        commit(.slip(item: item.item.id, bySeconds: value - from))
                    }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(height: 24)
        }
        .scrollIndicators(.hidden)
    }

    @ViewBuilder private func audioDetails(_ audio: TimelineAudioItem, item: TimelineItemDisplay, disabledReason: String?) -> some View {
        let id = item.item.id
        let point = audio.points.first { zoom.canvas?.interaction.keyframeIsFocused($0, on: id) == true }
        TimelineExactField(label: "Volume", value: audio.gainDb, disabledReason: disabledReason, unit: "dB",
                           focusRequest: model.timelineAudioFieldFocusRequest, acceptsFocusRequest: point == nil) { value in
            commit(audio.setGain(id, db: value))
        }
        TimelineExactField(label: audio.offsetLabel, value: audio.mediaStart, disabledReason: disabledReason) { value in
            commit(.slip(item: id, bySeconds: value - audio.mediaStart))
        }.columnLayoutEvidence("timeline.audio.offset")
        if let track = audio.music {
            TimelineExactField(label: "Dips under voice", value: audio.duckDb, disabledReason: disabledReason, unit: "dB") { value in
                commit(.setDuck(track: track.id, db: value))
            }
            let reason = disabledReason ?? model.timelineEditReason(.setLoop(item: id, !audio.loop))
            Toggle("Loop", isOn: Binding(get: { audio.loop }, set: { value in _ = commit(.setLoop(item: id, value)) }))
                .disabled(reason != nil).help(reason ?? "Loop the song when it ends.")
                .accessibilityHint(reason ?? "Loop the song when it ends.")
            if let reason, disabledReason == nil { Text(reason).foregroundStyle(.secondary) }
        }
        if let point, let canvas = zoom.canvas {
            HStack(spacing: 8) {
                Text("Keyframe").fontWeight(.semibold)
                TimelineExactField(label: "Time", value: point.t, disabledReason: disabledReason, group: "Keyframe",
                                   focusRequest: model.timelineAudioFieldFocusRequest, invalid: { invalidKeyframeTime() }) { time in
                    guard canvas.interaction.keyframeIsFocused(point, on: id) else { return false }
                    return canvas.interaction.setKeyframe(point, on: id, time: time, db: point.db)
                }
                TimelineExactField(label: "Level", value: point.db, disabledReason: disabledReason, unit: "dB", group: "Keyframe",
                                   invalid: { invalidKeyframeLevel() }) { db in
                    guard canvas.interaction.keyframeIsFocused(point, on: id) else { return false }
                    guard (-60...12).contains(db) else { invalidKeyframeLevel(); return false }
                    return canvas.interaction.setKeyframe(point, on: id, time: point.t, db: db)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .id(point.t)
            .columnLayoutEvidence("timeline.audio.keyframe")
            .accessibilityElement(children: .contain).accessibilityLabel("Keyframe")
        }
    }

    private func invalidKeyframeTime() { refuse("Enter a time in seconds inside the item.") }
    private func invalidKeyframeLevel() { refuse("Enter a keyframe level from −60 to 12 dB.") }
    private func refuse(_ reason: String) { model.timelineItemRefusal = reason; model.announce(reason) }

    private func actions(_ items: [TimelineItemDisplay]) -> some View {
        let ids = items.map(\.item.id)
        let single = items.count == 1 ? items.first : nil
        let speechSelected = items.contains { $0.item.lane == .video }
        let blocked = !model.capabilities.edit || items.contains { !$0.movable }
        let splitReason = items.contains(where: \.wordLocked) ? "A bleep covers whole words. Trim it to fewer words instead." : nil
        let disabledReason = blocked ? "This item is read-only." : speechSelected ? "Use Split All to split speech." : splitReason
        return ScrollView(.horizontal) {
            HStack(spacing: 8) {
                if single == nil { Text("\(items.count) items").fontWeight(.semibold) }
                Button("Split") {
                    model.splitTimelineItems(ids)
                    zoom.canvas?.renderContent(keepingZoom: true)
                }.disabled(blocked || speechSelected || splitReason != nil).help("Split at playhead (B)")
                Button("Duplicate") { _ = commit(.duplicate(items: ids, toAnchor: nil)) }
                    .disabled(blocked || speechSelected).help("Duplicate item (⌘D)")
                if let single {
                    let keyframe = model.timelineKeyframeAtPlayhead(single)
                    let reason = model.timelineFieldDisabledReason(single) ?? (keyframe.map { model.timelineEditReason($0) } ?? "Choose a sound or music item.")
                    Button("Add keyframe") { if let keyframe { _ = commit(keyframe) } }
                        .disabled(reason != nil).help(reason ?? "Add volume keyframe at playhead (⌥K)")
                    if single.audio != nil {
                        Button("Dip volume") { dipItem = single.item.id }
                            .accessibilityIdentifier("voxclip.timeline.dip.open")
                            .columnLayoutEvidence("timeline.dip.open")
                            .disabled(model.timelineFieldDisabledReason(single) != nil)
                            .help("Lower the volume between two times on this item.")
                    }
                    if let reason, single.audio != nil { Text(reason).foregroundStyle(.secondary) }
                }
                Button("Delete") {
                    if commit(.delete(items: ids)) { model.selectTimelineItems([]) }
                }.disabled(blocked || speechSelected).help("Delete item (⌫)")
                if let single {
                    if single.hasHiddenWords {
                        Button("Restore Words") {
                            model.restoreTimelineWords(single)
                            zoom.canvas?.renderContent(keepingZoom: true)
                        }.disabled(!model.capabilities.edit)
                    }
                    switch single.item.id {
                    case .effect, .motion, .footage:
                        Button("Open Editor") { zoom.canvas?.openItem(single.item.id) }
                    default: EmptyView()
                    }
                    let musicSelected = single.item.lane == .music
                    Button("Music…") { zoom.canvas?.openItem(single.item.id) }
                        .disabled(!musicSelected).help(musicSelected ? "Open Music" : "Choose a music item.")
                }
                if let disabledReason { Text(disabledReason).foregroundStyle(.secondary) }
            }
            .controlSize(.small)
            .frame(height: 24)
        }
        .scrollIndicators(.hidden)
    }

    private func commit(_ command: TimelineEdit) -> Bool {
        let changed = model.commitTimelineItemEdit(command)
        zoom.canvas?.renderContent(keepingZoom: true)
        return changed
    }
}

@MainActor private struct TimelineExactField: View {
    let label: String
    let value: Double
    let disabledReason: String?
    var unit = "s"
    var group = ""
    var focusRequest = 0
    var acceptsFocusRequest = true
    var invalid: (() -> Void)?
    let commit: (Double) -> Bool
    @State private var draft = ""
    @FocusState private var focused: Bool

    private var formatted: String { String(format: "%.3f", value) }

    var body: some View {
        HStack(spacing: 4) {
            Text(label).foregroundStyle(.secondary)
            TextField(label, text: $draft)
                .labelsHidden().monospacedDigit().frame(width: 65).controlSize(.small)
                .accessibilityLabel("\(group.isEmpty ? label : "\(group) \(label.lowercased())") in \(unit == "dB" ? "decibels" : "seconds")")
                .disabled(disabledReason != nil)
                .help(disabledReason ?? "")
                .accessibilityHint(disabledReason ?? "")
                .focused($focused)
                .onAppear { draft = formatted }
                .onChange(of: focusRequest) { if acceptsFocusRequest { focused = true } }
                .onChange(of: value) { if !focused { draft = formatted } }
                .onChange(of: focused) { if !focused { submit() } }
                .onSubmit { submit(); focused = false }
                .onExitCommand { draft = formatted; focused = false }
            Text(unit).foregroundStyle(.secondary)
        }
    }

    private func submit() {
        guard disabledReason == nil else { draft = formatted; return }
        guard draft != formatted else { return }
        if let value = timelineFieldNumber(draft), unit == "dB" || value >= 0 { _ = commit(value) }
        else { invalid?() }
        draft = formatted
    }
}
