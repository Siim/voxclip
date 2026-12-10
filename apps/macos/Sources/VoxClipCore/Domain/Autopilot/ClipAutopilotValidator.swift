import Foundation

/// Checks a planner reply item by item (ai.md §16.5). Nothing in a reply refuses the whole plan: an invalid item is
/// repaired when one safe repair exists, otherwise dropped, and every change is listed in `repairs`. Only a series moment
/// whose span cannot be read, is too short or too long, or overlaps a better-ranked moment is left out, and the series lists it.
public enum ClipAutopilotValidator {
    private static let hookTitleWordLimit = 6
    private static let titleSpacing = 15.0

    /// One clip reply. A span that cannot be read falls back to the whole scope; nil only when the scope has no word.
    public static func plan(_ value: JSONValue, context base: ClipAutopilotContext) -> ClipAutopilotPlan? {
        checkedPlan(value, context: base).plan
    }

    static func checkedPlan(_ value: JSONValue, context base: ClipAutopilotContext) -> (plan: ClipAutopilotPlan?, failure: String?) {
        var log = Log()
        guard let parts = parts(value, context: base, isSeries: false, log: &log) else { return (nil, nil) }
        var failure: String?
        let plan = plan(value, context: base, parts: parts, partIndices: Array(parts.indices), partLog: &log, failure: &failure)
        return (plan, failure)
    }

    private static func plan(_ value: JSONValue, context base: ClipAutopilotContext, parts: [ClosedRange<Int>],
                             partIndices: [Int], partLog: inout Log, failure: inout String?) -> ClipAutopilotPlan? {
        var log = partLog
        let span = bounds(parts)
        let chosenKind = base.mayChooseShape ? value[ai: "kind"].aiString.flatMap(ClipProposal.NewClip.Kind.init(rawValue:)) : nil
        let sourceDurations = parts.map { base.words[$0.upperBound].end - base.words[$0.lowerBound].start }
        let showreel = (chosenKind ?? base.kind) == .showreel && (base.kind == .showreel || validShowreel(sourceDurations))
        let kind: ClipProposal.NewClip.Kind = parts.count == 1 ? .stretch : showreel ? .showreel : .story
        let checkedValue = seamChecked(value, parts: parts, log: &log)
        // Corrections come first, so the rewrites' bridge words and every later check read the corrected words.
        let checked = corrections(checkedValue[ai: "corrections"], parts: parts, context: base, log: &log)
        let context = base.correcting(checked.map(\.correction))
        let rewrites = rewrites(checkedValue[ai: "rewrites"], span: span, context: context, log: &log)
        let cuts = cuts(checkedValue[ai: "cuts"], span: span, parts: parts, rewrites: rewrites, context: context, log: &log)
        let corrections = checked.filter { item in
            guard cuts.contains(where: { ($0.startWord...$0.endWord).contains(item.correction.word) }) else { return true }
            log.drop(item.field, "the plan cuts that word")
            return false
        }.map(\.correction)
        let pacingKeepIDs = parts.count > 1 ? context.pacingKeepIDs : []
        let pauseCuts = pauseCuts(checkedValue[ai: "pauseCuts"], span: span, rewrites: rewrites, context: context, pacingKeepIDs: pacingKeepIDs, log: &log)
        let captions = captions(value, context: context, log: &log)
        let look = look(value, context: context, log: &log)
        let speed = speed(value, context: context, log: &log)
        let (music, pick) = music(value, context: context, log: &log)
        let zooms = zooms(checkedValue[ai: "zooms"], span: span, cuts: cuts, pauseCuts: pauseCuts, context: context, log: &log)
        let limits = context.prompt.limits
        let fallbackTitle = EditingAlgorithms.clipTitle(parts.flatMap { $0.filter(context.isListedWord).map(context.text) }) ?? ""
        let title = text(value[ai: "title"], limit: min(limits.maxTitleScalars, EditingLimits.maxClipTitleScalars), field: "title", log: &log)
        let score = score(value[ai: "score"], context: context, log: &log)
        let verdict = verdict(value[ai: "verdict"], score: score, field: "verdict", log: &log)
        let cutIDs = context.cutWordIDs.union(cuts.flatMap { ($0.startWord...$0.endWord).map { context.words[$0].id } })
        let tightened = Set(pauseCuts.map(\.afterWord))
        let tightenedAfter = tightened.union(context.pauses.filter { context.cutPauseIDs.contains($0.id) }.map(\.afterIndex))
        let entries = Self.effects(checkedValue[ai: "effects"], span: span, context: context, cut: cutIDs, tightenedAfter: tightenedAfter, log: &log)
        let pacing = parts.count > 1 ? StoryClips.pacingPauses(context.words).filter {
            !context.cutPauseIDs.contains($0.id) && !pacingKeepIDs.contains($0.id)
        } : []
        func editedSeconds(_ part: ClosedRange<Int>) -> Double {
            ClipAutopilotMapping.editedSeconds(span: part, words: context.words, cut: cutIDs, pauses: context.pauses,
                tightened: tightened, cutPauseIDs: context.cutPauseIDs, keepSeconds: context.pauseKeepSeconds, pacing: pacing)
        }
        let rate = speed?.rate ?? 1
        let editedDurations = parts.map(editedSeconds)
        let durations = editedDurations.map { $0 / rate }
        let unchangedOffer = context.keepsOfferedShape && parts.map(Optional.some) == context.offeredParts?.map {
            listedPart(start: $0.startWord, end: $0.endWord, context: context)
        }
        if value[ai: "parts"] != .null, kind != .showreel, !unchangedOffer {
            var kept: [ClosedRange<Int>] = []
            var keptIndices: [Int] = []
            for (index, part) in parts.enumerated() {
                if durations[index] < 8 - 1e-6 {
                    partLog.drop("parts[\(partIndices[index])]", "plays for less than 8 seconds after cuts, pacing, and speed")
                } else if !containsCompleteSentence(part, context: context, cutIDs: cutIDs) {
                    partLog.drop("parts[\(partIndices[index])]", "does not span a complete sentence")
                } else {
                    kept.append(part)
                    keptIndices.append(partIndices[index])
                }
            }
            guard !kept.isEmpty else {
                failure = "no part spans a complete sentence and plays for at least 8 seconds"
                return nil
            }
            if kept.count != parts.count {
                return plan(value, context: base, parts: kept, partIndices: keptIndices, partLog: &partLog, failure: &failure)
            }
        }
        let seconds = durations.reduce(0, +)
        var hook = text(value[ai: "hook"], limit: limits.maxHookScalars, field: "hook", log: &log)
        let hookWords = hook.split(whereSeparator: \.isWhitespace)
        if hookWords.count > hookTitleWordLimit {
            hook = String(hook[..<hookWords[hookTitleWordLimit - 1].endIndex])
            log.repair("hook", "cut to \(hookTitleWordLimit) words")
        }
        let effects = storyGraphics(entries, parts: parts, partDurations: editedDurations, editedSeconds: editedSeconds,
                                    rate: rate, useHook: kind != .showreel, hook: &hook, log: &log)
        let trackID = value[ai: "musicTrackId"].aiString.flatMap { context.musicTrackIDs.contains($0) ? $0 : nil }
        if kind == .showreel {
            let opening = parts[0].first { context.isListedWord($0) && !cutIDs.contains(context.words[$0].id) }
            guard validShowreel(durations), trackID != nil || pick != nil, let opening,
                  effects?.contains(where: { entry in
                      guard entry.startWord == opening else { return false }
                      if case .titleCard = entry.template { return true }
                      if case .logoSting = entry.template { return true }
                      return false
                  }) == true else { return nil }
        }
        if parts.count > 1 && parts.contains(where: { !$0.contains { context.isListedWord($0) && !cutIDs.contains(context.words[$0].id) } }) { return nil }
        let lengthReason = text(value[ai: "lengthReason"], limit: limits.maxReasonScalars, field: "lengthReason", log: &log)
        let tone = tone(value, context: context, log: &log)
        let frames = frames(value, context: context, log: &log)
        var plan = ClipAutopilotPlan(startWord: span.lowerBound, endWord: span.upperBound,
            title: title.isEmpty ? fallbackTitle : title,
            hook: hook,
            cuts: cuts, pauseCuts: pauseCuts, corrections: corrections, rewrites: rewrites, captions: captions, look: look, speed: speed,
            music: music, musicPick: pick, zooms: zooms,
            postText: text(value[ai: "postText"], limit: limits.maxPostScalars, field: "postText", log: &log),
            score: score, verdict: verdict,
            scoreReason: text(value[ai: "scoreReason"], limit: limits.maxReasonScalars, field: "scoreReason", log: &log),
            lengthReason: lengthReason, seconds: seconds,
            questions: questions(value[ai: "questions"], context: context, log: &log), repairs: log.repairs,
            flags: flags(seconds: seconds, lengthReason: lengthReason, limits: limits), tone: tone, frames: frames, effects: effects)
        if value[ai: "parts"] != .null {
            plan.orderedParts = parts.enumerated().map { index, range in
                let offered = context.offeredParts?.first { $0.startWord <= range.lowerBound && range.upperBound <= $0.endWord }
                let reason = checkedTakeReason(offered?.takeReason, range: range, words: context.words, cut: cutIDs, corrections: context.corrections)
                let part = ClipProposal.Part(startWord: range.lowerBound, endWord: range.upperBound, takeReason: reason)
                return index == 0 ? part : join(part, from: value[ai: "parts"], inherited: offered)
            }
        }
        plan.shape = kind == .showreel ? .showreel : nil
        plan.missingFromTake = [context.missingFromTake, value[ai: "not_in_take"].aiString].compactMap { $0 }.first { !$0.isEmpty }
        plan.coverTitle = value[ai: "coverTitle"].aiString
        plan.savedMusicTrackId = trackID
        return plan
    }

