import Foundation

struct ClipListenThrough: Decodable, Sendable {
    let system: String
    let schemaName: String
    let schema: JSONValue
    let maxOutputTokens: Int
    let timeoutSeconds: Int
    let repairInstruction: String
    let repairContextWords: Int
    var timeLimit: Duration { .seconds(timeoutSeconds) }

    func feedback(heard: [String], verdict: ClipListenThroughVerdict) throws -> String {
        let report = try JSONValue.object([
            "parts": .array(heard.map(JSONValue.string)),
            "problem": verdict.reason.map(JSONValue.string) ?? .null
        ]).aiCompact()
        return "\n\n\(repairInstruction)\n\(report)"
    }

    static func load(_ shared: SharedResources) -> Self? {
        guard let data = try? Data(contentsOf: shared.root.appendingPathComponent("prompts/clip-listen-through.json")) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    static func heardParts(_ parts: [ClosedRange<Int>], words: [TimedWord], excluded: (Int) -> Bool,
                           text: (Int) -> String, voiceSegments: [VoiceLabSegment] = []) -> [String] {
        var replacements: [Int: (end: Int, text: String)] = [:]
        if !voiceSegments.isEmpty {
            let positions = Dictionary(uniqueKeysWithValues: words.enumerated().map { ($0.element.id, $0.offset) })
            for segment in voiceSegments where segment.enabled && segment.kind != .voiceChanger {
                guard let start = positions[segment.replace.firstWordId], let end = positions[segment.replace.lastWordId], start <= end else { continue }
                let spoken = (segment.words ?? []).map(\.text).joined(separator: " ")
                replacements[start] = (end, spoken.isEmpty ? (segment.text?.new ?? "") : spoken)
            }
        }
        return parts.map { part in
            var replacedThrough: Int?
            return part.compactMap { index -> String? in
                if let replacedThrough, index <= replacedThrough { return nil }
                if let replacement = replacements[index], replacement.end <= part.upperBound {
                    replacedThrough = replacement.end
                    return replacement.text.isEmpty ? nil : replacement.text
                }
                guard words.indices.contains(index), !excluded(index) else { return nil }
                let word = words[index]
                return word.isUnclearSpeech ? "[unclear]" : word.kind == .word ? text(index) : nil
            }.joined(separator: " ")
        }
    }

    static func skipped(on connector: any LLMConnector) async -> ClipListenThroughVerdict? {
        let signIn = CLISignIn.agentChatBilling(await connector.knownCLIAuthMethod(), connector: connector.id)
        if case .inline = VoiceLabCostPresentation.kind(forLLMSendTo: connector.id, signIn: signIn, providerName: connector.id.rawValue) { return nil }
        let unknownCLI = (connector.id == .claudeCode || connector.id == .codex) && signIn == nil
        return .init(notChecked: unknownCLI ? .unavailable : .metered)
    }

    static func send(_ request: LLMRequest, runner: LLMRunner, connector: any LLMConnector, model: String) async throws -> LLMResult {
        guard request.timeout > .zero else { throw LLMError.timeout }
        let (results, continuation) = AsyncThrowingStream<LLMResult, Error>.makeStream()
        let work = Task {
            do {
                continuation.yield(try await runner.run(request, on: connector, model: model, captureOnce: { _ in }))
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        let timer = Task {
            do { try await Task.sleep(for: request.timeout); continuation.finish(throwing: LLMError.timeout) }
            catch { }
        }
        defer { work.cancel(); timer.cancel() }
        var iterator = results.makeAsyncIterator()
        guard let result = try await iterator.next() else { throw LLMError.cancelled }
        try Task.checkCancellation()
        return result
    }

    func check(_ parts: [String], feature: LLMFeature, runner: LLMRunner, connector: any LLMConnector,
               model: String, timeout: Duration, language: String?, notesBlock: String = "") async throws -> ClipListenThroughVerdict? {
        if let skipped = await Self.skipped(on: connector) { return skipped }
        let limit = min(timeLimit, timeout)
        guard limit > .zero else { return .init(notChecked: .unavailable) }
        let instruction = parts.enumerated().map { "Part \($0.offset + 1): \($0.element)" }.joined(separator: "\n")
        let request = LLMRequest(feature: feature, system: system, cachedBlock: notesBlock.isEmpty ? nil : notesBlock, instruction: instruction, schemaName: schemaName,
                                 schema: schema, maxOutputTokens: maxOutputTokens, timeout: limit, language: language, tag: "clip-listen-through")
        do {
            let reply = try await Self.send(request, runner: runner, connector: connector, model: model)
            guard reply.droppedItems == 0 else { return .init(notChecked: .unavailable) }
            let problems = reply.object[ai: "problems"].aiArray
            if problems.isEmpty { return .init(holdsTogether: true, reason: nil) }
            let reasons = problems.compactMap { problem -> String? in
                guard let reason = problem[ai: "reason"].aiString else { return nil }
                let clean = reason.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                return clean.isEmpty ? nil : String(clean.prefix(160))
            }
            guard reasons.count == problems.count, reasons.count <= 3 else { return .init(notChecked: .unavailable) }
            return .init(holdsTogether: false, reason: reasons.joined(separator: " · "))
        } catch LLMError.cancelled {
            throw LLMError.cancelled
        } catch {
            try Task.checkCancellation()
            return .init(notChecked: .unavailable)
        }
    }
}
