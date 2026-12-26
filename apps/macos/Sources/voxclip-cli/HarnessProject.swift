import ArgumentParser
import Foundation
import VoxClipCore
import VoxClipMedia

struct HarnessProject {
    let url: URL
    let id: String

    init(path: String) throws {
        url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        id = try Self.read(url).id
    }

    private static func projectBytes(_ url: URL) throws -> Data {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard url.pathExtension.lowercased() == "voxclip", info.isRegularFile == true, info.isSymbolicLink != true,
              url.resolvingSymlinksInPath() == url else {
            throw HarnessError.invalid("Choose a saved .voxclip project file.")
        }
        return try Data(contentsOf: url)
    }

    private static func read(_ url: URL) throws -> Project { try JSONProjectStore.decode(projectBytes(url)) }

    func call(_ tool: HarnessTool, arguments: JSONValue) async throws -> HarnessResult {
        if tool == .proposeTimeline, case .object(let fields) = arguments, fields["revises"] != nil {
            throw HarnessError.invalid("Revising is only for the in-app chat.")
        }
        _ = try HarnessTimeline.requireObject(arguments, keys: tool.keys)
        let project = try Self.read(url)
        guard project.id == id else { throw HarnessError.invalid("The selected project changed. Restart the connection.") }
        let result = try await HarnessTools.call(tool, arguments: arguments, project: project, shared: nil, projectURL: url,
                                               decodeFrames: HarnessFrameDecoder.decode,
                                               finishedFrames: { [url] project, clipID, times in
                                                   try await HarnessFinishedFrames.draw(Self.finishedRender(project, clipID: clipID, projectURL: url),
                                                                                        project: project, projectURL: url, times: times)
                                               }, check: { project, clipID, names in
                                                   await MediaTimelineCheck.run(project: project, clipID: clipID, names: names, shared: nil, projectURL: url,
                                                                                render: { try await Self.finishedRender($0, clipID: $1, projectURL: url) })
                                               }, chat: false)
        if let proposal = result.proposal { try HarnessInbox.stage(proposal, for: url) }
        return result
    }

    /// A scene tool on the saved project (scene plan package 5): a page made is saved in one atomic write, as
    /// `apply-timeline` saves, unless the file changed meanwhile.
    func scene(_ tool: SceneTool, arguments: JSONValue, host: HarnessSceneHost) async throws -> HarnessResult {
        let original = try Self.projectBytes(url)
        let project = try JSONProjectStore.decode(original)
        guard project.id == id else { throw HarnessError.invalid("The selected project changed. Restart the connection.") }
        let answer = try await SceneTools.call(tool, arguments: arguments, project: project, shared: SharedResources.locate(), host: host)
        if let next = answer.project {
            guard try Self.projectBytes(url) == original else { throw HarnessError.invalid("The project changed while the page was made. Read it again.") }
            try await JSONProjectStore().save(next, to: url)
        }
        return answer.harness
    }

    /// `clipID`'s render, prepared exactly as `voxclip-cli --open PROJECT --clip CLIP --export` prepares it (the clip's own
    /// frame, captions and look), for the finished picture and the check's text-over-face note.
    static func finishedRender(_ project: Project, clipID: String, projectURL: URL) async throws -> RenderRequest {
        do { _ = try CLIWorkflow.style(project.captionSettings(forClip: clipID).styleId) }
        catch { throw HarnessFinishedPicture.Failure.captionStyle }
        let options = try Export.parse(["--clip", clipID])
        return try await CLIWorkflow.prepare(options, input: projectURL.path, checkingOutputs: false, project: project).render
    }

