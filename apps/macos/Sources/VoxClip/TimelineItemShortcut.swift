import AppKit
import VoxClipCore

enum TimelineItemShortcut: Equatable {
    case split, splitAll, duplicate, delete, snap, fit, start, end, select, next, previous
    case nudge(Int, word: Bool)
    case volume(Int), addKeyframe, focusAudioFields

    init?(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection([.shift, .command, .option, .control])
        switch (event.keyCode, flags) {
        case (11, []), (11, .command): self = .split
        case (11, [.command, .shift]): self = .splitAll
        case (2, .command): self = .duplicate
        case (51, []), (117, []): self = .delete
        case (45, []): self = .snap
        case (6, .shift): self = .fit
        case (33, .option): self = .start
        case (30, .option): self = .end
        case (36, []), (76, []): self = .select
        case (36, .option), (76, .option): self = .focusAudioFields
        case (48, []): self = .next
        case (48, .shift): self = .previous
        case (43, []), (43, .shift): self = .nudge(-1, word: flags.contains(.shift))
        case (47, []), (47, .shift): self = .nudge(1, word: flags.contains(.shift))
        case (24, .control): self = .volume(1)
        case (27, .control): self = .volume(-1)
        case (40, .option): self = .addKeyframe
        default: return nil
        }
    }

    @MainActor static func focusedCanvas(_ responder: NSResponder?) -> TimelineCanvasView? {
        guard let canvas = responder as? TimelineCanvasView, canvas.model.correctionID == nil else { return nil }
        return canvas
    }

    init?(menuTag: Int) {
        switch menuTag {
        case 71: self = .split
        case 73: self = .splitAll
        case 74: self = .duplicate
        case 75: self = .snap
        case 76: self = .fit
        default: return nil
        }
    }
}

enum TimelineKeyframeAdjustment {
    case frames(Int), decibels(Int)
}

func timelineKeyframeValue(_ point: GainPoint) -> String {
    "\(point.t.formatted(.number.precision(.fractionLength(0...3)))) seconds, \(timelineItemDecibels(point.db))"
}

extension TimelineInteraction {
    func selectKeyframe(_ point: GainPoint, index: Int, in item: TimelineItemDisplay) {
        let model = canvas.model, id = item.item.id
        if model.timelineItemSelection != [id] { model.selectTimelineItems([id]) }
        focusKeyframe(point.t, on: id)
        model.announce("Volume keyframe \(index + 1) of \(item.audio?.points.count ?? 0), \(timelineKeyframeValue(point)).")
        canvas.apply()
    }

    @discardableResult
    func adjustKeyframe(_ point: GainPoint, in item: TimelineItemDisplay, by adjustment: TimelineKeyframeAdjustment) -> Bool {
        let model = canvas.model, id = item.item.id
        guard model.correctionID == nil else { return false }
        var time = point.t, db = point.db
        switch adjustment {
        case .frames(let step): time += Double(step) / model.timelineFrameRate
        case .decibels(let step): db = (db + Double(step)).clamped(to: -60...12)
        }
        if model.timelineItemSelection != [id] { model.selectTimelineItems([id]) }
        return setKeyframe(point, on: id, time: time, db: db)
    }

    @discardableResult
    func setKeyframe(_ point: GainPoint, on id: TimelineItemID, time: Double, db: Double) -> Bool {
        let model = canvas.model
        guard model.timelineItemSelection == [id], let sampleRate = canvas.itemPlan?.sampleRate, time.isFinite, db.isFinite else { return false }
        let roundedTime = EditingPrimitives.jsRound(time * sampleRate) / sampleRate
        let target = GainPoint(t: roundedTime, db: db)
        let command = TimelineEdit.moveGainPointOnItem(item: id, from: point.t, to: time, db: db)
        let committed = model.commitTimelineItemEdit(command, announcement: "Volume keyframe, \(timelineKeyframeValue(target)).")
        focusKeyframe(committed ? roundedTime : point.t, on: id)
        canvas.renderContent(keepingZoom: true)
        return committed
    }

