import Foundation

extension AgentChatSession {
    public nonisolated static func clipInputsMatch(_ snapshot: Project, _ current: Project, clipID: String?) -> Bool {
        let snapshot = snapshot.schemaVersion < 4 && current.schemaVersion >= 4 ? ((try? ContextDemoProject.upgradeToV4(snapshot)) ?? snapshot) : snapshot
        let current = current.schemaVersion < 4 && snapshot.schemaVersion >= 4 ? ((try? ContextDemoProject.upgradeToV4(current)) ?? current) : current
        guard let clipID else { return proposalInputsMatch(snapshot, current) }
        guard snapshot.id == current.id && snapshot.transcript == current.transcript
            && snapshot.media == current.media && snapshot.captions == current.captions
            && snapshot.styleKit == current.styleKit && snapshot.share.captions == current.share.captions
            && snapshot.voiceLab == current.voiceLab
            && snapshot.edits.pauseThresholdSeconds == current.edits.pauseThresholdSeconds else {
            return false
        }
        func scopedClipStyle(_ style: ClipStyle?) -> ClipStyle? {
            guard var style else { return nil }
            style.captionPicks = style.captionPicks.filter { $0.key == clipID }
            return style
        }
        guard scopedClipStyle(snapshot.clipStyle) == scopedClipStyle(current.clipStyle) else { return false }
        guard snapshot.clipControls.filter({ $0.clipId == clipID }) == current.clipControls.filter({ $0.clipId == clipID }) else { return false }
        guard snapshot.motionCues.filter({ $0.clipID == clipID }) == current.motionCues.filter({ $0.clipID == clipID }) else { return false }
        guard snapshot.clipEffects.filter({ $0.clipId == clipID || $0.clipId == nil || $0.kind.isCensor })
            == current.clipEffects.filter({ $0.clipId == clipID || $0.clipId == nil || $0.kind.isCensor }) else { return false }
        guard snapshot.music.filter({ $0.clipId == clipID || $0.clipId == nil })
            == current.music.filter({ $0.clipId == clipID || $0.clipId == nil }) else { return false }
        // A clip's graphics are drawn into its picture, so a page alone is a change of the clip.
        guard snapshot.scenes.filter({ $0.clipId == clipID }) == current.scenes.filter({ $0.clipId == clipID }) else { return false }
        let snapshotClip = snapshot.edits.clips.first { $0.id == clipID }
        let currentClip = current.edits.clips.first { $0.id == clipID }
        guard snapshotClip == currentClip else { return false }
        guard let clip = snapshotClip else { return true }
        let words = ProjectClock.build(snapshot).words
        let clipWordIDs = Self.clipWordIDs(of: clip, words: words)
        if Set(snapshot.edits.cutWordIds).intersection(clipWordIDs) != Set(current.edits.cutWordIds).intersection(clipWordIDs) { return false }
        if snapshot.edits.corrections.filter({ clipWordIDs.contains($0.key) }) != current.edits.corrections.filter({ clipWordIDs.contains($0.key) }) { return false }
        let snapshotEdges = (snapshot.edits.cutEdges ?? [:]).filter { clipWordIDs.contains($0.key) }
        let currentEdges = (current.edits.cutEdges ?? [:]).filter { clipWordIDs.contains($0.key) }
        if snapshotEdges != currentEdges { return false }
        let clipPauseIDs = Self.clipPauseIDs(of: clip, in: snapshot, words: words)
        if Set(snapshot.edits.cutPauseIds).intersection(clipPauseIDs) != Set(current.edits.cutPauseIds).intersection(clipPauseIDs) { return false }
        return true
    }

    nonisolated static func proposalInputsMatch(_ snapshot: Project, _ current: Project) -> Bool {
        let snapshot = snapshot.schemaVersion < 4 && current.schemaVersion >= 4 ? ((try? ContextDemoProject.upgradeToV4(snapshot)) ?? snapshot) : snapshot
        let current = current.schemaVersion < 4 && snapshot.schemaVersion >= 4 ? ((try? ContextDemoProject.upgradeToV4(current)) ?? current) : current
        var snapshotEdits = snapshot.edits, currentEdits = current.edits
        snapshotEdits.activeClipId = current.edits.activeClipId
        // The editor rebuilds cuts from sets, so their order carries no meaning.
        snapshotEdits.cutWordIds.sort(); currentEdits.cutWordIds.sort()
        snapshotEdits.cutPauseIds.sort(); currentEdits.cutPauseIds.sort()
        return snapshot.id == current.id && snapshot.transcript == current.transcript
            && snapshotEdits == currentEdits && snapshot.media == current.media
            && snapshot.captions == current.captions && snapshot.clipStyle == current.clipStyle && snapshot.styleKit == current.styleKit
            && snapshot.clipControls == current.clipControls && snapshot.motionCues == current.motionCues
            && snapshot.clipEffects == current.clipEffects && snapshot.music == current.music && snapshot.scenes == current.scenes
            && snapshot.share.captions == current.share.captions && snapshot.voiceLab == current.voiceLab
    }

    private nonisolated static func clipWordIDs(of clip: ClipRange, words: [TimedWord]) -> Set<String> {
        var result: Set<String> = []
        for range in clip.playPartIndices(in: words) ?? [] {
            for word in words[range] { result.insert(word.id) }
        }
        return result
    }

    private nonisolated static func clipPauseIDs(of clip: ClipRange, in project: Project, words: [TimedWord]) -> Set<String> {
        let wordIDs = clipWordIDs(of: clip, words: words)
        let pauses = (try? ProjectClock.build(project).pauses(thresholdSeconds: project.edits.pauseThresholdSeconds)) ?? []
        var result: Set<String> = []
        for pause in pauses {
            guard words.indices.contains(pause.afterIndex), words.indices.contains(pause.afterIndex + 1) else { continue }
            if wordIDs.contains(words[pause.afterIndex].id) || wordIDs.contains(words[pause.afterIndex + 1].id) {
                result.insert(pause.id)
            }
        }
        return result
    }

    private static func singleTargetClipID(in arguments: JSONValue) -> String? {
        let proposals = arguments[ai: "timelines"].aiArray.isEmpty ? [arguments] : arguments[ai: "timelines"].aiArray
        var targets: Set<String> = []
        for proposal in proposals {
            if proposal[ai: "newClip"].aiObject != nil { return nil }
            guard let clipID = proposal[ai: "clipId"].aiString, !clipID.isEmpty else { return nil }
            targets.insert(clipID)
        }
        return targets.count == 1 ? targets.first : nil
    }

    private func clipLabel(_ clipID: String?, in project: Project) -> String {
        if let clipID, let index = project.edits.clips.firstIndex(where: { $0.id == clipID }) {
            return "Clip \(index + 1)"
        }
        return "another clip"
    }

    private func isolationRefusal(targetClipID: String?, excluding requestID: String, in project: Project) -> String {
        if let targetClipID, scheduler.activeOwner(for: targetClipID, excluding: requestID) != nil {
            return "Another request is working on \(clipLabel(targetClipID, in: project)). Ask again after it finishes."
        }
        if let otherClip = scheduler.activeClips(excluding: requestID).first {
            return "Another request is working on \(clipLabel(otherClip, in: project)). Ask again after it finishes."
        }
        return "Another request is working on another clip. Ask again after it finishes."
    }

    /// Holds a proposal to the clip its run owns while other requests run. A revision of the one change the run is aimed at
    /// (`aim`) is held to that change's clip, not to the clip its turn moved to since.
    private func requireClipIsolation(run: Run, arguments: JSONValue, revision: String?, aim: AgentAim?, in project: Project) throws {
        guard !run.requestID.isEmpty, scheduler.hasOtherActive(excluding: run.requestID) else { return }
        guard case .clip(let ownedClipID) = run.scope else {
            throw HarnessError.invalid(isolationRefusal(targetClipID: nil, excluding: run.requestID, in: project))
        }
        let proposals = arguments[ai: "timelines"].aiArray.isEmpty ? [arguments] : arguments[ai: "timelines"].aiArray
        for proposal in proposals {
            if proposal[ai: "newClip"].aiObject != nil {
                throw HarnessError.invalid(isolationRefusal(targetClipID: nil, excluding: run.requestID, in: project))
            }
            let target = proposal[ai: "clipId"].aiString
            if target != ownedClipID {
                throw HarnessError.invalid(isolationRefusal(targetClipID: target, excluding: run.requestID, in: project))
            }
        }
        if let revision, let revisedTurn = project.agentThread?.turns.first(where: { $0.id == revision }) {
            // A revision never lands on a turn that still runs, which would lose its row (checked again on the live project).
            if let owner = scheduler.running.first(where: { $0.turnID == revision && $0.id != run.requestID }) {
                throw HarnessError.invalid(isolationRefusal(targetClipID: owner.scope.clipID, excluding: run.requestID, in: project))
            }
            let aimed = aim.map { $0.kind == .change && $0.turnId == revision } == true
            let revisedScope = AgentChatScope.resolve(request: aimed ? .init(text: "", aim: aim) : revisedTurn.request, in: project)
            if revisedScope != .clip(ownedClipID) {
                throw HarnessError.invalid(isolationRefusal(targetClipID: revisedScope.clipID, excluding: run.requestID, in: project))
            }
        }
    }

