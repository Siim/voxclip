import AppKit
import VoxClipCore

extension TimelineCanvasView {
    func layoutItemAccessibility() {
        let visible = Dictionary(grouping: itemFragments, by: \.display.item.id)
        itemAXElements = itemAXElements.filter { visible[$0.key] != nil }
        itemAXEdges = itemAXEdges.filter { visible[$0.key] != nil }
        itemAXKeyframes = itemAXKeyframes.filter { visible[$0.key] != nil }
        for lane in TimelineItemLane.allCases {
            let items = content.items.filter { $0.item.lane == lane && visible[$0.item.id] != nil }
            guard !items.isEmpty else { itemAXGroups.removeValue(forKey: lane); continue }
            let group = itemAXGroups[lane] ?? NSAccessibilityElement()
            group.setAccessibilityRole(.group)
            group.setAccessibilityLabel(lane.title.replacingOccurrences(of: "&", with: "and") + " lane")
            group.setAccessibilityParent(self)
            var children: [Any] = []
            for item in items {
                let id = item.item.id
                guard let fragments = visible[id] else { continue }
                let frame = fragments.reduce(NSRect.null) { $0.union($1.rect.intersection(itemClip)) }
                let element = itemAXElements[id] ?? TimelineSliderElement()
                element.setAccessibilityParent(group)
                element.setAccessibilityIdentifier("voxclip.timeline.item.\(id.value)")
                element.setAccessibilityFrameInParentSpace(frame)
                element.setAccessibilityLabel(item.accessibilityLabel(selected: model.timelineItemSelection.contains(id)))
                element.read = { [weak self] in
                    let start = item.ranges.first?.start ?? item.marker ?? 0
                    return (start, 0...max(0, self?.content.length ?? 0), item.item.reason ?? timelineItemTime(start))
                }
                // In a collapsed lane VoiceOver's first step opens the lane, never an edit it cannot see (G5).
                let collapsed = collapsedItemLanes.contains(lane)
                element.adjust = { [weak self] up in
                    guard let self else { return }
                    if collapsed { self.selectAndRevealItem(item) } else { self.adjustAccessibleItem(id, up: up) }
                }
                element.setAccessibilityCustomActions(collapsed ? Array(itemAccessibilityActions(item).prefix(1)) : itemAccessibilityActions(item))
                itemAXElements[id] = element
                children.append(element)
                if item.movable, !item.item.hidden, model.capabilities.edit, !collapsed {
                    children += accessibleItemEdges(item, fragments: fragments, parent: group)
                    children += accessibleKeyframes(item, fragments: fragments, parent: group)
                } else {
                    itemAXKeyframes.removeValue(forKey: id)
                }
            }
            group.setAccessibilityChildren(children)
            itemAXGroups[lane] = group
        }
    }

    private func accessibleKeyframes(_ item: TimelineItemDisplay, fragments: [TimelineItemFragment], parent: NSAccessibilityElement) -> [TimelineSliderElement] {
        let id = item.item.id, points = item.audio?.points ?? []
        let previous = itemAXKeyframes[id] ?? [:]
        var elements: [Int: TimelineSliderElement] = [:]
        var frames: [Double: NSRect] = [:]
        for fragment in fragments {
            for point in fragment.volumePoints {
                let target = NSRect(x: point.center.x - 5, y: point.center.y - 5, width: 10, height: 10)
                let frame = target.intersection(itemClip)
                if !frame.isEmpty { frames[point.gain.t] = frame }
            }
        }
        var children: [TimelineSliderElement] = []
        for (index, point) in points.enumerated() {
            guard let frame = frames[point.t] else { continue }
            let element = previous[index] ?? TimelineSliderElement()
            element.setAccessibilityParent(parent)
            element.setAccessibilityIdentifier("voxclip.timeline.item.\(id.value).keyframe.\(index)")
            element.setAccessibilityFrameInParentSpace(frame)
            element.setAccessibilityLabel("Volume keyframe \(index + 1) · \(item.title)")
            element.setAccessibilitySelected(interaction.keyframeIsFocused(point, on: id))
            element.read = { (point.db, -60...12, timelineKeyframeValue(point)) }
            element.adjust = { [weak self] up in self?.interaction.adjustKeyframe(point, in: item, by: .decibels(up ? 1 : -1)) }
            func action(_ title: String, _ adjustment: TimelineKeyframeAdjustment) -> NSAccessibilityCustomAction {
                NSAccessibilityCustomAction(name: title) { [weak self] in
                    MainActor.assumeIsolated { self?.interaction.adjustKeyframe(point, in: item, by: adjustment) ?? false }
                }
            }
            element.setAccessibilityCustomActions([
                action("Move one frame earlier", .frames(-1)), action("Move one frame later", .frames(1)),
                action("Volume up 1 dB", .decibels(1)), action("Volume down 1 dB", .decibels(-1))
            ])
            elements[index] = element
            children.append(element)
        }
        itemAXKeyframes[id] = elements
        return children
    }

