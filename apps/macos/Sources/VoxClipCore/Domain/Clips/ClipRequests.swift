import Foundation

public struct ClipPromptDocument: Sendable, Equatable {
    public let document: JSONValue
    public let presets: [ClipPreset]

    public init(data: Data) throws {
        let value = try JSONDecoder().decode(JSONValue.self, from: data)
        guard value[ai: "schemaVersion"].aiInt == 1, value[ai: "system"].aiString != nil,
              CanonicalResponseParser.validateSchemaSubset(value[ai: "output"][ai: "schema"]) else { throw VoxClipError.sharedResourcesMissing }
        document = value
        presets = try JSONDecoder().decode([ClipPreset].self, from: value[ai: "presets"].aiEncoded())
    }

    public func autopilotNote(for id: ClipPresetID) -> String? {
        document[ai: "autopilotNotes"][ai: id.rawValue].aiString ?? presets.first { $0.id == id }?.instruction
    }

    func schema(for preset: ClipPresetID) -> JSONValue {
        let output = document[ai: "output"]
        let schema = output[ai: "schema"]
        guard preset == .custom || preset == .bestTakes, let maximum = output[ai: "customMaxParts"].aiInt else { return schema }
        func withParts(_ value: JSONValue, path: ArraySlice<String>) -> JSONValue {
            guard var object = value.aiObject else { return value }
            if let key = path.first {
                object[key] = withParts(object[key] ?? .null, path: path.dropFirst())
            } else {
                object["maxItems"] = .number(Double(maximum))
                if preset == .bestTakes, var item = object["items"]?.aiObject, var properties = item["properties"]?.aiObject {
                    properties["take_reason"] = output[ai: "takeReason"]
                    item["properties"] = .object(properties)
                    object["items"] = .object(item)
                }
            }
            return .object(object)
        }
        return withParts(schema, path: ["properties", "clips", "items", "properties", "parts"][...])
    }
}

extension RecordingNotes.RequestContext {
    func block(from first: TranscriptLine?, through last: TranscriptLine?) -> String {
        guard let first, let last else { return block() }
        return block(near: first.start...max(first.start, last.end))
    }
}

public struct ClipWindow: Sendable, Equatable {
    public let lines: [TranscriptLine]
    public let estimatedTokens: Int
    public let tokenBudget: Int
    public let maxClips: Int
    public var maxOutputTokens: Int? = nil
    public var rendered: String { lines.flatMap { [$0.text] + ($0.pauseAfter.map { [$0] } ?? []) }.joined(separator: "\n") }
}

public struct ClipRequestBuilder: Sendable {
    public let prompt: ClipPromptDocument
    let tokenPolicy: AITokenPolicy
    let taste: String
    package let skillNotice: SkillLibrary.FallbackNotice?
    public init(prompt: ClipPromptDocument, policy: JSONValue = .null, skills: SkillLibrary? = nil,
                skillRun: SkillLibrary.Run = .findClips, preferredSkill: String? = nil) {
        self.init(prompt: prompt, policy: policy, skills: skills, skillRun: skillRun, preferredSkill: preferredSkill, contextTokens: nil)
    }

    init(prompt: ClipPromptDocument, policy: JSONValue, skills: SkillLibrary?, skillRun: SkillLibrary.Run, preferredSkill: String?, contextTokens: Int?) {
        self.prompt = prompt; tokenPolicy = AITokenPolicy(policy)
        let binding = skills?.binding(for: skillRun, preferred: preferredSkill, contextTokens: contextTokens, tokenPolicy: tokenPolicy)
        taste = binding.map { "\n\n" + $0.skill.tasteBlock() } ?? ""
        skillNotice = binding?.fallbackNotice
    }

