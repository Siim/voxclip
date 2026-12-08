import Foundation
import Testing
@testable import VoxClipCore

@Suite(.offlineFixtures) struct ClipPlanEffectTests {
    @Test func legacyProjectKeepsMotionTemplatePositions() throws {
        var wire = try #require(JSONDecoder().decode(JSONValue.self, from: fixtureProject()).aiObject)
        wire["clipEffects"] = try FixtureLoader.decode(JSONValue.self, at: "fixtures/clip-effects/legacy-motion-templates.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(JSONValue.object(wire)))
        let templates = project.clipEffects.compactMap(\.template)
        #expect(templates.map { $0.placement(in: nil, face: nil).position } == [.bottom, .center, .center])
    }

    @Test func authoredMotionTemplateReopensFaceSafe() throws {
        let vectors = try FixtureLoader.decode([PlacementCase].self, at: "fixtures/clip-effects/motion-template-placement.json")
        let vector = try #require(vectors.first)
        let entry = try #require(ClipPlanEffect.providerEntry(vector.plan))
        let operation = try #require(entry.operation(id: "new-counter", clipID: "clip-main", scope: 9...10,
            anchor: { $0 == 9 ? 0.3..<0.8 : 0.8..<1.3 }, isCut: { _ in false }, stickers: []))
        guard case .effect(let overlay) = operation.action else { Issue.record("Expected a motion template effect"); return }
        var project = try ProjectJSON.decode(fixtureProject())
        project.clipEffects = [overlay]
        let saved = try ProjectJSON.encode(project)
        let wire = try JSONDecoder().decode(JSONValue.self, from: saved)
        let reopened = try ProjectJSON.decode(saved)
        #expect(wire[ai: "clipEffects"].aiArray.first?[ai: "template"][ai: "position"].aiString == "auto"
                && reopened.clipEffects.first?.template?.usesFaceSafePlacement == true)
    }

    private func fixtureProject() throws -> Data {
        try FixtureLoader.data("fixtures/clip-effects/effects-project.voxclip")
    }

    @Test func sharedMotionTemplatePlacement() throws {
        let vectors = try FixtureLoader.decode([PlacementCase].self, at: "fixtures/clip-effects/motion-template-placement.json")
        for vector in vectors {
            let template = try #require(ClipPlanEffect.providerEntry(vector.plan)?.template)
            let placement = template.placement(in: vector.crop, face: vector.face, motionCrop: vector.motionCrop, caption: vector.caption)
            #expect(placement.position.rawValue == vector.position)
            let top = placement.topEdge(placement.position == .bottom ? 0.67 : 0.13, height: 0.1)
            #expect(abs(top - vector.top) < 0.00001, "\(vector.id ?? vector.position)")
        }
    }

    private struct PlacementCase: Decodable {
        let id: String?
        let plan: JSONValue
        let crop: ClipEffect.Rect
        let face: ClipEffect.Rect?
        let motionCrop: ClipEffect.Rect?
        let caption: ClipEffect.Rect?
        let position: String
        let top: Double
    }

    @Test func rejectsSharedMalformedMotionTemplates() throws {
        let templates = try JSONDecoder().decode([JSONValue].self,
            from: FixtureLoader.data("fixtures/clip-effects/motion-template-invalid-cases.json"))
        for template in templates {
            let plan = JSONValue.object(["kind": .string("motionTemplate"), "startWord": .number(9),
                "endWord": .number(10), "reason": .string("Try a malformed template."), "template": template])
            #expect(ClipPlanEffect.read(plan) == nil)
            if template.aiObject?["position"] != nil { #expect(ClipPlanEffect.providerEntry(plan) == nil) }
        }
    }

    @Test func sharedFootageEntriesAreRecognised() throws {
        let vectors = try JSONDecoder().decode([JSONValue].self, from: FixtureLoader.data("fixtures/clip-effects/footage-cases.json"))
        for raw in vectors {
            let fields = try #require(raw.aiObject)
            let entry = ClipPlanEffect.read(.object(fields.filter { !["duration", "placement", "invalid", "editedLength", "editedFits"].contains($0.key) }))
            #expect((entry == nil) == (fields["invalid"] == .bool(true)))
            let operation = entry?.operation(id: "extra", clipID: "clip", scope: 0...1,
                anchor: { Double($0) / 2..<(Double($0) / 2 + 0.5) }, stickers: [],
                sources: ["demo": fields["duration"]?.aiDouble ?? 0])
            #expect((operation != nil) == (fields["placement"] == .bool(true)))
            if let editedLength = fields["editedLength"]?.aiDouble {
                let selection = try #require(fields["footage"].flatMap(ClipFootage.Selection.read))
                let kind = try #require(fields["kind"]?.aiString.flatMap(ClipFootage.Kind.init(rawValue:)))
                let footprint = ClipFootage(id: "extra", clipID: "clip", kind: kind, start: 0, end: 1, footage: selection)
                let duration = try #require(fields["duration"]?.aiDouble)
                #expect(footprint.fits(duration: duration, editedLength: editedLength) == (fields["editedFits"] == .bool(true)))
            }
            if let entry { #expect(try JSONDecoder().decode(ClipPlanEffect.self, from: JSONEncoder().encode(entry)) == entry) }
        }
    }

    private struct Vectors: Decodable {
        struct Word: Decodable { let start: Double; let end: Double }
        struct Vector: Decodable {
            struct Placement: Decodable {
                let start: Double; let end: Double; let scales: [Double]?
                let overlayKind: String?; let position: String?; let animation: String?
                let look: String?; let rate: Double?
                let asset: String?
                let fadeIn: Double?; let fadeOut: Double?; let gainDb: Double?; let soundFrom: Double?
                let points: [GainPoint]?
            }
            let id: String; let entry: JSONValue; let placement: Placement?; let cutWords: [Int]?; let invalid: Bool?
        }
        let words: [Word]; let cases: [Vector]
    }

    @Test func sharedVectorsReplayAsSourceTimeMotionAndOverlays() throws {
        let vectors = try JSONDecoder().decode(Vectors.self, from: FixtureLoader.data("fixtures/clip-effects/clip-plan-effect-cases.json"))
        for vector in vectors.cases {
            let entry = ClipPlanEffect.read(vector.entry)
            #expect((entry == nil) == (vector.invalid == true), "\(vector.id)")
            let operation = entry?.operation(id: "plan-fx", clipID: "clip", scope: 0...(vectors.words.count - 1),
                anchor: { index in
                    guard vectors.words.indices.contains(index) else { return nil }
                    return vectors.words[index].start..<vectors.words[index].end
                }, isCut: { (vector.cutWords ?? []).contains($0) }, stickers: ["🔥"])
            #expect((operation == nil) == (vector.placement == nil), "\(vector.id)")
            guard let operation, let expected = vector.placement else { continue }
            #expect(operation.reason == entry?.reason)
            switch operation.action {
            case .motion(let cue):
                #expect(cue.sourceStart == expected.start && cue.sourceEnd == expected.end)
                #expect(cue.keyframes.map(\.scale) == expected.scales)
            case .effect(let effect):
                #expect(effect.start == expected.start && effect.end == expected.end)
                #expect(effect.kind.rawValue == expected.overlayKind && effect.position?.rawValue == expected.position)
                #expect(effect.animation?.rawValue == expected.animation)
                #expect(effect.fadeInSeconds == expected.fadeIn && effect.fadeOutSeconds == expected.fadeOut)
                let data = try JSONEncoder().encode(effect)
                #expect(try JSONDecoder().decode(ClipEffect.self, from: data) == effect)
                let stored = try JSONDecoder().decode(JSONValue.self, from: data)
                #expect(stored[ai: "look"].aiString == expected.look && stored[ai: "rate"].aiDouble == expected.rate)
            case .asset(let asset):
                #expect(asset.start == expected.start && asset.end == expected.end && asset.text == expected.asset)
                #expect(asset.shape == ItemShape(fadeInSeconds: expected.fadeIn, fadeOutSeconds: expected.fadeOut, gainPoints: expected.points))
                #expect(asset.gainDb == expected.gainDb && asset.soundFrom == expected.soundFrom)
            default: Issue.record("unexpected operation for \(vector.id)")
            }
        }
    }

    @Test func blurAllowsSixSecondSpanRejectsOutOfBoundsRectAndBundledSoundPreservesFades() throws {
        let longBlur = try #require(ClipPlanEffect.read(.object([
            "kind": .string("blur"), "startWord": .number(0), "endWord": .number(1), "reason": .string("Blur the face across 6 s."),
            "rect": .object(["x": .number(0.2), "y": .number(0.15), "width": .number(0.2), "height": .number(0.3)])
        ])))
        let op = try #require(longBlur.operation(id: "fx-blur-1", clipID: "clip", scope: 0...1,
            anchor: { $0 == 0 ? 12.0..<15.0 : 15.0..<18.0 }, stickers: []))
        guard case .effect(let placed) = op.action else { Issue.record("expected blur effect"); return }
        #expect(placed.kind == .blur && placed.start == 12.0 && placed.end == 18.0)

        #expect(ClipPlanEffect.read(.object([
            "kind": .string("blur"), "startWord": .number(0), "endWord": .number(0), "reason": .string("Out of bounds."),
            "rect": .object(["x": .number(0.85), "y": .number(0.2), "width": .number(0.25), "height": .number(0.2)])
        ])) == nil)

        let fadedPop = try #require(ClipPlanEffect.read(.object([
            "kind": .string("soundEffect"), "startWord": .number(0), "endWord": .number(0),
            "query": .string("pop"), "reason": .string("Pop with fade."), "fadeIn": .number(0.05)
        ])))
        let soundOp = try #require(fadedPop.operation(id: "fx-sound-1", clipID: "clip", scope: 0...1,
            anchor: { _ in 2.0..<3.0 }, stickers: []))
        guard case .effect(let sound) = soundOp.action else { Issue.record("expected bundled sound effect"); return }
        #expect(sound.kind == .sound && sound.sound?.source == .bundled && sound.sound?.id == "pop" && sound.fadeInSeconds == 0.05)
    }

    @Test func agentToolDefinitionsInlineEffectSchemasAndIncludeBlurGuidance() throws {
        let shared = try SharedResources.locate()
        let definitions = try HarnessTool.agentDefinitions(shared: shared)
        let data = try JSONEncoder().encode(definitions)
        let raw = try #require(String(data: data, encoding: .utf8))
        #expect(!raw.contains("\"$ref\""))
        let propose = try #require(definitions.first { $0[ai: "name"].aiString == "propose_timeline" })
        let description = try #require(propose[ai: "description"].aiString)
        #expect(description.contains("whoosh, pop and ding") && description.contains("blur"))
    }
}
