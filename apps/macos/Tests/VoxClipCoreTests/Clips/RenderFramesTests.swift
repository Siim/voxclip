import Foundation
import Testing
@testable import VoxClipCore

/// One clock for a render's frames (review 4b, 6 and 12): the frames come from the whole rendered samples as the writer
/// counts them, and a time shows the frame that contains it, held to the last frame written.
struct RenderFramesTests {
    private static func request(samples: Int64, speed: Double, fps: Double) -> RenderRequest {
        let plan = EditPlan(sampleRate: 48_000, totalSamples: samples, kept: [MediaInterval(startSample: 0, endSample: samples)])
        var request = RenderRequest(sourceURL: URL(fileURLWithPath: "/synthetic/DJI_0007.MOV"), plan: plan,
                                    output: OutputSpec(size: PixelSize(width: 1080, height: 1920), fps: fps, videoBitrate: 1))
        request.clipControls = ProjectClipControls(clipId: "clip-main", speed: speed)
        return request
    }

    private static func scene(_ project: Project, _ request: RenderRequest) -> SceneRenderInput? {
        SceneRenderInput.resolve(project: project, clipID: "clip-main", timeline: request.timeline, speed: request.speedTiming,
                                 output: request.output, dataRoot: URL(fileURLWithPath: "/data"))
    }

    /// The review's case: 49,599 edited samples at 2× are 24,800 rendered samples, so the writer writes 16 frames at 30 fps;
    /// the scene counted 15 from the raw seconds and left frame 15 of a beat through the end without its graphic.
    @Test func theSceneCountsTheFramesTheWriterWrites() throws {
        let request = Self.request(samples: 49_599, speed: 2, fps: 30)
        #expect(request.renderedSamples == 24_800 && request.frameCount == 16)
        let input = try #require(Self.scene(try SceneEditTests.golden(), request))
        #expect(input.frameCount == 16)
        #expect(input.shows(15), "\(input.frames)")
    }

    /// 29.75/30 s is inside frame 29: the frame shown there is 29, wherever it is asked; the clip's end is its last frame.
    @Test func aTimeShowsTheFrameThatContainsIt() {
        #expect(RenderFrames.frame(at: 29.75 / 30, fps: 30, count: 60) == 29)
        #expect(RenderFrames.frame(at: 30.0 / 30, fps: 30, count: 60) == 30)
        // The pause at the end of a 1 s clip at 30 fps is frame 29, the last one written, not 30.
        #expect(RenderFrames.frame(at: 1, fps: 30, count: 30) == 29)
        #expect(RenderFrames.frame(at: -1, fps: 30, count: 30) == 0 && RenderFrames.frame(at: .nan, fps: 30, count: 30) == 0)
    }

    /// At 24, 30 and 60 frames a second, for lengths and speeds around every rounding: the scene's frames are the writer's,
    /// a frame's own time and any time inside it give that frame, and the end gives the last.
    @Test(arguments: [24.0, 30, 60]) func oneClockAtEveryRate(_ fps: Double) throws {
        let project = try SceneEditTests.golden()
        // The review's edge at this rate: one sample under a half frame at 2×, where raw seconds and whole samples round apart.
        let speeds: [Double] = [1, 2, 0.5, 1.1]
        let edges: [(Int64, Double)] = (100..<110).map { k in (Int64((Double(k) + 0.5) * 48_000 / fps) * 2 - 1, 2) }
        var sweep: [(Int64, Double)] = []
        for samples in stride(from: Int64(300_000), through: 340_000, by: 1_237) { for speed in speeds { sweep.append((samples, speed)) } }
        for (samples, speed) in edges + sweep {
            do {
                let request = Self.request(samples: samples, speed: speed, fps: fps)
                let count = request.frameCount
                #expect(count == Int((Double(request.renderedSamples) / 48_000 * fps).rounded()))
                #expect(Self.scene(project, request)?.frameCount == count, "\(samples) samples at \(speed)×")
                #expect(RenderFrames.frame(at: request.renderedDuration, fps: fps, count: count) == count - 1)
                for n in [0, 29, count / 2, count - 1] {
                    #expect(RenderFrames.frame(at: Double(n) / fps, fps: fps, count: count) == n)
                    #expect(RenderFrames.frame(at: (Double(n) + 0.75) / fps, fps: fps, count: count) == n)
                }
            }
        }
    }
}