    private func requireClipIsolation(run: Run, changes: [AgentChange], in live: Project, candidate: Project) throws {
        guard !run.requestID.isEmpty, scheduler.hasOtherActive(excluding: run.requestID) else { return }
        guard case .clip(let ownedClipID) = run.scope else {
            throw HarnessError.invalid(isolationRefusal(targetClipID: nil, excluding: run.requestID, in: live))
        }
        let otherClips = scheduler.activeClips(excluding: run.requestID)
        let words = ProjectClock.build(live).words
        var protectedWords: [(clipID: String, words: Set<String>, pauses: Set<String>)] = []
        for otherID in otherClips {
            if let clip = live.edits.clips.first(where: { $0.id == otherID }) {
                protectedWords.append((otherID, Self.clipWordIDs(of: clip, words: words), Self.clipPauseIDs(of: clip, in: live, words: words)))
            }
        }
        for change in changes {
            // A change's other versions are held to the run's clip as its applied patch is (#114 versions).
            for patch in change.patch + (change.alternates?.flatMap(\.patch) ?? []) {
                guard let tokens = AgentPatchPath.tokens(patch.path), let first = tokens.first else { continue }
                switch first {
                case .key("clipStyle"):
                    if tokens.count >= 3, tokens[1] == .key("captionPicks"), case .key(let clip) = tokens[2] {
                        if clip != ownedClipID {
                            throw HarnessError.invalid(isolationRefusal(targetClipID: clip, excluding: run.requestID, in: live))
                        }
                    } else if live.clipStyle == nil, let afterStyle = candidate.clipStyle,
                              Set(afterStyle.captionPicks.keys).isSubset(of: [ownedClipID]) {
                        break
                    } else {
                        throw HarnessError.invalid(isolationRefusal(targetClipID: nil, excluding: run.requestID, in: live))
                    }
                case .key("edits"):
                    if tokens.count >= 3, tokens[1] == .key("clips"), case .member(let clip) = tokens[2], clip != ownedClipID {
                        throw HarnessError.invalid(isolationRefusal(targetClipID: clip, excluding: run.requestID, in: live))
                    }
                    if tokens == [.key("edits"), .key("cutWordIds")] {
                        let before = Set(patch.before.aiArray.compactMap(\.aiString))
                        let after = Set(patch.after.aiArray.compactMap(\.aiString))
                        let touched = before.symmetricDifference(after)
                        for protected in protectedWords where !touched.isDisjoint(with: protected.words) {
                            throw HarnessError.invalid(isolationRefusal(targetClipID: protected.clipID, excluding: run.requestID, in: live))
                        }
                    }
                    if tokens == [.key("edits"), .key("cutPauseIds")] {
                        let before = Set(patch.before.aiArray.compactMap(\.aiString))
                        let after = Set(patch.after.aiArray.compactMap(\.aiString))
                        let touched = before.symmetricDifference(after)
                        for protected in protectedWords where !touched.isDisjoint(with: protected.pauses) {
                            throw HarnessError.invalid(isolationRefusal(targetClipID: protected.clipID, excluding: run.requestID, in: live))
                        }
                    }
                    if tokens.count == 3, tokens[1] == .key("corrections") || tokens[1] == .key("cutEdges"), case .key(let wordID) = tokens[2] {
                        for protected in protectedWords where protected.words.contains(wordID) {
                            throw HarnessError.invalid(isolationRefusal(targetClipID: protected.clipID, excluding: run.requestID, in: live))
                        }
                    }
                case .key("clipControls"):
                    if tokens.count >= 2, case .member(let clip) = tokens[1], clip != ownedClipID {
                        throw HarnessError.invalid(isolationRefusal(targetClipID: clip, excluding: run.requestID, in: live))
                    }
                case .key("clipEffects"):
                    if tokens.count >= 2, case .member(let id) = tokens[1] {
                        let clip = candidate.clipEffects.first(where: { $0.id == id })?.clipId
                            ?? live.clipEffects.first(where: { $0.id == id })?.clipId
                            ?? patch.after[ai: "clipId"].aiString ?? patch.before[ai: "clipId"].aiString
                        if clip != ownedClipID {
                            throw HarnessError.invalid(isolationRefusal(targetClipID: clip, excluding: run.requestID, in: live))
                        }
                    }
                case .key("motionCues"):
                    if tokens.count >= 2, case .member(let id) = tokens[1] {
                        let clip = candidate.motionCues.first(where: { $0.id == id })?.clipID
                            ?? live.motionCues.first(where: { $0.id == id })?.clipID
                            ?? patch.after[ai: "clipID"].aiString ?? patch.before[ai: "clipID"].aiString
                        if clip != ownedClipID {
                            throw HarnessError.invalid(isolationRefusal(targetClipID: clip, excluding: run.requestID, in: live))
                        }
                    }
                case .key("music"):
                    if tokens.count >= 2, case .member(let id) = tokens[1] {
                        let clip = candidate.music.first(where: { $0.id == id })?.clipId
                            ?? live.music.first(where: { $0.id == id })?.clipId
                            ?? patch.after[ai: "clipId"].aiString ?? patch.before[ai: "clipId"].aiString
                        if clip != ownedClipID {
                            throw HarnessError.invalid(isolationRefusal(targetClipID: clip, excluding: run.requestID, in: live))
                        }
                    }
                case .key("scenes"):
                    // A clip's graphics are its own (scene plan package 5).
                    if tokens.count >= 2, case .member(let id) = tokens[1] {
                        let clip = candidate.scenes.first(where: { $0.id == id })?.clipId
                            ?? live.scenes.first(where: { $0.id == id })?.clipId
                            ?? patch.after[ai: "clipId"].aiString ?? patch.before[ai: "clipId"].aiString
                        if clip != ownedClipID {
                            throw HarnessError.invalid(isolationRefusal(targetClipID: clip, excluding: run.requestID, in: live))
                        }
                    } else {
                        throw HarnessError.invalid(isolationRefusal(targetClipID: nil, excluding: run.requestID, in: live))
                    }
                case .key("voiceLab"):
                    if tokens == [.key("voiceLab"), .key("cleanAudio")], patch.before == .null, patch.after[ai: "mode"].aiString == "off" {
                        break
                    }
                    throw HarnessError.invalid(isolationRefusal(targetClipID: nil, excluding: run.requestID, in: live))
                default:
                    throw HarnessError.invalid(isolationRefusal(targetClipID: nil, excluding: run.requestID, in: live))
                }
            }
        }
    }

    static let proposalNotSaved = "This change couldn't be saved, so it wasn't made."

    /// The looks a run takes at one clip's finished picture: the look after a proposal, and one after its correction.
    static let looksPerClip = 2
    static let finishNow = "Finish now: this request already looked at this clip's finished picture twice."
    /// A look's result once Continue dropped its pictures, which never went out (review 2 of the finished picture, finding H).
    static let notShownAfterContinue = "Not shown: the request was continued, so these frames were never sent. Look again to see them."

    /// A proposal a look may draw (scene plan, package 2, review cause 2): propose_timeline and a revision hand one to the
    /// run for each clip of each change they returned, and one for a clip whose pictures changed without a row (B-roll, a
    /// screenshot, a stack). Every handle is bound to one clip: a row on one clip is its change id, and a row that names no
    /// clip, such as a revision across clips, gives `<row>@<clip>` for each clip it touched (review 2 of the finished
    /// picture, finding G).
    struct LookHandle: Equatable {
        let id: String
        /// The row it reads in the thread: `id`, or the row a per-clip handle was made from.
        let row: String
        let clipID: String
        /// The turn whose row it is: the run's own, or the earlier turn a revision changed.
        let turnID: String
        /// The row's patch and version as they were handed out.
        let patch: [AgentPatch]
        let version: Int?
        /// For a change without a row, the clip's footage placements as they were handed out.
        var footage: [ClipFootage]? = nil

        init(id: String, row: String? = nil, clipID: String, turnID: String, patch: [AgentPatch], version: Int?,
             footage: [ClipFootage]? = nil) {
            self.id = id
            self.row = row ?? id
            self.clipID = clipID
            self.turnID = turnID
            self.patch = patch
            self.version = version
            self.footage = footage
        }
    }

    /// The handle `id` that read_frames may show as the present state, checked against the saved rows and the project
    /// before anything is drawn, never against the run's own copy: still in the thread, not undone, not changed since it was
    /// handed out, not replaced by a later change whose patch overlaps it by `AgentPatchPath.overlaps`, and every field its
    /// patch wrote still as it wrote it, so a hand edit counts as a change. Kept or waiting is fine; anything else is refused
    /// with the reason.
    static func lookable(_ id: String, clipID: String?, looks: [String: LookHandle], turn: AgentTurn, project: Project) throws -> LookHandle {
        let turns = project.agentThread?.turns ?? []
        // A turn resumed after a stop runs again from its checkpoint: its own saved rows stay its handles, as they are now.
        let resumed = turns.first { $0.id == turn.id }?.changes.first { $0.id == id }.flatMap { row in
            row.clipId.map { LookHandle(id: id, clipID: $0, turnID: turn.id, patch: row.patch, version: row.version) }
        }
        guard let handle = looks[id] ?? resumed else {
            if turns.contains(where: { $0.id != turn.id && $0.changes.contains { $0.id == id } }) {
                throw HarnessError.invalid("Change \(id) belongs to another turn. Look at a change from this turn, or without proposal at the clip as it is now.")
            }
            throw HarnessError.invalid("There is no change \(id) in this turn. Use an id from propose_timeline's changes.")
        }
        if let clipID, clipID != handle.clipID {
            throw HarnessError.invalid("Change \(id) is on clip \(handle.clipID), not \(clipID). Leave clipId out to look at its clip.")
        }
        let changed = HarnessError.invalid("Change \(id) changed after propose_timeline returned it. Look without proposal at the clip as it is now.")
        if let footage = handle.footage {
            guard project.media.footage.filter({ $0.clipID == handle.clipID }) == footage else { throw changed }
            return handle
        }
        let rows = turns.flatMap { owner in owner.changes.map { (turn: owner.id, change: $0) } }
        let undone = HarnessError.invalid("Change \(id) was undone, so the picture can't show it.")
        guard let index = rows.firstIndex(where: { $0.turn == handle.turnID && $0.change.id == handle.row }) else {
            // The run's own row goes only when the editor's Undo brings back a project without it while the run goes on.
            if handle.turnID == turn.id { throw undone }
            throw HarnessError.invalid("Change \(id) is no longer in the chat, so the picture can't show it.")
        }
        let row = rows[index].change
        guard row.state != .undone, row.review != .undone else { throw undone }
        guard row.patch == handle.patch, row.reviewVersion == (handle.version ?? 1) else { throw changed }
        if let later = rows[(index + 1)...].first(where: { later in
            later.change.state != .undone && later.change.review != .undone
                && later.change.patch.contains { patch in row.patch.contains { AgentPatchPath.overlaps($0, patch) } }
        }) {
            guard later.turn == turn.id else {
                throw HarnessError.invalid("Change \(id) was replaced by a later change. Look without proposal at the clip as it is now.")
            }
            throw HarnessError.invalid("Change \(id) was replaced by \(later.change.id) in this turn. Look at \(later.change.id) instead.")
        }
        guard AgentTurns.holds(row.patch, in: project) else { throw changed }
        return handle
    }

