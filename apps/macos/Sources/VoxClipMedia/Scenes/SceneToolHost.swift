import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VoxClipCore
import VoxClipSceneClient

/// The one place a page is made (scene plan package 5): the folder is put together in scratch, checked on every shape it
/// has data for, and only when nothing is wrong stored under its digest and allowed on this Mac. The chat and the command
/// line both make pages here; nothing else writes a scene's folder.
public enum SceneToolHost {
    /// How a page's pictures were made, kept beside its folder (never inside it, never shown to the model): the grey card
    /// stands in for every picture that is the creator's own, and for every picture without a record.
    public struct PictureRecord: Codable, Sendable, Equatable {
        public var pictures: [String: ScenePictureChoice.Kind.RawValue]
    }

    /// `render` builds a clip's finished render as the host's export does; with it, the answers say where the person is.
    /// Measuring opens the files of the project saved at `projectURL` as the finished look does (`HarnessMedia.binding`,
    /// review 5, cause 6).
    public static func make(locations: DataLocations, shared: SharedResources,
                            helper: @escaping @Sendable () throws -> URL = { try SceneHelper.locate() }, projectURL: URL? = nil,
                            render: (@Sendable (Project, String) async throws -> RenderRequest)? = nil) -> HarnessSceneHost {
        let assets = SceneAssets(locations: locations)
        var measure: (@Sendable (Project, String) async throws -> [ScenePersonNote])?
        if let render {
            measure = { @Sendable project, clipID in
                try await Self.person(project, clipID: clipID) { project, clipID in
                    let request = try await render(project, clipID)
                    return try await MediaIO.run { try HarnessMedia.binding(request, project: project, projectURL: projectURL) }
                }
            }
        }
        var host = HarnessSceneHost(files: { digest in try textFiles(assets.check(digest)) },
                                pictures: { project, clipID in try choices(project, clipID: clipID, root: locations.root) },
                                make: { draft, project in
                                    try await make(draft, project: project, assets: assets, root: locations.root, shared: shared,
                                                   helper: try helper())
                                },
                                person: measure)
        // The facts of a track the app holds, measured once and kept beside it (step 5).
        host.musicFacts = { asset in try await MusicFactsReader.facts(for: asset, in: locations) }
        return host
    }

