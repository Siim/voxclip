import Foundation

enum AgentThreadWire {
    static let maxTurns = 200
    static let maxKeptCheckpoints = 30
    static let maxBytes = 2 * 1024 * 1024

    static func size(_ thread: AgentThread) throws -> Int {
        let encoder = ProjectJSON.encoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(thread).count
    }

    /// `agentFields`: a v10 project (ADR-R60, ADR-R61), whose change rows may name their clip and previous label, carry
    /// versions (#114) and the creator's `decidedAt` stamp (#113), whose aims may name a picture mark, whose turns may be
    /// queued (#112), and whose Open Context Demo links may carry an address and time range.
    static func validate(_ raw: JSONValue?, agentFields: Bool) throws {
        func fields(_ value: JSONValue?, _ required: String, _ optional: String = "") throws -> [String: JSONValue] {
            try ProjectValidation.object(value, required: required, optional: optional, at: "agentThread")
        }
        func patch(_ value: JSONValue?) throws {
            for item in try ProjectValidation.array(value, at: "agentThread/patch") {
                _ = try fields(item, "path before after", "beforeMissing afterMissing beforeIndex afterIndex previousId nextId")
            }
        }
        let thread = try fields(raw, "id mode turns")
        for item in try ProjectValidation.array(thread["turns"], at: "agentThread/turns") {
            let turn = try fields(item, "id kind createdAt request connector model summary steps state changes offers events", "revisionOf check wasKept links proposedClips completedAt")
            if !agentFields, turn["state"] == .string(AgentTurn.State.queued.rawValue) { try ProjectValidation.fail("queued chat turns need schema version 10", at: "agentThread") }
            if let clips = turn["proposedClips"], clips != .null {
                for clip in try ProjectValidation.array(clips) { _ = try fields(clip, "id number title", "wasKept") }
            }
            let request = try fields(turn["request"], "text context", "aim skill styleKit")
            if let aim = request["aim"] {
                let aim = try fields(aim, "kind", "clipId seconds start end recordingKey wordIds turnId changeId" + (agentFields ? " shape sourceSeconds" : ""))
                if !agentFields, aim["kind"] == .string(AgentAim.Kind.mark.rawValue) { try ProjectValidation.fail("picture marks need schema version 10", at: "agentThread") }
                if let shape = aim["shape"] {
                    let shape = try fields(shape, "kind", "x y w h x1 y1 x2 y2 points")
                    if let points = shape["points"] {
                        for point in try ProjectValidation.array(points) { _ = try fields(point, "x y") }
                    }
                }
            }
            if let skill = request["skill"] { _ = try fields(skill, "name text") }
            if let kit = request["styleKit"] { _ = try StyleKit.read(JSONEncoder().encode(kit)) }
            for context in try ProjectValidation.array(request["context"]) {
                _ = try fields(context, "kind", "clipId part sourceKey startWordId endWordId line panel itemId itemKind startSeconds endSeconds")
            }
            for step in try ProjectValidation.array(turn["steps"]) { _ = try fields(step, "tool ok digest ms") }
            if let links = turn["links"] {
                for link in try ProjectValidation.array(links) {
                    let entry = try fields(link, "panel label", "target" + (agentFields ? " url start end source" : ""))
                    // An explicit null is not an absent field: decoding would drop it and the next save lose it in silence.
                    if ["url", "start", "end", "source"].contains(where: { entry[$0] == .null }) {
                        try ProjectValidation.fail("A link field is null", at: "agentThread/links")
                    }
                }
            }
            for item in try ProjectValidation.array(turn["changes"]) {
                let change = try fields(item, "id label undoName state patch",
                                        "check review version" + (agentFields ? " previousLabel clipId alternates chosenAlternate decidedAt" : ""))
                try patch(change["patch"])
                if let alternates = change["alternates"] {
                    for alt in try ProjectValidation.array(alternates, at: "agentThread/alternates") {
                        let entry = try fields(alt, "id label patch", "check offerId")
                        try patch(entry["patch"])
                    }
                }
            }
            for item in try ProjectValidation.array(turn["offers"]) {
                let offer = try fields(item, "id kind label quoteUSD state", "assetId target brief words" + (agentFields ? " musicShape" : ""))
                if let shape = offer["musicShape"], shape != .null { try ClipPlanMusicShape.validateWire(shape) }
            }
            if let check = turn["check"], check != .null { _ = try fields(check, "ok lines") }
            for item in try ProjectValidation.array(turn["events"]) {
                let event = try fields(item, "kind undoName target at", "patch")
                if let value = event["patch"], value != .null { try patch(value) }
            }
        }
    }

