import Foundation

struct ClipLineCandidate: Decodable {
    struct Part: Decodable {
        let startLine: Double
        let endLine: Double
        let takeReason: String?

        private enum CodingKeys: String, CodingKey {
            case startLine = "start_line", endLine = "end_line", takeReason = "take_reason"
        }
    }

    let title: String
    let reason: String
    let score: Double
    let parts: [Part]
    let notInTake: String

    private enum CodingKeys: String, CodingKey {
        case title, reason, score, parts, notInTake = "not_in_take"
    }

    /// The finalizer's candidate: the lines' first and last words (`ClipRequestBuilder.wordRange`).
    func candidate(lines: [TranscriptLine]) -> ClipCandidate {
        ClipCandidate(title: title, reason: reason, score: score, parts: parts.map { part in
            let range = ClipRequestBuilder.wordRange(startLine: part.startLine, endLine: part.endLine, lines: lines)
            return .init(startWord: range.start, endWord: range.end, takeReason: part.takeReason)
        }, notInTake: notInTake.isEmpty ? nil : notInTake)
    }
}

struct ClipFinderRunSummary: Sendable, Equatable {
    let model: String
    let usedFallback: Bool
    let droppedItems: Int
    let inputSHA256: String
    let windowCount: Int
}

extension ClipFinder {
    private func requestBuilder(prompt: ClipPromptDocument, catalog: LLMCatalog, contextTokens: Int) -> ClipRequestBuilder {
        Self.requestBuilder(prompt: prompt, catalog: catalog, shared: shared, contextTokens: contextTokens,
                            skillRun: skillRun, preferredSkill: preferredSkill)
    }

    package static func requestBuilder(prompt: ClipPromptDocument, catalog: LLMCatalog, shared: SharedResources, contextTokens: Int,
                                       skillRun: SkillLibrary.Run = .findClips, preferredSkill: String? = nil) -> ClipRequestBuilder {
        ClipRequestBuilder(prompt: prompt, policy: catalog.document[ai: "policy"], skills: SkillLibrary.forRequests(shared: shared.root),
                           skillRun: skillRun, preferredSkill: preferredSkill, contextTokens: contextTokens)
    }

    private struct RepairPlanning {
        let builder: ClipRequestBuilder
        let words: [ClipWord]
        let lines: [TranscriptLine]
        let windows: [ClipWindow]
    }

    func loadPrompt() throws -> ClipPromptDocument {
        do { return try ClipPromptDocument(data: Data(contentsOf: shared.root.appendingPathComponent("prompts/clip-finder.json"))) }
        catch { throw VoxClipError.sharedResourcesMissing }
    }

    public func prepare(_ request: ClipFinderRequest, connector: any LLMConnector, model: String) async throws -> [LLMRequest] {
        do { return try await prepareRequests(request, connector: connector, model: model) }
        catch is CancellationError { throw LLMError.cancelled }
    }

    package static func playback(of clip: ProjectAIClip, in transcript: Transcript, cuts: Set<String>, corrections: [String: String]) -> [String]? {
        let parts = clip.parts ?? [.init(startWordId: clip.startWordId, endWordId: clip.endWordId)]
        guard let indices = StoryClips.indices(parts.map { ($0.startWordId, $0.endWordId) }, words: transcript.words) else { return nil }
        return ClipListenThrough.heardParts(indices, words: transcript.words,
            excluded: { cuts.contains(transcript.words[$0].id) }, text: { corrections[transcript.words[$0].id] ?? transcript.words[$0].text })
    }