    /// Where the person is in `clipID`'s finished pictures (lead, step 4): the middle picture of each beat of its graphics,
    /// drawn as the finished picture is, or four pictures across a clip without graphics. Only those pictures are drawn and
    /// masked, never the whole clip.
    static func person(_ project: Project, clipID: String, render: @Sendable (Project, String) async throws -> RenderRequest) async throws -> [ScenePersonNote] {
        let request = try await render(project, clipID)
        var probes: [(beat: String?, name: String?, seconds: Double)] = []
        if let scene = request.scene {
            let names = Dictionary((ProjectScenes.scene(of: clipID, in: project)?.beats ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            probes = scene.beats.map { ($0.id, names[$0.id], ($0.start + $0.end) / 2) }
        } else {
            let duration = request.speedTiming.rendered(request.timeline.duration)
            probes = (0..<4).map { (nil, nil, duration * (Double($0) + 0.5) / 4) }
        }
        guard !probes.isEmpty else { return [] }
        let page = request.scene.map { PixelSize(width: $0.width, height: $0.height) } ?? request.output.size
        let graph = try await CompositionBuilder().build(request, pictureOnly: true)
        let capturer = try ClipStillCapturer(graph)
        var notes: [ScenePersonNote] = []
        for probe in probes {
            try Task.checkCancellation()
            let still = try await capturer.frame(at: probe.seconds)
            let measured = try await ScenePersonNotes.measure(try await still.pictureMeasure())
            func box(_ rect: ClipEffect.Rect) -> [Int] {
                [Int((rect.x * Double(page.width)).rounded()), Int((rect.y * Double(page.height)).rounded()),
                 Int((rect.width * Double(page.width)).rounded()), Int((rect.height * Double(page.height)).rounded())]
            }
            notes.append(.init(beat: probe.beat, name: probe.name, seconds: still.renderedTime.seconds, page: page,
                               face: measured.face.map(box), beside: measured.beside.map(box), over: measured.over.map(box),
                               overCaptionsHidden: measured.overCaptionsHidden.map(box), hidden: measured.hidden,
                               overFace: measured.overFace, overForehead: measured.overForehead))
        }
        return withExtendedLifetime(graph) { notes }
    }

    /// The record of `digest`'s pictures, or nil when it has none (every picture then counts as the creator's own).
    public static func record(_ digest: String, assets: SceneAssets) -> PictureRecord? {
        guard let data = try? Data(contentsOf: recordURL(digest, assets: assets)) else { return nil }
        return try? JSONDecoder().decode(PictureRecord.self, from: data)
    }

    static func recordURL(_ digest: String, assets: SceneAssets) -> URL { assets.root.appendingPathComponent("\(digest).pictures.json") }

    /// The text files of a stored page, as read_scene and edit_scene see them. A drawing (SVG) is the creator's own unless
    /// the page's record says the model wrote it, and is never shown (review 5, cause 2).
    static func textFiles(_ folder: URL) throws -> [String: Data] {
        let read = try SceneFolder.read(folder, limits: .standard)
        let record = Self.record(folder.lastPathComponent, assets: SceneAssets(root: folder.deletingLastPathComponent()))
        return Dictionary(read.files.filter { file in
            SceneToolArguments.textExtensions.contains(URL(fileURLWithPath: file.path, isDirectory: false).pathExtension)
                && (!SceneLookCard.isPicture(file.path) || record?.pictures[file.path] == ScenePictureChoice.Kind.illustration.rawValue)
        }.map { ($0.path, $0.data) }, uniquingKeysWith: { first, _ in first })
    }

    /// The folder of a page this Mac allows, read and checked against its digest (review 5, cause 2): the only base a
    /// look's grey twin or an edit is made from. Otherwise the preview's refusal, in its words.
    static func allowedFolder(_ digest: String, assets: SceneAssets) throws -> SceneFolder {
        guard assets.isAllowed(digest) else { throw HarnessError.invalid(SceneFrames.needsOK) }
        do {
            let folder = try SceneFolder.read(try assets.check(digest), limits: .standard)
            guard folder.digest == digest else { throw SceneAssetProblem.changed }
            return folder
        } catch let problem as SceneAssetProblem {
            throw HarnessError.invalid(problem.description)
        } catch let error as SceneError {
            throw HarnessError.invalid(SceneAssetProblem.invalid("\(error)").description)
        }
    }

    /// A picture the clip may use and where its bytes are: an illustration's PNG, or one of the creator's own stills, read
    /// as the renderer reads it.
    struct Source {
        enum Origin { case illustration(URL), own(ContextDemoAsset, projectID: String, root: URL) }
        let choice: ScenePictureChoice
        let origin: Origin
    }

    static func sources(_ project: Project, clipID: String, root: URL) -> [Source] {
        var sources: [Source] = []
        let illustrations = ClipEffectsRenderInput.imageRoot(dataRoot: root)
        for effect in project.clipEffects where effect.clipId == clipID && effect.kind == .illustration {
            guard let file = effect.imageFile, let size = pngSize(illustrations.appendingPathComponent(file)) else { continue }
            sources.append(.init(choice: .init(id: effect.id, kind: .illustration, width: size.width, height: size.height),
                                 origin: .illustration(illustrations.appendingPathComponent(file))))
        }
        for asset in project.contextDemo?.assets ?? [] {
            sources.append(.init(choice: .init(id: asset.id, kind: .own, width: asset.pixelWidth, height: asset.pixelHeight),
                                 origin: .own(asset, projectID: project.id, root: root)))
        }
        return sources
    }

    static func choices(_ project: Project, clipID: String, root: URL) throws -> [ScenePictureChoice] {
        sources(project, clipID: clipID, root: root).map(\.choice)
    }

    static func pngSize(_ url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (width, height)
    }

    /// A PNG of `source` at its own size: an illustration's own PNG, a regular file and not a link, unchanged while it is
    /// read (`HarnessMedia`'s rule for the finished picture); or the first frame of one of the creator's stills, copied
    /// through the renderer's own check first (`ContextDemoCompositionAssets`: its place, a regular file with one link, its
    /// size and its SHA-256), so a picture that was swapped, linked or belongs to another project is never read.
    static func png(_ source: Source, scratch: URL) async throws -> Data {
        let still: URL
        let lease: ContextDemoCompositionLease
        switch source.origin {
        case .illustration(let file):
            guard let identity = HarnessMedia.identity(of: file) else { throw HarnessError.invalid("Picture \(source.choice.id) is missing. Make it again in VoxClip.") }
            let data = try Data(contentsOf: file)
            try HarnessMedia.requireUnchanged([file: identity])
            return data
        case .own(let asset, let projectID, let root):
            do {
                lease = try await ContextDemoCompositionAssets.prepare([asset], projectId: projectID, root: root, scratchRoot: scratch)
            } catch is CancellationError { throw CancellationError() } catch {
                throw HarnessError.invalid("Picture \(source.choice.id) couldn't be read: it changed or is missing. Capture it again in VoxClip.")
            }
            guard let url = lease.urls[asset.id] else { throw HarnessError.invalid("Picture \(source.choice.id) couldn't be read.") }
            still = url
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: still))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: .zero).image
        guard image.width == source.choice.width, image.height == source.choice.height else {
            throw HarnessError.invalid("Picture \(source.choice.id) couldn't be read at its own size.")
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw HarnessError.invalid("Picture \(source.choice.id) couldn't be written.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw HarnessError.invalid("Picture \(source.choice.id) couldn't be written.") }
        return withExtendedLifetime(lease) { data as Data }
    }

    /// The scene's data for `shape` as the page gets it on the clip's whole time: every beat that plays with its start
    /// and end in rendered seconds, the rest as written.
    static func timed(_ scene: ProjectScene, shape: ClipShape, beats: [SceneBeatTime]) -> JSONValue? {
        guard case .object(var data) = scene.variant(for: shape) else { return nil }
        let times = Dictionary(beats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if case .array(let entries)? = data["beats"] {
            data["beats"] = .array(entries.compactMap { entry in
                guard case .object(var fields) = entry, case .string(let id)? = fields["id"], let time = times[id] else { return nil }
                fields["start"] = .number(time.start); fields["end"] = .number(time.end)
                return .object(fields)
            })
        }
        return .object(data)
    }

    static func make(_ draft: SceneDraft, project: Project, assets: SceneAssets, root: URL, shared: SharedResources,
                     helper: URL) async throws -> SceneMade {
        let manager = FileManager.default
        let staging = manager.temporaryDirectory.appendingPathComponent("voxclip-scene-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }
        func put(_ data: Data, _ name: String) throws {
            let url = staging.appendingPathComponent(name)
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        var record = PictureRecord(pictures: [:])
        if let base = draft.base {
            let folder: SceneFolder
            do { folder = try allowedFolder(base, assets: assets) } catch let refusal as HarnessError { return .refused(report: refusal.localizedDescription) }
            for file in folder.files { try put(file.data, file.path) }
            record = Self.record(base, assets: assets) ?? record
        }
        for (name, text) in draft.files {
            try put(Data(text.utf8), name)
            // A drawing the model wrote is its own: the look shows it, read_scene reads it.
            if SceneLookCard.isPicture(name) { record.pictures[name] = ScenePictureChoice.Kind.illustration.rawValue }
        }
        let sources = Dictionary(sources(project, clipID: draft.scene.clipId, root: root).map { ($0.choice.id, $0) }, uniquingKeysWith: { first, _ in first })
        for picture in draft.pictures {
            try Task.checkCancellation()
            guard let source = sources[picture.id] else { throw HarnessError.invalid("Picture \(picture.id) is gone from the clip.") }
            try put(try await png(source, scratch: manager.temporaryDirectory), picture.name)
            record.pictures[picture.name] = source.choice.kind.rawValue
        }
        for font in draft.fonts { try put(try Data(contentsOf: shared.root.appendingPathComponent("fonts/" + font.file)), font.name) }
        switch try await admit(staging, scene: draft.scene, project: project, assets: assets, helper: helper, check: draft.check, record: record) {
        case .refused(let report): return .refused(report: report)
        case .admitted(let digest, let report, _): return .made(digest: digest, report: report)
        }
    }

    /// What `admit` did with a page: refused, in the checker's or the project's words, or stored, allowed and placed.
    public enum Admission: Sendable, Equatable {
        case refused(report: String)
        /// The folder's digest, each shape's report, and the project with the scene as the clip's graphics.
        case admitted(digest: String, report: String, project: Project)
    }

    /// The one way a page folder becomes a clip's graphics (lead, steps 2 and 4b): the chat's write_scene and edit_scene
    /// and `voxclip-cli scene add` all come through here. In order, refused at the first step that fails, with nothing
    /// stored or allowed: the scene as a `SceneEdit` on `project` (its clip, its beats' words, each shape's beats, the
    /// file rules), the checker on every shape that has data at the clip's clock (`check`), then the folder stored by its
    /// digest, allowed on this Mac, and the record of its pictures beside it. The caller saves the project: the command
    /// line writes the file; the chat places the scene on the project as it is when the check ends, as a change row.
    public static func admit(_ folder: URL, scene: ProjectScene, project: Project, assets: SceneAssets, helper: URL,
                             check: SceneDraft.Check = .everything, record: PictureRecord? = nil) async throws -> Admission {
        let digest: String
        do { digest = try SceneAssets.digest(of: folder) } catch let problem as SceneAssetProblem { return .refused(report: problem.description) }
        var scene = scene
        scene.asset = digest
        let placed: Project
        do {
            placed = try ProjectScenes.apply(ProjectScenes.scene(of: scene.clipId, in: project) == nil ? .add(scene) : .replace(scene), to: project).project
        } catch let refusal as SceneEditRefusal { return .refused(report: refusal.copy) }
        let staging = folder

        // The clip's clock as preview and export give it: its timeline, speed and timed speeds, at the project's frame rate.
        let clock = try MusicBedClock.of(project: project, clipId: scene.clipId)
        let fps = OutputSizing.frameRate(of: project)
        let duration = clock.timing.rendered(clock.timeline.duration)
        // The writer's count (`RenderFrames`), as the render's scene counts its frames.
        let frameCount = RenderFrames.count(renderedSamples: clock.timing.renderedSamples(of: clock.timeline), sampleRate: clock.timeline.sampleRate,
                                            fps: fps)
        let beats = SceneTiming.beats(scene, words: SceneTiming.words(of: project), cut: Set(project.edits.cutWordIds),
                                      timeline: clock.timeline, speed: clock.timing, duration: duration, fps: fps)
        // The page is checked as the renderer draws it (review 5, cause 3): each group of beats by itself, from its own frame
        // 0, with its own data and frame count (`SceneTiming.groups`). The frames and values one check takes are shared out
        // among the groups. A quick edit checks only the groups with a changed beat, each changed beat at its own first,
        // middle and last frame, without the pass that changes values one by one.
        let changed: Set<String>? = if case .beats(let ids) = check { ids } else { nil }
        var lines: [String] = []
        var problems: [(shape: String, report: SceneCheckReport)] = []
        for shape in scene.shapes {
            try Task.checkCancellation()
            guard let found = SceneTiming.groups(scene, shape: shape, beats: beats, fps: fps, frameCount: frameCount),
                  let empty = timed(scene, shape: shape, beats: []) else { continue }
            // A page none of whose beats plays is still opened once, on its data without beats.
            let groups = found.isEmpty ? [SceneGroup(frames: 0..<1, beats: [], data: try SceneTiming.encoded(empty))] : found
            let checks = groups.enumerated().compactMap { index, group -> (index: Int, group: SceneGroup, frames: [Int]?)? in
                guard let changed else { return (index, group, nil) }
                let frames = Array(Set(group.beats.filter { changed.contains($0.id) }.flatMap { Self.sample($0, fps: fps) })).sorted()
                return frames.isEmpty ? nil : (index, group, frames)
            }
            if checks.isEmpty { lines.append("\(shape.rawValue): Nothing drawn changed."); continue }
            var options = SceneCheckOptions()
            options.sampleFrames = max(2, Int((Double(options.sampleFrames) / Double(groups.count)).rounded(.up)))
            options.maxValues = changed == nil ? max(4, Int((Double(options.maxValues) / Double(groups.count)).rounded(.up))) : 0
            var reports: [(name: String, beats: [SceneBeatTime], frames: [Int]?, report: SceneCheckReport)] = []
            for item in checks {
                let name = groups.count == 1 ? shape.rawValue
                    : "\(shape.rawValue), group \(item.index + 1) of \(groups.count) (clip frames \(item.group.frames.lowerBound) to \(item.group.frames.upperBound - 1))"
                options.frames = item.frames
                let spec = SceneSpec(folder: staging, width: shape.size.width, height: shape.size.height, fps: fps, frameCount: item.group.frames.count,
                                     sceneJSON: item.group.data, layers: scene.layers.compactMap { SceneLayer(rawValue: $0.rawValue) })
                reports.append((name, item.group.beats, item.frames, await SceneChecker.check(spec, helper: helper, options: options)))
                try Task.checkCancellation()
            }
            // A value outside the beats is drawn with every group: it is unused only when no group uses it, and said once.
            let unusedInEach = reports.map { Set($0.report.findings.compactMap(Self.sharedUnused)) }
            let unused = unusedInEach.dropFirst().reduce(unusedInEach.first ?? []) { $0.intersection($1) }
            for index in reports.indices {
                reports[index].report.findings.removeAll { finding in
                    Self.sharedUnused(finding).map { !unused.contains($0) || index > 0 } ?? false
                }
            }
            if let failed = reports.first(where: { !$0.report.passed }) { problems.append((failed.name, failed.report)); continue }
            for item in reports {
                lines.append("\(item.name): \(short(item.report))")
                if let frames = item.frames, frames.count > SceneCheckOptions.maxFrames {
                    lines.append("\(item.name): \(frames.count - SceneCheckOptions.maxFrames) frames of the changed beats were not checked; a check takes \(SceneCheckOptions.maxFrames).")
                }
                lines += smallText(item.report, beats: item.beats, scene: scene, shape: shape, fps: fps, named: scene.shapes.count > 1)
            }
        }
        if let first = problems.first {
            return .refused(report: refusal(first.shape, first.report, more: problems.count - 1))
        }
        do {
            guard try assets.store(staging) == digest else { return .refused(report: "The folder changed while VoxClip stored it. Add it again.") }
            try assets.allow(digest)
        } catch let problem as SceneAssetProblem { return .refused(report: problem.description) }
        if let record, !record.pictures.isEmpty {
            try JSONEncoder().encode(record).write(to: recordURL(digest, assets: assets), options: .atomic)
        }
        return .admitted(digest: digest, report: lines.joined(separator: "\n") + (changed == nil ? "" : "\nValues not checked again: only the frames of the changed beats."),
                         project: placed)
    }

    /// A size to aim for (lead, after step 6): a beat whose biggest text is under a sixth of the picture's width, 180 px at
    /// 1080, is small on a phone. A note after the page passed, never an error; a beat the check didn't draw isn't named.
    static func smallText(_ report: SceneCheckReport, beats: [SceneBeatTime], scene: ProjectScene, shape: ClipShape, fps: Double,
                          named: Bool) -> [String] {
        guard let biggest = report.biggestText else { return [] }
        let least = Double(shape.size.width) / 6
        return beats.compactMap { beat in
            let inside = biggest.filter { Double($0.key) / fps >= beat.start && Double($0.key) / fps < beat.end }.map(\.value)
            guard let size = inside.max(), size < least else { return nil }
            let name = PageText.quote(scene.beats.first { $0.id == beat.id }?.name ?? beat.id)
            return "\(named ? "\(shape.rawValue): " : "")Beat \(name): its biggest text is \(Int(size.rounded())) px high, small on a phone."
        }
    }

    /// The path of a value outside the beats that a check found unused, or nil.
    static func sharedUnused(_ finding: SceneCheckFinding) -> String? {
        guard finding.code == "unusedValue", let path = finding.path, path != "beats", !path.hasPrefix("beats["), !path.hasPrefix("beats.") else { return nil }
        return path
    }

    /// A changed beat's own first, middle and last frame, in the frames of its group (review 5, cause 3).
    static func sample(_ beat: SceneBeatTime, fps: Double) -> [Int] {
        let lower = Int((beat.start * fps).rounded()), upper = max(lower + 1, Int((beat.end * fps).rounded()))
        return [lower, (lower + upper - 1) / 2, upper - 1]
    }

    /// The report as the model reads it when nothing is wrong: the warnings, then what was checked.
    static func short(_ report: SceneCheckReport) -> String {
        let warnings = report.findings.filter { $0.severity == .warning }.prefix(3).map { "Warning: \($0.message)" }
        return (["Passes."] + warnings + [report.coverage]).joined(separator: " ")
    }

    /// The checker's report, short, with the first fix that matters first.
    static func refusal(_ shape: String, _ report: SceneCheckReport, more shapes: Int) -> String {
        let errors = report.findings.filter { $0.severity == .error }
        var lines = [PageText.notice, "Nothing was proposed: the page has problems at \(shape)."]
        if let first = errors.first { lines.append("Fix this first: \(first.message)") }
        else if !report.complete { lines.append("The check did not finish\(report.stoppedBecause.map { ": " + $0 } ?? ".")") }
        lines += errors.dropFirst().prefix(4).map { "Also: \($0.message)" }
        if errors.count > 5 { lines.append("And \(errors.count - 5) more.") }
        if shapes > 0 { lines.append("\(shapes) other shape\(shapes == 1 ? " has" : "s have") problems too.") }
        lines.append(report.coverage)
        return lines.joined(separator: "\n")
    }
}

