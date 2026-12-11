import Foundation

public struct AgentEffectCard: Identifiable, Sendable, Equatable {
    public enum State: String, Sendable { case preview, kept, undone, changed, removed }

    public let turnID: String
    public let changeID: String
    public let path: String
    public let effect: ClipEffect?
    public let motion: MotionCue?
    public let state: State
    public private(set) var catalogueLook: CatalogueLook? = nil

    public struct CatalogueLook: Sendable, Equatable {
        public let id: String
        public let amount: Int
        let clipID: String
        let spans: [TimeRange]
        let paths: [String]
    }

    public var id: String { path }
    public var clipID: String? { effect?.clipId ?? motion?.clipID ?? catalogueLook?.clipID }
    public var start: Double { effect?.start ?? motion?.sourceStart ?? catalogueLook?.spans.first?.start ?? 0 }
    public var end: Double { effect?.end ?? motion?.sourceEnd ?? catalogueLook?.spans.last?.end ?? 0 }
    var patchPaths: [String] { catalogueLook?.paths ?? [path] }

    public var actionReason: String? {
        switch state {
        case .changed: "This effect changed outside the chat."
        case .removed: "This effect was removed outside the chat."
        case .undone: "This effect was undone."
        case .preview, .kept: nil
        }
    }

    public var title: String {
        if catalogueLook != nil { return "Look" }
        return switch effect?.kind {
        case .blur: "Blur"
        case .pixelate: "Pixelate"
        case .title, .lowerThird: "Overlay text"
        case .sticker: "Emoji"
        case .sound: "Sound effect"
        case .colourLook: "Look"
        case .motionTemplate: "Motion template"
        default: "Zoom"
        }
    }

    public static func actionable(_ card: Self, in project: Project) -> Self? {
        guard let turn = project.agentThread?.turns.first(where: { $0.id == card.turnID }) else { return nil }
        return cards(for: turn, in: project).first { $0.path == card.path && $0.actionReason == nil }
    }

    public static func cards(for turn: AgentTurn, in project: Project) -> [Self] {
        turn.changes.flatMap { change in
            change.patch.compactMap { patch -> Self? in
                guard patch.beforeMissing == true, let tokens = AgentPatchPath.tokens(patch.path), tokens.count == 2,
                      case .key(let root) = tokens[0], case .member(let id) = tokens[1] else { return nil }
                func proposed<Value: Decodable>() -> Value? {
                    guard let data = try? ProjectJSON.encoder().encode(patch.after) else { return nil }
                    return try? ProjectJSON.decoder().decode(Value.self, from: data)
                }
                func wireValue<Value: Encodable>(_ value: Value) -> JSONValue? {
                    guard let data = try? ProjectJSON.encoder().encode(value) else { return nil }
                    return try? ProjectJSON.decoder().decode(JSONValue.self, from: data)
                }
                let liveEffect = root == "clipEffects" ? project.clipEffects.first { $0.id == id } : nil
                let liveMotion = root == "motionCues" ? project.motionCues.first { $0.id == id } : nil
                let proposedEffect: ClipEffect? = root == "clipEffects" ? proposed() : nil
                let proposedMotion: MotionCue? = root == "motionCues" ? proposed() : nil
                guard proposedEffect != nil || proposedMotion != nil else { return nil }
                if let proposedEffect {
                    guard [.blur, .pixelate, .title, .lowerThird, .sticker, .sound, .colourLook, .motionTemplate].contains(proposedEffect.kind) else { return nil }
                }
                let matchesProposal = (liveEffect.flatMap(wireValue) == patch.after) || (liveMotion.flatMap(wireValue) == patch.after)
                let state: State = if liveEffect == nil && liveMotion == nil {
                    change.state == .undone ? .undone : .removed
                } else if change.state == .undone || !matchesProposal {
                    .changed
                } else if turn.wasKept == true || turn.state == .kept || turn.isIndividuallyKept(patch) {
                    .kept
                } else {
                    .preview
                }
                let displayedEffect = state == .changed || liveEffect == nil ? proposedEffect : liveEffect
                let displayedMotion = state == .changed || liveMotion == nil ? proposedMotion : liveMotion
                return Self(turnID: turn.id, changeID: change.id, path: patch.path, effect: displayedEffect, motion: displayedMotion, state: state)
            } + catalogueCards(for: change, turn: turn, in: project)
        }
    }

    private static func catalogueCards(for change: AgentChange, turn: AgentTurn, in project: Project) -> [Self] {
        let clips = Dictionary(grouping: change.patch.compactMap { patch -> (String, AgentPatch)? in
            guard let clip = catalogueLookClip(patch) else { return nil }
            return (clip, patch)
        }, by: \.0)
        guard !clips.isEmpty, let data = try? ProjectJSON.encoder().encode(project.clipControls),
              let controls = try? ProjectJSON.decoder().decode(JSONValue.self, from: data) else { return [] }
        let live: JSONValue = .object(["clipControls": controls])
        return clips.keys.sorted().compactMap { clipID in
            let patches = clips[clipID, default: []].map(\.1)
            guard let first = patches.first else { return nil }
            var before = live
            let matches = (try? patches.reversed().forEach { try AgentPatchPath.apply($0, to: &before, reverse: true) }) != nil
            let clip = project.edits.clips.first { $0.id == clipID }
            let state: State = if change.state == .undone { .undone }
                else if clip == nil { .removed }
                else if !matches { .changed }
                else if turn.wasKept == true || turn.state == .kept || patches.allSatisfy(turn.isIndividuallyKept) { .kept }
                else { .preview }
            var shown = live
            if !matches { try? patches.forEach { try AgentPatchPath.apply($0, to: &shown, reverse: false, force: true) } }
            let wire = shown[ai: "clipControls"].aiArray.first { $0[ai: "clipId"].aiString == clipID } ?? .null
            let (id, amount) = catalogueValues(wire)
            let spans = clip.map { StoryClips.times($0, words: ProjectClock.build(project).words) } ?? []
            var card = Self(turnID: turn.id, changeID: change.id, path: first.path, effect: nil, motion: nil, state: state)
            card.catalogueLook = .init(id: id, amount: amount, clipID: clipID, spans: spans, paths: patches.map(\.path))
            return card
        }
    }

    static func catalogueLookClip(_ patch: AgentPatch) -> String? {
        guard let tokens = AgentPatchPath.tokens(patch.path), tokens.count >= 2, tokens[0] == .key("clipControls"),
              case .member(let clipID) = tokens[1] else { return nil }
        if tokens.count == 2 {
            return catalogueValues(patch.before) != catalogueValues(patch.after) ? clipID : nil
        }
        return [.key("look"), .key("colorAdjustments"), .key("colorGrade")].contains(tokens[2]) &&
            !tokens.dropFirst(3).starts(with: [.key("fix")]) ? clipID : nil
    }

    private static func catalogueValues(_ wire: JSONValue) -> (String, Int) {
        let grade = wire[ai: "colorGrade"]
        return (grade[ai: "preset"].aiString ?? wire[ai: "look"].aiString ?? "original", grade[ai: "amount"].aiInt ?? 100)
    }
}