    package func checkRemapped(_ input: ProjectAIResult, request: ClipFinderRequest,
                               connector: any LLMConnector, model: String, allowed: Bool, deadline: ContinuousClock.Instant,
                               contextTokens: Int) async throws -> ProjectAIResult {
        guard input.clips.contains(where: { $0.listenThrough == nil }) else { return input }
        var result = input
        for index in result.clips.indices where result.clips[index].listenThrough == nil {
            result.clips[index].listenThrough = .init(notChecked: .unavailable)
        }
        guard allowed, let check = ClipListenThrough.load(shared) else { return result }
        let words = request.transcript.words
        let entries = input.clips.enumerated().compactMap { index, clip -> (index: Int, suggestion: ClipSuggestion)? in
            let ranges = clip.parts ?? [.init(startWordId: clip.startWordId, endWordId: clip.endWordId)]
            guard let parts = StoryClips.indices(ranges.map { ($0.startWordId, $0.endWordId) }, words: words),
                  let start = parts.map(\.lowerBound).min(), let end = parts.map(\.upperBound).max() else { return nil }
            return (index, ClipSuggestion(title: clip.title, reason: clip.reason, score: clip.score, startWord: start, endWord: end,
                parts: clip.parts == nil ? nil : parts, notInTake: clip.notInTake, takeReasons: clip.parts?.map(\.takeReason)))
        }
        var suggestions = entries.map(\.suggestion)
        var verdicts = entries.map { input.clips[$0.index].listenThrough }
        try await checkAndRepair(&suggestions, verdicts: &verdicts, request: request, connector: connector, model: model, check: check, deadline: deadline) {
            let catalog = try LLMCatalog(shared: shared)
            let builder = requestBuilder(prompt: try loadPrompt(), catalog: catalog, contextTokens: contextTokens)
            let words = builder.clipWords(request.transcript, corrections: request.corrections)
            let cap = catalog.connector(connector.id)[ai: "maxOutputTokensCap"].aiInt
            let windows = try builder.windows(words: words, preset: request.preset, instruction: request.instruction, contextTokens: contextTokens,
                maxOutputTokensCap: cap, localServer: connector.id == .ollama || connector.id == .lmstudio, recordings: request.recordings, recordingNotes: request.recordingNotes)
            return RepairPlanning(builder: builder, words: words, lines: try formatTranscript(words).lines, windows: windows)
        }
        for (position, entry) in entries.enumerated() {
            if suggestions[position] != entry.suggestion {
                var suggestion = suggestions[position]
                if suggestion.title.isEmpty { suggestion.title = entry.suggestion.title }
                result.clips[entry.index] = Self.projectClip(suggestion, words: words, verdict: verdicts[position])
            } else if let verdict = verdicts[position] {
                result.clips[entry.index].listenThrough = verdict
            }
        }
        return result
    }

    private func prepareRequests(_ request: ClipFinderRequest, connector: any LLMConnector, model: String) async throws -> [LLMRequest] {
        let prompt = try loadPrompt()
        let catalog = try LLMCatalog(shared: shared)
        try Self.checkGates(request, builder: ClipRequestBuilder(prompt: prompt))
        try await runner.preflight(connector, feature: .clipFinder, model: model)
        let context = try await catalog.resolvedContextTokens(connector: connector, model: model)
        let builder = requestBuilder(prompt: prompt, catalog: catalog, contextTokens: context)
        let words = builder.clipWords(request.transcript, corrections: request.corrections)
        let cap = catalog.connector(connector.id)[ai: "maxOutputTokensCap"].aiInt
        try Task.checkCancellation()
        let estimated = try builder.windows(words: words, preset: request.preset, instruction: request.instruction, contextTokens: context, maxOutputTokensCap: cap, localServer: connector.id == .ollama || connector.id == .lmstudio, recordings: request.recordings, recordingNotes: request.recordingNotes)
        let windows = try await confirmWindows(estimated, words: words, builder: builder, request: request, connector: connector, context: context, cap: cap)
        return windows.enumerated().map { index, window in
            builder.request(words: words, window: window, preset: request.preset, instruction: request.instruction, windowIndex: index, windowCount: windows.count, timeout: catalog.timeout(for: connector.id, feature: .clipFinder), language: request.transcript.language, recordings: request.recordings, notesBlock: request.notesBlock(for: window))
        }
    }

