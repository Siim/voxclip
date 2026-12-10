import Foundation
import Testing
@testable import VoxClipCore

/// The "Make it postable" planner (ai.md §16): the prompt file, the indexed transcript, the validator's repairs, the
/// operation mapping and pricing. Shared vectors: shared/fixtures/autopilot/plan-validation-cases.json. No send leaves
/// the process: every connector here is a stub.
@Suite struct ClipAutopilotTests {
    @Test(arguments: ["timeout", "refusal", "dropped", "blank", "metered", "pass"])
    func listenThroughOutcomes(_ scenario: String) async throws {
        let check = try #require(ClipListenThrough.load(Self.shared()))
        let connector = ListenThroughStub(scenario: scenario)
        let verdict = try await check.check(["The lantern fell."], feature: .clipAutopilot, runner: Self.runner(),
            connector: connector, model: "fixture", timeout: .seconds(360), language: nil)
        let expected = scenario == "pass" ? "Holds together" : scenario == "metered"
            ? "Not checked: the connector is billed per request" : "Check unavailable"
        #expect(verdict?.label == expected)
        #expect(await connector.requests.map(\.timeout) == (scenario == "metered" ? [] : [.seconds(60)]))
    }

    @Test func listenThroughContract() throws {
        let url = try FixtureLoader.sharedRoot().appendingPathComponent("prompts/clip-listen-through.json")
        let document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(document["id"] as? String == "clip-listen-through")
        #expect(document["promptVersion"] as? Int == 1)
        #expect(document["schemaName"] as? String == "clip_listen_through")
        #expect((document["system"] as? String)?.contains("part boundaries") == true)
        #expect((document["repairInstruction"] as? String)?.contains("one clip") == true)
        let schema = try #require(document["schema"] as? [String: Any])
        #expect(schema["required"] as? [String] == ["problems"])
        let properties = try #require(schema["properties"] as? [String: Any])
        let problems = try #require(properties["problems"] as? [String: Any])
        let items = try #require(problems["items"] as? [String: Any])
        #expect(problems["type"] as? String == "array")
        #expect(items["required"] as? [String] == ["kind", "reason"])
    }

    static func shared() throws -> SharedResources { SharedResources(root: try FixtureLoader.sharedRoot()) }

