import ArgumentParser
import Foundation
import VoxClipCore

/// The scene tools' one switch on the command line (scene plan package 5): off unless `--scenes` is given.
struct SceneSwitch: ParsableArguments {
    @Flag(help: "Turn on graphics written as a page; they are off in every build.") var scenes = false

    /// Runs `work` with the switch on, or refuses without `--scenes`.
    func run<T>(_ work: () async throws -> T) async throws -> T {
        guard scenes else { throw ValidationError("Graphics written as a page are switched off: add --scenes.") }
        return try await AgentScenes.$override.withValue(true) { try await work() }
    }
}

struct HarnessSceneGuide: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "scene-guide",
                                                    abstract: "Print the page contract and the director's rules as JSON (needs --scenes).")
    @OptionGroup var switches: SceneSwitch

    func run() async throws {
        try await switches.run { try HarnessMCP.write(SceneTools.guide(arguments: .object([:]), shared: SharedResources.locate())) }
    }
}
