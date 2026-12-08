import AppKit
import VoxClipCore
import VoxClipMedia

extension EditorModel {
    // MARK: Opening in Chat

    /// ✦ Ask Claude can attach context whenever the project is transcribed and not leaving.
    /// Chat shows any AI setup, unsupported-connector, or read-only gate inline after opening.
    var canAskClaude: Bool { project.transcript != nil && !isLeaving }

    /// The selection the selection bar's ✦ Ask Claude asks about: the selected words, in the open clip's tab.
    var askClaudeWordSelection: AskClaudeSelection? {
        guard let first = selectedIDs.first.flatMap(index), let last = selectedIDs.last.flatMap(index), first <= last else { return nil }
        return AskClaudeSelection(scope: .words(first...last), clipID: activeClip?.id)
    }

    /// Attaches `selection` to the chat composer and focuses Chat (no separate panel, no pop-up).
    func openAskClaude(_ selection: AskClaudeSelection, addingToChat: Bool? = nil) {
        let clock = ProjectClock.build(project)
        let context: AgentTurn.Context
        if case .time(let range) = selection.scope {
            guard range.lowerBound.isFinite, range.upperBound.isFinite, range.lowerBound >= 0,
                  range.upperBound - range.lowerBound >= 0.1 else { return }
            context = agentChat.timeContext(range, clipId: selection.clipID, clock: clock)
        } else if let scope = try? AskClaudeScope.resolve(selection, in: project), scope.isClip, let id = scope.clipID {
            context = .init(kind: .clip, clipId: id)
        } else if case .words(let span) = selection.scope, let words = project.transcript?.words,
                  words.indices.contains(span.lowerBound), words.indices.contains(span.upperBound) {
            let first = words[span.lowerBound].id
            context = .init(kind: .words, clipId: selection.clipID, sourceKey: clock.region(of: first)?.key,
                            startWordId: first, endWordId: words[span.upperBound].id)
        } else { return }
        agentChat.attachSelection([context], adding: addingToChat ?? NSEvent.modifierFlags.contains(.shift))
        app.shell.focusChat(for: self, includeSelection: false)
    }

    func openAskClaudeOnSelection() {
        if let selection = askClaudeWordSelection { openAskClaude(selection) }
    }

    func openAskClaude(clip id: String) {
        openAskClaude(AskClaudeSelection(scope: .clip(id), clipID: id))
    }

    func openAskClaudeOnTimeRange() {
        guard let range = askClaudeTimeRange else { return }
        openAskClaude(AskClaudeSelection(scope: .time(range), clipID: activeClip?.id))
    }

    static func clock(_ seconds: Double) -> String {
        let whole = Int(max(0, seconds).rounded(.down))
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }

    // MARK: Effect labels

    static func rowTitle(_ operation: ClipAutopilotOperation) -> String {
        switch operation.action {
        case .effect(let effect):
            switch effect.kind {
            case .bleep: return "Bleep"
            case .mute: return "Mute"
            case .blur: return effect.tracking == ClipEffect.Tracking.none ? "Blur" : "Blur, tracked"
            case .pixelate: return effect.tracking == ClipEffect.Tracking.none ? "Pixelate" : "Pixelate, tracked"
            case .title: return "Title"
            case .motionTemplate: return effect.template?.label ?? "Motion template"
            case .lowerThird: return "Lower third"
            case .sticker: return "Emoji"
            case .arrow: return "Arrow"
            case .circle: return "Circle"
            case .progress: return "Progress bar"
            case .freeze: return "Freeze frame"
            case .sound: return "Sound: \(effect.sound?.title ?? "effect")"
            case .colourLook: return "Colour look"
            case .speedForPart: return "Speed: \(Self.rate(effect.rate ?? 1))"
            case .illustration: return "Illustration"
            }
        case .motion: return "Zoom in"
        case .edit(.correct): return "Fix a word"
        case .edit(.cutSelection): return "Jump cut"
        case .rewrite: return "Rewrite in your voice"
        case .stretch(_, _, _, let rate): return rate < 1 ? "Slow-mo \(Self.rate(rate))" : "Speed up \(Self.rate(rate))"
        case .translateCaptions(_, _, _, let language, _): return "Captions in \(Locale(identifier: "en").localizedString(forLanguageCode: language) ?? language)"
        case .music: return "Music change"
        case .asset(let asset): return asset.kind == .sound ? "Sound effect" : "Illustration"
        case .musicDucking: return "Duck the music"
        case .timeline: return "Edit timeline"
        default: return operation.decision.rawValue.capitalized
        }
    }

