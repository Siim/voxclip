import Foundation

public enum RenderCallerInputs {
    public static func recordingFiles(project: Project, primary: URL, projectURL: URL? = nil,
                                      recordingResolutions: [String: RecordingMediaResolution]? = nil) -> [RenderRecording] {
        let regions = ProjectClock.build(project).regions
        let resolutions = regions.count > 1 ? recordingResolutions : nil
        return regions.compactMap { region in
            guard let url = recordingURL(region.key, project: project, primary: primary, projectURL: projectURL,
                                         resolutions: resolutions) else { return nil }
            return RenderRecording(region: region, url: url)
        }
    }

    private static func recordingURL(_ key: String, project: Project, primary: URL, projectURL: URL?,
                                     resolutions: [String: RecordingMediaResolution]?) -> URL? {
        if let resolutions { return resolutions[key]?.url }
        if key == project.media.source.contentKey { return primary }
        return project.media.additionalSources.first(where: { $0.contentKey == key }).flatMap {
            JSONProjectStore.recordingURL($0, beside: primary, projectURL: projectURL)
        }
    }
    static func scopedAnchors(project: Project, clipID: String?) -> ((Double) -> Bool)? {
        guard let clipID, let clip = project.edits.clips.first(where: { $0.id == clipID }),
              let words = ProjectClock.build(project).transcript?.words else { return nil }
        let rate = Double(project.media.source.audio?.sampleRate ?? 48_000)
        let parts = StoryClips.times(clip, words: words).map {
            TimeRange(start: EditingPrimitives.jsRound($0.start * rate), end: EditingPrimitives.jsRound($0.end * rate))
        }
        return { seconds in
            let sample = EditingPrimitives.jsRound(seconds * rate)
            return parts.contains { $0.start <= sample && sample < $0.end }
        }
    }

    /// The clip's controls a render carries: none when they are the defaults.
    public static func clipControls(project: Project, clipID: String?) -> ProjectClipControls? {
        ClipControlsProject.controls(for: clipID, in: project).flatMap { $0.isDefault ? nil : $0 }
    }

    public static func timeline(project: Project, clipID: String? = nil) throws -> RenderTimeline {
        if project.schemaVersion >= 3, project.transcript != nil {
            let output = try VoiceLabOutputPlanner.build(project, scope: clipID.map(VoiceLabOutputScope.clip) ?? .full)
            if output.requiresSyntheticRendering { return .voiceLab(output) }
        }
        return .legacy(try editPlan(project: project, clipID: clipID))
    }

    /// The part of the full edited narration that preview and export draw Context demo over for `clipID` (the whole narration
    /// for the full take), checked as they check it: a clip whose parts play out of order or with gaps throws, as its clock
    /// doesn't run straight through the narration. Context demo's Place and the chat's ranges ask this same check.
    public static func contextDemoScope(document: ContextDemoDocument, clipID: String?, selected: RenderTimeline,
                                        rendered: RenderTimeline? = nil, full: RenderTimeline) throws -> TimeRange {
        let scope: TimeRange
        if clipID != nil {
            let narration = try ContextDemoNarrationSnapshot(timeline: selected)
            guard let first = narration.pieces.first, let last = narration.pieces.last else {
                throw ContextDemoError.invalidNarration
            }
            scope = TimeRange(start: full.mapTime(first.source.start), end: full.mapTime(last.source.end))
        } else { scope = TimeRange(start: 0, end: full.duration) }
        let binding = ContextDemoRenderInput(projectId: document.projectId, planId: document.planId,
            revision: document.revision, narration: document.narration, sourceContentKey: document.sourceContentKey,
            scope: scope, placements: [], assets: [])
        try binding.verifyRenderedTimeline(rendered ?? selected)
        return scope
    }

