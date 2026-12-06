import Foundation

public struct AgentEffectCard: Identifiable, Sendable, Equatable {
    public enum State: String, Sendable { case preview, kept, undone }

    public let turnID: String
    public let changeID: String
    public let path: String
    public let effect: ClipEffect?
    public let motion: MotionCue?
    public let state: State

    public var id: String { path }
    public var clipID: String? { effect?.clipId ?? motion?.clipID }
    public var start: Double { effect?.start ?? motion?.sourceStart ?? 0 }
    public var end: Double { effect?.end ?? motion?.sourceEnd ?? 0 }

    public var title: String {
        switch effect?.kind {
        case .blur: "Blur"
        case .pixelate: "Pixelate"
        case .title, .lowerThird: "Overlay text"
        case .sticker: "Emoji"
        case .sound: "Sound effect"
        default: "Zoom"
        }
    }

    public static func cards(for turn: AgentTurn, in project: Project) -> [Self] {
        turn.changes.flatMap { change in
            change.patch.compactMap { patch in
                guard patch.beforeMissing == true, let tokens = AgentPatchPath.tokens(patch.path), tokens.count == 2,
                      case .key(let root) = tokens[0], case .member(let id) = tokens[1] else { return nil }
                func proposed<Value: Decodable>() -> Value? {
                    guard let data = try? ProjectJSON.encoder().encode(patch.after) else { return nil }
                    return try? ProjectJSON.decoder().decode(Value.self, from: data)
                }
                let effect = root == "clipEffects" ? project.clipEffects.first { $0.id == id } : nil
                let motion = root == "motionCues" ? project.motionCues.first { $0.id == id } : nil
                let savedEffect: ClipEffect? = root == "clipEffects" ? effect ?? proposed() : nil
                let savedMotion: MotionCue? = root == "motionCues" ? motion ?? proposed() : nil
                if let savedEffect {
                    guard [.blur, .pixelate, .title, .lowerThird, .sticker, .sound].contains(savedEffect.kind) else { return nil }
                } else if savedMotion == nil { return nil }
                let state: State = change.state == .undone || (effect == nil && motion == nil) ? .undone
                    : turn.wasKept == true || turn.state == .kept || turn.isIndividuallyKept(patch) ? .kept : .preview
                return Self(turnID: turn.id, changeID: change.id, path: patch.path, effect: savedEffect, motion: savedMotion, state: state)
            }
        }
    }
}
