import AppKit
import VoxClipCore

extension AgentChange {
    private func field(_ key: String, in value: JSONValue) -> JSONValue? {
        guard case .object(let fields) = value else { return nil }
        return fields[key]
    }

    func touches(_ path: String, id: String? = nil) -> Bool {
        patch.contains { patch in
            if patch.path == path { return true }
            if let id {
                let escaped = id.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
                    .replacingOccurrences(of: "[", with: "~2").replacingOccurrences(of: "]", with: "~3")
                let member = "\(path)[id=\(escaped)]"
                return patch.path == member || patch.path.hasPrefix("\(member)/")
            }
            return patch.path.hasPrefix("\(path)/") || patch.path.hasPrefix("\(path)[")
        }
    }

    func touchesPart(_ part: ClipPart, in clip: ClipRange) -> Bool {
        let clipPath = "/edits/clips[id=\(clip.id)]"
        let parts = "\(clipPath)/parts"
        return patch.contains { $0.path == clipPath || $0.path == "/edits/clips" || $0.path == "\(parts)/@order" }
            || touches(parts, id: part.id)
    }

    func touchesCaptions(in scope: String?) -> Bool {
        touches("/captions") || touches("/captionTranslations") || patch.contains {
            guard let scope else { return false }
            let prefix = "/clipControls[id=\(scope)]"
            if $0.path == prefix { return field("captions", in: $0.before) != field("captions", in: $0.after) }
            return $0.path == "\(prefix)/captions" || $0.path.hasPrefix("\(prefix)/captions/")
        }
    }

    func touchesLook(in clipID: String) -> Bool {
        let escaped = clipID.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
            .replacingOccurrences(of: "[", with: "~2").replacingOccurrences(of: "]", with: "~3")
        let member = "/clipControls[id=\(escaped)]"
        return patch.contains { patch in
            ["look", "colorGrade", "colorAdjustments"].contains { key in
                if patch.path == member { return field(key, in: patch.before) != field(key, in: patch.after) }
                let path = "\(member)/\(key)"
                return patch.path == path || patch.path.hasPrefix("\(path)/")
            }
        }
    }

    func touchesItem(_ id: TimelineItemID, scope: String?, project: Project) -> Bool {
        switch id {
        case .clip(let id): return touches("/edits/clips", id: id)
        case .part(let id):
            guard let clip = project.edits.clips.first(where: { $0.id == scope }),
                  let part = clip.parts?.first(where: { $0.id == id }) else { return false }
            return touchesPart(part, in: clip)
        case .effect(let id): return touches("/clipEffects", id: id)
        case .motion(let id): return touches("/motionCues", id: id)
        case .music(let id):
            guard let track = project.music.first(where: { $0.clipId == scope }) else { return false }
            let segments = "/music[id=\(track.id)]/segments"
            if patch.contains(where: { $0.path.hasPrefix("\(segments)[id=") }),
               patch.allSatisfy({ $0.path.hasPrefix("\(segments)[id=") || $0.path == "\(segments)/@order" }) {
                return touches(segments, id: id)
            }
            return touches("/music", id: track.id)
        default: return false
        }
    }
}

struct AgentProposalGhost: Equatable {
    let lane: TimelineItemLane
    var row = 0
    let ranges: [TimeRange]
    let changeID: String
    let change: String
    let agent: String
    let undone: Bool
    var focused = false

    var label: String? { undone ? "undone" : nil }
    var accessibilityLabel: String { "\(change), \(undone ? "undone" : "pending"), from \(agent)" }

    func rects(viewport: TimelineViewport, header: CGFloat, height: CGFloat, width: CGFloat) -> [CGRect] {
        ranges.compactMap { range in
            let left = max(header, header + viewport.x(range.start))
            let right = min(width, header + viewport.x(range.end))
            guard right > left, height > 4 else { return nil }
            return CGRect(x: left + 1, y: CGFloat(row) * height + 2, width: max(1, right - left - 2), height: height - 4)
        }
    }
}

struct TimelineAgentGhostDrawing: Equatable {
    var viewport = TimelineViewport(axis: .edited, ptPerSecond: 20, origin: -1, width: 944)
    var rowHeight: CGFloat = 0
    var ghosts: [AgentProposalGhost] = []

    @MainActor func draw(in context: CGContext, header: CGFloat, width: CGFloat) {
        guard !ghosts.isEmpty else { return }
        let tint = DesignValues.nsColor("ai.tint")
        context.saveGState()
        defer { context.restoreGState() }
        context.setStrokeColor(tint.cgColor)
        context.setLineWidth(1)
        context.setLineDash(phase: 0, lengths: [4, 3])
        for ghost in ghosts {
            context.setLineWidth(ghost.focused ? 2 : 1)
            for rect in ghost.rects(viewport: viewport, header: header, height: rowHeight, width: width) {
                let path = CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil)
                if ghost.focused {
                    context.setFillColor(tint.withAlphaComponent(0.16).cgColor)
                    context.addPath(path)
                    context.fillPath()
                }
                if let label = ghost.label {
                    context.setFillColor(DesignValues.nsColor("bg.window").cgColor)
                    context.addPath(path)
                    context.fillPath()
                    context.saveGState()
                    context.clip(to: rect.insetBy(dx: 2, dy: 0))
                    let text = NSAttributedString(string: label, attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: tint])
                    text.draw(at: CGPoint(x: rect.minX + 4, y: rect.midY - text.size().height / 2))
                    context.restoreGState()
                }
                context.addPath(path)
                context.strokePath()
            }
        }
    }
}

