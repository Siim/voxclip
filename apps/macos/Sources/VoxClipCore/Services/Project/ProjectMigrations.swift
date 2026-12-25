import Foundation

enum ProjectMigrations {
    static let spokenSourcesVersion = 7
    /// The v8 frame (editing §10.1): cut edges (§5.10), the agent thread (ADR-R55) and clip colour grades (looks spec §8.4)
    /// share it.
    static let frameVersion = 8
    static let agentThreadVersion = frameVersion
    static let colorGradeVersion = frameVersion
    static let recordingNotesVersion = 9
    /// The v10 step (ADR-R60, ADR-R61): every agent-chat field an older reader would refuse. A change row's clip and
    /// previous label, a picture-mark aim, the marked region on footage and motion cues, and a queued chat turn (#112).
    static let agentFieldsVersion = 10
    /// The v11 step (ADR-R64): a clip's scene, and an effect's sound made on the Mac (`source: generated`).
    static let scenesVersion = 11
    static let currentVersion = scenesVersion

    /// The version the fields present need: 11 with a scene or a generated sound, 10 with a v10 field, 9 with recording
    /// notes, 8 with cut edges, an agent thread or a clip's colour grade, 7 with spoken recordings, otherwise none (1);
    /// story parts and timeline edit fields promote on their own.
    static func requiredVersion(_ project: Project) -> Int {
        if usesSceneFields(project) { return scenesVersion }
        if usesAgentFields(project) { return agentFieldsVersion }
        if !project.notes.isEmpty { return recordingNotesVersion }
        if project.agentThread != nil || !project.edits.cutEdges.isEmpty || project.clipControls.contains(where: { $0.colorGrade != nil }) {
            return frameVersion
        }
        return project.media.spokenSources != nil ? spokenSourcesVersion : 1
    }

    /// Whether the project holds a v10 field: a queued chat turn (#112), a change row naming its clip or previous label,
    /// carrying versions (#114) or the creator's decision stamp (#113), a turn aimed at a picture mark or any aim with a mark's
    /// shape or source time (a file another producer wrote may leave them on a clip aim), an Open Context Demo link with an
    /// address or time range, or a marked region on footage or a motion cue.
    static func usesAgentFields(_ project: Project) -> Bool {
        project.agentThread?.turns.contains(where: { turn in
            turn.state == .queued || turn.request.aim.map(hasMarkFields) == true ||
                turn.offers.contains(where: { $0.musicShape != nil }) || turn.links?.contains(where: \.hasContextDemoFields) == true ||
                turn.changes.contains {
                    $0.clipId != nil || $0.previousLabel != nil || $0.alternates != nil || $0.chosenAlternate != nil || $0.decidedAt != nil
                }
        }) == true ||
            project.media.footage.contains(where: { $0.region != nil }) || project.motionCues.contains(where: { $0.region != nil })
    }

    /// Whether the project holds a v11 field: a scene, or a sound effect made on the Mac.
    static func usesSceneFields(_ project: Project) -> Bool {
        !project.scenes.isEmpty || project.clipEffects.contains { $0.sound?.source == .generated }
    }

    private static func hasMarkFields(_ aim: AgentAim) -> Bool { aim.kind == .mark || aim.shape != nil || aim.sourceSeconds != nil }

    /// The version written: raised to `requiredVersion`; lowered from 11 or 10 once their fields are gone, to 10 with a
    /// v10 field, 9 with recording notes and otherwise to the v8 frame; lowered from 9 to the v8 frame once the notes are
    /// gone; and lowered from 7 or 8 to 7 with spoken recordings and otherwise to 6, the timeline edit version every v7 or
    /// v8 project already meets.
    static func writtenVersion(_ project: Project) -> Int {
        let required = requiredVersion(project)
        if (1..<required).contains(project.schemaVersion) { return required }
        if project.schemaVersion == scenesVersion && required < scenesVersion { return max(required, frameVersion) }
        if project.schemaVersion == agentFieldsVersion && required < agentFieldsVersion { return max(required, frameVersion) }
        if project.schemaVersion == recordingNotesVersion && required < recordingNotesVersion { return frameVersion }
        if project.schemaVersion >= spokenSourcesVersion, project.schemaVersion > required { return max(required, TimelineEditFields.version) }
        return project.schemaVersion
    }

    /// The project at `writtenVersion`, upgraded to the v4 shape when it rises past 3.
    static func framed(_ project: Project, minimumVersion: Int = 1) throws -> Project {
        let written = writtenVersion(project)
        let needsVoiceLabReview = written == 2 && !project.voiceLab.segments.isEmpty
        let version = (1..<minimumVersion).contains(written) && !needsVoiceLabReview ? minimumVersion : written
        guard version != project.schemaVersion else { return project }
        var result = project.schemaVersion < 4 ? try ContextDemoProject.upgradeToV4(project) : project
        result.schemaVersion = version
        return result
    }

    static func forWriting(_ project: Project, minimumVersion: Int = 1) throws -> Project {
        try StoryClips.forWriting(TimelineEditFields.promoting(framed(project, minimumVersion: minimumVersion)))
    }

    static func checkVersion(_ value: JSONValue, maximumSupportedVersion: Int = currentVersion) throws {
        guard case .object(let object) = value else { try ProjectValidation.fail("expected object") }
        for key in ["format", "schemaVersion"] where object[key] == nil { try ProjectValidation.fail("missing required field", at: key) }
        guard object["format"] == .string("voxclip-project") else { try ProjectValidation.fail("invalid value", at: "format") }
        guard case .number(let version) = object["schemaVersion"], version.isFinite, version.rounded(.towardZero) == version else {
            try ProjectValidation.fail("expected an integer", at: "schemaVersion")
        }
        if version > Double(maximumSupportedVersion) { throw VoxClipError.projectTooNew }
        switch version {
        case 1...Double(currentVersion): return
        default: try ProjectValidation.fail("no migration exists before schema version 1", at: "schemaVersion")
        }
    }
}