    func execute(_ request: ClipFinderRequest, connector: any LLMConnector, model: String,
                 deadline: ContinuousClock.Instant?, skillNotice: (@Sendable (SkillLibrary.FallbackNotice) async -> Void)?) async throws
        -> (ProjectAIResult, ContinuousClock.Instant, Int, [String: String]) {
        guard !active else { throw LLMError.unavailable(reason: "Clip finder is already running.") }
        active = true
        lastRun = nil
        defer { active = false }
        let prompt = try loadPrompt()
        let catalog = try LLMCatalog(shared: shared)
        try Self.checkGates(request, builder: ClipRequestBuilder(prompt: prompt))
        try await runner.preflight(connector, feature: .clipFinder, model: model)
        let context = try await catalog.resolvedContextTokens(connector: connector, model: model)
        let builder = requestBuilder(prompt: prompt, catalog: catalog, contextTokens: context)
        if let notice = builder.skillNotice { await skillNotice?(notice) }
        let words = builder.clipWords(request.transcript, corrections: request.corrections)
        let lines = try formatTranscript(words)
        let cap = catalog.connector(connector.id)[ai: "maxOutputTokensCap"].aiInt
        try Task.checkCancellation()
        let estimated = try builder.windows(words: words, preset: request.preset, instruction: request.instruction, contextTokens: context, maxOutputTokensCap: cap, localServer: connector.id == .ollama || connector.id == .lmstudio, recordings: request.recordings, recordingNotes: request.recordingNotes)
        var windows = try await confirmWindows(estimated, words: words, builder: builder, request: request, connector: connector, context: context, cap: cap)
        var candidates: [ClipCandidate] = []
        var lastTopicEnd: Int?
        var dropped = 0
        var fallback = false
        var fallbackModel: String?
        var answeringModel = model
        var index = 0
        var shrunk: Set<Int> = []
        while index < windows.count {
            try Task.checkCancellation()
            let window = windows[index]
            let canonical = builder.request(words: words, window: window, preset: request.preset, instruction: request.instruction, windowIndex: index, windowCount: windows.count, lastTopicEnd: lastTopicEnd, timeout: catalog.timeout(for: connector.id, feature: .clipFinder), language: request.transcript.language, recordings: request.recordings, notesBlock: request.notesBlock(for: window))
            let result: LLMResult
            do { result = try await runner.run(canonical, on: connector, model: model) }
            catch LLMError.contextTooLong where request.preset.id != .bestTakes && connector.id == .appleFoundation && !shrunk.contains(window.lines.first?.firstIndex ?? -1) {
                let start = window.lines.first!.firstIndex
                let end = window.lines.last!.lastIndex
                shrunk.insert(start)
                let smallerContext = context - Int(ceil(Double(window.tokenBudget) / builder.tokenPolicy.safetyFactor * 0.2))
                let smaller = try builder.windows(words: Array(words[start...end]), preset: request.preset, instruction: request.instruction, contextTokens: smallerContext, maxOutputTokensCap: cap, recordingNotes: request.recordingNotes)
                guard smaller.count > 1 else { throw LLMError.contextTooLong }
                for item in smaller { if let first = item.lines.first { shrunk.insert(first.firstIndex) } }
                windows.replaceSubrange(index...index, with: smaller)
                continue
            }
            dropped += result.droppedItems
            fallback = fallback || result.usedFallback
            if result.usedFallback { fallbackModel = result.model }
            answeringModel = result.model
            let items = try JSONDecoder().decode([ClipLineCandidate].self, from: result.object[ai: "clips"].aiEncoded()).map { $0.candidate(lines: lines.lines) }
            candidates += items
            let valid = try finalizeClips(items, words: request.transcript.words, preset: ClipPreset(id: request.preset.id, label: request.preset.label, instruction: request.preset.instruction, minSeconds: request.preset.minSeconds, maxSeconds: request.preset.maxSeconds, maxClips: Int.max, noOverlap: false), lines: lines.lines, options: FinalizeClipsOptions(snap: request.snap, limits: prompt.document[ai: "limits"]))
            if let end = valid.map(\.endWord).max() { lastTopicEnd = max(lastTopicEnd ?? -1, end) }
            index += 1
        }
        try Task.checkCancellation()
        let validation = FinalizeClipsOptions(snap: request.snap, cutWordIds: request.cutWordIds, windowCount: windows.count,
            limits: prompt.document[ai: "limits"])
        func validated(_ items: [ClipCandidate]) throws -> [ClipSuggestion] {
            try finalizeClips(items, words: request.transcript.words, preset: request.preset, lines: lines.lines,
                options: validation, corrections: request.corrections, recordings: request.recordings)
        }
        var suggestions = try validated(candidates)
        var verdicts = [ClipListenThroughVerdict?](repeating: nil, count: suggestions.count)
        let check = ClipListenThrough.load(shared)
        let deadline = deadline ?? ContinuousClock.now.advanced(by: check?.timeLimit ?? .zero)
        if let check {
            try await checkAndRepair(&suggestions, verdicts: &verdicts, request: request, connector: connector, model: model, check: check, deadline: deadline) {
                RepairPlanning(builder: builder, words: words, lines: lines.lines, windows: windows)
            }
        }
        for position in suggestions.indices where suggestions[position].title.isEmpty {
            let clip = suggestions[position]
            let ownText = clip.playParts.flatMap { words[$0].map(\.text) }.joined(separator: " ")
            var title = AIText.prefix(ownText, utf16: prompt.document[ai: "limits"][ai: "titleMaxLength"].aiInt ?? 120)
            if title.utf16.count < ownText.utf16.count, let space = title.lastIndex(of: " ") { title = String(title[..<space]) }
            suggestions[position].title = AIText.trim(title).isEmpty ? "…" : AIText.trim(title)
        }
        let block = builder.sentenceBlock(words: words, lines: lines.lines)
        let instructions = builder.instructions(request.instruction)
        let answered = fallbackModel ?? answeringModel
        let resultModel = (1...128).contains(answered.unicodeScalars.count) ? answered : model
        let result = ProjectAIResult(id: UUID().uuidString.lowercased(), createdAt: Date(), provider: connector.id.rawValue,
                                    model: resultModel, preset: request.preset.id,
                                    instructions: instructions.isEmpty ? nil : instructions, language: request.transcript.language,
                                    inputSha256: AIHash.sha256(block), clips: suggestions.enumerated().map { position, clip in
            Self.projectClip(clip, words: request.transcript.words, verdict: verdicts[position])
        })
        lastRun = ClipFinderRunSummary(model: result.model, usedFallback: fallback, droppedItems: dropped, inputSHA256: result.inputSha256, windowCount: windows.count)
        let notices = builder.skillNotice.map { [$0.name: $0.text] } ?? [:]
        return (result, deadline, context, notices)
    }

