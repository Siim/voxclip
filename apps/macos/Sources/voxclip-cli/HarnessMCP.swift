import ArgumentParser
import Foundation
import VoxClipCore

extension HarnessTool {
    static let cliTools: [Self] = [.readTranscript, .readClips, .readTakes, .readDecisions, .readFrames, .proposeTimeline]
}

struct HarnessMCP: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mcp", abstract: "Serve local tools over stdio for one saved .voxclip project.")
    @OptionGroup var scope: HarnessProjectOptions

    func run() async throws {
        let project = try HarnessProject(path: scope.project)
        let shared = try SharedResources.locate()
        let server = HarnessRPC(tools: try HarnessTool.cliTools.map { try $0.definition(shared: shared) },
                                allowed: HarnessTool.cliTools,
                                instructions: "Read the saved VoxClip project. Only VoxClip can keep edits or run priced actions.") { tool, arguments in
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
                if !discard && line.count + (end - start) > HarnessInbox.maximumBytes {
                    try Self.write(HarnessRPC.error(.null, code: -32700, "Message is too large."))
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
