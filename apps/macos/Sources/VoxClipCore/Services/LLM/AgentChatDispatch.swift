import Foundation

extension AgentChatSession {
    nonisolated static func proposalInputsMatch(_ snapshot: Project, _ current: Project) -> Bool {
        var snapshotEdits = snapshot.edits, currentEdits = current.edits
        snapshotEdits.activeClipId = current.edits.activeClipId
        // The editor rebuilds cuts from sets, so their order carries no meaning.
        snapshotEdits.cutWordIds.sort(); currentEdits.cutWordIds.sort()
        snapshotEdits.cutPauseIds.sort(); currentEdits.cutPauseIds.sort()
        return snapshot.id == current.id && snapshot.transcript == current.transcript
            && snapshotEdits == currentEdits && snapshot.media == current.media
            && snapshot.captions == current.captions && snapshot.clipStyle == current.clipStyle && snapshot.styleKit == current.styleKit
            && snapshot.clipControls == current.clipControls && snapshot.motionCues == current.motionCues
            && snapshot.clipEffects == current.clipEffects && snapshot.music == current.music
            && snapshot.share.captions == current.share.captions && snapshot.voiceLab == current.voiceLab
    }

    func perform(_ call: AgentChatReply.Call, run: inout Run, expectedProposalInputs: Project,
                 advanceOnRead: Bool = false) async throws -> Project? {
        try retarget(&run, publish: false)
        let start = ContinuousClock.now
        let snapshot = project
        var candidate = snapshot
        var turn = run.turn
        let output: JSONValue
        var appliedProposal = false
        var ok = false
        do {
            guard let tool = HarnessTool(rawValue: call.tool) else { throw HarnessError.invalid("Unknown tool: \(call.tool)") }
            if tool == .proposeTimeline, !Self.proposalInputsMatch(expectedProposalInputs, snapshot) {
                throw HarnessError.invalid("stale: the words changed")
            }
            if tool == .proposeTimeline, mode == .askFirst { throw HarnessError.invalid("Waiting for Go.") }
            let timeline = tool == .proposeTimeline ? try HarnessChatTools.timeline(call.args) : nil
            if let timeline {
                try AgentAimBounds.require(turn.request.aim, range: run.range, project: snapshot, arguments: timeline.0,
                                           revision: timeline.1, appliesStyleKit: turn.request.styleKit != nil)
                for list in timeline.4 {
                    for alt in list {
                        try AgentAimBounds.require(turn.request.aim, range: run.range, project: snapshot, arguments: alt.timeline,
                                                   revision: timeline.1, appliesStyleKit: turn.request.styleKit != nil)
                    }
                }
                let hasAlternates = timeline.4.contains { !$0.isEmpty }
                if hasAlternates, turn.request.aim?.kind != .change, turn.changes.contains(where: \.hasAlternates) {
                    throw HarnessError.invalid("Offer alternates on at most one change per turn.")
                }
            }
            let aim = turn.request.aim.flatMap { $0.kind == .change && timeline != nil ? $0 : nil }
            let revision = aim?.turnId ?? timeline?.1
            /// The project without the aimed change, where its revision is proposed. The tool runs on the snapshot's basis; the
            /// proposal is then applied again on the live project's, so a note or hand edit saved during the await survives.
            func revisionBasis(_ source: Project) throws -> Project {
                guard let revision, let changeID = aim?.changeId else { return source }
                var basis = try AgentTurns.undo(source, plan: AgentTurns.planUndo(source, turnId: revision, changeId: changeID))
                // As on Windows, a clip the inverse removes stays in the tool basis, in its place, when the revision names it.
                if let timeline {
                    let existing = Set(basis.edits.clips.map(\.id))
                    let targets = Set(try HarnessTimeline.readSeries(timeline.0).map(\.clipId))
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
            /// The revision's new effects and cues take the aimed change's ids; others get ids outside it.
            func revisionIDs(_ applied: Project, basis: Project) -> (@Sendable ([ClipAutopilotOperation], Project) -> [ClipAutopilotOperation])? {
                guard let revision, let changeID = aim?.changeId,
                      let original = applied.agentThread?.turns.first(where: { $0.id == revision })?.changes.first(where: { $0.id == changeID })
                else { return nil }
                return AgentChangeContext.revisionIDs(original, basis: basis, applied: applied)
            }
            let toolBasis = try revisionBasis(snapshot)
            let result = try await HarnessTools.call(tool, arguments: call.args, project: toolBasis, shared: shared,
                                                     projectURL: projectURL, decodeFrames: decodeFrames,
                                                     music: music, check: check, postableCap: context.capLeft, styleKit: turn.request.styleKit,
                                                     revisionIDs: revisionIDs(snapshot, basis: toolBasis))
            guard !stopping, !Task.isCancelled else { return nil }
            if timeline != nil {
                try retarget(&run, publish: false)
                turn = run.turn
                let currentAim = turn.request.aim.flatMap { $0.kind == .change ? $0 : nil }
                guard aim == currentAim else { throw HarnessError.invalid("The aimed change moved. Try the proposal again.") }
            }
            let live = project
            guard tool != .proposeTimeline || Self.proposalInputsMatch(snapshot, live) else {
                throw HarnessError.invalid("stale: the words changed")
            }
            if let timeline {
                try AgentAimBounds.require(turn.request.aim, range: run.range, project: live, arguments: timeline.0,
                                           revision: revision, appliesStyleKit: turn.request.styleKit != nil)
                for list in timeline.4 {
                    for alt in list {
                        try AgentAimBounds.require(turn.request.aim, range: run.range, project: live, arguments: alt.timeline,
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
                candidate = change.project
                fields["clipIds"] = .array(change.clipIDs.map(JSONValue.string))
                fields["changes"] = .array(change.changes.map { change in
                    .object(["id": .string(change.id), "label": .string(change.label),
                             "paths": .array(change.patch.map { .string($0.path) })])
                })
                if revision != nil, mode != .claude { run.claims += AgentChatMatch.kinds(in: change.changes) }
            }
            if tool == .offer {
                let offerID = "\(turn.id)-o\(turn.offers.count + 1)"
                turn.offers.append(try AgentOfferCatalog.make(id: offerID, fields: result.fields, project: candidate))
            }
            if tool == .pointTo, let panel = result.fields["panel"]?.aiString, let label = result.fields["label"]?.aiString {
                turn.addLink(.init(panel: panel, label: label, target: result.fields["target"]?.aiString))
            }
            if tool == .check {
                turn.check = Self.readCheck(result.fields["checks"] ?? .null)
                if let clipID = call.args[ai: "clipId"].aiString {
                    run.checkedInput = .init(project: snapshot, clipID: clipID,
                        targets: call.args[ai: "targets"].aiArray.compactMap(\.aiString), turnID: turn.id)
                }
            }
            if tool == .readFrames {
                run.images = Array(result.images.prefix(4)).compactMap { frame in
                    guard let jpeg = Data(base64Encoded: frame.jpeg) else { return nil }
                    return LLMImage(label: "Source frame at \(frame.actual) seconds", mediaType: "image/jpeg",
                                    data: jpeg, width: 0, height: 0)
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
            guard !stopping, !Task.isCancelled else { return nil }
            candidate = project
            turn = run.turn
            let refusal = (error as? AgentTurns.Refusal) == .outsideAim ? AgentAimBounds.changeRefusal
                : ((error as? LocalizedError)?.errorDescription ?? "The change was refused.")
            run.refusal = refusal
            run.refusedTool = call.tool
            output = .object(["refusal": .string(refusal)])
        }
        let seconds = start.duration(to: .now).components
        let duration = Int(seconds.seconds * 1000 + seconds.attoseconds / 1_000_000_000_000_000)
        let linkLabel = ok && call.tool == HarnessTool.pointTo.rawValue ? output[ai: "label"].aiString : nil
        turn.steps.append(.init(tool: call.tool, ok: ok, digest: linkLabel ?? String(AgentChatPrompt.text(output).prefix(240)), ms: duration))
        run.results.append(.object(["tool": .string(call.tool), "args": call.args, "result": output, "ok": .bool(ok)]))
        let saved = try save(turn, in: candidate, appliedProposal: appliedProposal)
        run.turn = turn
        if advanceOnRead, ok, call.tool.hasPrefix("read_") {
            return Self.proposalInputsMatch(snapshot, candidate) ? saved : snapshot
        }
        return appliedProposal ? saved : nil
    }

    private func appendReviewChange(from before: Project, to after: Project, label: String, check: String?, turn: inout AgentTurn) throws {
        guard var change = try AgentTurns.change(from: before, to: after, id: "\(turn.id)-c\(turn.changes.count + 1)",
                                                 label: label, undoName: "Agent edit") else { return }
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
        throws -> (project: Project, clipIDs: [String], changes: [AgentChange]) {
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
                for (vIndex, version) in versions.enumerated() {
                    let letter = AgentAlternates.letters[vIndex]
                    let versionLabel = AgentAlternates.versionLabel(for: version, all: versions, slot: slot, basis: edited,
                                                                    clipID: target, isMain: vIndex == 0)
                    let versionPatch = try AgentTurns.change(from: edited, to: version.project, id: "alt", label: versionLabel, undoName: "Agent edit")?.patch ?? []
                    let versionCheck = version.checks.keys.sorted().first.flatMap { version.checks[$0] }
                    var offerID: String?
                    for pending in version.pending {
                        if let created = try buildAlternateOffer(pending, in: version.project, target: target, turn: turn) {
                            turn.offers.append(created)
                            if offerID == nil { offerID = created.id }
                        }
                    }
                    built.append(.init(id: letter, label: versionLabel, patch: versionPatch, check: versionCheck, offerId: offerID))
                    claudeCandidates.append(.init(project: version.project, patch: versionPatch, check: versionCheck, offerId: offerID))
                }
                if let revision {
                    // A revised row's versions resolve their offers on the row's own turn, so the new offers move there,
                    // named after that turn so they stay unique.
                    let moved = Set(built.compactMap(\.offerId))
                    let rowID = { (id: String) in "\(revision)-\(id)" }
                    revisionOffers += turn.offers.filter { moved.contains($0.id) }.map { offer in
                        var renamed = offer
                        renamed.id = rowID(offer.id)
                        return renamed
                    }
                    turn.offers.removeAll { moved.contains($0.id) }
                    built = built.map { alternate in
                        var renamed = alternate
                        renamed.offerId = alternate.offerId.map(rowID)
                        return renamed
                    }
                }
                let chosenIndex = mode == .claude
                    ? AgentAlternates.pickForClaudeMode(claudeCandidates, basis: edited, clipID: target, shared: shared, projectURL: projectURL)
                    : 0
                let chosen = built[chosenIndex]
                if revision == nil {
                    let changeID = "\(turn.id)-c\(turn.changes.count + 1)"
                    var row = try AgentTurns.change(from: edited, to: versions[chosenIndex].project, id: changeID, label: cardLabel, undoName: "Agent edit")
                        ?? AgentChange(id: changeID, label: cardLabel, undoName: "Agent edit", state: .applied, patch: [])
                    row.check = chosen.check
                    row.review = mode == .claude ? .kept : .needsYou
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
        if mode == .claude { turn.wasKept = true }
        guard let revision else { return (edited, clipIDs, Array(turn.changes.dropFirst(firstChange))) }
        guard edited != basis || !revisionOffers.isEmpty else { return (live, clipIDs, []) }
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
        }, reviewIfChecked: mode == .claude ? .applied : .needsYou, replacingChangeID: replacingChangeID,
           alternates: revisionAlternates, chosenAlternate: revisionChosenAlternate, offers: revisionOffers)
        let changes = revised.agentThread?.turns.first(where: { $0.id == revision })?.changes ?? []
        if let replacingChangeID {
            let keptProject: Project
            if mode == .claude {
                keptProject = (revisionAlternates?.count ?? 0) > 1
                    ? try AgentTurns.keepVersions(revised, turnId: revision, changeId: replacingChangeID)
                    : try AgentTurns.keepChange(revised, turnId: revision, changeId: replacingChangeID)
            } else {
                keptProject = revised
            }
            return (keptProject, clipIDs, changes.filter { $0.id == replacingChangeID })
        }
        return (mode == .claude ? try AgentTurns.keep(revised, turnId: revision) : revised, clipIDs, changes)
    }

    private func buildAlternateOffer(_ pending: ClipAutopilotOperation, in versionProject: Project,
                                     target: String, turn: AgentTurn) throws -> AgentTurn.Offer? {
        switch pending.action {
        case .rewrite(.selection(let range), let text):
            let words = ProjectClock.build(versionProject).words
            guard words.indices.contains(range.lowerBound), words.indices.contains(range.upperBound) else {
                throw HarnessError.invalid("The rewrite words are no longer available.")
            }
            let estimate = try VoiceLabPricing.estimate(operation: .elevenLabsTextToSpeech, model: "eleven_multilingual_v2",
                units: Double(VoiceLabTextLength.length(text)), catalog: VoiceLabPriceCatalog.load(shared: shared))
            let price = estimate.usd.map(VoiceLabCostPresentation.format)
            let fields: [String: JSONValue] = [
                "kind": .string("revoice"),
                "target": .string(target),
                "brief": .string(text),
                "quote": price.map(JSONValue.string) ?? .null,
                "words": .array(words[range].map { .string($0.id) }),
            ]
            return try AgentOfferCatalog.make(id: "\(turn.id)-o\(turn.offers.count + 1)", fields: fields, project: versionProject)
        case .music(let cue):
            let price = try HarnessProposal.musicPrice(in: versionProject, shared: shared, clipID: target)
            let fields: [String: JSONValue] = [
                "kind": .string("generateMusic"),
                "target": .string(target),
                "brief": .string(cue.picked.prompt),
                "quote": price.map(JSONValue.string) ?? .null,
            ]
            return try? AgentOfferCatalog.make(id: "\(turn.id)-o\(turn.offers.count + 1)", fields: fields, project: versionProject)
        default:
            return nil
        }
    }

    func digest() async -> JSONValue {
        let snapshot = project
        let clip = openClipID
        let listing = try? await HarnessTools.call(.readClips, arguments: .object([:]), project: snapshot, shared: shared)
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
        let turns = snapshot.agentThread?.turns ?? []
        addRows("pending", turns.filter(\.isPending).map { turn in
            .object(["id": .string(turn.id), "changes": .array(turn.changes.map { .string($0.label) })])
        })
        addRows("handEdits", turns.suffix(2).flatMap(\.events).filter { $0.kind == .hand }.map {
            .object(["name": .string($0.undoName), "target": .string($0.target)])
        })
        return .object(digest)
    }

    func history(excluding currentID: String) -> [JSONValue] {
        let turns = (project.agentThread?.turns ?? []).filter { $0.id != currentID }
        return turns.suffix(30).enumerated().map { index, turn in
            var fields: [String: JSONValue] = ["id": .string(turn.id), "user": .string(turn.request.text), "summary": .string(turn.summary)]
            if index >= max(0, min(30, turns.count) - 6) {
                fields["state"] = .string(turn.state.rawValue)
                fields["changes"] = .array(turn.changes.map { .object(["label": .string($0.label), "state": .string($0.state.rawValue)]) })
                fields["offers"] = AgentChatPrompt.json(turn.offers)
                fields["events"] = .array(turn.events.map { .object(["kind": .string($0.kind.rawValue), "name": .string($0.undoName), "target": .string($0.target)]) })
            }
            return .object(fields)
        }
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

    static func kinds(in changes: [AgentChange]) -> [String] {
        let paths = changes.filter { $0.state == .applied }.flatMap(\.patch).map { $0.path.lowercased() }
        return categories.filter { category in paths.contains { path in category.paths.contains { path.contains($0) } } }.map(\.name)
    }

    static func missing(in summary: String, changes: [AgentChange], revised: [String]) -> String? {
        let existing = Set(kinds(in: changes) + revised)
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
