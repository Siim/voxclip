import Foundation
import Testing
@testable import VoxClipCore

/// The planner's look (looks spec 2026-11-28, sections 9.1–9.5): prompt version 15 lists the visible looks of
/// shared/looks/clip-looks.json, the reply's look, amount, fix and alternatives are checked against it, and plan version 5
/// keeps them. Shared vectors: shared/fixtures/autopilot/plan-look-cases.json, replayed by C# ClipAutopilotLookTests.
@Suite struct ClipAutopilotLookTests {
    static func fixture() throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/autopilot/plan-look-cases.json"))
    }

    static func context(frames: JSONValue) throws -> ClipAutopilotContext {
        let shared = try ClipAutopilotTests.shared()
        let words = [TimedWord(id: "w0", text: "Hello.", kind: .word, start: 0, end: 0.5)]
        var sent: ClipAutopilotFrames?
        if frames != .null {
            let sheet = try frames.aiArray.enumerated().map { index, light in
                let measured: FrameLight? = light == .null ? nil : try JSONDecoder().decode(FrameLight.self, from: JSONEncoder().encode(light))
                return FrameSheetFrame(index: index + 1, observation: FrameObservation(time: Double(index), light: measured), jpeg: Data(),
                                       width: 320, height: 180)
            }
            sent = ClipAutopilotFrames(summary: "", images: [], blur: [], cover: [], frames: sheet, estimatedImageTokens: 0)
        }
        return ClipAutopilotContext(words: words, scope: 0...0, styleIDs: ["vox-bold"], fonts: [:], prompt: try ClipAutopilotPrompt(shared: shared),
                                    frames: sent)
    }

    @Test func thePromptListsExactlyTheVisibleLooks() throws {
        let shared = try ClipAutopilotTests.shared()
        let prompt = try ClipAutopilotPrompt(shared: shared)
        let library = try ClipLookLibrary.load(shared: shared)
        #expect(prompt.promptVersion == 23)
        #expect(prompt.looks.map(\.rawValue) == library.visible.map(\.id))
        let document = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data(ClipAutopilotPrompt.path))
        #expect(document[ai: "schemaVersion"].aiInt == 3)
        for (item, look) in zip(document[ai: "looks"].aiArray, library.visible) {
            let line = try #require(item[ai: "line"].aiString)
            // The line is the look's own data, so the label/ID rule and the planner amount reach Claude as the pickers have them.
            #expect(line.hasPrefix("\(look.id): \(look.label) (") && line.contains(look.line) && line.hasSuffix("Start at \(look.plannerAmount)."))
            #expect(prompt.system.contains("\n- \(line)"), "\(look.id)")
        }
        #expect(!prompt.system.contains("Use the frames' light notes") && !prompt.system.contains("You cannot see the footage"))
        #expect(prompt.system.contains("Never choose or describe a look by skin colour."))
        let required = Set(prompt.schema[ai: "required"].aiArray.compactMap(\.aiString))
        #expect(required.isSuperset(of: ["look", "lookAmount", "lookFix", "lookAlternatives", "lookReason"]))
    }

    @Test func aPromptWhoseLooksAreNotTheLibrarysRefusesToLoad() throws {
        let data = try FixtureLoader.data(ClipAutopilotPrompt.path)
        guard case .object(let root) = try JSONDecoder().decode(JSONValue.self, from: data) else { Issue.record("not an object"); return }
        let library = try ClipLookLibrary.load(shared: try ClipAutopilotTests.shared())
        #expect(throws: Never.self) { try ClipAutopilotPrompt(document: .object(root), sha256: "", looks: library) }
        var broken = root
        broken["looks"] = .array(root["looks"]!.aiArray.filter { $0[ai: "id"].aiString != "softSkin" })
        #expect(throws: VoxClipError.sharedResourcesMissing) { try ClipAutopilotPrompt(document: .object(broken), sha256: "", looks: library) }
        broken["looks"] = .array(root["looks"]!.aiArray + [.object(["id": .string("neonDream"), "line": .string("neonDream: Neon")])])
        #expect(throws: VoxClipError.sharedResourcesMissing) { try ClipAutopilotPrompt(document: .object(broken), sha256: "", looks: library) }
        broken = root
        broken["schemaVersion"] = .number(2)
        #expect(throws: VoxClipError.sharedResourcesMissing) { try ClipAutopilotPrompt(document: .object(broken), sha256: "", looks: library) }
    }

    @Test func theReplysLookReplays() throws {
        let fixture = try Self.fixture()
        let library = try ClipLookLibrary.load(shared: try ClipAutopilotTests.shared())
        #expect(fixture[ai: "sources"][ai: "shared/looks/clip-looks.json"].aiString
                == (try VoiceLabLLMChecks.readPrompt(try ClipAutopilotTests.shared(), ClipLookLibrary.path)).sha256)
        #expect(fixture[ai: "dimFaceLooks"].aiArray.compactMap(\.aiString) == ClipAutopilotValidator.dimFaceLooks.map(\.rawValue))
        #expect(fixture[ai: "dimFaceReplacement"].aiString == ClipAutopilotValidator.dimFaceReplacement.rawValue)
        let cases = fixture[ai: "cases"].aiArray
        #expect(cases.count == 23)
        for item in cases {
            let id = item[ai: "id"].aiString ?? ""
            var log = ClipAutopilotValidator.Log()
            let look = ClipAutopilotValidator.look(item[ai: "reply"], context: try Self.context(frames: item[ai: "frames"]), log: &log)
            let expect = item[ai: "expect"][ai: "look"]
            #expect(look.id.rawValue == expect[ai: "id"].aiString && look.amount == expect[ai: "amount"].aiInt, "\(id): \(look)")
            #expect(look.fix == expect[ai: "fix"].aiBool && look.reason == expect[ai: "reason"].aiString, "\(id): \(look)")
            #expect(look.alternatives.map(\.rawValue) == expect[ai: "alternatives"].aiArray.compactMap(\.aiString), "\(id): \(look)")
            #expect(library.look(look.id.rawValue) != nil, "\(id)")
            #expect(ClipAutopilotTests.repairs(log.repairs) == ClipAutopilotTests.expected(item[ai: "expect"][ai: "repairs"]), "\(id)")
        }
    }

    /// A series shares one look and amount, the Fix per clip (looks spec §9.2): every `seriesCases` case, each clip a checked
    /// plan with the case's score and look, the clip's index in its start word.
    @Test func aSeriesSharesOneLookAndAmount() throws {
        let fixture = try Self.fixture()
        let library = try ClipLookLibrary.load(shared: try ClipAutopilotTests.shared())
        let base = try #require(ClipAutopilotValidator.plan(try ClipAutopilotV2Tests.vector("corrections")[ai: "reply"],
                                                            context: try ClipAutopilotV2Tests.context(scope: 0...29)))
        func look(_ value: JSONValue) -> ClipAutopilotPlan.Look {
            .init(id: .init(rawValue: value[ai: "id"].aiString ?? ""), amount: value[ai: "amount"].aiInt ?? 0, fix: value[ai: "fix"].aiBool ?? false,
                  alternatives: value[ai: "alternatives"].aiArray.compactMap(\.aiString).map(ClipAutopilotPlan.LookPresetID.init(rawValue:)),
                  reason: value[ai: "reason"].aiString ?? "")
        }
        let cases = fixture[ai: "seriesCases"].aiArray
        #expect(cases.count == 6)
        for item in cases {
            let id = item[ai: "id"].aiString ?? ""
            let clips = item[ai: "clips"].aiArray
            let plans: [ClipAutopilotPlan?] = clips.enumerated().map { index, clip in
                guard clip != .null else { return nil }
                var plan = base
                plan.startWord = index * 10; plan.endWord = index * 10 + 9
                plan.score = clip[ai: "score"].aiInt ?? 0; plan.verdict = .post; plan.repairs = []
                plan.look = look(clip[ai: "look"])
                return plan
            }
            let failures = Dictionary(uniqueKeysWithValues: plans.indices.filter { plans[$0] == nil }.map { ($0, "the plan failed: timeout") })
            let dimFaces = Set(clips.indices.filter { clips[$0][ai: "dimFace"].aiBool == true })
            let series = ClipAutopilotValidator.series(plans, moments: [], failures: failures, repairs: [],
                                                       oneLook: item[ai: "oneSeries"].aiBool == true ? library : nil, dimFaces: dimFaces)
            let expected = item[ai: "expect"][ai: "plans"].aiArray
            #expect(series.plans.map { $0.startWord / 10 } == expected.compactMap { $0[ai: "clip"].aiInt }, "\(id)")
            for (plan, want) in zip(series.plans, expected) {
                #expect(plan.look == look(want[ai: "look"]), "\(id) clip \(plan.startWord / 10): \(plan.look)")
                #expect(ClipAutopilotTests.repairs(plan.repairs) == ClipAutopilotTests.expected(want[ai: "repairs"]), "\(id) clip \(plan.startWord / 10)")
            }
        }
    }

    /// The series' repair lines name what the clip now has, as the look's other repairs do.
    @Test func aClipTheSeriesChangesSaysSo() throws {
        let library = try ClipLookLibrary.load(shared: try ClipAutopilotTests.shared())
        var base = try #require(ClipAutopilotValidator.plan(try ClipAutopilotV2Tests.vector("corrections")[ai: "reply"],
                                                            context: try ClipAutopilotV2Tests.context(scope: 0...29)))
        base.verdict = .post; base.repairs = []
        func plan(_ start: Int, _ score: Int, _ look: ClipAutopilotPlan.Look) -> ClipAutopilotPlan {
            var plan = base; plan.startWord = start; plan.endWord = start + 9; plan.score = score; plan.look = look
            return plan
        }
        let series = ClipAutopilotValidator.series([
            plan(0, 9, .init(id: "moody", amount: 65, reason: "Night")), plan(10, 8, .init(id: "warmPrint", amount: 85, reason: "Film")),
            plan(20, 7, .init(id: "moody", amount: 60, reason: "Rain")), plan(30, 6, .init(id: "warm", reason: "Candles")),
        ], moments: [], failures: [:], repairs: [], oneLook: library, dimFaces: [3])
        #expect(series.plans.map(\.repairs) == [[], [.init(field: "look", action: .repaired, detail: "the series shares one look; Moody at 65")],
                                                [.init(field: "lookAmount", action: .repaired, detail: "the series shares one amount; 65")],
                                                [.init(field: "look", action: .repaired, detail: "the series' Moody darkens a dim face; Soft Skin")]])
    }

    /// Plan version 5 keeps the look's amount, Fix and alternatives; a version 4 plan reads with the whole look, no Fix and no
    /// alternatives, and its four look IDs are looks of the library.
    @Test func aVersionFourPlanReadsWithTheWholeLook() throws {
        #expect(ClipAutopilotPlan.currentVersion == 5 && ClipAutopilotPlan.readableVersions == 1...5)
        let old = try JSONDecoder().decode(ClipAutopilotPlan.Look.self, from: Data(#"{"id":"warm","reason":"Friendly"}"#.utf8))
        #expect(old == ClipAutopilotPlan.Look(id: .warm, reason: "Friendly") && old.amount == 100 && !old.fix && old.alternatives.isEmpty)
        let library = try ClipLookLibrary.load(shared: try ClipAutopilotTests.shared())
        for id in ClipLook.allCases { #expect(library.look(ClipAutopilotPlan.LookPresetID(id).rawValue)?.base == id) }
        let new = ClipAutopilotPlan.Look(id: "warmPrint", amount: 70, fix: true, alternatives: ["goldenHour"], reason: "Memories")
        let encoded = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(new))
        #expect(encoded == .object(["id": .string("warmPrint"), "amount": .number(70), "fix": .bool(true),
                                    "alternatives": .array([.string("goldenHour")]), "reason": .string("Memories")]))
        #expect(try JSONDecoder().decode(ClipAutopilotPlan.Look.self, from: JSONEncoder().encode(new)) == new)
        // The whole look with no Fix writes only what version 4 wrote.
        #expect(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(old)) == .object(["id": .string("warm"), "reason": .string("Friendly")]))
    }
}
