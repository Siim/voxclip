#if DEBUG
import AppKit
import Foundation
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia
@testable import VoxClip

/// Deterministic checks for preview debouncing (F5): cuts wait one 150 ms debounce total, bursts coalesce into
/// one composition build, clip-tab switches wait zero debounces, and direct callers of PreviewPlayerController
/// keep their own 150 ms coalescing debounce.
@Suite("Preview debounce", .serialized, .enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil, "Use an isolated VOXCLIP_DATA_DIR"), .offlineFixtures)
@MainActor struct PreviewDebounceTests {
    private func fixture() async throws -> (editor: EditorModel, controller: PreviewPlayerController, source: URL) {
        let source = try await PreviewFailureStageTests.source()
        var project = try await PreviewFailureStageTests.project(source: source)
        project.edits.clips = [
            ClipRange(id: "scope", startWordId: "w3", endWordId: "w9", origin: .ai),
            ClipRange(id: "other", startWordId: "w1", endWordId: "w6", origin: .ai),
            ClipRange(id: "third", startWordId: "w2", endWordId: "w8", origin: .ai),
        ]
        project.edits.activeClipId = "scope"
        let controller = PreviewPlayerController()
        let editor = try await PreviewFailureStageTests.editor(project, preview: controller)
        await editor.updatePreview(load: true)
        return (editor, controller, source)
    }

    /// Holds each sleep until released. A cancelled sleep throws on its own: cancelling one never wakes another.
    @MainActor private final class SleepGate {
        var sleeps: [Duration] = []
        var cancelled = 0
        private var waiters: [Int: CheckedContinuation<Void, any Error>] = [:]
        private var nextToken = 0

        var waitingCount: Int { waiters.count }

        func sleep(_ duration: Duration) async throws {
            sleeps.append(duration)
            let token = nextToken
            nextToken += 1
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    if Task.isCancelled {
                        self.cancelled += 1
                        continuation.resume(throwing: CancellationError())
                    } else {
                        self.waiters[token] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.cancel(token) }
            }
        }

        private func cancel(_ token: Int) {
            guard let waiter = waiters.removeValue(forKey: token) else { return }
            cancelled += 1
            waiter.resume(throwing: CancellationError())
        }