    public func clipWords(_ transcript: Transcript, corrections: [String: String] = [:]) -> [ClipWord] {
        let limit = prompt.document[ai: "limits"][ai: "maxWordTextLength"].aiInt ?? 100
        return transcript.words.enumerated().map { index, word in
            let text: String
            switch word.kind {
            case .word: text = corrections[word.id] ?? word.text
            case .event: text = word.text
            case .unlabeledSpeech: text = word.isUnclearSpeech ? "[unclear]" : "…"
            }
            return ClipWord(index: index, text: AIText.prefix(text, utf16: limit), start: word.start, end: word.end)
        }
    }

    public func instructions(_ text: String?) -> String {
        AIText.prefix(AIText.trim(text ?? ""), utf16: prompt.document[ai: "request"][ai: "maxInstructionsLength"].aiInt ?? 500)
    }

    public func windows(words: [ClipWord], preset: ClipPreset, instruction: String? = nil, contextTokens: Int, maxOutputTokensCap: Int? = nil, localServer: Bool = false, recordings: RecordingProposalContext? = nil, recordingNotes: RecordingNotes.RequestContext? = nil) throws -> [ClipWindow] {
        guard !words.isEmpty else { return [] }
        let formatted = try formatTranscript(words)
        let document = prompt.document
        let outputReserve = aiOutputReserve(generation: document[ai: "generation"][ai: "maxOutputTokens"].aiInt ?? 16000, cap: maxOutputTokensCap, context: contextTokens, localServer: localServer)
        let overheadInstruction = renderInstruction(words: words, lines: AIWindowPacking.longestTimeLines(formatted.lines), preset: preset, instruction: instruction, windowCount: 2, maxClips: 99, lastTopicEnd: words.last?.index)
        let overhead = tokenPolicy.estimate(document[ai: "system"].aiString ?? "") + tokenPolicy.estimate(overheadInstruction) + tokenPolicy.estimate(try prompt.schema(for: preset.id).aiCompact()) + tokenPolicy.estimate(taste) + (localServer ? 256 : 64)
        func transcriptBudget(_ notesCost: Int) throws -> Int {
            let budget = Int(floor(Double(contextTokens - overhead - outputReserve - notesCost) * tokenPolicy.safetyFactor))
            guard budget >= 600 else { throw LLMError.contextTooLong }
            return budget
        }
        let maxWords = document[ai: "limits"][ai: "maxWordsPerRequest"].aiInt ?? 8000
        if preset.id == .bestTakes {
            let budget = try transcriptBudget(tokenPolicy.estimate(recordingNotes?.block(from: formatted.lines.first, through: formatted.lines.last) ?? ""))
            let metadata = recordingBlock(recordings, lines: formatted.lines)
            let cost = tokenPolicy.estimate(sentenceBlock(words: words, lines: formatted.lines) + "\n" + metadata)
            guard words.count <= maxWords, cost + tokenPolicy.estimate(document[ai: "takesSystem"].aiString ?? "") <= budget else { throw LLMError.contextTooLong }
            return [ClipWindow(lines: formatted.lines, estimatedTokens: cost, tokenBudget: budget, maxClips: preset.maxClips, maxOutputTokens: outputReserve)]
        }
        let overlap = min(preset.maxSeconds, document[ai: "limits"][ai: "windowOverlapMaxSeconds"].aiDouble ?? 90)
        var notesCost = tokenPolicy.estimate(recordingNotes?.block() ?? "")
        var budget = try transcriptBudget(notesCost)
        var packed = try AIWindowPacking.pack(lines: formatted.lines, budget: budget, maxWords: maxWords, overlap: overlap, tokenPolicy: tokenPolicy)
        if let recordingNotes {
            while let needed = packed.lazy.map({ tokenPolicy.estimate(recordingNotes.block(from: formatted.lines[$0.range.lowerBound], through: formatted.lines[$0.range.upperBound - 1])) }).max(),
                  needed > notesCost {
                notesCost = needed
                budget = try transcriptBudget(notesCost)
                packed = try AIWindowPacking.pack(lines: formatted.lines, budget: budget, maxWords: maxWords, overlap: overlap, tokenPolicy: tokenPolicy)
            }
        }
        let factor = document[ai: "limits"][ai: "windowClipFactor"].aiDouble ?? 1.5
        let minimum = document[ai: "limits"][ai: "windowMinClips"].aiInt ?? 2
        let clipBudget = max(minimum, Int(ceil(Double(preset.maxClips) * factor / Double(packed.count))))
        return packed.map { ClipWindow(lines: Array(formatted.lines[$0.range]), estimatedTokens: $0.estimatedCost, tokenBudget: budget, maxClips: clipBudget, maxOutputTokens: outputReserve) }
    }