    func perform(_ call: AgentChatReply.Call, run: inout Run, expectedProposalInputs: Project,
                 advanceOnRead: Bool = false) async throws -> Project? {
        var bounded = toolBounds(run)
        let start = ContinuousClock.now
        let snapshot = project
        var candidate = snapshot
        var turn = run.turn
        let output: JSONValue
        var appliedProposal = false
        var ok = false
        var scopedClipForStale: String? = nil
        var handedOut: [LookHandle] = []
        answer: do {
            // A directing run past its 45 minutes answers with what it has (scene plan package 5, step 4).
            if run.lastStep != nil { throw HarnessError.invalid(AgentScenes.outOfTime) }
            // Scene plan package 5: the scene and music tools answer only while the session's scene switch is on; off,
            // their names are unknown tools, as before.
            if scenes, let sceneTool = SceneTool(rawValue: call.tool) {
                // A page is made on the snapshot (its check takes minutes) and placed on the live project afterwards. The
                // check's time doesn't count against a directing run's 45 minutes.
                let page = sceneTool == .writeScene || sceneTool == .editScene
                // Review 5, cause 1: a write goes only to the clip the request aims at, resolved once here, and only onto
                // the clip as the model last read or wrote it. Both are checked before anything is made or measured.
                let aimedClip = AgentChatScope.resolve(request: bounded.turn.request, in: snapshot).clipID
                if page || sceneTool == .placeMusicMoment, let clipID = call.args[ai: "clipId"].aiString {
                    try requireAimedClip(clipID, aimed: aimedClip, in: snapshot)
                    guard SceneTools.Stamp(expectedProposalInputs, clipID: clipID) == SceneTools.Stamp(snapshot, clipID: clipID) else {
                        throw HarnessError.invalid(SceneTools.changedSinceRead)
                    }
                }
                if page { run.pageAttempts += 1; run.sceneClock.beginCheck(at: now()) }
                let answer: SceneTools.Answer
                do { answer = try await sceneAnswer(sceneTool, call.args, on: snapshot) } catch {
                    if page { run.sceneClock.endCheck(at: now()) }
                    throw error
                }
                if page { run.sceneClock.endCheck(at: now()) }
                guard !isStopped(run), !Task.isCancelled else { return nil }
                // After the wait the live project is the base: a read writes back nothing but its own step.
                candidate = project
                if sceneTool == .sceneGuide {
                    run.directing = true
                    run.sceneClock.direct()
                }
                var fields = answer.result.aiObject ?? [:]
                if sceneTool == .placeMusicMoment, let made = answer.project, let clipID = call.args[ai: "clipId"].aiString,
                   let entry = MusicProject.entry(for: clipID, in: made) {
                    let label = "Music: on \(SceneTools.quoted(answer.result[ai: "word"].aiString ?? ""))"
                    let placed = try placeMusic(entry, clipID: clipID, label: label, check: answer.result[ai: "needsYou"].aiString,
                                                from: snapshot, aimedClip: aimedClip, run: run, turn: &turn, bounded: bounded)
                    candidate = placed.project
                    fields["changeId"] = .string(placed.change.id)
                    appliedProposal = candidate != project
                } else if page, let made = answer.project, let clipID = call.args[ai: "clipId"].aiString,
                   let scene = ProjectScenes.scene(of: clipID, in: made) {
                    let placed = try placeScene(scene, from: snapshot, aimedClip: aimedClip, run: &run, turn: &turn, bounded: bounded)
                    candidate = placed.project
                    fields["changeId"] = .string(placed.change.id)
                    handedOut.append(LookHandle(id: placed.change.id, clipID: clipID, turnID: placed.turnID, patch: placed.change.patch,
                                                version: placed.change.version))
                    appliedProposal = candidate != project
                }
                output = .object(fields)
                if run.refusedTool == call.tool { run.refusal = nil; run.refusedTool = nil }
                ok = true
                break answer
            }
            guard let tool = HarnessTool(rawValue: call.tool) else { throw HarnessError.invalid("Unknown tool: \(call.tool)") }
            if tool == .proposeTimeline, mode == .askFirst { throw HarnessError.invalid("Waiting for Go.") }
            let timeline = tool == .proposeTimeline ? try HarnessChatTools.timeline(call.args) : nil
            if let timeline {
                if case .clip(let ownedClipID) = run.scope, Self.singleTargetClipID(in: timeline.0) == ownedClipID {
                    scopedClipForStale = ownedClipID
                }
            }
            if tool == .proposeTimeline, !Self.clipInputsMatch(expectedProposalInputs, snapshot, clipID: scopedClipForStale) {
                throw HarnessError.invalid("stale: the words changed")
            }
            if let timeline {
                try requireClipIsolation(run: run, arguments: timeline.0, revision: timeline.1, aim: bounded.turn.request.aim, in: snapshot)
                try AgentAimBounds.require(bounded.turn.request.aim, range: bounded.range, project: snapshot, arguments: timeline.0,
                                           revision: timeline.1, appliesStyleKit: turn.request.styleKit != nil)
                for list in timeline.4 {
                    for alt in list {
                        // A version is held to the run's clip as the main timeline is (#112 isolation, #114 versions).
                        try requireClipIsolation(run: run, arguments: alt.timeline, revision: timeline.1, aim: bounded.turn.request.aim, in: snapshot)
                        try AgentAimBounds.require(bounded.turn.request.aim, range: bounded.range, project: snapshot, arguments: alt.timeline,
                                                   revision: timeline.1, appliesStyleKit: turn.request.styleKit != nil)
                    }
                }
                let hasAlternates = timeline.4.contains { !$0.isEmpty }
                if hasAlternates, bounded.turn.request.aim?.kind != .change, turn.changes.contains(where: \.hasAlternates) {
                    throw HarnessError.invalid("Offer alternates on at most one change per turn.")
                }
            }
            let aim = bounded.turn.request.aim.flatMap { $0.kind == .change && timeline != nil ? $0 : nil }
            let revision = aim?.turnId ?? timeline?.1
            /// The project without the revised turn, or only its aimed change, where the revision is proposed, as on Windows
            /// (review 2 of the finished picture, finding D): a whole-turn revision takes the turn's own title away instead of
            /// adding a second one. The tool runs on the snapshot's basis; the proposal is then applied again on the live
            /// project's, so a note or hand edit saved during the await survives.
            func revisionBasis(_ source: Project) throws -> Project {
                guard let revision else { return source }
                var basis = try AgentTurns.undo(source, plan: AgentTurns.planUndo(source, turnId: revision, changeId: aim?.changeId),
                                                pinned: pinnedTurnIDs)
                // As on Windows, a clip the inverse removes stays in the tool basis, in its place, when the revision names it,
                // and one it doesn't name may go only without paid voice work.
                if let timeline {
                    let existing = Set(basis.edits.clips.map(\.id))
                    let targets = Set(try HarnessTimeline.readSeries(timeline.0).map(\.clipId))
                    let discarded = source.edits.clips.filter { !existing.contains($0.id) && !targets.contains($0.id) }
                    if !discarded.isEmpty {
                        let windows = StoryClips.lipsyncWindows(source)
                        let words = windows.isEmpty ? [] : ProjectClock.build(source).words
                        if discarded.contains(where: { clip in
                            source.voiceLab.wholeClipRevoices?.contains { $0.clipId == clip.id } == true
                                || StoryClips.times(clip, words: words).contains { span in windows.contains { StoryClips.overlaps(span, $0) } }
                        }) {
                            throw HarnessError.invalid("Revising this turn would remove a clip with paid voice work. Propose a new clip instead.")
                        }
                    }
                    for (index, clip) in source.edits.clips.enumerated() where !existing.contains(clip.id) && targets.contains(clip.id) {
                        let previous = source.edits.clips[..<index].last { earlier in basis.edits.clips.contains { $0.id == earlier.id } }
                        let position = previous.flatMap { earlier in basis.edits.clips.firstIndex { $0.id == earlier.id } }.map { $0 + 1 } ?? 0
                        basis.edits.clips.insert(clip, at: position)
                    }
                }
                return basis
            }
            if let revision {
                let original = snapshot.agentThread?.turns.first { $0.id == revision }
                if aim?.changeId != nil {
                    guard (timeline?.1 == nil || timeline?.1 == revision), original?.revisionOf != turn.id else {
                        throw HarnessError.invalid("Revise only the aimed change once per request.")
                    }
                } else if original?.isPending != true {
                    throw HarnessError.invalid("Turn \(revision.dropFirst()) is already kept. Propose a new change instead.")
                }
            }
            try Self.requireAimedChange(bounded.aimedChange, aim: aim, in: snapshot)
            /// The revision's new effects and cues take the aimed change's ids; others get ids outside it. A proposal that
            /// revises nothing never lands on another item by its number, and its text replaces the same text this turn added.
            func revisionIDs(_ applied: Project, basis: Project) -> (@Sendable ([ClipAutopilotOperation], Project) -> [ClipAutopilotOperation])? {
                guard let revision, let changeID = aim?.changeId,
                      let original = applied.agentThread?.turns.first(where: { $0.id == revision })?.changes.first(where: { $0.id == changeID })
                else { return revision == nil ? AgentChangeContext.proposalIDs(addedThisTurn: AgentChangeContext.addedEffects(turn, in: applied)) : nil }
                return AgentChangeContext.revisionIDs(original, basis: basis, applied: applied)
            }
            let toolBasis = try revisionBasis(snapshot)
            var arguments = call.args
            var unbought: [AgentTurn.Offer.Kind] = []
            if tool == .readFrames, call.args[ai: "picture"] == .string("finished") {
                // The live project already holds the run's proposals; a named one must be a handle this run was given,
                // still as it was handed out.
                if case .string(let id)? = call.args.aiObject?["proposal"] {
                    let handle = try Self.lookable(id, clipID: call.args[ai: "clipId"].aiString, looks: run.looks, turn: turn, project: snapshot)
                    if call.args.aiObject?["clipId"] == nil, case .object(var fields) = arguments {
                        fields["clipId"] = .string(handle.clipID)
                        arguments = .object(fields)
                    }
                }
                let clipID = arguments[ai: "clipId"].aiString
                // A directing run may look eight times a clip (scene plan package 5, decision 5), any other twice.
                if let clipID, run.finishedLooks[clipID, default: 0] >= (run.directing ? AgentScenes.directingLooks : Self.looksPerClip) {
                    throw HarnessError.invalid(run.directing ? AgentScenes.outOfLooks : Self.finishNow)
                }
                unbought = turn.offers.filter { offer in
                    offer.state != .bought && (offer.target == nil || offer.target == clipID)
                        && [.generateMusic, .revoice, .illustration, .lipSync].contains(offer.kind)
                }.map(\.kind)
            }
            let result = try await HarnessTools.call(tool, arguments: arguments, project: toolBasis, shared: shared,
                                                     projectURL: projectURL, decodeFrames: decodeFrames,
                                                     finishedFrames: finishedFrames, music: music, check: check, postableCap: context.capLeft, styleKit: turn.request.styleKit,
                                                     revisionIDs: revisionIDs(snapshot, basis: toolBasis))
            guard !isStopped(run), !Task.isCancelled else { return nil }
            if timeline != nil {
                bounded = toolBounds(run)
                turn = run.turn
                let currentAim = bounded.turn.request.aim.flatMap { $0.kind == .change ? $0 : nil }
                guard aim == currentAim else { throw HarnessError.invalid("The aimed change moved. Try the proposal again.") }
            }
            let live = project
            guard tool != .proposeTimeline || Self.clipInputsMatch(snapshot, live, clipID: scopedClipForStale) else {
                throw HarnessError.invalid("stale: the words changed")
            }
            try Self.requireAimedChange(bounded.aimedChange, aim: aim, in: live)
            if let timeline {
                try requireClipIsolation(run: run, arguments: timeline.0, revision: revision, aim: aim, in: live)
                try AgentAimBounds.require(bounded.turn.request.aim, range: bounded.range, project: live, arguments: timeline.0,
                                           revision: revision, appliesStyleKit: turn.request.styleKit != nil)
                for list in timeline.4 {
                    for alt in list {
                        try requireClipIsolation(run: run, arguments: alt.timeline, revision: revision, aim: aim, in: live)
                        try AgentAimBounds.require(bounded.turn.request.aim, range: bounded.range, project: live, arguments: alt.timeline,
                                                   revision: revision, appliesStyleKit: turn.request.styleKit != nil)
                    }
                }
            }
            candidate = live
            let firstOffer = turn.offers.count
            var fields = result.fields
            if let proposal = result.proposal {
                let basis = try revisionBasis(candidate)
                let change = try apply(proposal, result: result, to: candidate, turn: &turn, revision: revision,
                                       replacingChangeID: aim?.changeId, basis: basis, ids: revisionIDs(candidate, basis: basis))
                var isolationChanges = change.changes
                if revision != nil,
                   let delta = try AgentTurns.change(from: live, to: change.project, id: "isolation", label: "isolation", undoName: "isolation") {
                    isolationChanges.append(delta)
                }
                try requireClipIsolation(run: run, changes: isolationChanges, in: live, candidate: change.project)
                candidate = change.project
                fields["clipIds"] = .array(change.clipIDs.map(JSONValue.string))
                // One look handle for each clip of each change returned, bound to it, and one for each clip whose pictures
                // changed without a row; read_frames accepts only these, checked again against the live state before it draws.
                var listed: [JSONValue] = []
                for row in change.changes {
                    var clips: [String] = []
                    for clip in row.clipId.map({ [$0] }) ?? change.clipIDs where !clips.contains(clip) { clips.append(clip) }
                    let paths = JSONValue.array(row.patch.map { .string($0.path) })
                    if clips.isEmpty { listed.append(.object(["id": .string(row.id), "label": .string(row.label), "paths": paths])) }
                    for clip in clips {
                        let id = clips.count == 1 ? row.id : "\(row.id)@\(clip)"
                        handedOut.append(LookHandle(id: id, row: row.id, clipID: clip, turnID: revision ?? turn.id, patch: row.patch,
                                                    version: row.version))
                        listed.append(.object(["id": .string(id), "label": .string(clips.count == 1 ? row.label : "\(row.label), on clip \(clip)"),
                                               "paths": paths]))
                    }
                }
                var seen = Set<String>()
                for clip in change.clipIDs where seen.insert(clip).inserted && !change.changes.contains(where: { $0.clipId == clip }) {
                    let footage = change.project.media.footage.filter { $0.clipID == clip }
                    guard footage != live.media.footage.filter({ $0.clipID == clip }) else { continue }
                    run.pictureHandles += 1
                    let id = "\(turn.id)-p\(run.pictureHandles)"
                    handedOut.append(LookHandle(id: id, clipID: clip, turnID: turn.id, patch: [], version: nil, footage: footage))
                    listed.append(.object(["id": .string(id), "label": .string("The pictures on clip \(clip)"), "paths": .array([])]))
                }
                fields["changes"] = .array(listed)
                if !change.offers.isEmpty {
                    fields["offers"] = AgentChatPrompt.json(change.offers)
                }
                if revision != nil, mode != .claude { run.claims += AgentChatMatch.kinds(in: change.changes, projects: [change.project, live]) }
            }
            if tool == .offer {
                let offerID = "\(turn.id)-o\(turn.offers.count + 1)"
                turn.offers.append(try AgentOfferCatalog.make(id: offerID, fields: result.fields, project: candidate))
            }
            if tool == .pointTo, let panel = result.fields["panel"]?.aiString, let label = result.fields["label"]?.aiString {
                // Open Context Demo fills in a web address only when the creator typed or pasted it in one of their own
                // messages in this chat: never one from the transcript, a page, a skill, a summary or the model itself.
                var address = result.fields["url"]?.aiString
                let messages = ContextDemoChatLink.creatorMessages(thread: project.agentThread, request: run.turn.request,
                                                                   steers: run.steering)
                if let given = address, !ContextDemoChatLink.isCreators(given, in: messages) {
                    address = nil
                    fields["url"] = nil
                    fields["addressLeftOut"] = .string("That address isn't in any message the creator wrote in this chat, so Context demo opens without it. Ask the creator to paste it there.")
                } else if address != nil {
                    fields["pageScripts"] = .string("Page JavaScript stays off until the creator allows it in the panel. Charts are often drawn by it.")
                }
                var start = result.fields["start"]?.aiDouble, end = result.fields["end"]?.aiDouble
                // The range is on the clock of what was open when the creator sent the request, a clip or Full Take (also
                // when words were selected, which schedules against the whole project), unless the call names a clip. When
                // that isn't known it is never guessed: the link holds the range in memory only, so the panel shows it with
                // the reason beside Use the playhead, and the file keeps the link without it.
                var target = result.fields["target"]?.aiString
                var unknownClock: ClosedRange<Double>? = nil
                if target == nil, let from = start, let to = end, from <= to {
                    switch run.clock {
                    case .clip(let clip): target = clip
                    case .fullTake: break
                    case .unknown:
                        unknownClock = from...to
                        start = nil
                        end = nil
                        fields["start"] = nil
                        fields["end"] = nil
                        fields["rangeUnknown"] = .string("Which clip these times are on isn't known for this request, so Context demo shows them without placing them and asks the creator to use the playhead.")
                    }
                }
                if start != nil, let target { fields["target"] = .string(target) }
                // Only an address that passed the check fills in the panel, and only while this session holds the link.
                turn.addLink(.init(panel: panel, label: label, target: target, url: address, start: start, end: end,
                                   source: result.fields["source"]?.aiString, addressFromCreator: address != nil,
                                   unknownClockRange: unknownClock))
            }
            if tool == .check {
                turn.check = Self.readCheck(result.fields["checks"] ?? .null)
                if let clipID = call.args[ai: "clipId"].aiString {
                    run.checkedInput = .init(project: snapshot, clipID: clipID,
                        targets: call.args[ai: "targets"].aiArray.compactMap(\.aiString), turnID: turn.id)
                }
            }
            if tool == .readFrames, let text = HarnessFinishedPicture.notInPicture(unbought) { fields["notInPicture"] = .string(text) }
            if tool == .readFrames {
                let finished = result.fields["picture"] == .string("finished")
                if finished, let clipID = result.fields["clipId"]?.aiString { run.finishedLooks[clipID, default: 0] += 1 }
                let clipTimes = result.fields["frames"]?.aiArray.filter { $0[ai: "shown"] != .bool(false) }.map { $0[ai: "clipSeconds"] } ?? []
                let waiting = run.images.count
                defer { if run.images.count > waiting { run.waitingLooks.append(run.results.count) } }
                run.images += Array(result.images.prefix(4)).enumerated().compactMap { index, frame in
                    guard let jpeg = Data(base64Encoded: frame.jpeg) else { return nil }
                    let label: String
                    if finished, clipTimes.indices.contains(index), case .number(let seconds) = clipTimes[index] {
                        label = "Finished frame of the clip at \(HarnessFinishedPicture.seconds(seconds)) seconds"
                    } else { label = "Source frame at \(frame.actual) seconds" }
                    return LLMImage(label: label, mediaType: "image/jpeg", data: jpeg, width: 0, height: 0)
                }
            }
            if turn.offers.count > firstOffer {
                fields["offerId"] = nil
                fields["offers"] = AgentChatPrompt.json(Array(turn.offers.dropFirst(firstOffer)))
            }
            output = .object(fields)
            let refusal = result.fields["refusals"]?.aiArray.last?[ai: "reason"].aiString
            if refusal != nil || run.refusedTool == call.tool {
                run.refusal = refusal
                run.refusedTool = refusal == nil ? nil : call.tool
            }
            ok = refusal == nil
            appliedProposal = result.proposal != nil && candidate != live
        } catch {
            guard !isStopped(run), !Task.isCancelled else { return nil }
            candidate = project
            turn = run.turn
            let refusal = (error as? AgentTurns.Refusal) == .outsideAim ? AgentAimBounds.changeRefusal
                : ((error as? LocalizedError)?.errorDescription ?? "The change was refused.")
            // A page the checker refused is noted in the turn by its verdict and first fix, not the whole report.
            run.refusal = scenes && SceneTool(rawValue: call.tool) != nil ? SceneTools.shortRefusal(refusal) : refusal
            run.refusedTool = call.tool
            output = .object(["refusal": .string(refusal)])
        }
        let seconds = start.duration(to: .now).components
        let duration = Int(seconds.seconds * 1000 + seconds.attoseconds / 1_000_000_000_000_000)
        let linkLabel = ok && call.tool == HarnessTool.pointTo.rawValue ? output[ai: "label"].aiString : nil
        // A look changes no row: its step keeps the saved row's changes, not the run's copy, so a look refused after the
        // editor's Undo never writes the undone change back into the row (review 2 of the finished picture, finding F).
        if call.tool == HarnessTool.readFrames.rawValue, let saved = project.agentThread?.turns.first(where: { $0.id == turn.id }) {
            turn.changes = saved.changes
        }
        turn.steps.append(.init(tool: call.tool, ok: ok, digest: linkLabel ?? String(AgentChatPrompt.text(output).prefix(240)), ms: duration))
        run.results.append(.object(["tool": .string(call.tool), "args": call.args, "result": output, "ok": .bool(ok)]))
        let saved = try save(turn, in: candidate, appliedProposal: appliedProposal)
        if appliedProposal, saved == nil {
            // The project refused the save, so the edit never happened: tell the model so.
            run.refusal = Self.proposalNotSaved
            run.refusedTool = call.tool
            var refused = run.turn
            refused.steps = turn.steps
            refused.steps[refused.steps.count - 1].ok = false
            refused.steps[refused.steps.count - 1].digest = Self.proposalNotSaved
            turn = refused
            run.results[run.results.count - 1] = .object([
                "tool": .string(call.tool), "args": call.args,
                "result": .object(["refusal": .string(Self.proposalNotSaved)]), "ok": .bool(false)
            ])
            appliedProposal = false
        }
        if appliedProposal { for handle in handedOut { run.looks[handle.id] = handle } }
        run.turn = turn
        if advanceOnRead, ok, call.tool.hasPrefix("read_") {
            return Self.clipInputsMatch(snapshot, candidate, clipID: run.scope.clipID) ? saved : snapshot
        }
        return appliedProposal ? saved : nil
    }