    static func fixture() throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/autopilot/plan-validation-cases.json"))
    }

    static func transcript(_ source: JSONValue? = nil, duration: Double = 12) throws -> Transcript {
        let words = try (source ?? fixture())[ai: "transcript"][ai: "words"].aiArray.map { item in
            TimedWord(id: try #require(item[ai: "id"].aiString), text: try #require(item[ai: "text"].aiString),
                      kind: item[ai: "kind"].aiString == "event" ? .event : .word,
                      start: try #require(item[ai: "start"].aiDouble), end: try #require(item[ai: "end"].aiDouble))
        }
        return Transcript(words: words, language: "en", durationSeconds: duration, engine: EngineRef(id: .whispercpp, engineVersion: "fixture"),
                          verbatim: false, refined: false, rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
    }

    static func edits(_ value: JSONValue) -> ProjectEdits {
        ProjectEdits(pauseThresholdSeconds: 1, cutWordIds: value[ai: "cutWordIds"].aiArray.compactMap(\.aiString),
                     cutPauseIds: value[ai: "cutPauseIds"].aiArray.compactMap(\.aiString),
                     corrections: (value[ai: "corrections"].aiObject ?? [:]).compactMapValues(\.aiString))
    }

    static func context(scope: ClosedRange<Int>, edits: ProjectEdits = ProjectEdits(pauseThresholdSeconds: 1),
                        preference: ClipAutopilotCaptionPreference? = nil, transcript suppliedTranscript: Transcript? = nil) throws -> ClipAutopilotContext {
        let shared = try shared()
        let transcript = try suppliedTranscript ?? transcript()
        let state = try EditState(transcript: transcript, edits: edits)
        return ClipAutopilotContext(words: transcript.words, corrections: edits.corrections, cutWordIDs: Set(edits.cutWordIds),
            pauses: state.pauses, cutPauseIDs: Set(edits.cutPauseIds), scope: scope,
            styleIDs: Set(try CaptionStyleLibrary(shared: shared).styles.map(\.id)), fonts: try ClipAutopilotFonts.load(shared: shared),
            preference: preference, prompt: try ClipAutopilotPrompt(shared: shared))
    }

    static func range(_ value: JSONValue) throws -> ClosedRange<Int> {
        let ends = value.aiArray.compactMap(\.aiInt)
        try #require(ends.count == 2)
        return ends[0]...ends[1]
    }

    static func repairs(_ repairs: [ClipAutopilotPlan.Repair]) -> [[String]] {
        repairs.map { [$0.field, $0.action.rawValue] }.sorted { $0.lexicographicallyPrecedes($1) }
    }

    static func expected(_ value: JSONValue) -> [[String]] {
        value.aiArray.map { $0.aiArray.compactMap(\.aiString) }.sorted { $0.lexicographicallyPrecedes($1) }
    }

    static func reply(_ id: String) throws -> JSONValue {
        try #require(try fixture()[ai: "cases"].aiArray.first { $0[ai: "id"].aiString == id })[ai: "reply"]
    }

    /// A version 1 vector reply with the version 2 fields every send must carry (the shared parser requires each schema
    /// key), set to change nothing.
    static func sendable(_ reply: JSONValue) throws -> JSONValue {
        guard case .object(var object) = reply else { throw VoiceLabError.invalidInput }
        if let start = object.removeValue(forKey: "startWord"), let end = object.removeValue(forKey: "endWord") {
            object["parts"] = .array([.object(["startWord": start, "endWord": end])])
        }
        let neutral: [String: JSONValue] = ["corrections": .array([]), "lengthReason": .string(""), "captionReason": .string(""),
                                            "look": .string("original"), "lookReason": .string(""), "lookAmount": .number(100), "lookFix": .bool(false),
                                            "lookAlternatives": .array([]), "speed": .number(1), "speedReason": .string(""),
                                            "tone": .string("none"), "toneSummary": .string(""), "not_in_take": .string(""), "musicTrackId": .string(""),
                                            "frames": .object(["blur": .array([]), "cover": .object(["id": .string(""), "reason": .string("")])])]
        for (key, value) in neutral where object[key] == nil { object[key] = value }
        return .object(object)
    }

    // MARK: Prompt file

    @Test(arguments: [
        "For decimals, money with units, or values outside that range, use a top title (motionTitle) with the exact wording.",
        "Leave template.position empty for face-safe placement",
        "Write the challenge or stakes title in the hook field itself, in at most 6 words. Do not add a second title over the hook.",
        "Use at most one title per 15 s.",
        "Never stack a title with a counter at the same time.",
    ]) func plannerPromptAsksForStoryGraphics(rule: String) throws {
        let prompt = try ClipAutopilotPrompt(shared: Self.shared())
        #expect(prompt.system.contains(rule))
    }

    @Test func plannerCounterContractMatchesRendererRange() throws {
        let prompt = try ClipAutopilotPrompt(shared: Self.shared())
        #expect(prompt.system.contains("Use a number graphic (counter) for a key claim only if both endpoints are whole numbers from -999999 to 999999, inclusive."))
        let fields = prompt.schema[ai: "properties"][ai: "effects"][ai: "items"][ai: "properties"][ai: "template"][ai: "properties"]
        #expect(fields[ai: "position"][ai: "enum"].aiArray.compactMap(\.aiString) == ["", "top", "center", "bottom"])
        #expect(["from", "to"].allSatisfy { fields[ai: $0][ai: "type"].aiString == "integer" })
        #expect(MotionTemplate.counter(from: -999_999, to: 999_999).isValid)
        #expect(!MotionTemplate.counter(from: -1_000_000, to: 999_999).isValid)
        #expect(!MotionTemplate.counter(from: -999_999, to: 1_000_000).isValid)
    }

    @Test func promptFileFillsItsLimitsAndKeepsBothStagesInStep() throws {
        let prompt = try ClipAutopilotPrompt(shared: Self.shared())
        #expect(prompt.promptVersion == 22)
        for system in [prompt.system, prompt.momentsSystem] {
            #expect(!system.contains("{") && !system.contains("}"))
            #expect(system.contains("Length: 20 to 45 seconds after cuts. Up to 60 s only when the idea cannot land in less"))
        }
        #expect(prompt.system.contains("Never more than \(prompt.limits.maxRewrites) in a clip"))
        #expect(prompt.system.contains("from 1.05 to 1.2"))
        #expect(prompt.system.contains("from 0.75 to 1.5"))
        #expect(prompt.system.contains("\n- original: As filmed (Natural): ") && prompt.system.contains("\n- bw: B&W (B&W): "))
        #expect(prompt.system.contains("Corrections, which fix how a word is written") && !prompt.momentsSystem.contains("Corrections"))
        #expect(prompt.momentsSystem.contains("Your task: pick the moments") && !prompt.system.contains("Your task: pick the moments"))
        #expect(prompt.looks.prefix(2) == [.original, .muted] && prompt.looks.count == prompt.library.visible.count)
        #expect(CanonicalResponseParser.validateSchemaSubset(prompt.schema))
        let required = Set(prompt.schema[ai: "required"].aiArray.compactMap(\.aiString))
        #expect(Set(prompt.schema[ai: "properties"].aiObject?.keys.map { $0 } ?? []).subtracting(required) == ["effects"])
        let moment = prompt.momentsSchema[ai: "properties"][ai: "clips"][ai: "items"]
        #expect(moment[ai: "required"].aiArray.count == moment[ai: "properties"].aiObject?.count)
        #expect(prompt.limits.maxTargetSeconds == 45 && prompt.limits.maxReasonedSeconds == 60 && prompt.limits.minTargetSeconds == 20)
        #expect(prompt.defaults.font == .init(family: "Roboto", weight: 900))
        #expect(prompt.limits.maxZoomScale <= MotionCue.maximumScale)
        #expect(prompt.minimumTimeout == .seconds(1200))
        let sources = try Self.fixture()[ai: "sources"][ai: ClipAutopilotPrompt.path.replacingOccurrences(of: "prompts/", with: "shared/prompts/")]
        #expect(sources.aiString == prompt.sha256, "Update plan-validation-cases.json sources when the prompt changes")
    }

    @Test func promptFileDefectsRefuseToLoad() throws {
        let data = try FixtureLoader.data("prompts/clip-autopilot.json")
        let document = try JSONDecoder().decode(JSONValue.self, from: data)
        guard case .object(var root) = document else { Issue.record("not an object"); return }
        let looks = try ClipLookLibrary.load(shared: Self.shared())
        #expect(throws: Never.self) { try ClipAutopilotPrompt(document: .object(root), sha256: "", looks: looks) }
        var broken = root
        broken["momentsSchema"] = .object(["type": .string("object"), "additionalProperties": .bool(false), "required": .array([]),
                                           "properties": .object([:])])
        #expect(throws: VoxClipError.sharedResourcesMissing) { try ClipAutopilotPrompt(document: .object(broken), sha256: "", looks: looks) }
        broken = root
        broken["looks"] = .array(root["looks"]!.aiArray.filter { $0[ai: "id"].aiString != "bw" })
        #expect(throws: VoxClipError.sharedResourcesMissing) { try ClipAutopilotPrompt(document: .object(broken), sha256: "", looks: looks) }
        broken = root
        broken["system"] = .object(["plan": .array([.string("role"), .string("missing")]), "moments": .array([.string("role")])])
        #expect(throws: VoxClipError.sharedResourcesMissing) { try ClipAutopilotPrompt(document: .object(broken), sha256: "", looks: looks) }
        guard case .object(var sections) = root["sections"]! else { Issue.record("no sections"); return }
        sections["role"] = .string("Use {unknownLimit} rewrites.")
        root["sections"] = .object(sections)
        #expect(throws: VoxClipError.sharedResourcesMissing) { try ClipAutopilotPrompt(document: .object(root), sha256: "", looks: looks) }
    }

    @Test func plannerKeepsOnlySupportedEffectsOnKeptWords() throws {
        var reply = try #require(Self.sendable(Self.reply("valid-clip")).aiObject)
        reply["effects"] = try JSONDecoder().decode(JSONValue.self, from: Data("""
            [{"kind":"motionTitle","startWord":3,"endWord":4,"text":"Coffee first","scale":0,"reason":"Name the subject."},
             {"kind":"punchIn","startWord":0,"endWord":2,"text":"","scale":1.2,"reason":"Crosses a cut."},
             {"kind":"illustration","startWord":3,"endWord":4,"prompt":"Cup of coffee","reason":"Show the subject."}]
            """.utf8))
        let plan = try #require(ClipAutopilotValidator.plan(.object(reply), context: Self.context(scope: 0...29)))
        #expect(plan.effects?.map(\.kind) == [.motionTitle, .illustration])
        #expect(plan.effects?.first?.reason == "Name the subject.")
        #expect(plan.repairs.filter { $0.field.hasPrefix("effects[") }.map(\.field) == ["effects[1]"])
    }

    // MARK: Request

    @Test(arguments: ["whole", "edited"])
    func renderedTranscriptMatchesTheSharedVector(_ id: String) throws {
        let vector = try #require(try Self.fixture()[ai: "rendering"].aiArray.first { $0[ai: "id"].aiString == id })
        let shared = try Self.shared()
        let edits = Self.edits(vector[ai: "edits"])
        let transcript = try Self.transcript()
        let rendered = try ClipAutopilotRequestBuilder.render(ClipAutopilotRequest(transcript: transcript, edits: edits, mode: .clip(try Self.range(vector[ai: "scope"]))),
            prompt: ClipAutopilotPrompt(shared: shared), styles: CaptionStyleLibrary(shared: shared).styles, fonts: ClipAutopilotFonts.load(shared: shared),
            pauses: EditState(transcript: transcript, edits: edits).pauses)
        let expected = try #require(vector[ai: "transcript"].aiString)
        #expect(rendered.cachedBlock.hasSuffix(expected))
    }

    @Test func requestSendsExtraHighEffortWithTheStylesFontsAndPreference() async throws {
        let shared = try Self.shared()
        let service = ClipAutopilotService(runner: try Self.runner(), shared: shared)
        let input = ClipAutopilotRequest(transcript: try Self.transcript(), edits: ProjectEdits(pauseThresholdSeconds: 1), mode: .clip(2...26),
            captionPreference: .init(styleId: "karaoke", textCase: .asSaid), note: "Keep the laugh.")
        let request = try await service.request(input, connector: .claudeCode)
        #expect(request.effort == .xhigh)
        #expect(request.feature == .clipAutopilot)
        #expect(request.schemaName == "clip_autopilot_plan")
        #expect(request.tag == "clip-autopilot")
        #expect(request.timeout >= .seconds(1200))
        #expect(request.maxOutputTokens == 16_000)
        let block = try #require(request.cachedBlock)
        // 23 spoken words over 8.3 s, less 0.7 s of filler and laughter and the 1.05 s a tightened pause loses: 6.55 s.
        let head = "Language: en\nRecording: 8.3 s\n"
            + "Pace: about 211 words a minute once fillers and pauses are cut, so a 20–45 s clip holds about 70–158 spoken words.\n"
            + "Caption preference: style karaoke; case asSaid. The creator fixed these, so use them exactly and choose the rest per clip."
            + "\n\nCaption styles:\n- vox-bold: Bold."
        #expect(String(block.prefix(head.count)) == head)
        #expect(block.contains("Fonts:\n- Roboto, weight 900 (default)\n- Anton, weight 400\n"))
        #expect(!block.contains("[1]um") && block.contains("0:00 [2]the [3]big"))
        #expect(request.instruction.hasPrefix("Plan the clip from word 2 to word 26 as one finished, postable short. As recorded it runs 8.3 s; "
            + "with its fillers and pauses cut, about 6.6 s. Land it at 20–45 s after all your cuts. You may tighten"))
        #expect(request.instruction.hasSuffix("\n\nThe creator adds: Keep the laugh."))
        let series = try await service.request(ClipAutopilotRequest(transcript: try Self.transcript(), mode: .series(nil)), connector: .claudeCode)
        let prompt = try ClipAutopilotPrompt(shared: shared)
        #expect(series.schemaName == "clip_autopilot_moments" && series.schema == prompt.momentsSchema && series.system == prompt.momentsSystem)
        #expect(series.effort == .high && series.tag == "clip-autopilot-moments")
        #expect(series.maxOutputTokens == 8_000)
        #expect(series.instruction.hasPrefix("Pick the moments in this video worth posting as clips, at most 12, ranked best first."))
        #expect(series.cachedBlock?.contains("Recording: 12.0 s\nPace: about ") == true)
        #expect(series.cachedBlock?.contains("\nCaption preference: none; choose what suits each clip\n") == true)
    }

    @Test func requestRefusesAnEmptyScopeABadLanguageAndALongNote() async throws {
        let service = ClipAutopilotService(runner: try Self.runner(), shared: try Self.shared())
        let transcript = try Self.transcript()
        for input in [ClipAutopilotRequest(transcript: transcript, mode: .clip(16...16)),
                      ClipAutopilotRequest(transcript: transcript, mode: .clip(20...40)),
                      ClipAutopilotRequest(transcript: transcript, edits: ProjectEdits(cutWordIds: (17...29).map { "w\($0)" }), mode: .clip(16...29)),
                      ClipAutopilotRequest(transcript: transcript, mode: .clip(0...29), language: "english!"),
                      ClipAutopilotRequest(transcript: transcript, mode: .clip(0...29), note: String(repeating: "a", count: 2_001))] {
            await #expect(throws: VoiceLabError.invalidInput) { try await service.request(input, connector: .claudeCode) }
        }
    }

    // MARK: Validation

    @Test(arguments: ["hook-word-limit", "opening-motion-title-word-limit", "opening-title-card-word-limit",
                      "sliding-window-keeps-first-in-playback-order", "counter-overlap-keeps-title-and-allows-touching",
                      "hook-reserves-time-and-its-own-overlay", "reordered-parts-use-edited-time", "part-speed-uses-rendered-time"])
    func validatorChecksStoryGraphics(_ id: String) throws {
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/autopilot/plan-graphics-cases.json"))
        let vector = try #require(fixture[ai: "cases"].aiArray.first { $0[ai: "id"].aiString == id })
        let transcript = try Self.transcript(fixture, duration: 40)
        let context = try Self.context(scope: 0...39, transcript: transcript)
        let plan = try #require(ClipAutopilotValidator.plan(vector[ai: "reply"], context: context))
        let notes = plan.repairs.filter { $0.field == "hook" || $0.field.hasPrefix("effects[") }
        let actual: JSONValue = .object([
            "effectStarts": .array((plan.effects ?? []).map { .number(Double($0.startWord)) }),
            "hook": .string(plan.hook),
            "repairs": .array(notes.map { .array([.string($0.field), .string($0.action.rawValue), .string($0.detail)]) }),
        ])
        #expect(actual == vector[ai: "expect"])
    }

    @Test(arguments: ["valid-clip", "out-of-range", "overlaps", "unknown-style", "off-style-bundled-font", "bridge-words", "rewrite-limit",
                      "malformed", "cut-everything", "span-tightened-no-music"])
    func validatorRepairsOrDropsEachItem(_ id: String) throws {
        let vector = try #require(try Self.fixture()[ai: "cases"].aiArray.first { $0[ai: "id"].aiString == id })
        let wanted = vector[ai: "preference"]
        let preference = wanted == .null ? nil : ClipAutopilotCaptionPreference(styleId: wanted[ai: "styleId"].aiString)
        let context = try Self.context(scope: try Self.range(vector[ai: "scope"]), preference: preference)
        let plan = try #require(ClipAutopilotValidator.plan(vector[ai: "reply"], context: context))
        let expect = vector[ai: "expect"]
        #expect(plan.startWord...plan.endWord == (try Self.range(expect[ai: "span"])))
        func cells(_ key: String) -> [[String]] {
            expect[ai: key].aiArray.map { item in item.aiArray.map { cell in cell.aiString ?? toFixed1(cell.aiDouble ?? -1) } }
        }
        let cuts: [[String]] = plan.cuts.map { [toFixed1(Double($0.startWord)), toFixed1(Double($0.endWord)), $0.kind.rawValue] }
        #expect(cuts == cells("cuts"))
        #expect(plan.pauseCuts.map(\.afterWord) == expect[ai: "pauseCuts"].aiArray.compactMap(\.aiInt))
        let rewrites: [[String]] = plan.rewrites.map { [toFixed1(Double($0.startWord)), toFixed1(Double($0.endWord)), $0.text] }
        #expect(rewrites == cells("rewrites"))
        let captions = expect[ai: "captions"]
        let font = ClipAutopilotPlan.Font(family: captions[ai: "family"].aiString ?? "", weight: captions[ai: "weight"].aiInt ?? 0)
        let textCase = ClipAutopilotPlan.CaptionCase(rawValue: captions[ai: "case"].aiString ?? "") ?? .upper
        let wantedCaptions = ClipAutopilotPlan.Captions(styleId: captions[ai: "styleId"].aiString ?? "", font: font, textCase: textCase,
                                                        wordsPerCaption: captions[ai: "wordsPerCaption"].aiInt ?? 0)
        #expect(plan.captions == wantedCaptions)
        let music: [[String]] = plan.music.map { [$0.title, $0.prompt, toFixed1($0.underVoiceDb)] }
        #expect(music == cells("music"))
        #expect(plan.musicPick == expect[ai: "musicPick"].aiInt)
        let zooms: [[String]] = plan.zooms.map { [toFixed1(Double($0.word)), toFixed1(Double($0.untilWord)), String($0.scale)] }
        let wantedZooms: [[String]] = expect[ai: "zooms"].aiArray.map { item in
            let cells = item.aiArray.compactMap(\.aiDouble)
            return [toFixed1(cells[0]), toFixed1(cells[1]), String(cells[2])]
        }
        #expect(zooms == wantedZooms)
        #expect(plan.title == expect[ai: "title"].aiString)
        #expect(plan.hook == expect[ai: "hook"].aiString)
        #expect(plan.score == expect[ai: "score"].aiInt)
        #expect(plan.verdict.rawValue == expect[ai: "verdict"].aiString)
        #expect(plan.questions.count == expect[ai: "questions"].aiInt)
        #expect(Self.repairs(plan.repairs) == Self.expected(expect[ai: "repairs"]))
    }

    /// The first stage reads the same clip items as the version 1 series reply, so the "series" vector replays as moments.
    @Test func momentsLeaveOutOverlappingShortAndUnreadableClips() throws {
        let vector = try #require(try Self.fixture()[ai: "cases"].aiArray.first { $0[ai: "id"].aiString == "series" })
        let checked = ClipAutopilotValidator.moments(vector[ai: "reply"], context: try Self.context(scope: 0...29))
        #expect(checked.moments.map { [$0.startWord, $0.endWord] } == vector[ai: "expect"][ai: "plans"].aiArray.map { $0.aiArray.compactMap(\.aiInt) })
        #expect(Self.repairs(checked.repairs) == Self.expected(vector[ai: "expect"][ai: "repairs"]))
    }

    @Test func momentsKeepAtMostTheLimitAndAPlanRoundTripsAsJSON() throws {
        let context = try Self.context(scope: 0...29)
        let clip = try Self.reply("valid-clip")
        guard case .object(var first) = clip else { Issue.record("not an object"); return }
        first["startWord"] = .number(0); first["endWord"] = .number(26)
        let many = JSONValue.object(["clips": .array(Array(repeating: .object(first), count: 1) + (0..<14).map { _ in
            var later = first; later["startWord"] = .number(27); later["endWord"] = .number(29); return .object(later)
        })])
        let checked = ClipAutopilotValidator.moments(many, context: context)
        #expect(checked.moments.count == 1)
        #expect(checked.repairs.count == 14)
        let plan = try #require(ClipAutopilotValidator.plan(clip, context: context))
        let data = try JSONEncoder().encode(plan)
        #expect(try JSONDecoder().decode(ClipAutopilotPlan.self, from: data) == plan)
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"version\":5", with: "\"version\":6")
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(ClipAutopilotPlan.self, from: Data(text.utf8)) }
        #expect(String(decoding: data, as: UTF8.self).contains("\"case\":\"upper\""))
    }

    @Test func alreadyCutWordsAreNeverListedOrRewritten() throws {
        let edits = ProjectEdits(pauseThresholdSeconds: 1, cutWordIds: ["w19"], cutPauseIds: ["pause-after-w6"])
        let context = try Self.context(scope: 0...29, edits: edits)
        let reply = JSONValue.object(["rewrites": .array([.object(["startWord": .number(17), "endWord": .number(23),
            "text": .string("You still need to feed the plants"), "reason": .string("")])]),
            "pauseCuts": .array([.object(["afterWord": .number(6), "reason": .string("")])]),
            "zooms": .array([.object(["word": .number(19), "untilWord": .number(20), "scale": .number(1.2), "reason": .string("")])])])
        let plan = try #require(ClipAutopilotValidator.plan(reply, context: context))
        #expect(plan.rewrites.isEmpty && plan.pauseCuts.isEmpty && plan.zooms.isEmpty)
        #expect(Set(plan.repairs.filter { $0.action == .dropped }.map(\.field)) == ["rewrites[0]", "pauseCuts[0]", "zooms[0]"])
    }

    // MARK: Service

    @Test func creativeRevisionSendsThePriorPlanAndKeepsTheNewPartsInPlayOrder() async throws {
        var transcript = try Self.transcript()
        for index in transcript.words.indices {
            transcript.words[index].start = Double(index) * 1.5
            transcript.words[index].end = Double(index + 1) * 1.5
            if [1, 7, 17, 24].contains(index) { transcript.words[index].text += "." }
        }
        transcript.durationSeconds = Double(transcript.words.count) * 1.5
        let original = try #require(ClipAutopilotValidator.plan(try Self.reply("valid-clip"), context: Self.context(scope: 0...29)))
        var request = ClipAutopilotRequest(transcript: transcript, mode: .clip(0...29))
        request.creativeShapes = true
        request.revision = .init(instruction: "End on the beginning instead", plan: original)
        var reply = try #require(try Self.sendable(Self.reply("valid-clip")).aiObject)
        reply["kind"] = .string("story")
        reply["parts"] = .array([.object(["startWord": .number(18), "endWord": .number(24)]),
                                 .object(["startWord": .number(2), "endWord": .number(7), "transition": .string("dipBlack"),
                                          "transitionSeconds": .number(0.6), "audioOffsetSeconds": .number(-0.2)])])
        let stub = AutopilotStub(replies: [try JSONValue.object(reply).aiCompact()])
        let service = ClipAutopilotService(runner: try Self.runner(), shared: try Self.shared())
        let result = try await service.plan(request, connector: stub, model: "fixture")
        let plan = try #require(result.plan)
        let sent = try #require(await stub.requests.first)
        #expect(sent.instruction.contains("The creator asked: \"End on the beginning instead\". Here is the plan you made:"))
        #expect(sent.instruction.contains(original.title))
        #expect(sent.schema[ai: "required"].aiArray.contains(.string("kind")))
        #expect(plan.kind == .story)
        #expect(plan.parts.count == 2 && plan.parts[0].startWord > plan.parts[1].endWord)
        #expect(plan.parts[1].transition == .dipBlack && plan.parts[1].transitionSeconds == 0.6 && plan.parts[1].audioOffsetSeconds == -0.2)
    }

    @Test func missingMusicDoesNotDiscardOrResendAnOtherwiseValidPlan() async throws {
        var reply = try #require(try Self.sendable(Self.reply("valid-clip")).aiObject)
        reply.removeValue(forKey: "music"); reply.removeValue(forKey: "musicPick")
        let stub = AutopilotStub(replies: [try JSONValue.object(reply).aiCompact()])
        let service = ClipAutopilotService(runner: try Self.runner(), shared: try Self.shared())
        let result = try await service.plan(ClipAutopilotRequest(transcript: try Self.transcript(), mode: .clip(0...29)), connector: stub, model: "fixture")
        let plan = try #require(result.plan)
        #expect(plan.music.isEmpty && plan.pickedMusic == nil)
        #expect(await stub.requests.filter { $0.schemaName == "clip_autopilot_plan" }.count == 1)
    }

    @Test func servicePlansThroughTheRunnerAndChecksTheReply() async throws {
        let reply = try Self.sendable(try Self.reply("overlaps"))
        let stub = AutopilotStub(replies: ["not json", try reply.aiCompact()])
        let service = ClipAutopilotService(runner: try Self.runner(), shared: try Self.shared())
        let result = try await service.plan(ClipAutopilotRequest(transcript: try Self.transcript(), edits: ProjectEdits(pauseThresholdSeconds: 1),
                                                                 mode: .clip(0...29)), connector: stub, model: "fixture")
        let plan = try #require(result.plan)
        #expect(plan.rewrites.count == 1 && plan.cuts.count == 2)
        #expect(result.promptVersion == 22 && result.promptSHA256.count == 64)
        let sent = await stub.requests.filter { $0.schemaName == "clip_autopilot_plan" }
        #expect(sent.count == 2)
        #expect(sent.allSatisfy { $0.effort == .xhigh && $0.feature == .clipAutopilot })
        #expect(sent[1].instruction.contains("Your previous reply was not valid JSON"))
    }

    @Test func serviceSeriesDropsTypeInvalidMomentsAndPlansTheRest() async throws {
        let valid = try Self.sendable(try Self.reply("valid-clip"))
        let moment = JSONValue.object(["parts": .array([.object(["startWord": .number(0), "endWord": .number(29)])]), "kind": .string("stretch"),
            "not_in_take": .string(""), "title": .string("Coffee"), "idea": .string("Sleep wins."),
            "captionStyle": .string("karaoke"), "captionReason": .string(""), "score": .number(8), "verdict": .string("post"), "scoreReason": .string("")])
        let reply = JSONValue.object(["clips": .array([.object(["startWord": .string("x")]), moment])])
        let stub = AutopilotStub(replies: [try reply.aiCompact(), try valid.aiCompact()])
        let service = ClipAutopilotService(runner: try Self.runner(), shared: try Self.shared())
        let result = try await service.plan(ClipAutopilotRequest(transcript: try Self.transcript(), edits: ProjectEdits(pauseThresholdSeconds: 1),
                                                                 mode: .series(nil)), connector: stub, model: "fixture")
        #expect(result.droppedItems == 1)
        #expect(result.series.moments.map(\.startWord) == [0])
        #expect(result.series.plans.map(\.startWord) == [0])
        #expect(await stub.requests.map(\.schemaName) == ["clip_autopilot_moments", "clip_autopilot_plan", "clip_listen_through"])
    }

    @Test func seriesPlannerReceivesOnlyWordsFromThreeDistantParts() async throws {
        let parts = [850...880, 10...40, 400...430]
        let bounds = parts.map { ["startWord": $0.lowerBound, "endWord": $0.upperBound] }
        let nonce = UUID().uuidString
        let words = (0..<900).map { index in
            TimedWord(id: "w\(index)", text: index == 899 ? nonce : "w\(index)", kind: .word, start: Double(index) * 0.6, end: Double(index) * 0.6 + 0.5)
        }
        var transcript = try Self.transcript()
        transcript.words = words
        transcript.durationSeconds = 540
        let moment: [String: Any] = ["parts": bounds, "kind": "story", "title": "Story", "idea": "Idea", "score": 9, "verdict": "post",
                                     "not_in_take": "", "captionStyle": "karaoke", "captionReason": "", "scoreReason": ""]
        let reply = String(decoding: try JSONSerialization.data(withJSONObject: ["clips": [moment]]), as: UTF8.self)
        var plan = try #require(try Self.sendable(try Self.reply("valid-clip")).aiObject)
        plan["parts"] = .array(parts.map { .object(["startWord": .number(Double($0.lowerBound)), "endWord": .number(Double($0.upperBound))]) })
        let stub = AutopilotStub(replies: [#"{"throughLines":[],"beats":[]}"#, reply, try JSONValue.object(plan).aiCompact()])
        let service = ClipAutopilotService(runner: try Self.runner(), shared: try Self.shared())
        _ = try await service.plan(ClipAutopilotRequest(transcript: transcript, mode: .series(nil)), connector: stub, model: "fixture")
        let requests = await stub.requests
        let block = try #require(requests.last?.cachedBlock)
        let sent = block.matches(of: /\[\d+\](w\d+)/).map { String($0.output.1) }
        #expect(requests.map(\.schemaName) == ["clip_autopilot_outline", "clip_autopilot_moments", "clip_autopilot_plan"])
        #expect(sent == parts.sorted(by: { $0.lowerBound < $1.lowerBound }).flatMap { $0.map { "w\($0)" } })
    }

    @Test func seriesCarriesValidatedTakeReasonsAcrossRecordings() async throws {
        let vector = try Self.recordingsVector()
        let notes = try FixtureLoader.decode(JSONValue.self, at: "fixtures/projects/recording-notes.json")
        let path = try #require(notes[ai: "bestTakesPath"].aiString)
        let label = try #require(notes[ai: "bestTakesLabel"].aiString)
        let input = try Self.recordingsInput(vector, primaryPath: path)
        var planReply = try #require(try Self.sendable(try Self.reply("valid-clip")).aiObject)
        planReply["parts"] = vector[ai: "planReply"][ai: "parts"]
        planReply["cuts"] = vector[ai: "planReply"][ai: "cuts"]
        let stub = AutopilotStub(replies: [try vector[ai: "momentsReply"].aiCompact(),
                                           try JSONValue.object(planReply).aiCompact()])
        let service = ClipAutopilotService(runner: try Self.runner(), shared: try Self.shared())
        let result = try await service.plan(input, connector: stub, model: "fixture")
        let moment = try #require(result.series.moments.first)
        let plan = try #require(result.series.plans.first)
        let loaded = try JSONDecoder().decode(ClipAutopilotPlan.self, from: JSONEncoder().encode(plan))
        for (parts, prefix) in [(moment.parts, "moment"), (loaded.parts, "plan")] {
            #expect(parts.map { [$0.startWord, $0.endWord] } == vector[ai: prefix + "Parts"].aiArray.map { $0.aiArray.compactMap(\.aiInt) })
            #expect(parts.map(\.takeReason) == vector[ai: prefix + "Reasons"].aiArray.map(\.aiString))
        }
        #expect(loaded.canonicalProposal().parts == plan.parts)
        let project = try ProjectJSON.decode(vector[ai: "project"].aiEncoded())
        let fonts = try ClipAutopilotFonts.load(shared: Self.shared())
        let operations = try ClipAutopilotMapping.operations(for: loaded, clipID: "best-versions", project: project, fonts: fonts)
        let kept = try ClipAutopilotMapping.apply(operations.filter { $0.decision == .clip }, to: project).project
        let clip = try #require(kept.edits.clips.first)
        #expect(clip.playParts.map(\.takeReason) == loaded.parts.map(\.takeReason))
        #expect(clip.playPartIndices(in: input.transcript.words) == loaded.parts.map { $0.startWord...$0.endWord })
        let requests = await stub.requests.filter { $0.schemaName != "clip_listen_through" }
        #expect(requests.count == 2)
        let momentsRequest = try #require(requests.first)
        let block = try #require(momentsRequest.cachedBlock)
        #expect(block.contains("Recording \"take-3\":"))
        #expect(block.contains("Recording \(label):"))
        #expect(!block.contains("take\none.mov"))
        #expect(block.contains("<takes>") && block.contains("Solo:"))
        #expect(momentsRequest.system.contains("Use one take of each beat"))
        #expect(momentsRequest.schema[ai: "properties"][ai: "clips"][ai: "items"][ai: "properties"][ai: "parts"][ai: "items"][ai: "properties"][ai: "takeReason"][ai: "maxLength"].aiInt == 160)
        #expect(requests.last?.cachedBlock?.contains("<takes>") == false)
        let prompt = try ClipAutopilotPrompt(shared: Self.shared())
        var context = ClipAutopilotContext(words: input.transcript.words, scope: 0...(input.transcript.words.count - 1),
            styleIDs: [prompt.defaults.styleID], fonts: fonts, prompt: prompt)
        context.recordings = input.recordings
        #expect(ClipAutopilotValidator.moments(vector[ai: "crossRecordingReply"], context: context).moments.isEmpty)
    }

    @Test func seriesKeepsTheHookWhenThePlannerReadsTheNote() async throws {
        let notes = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/projects/recording-notes.json"))
        let expectedBlock = try #require(notes[ai: "expectedBlock"].aiString)
        let hook = try #require(notes[ai: "hook"].aiString)
        let vector = try Self.recordingsVector()
        var input = try Self.recordingsInput(vector)
        input.recordingNotes = try replayRecordingNotes()
        var planReply = try #require(try Self.sendable(try Self.reply("valid-clip")).aiObject)
        planReply["parts"] = vector[ai: "planReply"][ai: "parts"]
        planReply["cuts"] = vector[ai: "planReply"][ai: "cuts"]
        planReply["hook"] = .string(hook)
        let stub = AutopilotStub(replies: [try vector[ai: "momentsReply"].aiCompact(),
                                           try JSONValue.object(planReply).aiCompact()], requiredBlock: expectedBlock)
        let service = ClipAutopilotService(runner: try Self.runner(), shared: try Self.shared())
        let result = try await service.plan(input, connector: stub, model: "fixture")
        let listen = try #require(await stub.requests.first { $0.schemaName == "clip_listen_through" })
        #expect(listen.cachedBlock?.contains(expectedBlock) == true)
        let kept = try #require(result.series.plans.first)
        #expect(kept.hook == hook)
        let expectedParts = vector[ai: "planParts"].aiArray.map { $0.aiArray.compactMap(\.aiInt) }
        #expect(kept.parts.map { [$0.startWord, $0.endWord] } == expectedParts)
    }

    static func recordingsVector() throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/autopilot/plan-parts-cases.json"))[ai: "withRecordings"]
    }

    static func recordingsInput(_ vector: JSONValue, primaryPath: String? = nil) throws -> ClipAutopilotRequest {
        var project = try ProjectJSON.decode(vector[ai: "project"].aiEncoded())
        if let primaryPath { project.media.source.absolutePath = primaryPath }
        let clock = ProjectClock.build(project)
        var input = ClipAutopilotRequest(transcript: try #require(clock.transcript), edits: project.edits, mode: .series(nil))
        input.recordings = try #require(RecordingProposalContext(clock: clock))
        return input
    }

    @Test func listenThroughRanksNotesNearTheProposedClip() async throws {
        let fixture = try FixtureLoader.decode(JSONValue.self, at: "fixtures/autopilot/listen-through-notes.json")
        let part = fixture[ai: "part"].aiArray.compactMap(\.aiInt)
        let note = try #require(fixture[ai: "clipNote"].aiString)
        let count = try #require(fixture[ai: "earlyNoteCount"].aiInt)
        let length = try #require(fixture[ai: "earlyTextLength"].aiInt)
        let transcript = try Self.transcript()
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/recordings/two-recordings.voxclip"))
        let key = project.media.source.contentKey
        project.notes = (0..<count).map { index in
            RecordingNote(id: "early-\(index)", recordingKey: key, seconds: 0,
                          text: String(repeating: "a", count: length), spoken: false, createdAt: project.createdAt)
        } + [RecordingNote(id: "near-clip", recordingKey: key, seconds: transcript.words[part[0]].start,
                           text: note, spoken: false, createdAt: project.createdAt)]
        var input = ClipAutopilotRequest(transcript: transcript, edits: ProjectEdits(), mode: .clip(0...(transcript.words.count - 1)))
        input.recordingNotes = .init(project)
        var reply = try #require(Self.sendable(Self.reply("valid-clip")).aiObject)
        reply["parts"] = .array([.object(["startWord": .number(Double(part[0])), "endWord": .number(Double(part[1]))])])
        reply["cuts"] = .array([])
        let stub = AutopilotStub(replies: [try JSONValue.object(reply).aiCompact()])
        let service = ClipAutopilotService(runner: try Self.runner(), shared: try Self.shared())
        let result = try await service.plan(input, connector: stub, model: "fixture")
        #expect(result.plan?.parts.map { [$0.startWord, $0.endWord] } == [part])
        let requests = await stub.requests
        let planner = try #require(requests.first { $0.schemaName == "clip_autopilot_plan" })
        let listen = try #require(requests.first { $0.schemaName == "clip_listen_through" })
        #expect(planner.cachedBlock?.contains(note) == false)
        #expect(listen.cachedBlock?.contains(note) == true)
    }

    @Test func oneRecordingKeepsVersion12RequestBytes() async throws {
        let shared = try Self.shared()
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        for directory in ["prompts", "caption-styles", "fonts", "catalog", "looks"] {
            try files.copyItem(at: shared.root.appendingPathComponent(directory), to: root.appendingPathComponent(directory))
        }
        let url = root.appendingPathComponent(ClipAutopilotPrompt.path)
        let current = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
        let storyFirstRules = "\n- When the take has one through-line spread over minutes, the first clip is a story of its strongest beats, in the order that lands best. Bookend when the opening tension pays off later.\n- Prefer one strong story to five single stretches that each hold a fragment of it.\n- Every part carries at least one complete thought. For a stretch or story, keep at least one complete sentence and 8 seconds of played time per part.\n- In takes under about 6 minutes of speech, prefer one continuous stretch. Join parts only with a stated reason. In the moment's idea, say why the parts need to be together.\n- Use at most one jump per 30 seconds of clip, except in a showreel."
        let pacingRule = "\n- For a story or showreel, the app tightens pauses of 0.4 s or longer inside each part, keeping 0.12 s. Honor the creator’s pause edits. Estimate the expected edited length from the kept words and the Pace line after tightening, not the recorded span."
        let partMinimumRule = "\n- For a stretch or story, keep at least one complete sentence and at least 8 seconds of played time per part after cuts, pause tightening, and speed changes. Existing selections and showreels are exempt."
        let graphics = try #require(JSONDecoder().decode(JSONValue.self, from: Data(current.utf8))[ai: "sections"][ai: "graphics"].aiString)
        let placementRule = "Leave template.position empty for face-safe placement of counters, kinetic captions and logo stings, or set it to top, center or bottom to override. Leave it empty for titleCard. With any other effect use empty name, text and position and zero from/to."
        let legacyTemplateRule = "With any other effect use empty name and text and zero from/to."
        let hookLimit = "hook: the on-screen text for the first 2 seconds, at most "
        let joinRule = "\n- On the later part, use transition and transitionSeconds only when time or place changes, use audioOffsetSeconds only to smooth a join (negative for a J cut, positive for an L cut), and leave a plain cut between parts from the same moment."
        let version12 = current.components(separatedBy: "\n").filter { line in
            !line.hasPrefix("    \"takes\":") && !line.hasPrefix("  \"takeReason\":") && !line.hasPrefix("  \"outlineThreshold\":")
                && !line.hasPrefix("    \"graphics\":") && line != "      \"graphics\","
        }.joined(separator: "\n").replacingOccurrences(of: "\"promptVersion\": 22", with: "\"promptVersion\": 12")
            .replacingOccurrences(of: hookLimit + "6 words", with: hookLimit + "8 words")
            .replacingOccurrences(of: storyFirstRules.replacingOccurrences(of: "\n", with: "\\n"), with: "")
            .replacingOccurrences(of: pacingRule.replacingOccurrences(of: "\n", with: "\\n"), with: "")
            .replacingOccurrences(of: partMinimumRule.replacingOccurrences(of: "\n", with: "\\n"), with: "")
            .replacingOccurrences(of: joinRule.replacingOccurrences(of: "\n", with: "\\n"), with: "")
            .replacingOccurrences(of: #",\n +"transition": [^\n]+\n +"transitionSeconds": [^\n]+\n +"audioOffsetSeconds": [^\n]+"#,
                                  with: "", options: .regularExpression)
            .replacingOccurrences(of: placementRule, with: legacyTemplateRule)
            .replacingOccurrences(of: "[\"name\", \"text\", \"from\", \"to\", \"position\"]", with: "[\"name\", \"text\", \"from\", \"to\"]")
            .replacingOccurrences(of: ",\n              \"position\": {\"type\": \"string\", \"enum\": [\"\", \"top\", \"center\", \"bottom\"]}", with: "")
        try version12.write(to: url, atomically: true, encoding: .utf8)
        let legacy = SharedResources(root: root)
        #expect(try ClipAutopilotPrompt(shared: legacy).sha256 == "e4389159e11d5b47d5d3dd553dea12bc85637f8a493248d904641c89ec3b8ab3")
        let old = ClipAutopilotService(runner: try Self.runner(), shared: legacy)
        let new = ClipAutopilotService(runner: try Self.runner(), shared: shared)
        let project = try ProjectJSON.decode(Self.recordingsVector()[ai: "project"].aiEncoded())
        let transcript = try #require(project.transcript)
        for mode in [ClipAutopilotRequest.Mode.series(nil), .clip(0...(transcript.words.count - 1))] {
            let input = ClipAutopilotRequest(transcript: transcript, edits: project.edits, mode: mode)
            let before = try await old.request(input, connector: .claudeCode)
            var after = try await new.request(input, connector: .claudeCode)
            if case .clip = mode { #expect(after.system.contains(partMinimumRule)) }
            after.system = after.system.replacingOccurrences(of: storyFirstRules, with: "")
                .replacingOccurrences(of: pacingRule, with: "")
                .replacingOccurrences(of: partMinimumRule, with: "")
                .replacingOccurrences(of: joinRule, with: "")
                .replacingOccurrences(of: graphics + "\n\n", with: "")
                .replacingOccurrences(of: placementRule, with: legacyTemplateRule)
                .replacingOccurrences(of: hookLimit + "6 words", with: hookLimit + "8 words")
            if after.schema[ai: "properties"][ai: "effects"] != .null {
                after.schema = try withoutSchemaFields(["position"], in: after.schema, at: ["properties", "effects", "items", "properties", "template"])
            }
            let prefix: [String] = after.schema[ai: "properties"][ai: "clips"] == .null ? [] : ["properties", "clips", "items"]
            after.schema = try withoutSchemaFields(["transition", "transitionSeconds", "audioOffsetSeconds"],
                                                   in: after.schema, at: ArraySlice(prefix + ["properties", "parts", "items"]))
            #expect(before == after)
            #expect(try before.schema.aiEncoded() == after.schema.aiEncoded())
        }
    }

    private func withoutSchemaFields(_ keys: Set<String>, in value: JSONValue, at path: ArraySlice<String>) throws -> JSONValue {
        var fields = try #require(value.aiObject)
        if let key = path.first {
            fields[key] = try withoutSchemaFields(keys, in: value[ai: key], at: path.dropFirst())
        } else {
            var properties = try #require(fields["properties"]?.aiObject)
            for key in keys { properties.removeValue(forKey: key) }
            fields["properties"] = .object(properties)
            fields["required"] = .array(value[ai: "required"].aiArray.filter { !keys.contains($0.aiString ?? "") })
        }
        return .object(fields)
    }

    @Test func serviceFailsOnlyWhenTheReplyIsNeverJSON() async throws {
        let stub = AutopilotStub(replies: ["no", "still no"])
        let service = ClipAutopilotService(runner: try Self.runner(), shared: try Self.shared())
        await #expect(throws: LLMError.self) {
            try await service.plan(ClipAutopilotRequest(transcript: try Self.transcript(), mode: .clip(0...29)), connector: stub, model: "fixture")
        }
    }

    // MARK: Mapping

    static func project(clips: [ClipRange] = [ClipRange(id: "c1", startWordId: "w0", endWordId: "w29", title: "Old")], cut: [String] = []) throws -> Project {
        Project(id: "00000000-0000-4000-8000-000000000000", createdAt: Date(timeIntervalSince1970: 0), modifiedAt: Date(timeIntervalSince1970: 0),
                savedBy: ProjectWriter(version: "1.0.0"),
                media: ProjectMedia(source: MediaReference(absolutePath: "/tmp/fixture.mp4", sizeBytes: 1, durationSeconds: 12,
                                                           contentKey: String(repeating: "0", count: 64))),
                transcript: try transcript(), edits: ProjectEdits(pauseThresholdSeconds: 1, cutWordIds: cut, clips: clips))
    }

    @Test func storyPlanTightensOnlyItsOwnLongPauses() throws {
        let (fixture, project) = try ClipAutopilotV2Tests.pacingFixture()
        let fonts = try ClipAutopilotFonts.load(shared: Self.shared())
        var plan = ClipAutopilotPlan(startWord: 0, endWord: 4, title: "Synthetic", hook: "Synthetic",
                                     captions: .init(styleId: "off", font: .init(family: "Roboto", weight: 900), textCase: .asSaid,
                                                     wordsPerCaption: 3), postText: "", score: 8, verdict: .postFirst)
        let words = try #require(project.transcript).words
        func gaps(_ plan: ClipAutopilotPlan, project: Project, convertToStretch: Bool = false) throws -> [Int] {
            let operations = try ClipAutopilotMapping.operations(for: plan, clipID: "pacing", project: project, fonts: fonts)
            var applied = try ClipAutopilotMapping.apply(operations.filter { if case .edit = $0.action { return true }; return false }, to: project).project
            if convertToStretch {
                try applied.applyEditing(.setClipParts(id: "pacing", parts: [.init(id: "opening", startWordId: "w0", endWordId: "w3")]))
            }
            let reloaded = try JSONProjectStore.decode(JSONProjectStore.encode(applied))
            let prepared = try EditState(project: reloaded)
            let state = try #require(prepared)
            let clip = try #require(state.clips.first { $0.id == "pacing" })
            let output = try clip.parts == nil
                ? EditPlan.build(transcript: state.transcript, editState: state, activeClip: clip, duration: 12, sampleRate: 1_000)
                : buildStoryPlan(state, clip: clip, duration: 12, sampleRate: 1_000)
            return (0..<3).map { index in
                let start = Int64((words[index].end * 1_000).rounded()), end = Int64((words[index + 1].start * 1_000).rounded())
                return output.kept.reduce(0) { $0 + Int(max(0, min(end, $1.endSample) - max(start, $1.startSample))) }
            }
        }
        #expect(try gaps(plan, project: project) == fixture[ai: "stretchGaps"].aiArray.compactMap { $0.aiDouble.map(Int.init) })
        plan.orderedParts = [.init(startWord: 0, endWord: 3), .init(startWord: 4, endWord: 4)]
        #expect(try gaps(plan, project: project) == fixture[ai: "storyGaps"].aiArray.compactMap { $0.aiDouble.map(Int.init) })
        #expect(try gaps(plan, project: project, convertToStretch: true) == [300, 500, 900])
        let expected = try #require(fixture[ai: "editedSeconds"].aiDouble)
        let prepared = try EditState(project: project)
        let state = try #require(prepared)
        #expect(abs(ClipAutopilotMapping.editedSeconds(plan, state: state) - expected) < 0.001)
        var manual = project
        manual.edits.cutPauseIds = ["pause-after-w2"]
        #expect(try gaps(plan, project: manual) == [300, 120, 300])
        let operations = try ClipAutopilotMapping.operations(for: plan, clipID: "pacing", project: manual, fonts: fonts)
        manual = try ClipAutopilotMapping.apply(operations.filter { if case .edit = $0.action { return true }; return false }, to: manual).project
        manual.edits.activeClipId = "pacing"
        try manual.applyEditing(.restoreSelection(ids: ["pause-after-w2"]))
        #expect(try gaps(plan, project: manual) == [300, 120, 900])

        var fullTake = project
        fullTake.edits.cutPauseIds = ["pause-after-w2"]
        try fullTake.applyEditing(.restoreSelection(ids: ["pause-after-w2"]))
        fullTake = try JSONProjectStore.decode(JSONProjectStore.encode(fullTake))
        #expect(try gaps(plan, project: fullTake) == [300, 120, 900])
    }

    @Test func planMapsToTheEditorsCommandsAndAppliesWhatItCan() throws {
        let shared = try Self.shared()
        let fonts = try ClipAutopilotFonts.load(shared: shared)
        var plan = try #require(ClipAutopilotValidator.plan(try Self.reply("valid-clip"), context: try Self.context(scope: 0...29)))
        plan.startWord = 2
        let project = try Self.project(cut: ["w9"])
        let operations = try ClipAutopilotMapping.operations(for: plan, clipID: "c1", project: project, fonts: fonts)
        #expect(operations.map(\.id) == ["clip", "title", "cut-0", "cut-2", "pause-0", "rewrite-0", "captions", "look", "zoom-0", "music", "hook", "post"])
        #expect(operations[0].action == .edit(.updateClip(id: "c1", startIndex: 2, endIndex: 29)))
        #expect(operations[1].action == .edit(.renameClip(id: "c1", title: "Coffee is great")))
        #expect(operations[2].action == .edit(.cutSelection(ids: ["w1"])))
        #expect(operations[4].action == .edit(.cutSelection(ids: ["pause-after-w6"])))
        #expect(operations[5].action == .rewrite(scope: .selection(17...23), text: "You still need to feed the plants"))
        guard case .captions(let settings, let pending) = operations[6].action else { Issue.record("no captions"); return }
        #expect(settings.styleId == "vox-bold")
        // Roboto Black ships in shared/fonts/roboto (captions set 2), so the plan's font is applied, not left pending.
        let robotoFile = try #require(fonts[.init(family: "Roboto", weight: 900)])
        #expect(settings.overrides == ["text": .object(["transform": .string("uppercase")]), "layout": .object(["maxWords": .number(3)]),
                                       "font": .object(["file": .string(robotoFile), "family": .string("Roboto"), "weight": .number(900)])])
        #expect(pending == nil)
        #expect(operations[7].action == .look(clipID: "c1", look: .original))
        guard case .motion(let cue) = operations[8].action else { Issue.record("no zoom"); return }
        #expect(cue.clipID == "c1" && cue.sourceStart == 4.9 && cue.sourceEnd == 5.9)
        #expect(cue.transform(atSourceTime: 5.0).scale == 1.2)
        guard case .music(let music) = operations[9].action else { Issue.record("no music"); return }
        #expect(music.picked.title == "Pulse" && music.alternatives.map(\.title) == ["Glass", "Grit"])
        let (applied, left) = try ClipAutopilotMapping.apply(operations, to: project)
        #expect(Set(applied.edits.cutWordIds) == ["w1", "w9", "w11"])
        #expect(applied.edits.cutPauseIds == ["pause-after-w6"])
        #expect(applied.edits.clips.first?.startWordId == "w2" && applied.edits.clips.first?.title == "Coffee is great")
        #expect(applied.captions.styleId == "vox-bold")
        #expect(applied.motionCues.map(\.id) == ["c1-zoom-0"])
        #expect(applied.share.captions["c1"] == "Coffee is great. Sleep is better.")
        // The look is a clip control now (design.md §6.9): it applies in the same pure step. The hook is the clip's title
        // card (design.md §6.7).
        #expect(left.map(\.decision) == [.rewrite, .music])
        let card = try #require(ClipHookTitle.existing(clipID: "c1", in: applied))
        #expect(card.kind == .title && card.text == plan.hook && card.position == .top && card.clipId == "c1")
        guard case .look(_, let look)? = operations.first(where: { $0.decision == .look })?.action else { Issue.record("no look"); return }
        #expect(ClipControlsProject.controls(for: "c1", in: applied).map { ClipAutopilotPlan.LookPresetID($0.look) } == look.id)
        try ProjectValidation.validateModel(applied)
    }

    @Test func aBundledFontBecomesAnOverrideAndASeriesClipIsAdded() throws {
        let shared = try Self.shared()
        let context = try Self.context(scope: 0...29)
        let plan = try #require(ClipAutopilotValidator.plan(try Self.reply("off-style-bundled-font"), context: context))
        let project = try Self.project(clips: [])
        let operations = try ClipAutopilotMapping.operations(for: plan, clipID: "autopilot-1", project: project, fonts: try ClipAutopilotFonts.load(shared: shared))
        guard case .edit(.addClip(let clip)) = operations[0].action else { Issue.record("no clip"); return }
        #expect(clip.id == "autopilot-1" && clip.origin == .ai && clip.title == "Coffee is great")
        guard case .captions(let settings, let pending) = try #require(operations.first { $0.decision == .captions }).action else { return }
        #expect(pending == nil)
        #expect(settings.overrides["font"] == .object(["file": .string("Montserrat-Black.ttf"), "family": .string("Montserrat"), "weight": .number(900)]))
        #expect(settings.overrides["layout"] == .object(["maxWords": .number(1), "maxLines": .number(1)]))
        #expect(settings.overrides["text"] == .object(["transform": .string("none")]))
        let applied = try ClipAutopilotMapping.apply(operations, to: project).project
        #expect(applied.edits.clips.map(\.id) == ["autopilot-1"])
        try ProjectValidation.validateModel(applied)
        #expect(throws: VoiceLabError.invalidInput) { try ClipAutopilotMapping.operations(for: plan, clipID: "-bad id", project: project, fonts: [:]) }
    }

    @Test func editedLengthTakesOffCutsAndTightenedPauses() throws {
        let plan = try #require(ClipAutopilotValidator.plan(try Self.reply("valid-clip"), context: try Self.context(scope: 0...29)))
        let state = try EditState(transcript: try Self.transcript(), edits: ProjectEdits(pauseThresholdSeconds: 1))
        // 11.3 s, less 0.2 + 0.1 + 0.2 s of cut words, less the 1.2 s pause beyond the 0.15 s kept.
        #expect(abs(ClipAutopilotMapping.editedSeconds(plan, state: state) - 9.75) < 1e-9)
    }

    // MARK: Pricing

    @Test func priceAddsTheVoiceAndTheMusicAndNothingForAPlanSend() throws {
        let plan = try #require(ClipAutopilotValidator.plan(try Self.reply("valid-clip"), context: try Self.context(scope: 0...29)))
        let voice = try VoiceLabPriceCatalog(data: FixtureLoader.data("catalog/voice-lab.json"))
        let music = try VoiceLabPriceCatalog(data: FixtureLoader.data(ClipAutopilotPricing.musicCatalogPath))
        #expect(music.entries.count == 1)
        let price = try ClipAutopilotPricing.price(plan, voiceModel: "eleven_v3", candidates: 1, voiceCatalog: voice, musicCatalog: music,
                                                   musicSeconds: 9.75, connector: .claudeCode, signIn: .plan)
        // 33 characters at $0.08 per 1,000, and 10 s of music at $0.15 a minute.
        #expect(price.voice?.units == 33)
        #expect(price.voice?.usd == Decimal(string: "0.00264"))
        #expect(price.music?.units == 10)
        #expect(price.music?.usd == Decimal(string: "0.025"))
        #expect(price.usd == Decimal(string: "0.02764"))
        #expect(price.llm == .none)
        #expect(try ClipAutopilotPricing.price(plan, voiceModel: "eleven_v3", candidates: 1, voiceCatalog: voice, musicCatalog: music,
                                               musicSeconds: 9.75, connector: .claudeCode, signIn: nil).llm == .unknown)
        #expect(try ClipAutopilotPricing.price(plan, voiceModel: "eleven_v3", candidates: 1, voiceCatalog: voice, musicCatalog: music,
                                               musicSeconds: 9.75, connector: .anthropic, signIn: nil).llm == .unknown)
        #expect(try ClipAutopilotPricing.price(plan, voiceModel: "eleven_v3", candidates: 1, voiceCatalog: voice, musicCatalog: music,
                                               musicSeconds: 9.75, connector: .ollama, signIn: nil).llm == .none)
        let unknown = try ClipAutopilotPricing.price(plan, voiceModel: "eleven_v3", candidates: 1, voiceCatalog: voice, musicCatalog: nil,
                                                     musicSeconds: 9.75, connector: .claudeCode, signIn: .plan)
        #expect(unknown.music?.usd == nil && unknown.usd == nil)
        var bare = plan; bare.rewrites = []; bare.musicPick = nil
        let free = try ClipAutopilotPricing.price(bare, voiceModel: "eleven_v3", candidates: 1, voiceCatalog: voice, musicCatalog: music,
                                                  musicSeconds: 9.75, connector: .claudeCode, signIn: .plan)
        #expect(free.voice == nil && free.music == nil && free.usd == 0)
    }

    // MARK: Effort

    @Test func extraHighEffortCapsToTheHighestSupportedLevel() {
        #expect(Effort.xhigh.capped(to: [.low, .medium, .high]) == .high)
        #expect(Effort.xhigh.capped(to: [.xhigh]) == .xhigh)
        #expect(Effort.medium.capped(to: [.low, .high]) == .low)
        #expect(Effort.low.capped(to: [.high]) == nil)
        #expect(Effort.allCases.map(\.rawValue) == ["low", "medium", "high", "xhigh", "max"])
    }

    static func runner() throws -> LLMRunner {
        let catalog = try LLMCatalog(shared: shared())
        return LLMRunner(keys: LLMEnvironmentKeyProvider(catalog: catalog), catalog: catalog, log: AutopilotLog())
    }
}

