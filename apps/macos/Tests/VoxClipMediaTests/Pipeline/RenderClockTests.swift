@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia

/// A still, the cover and the file agree on the frame a time shows (review 4b, 6 and 12): 29.75/30 s is frame 29, as the
/// paused player shows it, and the clip's end is the last frame the writer writes, never one past it.
@Suite(.serialized, .offlineFixtures) struct RenderClockTests {
    @Test(.timeLimit(.minutes(5))) func aStillAndTheCoverShowTheFrameThatContainsTheirTime() async throws {
        let clip = try await ClipGradeExportTests.clip()
        // Grain changes every frame, so two frames' pictures differ.
        let controls = try ClipGradeExportTests.warmPrint()
        let graph = try await CompositionBuilder().build(ClipGradeExportTests.request(clip, controls: controls))
        let inside = try await ClipStillFrame.capture(graph, renderedSeconds: 29.75 / 30)
        #expect((inside.renderedTime.seconds * 30).rounded() == 29, "\(inside.renderedTime.seconds * 30)")

        // 24,640 samples are 15.4 frames at 30 fps: the writer writes 15 (0 to 14), so the end shows frame 14.
        var short = ClipGradeExportTests.request(clip, controls: controls)
        short.plan = EditPlan(sampleRate: 48_000, totalSamples: 96_000, kept: [MediaInterval(startSample: 0, endSample: 24_640)])
        #expect(short.frameCount == 15)
        let ending = try await CompositionBuilder().build(short)
        let end = try await ClipStillFrame.capture(ending, renderedSeconds: short.renderedDuration)
        #expect((end.renderedTime.seconds * 30).rounded() == 14, "\(end.renderedTime.seconds * 30)")
        let exporter = AVExporter(appVersion: "0.1.0")
        let cover = try ClipGradeExportTests.redrawn(try await exporter.coverFrame(ending, seconds: short.renderedDuration))
        let thirteen = try ClipGradeExportTests.redrawn(try await exporter.coverFrame(ending, seconds: 13.0 / 30))
        let fourteen = try ClipGradeExportTests.redrawn(try await exporter.coverFrame(ending, seconds: 14.0 / 30))
        let fifteen = try ClipGradeExportTests.redrawn(try await exporter.coverFrame(ending, seconds: 15.0 / 30))
        #expect(thirteen != fourteen, "two frames differ, so the comparisons mean something")
        #expect(cover == fourteen, "the cover at the end is the last written frame")
        #expect(fifteen == fourteen, "frame 15's time is past the file: held to frame 14")
    }
}