    /// A scene or music tool's answer on `snapshot` (scene plan package 5). The arguments are checked first, by the rules
    /// Windows shares; a page that passes comes back as the project it makes, not saved.
    private func sceneAnswer(_ tool: SceneTool, _ arguments: JSONValue, on snapshot: Project) async throws -> SceneTools.Answer {
        guard sceneTools else { throw HarnessError.invalid(AgentScenes.notListedRefusal) }
        try SceneToolArguments.check(tool, arguments)
        switch tool {
        case .sceneGuide: return .init(result: try SceneTools.guide(arguments: arguments, shared: shared), project: nil)
        case .writeScene, .editScene, .readScene, .musicFacts, .placeMusicMoment:
            return try await SceneTools.call(tool, arguments: arguments, project: snapshot, shared: shared, host: sceneHost, music: music)
        }
    }

    /// A made scene as a change row on the live project (step 3): one row a call, "Graphics: 4 moments", with Keep and Undo
    /// like any proposal. Aimed at a graphics row, it revises that row instead, by the same rules as a timeline's revision;
    /// aimed at any other row it is outside the aim. The scene is placed on the live project, never the snapshot.
    private func placeScene(_ scene: ProjectScene, from snapshot: Project, aimedClip: String?, run: inout Run, turn: inout AgentTurn, bounded: Run)
        throws -> (project: Project, change: AgentChange, turnID: String) {
        let live = project
        try requireAimedClip(scene.clipId, aimed: aimedClip, in: live)
        let placed = try SceneTools.rebase(scene, from: snapshot, onto: live)
        let label = SceneTools.label(scene)
        if let aim = bounded.turn.request.aim, aim.kind == .change, let revision = aim.turnId, let changeID = aim.changeId {
            guard let aimed = bounded.aimedChange, Self.isSceneRow(aimed, sceneID: scene.id) else {
                throw HarnessError.invalid(AgentAimBounds.changeRefusal)
            }
            try Self.requireAimedChange(aimed, aim: aim, in: live)
            if let owner = scheduler.running.first(where: { $0.turnID == revision && $0.id != run.requestID }) {
                throw HarnessError.invalid(isolationRefusal(targetClipID: owner.scope.clipID, excluding: run.requestID, in: live))
            }
            let basis = try AgentTurns.undo(live, plan: AgentTurns.planUndo(live, turnId: revision, changeId: changeID), pinned: pinnedTurnIDs)
            let revised = try AgentTurns.revise(live, proposed: SceneTools.placing(scene, in: basis), turnId: revision, revisionId: turn.id,
                                                changeId: "\(revision)-\(turn.id)", label: label, undoName: "Revise agent edit",
                                                replacingChangeID: changeID, pinned: pinnedTurnIDs)
            guard let row = revised.agentThread?.turns.first(where: { $0.id == revision })?.changes.first(where: { $0.id == changeID }) else {
                throw HarnessError.invalid(AgentTurns.staleRevision)
            }
            try requireClipIsolation(run: run, changes: [row], in: live, candidate: revised)
            let kept = mode == .claude ? try AgentTurns.keepChange(revised, turnId: revision, changeId: changeID, at: nil, pinned: pinnedTurnIDs) : revised
            // The run revised the row itself: its later steps revise the row as it is now, not as the turn took aim.
            run.aimedChange = kept.agentThread?.turns.first { $0.id == revision }?.changes.first { $0.id == changeID }
            return (kept, row, revision)
        }
        let count = turn.changes.count
        try appendReviewChange(from: live, to: placed, label: label, check: nil, turn: &turn)
        guard turn.changes.count > count else { throw HarnessError.invalid("The page is as it was: nothing changed.") }
        turn.changes[turn.changes.count - 1].clipId = scene.clipId
        try requireClipIsolation(run: run, changes: [turn.changes[turn.changes.count - 1]], in: live, candidate: placed)
        if mode == .claude { turn.wasKept = true }
        return (placed, turn.changes[turn.changes.count - 1], turn.id)
    }