extension HTTPConnectorTests {
    @Test(arguments: [ConnectorID.anthropic, .openai, .gemini])
    func extraHighEffortMapsToEachProvidersLevel(_ id: ConnectorID) async throws {
        let harness = try HTTPHarness(id, replies: [HTTPFixtures.success(id)])
        defer { harness.finish() }
        var request = try HTTPFixtures.f1()
        request.effort = .xhigh
        _ = try await harness.connector.send(request, model: harness.model)
        let body = try #require(HTTPStubProtocol.requests.last).json()
        switch id {
        case .anthropic: #expect(body[ai: "output_config"][ai: "effort"].aiString == "xhigh")
        case .openai: #expect(body[ai: "reasoning"][ai: "effort"].aiString == "high")
        default: #expect(body[ai: "generationConfig"][ai: "thinkingConfig"][ai: "thinkingLevel"].aiString == "HIGH")
        }
    }
}

private actor AutopilotLog: Redacting {
    func write(_ entry: LogEntry) {}
    func register(secret: String) {}
    func redact(_ message: String) -> String { message }
}

private actor ListenThroughStub: LLMConnector {
    nonisolated let id = ConnectorID.claudeCode
    let scenario: String
    private(set) var requests: [LLMRequest] = []

    init(scenario: String) { self.scenario = scenario }
    func status() -> ConnectorStatus { .ready }
    func knownCLIAuthMethod() async -> String? { scenario == "metered" ? "api_key" : "plan" }
    func models(refresh: Bool) -> [LLMModel] { [] }
    func contextTokens(model: String) -> Int? { nil }
    func send(_ request: LLMRequest, model: String) throws -> RawCompletion {
        requests.append(request)
        switch scenario {
        case "timeout": throw LLMError.timeout
        case "refusal": return RawCompletion(text: "", model: model, stop: .refused(category: "fixture"))
        case "dropped": return RawCompletion(text: #"{"problems":[{"kind":"unknown","reason":"Missing context"}]}"#, model: model, stop: .complete)
        case "blank": return RawCompletion(text: #"{"problems":[{"kind":"missing_setup","reason":"  "}]}"#, model: model, stop: .complete)
        default: return RawCompletion(text: #"{"problems":[]}"#, model: model, stop: .complete)
        }
    }
}

private actor AutopilotStub: LLMConnector {
    nonisolated let id = ConnectorID.ollama
    private var replies: [String]
    private let requiredBlock: String?
    private(set) var requests: [LLMRequest] = []
    init(replies: [String], requiredBlock: String? = nil) {
        self.replies = replies
        self.requiredBlock = requiredBlock
    }
    func status() -> ConnectorStatus { .ready }
    func models(refresh: Bool) -> [LLMModel] { [.init(id: "fixture", name: "Fixture", contextTokens: 256_000, source: .curated)] }
    func contextTokens(model: String) -> Int? { 256_000 }
    func send(_ request: LLMRequest, model: String) -> RawCompletion {
        requests.append(request)
        if request.schemaName == "clip_listen_through" {
            return RawCompletion(text: #"{"problems":[]}"#, model: model, stop: .complete)
        }
        if let requiredBlock, !(request.cachedBlock ?? "").contains(requiredBlock) {
            return RawCompletion(text: #"{"clips":[]}"#, model: model, stop: .complete)
        }
        let text = replies.isEmpty ? "" : replies.removeFirst()
        return RawCompletion(text: text, model: model, stop: .complete)
    }
}