    @discardableResult
    func handleItemShortcut(_ shortcut: TimelineItemShortcut) -> Bool {
        let model = canvas.model
        guard model.correctionID == nil else { return false }
        let ids = canvas.selectedItemIDs
        let connected = canvas.content.items.filter { item in
            guard !item.item.hidden else { return false }
            if case .clip = item.item.id { return false }
            return true
        }.sorted { lhs, rhs in
            let left = lhs.ranges.first?.start ?? 0, right = rhs.ranges.first?.start ?? 0
            return left == right ? lhs.item.lane.index < rhs.item.lane.index : left < right
        }
        let selected = ids.count == 1 ? connected.first { $0.item.id == ids.first } : nil
        let points = selected?.audio?.points ?? []
        let focusedIndex = selected.flatMap { item in points.firstIndex { keyframeIsFocused($0, on: item.item.id) } }
        switch shortcut {
        case .snap: model.toggleTimelineSnapping()
        case .fit: canvas.fitClip()
        case .select:
            let playhead = model.timelinePlayhead(on: model.timelineAxis)
            guard let item = connected.filter({ $0.ranges.contains { $0.start <= playhead && playhead < $0.end } })
                .min(by: { $0.item.lane.index < $1.item.lane.index }) else { return false }
            canvas.selectAndRevealItem(item)
        case .next, .previous:
            if let selected, selected.movable, model.capabilities.edit, !points.isEmpty {
                let forward = shortcut == .next
                let index = focusedIndex.map { ($0 + (forward ? 1 : points.count - 1)) % points.count }
                    ?? (forward ? 0 : points.count - 1)
                selectKeyframe(points[index], index: index, in: selected)
                return true
            }
            guard let id = ids.first, let index = connected.firstIndex(where: { $0.item.id == id }), !connected.isEmpty else { return false }
            let target = (index + (shortcut == .next ? 1 : connected.count - 1)) % connected.count
            canvas.selectAndRevealItem(connected[target])
        case .split: model.splitTimelineItems(ids)
        case .splitAll: model.splitTimelineItems([], all: true)
        case .duplicate:
            guard !ids.isEmpty else { return false }
            model.commitTimelineItemEdit(.duplicate(items: ids, toAnchor: nil))
        case .delete:
            guard !ids.isEmpty else { return false }
            if model.commitTimelineItemEdit(.delete(items: ids)) { model.selectTimelineItems([]) }
        case .nudge(let step, let word):
            if let selected, let focusedIndex {
                guard !word else { return false }
                adjustKeyframe(points[focusedIndex], in: selected, by: .frames(step))
                return true
            }
            // With no item selected the playhead steps instead: a frame, or with ⇧ to a word boundary.
            if ids.isEmpty {
                if word { model.stepTimelineWordBoundary(step) } else { model.stepTimelineFrame(step) }
            } else {
                model.nudgeTimelineItems(ids, by: word ? .words(step) : .frames(step))
            }
        case .start, .end:
            guard ids.count == 1, let id = ids.first else { return false }
            model.trimTimelineItemToPlayhead(id, edge: shortcut == .start ? .start : .end)
        case .volume(let delta):
            guard let selected, let audio = selected.audio else { return false }
            if let focusedIndex {
                adjustKeyframe(points[focusedIndex], in: selected, by: .decibels(delta))
                return true
            }
            let db = (audio.gainDb + Double(delta)).clamped(to: audio.gainRange)
            model.commitTimelineItemEdit(audio.setGain(selected.item.id, db: db), announcement: "Volume \(timelineItemDecibels(db)).")
        case .addKeyframe:
            guard let selected, let command = model.timelineKeyframeAtPlayhead(selected) else { return false }
            model.commitTimelineItemEdit(command)
        case .focusAudioFields:
            guard let selected, selected.audio != nil, model.timelineFieldDisabledReason(selected) == nil else { return false }
            model.timelineAudioFieldFocusRequest += 1
            return true
        }
        canvas.renderContent(keepingZoom: true)
        return true
    }
}