    /// A placed music moment as a change row on the live project (step 5), as a page is: one row a call, "Music: on “two”",
    /// with Keep and Undo. When the placer says it replaces more than where the music starts, the row waits for the creator
    /// with `check`. Aimed at a row, a moment is outside the aim.
    private func placeMusic(_ entry: ProjectMusic, clipID: String, label: String, check: String?, from snapshot: Project, aimedClip: String?,
                            run: Run, turn: inout AgentTurn, bounded: Run) throws -> (project: Project, change: AgentChange) {
        if let aim = bounded.turn.request.aim, aim.kind == .change { throw HarnessError.invalid(AgentAimBounds.changeRefusal) }
        let live = project
        try requireAimedClip(clipID, aimed: aimedClip, in: live)
        let placed = try SceneTools.rebaseMusic(entry, clipID: clipID, from: snapshot, onto: live)
        let count = turn.changes.count
        try appendReviewChange(from: live, to: placed, label: label, check: check, turn: &turn)
        guard turn.changes.count > count else { throw HarnessError.invalid("The music is as it was: nothing changed.") }
        turn.changes[turn.changes.count - 1].clipId = clipID
        try requireClipIsolation(run: run, changes: [turn.changes[turn.changes.count - 1]], in: live, candidate: placed)
        if mode == .claude { turn.wasKept = true }
        return (placed, turn.changes[turn.changes.count - 1])
    }

    /// A request aimed at one clip writes graphics and music only on it (review 5, cause 1); one aimed at no clip, or at the
    /// whole recording, chooses its clip.
    private func requireAimedClip(_ clipID: String, aimed: String?, in project: Project) throws {
        guard let aimed, aimed != clipID else { return }
        throw HarnessError.invalid(AgentAimBounds.clipRefusal(clipLabel(aimed, in: project)))
    }

    /// Whether `change` is a graphics row of scene `sceneID`: every path it wrote is inside that scene.
    nonisolated static func isSceneRow(_ change: AgentChange, sceneID: String) -> Bool {
        !change.patch.isEmpty && change.patch.allSatisfy { patch in
            AgentPatchPath.tokens(patch.path).map { $0.starts(with: [.key("scenes"), .member(sceneID)]) } ?? false
        }
    }

