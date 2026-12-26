import ArgumentParser
import Foundation
import VoxClipCore
import VoxClipMedia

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

struct HarnessWriteScene: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "write-scene",
                                                    abstract: "Read write_scene's JSON on stdin, check the page and save it into a closed project (needs --scenes).")
    @OptionGroup var scope: HarnessProjectOptions
    @OptionGroup var switches: SceneSwitch

    func run() async throws {
        try await switches.run { try await HarnessScene.run(.writeScene, path: scope.project, arguments: HarnessScene.input()) }
    }
}

struct HarnessEditScene: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "edit-scene",
                                                    abstract: "Read edit_scene's JSON on stdin, check the changed page and save it into a closed project (needs --scenes).")
    @OptionGroup var scope: HarnessProjectOptions
    @OptionGroup var switches: SceneSwitch

    func run() async throws {
        try await switches.run { try await HarnessScene.run(.editScene, path: scope.project, arguments: HarnessScene.input()) }
    }
}

struct HarnessReadScene: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "read-scene", abstract: "Print a clip's graphics as JSON (needs --scenes).")
    @OptionGroup var scope: HarnessProjectOptions
    @Option(help: "The clip.") var clip: String
    @Option(help: "One file of the page.") var file: String?
    @Option(help: "With --file, the byte to go on from.") var offset: Int?
    @OptionGroup var switches: SceneSwitch

    func run() async throws {
        var arguments: [String: JSONValue] = ["clipId": .string(clip)]
        if let file { arguments["file"] = .string(file) }
        if let offset { arguments["offset"] = .number(Double(offset)) }
        try await switches.run { try await HarnessScene.run(.readScene, path: scope.project, arguments: .object(arguments)) }
    }
}

/// The scene tools on a saved project, closed in VoxClip: what the chat's tools answer, the project written in one atomic
/// save after a page is made, as `apply-timeline` saves.
enum HarnessScene {
    /// The most a scene call may weigh on the way in: the tools' 1 MB of text and data, with room for JSON's escapes.
    static let maximumBytes = SceneTools.maximumRequestBytes

    static func input() throws -> JSONValue {
        var bytes = Data()
        while let block = try FileHandle.standardInput.read(upToCount: 65_536), !block.isEmpty {
            guard bytes.count + block.count <= maximumBytes else { throw HarnessError.invalid(SceneTools.tooLarge) }
            bytes.append(block)
        }
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: bytes) else { throw HarnessError.invalid("Read the call's JSON from stdin.") }
        return value
    }

    /// The host for the project at `projectURL`: its finished renders show where the person is, as the export draws it.
    static func host(projectURL: URL) throws -> HarnessSceneHost {
        SceneToolHost.make(locations: DataLocations(), shared: try SharedResources.locate(), projectURL: projectURL,
                           render: { project, clipID in try await HarnessProject.finishedRender(project, clipID: clipID, projectURL: projectURL) })
    }

    /// Answers `tool` on the project at `path`; a refusal goes to stdout as `{"refusal": …}` and exits 3.
    static func run(_ tool: SceneTool, path: String, arguments: JSONValue) async throws {
        let project = try HarnessProject(path: path)
        do {
            try HarnessMCP.write(try await project.scene(tool, arguments: arguments, host: host(projectURL: project.url)).fields.json)
        } catch let error as HarnessError {
            try HarnessMCP.write(.object(["refusal": .string(error.localizedDescription)]))
            throw ExitCode(3)
        }
    }
}

private extension Dictionary where Key == String, Value == JSONValue {
    var json: JSONValue { .object(self) }
}