        func releaseAll() {
            let pending = waiters.values
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    @Test(.timeLimit(.minutes(1))) func aCutWaitsOneDebounceBeforeRebuildingPreview() async throws {
        let (editor, controller, _) = try await fixture()
        defer { editor.close() }
        var editorSleeps: [Duration] = []
        var controllerSleeps: [Duration] = []
        var builds = 0
        editor.previewDebounceSleepForTests = { editorSleeps.append($0) }
        controller.sleepForTest = { controllerSleeps.append($0) }
        controller.beforeBuildForTest = { _ in builds += 1 }
        let installsBefore = editor.previewInstallCountForAudit

        editor.apply(.cutSelection(ids: ["w5"]), name: "Cut selection")
        await editor.waitForPendingPreviewForAudit()

        #expect(editorSleeps == [.milliseconds(150)])
        #expect(controllerSleeps.isEmpty)
        #expect(builds == 1)
        #expect(editor.previewInstallCountForAudit == installsBefore + 1)
    }

    @Test(.timeLimit(.minutes(1))) func aBurstOfCutsProducesOnePreviewRebuild() async throws {
        let (editor, controller, _) = try await fixture()
        defer { editor.close() }
        let gate = SleepGate()
        defer { gate.releaseAll() }
        var controllerSleeps: [Duration] = []
        var builds = 0

        editor.previewDebounceSleepForTests = { try await gate.sleep($0) }
        controller.sleepForTest = { controllerSleeps.append($0) }
        controller.beforeBuildForTest = { _ in builds += 1 }

        editor.apply(.cutSelection(ids: ["w4"]), name: "Cut 1")
        #expect(await TestDeadline.until { gate.sleeps.count == 1 && gate.waitingCount == 1 })
        editor.apply(.cutSelection(ids: ["w5"]), name: "Cut 2")
        #expect(await TestDeadline.until { gate.sleeps.count == 2 && gate.waitingCount == 1 })
        editor.apply(.cutSelection(ids: ["w6"]), name: "Cut 3")
        #expect(await TestDeadline.until { gate.sleeps.count == 3 && gate.waitingCount == 1 })

        gate.releaseAll()
        await editor.waitForPendingPreviewForAudit()

        #expect(gate.cancelled == 2)
        #expect(controllerSleeps.isEmpty)
        #expect(builds == 1)
        #expect(Set(editor.project.edits.cutWordIds).isSuperset(of: ["w4", "w5", "w6"]))
    }

    @Test(.timeLimit(.minutes(1))) func aClipTabSwitchDoesNotWaitBeforeRebuildingPreview() async throws {
        let (editor, controller, _) = try await fixture()
        defer { editor.close() }
        var editorSleeps: [Duration] = []
        var controllerSleeps: [Duration] = []
        var builds = 0
        editor.previewDebounceSleepForTests = { editorSleeps.append($0) }
        controller.sleepForTest = { controllerSleeps.append($0) }
        controller.beforeBuildForTest = { _ in builds += 1 }
        let installsBefore = editor.previewInstallCountForAudit

        #expect(editor.setScope("other"))
        await editor.waitForPendingPreviewForAudit()

        #expect(editorSleeps.isEmpty)
        #expect(controllerSleeps.isEmpty)
        #expect(builds == 1)
        #expect(editor.previewInstallCountForAudit == installsBefore + 1)
    }

    /// Holds each arrival until the test releases it by its arrival index.
    @MainActor private final class HoldGate {
        private(set) var arrivals = 0
        private(set) var returned = 0
        private var held: [Int: CheckedContinuation<Void, Never>] = [:]

        func hold() async {
            let index = arrivals
            arrivals += 1
            await withCheckedContinuation { held[index] = $0 }
            returned += 1
        }

        func release(_ index: Int) { held.removeValue(forKey: index)?.resume() }

        func releaseAll() {
            let pending = held.values
            held.removeAll()
            for gate in pending { gate.resume() }
        }
    }

    /// Review 1 of 637fc9d01: with no wait on a clip switch, a switch cancelled while its recording check ran still reached
    /// `updatePreview` once the check answered. Bumping the preview revision there left the newer switch, whose render was
    /// on its way, unable to install or rebuild.
    @Test(.timeLimit(.minutes(1))) func aCancelledClipSwitchDoesNotInvalidateTheNewerSwitchsPreview() async throws {
        let (editor, controller, _) = try await fixture()
        defer { editor.close() }
        await editor.waitForPendingPreviewForAudit()
        let checks = HoldGate(), render = HoldGate()
        defer { checks.releaseAll(); render.releaseAll() }
        editor.previewRecordingCheckForTests = { await checks.hold() }
        let installsBefore = editor.previewInstallCountForAudit

        // B's recording check is held; C cancels B, and its own check is held too.
        #expect(editor.setScope("other"))
        try #require(await TestDeadline.until(timeout: .seconds(30)) { checks.arrivals == 1 })
        #expect(editor.setScope("third"))
        try #require(await TestDeadline.until(timeout: .seconds(30)) { checks.arrivals == 2 })

        // C's check answers first, and C's render is held in the build.
        controller.beforeBuildForTest = { _ in await render.hold() }
        checks.release(1)
        try #require(await TestDeadline.until(timeout: .seconds(30)) { render.arrivals == 1 })

        // Then the cancelled B's check answers and B runs to its end before C's render goes on.
        checks.release(0)
        try #require(await TestDeadline.until(timeout: .seconds(30)) { checks.returned == 2 })
        render.release(0)
        await editor.waitForPendingPreviewForAudit()

        #expect(editor.project.edits.activeClipId == "third")
        #expect(editor.previewInstallCountForAudit == installsBefore + 1, "C's render installs")
        #expect(controller.installedTimeline == editor.renderTimeline)
        #expect(render.arrivals == 1, "B never builds")
    }

    @Test(.timeLimit(.minutes(1))) func directControllerUpdatesStillDebounceAndCoalesce() async throws {
        let source = try await PreviewFailureStageTests.source()
        let output = OutputSpec(size: PixelSize(width: 160, height: 90), fps: 30, videoBitrate: 500_000)
        let base = EditPlan(sampleRate: 24_000, totalSamples: 192_000, kept: [MediaInterval(startSample: 0, endSample: 192_000)])
        let first = EditPlan(sampleRate: 24_000, totalSamples: 192_000,
                             cuts: [MediaInterval(startSample: 24_000, endSample: 48_000)],
                             kept: [MediaInterval(startSample: 0, endSample: 24_000), MediaInterval(startSample: 48_000, endSample: 192_000)])
        let second = EditPlan(sampleRate: 24_000, totalSamples: 192_000,
                              cuts: [MediaInterval(startSample: 48_000, endSample: 72_000)],
                              kept: [MediaInterval(startSample: 0, endSample: 48_000), MediaInterval(startSample: 72_000, endSample: 192_000)])
        let controller = PreviewPlayerController()
        defer { controller.close() }
        try await controller.load(RenderRequest(sourceURL: source, plan: base, output: output))

        let gate = SleepGate()
        defer { gate.releaseAll() }
        var builds = 0
        controller.sleepForTest = { try await gate.sleep($0) }
        controller.beforeBuildForTest = { _ in builds += 1 }

        let task1 = Task { try await controller.update(RenderRequest(sourceURL: source, plan: first, output: output)) }
        #expect(await TestDeadline.until { gate.waitingCount == 1 })
        let task2 = Task { try await controller.update(RenderRequest(sourceURL: source, plan: second, output: output)) }
        #expect(await TestDeadline.until { gate.waitingCount == 2 })

        gate.releaseAll()
        try await task1.value
        try await task2.value

        #expect(gate.sleeps == [.milliseconds(150), .milliseconds(150)])
        #expect(builds == 1)
        #expect(controller.installedTimeline == .legacy(second))
    }
}
#endif