    private static func projectClip(_ clip: ClipSuggestion, words: [TimedWord], verdict: ClipListenThroughVerdict?) -> ProjectAIClip {
        ProjectAIClip(title: clip.title, reason: clip.reason, score: clip.score, startWordId: words[clip.startWord].id, endWordId: words[clip.endWord].id,
            parts: clip.parts?.enumerated().map { index, range in
                ClipWordRange(startWordId: words[range.lowerBound].id, endWordId: words[range.upperBound].id, takeReason: clip.takeReasons?[index])
            }, notInTake: clip.notInTake, listenThrough: verdict ?? .init(notChecked: .unavailable))
    }

    private func checkAndRepair(_ suggestions: inout [ClipSuggestion], verdicts: inout [ClipListenThroughVerdict?], request: ClipFinderRequest,
                                connector: any LLMConnector, model: String, check: ClipListenThrough, deadline: ContinuousClock.Instant,
                                prepareRepair: () throws -> RepairPlanning) async throws {
        func remaining() -> Duration { ContinuousClock.now.duration(to: deadline) }
        func heard(_ clip: ClipSuggestion) -> [String] {
            let words = request.transcript.words
            return ClipListenThrough.heardParts(clip.playParts, words: words, excluded: { request.cutWordIds.contains(words[$0].id) },
                text: { request.corrections[words[$0].id] ?? words[$0].text })
        }
        func verdict(_ clip: ClipSuggestion) async throws -> ClipListenThroughVerdict? {
            let words = request.transcript.words
            let first = clip.playParts.map(\.lowerBound).min() ?? clip.startWord
            let last = clip.playParts.map(\.upperBound).max() ?? clip.endWord
            let start = words[first].start
            let range = start...max(start, words[last].end)
            let notes = request.recordingNotes?.block(near: range) ?? ""
            return try await check.check(heard(clip), feature: .clipFinder, runner: runner, connector: connector,
                model: model, timeout: remaining(), language: request.transcript.language, notesBlock: notes)
        }
        let unchecked = verdicts.indices.filter { verdicts[$0] == nil }
        for position in unchecked { verdicts[position] = try await verdict(suggestions[position]) }
        var planning: RepairPlanning?
        for position in unchecked {
            let clip = suggestions[position]
            let start = clip.playParts.map(\.lowerBound).min() ?? clip.startWord
            let end = clip.playParts.map(\.upperBound).max() ?? clip.endWord
            guard remaining() > .zero, let failure = verdicts[position], failure.hasProblems, await ClipListenThrough.skipped(on: connector) == nil else { continue }
            do {
                if planning == nil { planning = try prepareRepair() }
                guard let planning, let windowIndex = planning.windows.firstIndex(where: { window in
                    (window.lines.first?.firstIndex ?? Int.max) <= start && end <= (window.lines.last?.lastIndex ?? -1)
                }), remaining() > .zero else { continue }
                var repair = planning.builder.request(words: planning.words, window: planning.windows[windowIndex], preset: request.preset,
                    instruction: request.instruction, windowIndex: windowIndex, windowCount: planning.windows.count,
                    timeout: remaining(), language: request.transcript.language, recordings: request.recordings, notesBlock: request.notesBlock(for: planning.windows[windowIndex]))
                repair.instruction += try check.feedback(heard: heard(clip), verdict: failure)
                let reply = try await ClipListenThrough.send(repair, runner: runner, connector: connector, model: model)
                let items = try JSONDecoder().decode([ClipLineCandidate].self, from: reply.object[ai: "clips"].aiEncoded())
                let validation = FinalizeClipsOptions(snap: request.snap, cutWordIds: request.cutWordIds, windowCount: planning.windows.count,
                    limits: planning.builder.prompt.document[ai: "limits"])
                guard items.count == 1, var revised = try finalizeClips(items.map { $0.candidate(lines: planning.lines) }, words: request.transcript.words,
                    preset: request.preset, lines: planning.lines, options: validation, corrections: request.corrections, recordings: request.recordings).first,
                    revised.playParts.allSatisfy({ $0.lowerBound >= start - check.repairContextWords && $0.upperBound <= end + check.repairContextWords }),
                    !suggestions.indices.contains(where: { $0 != position && clipsConflict(revised, suggestions[$0], preset: request.preset, options: validation) }),
                    let checked = try await verdict(revised), checked.notChecked == nil else { continue }
                revised.score = clip.score
                suggestions[position] = revised
                verdicts[position] = checked
            } catch LLMError.cancelled {
                throw LLMError.cancelled
            } catch {
                try Task.checkCancellation()
            }
        }
    }