    /// "1.25×", "0.5×", "2×", as the Clip section shows a speed.
    static func rate(_ value: Double) -> String { ProjectClipControls.speedLabel(ProjectClipControls.normalizedSpeed(value)) }

    func rowDetail(_ operation: ClipAutopilotOperation) -> String {
        let range: String
        switch operation.action {
        case .effect(let effect):
            range = "\(Self.clock(effect.start))\u{2013}\(Self.clock(effect.end))"
            if let text = effect.text { return "\u{201C}\(text)\u{201D} \u{00B7} \(range)" }
            if let ids = effect.wordIds { return "\(ids.count == 1 ? "1 word" : "\(ids.count) words") \u{00B7} \(range)" }
            return range
        case .motion(let cue): return "\(Self.clock(cue.sourceStart))\u{2013}\(Self.clock(cue.sourceEnd))"
        case .edit(.correct(let id, let text)): return "\(index(id).map { self.text(words[$0]) } ?? "") \u{2192} \(text)"
        case .edit(.cutSelection(let ids)): return ids.compactMap { id in index(id).map { self.text(words[$0]) } }.joined(separator: " ")
        case .rewrite(_, let text): return "\u{201C}\(text)\u{201D}"
        case .stretch(_, let start, let end, _): return "\(Self.clock(start))\u{2013}\(Self.clock(end))"
        case .translateCaptions(_, _, _, _, let text): return "\u{201C}\(text)\u{201D}"
        case .music(let cue): return cue.picked.mood
        case .asset: return operation.reason
        default: return operation.reason
        }
    }

    // MARK: Adjust

    func adjustProjectEffect(_ current: ClipEffect, name: String? = nil, agentCard: AgentEffectCard? = nil, _ change: (inout ClipEffect) -> Void) {
        guard capabilities.edit, project.clipEffects.first(where: { $0.id == current.id }) == current else { return }
        if let agentCard {
            guard !agentChat.isRunning, AgentEffectCard.actionable(agentCard, in: project)?.effect?.id == current.id else { return }
        }
        var effect = current
        change(&effect)
        effect.start = max(0, effect.start)
        if effect.end <= effect.start + 0.05 { effect.end = effect.start + 0.05 }
        if effect.kind == .freeze { effect.end = min(effect.end, effect.start + ClipEffect.maximumFreezeSeconds) }
        if let sound = effect.sound { effect.end = effect.start + sound.durationSeconds }
        if let rect = effect.rect { effect.rect = rect.clamped }
        // A moved or nudged tracked rect holds still until it is tracked again.
        if effect.rect != current.rect || effect.start != current.start || effect.end != current.end,
           effect.kind.isTracked, !(effect.track ?? []).isEmpty, effect.track == current.track {
            effect.tracking = ClipEffect.Tracking.none
            effect.track = []
        }
        guard effect != current, (try? ClipEffects.validate(effect, projectId: project.id)) != nil else { return }
        let updated: Project
        if let agentCard {
            guard let adjusted = try? AgentTurns.updatingEffect(effect, for: agentCard, in: project) else { return }
            updated = adjusted
        } else {
            guard let next = try? ClipEffects.adding([effect], to: project) else { return }
            updated = next
        }
        replace(updated, name: name ?? "Adjust \(Self.rowTitle(ClipAutopilotOperation(id: effect.id, decision: .overlay, action: .effect(effect), reason: "")))",
                fromAgentChat: agentCard != nil)
    }

