import Foundation

extension HarnessTool {
    package static func agentDefinitions(shared: SharedResources, scenes: Bool = false) throws -> [JSONValue] {
        let data = try Data(contentsOf: shared.root.appendingPathComponent("schemas/agent-tools.schema.json"))
        let definitions = try JSONDecoder().decode(JSONValue.self, from: data)[ai: "$defs"]
        let shape = try alternateText("alternateShape", shared: shared)
        let paid = AgentPaidVersions.generationEnabled ? try alternateText("paidAlternates", shared: shared) : nil
        // The scene and music tools follow the harness tools only while the scene switch is on (scene plan package 5).
        return try allCases.map { tool in
            let name = tool.rawValue
            guard let schema = definitions[ai: name].aiObject else { return try tool.definition(shared: shared) }
            var definition: [String: JSONValue] = ["name": .string(name), "inputSchema": withoutRepeatedAlternates(.object(schema), shape: shape, paid: paid)]
            if tool == .proposeTimeline {
                let fonts = try ClipAutopilotFonts.load(shared: shared).keys.map { "\($0.family) (\($0.weight))" }.sorted()
                definition["description"] = .string(
                    "A blur requires a known normalized source box; soundEffect queries whoosh, pop and ding use bundled sounds. Supported bundled caption fonts (family and weight): " + fonts.joined(separator: ", ")
                )
            }
            return .object(definition)
        } + (scenes ? SceneTool.definitions(shared: shared) : [])
    }

    /// The wording that stands in for an alternate's schema in what the model reads. It names every key a version can't
    /// carry, and lives with the prompt text both platforms share (#114 D1).
    package static func alternateShape(shared: SharedResources) throws -> String {
        try alternateText("alternateShape", shared: shared)
    }

    private static func alternateText(_ key: String, shared: SharedResources) throws -> String {
        let data = try Data(contentsOf: shared.root.appendingPathComponent("prompts/agent-chat.json"))
        guard let text = try JSONDecoder().decode(JSONValue.self, from: data)[ai: "request"][ai: key].aiString else {
            throw HarnessError.invalid("The agent chat prompt has no alternate shape.")
        }
        return text
    }

    /// An alternate is a whole timeline, so the schema file repeats the timeline inside every `alternates` list and doubles
    /// the tool list in every chat prompt; a 32K local model then has no room left. What the model reads names that shape
    /// once. Dispatch still checks every alternate in full. `paid` replaces the free-only wording of the list while paid
    /// versions can be offered.
    private static func withoutRepeatedAlternates(_ value: JSONValue, shape: String, paid: String?) -> JSONValue {
        switch value {
        case .object(var object):
            for (key, child) in object { object[key] = withoutRepeatedAlternates(child, shape: shape, paid: paid) }
            if case .object(var properties)? = object["properties"], case .object(var alternates)? = properties["alternates"],
               alternates["items"] != nil {
                alternates["items"] = .object(["type": .string("object"), "description": .string(shape)])
                if let paid { alternates["description"] = .string(paid) }
                properties["alternates"] = .object(alternates)
                object["properties"] = .object(properties)
            }
            return .object(object)
        case .array(let items):
            return .array(items.map { withoutRepeatedAlternates($0, shape: shape, paid: paid) })
        default:
            return value
        }
    }

    /// The agent definitions as MCP tools. An MCP input schema must be one root object: Claude Code drops a server's whole
    /// tool list when one schema's root is a bare `oneOf`. A root `oneOf` becomes one object holding every branch's
    /// properties; each call is still validated against the full schema when it is dispatched.
    package static func mcpDefinitions(shared: SharedResources, scenes: Bool = false) throws -> [JSONValue] {
        try agentDefinitions(shared: shared, scenes: scenes).map { definition in
            guard case .object(var tool) = definition, case .object(let schema) = tool["inputSchema"], schema["type"] == nil,
                  case .array(let branches) = schema["oneOf"] else { return definition }
            var properties: [String: JSONValue] = [:]
            for case .object(let branch) in branches {
                guard case .object(let fields) = branch["properties"] else { continue }
                properties.merge(fields) { first, _ in first }
            }
            tool["inputSchema"] = .object(["type": .string("object"), "additionalProperties": .bool(false),
                                           "properties": .object(properties)])
            return .object(tool)
        }
    }

