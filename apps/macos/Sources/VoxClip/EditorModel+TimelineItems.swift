import Foundation
import VoxClipCore

extension EditorModel {
    var itemEditScope: String? { activeClip?.id }
    var timelineSnapHint: String { timelineSnapping ? "Snapping on (N)" : "Snapping off (N)" }
    func toggleTimelineSnapping() { timelineSnapping.toggle() }

    func restoreTimelineWords(_ item: TimelineItemDisplay) {
        guard capabilities.edit, item.hasHiddenWords, let span = timelineItemSpan(item.item.id) else { return }
        let ids = cutIDs(overlapping: span.lowerBound..<span.upperBound).filter { cutWordIDs.contains($0) }
        guard !ids.isEmpty else { return }
        apply(.restoreSelection(ids: ids), name: "Restore words")
    }

    var itemEditPlan: EditPlan? {
        try? RenderCallerInputs.editPlan(project: project, clipID: itemEditScope)
    }

    func timelineItemSpan(_ id: TimelineItemID) -> ClosedRange<Double>? {
        switch id {
        case .effect(let id):
            return project.clipEffects.first { $0.id == id }.map { $0.start...$0.end }
        case .footage(let id):
            return project.media.footage.first { $0.id == id }.map { $0.start...$0.end }
        case .motion(let id):
            return project.motionCues.first { $0.id == id }.map { $0.sourceStart...$0.sourceEnd }
        case .music(let id):
            guard let track = project.music.first(where: { $0.clipId == itemEditScope }) else { return nil }
            if let segment = track.segments?.first(where: { $0.id == id }) {
                return segment.anchorSeconds...(segment.anchorSeconds + segment.lengthSeconds)
            }
            guard id == track.id else { return nil }
            let start = scopeSourceRange?.lowerBound ?? 0
            return start...(start + (itemEditPlan?.duration ?? 0))
        case .part(let id):
            guard let position = activeClip?.parts?.firstIndex(where: { $0.id == id }),
                  let part = storyTimeline?.parts.first(where: { $0.position == position }) else { return nil }
            return part.take.lowerBound...part.take.upperBound
        case .clip: return scopeSourceRange
        default: return nil
        }
    }

    func splitTimelineItems(_ ids: [TimelineItemID], all: Bool = false) {
        let source = timelineSourceTime(timelinePlayhead(on: timelineAxis), on: timelineAxis)
        commitTimelineItemEdit(all ? .splitAll(atSource: source) : .split(items: ids, atSource: source))
    }

    func nudgeTimelineItems(_ ids: [TimelineItemID], by step: TimelineNudge) {
        commitTimelineItemEdit(.nudge(items: ids, by: step))
    }

    func trimTimelineItemToPlayhead(_ id: TimelineItemID, edge: TimelineEdge) {
        commitTimelineItemEdit(.trim(item: id, edge: edge, toSource: timelineSourceTime(timelinePlayhead(on: timelineAxis), on: timelineAxis)))
    }

    func timelineAddKeyframe(_ item: TimelineItemDisplay, source: Double, edited: Double) -> TimelineEdit? {
        guard let audio = item.audio, let start = item.item.editedIntervals.first?.start else { return nil }
        return .addGainPoint(item: item.item.id, atSource: source, db: MusicMix.envelopeDb(at: edited - start, points: audio.points))
    }

    func timelineKeyframeAtPlayhead(_ item: TimelineItemDisplay) -> TimelineEdit? {
        let time = timelinePlayhead(on: timelineAxis)
        let source = timelineSourceTime(time, on: timelineAxis)
        let edited = timelineAxis == .edited ? time : timelinePlayhead(on: .edited)
        return timelineAddKeyframe(item, source: source, edited: edited)
    }

    func timelineEditReason(_ command: TimelineEdit) -> String? {
        guard capabilities.edit, let plan = itemEditPlan else { return "The timeline is not ready to edit." }
        if case .failure(let refusal) = TimelineEdits.apply(command, project: project, plan: plan, scope: itemEditScope) {
            return refusal.copy
        }
        return nil
    }

    func timelineFieldDisabledReason(_ item: TimelineItemDisplay) -> String? {
        guard capabilities.writable, item.movable else { return "This item is read-only." }
        guard capabilities.edit else { return "The timeline is not ready to edit." }
        return item.item.hidden ? item.item.reason ?? "This item is hidden." : nil
    }

    func timelineWordEdge(near time: Double, edge: TimelineEdge) -> Double? {
        words.lazy.map { edge == .start ? $0.start : $0.end }.min { abs($0 - time) < abs($1 - time) }
    }

    func selectTimelineItems(_ ids: Set<TimelineItemID>) {
        timelineItemRefusal = nil
        timelineItemSelection = ids
        guard !ids.isEmpty else { return }
        timelineRange = nil
        selectedWordIDs = []
        selectedPauseIDs = []
        askClaudeTimeRange = nil
    }