    private func adjustAccessibleItem(_ id: TimelineItemID, up: Bool) {
        guard let item = content.items.first(where: { $0.item.id == id }), item.movable else { return }
        let original = item.item.sourceAnchor
        model.nudgeTimelineItems([id], by: .words(up ? 1 : -1))
        renderContent(keepingZoom: true)
        guard let moved = content.items.first(where: { $0.item.id == id }), moved.item.sourceAnchor != original else { return }
        let delta = (moved.ranges.first?.start ?? moved.item.sourceAnchor) - (item.ranges.first?.start ?? original)
        let word = model.word(at: moved.item.sourceAnchor, nearest: true).map { ", now on \(model.text($0))" } ?? ""
        model.announce("\(item.kind) moved \(delta < 0 ? "earlier" : "later") by \(String(format: "%.1f", abs(delta))) seconds\(word).")
    }

    private func accessibleItemEdges(_ item: TimelineItemDisplay, fragments: [TimelineItemFragment], parent: NSAccessibilityElement) -> [TimelineSliderElement] {
        let id = item.item.id
        let edges = itemAXEdges[id] ?? [TimelineSliderElement(), TimelineSliderElement()]
        itemAXEdges[id] = edges
        return zip([TimelineEdge.start, .end], edges).compactMap { edge, element in
            let fragment = fragments.first { edge == .start ? $0.hasStart : $0.hasEnd }
            guard let fragment else { return nil }
            let frame = fragment.grip(edge).intersection(itemClip)
            guard !frame.isEmpty else { return nil }
            let time = edge == .start ? fragment.range.start : fragment.range.end
            element.setAccessibilityParent(parent)
            element.setAccessibilityLabel("\(item.kind) \(edge.rawValue)")
            element.setAccessibilityFrameInParentSpace(frame)
            element.read = { [weak self] in (time, 0...max(0, self?.content.length ?? 0), timelineItemTime(time)) }
            element.adjust = { [weak self] up in self?.adjustAccessibleEdge(id, edge: edge, up: up) }
            return element
        }
    }

    private func adjustAccessibleEdge(_ id: TimelineItemID, edge: TimelineEdge, up: Bool) {
        guard let span = model.timelineItemSpan(id) else { return }
        let time = edge == .start ? span.lowerBound : span.upperBound
        let edges = model.words.lazy.map { edge == .start ? $0.start : $0.end }
        let next = up ? edges.first { $0 > time + 0.0001 } : edges.last { $0 < time - 0.0001 }
        guard let next else { return }
        model.commitTimelineItemEdit(.trim(item: id, edge: edge, toSource: next))
        renderContent(keepingZoom: true)
    }

    private func itemAccessibilityActions(_ item: TimelineItemDisplay) -> [NSAccessibilityCustomAction] {
        let id = item.item.id
        func action(_ title: String, _ perform: @escaping @MainActor (TimelineCanvasView) -> Void) -> NSAccessibilityCustomAction {
            NSAccessibilityCustomAction(name: title) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return false }
                    perform(self)
                    self.renderContent(keepingZoom: true)
                    return true
                }
            }
        }
        var actions = [action("Select item") { $0.selectAndRevealItem(item) }]
        switch id {
        case .effect, .footage, .motion, .music: actions.append(action("Open editor") { $0.openItem(id) })
        default: break
        }
        guard item.movable, model.capabilities.edit else { return actions }
        if item.hasHiddenWords {
            actions.append(action("Restore Words") { $0.model.restoreTimelineWords(item) })
        }
        actions += [
            action("Move earlier a frame") { $0.model.nudgeTimelineItems([id], by: .frames(-1)) },
            action("Move later a frame") { $0.model.nudgeTimelineItems([id], by: .frames(1)) },
            action("Trim start to playhead") { $0.model.trimTimelineItemToPlayhead(id, edge: .start) },
            action("Trim end to playhead") { $0.model.trimTimelineItemToPlayhead(id, edge: .end) },
            action("Split at playhead") { $0.model.splitTimelineItems([id]) },
            action("Duplicate") { $0.model.commitTimelineItemEdit(.duplicate(items: [id], toAnchor: nil)) },
            action("Delete") { $0.model.commitTimelineItemEdit(.delete(items: [id])) }
        ]
        if let fades = item.fades, !item.item.hidden {
            for edge in [TimelineEdge.start, .end] {
                let label = "Fade \(edge == .start ? "in" : "out")"
                for (title, delta) in [("longer", 0.1), ("shorter", -0.1)] {
                    let seconds = (fades[edge] + delta).clamped(to: 0...fades.maximum)
                    actions.append(action("\(label) \(title)") {
                        $0.model.commitTimelineItemEdit(.fade(item: id, edge: edge, seconds: seconds),
                                                       announcement: "\(label) \(String(format: "%.1f seconds", seconds)).")
                    })
                }
            }
        }
        if let audio = item.audio, !item.item.hidden {
            for (title, delta) in [("up", 1.0), ("down", -1.0)] {
                let db = (audio.gainDb + delta).clamped(to: audio.gainRange)
                actions.append(action("Volume \(title) 1 dB") {
                    $0.model.commitTimelineItemEdit(audio.setGain(id, db: db), announcement: "Volume \(timelineItemDecibels(db)).")
                })
            }
            actions.append(action("Add volume keyframe") { canvas in
                if let command = canvas.model.timelineKeyframeAtPlayhead(item) {
                    canvas.model.commitTimelineItemEdit(command, announcement: "Volume keyframe added at the playhead.")
                }
            })
        }
        return actions
    }
}