    static func effects(_ value: JSONValue, span: ClosedRange<Int>, context: ClipAutopilotContext, cut: Set<String>,
                        tightenedAfter: Set<Int>, log: inout Log) -> [(index: Int, effect: ClipPlanEffect)]? {
        guard value != .null else { return nil }
        let entries = value.aiArray
        if entries.count > ClipPlanEffect.maximumEntries { log.drop("effects", "too many effects") }
        var accepted: [(Int, ClipPlanEffect)] = []
        for (index, raw) in entries.prefix(ClipPlanEffect.maximumEntries).enumerated() {
            guard let entry = ClipPlanEffect.providerEntry(raw),
                  entry.operation(id: "validate", clipID: "clip", scope: span, words: context.words, cut: cut,
                                  tightenedAfter: tightenedAfter, stickers: context.prompt.stickers, sources: context.footageSources) != nil else {
                log.drop("effects[\(index)]", "invalid effect or not on a kept phrase")
                continue
            }
            accepted.append((index, entry))
        }
        return accepted
    }

    private static func storyGraphics(_ entries: [(index: Int, effect: ClipPlanEffect)]?, parts: [ClosedRange<Int>],
                                      partDurations: [Double], editedSeconds: (ClosedRange<Int>) -> Double, rate: Double,
                                      useHook: Bool, hook: inout String, log: inout Log) -> [ClipPlanEffect]? {
        guard let entries else { return nil }
        func editedRange(_ entry: ClipPlanEffect) -> Range<Double>? {
            guard let partIndex = parts.firstIndex(where: { $0.contains(entry.startWord) && $0.contains(entry.endWord) }) else { return nil }
            let first = parts[partIndex].lowerBound
            let offset = partDurations.prefix(partIndex).reduce(0, +)
            let start = offset + max(0, editedSeconds(first...entry.startWord) - editedSeconds(entry.startWord...entry.startWord))
            let end = offset + editedSeconds(first...entry.endWord)
            return start < end ? start..<end : nil
        }
        let overrides = entries.compactMap { item -> ClipSpeedTiming.Span? in
            guard item.effect.kind == .speedForPart, let rate = item.effect.rate, let range = editedRange(item.effect) else { return nil }
            return .init(start: range.lowerBound, end: range.upperBound, rate: rate)
        }
        let timing = ClipSpeedTiming(speed: rate, overrides: overrides)
        var titles: [(index: Int, range: Range<Double>, text: String)] = []
        var counters: [(index: Int, range: Range<Double>)] = []
        for (index, effect) in entries {
            guard effect.kind == .motionTitle || effect.kind == .motionTemplate, let edited = editedRange(effect) else { continue }
            let range = timing.rendered(edited.lowerBound)..<timing.rendered(edited.upperBound)
            if case .counter = effect.template { counters.append((index, range)) }
            if case .titleCard(let text) = effect.template { titles.append((index, range, text)) }
            else if effect.kind == .motionTitle, let text = effect.text { titles.append((index, range, text)) }
        }
        titles.sort { ($0.range.lowerBound, $0.index) < ($1.range.lowerBound, $1.index) }
        var drops: [Int: String] = [:]
        let validTitles = titles.filter { title in
            guard title.range.lowerBound < ClipHookTitle.seconds,
                  title.text.split(whereSeparator: \.isWhitespace).count > hookTitleWordLimit else { return true }
            drops[title.index] = "hook title exceeds \(hookTitleWordLimit) words"
            return false
        }
        var kept: [Range<Double>] = []
        if useHook && !hook.isEmpty {
            if let opening = validTitles.first, opening.range.lowerBound < ClipHookTitle.seconds {
                hook = ""
                log.drop("hook", "an opening title already covers the hook")
            } else {
                kept.append(0..<ClipHookTitle.seconds)
            }
        }
        for title in validTitles {
            if let previous = kept.last, title.range.lowerBound - previous.lowerBound < titleSpacing {
                drops[title.index] = "less than 15 seconds after the previous title"
            } else {
                kept.append(title.range)
            }
        }
        for counter in counters where kept.contains(where: { $0.overlaps(counter.range) }) {
            drops[counter.index] = "a title overlaps the counter"
        }
        return entries.compactMap { index, effect in
            if let reason = drops[index] { log.drop("effects[\(index)]", reason); return nil }
            return effect
        }
    }