    @discardableResult
    func commitTimelineItemEdit(_ command: TimelineEdit, announcement: String? = nil) -> Bool {
        guard capabilities.edit, let plan = itemEditPlan else {
            timelineItemRefusal = "The timeline is not ready to edit."
            return false
        }
        switch TimelineEdits.apply(command, project: project, plan: plan, scope: itemEditScope) {
        case .failure(let refusal):
            timelineItemRefusal = refusal.copy
            announce(refusal.copy)
            return false
        case .success(let result):
            timelineItemRefusal = nil
            if result.project != project {
                let trimmedPart: (clipID: String, partID: String)?
                if case let .trim(.part(partID), _, _) = command, let clipID = itemEditScope { trimmedPart = (clipID, partID) }
                else { trimmedPart = nil }
                replace(result.project, name: result.undoName, trimmedPart: trimmedPart)
                announce(announcement ?? result.undoName)
            }
            return true
        }
    }

    func timelineItemDisplay(_ item: TimelineItem, axis: TimelineAxis, story: StoryTimelineLayout?, partRange: Range<Double>? = nil,
                             preview: Project? = nil) -> TimelineItemDisplay {
        let project = preview ?? self.project
        let kind: String
        let title: String?
        var fades: TimelineItemFades?
        var recordingStart: Double?
        var audio: TimelineAudioItem?
        switch item.id {
        case .effect(let id):
            let effect = project.clipEffects.first { $0.id == id }
            kind = Self.itemKind(item.kind)
            title = effect?.text ?? effect?.sound?.title
            if let effect, (item.lane != .sounds || effect.kind == .sound), effect.kind != .speedForPart, effect.kind != .freeze {
                fades = .init(fadeIn: effect.fadeInSeconds ?? 0, fadeOut: effect.fadeOutSeconds ?? 0, maximum: 5)
            }
            if let effect, let sound = effect.sound, effect.kind == .sound {
                audio = .init(gainDb: effect.gainDb ?? 0, gainRange: ClipEffect.gainRange, points: effect.gainPoints ?? [],
                              length: effect.end - effect.start, mediaStart: effect.mediaOffsetSeconds ?? 0, mediaDuration: sound.durationSeconds)
            }
        case .footage(let id):
            kind = Self.itemKind(item.kind); title = nil
            if let footage = project.media.footage.first(where: { $0.id == id }) {
                fades = .init(fadeIn: footage.fadeInSeconds ?? 0, fadeOut: footage.fadeOutSeconds ?? 0, maximum: 2)
                if footage.kind != .screenshot { recordingStart = footage.footage.start }
            }
        case .motion:
            kind = "Zoom"; title = "Pan & Zoom"
        case .music(let id):
            kind = "Music"
            let track = project.music.first { $0.clipId == itemEditScope }
            title = track?.title
            if let track {
                let segment = track.segments?.first { $0.id == id }
                fades = .init(fadeIn: segment?.fadeInSeconds ?? track.fadeInSeconds,
                              fadeOut: segment?.fadeOutSeconds ?? track.fadeOutSeconds, maximum: 10)
                let length = segment?.lengthSeconds ?? item.editedIntervals.reduce(0) { $0 + $1.end - $1.start }
                audio = .init(gainDb: track.gainDb + (segment?.gainDb ?? 0),
                              gainRange: segment == nil ? ProjectMusic.gainRange : (track.gainDb - 40)...(track.gainDb + 12),
                              points: segment?.gainPoints ?? [], length: length, mediaStart: segment?.songFromSeconds ?? track.startOffsetSeconds,
                              mediaDuration: track.asset.durationSeconds, music: track, loop: segment?.loop ?? true)
            }
        case .part(let id):
            kind = "Part"
            title = activeClip?.parts?.firstIndex { $0.id == id }.map { "Part \($0 + 1)" }
        case .clip: kind = "Clip"; title = nil
        case .voice: kind = "AI voice"; title = nil
        case .contextDemo: kind = "Context demo"; title = nil
        case .scene(let id):
            // A beat of the clip's scene, drawn as titles are (doc/spec/scenes.md section 18).
            kind = "Graphics"
            title = ProjectScenes.scene(of: itemEditScope, in: project)?.beats.first { $0.id == id }?.name
        }
        let ranges: [TimeRange]
        if let partRange {
            ranges = [.init(start: partRange.lowerBound, end: partRange.upperBound)]
        } else if axis == .source, let story {
            ranges = item.axisIntervals.flatMap { story.ranges(forSource: $0.start..<$0.end) }
                .sorted { $0.lowerBound < $1.lowerBound }.map { .init(start: $0.lowerBound, end: $0.upperBound) }
        } else {
            ranges = item.axisIntervals
        }
        let marker = item.marker.map { axis == .source ? story?.time(forSource: $0) ?? $0 : $0 }
        return .init(item: item, title: title ?? kind, kind: kind, ranges: ranges, marker: marker,
                     fades: fades, recordingStart: recordingStart, audio: audio)
    }

    static func itemKind(_ kind: String) -> String {
        switch kind {
        case "lowerThird": "Lower third"
        case "sticker": "Emoji"
        case "motionTemplate": "Template"
        case "bRoll": "B-roll"
        case "videoStack": "Video stack"
        case "colourLook": "Look"
        case "speedForPart": "Speed change"
        default: kind.capitalized
        }
    }
}
