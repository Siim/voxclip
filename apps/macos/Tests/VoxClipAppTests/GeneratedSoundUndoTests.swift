#if DEBUG
import AppKit
import AVFoundation
import Foundation
import Testing
@testable import VoxClip
@testable import VoxClipCore
@testable import VoxClipMedia

/// Undo on a sound VoxClip makes (package 6c): an edit and its Undo give back the same project and the same samples in
/// the effects track an export stages. Nothing is played: the samples are read from the staged file.
@MainActor @Suite("Undoing a generated sound", .offlineFixtures)
struct GeneratedSoundUndoTests {
    @Test func undoGivesBackTheSameSamples() async throws {
        _ = NSApplication.shared
        let shared = try SharedResources.locate()
        var base = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/scenes/v11-project.voxclip")))
        base.scenes = []
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-sound-undo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": folder.path]))
        let editor = EditorModel(document: VoxClipDocument(project: base), app: app, preview: DemoPreviewEngine())
        defer { editor.close() }
        editor.mediaResolved = true
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo

        let before = try await Self.samples(editor.project, scratch: folder)
        #expect(before.contains { $0 != 0 }, "the riser sounds")
        undo.beginUndoGrouping()
        let edited = editor.commitTimelineItemEdit(.setGain(item: .effect("fx-riser-1"), db: -12))
        undo.endUndoGrouping()
        #expect(edited, "\(editor.timelineItemRefusal ?? "")")
        #expect(editor.project.clipEffects.first?.gainDb == -12 && editor.undoSteps == 1)
        #expect(try await Self.samples(editor.project, scratch: folder) != before)
        undo.undo()
        #expect(editor.project.clipEffects == base.clipEffects)
        #expect(try await Self.samples(editor.project, scratch: folder) == before)
    }

    /// The effects track an export of clip-main stages from `project`, as interleaved samples.
    static func samples(_ project: Project, scratch: URL) async throws -> [Float] {
        let plan = try RenderCallerInputs.editPlan(project: project, clipID: "clip-main")
        let request = try RenderCallerInputs.prepare(
            RenderRequest(sourceURL: URL(fileURLWithPath: project.media.source.absolutePath), plan: plan,
                          output: OutputSpec(size: .init(width: 64, height: 64), fps: 30, videoBitrate: 1)),
            project: project, clipID: "clip-main", dataRoot: scratch)
        let lease = try #require(try await EffectAudio.stage(request, durationSeconds: 8, scratchRoot: scratch))
        let file = try AVAudioFile(forReading: lease.url, commonFormat: .pcmFormatFloat32, interleaved: true)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channels = Int(file.processingFormat.channelCount)
        return Array(UnsafeBufferPointer(start: try #require(buffer.floatChannelData)[0], count: Int(buffer.frameLength) * channels))
    }
}
#endif