    /// The frame choices (prompt version 8, ai.md §19.6), checked against the candidates the request listed. Nil when the
    /// request carried no frames. A blur id that names no candidate, or names one twice, is ignored (a repair); a candidate
    /// the reply leaves out stays sharp. A cover id that names no candidate falls back to the local best, `C1` (a repair
    /// when the reply named another); a reply without `frames` (one from before version 8) has no blur and that cover.
    static func frames(_ value: JSONValue, context: ClipAutopilotContext, log: inout Log) -> ClipAutopilotPlan.FrameChoices? {
        guard let listed = context.frames else { return nil }
        let reply = value[ai: "frames"]
        let limit = context.prompt.limits.maxReasonScalars
        var decided: [String: ClipAutopilotPlan.FrameChoices.Blur] = [:]
        for (index, item) in reply[ai: "blur"].aiArray.enumerated() {
            let field = "frames.blur[\(index)]"
            let id = (item[ai: "id"].aiString ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard listed.blurCandidate(id) != nil, decided[id] == nil, let blur = item[ai: "blur"].aiBool else {
                log.drop(field, id.isEmpty ? "no screen named" : "“\(id)” is not a listed screen, or was named twice")
                continue
            }
            decided[id] = .init(id: id, blur: blur, reason: text(item[ai: "reason"], limit: limit, field: field + ".reason", log: &log))
        }
        let blur = listed.blur.compactMap { decided[$0.id] }
        guard let best = listed.cover.first else { return .init(blur: blur, cover: nil) }
        let named = (reply[ai: "cover"][ai: "id"].aiString ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if listed.coverCandidate(named) != nil {
            return .init(blur: blur, cover: .init(id: named, reason: text(reply[ai: "cover"][ai: "reason"], limit: limit,
                field: "frames.cover.reason", log: &log), title: reply[ai: "cover"][ai: "title"].aiString.flatMap(ClipHookTitle.text)))
        }
        if reply != .null { log.repair("frames.cover", named.isEmpty ? "no cover named; \(best.id), the best measured" : "“\(named)” is not a candidate; \(best.id)") }
        return .init(blur: blur, cover: .init(id: best.id, reason: "", fallback: true))
    }

    /// The tone the words were written in (prompt version 6, ai.md §16.5). With no tone in the request there is none. A fixed
    /// tone is the plan's tone whatever the reply says (a repair when it differs); As I said it never has one (a repair when
    /// the reply names one). Under Auto the reply's id must be one of the offered tones, read ignoring case and spaces;
    /// "none" or an empty id keeps the creator's own tone, and an unknown one becomes none (a repair).
    static func tone(_ value: JSONValue, context: ClipAutopilotContext, log: inout Log) -> ClipAutopilotPlan.Tone? {
        guard let requested = context.tone else { return nil }
        let raw = (value[ai: "tone"].aiString ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let key = raw.lowercased().replacingOccurrences(of: " ", with: "-")
        let none = key.isEmpty || key == "none" || key == "as-said"
        func summary() -> String {
            text(value[ai: "toneSummary"], limit: context.prompt.limits.maxToneSummaryScalars, field: "toneSummary", log: &log)
        }
        switch requested {
        case .asSaid:
            if !none { log.repair("tone", "the creator keeps their own tone; “\(raw)” dropped") }
            return nil
        case .fixed(let tone):
            if key != tone.id { log.repair("tone", "the creator fixed \(tone.id)" + (raw.isEmpty ? "" : "; “\(raw)” replaced")) }
            return .init(id: tone.id, title: tone.title, summary: summary())
        case .auto(let offered):
            if none { return nil }
            guard let tone = offered.first(where: { $0.id == key }) else {
                log.repair("tone", "unknown tone “\(raw)”; none")
                return nil
            }
            return .init(id: tone.id, title: tone.title, summary: summary())
        }
    }

    /// The flags a finished length earns (ai.md §16.5): over `maxReasonedSeconds`, or over `maxTargetSeconds` with no reason.
    static func flags(seconds: Double, lengthReason: String, limits: ClipAutopilotLimits) -> [ClipAutopilotPlan.Flag] {
        if seconds > limits.maxReasonedSeconds {
            return [.init(kind: .overLength, detail: "runs \(toFixed1(seconds)) s, over the \(limits.templateValues["maxReasonedSeconds"]!) s limit")]
        }
        if seconds > limits.maxTargetSeconds && lengthReason.isEmpty {
            return [.init(kind: .longWithoutReason, detail: "runs \(toFixed1(seconds)) s, past \(limits.templateValues["maxTargetSeconds"]!) s with no reason")]
        }
        return []
    }

    /// The first stage of a series: its moments in the reply's rank order, each span checked as a series clip's, then any
    /// moment overlapping a better-ranked one left out, up to `maxClips`. Only the first `postFirst` keeps that verdict.
    public static func moments(_ value: JSONValue, context: ClipAutopilotContext) -> (moments: [ClipAutopilotMoment], repairs: [ClipAutopilotPlan.Repair]) {
        var moments: [ClipAutopilotMoment] = []
        var log = Log()
        let limits = context.prompt.limits
        for (index, item) in value[ai: "clips"].aiArray.enumerated() {
            let field = "clips[\(index)]"
            guard moments.count < limits.maxClips else { log.drop(field, "more than \(limits.maxClips) clips"); continue }
            var spanLog = Log()
            guard let parts = parts(item, context: context, isSeries: true, log: &spanLog) else {
                log.drop(field, "the clip's span is unreadable, too short or too long"); continue
            }
            let span = bounds(parts)
            let kind = item[ai: "kind"].aiString.flatMap(ClipProposal.NewClip.Kind.init(rawValue:)) ?? .stretch
            if let earlier = moments.firstIndex(where: { moment in moment.parts.contains { part in
                parts.contains { $0.lowerBound <= part.endWord && part.startWord <= $0.upperBound }
            } }) {
                log.drop(field, "overlaps clip \(earlier + 1)"); continue
            }
            let fallbackTitle = EditingAlgorithms.clipTitle(parts.flatMap { $0.filter(context.isListedWord).map(context.text) }) ?? ""
            let title = text(item[ai: "title"], limit: min(limits.maxTitleScalars, EditingLimits.maxClipTitleScalars), field: field + ".title", log: &log)
            let score = score(item[ai: "score"], context: context, field: field + ".score", log: &log)
            var verdict = verdict(item[ai: "verdict"], score: score, field: field + ".verdict", log: &log)
            if verdict == .postFirst, moments.contains(where: { $0.verdict == .postFirst }) {
                verdict = .post; log.repair(field + ".verdict", "only the best clip posts first; post")
            }
            let style = captionStyle(item[ai: "captionStyle"], context: context, field: field + ".captionStyle", log: &log)
            var moment = ClipAutopilotMoment(startWord: span.lowerBound, endWord: span.upperBound, title: title.isEmpty ? fallbackTitle : title,
                idea: text(item[ai: "idea"], limit: limits.maxReasonScalars, field: field + ".idea", log: &log), score: score, verdict: verdict,
                scoreReason: text(item[ai: "scoreReason"], limit: limits.maxReasonScalars, field: field + ".scoreReason", log: &log),
                captionStyle: style,
                captionReason: text(item[ai: "captionReason"], limit: limits.maxReasonScalars, field: field + ".captionReason", log: &log))
            if item[ai: "parts"] != .null {
                moment.orderedParts = parts.enumerated().map { index, range in
                    let offered = item[ai: "parts"].aiArray.first {
                        (integer($0[ai: "startWord"]) ?? Int.max) <= range.lowerBound && range.upperBound <= (integer($0[ai: "endWord"]) ?? -1)
                    }
                    let reason = context.recordings == nil ? nil : checkedTakeReason(offered?[ai: "takeReason"].aiString, range: range, words: context.words, cut: context.cutWordIDs, corrections: context.corrections)
                    let part = ClipProposal.Part(startWord: range.lowerBound, endWord: range.upperBound, takeReason: reason)
                    return index == 0 ? part : join(part, from: item[ai: "parts"])
                }
            }
            moment.shape = kind == .showreel ? .showreel : nil
            moment.missingFromTake = item[ai: "not_in_take"].aiString
            moments.append(moment)
        }
        return (moments, log.repairs)
    }

    /// A series from its checked plans (nil where a plan failed, with the reason in `failures`): ranked by score, best
    /// first, ties in the moments' order. Only the best `postFirst` keeps that verdict; the others become `post`.
    /// With `looks` (one series, not clips planned on their own) the clips share one look and amount (`sharingOneLook`);
    /// `dimFaces` are the clips, by their index in `plans`, whose frames show a dim face.
    static func series(_ plans: [ClipAutopilotPlan?], moments: [ClipAutopilotMoment], failures: [Int: String],
                       repairs: [ClipAutopilotPlan.Repair], oneLook looks: ClipLookLibrary? = nil, dimFaces: Set<Int> = []) -> ClipAutopilotSeries {
        var repairs = repairs
        for (index, plan) in plans.enumerated() where plan == nil {
            repairs.append(.init(field: "plans[\(index)]", action: .dropped, detail: failures[index] ?? "the plan has no words of the clip"))
        }
        var checked: [(order: Int, plan: ClipAutopilotPlan)] = []
        for (order, plan) in plans.enumerated() { if let plan { checked.append((order, plan)) } }
        checked.sort { left, right in
            left.plan.score == right.plan.score ? left.order < right.order : left.plan.score > right.plan.score
        }
        var ranked: [ClipAutopilotPlan] = checked.map(\.plan)
        if let looks { ranked = sharingOneLook(ranked, dimFaces: checked.map { $0.plan.hasDimFace || dimFaces.contains($0.order) }, looks: looks) }
        var first = false
        for index in ranked.indices where ranked[index].verdict == .postFirst {
            if first {
                ranked[index].verdict = .post
                ranked[index].repairs.append(.init(field: "verdict", action: .repaired, detail: "another clip posts first; post"))
            }
            first = true
        }
        var series = ClipAutopilotSeries(plans: ranked, moments: moments, repairs: repairs)
        series.inputIndices = checked.map(\.order)
        return series
    }

    package static func retainedSeries(_ plans: [ClipAutopilotPlan?], looks: ClipLookLibrary) -> ClipAutopilotSeries {
        series(plans, moments: [], failures: [:], repairs: [], oneLook: looks)
    }

    /// One look and amount for a series' `ranked` plans (looks spec §9.2, ai.md §16.5): the look most clips chose, a tie
    /// going to the best-ranked clip's, at the amount and with the reason of the best-ranked clip that chose it. A clip that
    /// differs takes them (a repair on `look`, or on `lookAmount` when only the amount differs), keeps its own Fix, and keeps
    /// only the alternatives from another category than its new look's. A dim-faced clip (`dimFaces`, in rank order) takes
    /// Soft Skin in place of Moody or Teal & Amber, as `look` does. Clips that already agree are unchanged.
    static func sharingOneLook(_ ranked: [ClipAutopilotPlan], dimFaces: [Bool], looks: ClipLookLibrary) -> [ClipAutopilotPlan] {
        var votes: [ClipAutopilotPlan.LookPresetID: Int] = [:]
        for plan in ranked { votes[plan.look.id, default: 0] += 1 }
        guard let most = votes.values.max(), let winner = ranked.first(where: { votes[$0.look.id] == most }) else { return ranked }
        let pick = winner.look
        let name = looks.look(pick.id.rawValue)?.label ?? pick.id.rawValue
        return zip(ranked, dimFaces).map { plan, dimFace in
            var target = ClipAutopilotPlan.Look(id: pick.id, amount: pick.amount, reason: pick.reason)
            var detail = "the series shares one look; \(name) at \(pick.amount)"
            if dimFace, dimFaceLooks.contains(pick.id), let soft = looks.look(dimFaceReplacement.rawValue) {
                target = .init(id: dimFaceReplacement, amount: soft.plannerAmount, reason: brightened(pick.reason))
                detail = "the series' \(name) darkens a dim face; \(soft.label)"
            } else if plan.look.id == pick.id {
                detail = "the series shares one amount; \(pick.amount)"
            }
            var changed = plan
            let unavailable = target.id == .original && winner.lookWasUnavailable
            if unavailable != plan.lookWasUnavailable {
                changed.seriesLookUnavailable = unavailable
                changed.look.reason = target.reason
            }
            guard plan.look.id != target.id || plan.look.amount != target.amount else { return changed }
            let category = looks.look(target.id.rawValue)?.category
            changed.look = .init(id: target.id, amount: target.amount, fix: plan.look.fix,
                                 alternatives: plan.look.alternatives.filter { looks.look($0.rawValue)?.category != category }, reason: target.reason)
            changed.repairs.append(.init(field: plan.look.id == target.id ? "lookAmount" : "look", action: .repaired, detail: detail))
            return changed
        }
    }

    struct Log {
        var repairs: [ClipAutopilotPlan.Repair] = []
        mutating func drop(_ field: String, _ detail: String) { repairs.append(.init(field: field, action: .dropped, detail: detail)) }
        mutating func repair(_ field: String, _ detail: String) { repairs.append(.init(field: field, action: .repaired, detail: detail)) }
    }

    /// An integer reply value: a finite whole number within ±10⁹.
    static func integer(_ value: JSONValue) -> Int? {
        guard let number = value.aiDouble, number.isFinite, number == number.rounded(), abs(number) <= 1e9 else { return nil }
        return Int(number)
    }

    /// Text shown to the creator: trimmed, without control characters other than newlines, cut to `limit` Unicode scalars.
    static func text(_ value: JSONValue, limit: Int, field: String, log: inout Log) -> String {
        guard let raw = value.aiString else {
            if value != .null { log.repair(field, "not text") }
            return ""
        }
        let cleaned = String(String.UnicodeScalarView(raw.unicodeScalars.filter { $0 == "\n" || $0.properties.generalCategory != .control }))
        let trimmed = AIText.trim(cleaned)
        guard trimmed.unicodeScalars.count > limit else { return trimmed }
        log.repair(field, "cut to \(limit) characters")
        return AIText.trim(String(String.UnicodeScalarView(trimmed.unicodeScalars.prefix(limit))))
    }

    /// The plan's span: the reply's span inside the scope, its ends moved inward to listed words. A clip plan falls back to
    /// the scope; a series clip without a readable span, or outside the clip-length limits, is nil.
    static func span(_ value: JSONValue, context: ClipAutopilotContext, isSeries: Bool, log: inout Log) -> ClosedRange<Int>? {
        let scope = context.scope
        var start = integer(value[ai: "startWord"]), end = integer(value[ai: "endWord"])
        if start == nil || end == nil || start! > end! || end! < scope.lowerBound || start! > scope.upperBound {
            guard !isSeries else { return nil }
            log.repair("startWord", "the span was unreadable; the whole clip is used")
            start = scope.lowerBound; end = scope.upperBound
        } else if start! < scope.lowerBound || end! > scope.upperBound {
            log.repair("startWord", "the span was moved inside the clip")
            start = max(start!, scope.lowerBound); end = min(end!, scope.upperBound)
        }
        guard var first = start, var last = end else { return nil }
        while first <= last && !context.isListedWord(first) { first += 1 }
        while last >= first && !context.isListedWord(last) { last -= 1 }
        guard first <= last else {
            guard !isSeries, let lower = scope.first(where: context.isListedWord), let upper = scope.last(where: context.isListedWord) else { return nil }
            log.repair("startWord", "the span held no words; the whole clip is used")
            return lower...upper
        }
        if isSeries {
            let seconds = context.words[last].end - context.words[first].start
            guard seconds >= context.prompt.limits.minClipSeconds, seconds <= context.prompt.limits.maxClipSeconds else { return nil }
        }
        return first...last
    }

    static func overlaps(_ range: ClosedRange<Int>, _ ranges: [ClosedRange<Int>]) -> Bool { ranges.contains { $0.overlaps(range) } }

    private static func containsCompleteSentence(_ part: ClosedRange<Int>, context: ClipAutopilotContext, cutIDs: Set<String>) -> Bool {
        let words = context.words
        let recording = context.recordings?.recordingWords(containing: part) ?? 0...(words.count - 1)
        var previous = part.lowerBound - 1
        while previous >= recording.lowerBound, words[previous].kind != .word { previous -= 1 }
        var lastWord = recording.upperBound
        while lastWord > part.lowerBound, words[lastWord].kind != .word { lastWord -= 1 }
        func endsSentence(_ text: String) -> Bool {
            let terminal = text.unicodeScalars.reversed().first {
                $0 != "\"" && $0 != "'" && $0.properties.generalCategory != .closePunctuation && $0.properties.generalCategory != .finalPunctuation
            }
            return terminal.map { ".!?。！？؟…".unicodeScalars.contains($0) } ?? false
        }
        var wholeSentence = previous < recording.lowerBound || endsSentence(words[previous].text)
        for index in part where words[index].kind == .word {
            let word = words[index]
            wholeSentence = wholeSentence && !cutIDs.contains(word.id)
            guard index == lastWord || endsSentence(word.text) else { continue }
            if wholeSentence { return true }
            wholeSentence = true
        }
        return false
    }

    private static func listedPart(start: Int, end: Int, context: ClipAutopilotContext) -> ClosedRange<Int>? {
        guard start <= end, context.words.indices.contains(start), context.words.indices.contains(end),
              let first = (start...end).first(where: context.isListedWord),
              let last = (start...end).last(where: context.isListedWord) else { return nil }
        return first...last
    }

    private static func join(_ part: ClipProposal.Part, from parts: JSONValue, inherited: ClipProposal.Part? = nil) -> ClipProposal.Part {
        let raw = parts.aiArray.first {
            (integer($0[ai: "startWord"]) ?? Int.max) <= part.startWord && part.endWord <= (integer($0[ai: "endWord"]) ?? -1)
        }
        func seconds(_ field: String, in bounds: ClosedRange<Double>) -> Double? {
            guard let number = raw?[ai: field].aiDouble, bounds.contains(number) else { return nil }
            return number
        }
        var result = part
        result.transition = raw?[ai: "transition"].aiString.flatMap(JoinTransition.init(rawValue:)) ?? inherited?.transition
        result.transitionSeconds = result.transition == .cut ? nil : seconds("transitionSeconds", in: 0.2...1) ?? inherited?.transitionSeconds
        result.audioOffsetSeconds = seconds("audioOffsetSeconds", in: -1...1) ?? inherited?.audioOffsetSeconds
        return result
    }

    static func bounds(_ parts: [ClosedRange<Int>]) -> ClosedRange<Int> {
        parts.map(\.lowerBound).min()!...parts.map(\.upperBound).max()!
    }

    static func validShowreel(_ durations: [Double]) -> Bool {
        (4...10).contains(durations.count) && durations.allSatisfy { (1.999...5.001).contains($0) }
            && (14.999...35.001).contains(durations.reduce(0, +))
    }

    static func parts(_ value: JSONValue, context: ClipAutopilotContext, isSeries: Bool, log: inout Log) -> [ClosedRange<Int>]? {
        let offered = context.offeredParts ?? [.init(startWord: context.scope.lowerBound, endWord: context.scope.upperBound)]
        func contains(_ start: Int, _ end: Int) -> Bool {
            context.scope.contains(start) && context.scope.contains(end) && context.words.indices.contains(start)
                && context.words.indices.contains(end) && offered.contains { $0.startWord <= start && end <= $0.endWord }
                && context.recordings?.contains(start...end) != false
        }
        guard value[ai: "parts"] != .null else {
            guard let legacy = span(value, context: context, isSeries: isSeries, log: &log),
                  contains(legacy.lowerBound, legacy.upperBound) else { return nil }
            return [legacy]
        }
        let items = value[ai: "parts"].aiArray
        guard (1...10).contains(items.count) else { return nil }
        var parts: [ClosedRange<Int>] = []
        var rawParts: [ClosedRange<Int>] = []
        var used = Set<Int>()
        var beatsUsed: Set<String> = []
        for item in items {
            guard let start = integer(item[ai: "startWord"]), let end = integer(item[ai: "endWord"]), start <= end, contains(start, end),
                  let listed = listedPart(start: start, end: end, context: context),
                  !overlaps(start...end, rawParts) else { return nil }
            if context.offeredParts != nil, !(context.mayChooseShape && offered.count == 1) {
                guard let index = offered.firstIndex(where: { $0.startWord <= start && end <= $0.endWord }), used.insert(index).inserted else { return nil }
            }
            rawParts.append(start...end)
            if isSeries {
                let beats = context.recordings?.beatIDs(in: listed) ?? []
                guard beatsUsed.isDisjoint(with: beats) else { continue }
                beatsUsed.formUnion(beats)
            }
            parts.append(listed)
        }
        if isSeries {
            let pacing = parts.count > 1 ? StoryClips.pacingPauses(context.words).filter {
                !context.cutPauseIDs.contains($0.id) && !context.pacingKeepIDs.contains($0.id)
            } : []
            let durations = parts.map { part in
                if parts.count == 1 { return context.words[part.upperBound].end - context.words[part.lowerBound].start }
                return ClipAutopilotMapping.editedSeconds(span: part, words: context.words, cut: context.cutWordIDs,
                    pauses: context.pauses, tightened: [], cutPauseIDs: context.cutPauseIDs,
                    keepSeconds: context.pauseKeepSeconds, pacing: pacing)
            }
            switch value[ai: "kind"].aiString {
            case "showreel": guard validShowreel(durations) else { return nil }
            case "stretch": guard parts.count == 1 else { return nil }
            case "story": break
            default: return nil
            }
            guard (context.prompt.limits.minClipSeconds...context.prompt.limits.maxClipSeconds).contains(durations.reduce(0, +)) else { return nil }
        }
        return parts.isEmpty ? nil : parts
    }

    static func seamChecked(_ value: JSONValue, parts: [ClosedRange<Int>], log: inout Log) -> JSONValue {
        guard value[ai: "parts"] != .null, var fields = value.aiObject else { return value }
        for (field, startKey, endKey) in [("cuts", "startWord", "endWord"), ("rewrites", "startWord", "endWord"),
            ("effects", "startWord", "endWord"), ("zooms", "word", "untilWord"), ("corrections", "word", "word"), ("pauseCuts", "afterWord", "afterWord")] {
            guard let entries = fields[field], entries != .null else { continue }
            fields[field] = .array(entries.aiArray.enumerated().compactMap { index, item in
                if let start = integer(item[ai: startKey]) {
                    let end = (integer(item[ai: endKey]) ?? start) + (field == "pauseCuts" ? 1 : 0)
                    if parts.contains(where: { $0.contains(start) && $0.contains(end) }) { return item }
                }
                log.drop("\(field)[\(index)]", "not inside one part")
                return nil
            })
        }
        return .object(fields)
    }

    /// Rewrites (voice-lab.md §8.4 bridge words): a range of 2 to `maxRewriteWords` listed items inside the span that starts
    /// and ends on a word, with no other rewrite in it, and spoken text that keeps both bridge words, changes something, and
    /// holds no link, control character or bracket tag. At most `maxRewrites`, in reply order.
    static func rewrites(_ value: JSONValue, span: ClosedRange<Int>, context: ClipAutopilotContext, log: inout Log) -> [ClipAutopilotPlan.Rewrite] {
        let limits = context.prompt.limits
        var accepted: [ClipAutopilotPlan.Rewrite] = []
        for (index, item) in value.aiArray.enumerated() {
            let field = "rewrites[\(index)]"
            guard accepted.count < limits.maxRewrites else { log.drop(field, "more than \(limits.maxRewrites) rewrites"); continue }
            guard let start = integer(item[ai: "startWord"]), let end = integer(item[ai: "endWord"]), start < end,
                  span.contains(start), span.contains(end) else { log.drop(field, "its words are not inside the clip"); continue }
            let range = start...end
            guard range.allSatisfy(context.isListed), context.isListedWord(start), context.isListedWord(end),
                  range.count <= limits.maxRewriteWords else { log.drop(field, "its range is not a short run of the clip's words"); continue }
            guard !overlaps(range, accepted.map { $0.startWord...$0.endWord }) else { log.drop(field, "overlaps another rewrite"); continue }
            guard let raw = item[ai: "text"].aiString else { log.drop(field, "no text"); continue }
            let spoken = AIText.trim(raw.replacingOccurrences(of: "\n", with: " "))
            let tokens = EditingPrimitives.splitWords(spoken)
            guard !tokens.isEmpty, tokens.count <= limits.maxRewriteTextWords,
                  spoken == VoiceLabAudioTags.sanitizedRequest(spoken, modelID: ""),
                  spoken.range(of: "https?://", options: [.regularExpression, .caseInsensitive]) == nil,
                  !spoken.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
                log.drop(field, "its text is not a short spoken phrase"); continue
            }
            let bridge = (leading: [context.text(start)], trailing: [context.text(end)])
            guard VoiceLabTakeProcessing.keepsBridgeWords(spoken, bridge: bridge) else {
                log.drop(field, "its text drops the bridge words “\(bridge.leading[0])” and “\(bridge.trailing[0])”"); continue
            }
            let original = range.filter { context.words[$0].kind == .word }.map(context.text).joined(separator: " ")
            guard VoiceLabTakeQuality.tokens(original) != VoiceLabTakeQuality.tokens(spoken) else { log.drop(field, "changes nothing"); continue }
            accepted.append(.init(startWord: start, endWord: end, text: spoken,
                reason: text(item[ai: "reason"], limit: limits.maxReasonScalars, field: field + ".reason", log: &log)))
        }
        return accepted
    }

    /// Cuts: listed items inside the span, never inside a rewrite (a cut is trimmed around one), merged where they touch, and
    /// never every word of the clip.
    static func cuts(_ value: JSONValue, span: ClosedRange<Int>, parts: [ClosedRange<Int>], rewrites: [ClipAutopilotPlan.Rewrite], context: ClipAutopilotContext,
                     log: inout Log) -> [ClipAutopilotPlan.Cut] {
        let limits = context.prompt.limits
        let protected = rewrites.map { $0.startWord...$0.endWord }
        var pieces: [ClipAutopilotPlan.Cut] = []
        for (index, item) in value.aiArray.enumerated() {
            let field = "cuts[\(index)]"
            guard pieces.count < limits.maxCuts else { log.drop(field, "more than \(limits.maxCuts) cuts"); continue }
            guard var start = integer(item[ai: "startWord"]), var end = integer(item[ai: "endWord"]) else { log.drop(field, "no word range"); continue }
            if start > end { swap(&start, &end); log.repair(field, "its range was reversed") }
            guard start <= span.upperBound, end >= span.lowerBound else { log.drop(field, "outside the clip"); continue }
            if start < span.lowerBound || end > span.upperBound {
                start = max(start, span.lowerBound); end = min(end, span.upperBound); log.repair(field, "trimmed to the clip")
            }
            let kind = item[ai: "kind"].aiString.flatMap(ClipAutopilotPlan.CutKind.init(rawValue:)) ?? {
                log.repair(field + ".kind", "unknown kind; other"); return .other
            }()
            let reason = text(item[ai: "reason"], limit: limits.maxReasonScalars, field: field + ".reason", log: &log)
            // The listed items of the range, split around every rewrite.
            var run: [Int] = []
            var trimmed = false
            let before = pieces.count
            func close() {
                if let first = run.first, let last = run.last {
                    pieces.append(.init(startWord: first, endWord: last, kind: kind, reason: reason.isEmpty ? kind.rawValue : reason))
                }
                run = []
            }
            for position in start...end {
                if protected.contains(where: { $0.contains(position) }) { trimmed = true; close(); continue }
                if context.isListed(position) { run.append(position) }
            }
            close()
            if pieces.count == before { log.drop(field, trimmed ? "inside a rewrite" : "no words of the clip"); continue }
            if trimmed { log.repair(field, "trimmed around a rewrite") }
        }
        // Merge cuts that overlap or touch in listed order; the first one's kind and reason name the merge.
        let listed = span.filter(context.isListed)
        let order = Dictionary(uniqueKeysWithValues: listed.enumerated().map { ($1, $0) })
        var merged: [ClipAutopilotPlan.Cut] = []
        for cut in pieces.sorted(by: { $0.startWord < $1.startWord }) {
            if let last = merged.last, let lastEnd = order[last.endWord], let start = order[cut.startWord], start <= lastEnd + 1,
               parts.contains(where: { $0.contains(last.startWord) && $0.contains(cut.endWord) }) {
                merged[merged.count - 1].endWord = max(last.endWord, cut.endWord)
            } else {
                merged.append(cut)
            }
        }
        let kept = listed.filter { position in context.words[position].kind == .word && !merged.contains { ($0.startWord...$0.endWord).contains(position) } }
        guard !kept.isEmpty else {
            log.drop("cuts", "they removed every word of the clip")
            return []
        }
        return merged
    }

    /// Pause cuts: a detected, uncut pause after a listed word, both of its words inside the span and outside every rewrite.
    static func pauseCuts(_ value: JSONValue, span: ClosedRange<Int>, rewrites: [ClipAutopilotPlan.Rewrite], context: ClipAutopilotContext,
                          pacingKeepIDs: Set<String>, log: inout Log) -> [ClipAutopilotPlan.PauseCut] {
        var accepted: [ClipAutopilotPlan.PauseCut] = []
        for (index, item) in value.aiArray.enumerated() {
            let field = "pauseCuts[\(index)]"
            guard accepted.count < context.prompt.limits.maxPauseCuts else { log.drop(field, "too many pause cuts"); continue }
            guard let after = integer(item[ai: "afterWord"]), span.contains(after), span.contains(after + 1), context.isListed(after),
                  let pause = context.pauses.first(where: { $0.afterIndex == after }), !context.cutPauseIDs.contains(pause.id) else {
                log.drop(field, "no pause the editor can tighten follows that word"); continue
            }
            if pacingKeepIDs.contains(pause.id) { log.drop(field, "the creator kept that pause"); continue }
            guard !rewrites.contains(where: { ($0.startWord..<$0.endWord).contains(after) }) else { log.drop(field, "inside a rewrite"); continue }
            guard !accepted.contains(where: { $0.afterWord == after }) else { log.drop(field, "repeats another pause cut"); continue }
            accepted.append(.init(afterWord: after, reason: text(item[ai: "reason"], limit: context.prompt.limits.maxReasonScalars,
                                                                 field: field + ".reason", log: &log)))
        }
        return accepted
    }

    /// Captions: a built-in style other than `off`, a font that is bundled or the default (Roboto Black), a known case and
    /// a words-per-caption count inside the limits, with the reason for the style. What the creator fixed in the caption
    /// preference always wins; any other unreadable value falls back to the prompt file's default.
    static func captions(_ value: JSONValue, context: ClipAutopilotContext, log: inout Log) -> ClipAutopilotPlan.Captions {
        let defaults = context.prompt.defaults, limits = context.prompt.limits
        let style = captionStyle(value[ai: "captionStyle"], context: context, field: "captionStyle", log: &log)
        var font = ClipAutopilotPlan.Font(family: value[ai: "captionFont"].aiString.map(AIText.trim) ?? "", weight: integer(value[ai: "captionWeight"]) ?? -1)
        // "Roboto 900" in the family field: the weight belongs in captionWeight.
        if !context.allows(font), let match = font.family.wholeMatch(of: /(.+?)\s+([1-9]00)/), let weight = Int(match.2),
           context.allows(.init(family: String(match.1), weight: weight)) {
            font = .init(family: String(match.1), weight: weight)
            log.repair("captionFont", "the weight was in the family name")
        }
        if let fixed = context.preference?.font, context.allows(fixed) {
            if font != fixed { log.repair("captionFont", "the creator fixed the font; \(fixed.family) \(fixed.weight)") }
            font = fixed
        } else if !context.allows(font) {
            log.repair("captionFont", "unknown font “\(font.family) \(font.weight)”; \(defaults.font.family) \(defaults.font.weight)")
            font = defaults.font
        }
        let replyCase = value[ai: "captionCase"].aiString.flatMap(ClipAutopilotPlan.CaptionCase.init(rawValue:))
        let textCase: ClipAutopilotPlan.CaptionCase
        if let fixed = context.preference?.textCase {
            if replyCase != fixed { log.repair("captionCase", "the creator fixed the case; \(fixed.rawValue)") }
            textCase = fixed
        } else if let replyCase {
            textCase = replyCase
        } else {
            textCase = defaults.textCase
            log.repair("captionCase", "unknown case; \(textCase.rawValue)")
        }
        var words = integer(value[ai: "wordsPerCaption"]) ?? defaults.wordsPerCaption
        if !(limits.minWordsPerCaption...limits.maxWordsPerCaption).contains(words) {
            words = min(max(words, limits.minWordsPerCaption), limits.maxWordsPerCaption)
            log.repair("wordsPerCaption", "clamped to \(words)")
        }
        return .init(styleId: style, font: font, textCase: textCase, wordsPerCaption: words,
                     reason: text(value[ai: "captionReason"], limit: limits.maxReasonScalars, field: "captionReason", log: &log))
    }

    /// A caption style id: the creator's fixed style when there is one, else a built-in style other than `off`, else
    /// `defaults.styleId` (or the first style when the defaults name none).
    static func captionStyle(_ value: JSONValue, context: ClipAutopilotContext, field: String, log: inout Log) -> String {
        let reply = value.aiString ?? ""
        if let fixed = context.fixedStyle {
            if reply != fixed { log.repair(field, "the creator fixed the style; \(fixed)") }
            return fixed
        }
        if context.styleIDs.contains(reply) && reply != "off" { return reply }
        let defaults = context.prompt.defaults
        let fallback = context.styleIDs.contains(defaults.styleID) ? defaults.styleID : context.styleIDs.filter { $0 != "off" }.sorted().first ?? defaults.styleID
        log.repair(field, "unknown style “\(reply)”; \(fallback)")
        return fallback
    }

    /// The looks that darken a dim face or its shadows, and the look they become under one (looks spec §9.5).
    static let dimFaceLooks: [ClipAutopilotPlan.LookPresetID] = ["moody", "tealAmber"]
    static let dimFaceReplacement: ClipAutopilotPlan.LookPresetID = "softSkin"

    /// The look (looks spec §9.4, §9.5): one the pickers offer, read by its ID or label ignoring case and non-letters ("B&W"
    /// is `bw`, "As filmed" is `original`), with its amount, Fix, alternatives and reason. A reply without one keeps As
    /// filmed; an unknown one becomes As filmed without its reason. Each change below is a repair or a drop in `log`:
    /// - `lookAmount`: missing keeps 100; 0…1 is a fraction; rounded to 5 and kept within 40…100, a strong look within 85.
    ///   As filmed has no look to blend, so its amount is 100.
    /// - `lookFix`: kept only when a frame's light was measured.
    /// - A dim face (the frames' median face luma under `Light.dimFaceLuma`) turns Moody and Teal & Amber into Soft Skin at
    ///   its planner amount, and the reason says so.
    /// - `lookAlternatives`: up to two other known looks, in order; unknown ones, the look itself and repeats are dropped.
    static func look(_ value: JSONValue, context: ClipAutopilotContext, log: inout Log) -> ClipAutopilotPlan.Look {
        guard value[ai: "look"] != .null else { return .original }
        let library = context.prompt.library
        guard var look = lookPreset(value[ai: "look"].aiString ?? "", in: library) else {
            log.repair("lookUnavailable", "unknown look “\(value[ai: "look"].aiString ?? "")”; original")
            return .original
        }
        var reason = text(value[ai: "lookReason"], limit: context.prompt.limits.maxReasonScalars, field: "lookReason", log: &log)
        let measured = (context.frames?.frames ?? []).compactMap(\.observation.light)
        var amount = 100
        if dimFaceLooks.contains(.init(rawValue: look.id)), dimFace(context),
           let soft = library.visible.first(where: { $0.id == dimFaceReplacement.rawValue }) {
            log.repair("look", "\(look.label) darkens a dim face; \(soft.label)")
            look = soft
            amount = soft.plannerAmount
            reason = brightened(reason)
        } else if look.id != ClipLook.original.rawValue, value[ai: "lookAmount"] != .null {
            if let given = value[ai: "lookAmount"].aiDouble, given.isFinite {
                // Bounded before the Int conversion, which traps past Int.max; the result is the same within 40–100.
                let points = min(100, max(0, (0...1).contains(given) ? given * 100 : given))
                var checked = Int((points / 5).rounded(.toNearestOrAwayFromZero)) * 5
                checked = min(100, max(40, checked))
                if look.strength == .strong { checked = min(checked, 85) }
                if Double(checked) != given { log.repair("lookAmount", "\(given); \(checked)") }
                amount = checked
            } else {
                log.repair("lookAmount", "not a number; 100")
            }
        }
        var fix = value[ai: "lookFix"].aiBool ?? false
        if fix, measured.isEmpty {
            log.repair("lookFix", "no measured light; the Fix stays off")
            fix = false
        }
        var alternatives: [ClipAutopilotPlan.LookPresetID] = []
        for (index, item) in value[ai: "lookAlternatives"].aiArray.enumerated() {
            let field = "lookAlternatives[\(index)]"
            guard let found = lookPreset(item.aiString ?? "", in: library) else { log.drop(field, "not a look"); continue }
            let id = ClipAutopilotPlan.LookPresetID(rawValue: found.id)
            guard found.id != look.id, !alternatives.contains(id) else { log.drop(field, "the look itself, or named twice"); continue }
            guard alternatives.count < 2 else { log.drop(field, "more than two alternatives"); continue }
            alternatives.append(id)
        }
        return .init(id: .init(rawValue: look.id), amount: amount, fix: fix, alternatives: alternatives, reason: reason)
    }

    /// True when the median of the frames' measured face median lumas is under `Light.dimFaceLuma` (looks spec §9.5).
    static func dimFace(_ context: ClipAutopilotContext) -> Bool {
        let faces = (context.frames?.frames ?? []).compactMap(\.observation.light?.faceMedianLuma)
        return !faces.isEmpty && ClipColorMeasure.median(faces) < context.prompt.library.measure.light.dimFaceLuma
    }

    /// The look's reason with the dim-face repair's words added.
    static func brightened(_ reason: String) -> String {
        reason.isEmpty ? "Brightened for a dim face" : reason + "; brightened for a dim face"
    }

    /// The visible look `name` names by its ID or label, ignoring case and non-letters, or by an alias.
    static func lookPreset(_ name: String, in library: ClipLookLibrary) -> ClipLookPreset? {
        let aliases = ["blackandwhite": "bw", "blackwhite": "bw", "monochrome": "bw", "none": "original", "asfilmed": "original"]
        let key = ClipLookLibrary.key(name)
        let wanted = aliases[key] ?? key
        guard !wanted.isEmpty else { return nil }
        return library.visible.first { $0.id.lowercased() == wanted || ClipLookLibrary.key($0.label) == wanted }
    }

    /// The speed: a finite rate other than 1 (within 0.005), clamped to `minSpeed...maxSpeed` (a repair), with its reason.
    /// A reply without one, or with 1, plays at its own speed; a rate that is not a positive number is dropped.
    static func speed(_ value: JSONValue, context: ClipAutopilotContext, log: inout Log) -> ClipAutopilotPlan.Speed? {
        let limits = context.prompt.limits
        guard value[ai: "speed"] != .null else { return nil }
        guard let rate = value[ai: "speed"].aiDouble, rate.isFinite, rate > 0 else { log.drop("speed", "not a positive number"); return nil }
        guard abs(rate - 1) >= 0.005 else { return nil }
        var clamped = rate
        if !(limits.minSpeed...limits.maxSpeed).contains(rate) {
            clamped = min(max(rate, limits.minSpeed), limits.maxSpeed)
            log.repair("speed", "clamped to \(clamped)")
        }
        return .init(rate: clamped, reason: text(value[ai: "speedReason"], limit: limits.maxReasonScalars, field: "speedReason", log: &log))
    }

    /// Corrections (ai.md §16.5): a listed word inside the span that reads as `heard` (letters and digits, ignoring case),
    /// or the nearest one within 3 positions that does (a repair); one per word; text of 1 to `maxCorrectionWords` words and
    /// at most `EditingLimits.maxCorrectionScalars`, with no link, control character or bracket tag, that keeps the word's
    /// own leading and trailing punctuation and changes it. At most `maxCorrections`, in reply order.
    static func corrections(_ value: JSONValue, parts: [ClosedRange<Int>], context: ClipAutopilotContext,
                            log: inout Log) -> [(field: String, correction: ClipAutopilotPlan.Correction)] {
        let limits = context.prompt.limits
        func key(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        var accepted: [(field: String, correction: ClipAutopilotPlan.Correction)] = []
        for (index, item) in value.aiArray.enumerated() {
            let field = "corrections[\(index)]"
            guard accepted.count < limits.maxCorrections else { log.drop(field, "more than \(limits.maxCorrections) corrections"); continue }
            guard let word = integer(item[ai: "word"]) else { log.drop(field, "no word index"); continue }
            let heard = key(item[ai: "heard"].aiString ?? "")
            guard !heard.isEmpty else { log.drop(field, "no heard word"); continue }
            let part = parts.count == 1 ? parts.first : parts.first { $0.contains(word) }
            func reads(_ position: Int) -> Bool { part?.contains(position) == true && context.isListedWord(position) && key(context.text(position)) == heard }
            var position = word
            if !reads(word) {
                let near = (1...3).flatMap { [word - $0, word + $0] }.first(where: reads)
                guard let near else { log.drop(field, "word \(word) does not read “\(item[ai: "heard"].aiString ?? "")”"); continue }
                position = near
                log.repair(field, "moved to word \(near), which reads “\(context.text(near))”")
            }
            guard !accepted.contains(where: { $0.correction.word == position }) else { log.drop(field, "repeats another correction"); continue }
            let spelled = AIText.trim((item[ai: "text"].aiString ?? "").replacingOccurrences(of: "\n", with: " "))
            let tokens = EditingPrimitives.splitWords(spelled)
            guard !tokens.isEmpty, tokens.count <= limits.maxCorrectionWords, spelled.unicodeScalars.count <= EditingLimits.maxCorrectionScalars,
                  spelled == VoiceLabAudioTags.sanitizedRequest(spelled, modelID: ""),
                  spelled.range(of: "https?://", options: [.regularExpression, .caseInsensitive]) == nil,
                  !spelled.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
                log.drop(field, "its text is not a short spelling"); continue
            }
            let shown = context.text(position)
            let fixed = punctuated(spelled, like: shown)
            guard fixed != shown, fixed.unicodeScalars.count <= EditingLimits.maxCorrectionScalars else { log.drop(field, "changes nothing"); continue }
            accepted.append((field, .init(word: position, heard: shown, text: fixed,
                reason: text(item[ai: "reason"], limit: limits.maxReasonScalars, field: field + ".reason", log: &log))))
        }
        return accepted
    }

    /// `text` with `shown`'s leading and trailing punctuation when `text` has none of its own at that end, so "Tvilio," corrected
    /// to "Twilio" stays "Twilio,".
    static func punctuated(_ text: String, like shown: String) -> String {
        func isMark(_ character: Character) -> Bool { !character.isLetter && !character.isNumber }
        let leading = String(shown.prefix(while: isMark)), trailing = String(shown.reversed().prefix(while: isMark).reversed())
        guard leading.count < shown.count else { return text }
        var result = text
        if let first = result.first, !isMark(first) { result = leading + result }
        if let last = result.last, !isMark(last) { result += trailing }
        return result
    }

    /// Music: up to `maxMusic` suggestions with a title and a prompt, the prompt made instrumental and the level clamped;
    /// the pick falls back to the first suggestion.
    static func music(_ value: JSONValue, context: ClipAutopilotContext, log: inout Log) -> ([ClipAutopilotPlan.Music], Int?) {
        let limits = context.prompt.limits, defaults = context.prompt.defaults
        var accepted: [ClipAutopilotPlan.Music] = []
        var replyIndex: [Int] = []
        for (index, item) in value[ai: "music"].aiArray.enumerated() {
            let field = "music[\(index)]"
            guard accepted.count < limits.maxMusic else { log.drop(field, "more than \(limits.maxMusic) suggestions"); continue }
            let title = text(item[ai: "title"], limit: limits.maxTitleScalars, field: field + ".title", log: &log)
            var prompt = text(item[ai: "prompt"], limit: limits.maxMusicPromptScalars, field: field + ".prompt", log: &log)
                .replacingOccurrences(of: "\n", with: " ")
            guard !title.isEmpty, !prompt.isEmpty else { log.drop(field, "no title or prompt"); continue }
            if prompt.range(of: "instrumental", options: .caseInsensitive) == nil {
                prompt += context.prompt.instrumentalSuffix
                log.repair(field + ".prompt", "made instrumental")
            }
            var level = item[ai: "underVoiceDb"].aiDouble ?? .nan
            if !level.isFinite { level = defaults.underVoiceDb; log.repair(field + ".underVoiceDb", "unreadable; \(level)") }
            else if !(limits.minUnderVoiceDb...limits.maxUnderVoiceDb).contains(level) {
                level = min(max(level, limits.minUnderVoiceDb), limits.maxUnderVoiceDb); log.repair(field + ".underVoiceDb", "clamped to \(level)")
            }
            var choice = ClipAutopilotPlan.Music(title: title, mood: text(item[ai: "mood"], limit: limits.maxTitleScalars, field: field + ".mood", log: &log),
                prompt: prompt, reason: text(item[ai: "reason"], limit: limits.maxReasonScalars, field: field + ".reason", log: &log),
                underVoiceDb: level)
            do { choice.setShape(try ClipPlanMusicShape.read(item, provider: true)) }
            catch { log.repair(field + ".shape", "invalid music shape; use the whole track") }
            accepted.append(choice)
            replyIndex.append(index)
        }
        guard !accepted.isEmpty else {
            if !value[ai: "music"].aiArray.isEmpty { log.drop("music", "no usable suggestion") }
            return ([], nil)
        }
        if let wanted = integer(value[ai: "musicPick"]), let position = replyIndex.firstIndex(of: wanted) { return (accepted, position) }
        log.repair("musicPick", "unknown pick; the first suggestion")
        return (accepted, 0)
    }

    /// Zooms: a listed, uncut word inside the span to an `untilWord` at or after it (shortened to `maxZoomSeconds`), a scale
    /// clamped to the limits, never overlapping an earlier zoom.
    static func zooms(_ value: JSONValue, span: ClosedRange<Int>, cuts: [ClipAutopilotPlan.Cut],
                      pauseCuts: [ClipAutopilotPlan.PauseCut], context: ClipAutopilotContext,
                      log: inout Log) -> [ClipAutopilotPlan.Zoom] {
        let limits = context.prompt.limits
        let tightened = Set(pauseCuts.map(\.afterWord)).union(context.pauses.lazy.filter { context.cutPauseIDs.contains($0.id) }.map(\.afterIndex))
        func isKept(_ position: Int) -> Bool {
            context.isListedWord(position) && !cuts.contains { ($0.startWord...$0.endWord).contains(position) }
        }
        var accepted: [ClipAutopilotPlan.Zoom] = []
        for (index, item) in value.aiArray.enumerated() {
            let field = "zooms[\(index)]"
            guard accepted.count < limits.maxZooms else { log.drop(field, "more than \(limits.maxZooms) zooms"); continue }
            guard let word = integer(item[ai: "word"]), span.contains(word), isKept(word) else { log.drop(field, "not on a kept word of the clip"); continue }
            if let directionValue = item.aiObject?["direction"] {
                guard let direction = directionValue.aiString.flatMap(ClipAutopilotPlan.Zoom.Direction.init(rawValue:)) else {
                    log.drop(field, "unknown zoom direction"); continue
                }
                guard let until = integer(item[ai: "untilWord"]) else { log.drop(field, "no ending word"); continue }
                let zoom = ClipAutopilotPlan.Zoom(word: word, untilWord: until, scale: item[ai: "scale"].aiDouble ?? .nan,
                    reason: text(item[ai: "reason"], limit: limits.maxReasonScalars, field: field + ".reason", log: &log), direction: direction)
                guard let range = zoom.sourceRange(in: context.words, within: span), isKept(until),
                      (word...until).allSatisfy({ position in
                          context.isListed(position) && !cuts.contains { ($0.startWord...$0.endWord).contains(position) }
                      }), !(word..<until).contains(where: { tightened.contains($0) }) else {
                    log.drop(field, "not one kept phrase of 0.6 to 6 seconds inside the clip"); continue
                }
                guard zoom.hasDirectionalSettings else { log.drop(field, "missing a reason or outside the restrained scale range"); continue }
                guard !accepted.contains(where: { other in
                    abs(context.words[other.word].start - range.lowerBound) < ClipAutopilotPlan.Zoom.minimumStartSpacing - 1e-9
                        || (context.words[other.word].start < range.upperBound && context.words[other.untilWord].end > range.lowerBound)
                }) else { log.drop(field, "overlaps or starts too close to another zoom"); continue }
                accepted.append(zoom)
                continue
            }
            var until = integer(item[ai: "untilWord"]) ?? word
            if until < word || !span.contains(until) {
                until = min(max(until, word), span.upperBound); log.repair(field + ".untilWord", "moved inside the clip")
            }
            let start = context.words[word].start
            let wanted = until
            while until > word && (context.words[until].end - start > limits.maxZoomSeconds || !context.isListedWord(until)) { until -= 1 }
            guard context.words[until].end - start <= limits.maxZoomSeconds else { log.drop(field, "its word is longer than a zoom"); continue }
            if until != wanted { log.repair(field + ".untilWord", "shortened to end on word \(until)") }
            guard !accepted.contains(where: { $0.word <= until && word <= $0.untilWord }) else { log.drop(field, "overlaps another zoom"); continue }
            var scale = item[ai: "scale"].aiDouble ?? .nan
            if !scale.isFinite { scale = context.prompt.defaults.zoomScale; log.repair(field + ".scale", "unreadable; \(scale)") }
            else if !(limits.minZoomScale...limits.maxZoomScale).contains(scale) {
                scale = min(max(scale, limits.minZoomScale), limits.maxZoomScale); log.repair(field + ".scale", "clamped to \(scale)")
            }
            accepted.append(.init(word: word, untilWord: until, scale: scale,
                reason: text(item[ai: "reason"], limit: limits.maxReasonScalars, field: field + ".reason", log: &log)))
        }
        return accepted.sorted { $0.word < $1.word }
    }

    static func score(_ value: JSONValue, context: ClipAutopilotContext, field: String = "score", log: inout Log) -> Int {
        guard let number = value.aiDouble, number.isFinite else {
            log.repair(field, "unreadable; \(context.prompt.defaults.score)")
            return context.prompt.defaults.score
        }
        let rounded = Int(min(10, max(1, number.rounded())))
        if Double(rounded) != number { log.repair(field, "clamped to \(rounded)") }
        return rounded
    }

    /// The verdict, read with case, spaces, hyphens and underscores ignored, so "post first" is `postFirst`; otherwise the
    /// one the score implies.
    static func verdict(_ value: JSONValue, score: Int, field: String, log: inout Log) -> ClipAutopilotPlan.Verdict {
        let key = (value.aiString ?? "").lowercased().filter { $0.isLetter }
        if let verdict = ClipAutopilotPlan.Verdict.allCases.first(where: { $0.rawValue.lowercased() == key }) { return verdict }
        let implied = ClipAutopilotPlan.Verdict.implied(by: score)
        log.repair(field, "unknown verdict; \(implied.rawValue)")
        return implied
    }

    static func questions(_ value: JSONValue, context: ClipAutopilotContext, log: inout Log) -> [ClipAutopilotPlan.Question] {
        let limits = context.prompt.limits
        var accepted: [ClipAutopilotPlan.Question] = []
        for (index, item) in value.aiArray.enumerated() {
            let field = "questions[\(index)]"
            guard accepted.count < limits.maxQuestions else { log.drop(field, "more than \(limits.maxQuestions) questions"); continue }
            let question = text(item[ai: "question"], limit: limits.maxReasonScalars, field: field, log: &log)
            let answer = text(item[ai: "answer"], limit: limits.maxReasonScalars, field: field + ".answer", log: &log)
            guard !question.isEmpty, !answer.isEmpty else { log.drop(field, "no question or answer"); continue }
            var options: [String] = []
            for option in item[ai: "options"].aiArray {
                let shown = text(option, limit: limits.maxTitleScalars, field: field + ".options", log: &log)
                if !shown.isEmpty, !options.contains(shown), options.count < limits.maxOptions { options.append(shown) }
            }
            accepted.append(.init(question: question, answer: answer, options: options))
        }
        return accepted
    }
}