    static func apply(path: String, arguments: JSONValue) async throws -> (applied: [JSONValue], refusals: [JSONValue]) {
        let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        let original = try projectBytes(url)
        var project = try JSONProjectStore.decode(original)
        let timelines = try HarnessTimeline.readSeries(arguments)
        let shared = try SharedResources.locate()
        let cache = DataLocations().cache
        var applied: [JSONValue] = []
        var refusals: [JSONValue] = []
        for (index, timeline) in timelines.enumerated() {
            let position = JSONValue.number(Double(index))
            do {
                let proposal = try HarnessProposal(timeline: timeline, project: project)
                let transcript = timeline.recordingKey.flatMap { HarnessRecording.cachedTranscript($0, cache: cache) }
                let review = try proposal.review(project, shared: shared, recordingTranscript: transcript)
                let clipID = try proposal.clipID(at: 0)
                for operation in review.pending {
                    let kind: String
                    let reason: String
                    switch operation.action {
                    case .music: (kind, reason) = ("generateMusic", HarnessApply.pricedRefusal)
                    case .rewrite: (kind, reason) = ("rewrite", HarnessApply.pricedRefusal)
                    case .asset(let asset) where asset.kind == .illustration:
                        (kind, reason) = ("generateIllustration", HarnessApply.pricedRefusal)
                    case .asset: (kind, reason) = ("findSound", "Only VoxClip can prepare this action.")
                    default: (kind, reason) = (operation.decision.rawValue, "Only VoxClip can prepare this action.")
                    }
                    refusals.append(HarnessApply.refusal(reason, index: position, kind: kind))
                }
                guard review.project != project else {
                    if review.pending.isEmpty { refusals.append(HarnessApply.refusal("The timeline doesn't change the project.", index: position)) }
                    continue
                }
                var next = review.project
                if let key = timeline.recordingKey, let transcript,
                   let index = next.media.spokenSources?.firstIndex(where: { $0.sourceKey == key }) {
                    let source = try HarnessRecording.source(key, in: project)
                    if let primary = try? await JSONProjectStore().resolveSource(for: project, projectURL: url),
                       let recording = JSONProjectStore.recordingURL(source, beside: primary, projectURL: url) {
                        next.media.spokenSources?[index].gainDb = try? await RecordingLoudness.match(
                            primary: primary, project: project, recording: recording, transcript: transcript)
                    }
                    try Task.checkCancellation()
                }
                var changes = Set(review.operations.filter { !review.pending.contains($0) }.map(\.decision.rawValue))
                if timeline.recordingKey != nil { changes.insert("useRecording") }
                if timeline.timelineEditCount > (timeline.recordingKey == nil ? 0 : 1) { changes.insert("timeline") }
                applied.append(.object(["timelineIndex": position, "clipId": .string(clipID), "changes": .array(changes.sorted().map(JSONValue.string))]))
                project = next
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                refusals.append(HarnessApply.refusal(HarnessApply.reason(error), index: position))
            }
        }
        if !applied.isEmpty {
            guard try projectBytes(url) == original else { throw HarnessError.invalid("The project changed. Ask for a new timeline proposal.") }
            try await JSONProjectStore().save(project, to: url)
        }
        return (applied, refusals)
    }
}

extension HarnessResult {
    func writeCLI() throws {
        var result = fields
        if case .array(let entries)? = fields["frames"] {
            // The finished picture lists every asked time; each frame it shows carries its JPEG, in order.
            var shown = images.makeIterator()
            result["frames"] = .array(entries.map { entry in
                guard case .object(var frame) = entry, frame["shown"] != .bool(false), let image = shown.next() else { return entry }
                frame["jpeg"] = .string(image.jpeg)
                return .object(frame)
            })
        } else if !images.isEmpty {
            result["frames"] = try HarnessTools.json(images)
        }
        try HarnessMCP.write(.object(result))
    }
}

struct HarnessProjectOptions: ParsableArguments {
    @Option(help: "Path to one saved .voxclip project.") var project: String
}

struct HarnessTranscript: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "transcript", abstract: "Read a page of a project's timed transcript as JSON.")
    @OptionGroup var scope: HarnessProjectOptions
    @Option var offset = 0
    @Option var limit = 200
    @Option var recordingKey: String?
    func run() async throws {
        var fields: [String: JSONValue] = ["offset": .number(Double(offset)), "limit": .number(Double(limit))]
        fields["recordingKey"] = recordingKey.map(JSONValue.string)
        try await HarnessProject(path: scope.project).call(.readTranscript, arguments: .object(fields)).writeCLI()
    }
}

struct HarnessClips: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "clips", abstract: "List a project's clips as JSON.")
    @OptionGroup var scope: HarnessProjectOptions
    func run() async throws {
        try await HarnessProject(path: scope.project).call(.readClips, arguments: .object([:])).writeCLI()
    }
}

struct HarnessTakes: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "takes", abstract: "Read matched takes across recordings as JSON.")
    @OptionGroup var scope: HarnessProjectOptions
    func run() async throws {
        try await HarnessProject(path: scope.project).call(.readTakes, arguments: .object([:])).writeCLI()
    }
}

struct HarnessDecisions: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "decisions", abstract: "Read a clip's saved decisions as JSON.")
    @OptionGroup var scope: HarnessProjectOptions
    @Option(name: .customLong("clip")) var clipID: String
    func run() async throws {
        try await HarnessProject(path: scope.project).call(.readDecisions, arguments: .object(["clipId": .string(clipID)])).writeCLI()
    }
}

