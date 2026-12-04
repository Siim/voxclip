import Foundation

public enum ProjectGroupSuggestion {
    private struct Prompt: Decodable {
        let system: String
        let schemaName: String
        let schema: JSONValue
        let maxTitleCharacters: Int
        let maxWords: Int
        let maxExcerptCharacters: Int
        let maxGroupCharacters: Int
        let maxOutputTokens: Int
        let timeoutSeconds: Int
    }

    public static func suggest(shared: SharedResources, runner: LLMRunner, connector: (any LLMConnector)?,
                               model: String, title: String, words: [String]) async throws -> String? {
        guard let connector, !words.isEmpty else { return nil }
        if await ClipListenThrough.skipped(on: connector)?.notChecked == .unavailable {
            guard await connector.status() == .ready else { return nil }
        }
        guard await ClipListenThrough.skipped(on: connector) == nil else { return nil }
        let config = try Data(contentsOf: shared.root.appendingPathComponent("prompts/project-group-suggestion.json"))
        let prompt = try JSONDecoder().decode(Prompt.self, from: config)
        let opening = words.lazy.flatMap { $0.split(whereSeparator: \.isWhitespace) }.prefix(prompt.maxWords).joined(separator: " ")
        guard !opening.isEmpty else { return nil }
        let payload = ["title": String(title.prefix(prompt.maxTitleCharacters)), "firstWords": String(opening.prefix(prompt.maxExcerptCharacters))]
        let instruction = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        let request = LLMRequest(feature: .projectGroupSuggestion, system: prompt.system, instruction: instruction, schemaName: prompt.schemaName,
                                 schema: prompt.schema, maxOutputTokens: prompt.maxOutputTokens, timeout: .seconds(prompt.timeoutSeconds), tag: "project-group-suggestion")
        let result = try await ClipListenThrough.send(request, runner: runner, connector: connector, model: model)
        guard let name = result.object[ai: "group"].aiString?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
              name.count <= prompt.maxGroupCharacters, name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return name
    }
}