    /// `contextDemoScope` for a clip of `project`, with its own timelines and the project's Context demo document (or a
    /// fresh one when it has none yet).
    public static func contextDemoScope(project: Project, clipID: String?) throws
        -> (scope: TimeRange, selected: RenderTimeline, full: RenderTimeline, document: ContextDemoDocument) {
        let full = try timeline(project: project)
        let selected = clipID == nil ? full : try timeline(project: project, clipID: clipID)
        let document = try project.contextDemo ?? ContextDemoDocument(project: project, planId: "scope-check", timeline: full)
        return (try contextDemoScope(document: document, clipID: clipID, selected: selected, full: full), selected, full, document)
    }

    public static func editPlan(project: Project, clipID: String? = nil) throws -> EditPlan {
        let clip: ClipRange?
        if let clipID {
            guard let selected = project.edits.clips.first(where: { $0.id == clipID }) else {
                throw VoiceLabProjectError.invalidScope
            }
            clip = selected
        } else { clip = nil }
        let source = project.media.source
        let rate = Double(source.audio?.sampleRate ?? 48_000)
        let totalSamples = EditingPrimitives.jsRound(source.durationSeconds * rate)
        guard rate.isFinite, rate > 0, source.durationSeconds.isFinite, source.durationSeconds >= 0,
              totalSamples.isFinite, totalSamples >= 0, totalSamples <= 9_007_199_254_740_991 else {
            throw ContextDemoError.invalidNarration
        }
        guard var state = try EditState(project: project) else {
            guard clip == nil, project.edits.cutWordIds.isEmpty, project.edits.cutPauseIds.isEmpty else {
                throw VoiceLabProjectError.invalidScope
            }
            let total = Int64(totalSamples)
            return EditPlan(sampleRate: rate, totalSamples: total,
                kept: total > 0 ? [MediaInterval(startSample: 0, endSample: total)] : [])
        }
        state.activeClipId = clipID
        return try EditPlan.build(transcript: state.transcript, editState: state, activeClip: clip,
            duration: source.durationSeconds, sampleRate: rate)
    }

    package static func footage(project: Project, clipID: String?, resolveURL: (URL) -> URL = { $0 }) -> [ClipFootageRenderInput] {
        guard let clipID, let span = ClipControlsProject.sourceSpan(of: clipID, in: project) else { return [] }
        return project.media.footage.compactMap {
            $0.renderInput(clipID: clipID, span: span, sources: project.media.additionalSources, resolveURL: resolveURL)
        }
    }