    public func request(words: [ClipWord], window: ClipWindow, preset: ClipPreset, instruction: String? = nil, windowIndex: Int = 0, windowCount: Int = 1, lastTopicEnd: Int? = nil, timeout: Duration, language: String? = nil, recordings: RecordingProposalContext? = nil, notesBlock: String = "") -> LLMRequest {
        let document = prompt.document
        let takes = preset.id == .bestTakes
        let transcript = sentenceBlock(words: words, lines: window.lines)
        let block = transcript + (takes ? "\n" + recordingBlock(recordings, lines: window.lines) : "") + notesBlock + taste
        let system = (document[ai: "system"].aiString ?? "") + (takes ? "\n\n" + (document[ai: "takesSystem"].aiString ?? "") : "")
        var request = LLMRequest(feature: .clipFinder, system: system, cachedBlock: block,
                          instruction: renderInstruction(words: words, lines: window.lines, preset: preset, instruction: instruction, windowCount: windowCount, maxClips: window.maxClips, lastTopicEnd: windowIndex > 0 ? lastTopicEnd : nil),
                          schemaName: document[ai: "output"][ai: "name"].aiString ?? "clips", schema: prompt.schema(for: preset.id),
                          maxOutputTokens: window.maxOutputTokens ?? document[ai: "generation"][ai: "maxOutputTokens"].aiInt ?? 16000,
                          effort: Effort(rawValue: document[ai: "generation"][ai: "effort"].aiString ?? Effort.decision.rawValue), timeout: timeout, language: language,
                          tag: "clips/\(preset.id.rawValue)\(windowCount > 1 ? " part \(windowIndex + 1) of \(windowCount)" : "")")
        request.transcriptLanguageSample = language == nil ? transcript : nil
        return request
    }

    private func recordingBlock(_ recordings: RecordingProposalContext?, lines: [TranscriptLine]) -> String {
        recordings?.block(unit: "lines") { range in
            Self.lineNumber(of: range.lowerBound, in: lines)...Self.lineNumber(of: range.upperBound, in: lines)
        } ?? ""
    }

