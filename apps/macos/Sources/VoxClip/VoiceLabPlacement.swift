import Foundation
import VoxClipCore

/// Pure Voice Lab project placement shared by Rewrite's Use Takes (`EditorModel.applyVoiceLab`) and inline paid
/// versions (`VoiceTakeService` / `PaidVersionService`). Operates solely on an explicit `basis` snapshot and never
/// mutates live editor state.
enum VoiceLabPlacement {
    static func reviewProject(from basis: Project, localCommands: [EditCommand] = []) throws -> Project {
        var changed = basis
        if !localCommands.isEmpty {
            guard var state = try EditState(project: changed) else { throw VoiceLabProjectError.invalidSegment }
            for local in localCommands {
                state = EditReducer.reduce(state, command: local, aiResults: changed.ai.results)
            }
            changed.edits = state.projectEdits
        }
        return changed
    }

    static func apply(to basis: Project, command: VoiceLabEditCommand, scope: VoiceLabOutputScope,
                      localCommands: [EditCommand] = [], videoAssets: [VoiceLabVideoAsset] = [],
                      replacing replacement: RewriteReplacement? = nil) throws -> Project {
        let reviewed = try reviewProject(from: basis, localCommands: localCommands)
        let target = replacement?.removing(from: reviewed) ?? reviewed
        return try command.applying(to: target, outputScope: scope, videoAssets: videoAssets)
    }

    static func apply(to basis: Project, segments: [VoiceLabSegment], assets: [VoiceLabAsset],
                      voice: VoiceLabVoiceReference?, scope: VoiceLabOutputScope,
                      localCommands: [EditCommand] = [], videoAssets: [VoiceLabVideoAsset] = [],
                      wholeClip: WholeClipRevoiceRecord? = nil,
                      replacing replacement: RewriteReplacement? = nil) throws -> Project {
        var changed = try apply(to: basis, command: .acceptAll(segments: segments, assets: assets, voice: voice),
                                scope: scope, localCommands: localCommands, videoAssets: videoAssets,
                                replacing: replacement)
        // A whole-clip revoice's record goes in with its segments, in the same undo step (ADR-R46).
        if let wholeClip {
            changed.voiceLab.wholeClipRevoices = (changed.voiceLab.wholeClipRevoices ?? []) + [wholeClip]
        }
        try VoiceLabProject.validate(changed)
        return changed
    }
}