    public static func prepare(_ request: RenderRequest, project: Project, clipID: String?, dataRoot: URL,
                               shared: SharedResources? = nil, resolveFootageURL: (URL) -> URL = { $0 },
                               projectURL: URL? = nil,
                               recordingResolutions: [String: RecordingMediaResolution]? = nil,
                               reduceMotion: Bool = false,
                               isCancelled: @Sendable () -> Bool = { false }) throws -> RenderRequest {
        guard !isCancelled() else { throw CancellationError() }
        try ContextDemoProject.validate(project)
        if let clipID, !project.edits.clips.contains(where: { $0.id == clipID }) {
            throw VoiceLabProjectError.invalidScope
        }
        var result = request
        result.sourceContentKey = project.media.source.contentKey
        let cameraLibrary = ImportedLUTLibrary(dataDirectory: dataRoot)
        result.recordingLogChoices = RecordingLogChoice.read(project.extensions)
        result.dLogMLUT = cameraLibrary.dLogMDefault
        result.cameraLUTLibrary = cameraLibrary
        let clock = ProjectClock.build(project)
        if clock.regions.count > 1 {
            let intervals: [MediaInterval]
            switch request.timeline {
            case .legacy(let plan): intervals = plan.kept
            case .voiceLab(let plan): intervals = plan.pieces.map { .init(startSample: $0.sourceStartSample, endSample: $0.sourceEndSample) }
            }
            guard request.timeline.sampleRate == Double(clock.sampleRate) else {
                throw VoxClipError.exportFailed("Invalid recording sample grid")
            }
            result.spanSources = try intervals.map { span in
                guard let start = Int(exactly: span.startSample), let resolved = clock.resolve(start),
                      let region = clock.regions.first(where: { $0.key == resolved.key }),
                      span.endSample <= region.endSample, span.endSample > span.startSample else {
                    throw VoxClipError.exportFailed("Invalid recording span")
                }
                return resolved.key
            }
            let used = Set(result.spanSources)
            result.recordings = try clock.regions.filter { used.contains($0.key) }.map { region in
                guard let url = recordingURL(region.key, project: project, primary: request.sourceURL, projectURL: projectURL,
                                             resolutions: recordingResolutions) else { throw VoxClipError.recordingMissing(region.label) }
                return RenderRecording(region: region, url: url)
            }
        }
        result.motionClipID = clipID
        result.motionCues = clipID.map { selected in project.motionCues.filter { $0.clipID == selected } } ?? []
        result.music = MusicRenderInput.resolve(project: project, clipId: clipID, dataRoot: dataRoot)
        result.effects = ClipEffectsRenderInput.resolve(project: project, clipID: clipID, dataRoot: dataRoot, shared: shared)
        result.footage = footage(project: project, clipID: clipID, resolveURL: resolveFootageURL)
        result.clipControls = clipControls(project: project, clipID: clipID)
        result.partReframes = []
        result.storyPictureJoins = []
        result.storyAudioJoins = []
        result.storyJoinAudioOffsets = [:]
        if let clipID, let words = clock.transcript?.words,
           let clip = project.edits.clips.first(where: { $0.id == clipID }), let parts = clip.parts {
            result.partReframes = zip(StoryClips.times(clip, words: words), parts).compactMap { source, part in
                part.reframe.map { StoryPartReframe(source: source, reframe: $0) }
            }
            result.storyPictureJoins = StoryJoins.pictureCandidates(clip, clock: clock, plan: result.plan)
            result.storyAudioJoins = StoryJoins.audio(clip, clock: clock, plan: result.plan, edits: project.edits)
            if result.plan.partSeams.count == parts.count - 1 {
                result.storyJoinAudioOffsets = Dictionary(uniqueKeysWithValues: zip(result.plan.partSeams, parts.dropFirst()).compactMap { seam, part in
                    part.audioOffsetSeconds.flatMap { $0 == 0 ? nil : (seam, $0) }
                })
            }
        }
        result.reduceMotion = request.forPreview && reduceMotion
        result.scene = SceneRenderInput.resolve(project: project, clipID: clipID, timeline: result.timeline, speed: result.speedTiming,
                                                output: result.output, dataRoot: dataRoot)
        result.sceneMadeFor = SceneRenderInput.madeFor(project: project, clipID: clipID, output: result.output)
        result.contextDemo = nil
        result.contextDemoRoot = nil
        if let document = project.contextDemo {
            guard request.sourceURL.standardizedFileURL == URL(fileURLWithPath: project.media.source.absolutePath, isDirectory: false).standardizedFileURL else {
                throw ContextDemoError.staleNarration
            }
            let selected = try timeline(project: project, clipID: clipID)
            guard try ContextDemoNarrationSnapshot(timeline: request.timeline) == ContextDemoNarrationSnapshot(timeline: selected) else {
                throw ContextDemoError.staleNarration
            }
            let full = try timeline(project: project)
            guard document.isCurrent(project: project, timeline: full) else { throw ContextDemoError.staleNarration }
            let scope = try contextDemoScope(document: document, clipID: clipID, selected: selected, rendered: request.timeline, full: full)
            guard dataRoot.isFileURL else { throw ContextDemoError.unsafePath }
            let prepared = try ContextDemoPlanner.prepare(document: document, project: project, timeline: full,
                scope: scope, expectedRevision: document.revision, isCancelled: isCancelled)
            try prepared.verifyRenderedTimeline(request.timeline)
            result.contextDemo = prepared
            result.contextDemoRoot = dataRoot.standardizedFileURL
        }
        guard !isCancelled() else { throw CancellationError() }
        return result
    }
}