    /// A revision replaces its aimed row, so the row must still be as it was when the turn took aim: one kept, chosen or
    /// undone meanwhile is the creator's decision, and the revision is refused with no change (#114 T4).
    nonisolated static func requireAimedChange(_ expected: AgentChange?, aim: AgentAim?, in project: Project) throws {
        guard aim?.changeId != nil else { return }
        guard let expected, aimedChange(aim, in: project) == expected else { throw HarnessError.invalid(AgentTurns.staleRevision) }
    }

    private func appendReviewChange(from before: Project, to after: Project, label: String, check: String?, turn: inout AgentTurn) throws {
        guard var change = try AgentTurns.change(from: before, to: after, id: "\(turn.id)-c\(turn.changes.count + 1)",
                                                 label: label, undoName: "Agent edit", turnId: turn.id) else { return }
        change.check = check
        change.review = check != nil && mode != .claude ? .needsYou : .applied
        change.version = 1
        turn.changes.append(change)
    }

    private func appendPartReviewChanges(from before: Project, to after: Project, clipID: String, label: String,
                                         checks: [String: String], turn: inout AgentTurn) throws {
        guard let clipIndex = after.edits.clips.firstIndex(where: { $0.id == clipID }) else { return }
        let clip = after.edits.clips[clipIndex]
        let parts = clip.playParts
        let pending = parts.indices.filter { checks["part-\($0)"] != nil }
        let priorParts = before.edits.clips.first { $0.id == clipID }?.parts ?? []
        let proposedIDs = Set(parts.map(\.id))
        let survivingIDs = proposedIDs.intersection(priorParts.map(\.id))
        func slot(_ arrangement: [ClipPart], at index: Int) -> (String?, String?) {
            (arrangement.prefix(index).last { survivingIDs.contains($0.id) }?.id,
             arrangement.dropFirst(index + 1).first { survivingIDs.contains($0.id) }?.id)
        }
        let priorSlots = priorParts.enumerated().map { (part: $0.element, slot: slot(priorParts, at: $0.offset)) }
        let unmatched = priorSlots.filter { !survivingIDs.contains($0.part.id) }
        let words = ProjectClock.build(after).words
        let order = Dictionary(uniqueKeysWithValues: words.enumerated().map { ($0.element.id, $0.offset) })
        var staged = parts.map(Optional.some)
        var checkpoints: [(Project, String?)] = []

        func appendCombined() throws {
            let check = checks["clip"] ?? pending.first.flatMap { checks["part-\($0)"] }
            try appendReviewChange(from: before, to: after, label: label, check: check, turn: &turn)
        }

        for index in pending {
            let part = parts[index]
            let proposedSlot = slot(parts, at: index)
            if let prior = priorSlots.first(where: { $0.part.id == part.id }) {
                staged[index] = prior.part == part || prior.slot == proposedSlot ? prior.part : nil
                continue
            }
            let candidates = unmatched.filter { $0.slot == proposedSlot }.map(\.part)
            let overlapping = candidates.filter {
                order[$0.startWordId, default: 0] <= order[part.endWordId, default: 0] &&
                order[part.startWordId, default: 0] <= order[$0.endWordId, default: 0]
            }
            guard overlapping.count <= 1 else { try appendCombined(); return }
            staged[index] = overlapping.first ??
                (priorParts.count == parts.count && unmatched.count == 1 ? candidates.first : nil)
        }
        // Replacements sharing a slot must keep the old parts' order; otherwise Undo could restore one at the wrong end.
        var lastInSlot: [[String]: Int] = [:]
        for index in pending {
            guard let prior = staged[index], prior.id != parts[index].id,
                  let priorIndex = priorParts.firstIndex(where: { $0.id == prior.id }) else { continue }
            let (lead, trail) = slot(parts, at: index)
            let key = [lead ?? "", trail ?? ""]
            if let last = lastInSlot[key], last >= priorIndex { try appendCombined(); return }
            lastInSlot[key] = priorIndex
        }

        func capture(_ check: String?) -> Bool {
            let subset = staged.compactMap { $0 }
            if subset.isEmpty && check == nil { return true }
            var snapshot = after
            if subset != parts {
                var range = clip
                range.startWordId = subset.min { order[$0.startWordId, default: 0] < order[$1.startWordId, default: 0] }?.startWordId ?? clip.startWordId
                range.endWordId = subset.max { order[$0.endWordId, default: 0] < order[$1.endWordId, default: 0] }?.endWordId ?? clip.endWordId
                range.parts = subset.count > 1 ? subset : nil
                range.kind = subset.count > 1 ? clip.kind : nil
                if subset.first?.startWordId != parts.first?.startWordId { range.leadInSeconds = nil }
                guard StoryClips.valid(range, words: words) else { return false }
                snapshot.edits.clips[clipIndex] = range
            }
            checkpoints.append((snapshot, check))
            return true
        }

        guard capture(checks["clip"]) else { try appendCombined(); return }
        for index in pending {
            staged[index] = parts[index]
            guard capture(checks["part-\(index)"]) else { try appendCombined(); return }
        }
        var previous = before
        for (snapshot, check) in checkpoints {
            try appendReviewChange(from: previous, to: snapshot, label: label, check: check, turn: &turn)
            previous = snapshot
        }
    }