    /// The clip finder's transcript block (ai.md §11.3, `voxclip-sentence-lines-v1`): `lines`, a window of `formatTranscript`'s
    /// lines over all of `words`, each as its number over the whole transcript (from 1), its start time and its words. No
    /// word range and no pause line: the reply names lines, and `wordRange` maps them back to words.
    public func sentenceBlock(words: [ClipWord], lines: [TranscriptLine]) -> String {
        let all = (try? formatTranscript(words).lines) ?? []
        let positions = Dictionary(all.enumerated().map { ($0.element.firstIndex, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let template = prompt.document[ai: "transcriptBlock"][ai: "line"].aiString ?? "{line} {time} {text}"
        // The template is split at its placeholders once. A regex literal is parsed again each time it runs, and a local
        // model's small windows render thousands of lines, which took most of a dry run's time.
        var pieces: [(literal: String, key: String?)] = []
        var rest: Substring = template[...]
        for match in template.matches(of: #/\{(line|time|text)\}/#) {
            pieces.append((String(template[rest.startIndex..<match.range.lowerBound]), nil))
            pieces.append((String(match.0), String(match.1)))
            rest = template[match.range.upperBound...]
        }
        pieces.append((String(rest), nil))
        let rendered = lines.compactMap { line -> String? in
            guard let position = positions[line.firstIndex] else { return nil }
            let own = all[position]
            let text = words[own.firstPos...own.lastPos].map(\.text).joined(separator: " ")
            let values = ["line": String(position + 1), "time": AIText.formatTime(own.start), "text": text]
            return pieces.map { piece in piece.key.flatMap { values[$0] } ?? piece.literal }.joined()
        }
        let block = prompt.document[ai: "transcriptBlock"]
        return (block[ai: "prefix"].aiString ?? "") + rendered.joined(separator: "\n") + (block[ai: "suffix"].aiString ?? "")
    }

    /// The inclusive word range of a reply's inclusive 1-based line range over `lines` (all of the transcript's lines): the
    /// first line's first word to the last line's last word. A range that names no lines, or names them backwards, maps to
    /// (-1, -1), which `finalizeClips` drops.
    public static func wordRange(startLine: Double, endLine: Double, lines: [TranscriptLine]) -> (start: Double, end: Double) {
        let count = Double(lines.count)
        guard startLine.isFinite, endLine.isFinite, startLine == startLine.rounded(.down), endLine == endLine.rounded(.down),
              startLine >= 1, startLine <= endLine, endLine <= count else { return (-1, -1) }
        return (Double(lines[Int(startLine) - 1].firstIndex), Double(lines[Int(endLine) - 1].lastIndex))
    }

    /// The inclusive 1-based line range a reply names for words `span` of `words`: the lines that hold its first and last
    /// word, over `formatTranscript`'s lines with corrections left out (stub connectors and fixtures).
    public static func lineRange(of span: ClosedRange<Int>, words: [TimedWord]) -> ClosedRange<Int> {
        let entries = words.enumerated().map { index, word in
            ClipWord(index: index, text: word.isUnclearSpeech ? "[unclear]" : word.kind == .unlabeledSpeech ? "…" : word.text, start: word.start, end: word.end)
        }
        let lines = (try? formatTranscript(entries).lines) ?? []
        return lineNumber(of: span.lowerBound, in: lines)...max(lineNumber(of: span.lowerBound, in: lines), lineNumber(of: span.upperBound, in: lines))
    }

    /// The 1-based number of the line of `lines` that holds word `index`; the last line when it is past the end.
    static func lineNumber(of index: Int, in lines: [TranscriptLine]) -> Int {
        (lines.firstIndex { $0.lastIndex >= index } ?? lines.count - 1) + 1
    }

    private func renderInstruction(words: [ClipWord], lines: [TranscriptLine], preset: ClipPreset, instruction: String?, windowCount: Int, maxClips: Int, lastTopicEnd: Int?) -> String {
        let templates = prompt.document[ai: "request"]
        var parts = [(templates[ai: "durationLine"].aiString ?? "").replacingOccurrences(of: "{duration}", with: AIText.formatTime(words.last?.end ?? 0))]
        if !preset.instruction.isEmpty { parts.append(preset.instruction) }
        let custom = instructions(instruction)
        if !custom.isEmpty { parts.append((preset.instruction.isEmpty ? "" : templates[ai: "alsoPrefix"].aiString ?? "") + custom) }
        if windowCount > 1 {
            for template in templates[ai: "windowLines"].aiArray.compactMap(\.aiString) {
                parts.append(template.replacingOccurrences(of: "{windowStart}", with: AIText.formatTime(lines.first?.start ?? 0))
                    .replacingOccurrences(of: "{windowEnd}", with: AIText.formatTime(lines.last?.end ?? 0))
                    .replacingOccurrences(of: "{maxClips}", with: String(maxClips)))
            }
            if preset.id == .topics, let lastTopicEnd {
                let lastLine = Self.lineNumber(of: lastTopicEnd, in: (try? formatTranscript(words).lines) ?? [])
                parts.append((templates[ai: "topicsContinuationLine"].aiString ?? "")
                    .replacingOccurrences(of: "{lastLine}", with: String(lastLine))
                    .replacingOccurrences(of: "{nextLine}", with: String(lastLine + 1)))
            }
        }
        return parts.joined(separator: "\n")
    }
}