    static func validate(_ thread: AgentThread) throws {
        func require(_ valid: Bool, _ reason: String) throws {
            if !valid { try ProjectValidation.fail(reason, at: "agentThread") }
        }
        func ids(_ values: [String]) -> Bool { !values.contains("") && Set(values).count == values.count }
        try require(!thread.id.isEmpty && thread.turns.count <= maxTurns && ids(thread.turns.map(\.id)), "Invalid thread id or turns")
        for turn in thread.turns {
            try require(turn.summary.unicodeScalars.count <= 600 && turn.steps.count <= 24 && turn.steps.allSatisfy { $0.ms >= 0 }, "Invalid summary or steps")
            if let links = turn.links { try require((1...24).contains(links.count) && links.allSatisfy(\.isValid), "Invalid links") }
            if let clips = turn.proposedClips {
                try require(ids(clips.map(\.id)) && clips.allSatisfy { $0.number > 0 }, "Invalid proposed clip references")
            }
            try require(ids(turn.changes.map(\.id)) && ids(turn.offers.map(\.id)), "Invalid change or offer id")
            try require(turn.changes.allSatisfy { $0.reviewVersion > 0 && $0.check.map(AgentChange.isValidCheck) != false },
                        "Invalid change review metadata")
            let offerIDs = Set(turn.offers.map(\.id))
            for change in turn.changes {
                guard let alternates = change.alternates else {
                    try require(change.chosenAlternate == nil, "Invalid change alternates")
                    continue
                }
                let expectedIDs = alternates.count == 2 ? ["A", "B"] : ["A", "B", "C"]
                try require((2...3).contains(alternates.count) &&
                            alternates.map(\.id) == expectedIDs &&
                            change.chosenAlternate.map(expectedIDs.contains) == true &&
                            alternates.allSatisfy { !$0.label.isEmpty && $0.check.map(AgentChange.isValidCheck) != false },
                            "Invalid change alternates")
                for alt in alternates {
                    // Free versions must carry a non-empty patch; paid versions (#129) reference an offer on this turn and may
                    // keep an empty patch until bought and bound.
                    if let offerId = alt.offerId {
                        try require(!offerId.isEmpty && offerIDs.contains(offerId), "Invalid alternate offerId")
                    } else {
                        try require(!alt.patch.isEmpty, "Invalid alternate checkpoint patch")
                    }
                    try require(Set(alt.patch.map(\.path)).count == alt.patch.count &&
                                alt.patch.allSatisfy(AgentPatchPath.isValid), "Invalid alternate checkpoint patch")
                }
            }
            try require(turn.request.context.allSatisfy { context in
                (context.part ?? 1) > 0 && (context.line ?? 1) > 0 &&
                context.itemId.map { !$0.isEmpty } != false &&
                context.itemKind.map { !$0.isEmpty } != false &&
                ((context.startSeconds == nil && context.endSeconds == nil) ||
                 context.startSeconds.flatMap { start in context.endSeconds.map { end in start.isFinite && end.isFinite && start >= 0 && end > start } } == true)
            }, "Invalid context")
            try require(turn.offers.allSatisfy { offer in
                offer.quoteUSD.range(of: #"\A[0-9]+\.[0-9]{2}\z"#, options: .regularExpression) != nil &&
                (offer.musicShape?.isValid ?? true)
            }, "Invalid offer quote")
            for patch in turn.changes.map(\.patch) + turn.events.compactMap(\.patch) {
                try require(Set(patch.map(\.path)).count == patch.count && patch.allSatisfy(AgentPatchPath.isValid), "Invalid checkpoint patch")
            }
            try require(turn.events.allSatisfy { $0.kind == .hand || $0.patch == nil }, "Only hand events may store patches")
        }
        let bytes = try size(thread)
        try require(bytes <= maxBytes, "Thread exceeds the 2 MiB limit")
    }
}