    private func apply(_ proposal: HarnessProposal, result: HarnessResult, to live: Project,
                       turn: inout AgentTurn, revision: String?, replacingChangeID: String?, basis: Project,
                       ids: (@Sendable ([ClipAutopilotOperation], Project) -> [ClipAutopilotOperation])?)
        throws -> (project: Project, clipIDs: [String], changes: [AgentChange], offers: [AgentTurn.Offer]) {
        let refused = Set(result.fields["refusals"]?.aiArray.compactMap { $0[ai: "timelineIndex"].aiInt } ?? [])
        var edited = basis
        var clipIDs: [String] = []
        var revisionCheck: String?
        var revisionAlternates: [AgentChange.Alternate]?
        var revisionChosenAlternate: String?
        var revisionOffers: [AgentTurn.Offer] = []
        var revisionRanges: [(clipID: String, checks: [String: String])] = []
        let firstChange = turn.changes.count
        let labels = result.fields["labels"]?.aiArray ?? []
        for (index, timeline) in proposal.timelines.enumerated() where !refused.contains(index) {
            let previousChangeCount = turn.changes.count
            let pinned = try proposal.pin(to: edited)
            let transcript = timeline.recordingKey.flatMap { HarnessRecording.cachedTranscript($0, cache: DataLocations().cache) }
            let target = try pinned.clipID(at: index)
            let checks = result.reviewChecks.indices.contains(index) ? result.reviewChecks[index] : [:]
            let alternates = result.alternates.indices.contains(index) ? result.alternates[index] : []
            if !alternates.isEmpty {
                let mainReview = try pinned.review(edited, shared: shared, at: index, recordingTranscript: transcript,
                                                   preparedMusic: result.preparedMusic, styleKit: turn.request.styleKit, ids: ids)
                let mainLabel = labels.indices.contains(index) ? labels[index].aiString : nil
                var versions: [AgentAlternates.VersionInput] = [
                    .init(timeline: timeline, project: mainReview.project, pending: mainReview.pending, label: mainLabel, checks: checks)
                ]
                for alt in alternates {
                    let altProposal = try HarnessProposal(timelines: [alt.timeline], project: edited)
                    let altTranscript = alt.timeline.recordingKey.flatMap { HarnessRecording.cachedTranscript($0, cache: DataLocations().cache) }
                    let altReview = try altProposal.reviewForClip(edited, shared: shared, clipIDOverride: target, at: 0,
                                                                  recordingTranscript: altTranscript, preparedMusic: result.preparedMusic,
                                                                  styleKit: turn.request.styleKit, ids: ids)
                    versions.append(.init(timeline: alt.timeline, project: altReview.project, pending: altReview.pending,
                                          label: alt.label, checks: alt.checks))
                }
                let slot = try AgentAlternates.validate(versions, basis: edited, clipID: target)
                let cardLabel = mainLabel ?? AgentAlternates.defaultCardLabel(slot)
                var built: [AgentChange.Alternate] = []
                var claudeCandidates: [AgentAlternates.ClaudeCandidate] = []
                var nextOfferNumber = turn.offers.count + revisionOffers.count
                for (vIndex, version) in versions.enumerated() {
                    let letter = AgentAlternates.letters[vIndex]
                    let versionLabel = AgentAlternates.versionLabel(for: version, all: versions, slot: slot, basis: edited,
                                                                    clipID: target, isMain: vIndex == 0)
                    let versionPatch = try AgentTurns.change(from: edited, to: version.project, id: "alt", label: versionLabel, undoName: "Agent edit")?.patch ?? []
                    let versionCheck = version.checks.keys.sorted().first.flatMap { version.checks[$0] }
                    var offerId: String?
                    for pending in version.pending {
                        nextOfferNumber += 1
                        let created = try buildAlternateOffer(offerId: "\(turn.id)-o\(nextOfferNumber)", pending: pending,
                                                              versionProject: version.project, target: target)
                        turn.offers.append(created)
                        offerId = offerId ?? created.id
                    }
                    guard !versionPatch.isEmpty || offerId != nil else {
                        throw HarnessError.invalid("Every alternate version must change the project.")
                    }
                    built.append(.init(id: letter, label: versionLabel, patch: versionPatch, check: versionCheck, offerId: offerId))
                    claudeCandidates.append(.init(project: version.project, patch: versionPatch, check: versionCheck, offerId: offerId))
                }
                if let revision {
                    // A revised row's versions resolve their offers on the row's own turn, named after that turn + revising turn so IDs never collide (#129 Invariant 4).
                    let moved = Set(built.compactMap(\.offerId))
                    func rowID(_ id: String) -> String { "\(revision)-\(id)" }
                    revisionOffers.append(contentsOf: turn.offers.filter { moved.contains($0.id) }.map { offer in
                        var copy = offer
                        copy.id = rowID(offer.id)
                        return copy
                    })
                    turn.offers.removeAll { moved.contains($0.id) }
                    built = built.map { item in
                        guard let id = item.offerId else { return item }
                        var copy = item
                        copy.offerId = rowID(id)
                        return copy
                    }
                }
                let chosenIndex = mode == .claude
                    ? AgentAlternates.pickForClaudeMode(claudeCandidates, basis: edited, clipID: target, shared: shared, projectURL: projectURL)
                    : built.firstIndex(where: { !$0.patch.isEmpty }) ?? 0
                let chosen = built[chosenIndex]
                let chosenUnbound = chosen.patch.isEmpty
                if revision == nil {
                    let changeID = "\(turn.id)-c\(turn.changes.count + 1)"
                    var row = try AgentTurns.change(from: edited, to: versions[chosenIndex].project, id: changeID, label: cardLabel, undoName: "Agent edit")
                        ?? AgentChange(id: changeID, label: cardLabel, undoName: "Agent edit", state: .applied, patch: [])
                    row.check = chosen.check
                    row.review = mode == .claude && !chosenUnbound ? .kept : .needsYou
                    row.version = 1
                    row.clipId = target
                    row.alternates = built
                    row.chosenAlternate = chosen.id
                    turn.changes.append(row)
                } else {
                    revisionAlternates = built
                    revisionChosenAlternate = chosen.id
                    revisionCheck = chosen.check
                }
                clipIDs.append(target)
                edited = versions[chosenIndex].project
                continue
            }
            if revision != nil, !checks.isEmpty { revisionRanges.append((target, checks)) }
            var checkpoints: [(ClipAutopilotOperation, Project)] = []
            let capture: ((ClipAutopilotOperation, Project) -> Void)? = checks.isEmpty ? nil : {
                checkpoints.append(($0, $1))
            }
            let review = try pinned.review(edited, shared: shared, at: index, recordingTranscript: transcript,
                                           preparedMusic: result.preparedMusic, styleKit: turn.request.styleKit, ids: ids,
                                           checkpoint: capture)
            let label = labels.indices.contains(index) ? labels[index].aiString ?? timeline.reason : timeline.reason
            var previous = edited
            let effectPrefix = "\(target.prefix(48))-plan-fx-"
            for (operation, project) in checkpoints {
                let key = operation.id.hasPrefix(effectPrefix) ? "effect-" + operation.id.dropFirst(effectPrefix.count) : operation.id
                let changeLabel = operation.reason.isEmpty ? label : operation.reason
                let firstPartCheck = key == "clip" ? checks.keys.sorted().first(where: { $0.hasPrefix("part-") }) : nil
                if revision != nil {
                    if key != "clip", revisionCheck == nil, previous != project { revisionCheck = checks[key] }
                } else if firstPartCheck != nil {
                    try appendPartReviewChanges(from: previous, to: project, clipID: target, label: changeLabel, checks: checks, turn: &turn)
                } else {
                    try appendReviewChange(from: previous, to: project, label: changeLabel, check: checks[key], turn: &turn)
                }
                previous = project
            }
            if revision == nil {
                try appendReviewChange(from: previous, to: review.project, label: label, check: nil, turn: &turn)
                for changeIndex in previousChangeCount..<turn.changes.count { turn.changes[changeIndex].clipId = target }
            }
            clipIDs.append(target)
            var rewrites = review.pending.filter { $0.decision == .rewrite }.makeIterator()
            for action in result.fields["pricedActions"]?.aiArray ?? [] where action[ai: "timelineIndex"].aiInt == index {
                guard let actionKind = action[ai: "kind"].aiString else { continue }
                let kind = actionKind == "generateIllustration" ? "illustration" : actionKind
                var fields: [String: JSONValue] = ["kind": .string(kind), "target": .string(target),
                    "brief": action[ai: "prompt"], "quote": action[ai: "price"]]
                if actionKind == "rewrite" {
                    let words = ProjectClock.build(review.project).words
                    guard case .rewrite(.selection(let range), let text)? = rewrites.next()?.action,
                          words.indices.contains(range.lowerBound), words.indices.contains(range.upperBound) else {
                        throw HarnessError.invalid("The rewrite words are no longer available.")
                    }
                    fields["kind"] = .string("revoice")
                    fields["brief"] = .string(text)
                    fields["words"] = .array(words[range].map { .string($0.id) })
                }
                turn.offers.append(try AgentOfferCatalog.make(id: "\(turn.id)-o\(turn.offers.count + 1)", fields: fields, project: review.project))
            }
            edited = review.project
        }
        let existingClips = Set(live.edits.clips.map(\.id))
        turn.addClipReferences(clipIDs.filter { !existingClips.contains($0) }, in: edited)
        if mode == .claude && !turn.changes.contains(where: { $0.state == .applied && $0.hasAlternates && $0.patch.isEmpty }) {
            turn.wasKept = true
        }
        guard let revision else { return (edited, clipIDs, Array(turn.changes.dropFirst(firstChange)), []) }
        guard edited != basis || !revisionOffers.isEmpty else { return (live, clipIDs, [], []) }
        let revisionChosenUnbound = revisionAlternates?.first(where: { $0.id == revisionChosenAlternate })?.patch.isEmpty == true
        let revised = try AgentTurns.revise(live, proposed: edited, turnId: revision, revisionId: turn.id,
                                            changeId: "\(revision)-\(turn.id)", label: labels.first?.aiString ?? proposal.timeline.reason,
                                            undoName: "Revise agent edit", checkFromBasis: { basis in
            for (clipID, checks) in revisionRanges {
                guard let clip = edited.edits.clips.first(where: { $0.id == clipID }) else { continue }
                let prior = basis.edits.clips.first { $0.id == clipID }
                if prior == nil, let check = checks["clip"] { return check }
                let priorParts = prior?.playParts ?? []
                let parts = clip.playParts
                let survivingIDs = Set(priorParts.map(\.id)).intersection(parts.map(\.id))
                for (index, part) in parts.enumerated() {
                    guard let check = checks["part-\(index)"] else { continue }
                    guard let priorIndex = priorParts.firstIndex(of: part) else { return check }
                    let priorPredecessors = survivingIDs.intersection(priorParts.prefix(priorIndex).map(\.id))
                    let newPredecessors = survivingIDs.intersection(parts.prefix(index).map(\.id))
                    if priorPredecessors != newPredecessors { return check }
                }
            }
            return revisionCheck
        }, reviewIfChecked: mode == .claude && !revisionChosenUnbound ? .applied : .needsYou, replacingChangeID: replacingChangeID,
           alternates: revisionAlternates, chosenAlternate: revisionChosenAlternate, pinned: pinnedTurnIDs, offers: revisionOffers)
        let changes = revised.agentThread?.turns.first(where: { $0.id == revision })?.changes ?? []
        if let replacingChangeID {
            let keptProject: Project
            if mode == .claude && !revisionChosenUnbound {
                keptProject = (revisionAlternates?.count ?? 0) > 1
                    ? try AgentTurns.keepVersions(revised, turnId: revision, changeId: replacingChangeID, pinned: pinnedTurnIDs)
                    : try AgentTurns.keepChange(revised, turnId: revision, changeId: replacingChangeID, at: nil, pinned: pinnedTurnIDs)
            } else {
                keptProject = revised
            }
            return (keptProject, clipIDs, changes.filter { $0.id == replacingChangeID }, revisionOffers)
        }
        return (mode == .claude && !revisionChosenUnbound ? try AgentTurns.keep(revised, turnId: revision, at: nil, pinned: pinnedTurnIDs) : revised, clipIDs, changes, revisionOffers)
    }

    private func buildAlternateOffer(offerId: String, pending: ClipAutopilotOperation, versionProject: Project, target: String) throws -> AgentTurn.Offer {
        var offerFields: [String: JSONValue] = ["target": .string(target)]
        switch pending.action {
        case .rewrite(.selection(let range), let text):
            let words = ProjectClock.build(versionProject).words
            guard range.lowerBound >= 0, range.upperBound < words.count, range.count <= 500 else {
                throw HarnessError.invalid("The rewrite words are no longer available for an offer.")
            }
            offerFields["kind"] = .string("revoice")
            offerFields["brief"] = .string(text)
            if let quote = try Self.revoiceCeilingQuote(project: versionProject, words: words, range: range, replacementText: text, shared: shared) {
                offerFields["quote"] = .string(quote)
            }
            offerFields["words"] = .array(words[range].map { .string($0.id) })
            return try AgentOfferCatalog.make(id: offerId, fields: offerFields, project: versionProject)
        case .music(let cue):
            offerFields["kind"] = .string("generateMusic")
            offerFields["brief"] = .string(cue.picked.prompt)
            if let quote = try HarnessProposal.musicPrice(in: versionProject, shared: shared, clipID: target) {
                offerFields["quote"] = .string(quote)
            }
            return try AgentOfferCatalog.make(id: offerId, fields: offerFields, project: versionProject, musicShape: cue.picked.timelineShape)
        default:
            throw HarnessError.invalid(AgentAlternates.tasteOnly)
        }
    }