    package static func checkGates(_ request: ClipFinderRequest, builder: ClipRequestBuilder) throws {
        let messages = builder.prompt.document[ai: "messages"]
        guard !request.transcript.words.isEmpty else { throw ClipFinderGateError.noWords(message: messages[ai: "noWords"].aiString ?? "") }
        guard request.preset.id != .bestTakes || request.recordings?.canCompare == true else {
            throw LLMError.unavailable(reason: builder.prompt.document[ai: "messages"][ai: "needRecordings"].aiString ?? "")
        }
        guard !request.preset.requiresInstructions || !builder.instructions(request.instruction).isEmpty else {
            throw ClipFinderGateError.needInstructions(message: messages[ai: "needInstructions"].aiString ?? "")
        }
    }

    private func confirmWindows(_ estimated: [ClipWindow], words: [ClipWord], builder: ClipRequestBuilder, request: ClipFinderRequest, connector: any LLMConnector, context: Int, cap: Int?) async throws -> [ClipWindow] {
        guard connector.id == .appleFoundation, let counter = connector as? any LLMTokenCounting, let first = estimated.first else { return estimated }
        if request.preset.id == .bestTakes {
            let canonical = builder.request(words: words, window: first, preset: request.preset, instruction: request.instruction, timeout: .seconds(120), language: request.transcript.language, recordings: request.recordings, notesBlock: request.notesBlock(for: first))
            let system = try await counter.tokenCount(for: canonical.system)
            let input = try await counter.tokenCount(for: aiUserContent(canonical))
            guard system + input + builder.tokenPolicy.estimate(try canonical.schema.aiCompact()) + canonical.maxOutputTokens <= context else { throw LLMError.contextTooLong }
            return estimated
        }
        let lines = try formatTranscript(words).lines
        let output = min(builder.prompt.document[ai: "generation"][ai: "maxOutputTokens"].aiInt ?? 16000, cap ?? 1500)
        let schemaCost = builder.tokenPolicy.estimate(try builder.prompt.document[ai: "output"][ai: "schema"].aiCompact())
        let systemCost = try await counter.tokenCount(for: builder.prompt.document[ai: "system"].aiString ?? "")
        let overlap = min(request.preset.maxSeconds, builder.prompt.document[ai: "limits"][ai: "windowOverlapMaxSeconds"].aiDouble ?? 90)
        let maxWords = builder.prompt.document[ai: "limits"][ai: "maxWordsPerRequest"].aiInt ?? 8000
        var confirmed: [ClipWindow] = []
        var start = 0
        while start < lines.count {
            var end = start
            var estimatedCost = 0
            while end < lines.count {
                let line = lines[end]
                let cost = builder.tokenPolicy.estimate(line.text + "\n") + (line.pauseAfter.map { builder.tokenPolicy.estimate($0 + "\n") } ?? 0)
                if end > start && (estimatedCost + cost > first.tokenBudget || line.lastPos - lines[start].firstPos + 1 > maxWords) { break }
                estimatedCost += cost
                end += 1
            }
            while true {
                try Task.checkCancellation()
                let selected = Array(lines[start..<end])
                let window = ClipWindow(lines: selected, estimatedTokens: estimatedCost, tokenBudget: first.tokenBudget, maxClips: 99)
                let canonical = builder.request(words: words, window: window, preset: request.preset, instruction: request.instruction, windowCount: start == 0 && end == lines.count ? 1 : 2, timeout: .seconds(120), language: request.transcript.language, notesBlock: request.notesBlock(for: window))
                let actual = try await counter.tokenCount(for: aiUserContent(canonical))
                if systemCost + actual + schemaCost + output <= context { break }
                guard end - start > 1 else { throw LLMError.contextTooLong }
                end -= 1
                let removed = lines[end]
                estimatedCost -= builder.tokenPolicy.estimate(removed.text + "\n") + (removed.pauseAfter.map { builder.tokenPolicy.estimate($0 + "\n") } ?? 0)
            }
            confirmed.append(ClipWindow(lines: Array(lines[start..<end]), estimatedTokens: estimatedCost, tokenBudget: first.tokenBudget, maxClips: 99))
            if end == lines.count { break }
            let threshold = lines[end - 1].end - overlap
            start = (start + 1..<end).first { lines[$0].start >= threshold } ?? end
        }
        let minimum = builder.prompt.document[ai: "limits"][ai: "windowMinClips"].aiInt ?? 2
        let factor = builder.prompt.document[ai: "limits"][ai: "windowClipFactor"].aiDouble ?? 1.5
        let maxClips = max(minimum, Int(ceil(Double(request.preset.maxClips) * factor / Double(confirmed.count))))
        return confirmed.map { ClipWindow(lines: $0.lines, estimatedTokens: $0.estimatedTokens, tokenBudget: $0.tokenBudget, maxClips: maxClips, maxOutputTokens: output) }
    }
}