struct HarnessFrames: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "frames",
        abstract: "Read local JPEG frames at project times as JSON: source thumbnails, or a clip's finished picture.")
    @OptionGroup var scope: HarnessProjectOptions
    @Option(name: .customLong("time"), help: "Source seconds. Repeat up to four times.") var times: [Double]
    @Option(help: "source (the default): the recording as filmed. finished: the clip's finished frames.") var picture: String?
    @Option(name: .customLong("clip"), help: "With --picture finished, the clip to draw; it may be left out for a proposal of one clip.")
    var clipID: String?
    @Option(help: "With --picture finished, the staged proposal's id, drawn before anyone keeps it; id#index for one of several timelines on one clip.")
    var proposal: String?
    func run() async throws {
        var fields: [String: JSONValue] = ["times": .array(times.map(JSONValue.number))]
        fields["picture"] = picture.map(JSONValue.string)
        fields["clipId"] = clipID.map(JSONValue.string)
        fields["proposal"] = proposal.map(JSONValue.string)
        try await HarnessProject(path: scope.project).call(.readFrames, arguments: .object(fields)).writeCLI()
    }
}

struct HarnessPropose: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "propose-timeline", abstract: "Read a JSON timeline on stdin and stage it for review in VoxClip.")
    @OptionGroup var scope: HarnessProjectOptions
    func run() async throws {
        try await HarnessProject(path: scope.project).call(.proposeTimeline, arguments: HarnessTimelineInput.read()).writeCLI()
    }
}

private enum HarnessTimelineInput {
    static func read() throws -> JSONValue {
        var bytes = Data()
        while let block = try FileHandle.standardInput.read(upToCount: 8192), !block.isEmpty {
            guard bytes.count + block.count <= HarnessInbox.maximumBytes else { throw HarnessError.invalid("This timeline proposal is too large.") }
            bytes.append(block)
        }
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: bytes) else {
            throw HarnessError.invalid("Read a valid JSON timeline from stdin.")
        }
        return value
    }
}

struct HarnessApply: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "apply-timeline", abstract: "Read a JSON timeline on stdin and apply it to a closed project without spending.")
    @OptionGroup var scope: HarnessProjectOptions

    func run() async throws {
        let result: (applied: [JSONValue], refusals: [JSONValue])
        do { result = try await HarnessProject.apply(path: scope.project, arguments: HarnessTimelineInput.read()) }
        catch { result = ([], [Self.refusal(Self.reason(error))]) }
        try HarnessMCP.write(.object(["applied": .array(result.applied), "refusals": .array(result.refusals)]))
        if result.applied.isEmpty { throw ExitCode(3) }
    }

    static let pricedRefusal = "Priced actions require approval in VoxClip."

    static func refusal(_ reason: String, index: JSONValue? = nil, kind: String? = nil) -> JSONValue {
        var fields: [String: JSONValue] = ["reason": .string(reason)]
        fields["timelineIndex"] = index
        fields["kind"] = kind.map(JSONValue.string)
        return .object(fields)
    }

    static func reason(_ error: any Error) -> String {
        if let refusal = error as? TimelineEditRefusal { return refusal.copy }
        return CLIExecution.redactor().redact(error.localizedDescription)
    }
}

struct HarnessNew: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "new", abstract: "Save a project from a video and its cached transcript.")
    @Option(name: .customLong("open"), help: "Source video.") var input: String
    @Option(help: "Destination .voxclip project.") var out: String
    @Flag(help: "Replace an existing project file.") var force = false

    func run() async throws {
        do {
            let source = URL(fileURLWithPath: input).standardizedFileURL.resolvingSymlinksInPath()
            let output = URL(fileURLWithPath: out).standardizedFileURL
            guard output.pathExtension.lowercased() == "voxclip", output.resolvingSymlinksInPath() != source else {
                throw HarnessError.invalid("Choose a .voxclip output that is not the source video.")
            }
            if let attributes = try? FileManager.default.attributesOfItem(atPath: output.path) {
                guard force else { throw HarnessError.invalid(Self.exists) }
                guard attributes[.type] as? FileAttributeType == .typeRegular else {
                    throw HarnessError.invalid("Choose a regular file for --out.")
                }
            }
            let key = try JSONProjectStore.contentKey(for: source)
            guard let transcript = RecordingTranscriptCache.read(key, cache: DataLocations().cache) else {
                throw HarnessError.invalid("No transcript for this video yet: transcribe it first with voxclip-cli transcribe --open VIDEO --out PROJECT.voxclip.")
            }
            let probe = try await AVMediaProbe().probe(source)
            guard probe.video != nil else { throw HarnessError.invalid("Choose a video for --open.") }
            let project = try CLIWorkflow.imported(source, probe: probe, transcript: transcript, contentKey: key)
            _ = try await JSONProjectStore().saveSnapshot(project, to: output, overwrite: force)
            try HarnessMCP.write(.object(["output": .string(output.path), "words": .number(Double(transcript.words.count))]))
        } catch {
            let reason = (error as? CocoaError)?.code == .fileWriteFileExists ? Self.exists : HarnessApply.reason(error)
            FileHandle.standardError.write(Data((reason + "\n").utf8))
            throw ExitCode(3)
        }
    }

    private static let exists = "The --out file already exists. Use --force to replace it."
}