    /// Truthful single-click ceiling for an inline voice rewrite take run: `VoiceLabPricing.maximumCandidates` TTS takes
    /// (with up to `VoiceLabPatchConstants.SEAM_SEARCH_WORDS` bridge words on each side) plus Scribe QA per candidate,
    /// rounded up to $0.01 (#129 §2.2).
    nonisolated static func revoiceCeilingQuote(project: Project, words: [TimedWord], range: ClosedRange<Int>,
                                                replacementText: String, shared: SharedResources) throws -> String? {
        let cut = Set(project.edits.cutWordIds)
        func textOf(_ word: TimedWord) -> String { project.edits.corrections[word.id] ?? word.text }
        var left: [String] = []
        var i = range.lowerBound - 1
        while i >= 0 && left.count < VoiceLabPatchConstants.SEAM_SEARCH_WORDS {
            if words[i].kind == .word && !cut.contains(words[i].id) { left.append(textOf(words[i])) }
            i -= 1
        }
        left.reverse()
        var right: [String] = []
        var j = range.upperBound + 1
        while j < words.count && right.count < VoiceLabPatchConstants.SEAM_SEARCH_WORDS {
            if words[j].kind == .word && !cut.contains(words[j].id) { right.append(textOf(words[j])) }
            j += 1
        }
        let script = (left + [replacementText] + right).filter { !$0.isEmpty }.joined(separator: " ")
        let characters = max(1, script.unicodeScalars.count)
        let catalog = try VoiceLabPriceCatalog.load(shared: shared)
        let tts = try VoiceLabPricing.estimate(operation: .elevenLabsTextToSpeech, model: VoiceLabModel.patchingModelID,
                                               units: Double(characters), candidates: VoiceLabPricing.maximumCandidates, catalog: catalog)
        let qa = try VoiceLabPricing.estimate(operation: .elevenLabsSpeechToText, model: ElevenLabsScribe.modelID,
                                              units: VoiceLabTakeProcessing.maximumQASeconds, candidates: 1, catalog: catalog)
        guard let ttsUsd = tts.usd, let qaUsd = qa.usd else { return nil }
        let total = ttsUsd + qaUsd * Decimal(VoiceLabPricing.maximumCandidates)
        let centsUp = VoiceLabMoney.rounded(total, scale: 2, .up)
        return AgentOfferCatalog.currency(centsUp)
    }

    func digest(for run: Run) async -> JSONValue {
        let snapshot = project
        let clip = run.scope.clipID ?? openClipID
        let listing = try? await HarnessTools.call(.readClips, arguments: .object([:]), project: snapshot, shared: shared)
        // Cancelled while the listing was read: nothing more is read from the chat, whose editor may be gone (r23 C4). The
        // request that would carry this digest is never built.
        if Task.isCancelled { return .object(["mode": .string(mode.rawValue)]) }
        var digest: [String: JSONValue] = ["mode": .string(mode.rawValue), "openClip": clip.map(JSONValue.string) ?? .null,
                                          "playhead": context.playhead.map(JSONValue.number) ?? .null,
                                          "capLeft": context.capLeft.map { .string(NSDecimalNumber(decimal: $0).stringValue) } ?? .null]
        func add(_ name: String, _ value: JSONValue) {
            var proposed = digest
            proposed[name] = value
            if AgentChatPrompt.text(.object(proposed)).utf8.count <= 3_000 { digest = proposed }
        }
        func addRows(_ name: String, _ rows: [JSONValue]) {
            var kept: [JSONValue] = []
            for row in rows {
                add(name, .array(kept + [row]))
                kept = digest[name]?.aiArray ?? []
            }
        }
        addRows("selection", context.selection.map(AgentChatPrompt.json))
        add("style", AgentChatPrompt.json(snapshot.clipStyle))
        if let clip, let decisions = try? await HarnessTools.call(.readDecisions, arguments: .object(["clipId": .string(clip)]), project: snapshot, shared: shared) {
            add("openClipDecisions", .object(decisions.fields))
        }
        let clips = listing?.fields["clips"]?.aiArray ?? []
        addRows("recordings", listing?.fields["recordings"]?.aiArray ?? [])
        addRows("clips", clips.filter { $0[ai: "id"].aiString == clip } + clips.filter { $0[ai: "id"].aiString != clip })
        let turns = (snapshot.agentThread?.turns ?? []).filter { $0.state != .queued }
        addRows("pending", turns.filter(\.isPending).map { turn in
            .object(["id": .string(turn.id), "changes": .array(turn.changes.map { .string($0.label) })])
        })
        addRows("handEdits", turns.suffix(2).flatMap(\.events).filter { $0.kind == .hand }.map {
            .object(["name": .string($0.undoName), "target": .string($0.target)])
        })
        return .object(digest)
    }

    /// The one rule for whether a turn's request text never went out (r17 R1, r18 V1). A turn this session admitted counts
    /// until its request crosses the connector gate, whatever its state; one that crossed it never counts. A turn from before
    /// this session (a reopened file) counts when it was stopped or failed with no reply, no steps and no changes, even if it
    /// went out before a quit (r19 W3).
    func neverSent(_ turn: AgentTurn) -> Bool {
        if unsentTurnIDs.contains(turn.id) { return true }
        if reachedConnectorTurnIDs.contains(turn.id) { return false }
        return (turn.state == .stopped || turn.state == .failed) && turn.summary.isEmpty && turn.steps.isEmpty && turn.changes.isEmpty
    }

    /// The thread the agent sees: every turn but the current one and queued rows. A turn whose request never went out
    /// (`neverSent`) gives no text: with no events it is left out, and with events it is only `{id, events}`, so a hand edit
    /// logged on it still reaches the agent (r17 R1, r18 V1). Its events never decide that its text goes out. Only the last
    /// 30 turns go; before them, `{creatorAddresses}` carries the web addresses the creator wrote in the turns left out.
    func history(excluding currentID: String) -> [JSONValue] {
        let turns = (project.agentThread?.turns ?? []).filter {
            $0.id != currentID && $0.state != .queued && (!neverSent($0) || !$0.events.isEmpty)
        }
        // The creator's own addresses outlive the window: the turns it leaves out pass on only the addresses they wrote.
        let earlier = turns.dropLast(30).filter { $0.kind == .agent && !neverSent($0) && $0.request.writtenByCreator }
        let addresses = ContextDemoChatLink.addresses(in: earlier.map(\.request.text).joined(separator: "\n"))
        let carried: [JSONValue] = addresses.isEmpty ? [] : [.object(["creatorAddresses": .array(addresses.suffix(20).map(JSONValue.string))])]
        return carried + turns.suffix(30).enumerated().map { index, turn in
            if neverSent(turn) { return .object(["id": .string(turn.id), "events": Self.historyEvents(turn)]) }
            var fields: [String: JSONValue] = ["id": .string(turn.id), "user": .string(turn.request.text), "summary": .string(turn.summary)]
            if index >= max(0, min(30, turns.count) - 6) {
                fields["state"] = .string(turn.state.rawValue)
                fields["changes"] = .array(turn.changes.map { .object(["label": .string($0.label), "state": .string($0.state.rawValue)]) })
                fields["offers"] = AgentChatPrompt.json(turn.offers)
                fields["events"] = Self.historyEvents(turn)
            }
            return .object(fields)
        }
    }

    private static func historyEvents(_ turn: AgentTurn) -> JSONValue {
        .array(turn.events.map { .object(["kind": .string($0.kind.rawValue), "name": .string($0.undoName), "target": .string($0.target)]) })
    }
}

enum AgentChatMatch {
    private static let categories: [(name: String, mentions: [String], paths: [String])] = [
        ("music", ["music", "soundtrack", "track"], ["music"]),
        ("captions", ["caption", "subtitles"], ["caption"]),
        ("look", ["look", "grade", "color", "colour"], ["look", "grade"]),
        ("punch-in", ["punch-in", "punch in", "zoom"], ["effects", "frame", "zoom"]),
        ("title", ["title", "headline"], ["title"])
    ]

    /// The categories an effect of an unknown kind may be.
    private static let effectCategories: Set<String> = ["title", "look", "punch-in"]

    /// The categories the changes show. A path names its own (music, captions, a zoom's keyframes), and a change inside an
    /// effect counts as that effect (review 2 of the finished picture, finding J): its kind comes from the patch's own value
    /// or, by its id, from `projects`, the project before or after the change. An effect whose kind can't be found counts as
    /// every effect category, so a truthful summary never costs a second request.
    static func kinds(in changes: [AgentChange], projects: [Project] = []) -> [String] {
        let patches = changes.filter { $0.state == .applied }.flatMap(\.patch)
        var found = Set<String>(), paths: [String] = []
        for patch in patches {
            guard let tokens = AgentPatchPath.tokens(patch.path), tokens.count >= 2, tokens[0] == .key("clipEffects"),
                  case .member(let id) = tokens[1] else {
                paths.append(patch.path.lowercased())
                continue
            }
            let own = [patch.before, patch.after].lazy.compactMap { $0[ai: "kind"].aiString.flatMap(ClipEffect.Kind.init(rawValue:)) }.first
            guard let kind = own ?? projects.lazy.compactMap({ $0.clipEffects.first { $0.id == id }?.kind }).first else {
                found.formUnion(effectCategories)
                continue
            }
            switch kind {
            case .title: found.insert("title")
            case .colourLook: found.insert("look")
            default: break
            }
        }
        return categories.filter { category in
            found.contains(category.name) || paths.contains { path in category.paths.contains { path.contains($0) } }
        }.map(\.name)
    }

    static func missing(in summary: String, changes: [AgentChange], revised: [String], projects: [Project] = []) -> String? {
        let existing = Set(kinds(in: changes, projects: projects) + revised)
        let clauses = summary.lowercased().components(separatedBy: CharacterSet(charactersIn: ".;!?\n"))
        return categories.first { category in
            !existing.contains(category.name) && clauses.contains { clause in
                !["no ", "not ", "didn't", "couldn't", "can't", "offered", "suggested", "can add"].contains(where: clause.contains)
                    && ["added", "set ", "applied", "changed", "updated", "picked", "selected", "removed"].contains(where: clause.contains)
                    && category.mentions.contains(where: clause.contains)
            }
        }?.name
    }
}
