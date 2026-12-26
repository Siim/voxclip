import ArgumentParser
import Foundation
import VoxClipCore

extension HarnessTool {
    static let cliTools: [Self] = [.readTranscript, .readClips, .readTakes, .readDecisions, .readFrames, .proposeTimeline]
}

struct HarnessMCP: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mcp", abstract: "Serve local tools over stdio for one saved .voxclip project.")
    @OptionGroup var scope: HarnessProjectOptions
    @OptionGroup var switches: SceneSwitch

    func run() async throws {
        let project = try HarnessProject(path: scope.project)
        let shared = try SharedResources.locate()
        // With --scenes (scene plan package 5) the page tools are listed too, and a call may weigh up to 2 MB.
        let scenes: [SceneTool] = switches.scenes ? [.sceneGuide, .writeScene, .editScene, .readScene] : []
        let pages = try SceneTool.definitions(shared: shared).filter { definition in
            guard case .object(let fields) = definition, case .string(let name)? = fields["name"] else { return false }
            return scenes.contains { $0.rawValue == name }
        }
        let host: HarnessSceneHost? = scenes.isEmpty ? nil : try HarnessScene.host(projectURL: project.url)
        let limit = scenes.isEmpty ? HarnessInbox.maximumBytes : SceneTools.maximumRequestBytes
        let tooLarge = scenes.isEmpty ? "Message is too large." : SceneTools.tooLarge
        var answer: (@Sendable (SceneTool, JSONValue) async throws -> HarnessResult)?
        if let host { answer = { tool, arguments in try await project.scene(tool, arguments: arguments, host: host) } }
        let tools = try HarnessTool.cliTools.map { try $0.definition(shared: shared) } + pages
        let server = HarnessRPC(tools: tools, allowed: HarnessTool.cliTools,
                                instructions: "Read the saved VoxClip project. Only VoxClip can keep edits or run priced actions.",
                                scenes: scenes, sceneDispatch: answer) { tool, arguments in
            try await project.call(tool, arguments: arguments)
        }
        let input = FileHandle.standardInput
        var line = Data()
        var discard = false
        while !Task.isCancelled {
            let block = input.availableData
            if block.isEmpty { break }
            var start = block.startIndex
            while start < block.endIndex {
                let end = block[start...].firstIndex(of: 10) ?? block.endIndex
                let finished = end != block.endIndex
                if !discard && line.count + (end - start) > limit {
                    try Self.write(HarnessRPC.error(.null, code: -32700, tooLarge))
                    discard = true
                    line.removeAll(keepingCapacity: true)
                }
                if !discard { line.append(contentsOf: block[start..<end]) }
                if finished {
                    if !discard, !line.isEmpty, let reply = await server.receive(line) { try Self.write(reply) }
                    line.removeAll(keepingCapacity: true)
                    discard = false
                }
                start = finished ? end + 1 : end
            }
        }
    }

    static func write(_ reply: JSONValue) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(reply)
        data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
    }
}
