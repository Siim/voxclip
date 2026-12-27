import Foundation

struct AgentChatPrompt {
    let system: String
    let schemaName: String
    let schema: JSONValue
    let headings: [String: JSONValue]
    let tools: String
    let harnessSystem: String
    let harnessSchema: JSONValue
    /// 14, or 15 while the scene tools are on (`AgentScenes`).
    let version: Int
    private let pendingHeading: String

    init(shared: SharedResources, scenes: Bool = false) throws {
        let data = try Data(contentsOf: shared.root.appendingPathComponent("prompts/agent-chat.json"))
        let prompt = try JSONDecoder().decode(JSONValue.self, from: data)
        guard prompt[ai: "promptVersion"].aiInt == 14, let mark = prompt[ai: "mark"].aiString,
              let system = prompt[ai: "system"].aiString, let headings = prompt[ai: "request"].aiObject,
              let schemaName = prompt[ai: "output"][ai: "name"].aiString else {
            throw LLMError.invalidOutput(reason: "The agent chat prompt is missing or invalid.")
        }
        var text = system + "\n\n" + mark
        if scenes {
            // Scene plan package 5: two sentences say when to ask for the guide; the prompt is version 15 only then.
            guard prompt[ai: "scenes"][ai: "promptVersion"].aiInt == 15, let rule = prompt[ai: "scenes"][ai: "system"].aiString else {
                throw LLMError.invalidOutput(reason: "The agent chat prompt is missing or invalid.")
            }
            text += "\n\n" + rule
        }
        self.system = text; self.headings = headings; self.schemaName = schemaName
        version = scenes ? 15 : 14
        harnessSystem = self.system + "\n\n" + (prompt[ai: "harnessSession"][ai: "system"].aiString ?? "")
        pendingHeading = prompt[ai: "harnessSession"][ai: "pending"].aiString ?? "Pending turn (data)"
        let wire = prompt[ai: "output"][ai: "schema"]
        guard var schema = wire.aiObject, var properties = schema["properties"]?.aiObject,
              var calls = properties["calls"]?.aiObject, var items = calls["items"]?.aiObject,
              var fields = items["properties"]?.aiObject else { throw LLMError.invalidOutput(reason: "Invalid agent_step schema.") }
        fields["args"] = .object(["type": .string("object"), "additionalProperties": .bool(false),
                                  "required": .array([.string("json")]),
                                  "properties": .object(["json": .object(["type": .string("string")])])])
        items["properties"] = .object(fields)
        calls["items"] = .object(items)
        properties["calls"] = .object(calls)
        schema["properties"] = .object(properties)
        self.schema = CanonicalResponseParser.strictSchema(.object(schema))
        properties["calls"] = nil
        schema["properties"] = .object(properties)
        schema["required"] = .array((schema["required"]?.aiArray ?? []).filter { $0 != .string("calls") })
        harnessSchema = CanonicalResponseParser.strictSchema(.object(schema))
        tools = Self.text(.array(try HarnessTool.agentDefinitions(shared: shared, scenes: scenes)))
    }

    func harnessInstruction(turn: AgentTurn, thread: [JSONValue], aim: JSONValue, steering: [JSONValue],
                            reviewLevel: AgentReviewLevel, claude: Bool, recordingNotes: String = "", projectKit: StyleKit? = nil,
                            learnings: JSONValue? = nil) -> String {
        var sections = [(headings["thread"]?.aiString ?? "Thread", Self.text(.array(thread))),
                        (headings["message"]?.aiString ?? "Message", Self.text(Self.messageData(turn.request, projectKit: projectKit))),
                        (headings["aim"]?.aiString ?? "Aim", Self.text(aim) + recordingNotes)]
        if !turn.changes.isEmpty {
            let pending = JSONValue.object(["id": .string(turn.id), "summary": .string(turn.summary),
                "changes": .array(turn.changes.map { .object(["id": .string($0.id), "label": .string($0.label)]) })])
            sections.append((pendingHeading, Self.text(pending)))
        }
        if !steering.isEmpty { sections.append((headings["steer"]?.aiString ?? "Steer", Self.text(.array(steering)))) }
        if let learnings, let heading = headings["learnings"]?.aiString { sections.append((heading, Self.text(learnings))) }
        return (sections.map { "\($0.0)\n\($0.1)" } + reviewGuidance(reviewLevel, claude: claude)).joined(separator: "\n\n")
    }

    func instruction(digest: JSONValue, thread: [JSONValue], message: AgentTurn.Request, aim: JSONValue, results: [JSONValue],
                     steering: [JSONValue], feedback: String?, reviewLevel: AgentReviewLevel, claude: Bool, recordingNotes: String,
                     learnings: JSONValue? = nil) -> String {
        let sections = [("tools", tools), ("project", Self.text(digest)), ("thread", Self.text(.array(thread))),
                        ("message", Self.text(Self.messageData(message))), ("aim", Self.text(aim) + recordingNotes), ("results", Self.text(.array(results)))]
        var blocks = sections.map { key, value in "\(headings[key]?.aiString ?? key)\n\(value)" }
        blocks.append(contentsOf: reviewGuidance(reviewLevel, claude: claude))
        if let learnings, let heading = headings["learnings"]?.aiString { blocks.append("\(heading)\n\(Self.text(learnings))") }
        if let strictArgs = headings["strictArgs"]?.aiString { blocks.append(strictArgs) }
        if !steering.isEmpty { blocks.append("\(headings["steer"]?.aiString ?? "Steer:")\n\(Self.text(.array(steering)))") }
        if let feedback { blocks.append(feedback) }
        return blocks.joined(separator: "\n\n")
    }

