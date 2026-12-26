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
    public static func make(locations: DataLocations, shared: SharedResources,
                            helper: @escaping @Sendable () throws -> URL = { try SceneHelper.locate() },
                            render: (@Sendable (Project, String) async throws -> RenderRequest)? = nil) -> HarnessSceneHost {
        let assets = SceneAssets(locations: locations)
        var measure: (@Sendable (Project, String) async throws -> [ScenePersonNote])?
        if let render {
            measure = { @Sendable project, clipID in try await Self.person(project, clipID: clipID, render: render) }
        }
        return HarnessSceneHost(files: { digest in try textFiles(assets.check(digest)) },
                                pictures: { project, clipID in try choices(project, clipID: clipID, root: locations.root) },
                                make: { draft, project in
                                    try await make(draft, project: project, assets: assets, root: locations.root, shared: shared,
                                                   helper: try helper())
                                },
                                person: measure)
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
                               face: measured.face.map(box), free: measured.free.map(box), hidden: measured.hidden,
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

    static func textFiles(_ folder: URL) throws -> [String: Data] {
        let read = try SceneFolder.read(folder, limits: .standard)
        return Dictionary(read.files.filter { SceneToolArguments.textExtensions.contains(URL(fileURLWithPath: $0.path).pathExtension) }
            .map { ($0.path, $0.data) }, uniquingKeysWith: { first, _ in first })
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
            let folder = try assets.check(base)
            for file in try SceneFolder.read(folder, limits: .standard).files { try put(file.data, file.path) }
            record = Self.record(base, assets: assets) ?? record
        }
        for (name, text) in draft.files { try put(Data(text.utf8), name) }
        let sources = Dictionary(sources(project, clipID: draft.scene.clipId, root: root).map { ($0.choice.id, $0) }, uniquingKeysWith: { first, _ in first })
        for picture in draft.pictures {
            try Task.checkCancellation()
            guard let source = sources[picture.id] else { throw HarnessError.invalid("Picture \(picture.id) is gone from the clip.") }
            try put(try await png(source, scratch: manager.temporaryDirectory), picture.name)
            record.pictures[picture.name] = source.choice.kind.rawValue
        }
        for font in draft.fonts { try put(try Data(contentsOf: shared.root.appendingPathComponent("fonts/" + font.file)), font.name) }

        // The clip's clock as preview and export give it: its timeline, speed and timed speeds, at the project's frame rate.
        let clock = try MusicBedClock.of(project: project, clipId: draft.scene.clipId)
        let fps = OutputSizing.frameRate(of: project)
        let duration = clock.timing.rendered(clock.timeline.duration)
        let frameCount = SceneTiming.frameCount(duration: duration, fps: fps)
        let beats = SceneTiming.beats(draft.scene, words: SceneTiming.words(of: project), timeline: clock.timeline,
                                      speed: clock.timing, duration: duration, fps: fps)
        var options = SceneCheckOptions()
        var frames: [Int]? = nil
        if case .beats(let ids) = draft.check {
            options.maxValues = 0
            frames = SceneTiming.frames(beats.filter { ids.contains($0.id) }, fps: fps, frameCount: frameCount).flatMap { range in
                [range.lowerBound, (range.lowerBound + range.upperBound - 1) / 2, range.upperBound - 1]
            }
        }
        var lines: [String] = []
        var problems: [(shape: String, report: SceneCheckReport)] = []
        for shape in draft.scene.shapes {
            try Task.checkCancellation()
            guard let data = timed(draft.scene, shape: shape, beats: beats) else { continue }
            if let frames, frames.isEmpty { lines.append("\(shape.rawValue): Nothing drawn changed."); continue }
            options.frames = frames
            let spec = SceneSpec(folder: staging, width: shape.size.width, height: shape.size.height, fps: fps, frameCount: max(1, frameCount),
                                 sceneJSON: try SceneTiming.encoded(data), layers: draft.scene.layers.compactMap { SceneLayer(rawValue: $0.rawValue) })
            let report = await SceneChecker.check(spec, helper: helper, options: options)
            try Task.checkCancellation()
            if !report.passed { problems.append((shape.rawValue, report)) } else { lines.append("\(shape.rawValue): \(short(report))") }
        }
        if let first = problems.first {
            return .refused(report: refusal(first.shape, first.report, more: problems.count - 1))
        }
        let digest = try assets.store(staging)
        try assets.allow(digest)
        if !record.pictures.isEmpty {
            try JSONEncoder().encode(record).write(to: recordURL(digest, assets: assets), options: .atomic)
        }
        return .made(digest: digest, report: lines.joined(separator: "\n") + (frames == nil ? "" : "\nValues not checked again: only the frames of the changed beats."))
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

