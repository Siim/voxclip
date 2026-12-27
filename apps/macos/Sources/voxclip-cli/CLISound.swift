import ArgumentParser
import Foundation
import VoxClipCore

/// `voxclip-cli sound add|remove` (package 6c, decision 7): a sound VoxClip makes at a word of a clip, until the chat
/// (package 5) and the screens can.
struct SoundCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "sound", abstract: "Add or remove a sound VoxClip makes: hit, riser, whoosh, tick, pop or chime.",
                                                    subcommands: [SoundAdd.self, SoundRemove.self])
}

struct SoundAdd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "add", abstract: "Give a clip a sound VoxClip makes, at one of its words.",
        discussion: """
        --align start starts the sound where the word starts; --align end ends it there as the clip plays, its cuts and its \
        speed included, so a riser leads into the word. The sound plays its own length and its item on the timeline is at \
        least 0.05 s. As in the app, a sound may run past the clip's end: the export ends it with the clip.
        """)
    @Option(help: "The project file.") var project: String
    @Option(help: "The clip: its number in the project's clip list (1 is the first) or its ID.") var clip: String
    @Option(help: "hit, riser, whoosh, tick, pop or chime.") var kind: String
    @Option(help: "The word's ID.") var word: String
    @Option(help: "start or end: the sound starts where the word starts, or ends there.") var align: String
    @Option(help: "Its length in seconds; by default the kind's own.") var length: Double?
    @Option(parsing: .unconditional, help: "Its level in dB beside the kind's own, -30 to 6; 0 by default.") var gain: Double = 0
    @Flag(help: "Print one final JSON object on stdout.") var json = false

    mutating func validate() throws {
        guard ClipEffect.Sound.Kind(rawValue: kind) != nil else { throw ValidationError("--kind is hit, riser, whoosh, tick, pop or chime.") }
        guard align == "start" || align == "end" else { throw ValidationError("--align is start or end.") }
        if let length, !(length.isFinite && length > 0) { throw ValidationError("--length is a number of seconds above 0.") }
        guard gain.isFinite, ClipEffect.gainRange.contains(gain) else { throw ValidationError("--gain is from -30 to 6 dB.") }
    }

    mutating func run() async throws {
        let options = self
        try await CLIExecution.run(command: "sound add", json: json) {
            let (value, line) = try await CLISound.add(options)
            if !options.json { print(line) }
            return value
        }
    }
}

struct SoundRemove: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "remove", abstract: "Take one of a clip's sounds away.")
    @Option(help: "The project file.") var project: String
    @Option(help: "The clip: its number in the project's clip list (1 is the first) or its ID.") var clip: String
    @Option(help: "The sound's ID, as sound add printed it.") var id: String
    @Flag(help: "Print one final JSON object on stdout.") var json = false

    mutating func run() async throws {
        let options = self
        try await CLIExecution.run(command: "sound remove", json: json) {
            let (value, line) = try await CLISound.remove(options)
            if !options.json { print(line) }
            return value
        }
    }
}

enum CLISound {
    static func add(_ options: SoundAdd) async throws -> (JSONValue, String) {
        let url = URL(fileURLWithPath: options.project).standardizedFileURL
        let (project, loaded) = try await CLIProjectFile.load(url)
        let clip = try CLIScene.clip(options.clip, in: project)
        guard let kind = ClipEffect.Sound.Kind(rawValue: options.kind), let recipe = BuiltInSound(rawValue: options.kind) else {
            throw ValidationError("--kind is hit, riser, whoosh, tick, pop or chime.")
        }
        // The recipe's lengths, up to the longest sound a project holds.
        let lengths = kind.lengthRange.lowerBound...min(kind.lengthRange.upperBound, ClipEffect.maximumSoundSeconds)
        let length = options.length ?? recipe.defaultSeconds
        guard lengths.contains(length) else {
            throw ValidationError("A \(kind.rawValue) in a project is \(seconds(lengths.lowerBound)) to \(seconds(lengths.upperBound)) s long.")
        }
        guard let word = SceneTiming.words(of: project).first(where: { $0.id == options.word }) else {
            throw ValidationError("The project has no word \(options.word).")
        }
        // The word's place as an export of the clip plays it: its cuts, its trims and its speed.
        let timeline = try RenderCallerInputs.timeline(project: project, clipID: clip.id)
        let speed = ClipSpeedTiming(clip: clip.id, in: project, timeline: timeline)
        guard let at = SceneTiming.place(word, cut: Set(project.edits.cutWordIds), timeline: timeline, speed: speed)?.start else {
            throw ValidationError("\(word.id) does not play in clip \(clip.id): it is cut or outside the clip.")
        }
        let start: Double
        if options.align == "start" {
            start = word.start
        } else {
            guard at - length >= -1e-9 else {
                throw ValidationError("A \(seconds(length)) s \(kind.rawValue) ending at \(word.id) would start before the clip: \(word.id) starts \(seconds(at)) s into it.")
            }
            start = timeline.sourceTime(speed.edited(max(0, at - length)))
        }
        let id = ClipEffects.nextID(.sound, existing: Set(project.clipEffects.map(\.id)))
        let settings = ClipEffect.Sound.Settings(lengthSeconds: length, peakDb: recipe.defaultPeakDb)
        let effect = ClipEffect(id: id, clipId: clip.id, kind: .sound, start: start, end: start + max(length, ClipEffect.shortestSoundItemSeconds),
                                sound: .generated(kind, settings: settings, title: kind.rawValue.capitalized), gainDb: options.gain)
        let changed: Project
        do { changed = try ClipEffects.adding([effect], to: project) }
        catch let error as ClipEffectError { throw ValidationError(error.localizedDescription) }
        try await CLIProjectFile.save(changed, to: url, loaded: loaded)
        let line = "Added \(id) to clip \(clip.id): a \(seconds(length)) s \(kind.rawValue) that \(options.align == "start" ? "starts" : "ends") where "
            + "\(word.id) starts, \(seconds(at)) s into the clip."
        return (CLIWorkflow.success("sound add", fields: ["clipId": .string(clip.id), "effectId": .string(id), "kind": .string(kind.rawValue),
                                                         "start": .number(effect.start), "end": .number(effect.end),
                                                         "lengthSeconds": .number(length), "gainDb": .number(options.gain)]), line)
    }

    static func remove(_ options: SoundRemove) async throws -> (JSONValue, String) {
        let url = URL(fileURLWithPath: options.project).standardizedFileURL
        let (project, loaded) = try await CLIProjectFile.load(url)
        let clip = try CLIScene.clip(options.clip, in: project)
        guard project.clipEffects.contains(where: { $0.id == options.id && $0.kind == .sound && $0.clipId == clip.id }) else {
            throw ValidationError("Clip \(clip.id) has no sound \(options.id).")
        }
        let changed: Project
        do { changed = try ClipEffects.removing([options.id], from: project) }
        catch let error as ClipEffectError { throw ValidationError(error.localizedDescription) }
        try await CLIProjectFile.save(changed, to: url, loaded: loaded)
        return (CLIWorkflow.success("sound remove", fields: ["clipId": .string(clip.id), "effectId": .string(options.id)]),
                "Removed \(options.id) from clip \(clip.id).")
    }

    private static func seconds(_ value: Double) -> String { String(format: "%.2f", value) }
}