extension EditorModel {
    func timelineAgentGhost(matching cursor: ProposalCursor) -> AgentProposalGhost? {
        var content = TimelineContent()
        content.axis = timelineAxis
        content.scope = scopeBounds == nil ? nil : activeClip?.id
        content.inOut = timelineInOut(on: content.axis)
        content.displayRange = timelineDisplayRange(on: content.axis)
        content.clips = timelineOverviewClips
        content.story = storyTimeline
        content.pieces = timelinePieces
        content.removed = content.axis == .source ? timelineRemovedRanges(content.pieces) : []
        content.cues = timelineCaptionCues(on: content.axis, removed: content.removed)
        if content.axis == .source, let story = content.story, !story.usesRecordingClock { content.useStorySource(story) }
        return timelineAgentGhosts(in: content, matching: cursor).first
    }

    func timelineAgentGhosts(in content: TimelineContent, matching cursor: ProposalCursor? = nil) -> [AgentProposalGhost] {
        let selected = agentChat.changeCard?.cursor
        let pending = agentChat.turns.filter { ($0.isPending || $0.id == selected?.turnID) && (cursor == nil || $0.id == cursor?.turnID) }
        guard !pending.isEmpty else { return [] }
        let scope = content.scope
        return pending.flatMap { turn in
            turn.changes.flatMap { change -> [AgentProposalGhost] in
                guard cursor == nil || change.id == cursor?.changeID else { return [] }
                let focused = selected == ProposalCursor(turnID: turn.id, changeID: change.id)
                guard turn.isPending || focused else { return [] }
                let undone = change.state == .undone
                let staged = undone ? (try? AgentTurns.redo(project, turnId: turn.id, changeId: change.id)) : nil
                let display = staged ?? project
                let items = staged.flatMap { staged -> [TimelineItemDisplay]? in
                    guard let plan = try? RenderCallerInputs.editPlan(project: staged, clipID: scope) else { return nil }
                    return TimelineItems.layout(project: staged, plan: plan, scope: scope, axis: content.axis).items.map {
                        timelineItemDisplay($0, axis: content.axis, story: content.story, preview: staged)
                    }
                } ?? content.items
                func ghost(_ lane: TimelineItemLane, row: Int = 0, ranges: [TimeRange]) -> AgentProposalGhost? {
                    guard !ranges.isEmpty else { return nil }
                    return AgentProposalGhost(lane: lane, row: row, ranges: ranges, changeID: change.id, change: change.label,
                                              agent: turn.displayAgent, undone: undone,
                                              focused: focused)
                }
                var ghosts = items.compactMap { item -> AgentProposalGhost? in
                    guard change.touchesItem(item.item.id, scope: scope, project: display) else { return nil }
                    return ghost(item.item.lane, row: item.item.row, ranges: item.ranges)
                }
                if scope == nil, let timeline = renderTimeline {
                    let clock = ProjectClock.build(display)
                    let words = Dictionary(uniqueKeysWithValues: clock.words.map { ($0.id, $0) })
                    let boundaries = display.edits.clips.filter { change.touches("/edits/clips", id: $0.id) }.flatMap { clip in
                        clip.parts?.filter { change.touchesPart($0, in: clip) }.map { ($0.startWordId, $0.endWordId) }
                            ?? [(clip.startWordId, clip.endWordId)]
                    }
                    let ranges = boundaries.compactMap { lower, upper -> TimeRange? in
                        guard let start = words[lower]?.start, let end = words[upper]?.end else { return nil }
                        return content.axis == .source ? TimeRange(start: start, end: end)
                            : TimeRange(start: timeline.mapTime(start), end: timeline.mapEndTime(end))
                    }
                    if let mark = ghost(.video, ranges: ranges) { ghosts.append(mark) }
                }
                if change.touchesCaptions(in: scope) {
                    let cues = content.cues.map { TimeRange(start: $0.range.lowerBound, end: $0.range.upperBound) }
                    let range = content.inOut ?? content.displayRange
                    if let mark = ghost(.captions, ranges: cues.isEmpty ? [TimeRange(start: range.lowerBound, end: range.upperBound)] : cues) {
                        ghosts.append(mark)
                    }
                }
                if let scope, change.touchesLook(in: scope), let range = content.inOut,
                   let mark = ghost(.effects, ranges: [TimeRange(start: range.lowerBound, end: range.upperBound)]) {
                    ghosts.append(mark)
                } else if scope == nil, let timeline = renderTimeline {
                    let ranges = content.clips.filter { change.touchesLook(in: $0.id) }.map { clip in
                        let start = clip.source.lowerBound, end = clip.source.upperBound
                        return content.axis == .source ? TimeRange(start: start, end: end)
                            : TimeRange(start: timeline.mapTime(start), end: timeline.mapEndTime(end))
                    }
                    if let mark = ghost(.effects, ranges: ranges) { ghosts.append(mark) }
                }
                return ghosts
            }
        }
    }
}