    func cancelEffectRetrack() {
        effectRetrackGeneration &+= 1
        effectRetrackTask?.cancel()
        effectRetrackTask = nil
        effectTrackingProgress = nil
    }

    /// Changes what a blur or pixelate follows. Hold still keeps its rect; a face or the moving subject is tracked again on
    /// this Mac (Vision), then stored as one undo step.
    @discardableResult
    func retrackProjectEffect(_ current: ClipEffect, tracking: ClipEffect.Tracking, rect: ClipEffect.Rect? = nil, agentCard: AgentEffectCard? = nil, onCommit: (() -> Void)? = nil) -> Bool {
        let target = rect ?? current.rect
        guard capabilities.edit, project.clipEffects.first(where: { $0.id == current.id }) == current, current.kind.isTracked else { return false }
        if let agentCard {
            guard !agentChat.isRunning, AgentEffectCard.actionable(agentCard, in: project)?.effect?.id == current.id else { return false }
        }
        cancelEffectRetrack()
        guard current.tracking != tracking || current.rect != target || (tracking != ClipEffect.Tracking.none && (current.track ?? []).isEmpty) else { return false }
        guard tracking != ClipEffect.Tracking.none, mediaResolved, project.media.source.video != nil,
              FileManager.default.fileExists(atPath: sourceURL.path) else {
            adjustProjectEffect(current, name: tracking == .none ? "Hold the blur still" : "Set the blur target", agentCard: agentCard) {
                $0.rect = target; $0.tracking = tracking; $0.track = []
            }
            let committed = project.clipEffects.first(where: { $0.id == current.id }) != current
            if committed { onCommit?() }
            return committed
        }
        let source = URL(fileURLWithPath: project.media.source.absolutePath)
        var effect = current
        effect.tracking = tracking
        effect.rect = target
        let generation = effectRetrackGeneration
        effectTrackingProgress = "Following what moves"
        effectRetrackTask = Task { [weak self] in
            let result = try? await ClipEffectVision.track(source: source, effect: effect)
            guard let self, !Task.isCancelled, self.effectRetrackGeneration == generation else { return }
            self.effectTrackingProgress = nil
            self.effectRetrackTask = nil
            guard let track = result, self.project.clipEffects.first(where: { $0.id == current.id }) == current else { return }
            self.adjustProjectEffect(current, name: "Track the blur", agentCard: agentCard) { $0.rect = target; $0.tracking = tracking; $0.track = track }
            if self.project.clipEffects.first(where: { $0.id == current.id }) != current { onCommit?() }
        }
        return true
    }

    /// Open the persisted effect even after reopening a project or running another operation.
    func adjustAskClaudeEffect(fromTimeline effectID: String) {
        guard timelineEditableEffects.contains(where: { $0.id == effectID }) else { return }
        timelineEffectID = effectID
        timelineEffectsOpen = true
    }

    // MARK: Timeline

    /// The FX lane's effects in the open scope, on the timeline's axis, with their labels.
    func timelineEffects(on axis: TimelineAxis) -> [TimelineMotionCue] {
        // Full Take spans the whole recording.
        let bounds = scopeSourceRange ?? 0...max(0, sourceDuration)
        let pieces = timelinePieces
        return ClipEffects.rendered(in: project, clipID: activeClip?.id).flatMap { effect -> [TimelineMotionCue] in
            let label = Self.rowTitle(ClipAutopilotOperation(id: effect.id, decision: .overlay, action: .effect(effect), reason: ""))
            let lower = max(bounds.lowerBound, effect.start), upper = min(bounds.upperBound, effect.end)
            guard upper > lower else { return [] }
            if axis == .source { return [TimelineMotionCue(id: effect.id, range: lower..<upper, label: label)] }
            let cue = MotionCue(id: effect.id, clipID: activeClip?.id ?? "full", sourceStart: lower, sourceEnd: upper)
            return cue.mappedIntervals(in: pieces).map { TimelineMotionCue(id: effect.id, range: $0.edited, label: label) }
        }
    }
}
