import Foundation

struct ClipListenThrough: Decodable, Sendable {
    let system: String
    let schemaName: String
    let schema: JSONValue
    let maxOutputTokens: Int
    let repairInstruction: String
    let repairContextWords: Int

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
                           text: (Int) -> String) -> [String] {
        parts.map { part in
            part.compactMap { index -> String? in
                guard words.indices.contains(index), !excluded(index) else { return nil }
                let word = words[index]
                return word.isUnclearSpeech ? "[unclear]" : word.kind == .word ? text(index) : nil
            }.joined(separator: " ")
        }
    }

    func check(_ parts: [String], feature: LLMFeature, runner: LLMRunner, connector: any LLMConnector,
               model: String, timeout: Duration, language: String?) async throws -> ClipListenThroughVerdict? {
        let instruction = parts.enumerated().map { "Part \($0.offset + 1): \($0.element)" }.joined(separator: "\n")
        let request = LLMRequest(feature: feature, system: system, instruction: instruction, schemaName: schemaName,
                                 schema: schema, maxOutputTokens: maxOutputTokens, timeout: timeout, language: language, tag: "clip-listen-through")
        do {
            let reply = try await runner.run(request, on: connector, model: model)
            let problems = reply.object[ai: "problems"].aiArray
            if problems.isEmpty { return .init(holdsTogether: true, reason: nil) }
            let reasons = problems.prefix(3).compactMap { problem -> String? in
                guard let reason = problem[ai: "reason"].aiString else { return nil }
                let clean = reason.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                return clean.isEmpty ? nil : String(clean.prefix(160))
            }
            return .init(holdsTogether: false, reason: reasons.isEmpty ? nil : reasons.joined(separator: " · "))
        } catch LLMError.cancelled {
            throw LLMError.cancelled
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }
}