    package func definition(shared: SharedResources) throws -> JSONValue {
        let description: String
        let schema: JSONValue
        func object(_ properties: [String: JSONValue], required: [String] = []) -> JSONValue {
            .object(["type": .string("object"), "additionalProperties": .bool(false), "properties": .object(properties),
                     "required": .array(required.map(JSONValue.string))])
        }
        switch self {
        case .readTranscript:
            description = "Read corrected transcript words with recording labels, project-clock times and zero-based item indices."
            schema = object(["offset": .object(["type": .string("integer"), "minimum": .number(0)]),
                             "limit": .object(["type": .string("integer"), "minimum": .number(1), "maximum": .number(500)]),
                             "recordingKey": .object(["type": .string("string"), "description": .string("Preview indices for a companion with a cached local transcript before proposing useRecording.")])])
        case .readClips:
            description = "List clips with kind, ordered parts, recordings, inclusive transcript indices and source spans."
            schema = object([:])
        case .readTakes:
            description = "Read matched beats, aligned spans, delivery signals and solo runs across spoken recordings."
            schema = object([:])
        case .readDecisions:
            description = "Read the clip's saved title context, framing, cover, captions, effects and music choices."
            schema = object(["clipId": .object(["type": .string("string")])], required: ["clipId"])
        case .readFrames:
            description = "Decode one to four JPEG frames at project seconds: unedited source thumbnails, or with picture finished and a clipId, the clip as its export draws it (crop, look, captions, titles, stickers, B-roll), also with a proposal before anyone keeps it."
            schema = object(["times": .object(["type": .string("array"), "minItems": .number(1), "maxItems": .number(4),
                                               "items": .object(["type": .string("number"), "minimum": .number(0)])]),
                             "picture": .object(["type": .string("string"), "enum": .array([.string("source"), .string("finished")]),
                                                 "description": .string("source (the default): the recording as filmed. finished: the clip's finished frames.")]),
                             "clipId": .object(["type": .string("string"), "description": .string("With picture finished, the clip to draw; it may be left out for a proposal of one clip.")]),
                             "proposal": .object(["type": .string("string"), "description": .string("With picture finished, a proposal nobody has kept yet: a change id from this turn's propose_timeline, or on the command line the staged proposal's id (id#index for one of several timelines on one clip).")])],
                            required: ["times"])
        case .proposeTimeline:
            description = "Stage one timeline, or up to six in timelines, for individual Keep or Undo. Use newClip and ordered parts to make a story. A blur requires a known normalized source box; soundEffect queries whoosh, pop and ding use bundled sounds. Never sends, spends or captures consent."
            func load(_ file: String) throws -> JSONValue {
                try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: shared.root.appendingPathComponent("schemas/" + file)))
            }
            var timeline = try load("harness-timeline.schema.json")
            if case .object(var effect) = try load("clip-plan-effect.schema.json"),
               case .object(var effectProperties) = effect["properties"],
               case .object(var template) = try load("motion-template.schema.json"), case .object(var root) = timeline,
               case .object(var properties) = root["properties"], case .object(var effects) = properties["effects"],
               case .object(let items) = effects["items"], items["$ref"] == .string("clip-plan-effect.schema.json") {
                effect["$id"] = nil
                effect["$schema"] = nil
                template["$id"] = nil
                template["$schema"] = nil
                effectProperties["template"] = .object(template)
                effect["properties"] = .object(effectProperties)
                effects["items"] = .object(effect)
                properties["effects"] = .object(effects)
                root["properties"] = .object(properties)
                timeline = .object(root)
            } else { throw HarnessError.invalid("The harness timeline schema is missing or invalid.") }
            guard case .object(var single) = timeline, case .object(var properties) = single["properties"] else {
                throw HarnessError.invalid("The harness timeline schema is missing or invalid.")
            }
            single["$schema"] = nil; single["$id"] = nil
            let series: JSONValue = .object(["type": .string("array"), "minItems": .number(1), "maxItems": .number(6), "items": .object(single)])
            let batch = object(["timelines": series], required: ["timelines"])
            properties["timelines"] = series
            schema = .object(["type": .string("object"), "properties": .object(properties), "oneOf": .array([.object(single), batch])])
        default: throw HarnessError.invalid("Unknown tool or invalid call.")
        }
        return .object(["name": .string(rawValue), "description": .string(description), "inputSchema": schema,
                        "annotations": .object(["readOnlyHint": .bool(self != .proposeTimeline), "destructiveHint": .bool(false),
                                                 "openWorldHint": .bool(false)])])
    }
}