    private static func messageData(_ message: AgentTurn.Request, projectKit: StyleKit? = nil) -> JSONValue {
        var kit = message.styleKit ?? projectKit
        if let templates = kit?.effectTemplates?.filter({ Self.text($0.value).utf8.count <= 2_048 }) {
            kit?.effectTemplates = templates.isEmpty ? nil : templates
        }
        if let candidate = kit, (try? candidate.validate()) == nil { kit = nil }
        // The skill recipe travels here as data, like the style kit, never as prompt prose (ADR-R57). The aim is in its own
        // section; a message carries one only when a steer moved the run's aim off the message's own mark (#114 J3).
        return Self.json(AgentTurn.Request(text: message.text, context: message.context, aim: message.aim, skill: message.skill, styleKit: kit))
    }

    private func reviewGuidance(_ reviewLevel: AgentReviewLevel, claude: Bool) -> [String] {
        let level = claude ? AgentReviewLevel.less : reviewLevel
        let rule = AgentPaidVersions.generationEnabled ? "paidReviewRule" : "reviewRule"
        let keys = [rule, "review\(level.rawValue.capitalized)"] + (claude ? ["reviewClaude"] : [])
        return keys.compactMap { headings[$0]?.aiString }
    }

    static func text(_ value: JSONValue) -> String {
        (try? String(decoding: value.aiEncoded(), as: UTF8.self)) ?? "null"
    }

    static func json(_ value: some Encodable) -> JSONValue { (try? HarnessTools.json(value)) ?? .null }
}

struct AgentChatReply {
    struct Call: Decodable { let tool: String; let args: JSONValue }
    let say: String
    let calls: [Call]
    let done: Bool
    let question: AgentChatSession.Question?
    let next: [String]
    /// The raw `learn` offer; `AgentLearning.offer` validates it and drops anything invalid without failing the turn.
    let learn: JSONValue?

    init(_ raw: RawCompletion, harness: Bool = false) throws {
        let error = LLMError.invalidOutput(reason: "Expected an agent_step with say, calls and done, and valid optional question and next fields.")
        guard raw.stop == .complete else { throw error }
        let root = try raw.object ?? CanonicalResponseParser.extract(raw.text ?? "")
        guard let fields = root.aiObject, Set(fields.keys).isSubset(of: harness ? ["say", "done", "question", "next", "learn"] : ["say", "calls", "done", "question", "next", "learn"]),
              !StrictJSON.nests(root, deeperThan: StrictJSON.maxDepth),
              let say = fields["say"]?.aiString, say.unicodeScalars.count <= 600,
              case .array(let calls) = harness ? .array([]) : fields["calls"], calls.count <= 6,
              let done = fields["done"]?.aiBool else { throw error }
        self.say = say; self.done = done
        self.calls = try calls.map { call in
            guard let fields = call.aiObject, Set(fields.keys) == ["tool", "args"],
                  let tool = fields["tool"]?.aiString, let args = fields["args"]?.aiObject else { throw error }
            if Set(args.keys) == ["json"], let text = args["json"]?.aiString {
                guard let value = StrictJSON.parse(text), value.aiObject != nil else { throw error }
                return Call(tool: tool, args: value)
            }
            return Call(tool: tool, args: .object(args))
        }
        if let question = fields["question"], question != .null {
            guard let fields = question.aiObject, Set(fields.keys) == ["text", "answers"],
                  let text = fields["text"]?.aiString, case .array(let answers) = fields["answers"],
                  answers.count >= 2, answers.allSatisfy({ $0.aiString != nil }) else { throw error }
            self.question = .init(text: text, answers: answers.compactMap(\.aiString))
        } else { question = nil }
        if let next = fields["next"] {
            guard case .array(let items) = next, items.count <= 2, items.allSatisfy({ $0.aiString != nil }) else { throw error }
            self.next = items.compactMap(\.aiString)
        } else { next = [] }
        learn = fields["learn"].flatMap { $0 == .null ? nil : $0 }
    }
}

extension AgentChatPrompt {
    /// The summary a turn that asks is saved with: what Claude said, then the question unless it already says it, within the
    /// saved 600-character summary, so a reloaded transcript and the next request's history hold the real question
    /// (#114 V1).
    static func questionSummary(say: String, question: String) -> String {
        let said = say.trimmingCharacters(in: .whitespacesAndNewlines)
        let asked = question.trimmingCharacters(in: .whitespacesAndNewlines)
        if said.isEmpty || said.contains(asked) { return said.isEmpty ? asked : said }
        let room = 600 - asked.unicodeScalars.count - 1
        guard room > 0 else { return asked }
        let lead = String(String.UnicodeScalarView(said.unicodeScalars.prefix(room)))
        return "\(lead) \(asked)"
    }
}
