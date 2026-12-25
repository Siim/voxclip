#if DEBUG
import Foundation
import Testing
@testable import VoxClipCore
@testable import VoxClip

/// F6: a drag across the timeline selects the same words as before, while each event's boundary lookups compare a
/// handful of words instead of every word of an hour-long take.
@Suite("Timeline drag selection", .serialized, .enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil, "Use an isolated VOXCLIP_DATA_DIR"), .offlineFixtures)
@MainActor struct TimelineDragSelectionTests {
    private static let wordCount = 2_000

    private func makeApp() throws -> AppModel {
        let parent = ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let root = parent.appendingPathComponent("voxclip-drag-select-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Cache"), withIntermediateDirectories: true)
        return AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
    }

    /// 2,000 words in time order, with runs of one to three cut words spread through the take, optionally inside a clip.
    private func makeProject(clip: Bool) throws -> Project {
        let shared = try SharedResources.locate()
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        let count = Self.wordCount
        project.transcript?.words = (0..<count).map { index in
            let start = 0.2 + Double(index) * 0.5
            return TimedWord(id: "d\(index)", text: index % 10 == 9 ? "word." : "word", start: start, end: start + 0.4)
        }
        let length = 0.2 + Double(count) * 0.5 + 1
        project.transcript?.durationSeconds = length
        project.media.source.durationSeconds = length
        var cuts: [String] = []
        var index = 5
        while index < count - 3 {
            let run = 1 + index % 3
            cuts += (index..<(index + run)).map { "d\($0)" }
            index += 23 + index % 17
        }
        project.edits = ProjectEdits(cutWordIds: cuts)
        if clip {
            project.edits.clips = [ClipRange(id: "middle", startWordId: "d150", endWordId: "d1850", origin: .ai)]
            project.edits.activeClipId = "middle"
        }
        return project
    }

    /// The boundary as the full scan found it: the nearest word the axis shows (on Edited, uncut ones in the scope) by its
    /// start or end, the first one on a tie.
    private func scannedBoundary(_ model: EditorModel, source: Double, start: Bool, on axis: TimelineAxis) -> Int? {
        let words = model.words, cuts = model.cutWordIDs
        let scope = axis == .edited ? model.scopeBounds ?? 0...(words.count - 1) : 0...(words.count - 1)
        var best: Int?, distance = Double.infinity
        for index in scope where axis == .source || !cuts.contains(words[index].id) {
            let candidate = abs((start ? words[index].start : words[index].end) - source)
            if best == nil || candidate < distance { best = index; distance = candidate }
        }
        return best
    }

    /// The words `selectTimeline` selects for a drag from `anchor` to `head`, found by full scans; nil where the drag
    /// falls inside a pause or between two words, which the lookups under test don't decide.
    private func scannedSelection(_ model: EditorModel, from anchor: Double, to head: Double, on axis: TimelineAxis, snap: Bool) -> Set<String>? {
        let words = model.words
        let limit = max(0, model.timelineLength(on: axis))
        let lower = min(max(min(anchor, head), 0), limit), upper = min(max(max(anchor, head), 0), limit)
        let sourceLower = model.timelineSourceTime(lower, on: axis)
        let lastSample = axis == .edited && upper > lower ? max(lower, upper - 1 / (model.renderTimeline?.sampleRate ?? 48_000)) : upper
        let sourceUpper = model.timelineSourceTime(lastSample, on: axis)
        if upper > lower, let pause = model.pause(at: sourceLower), sourceLower < pause.end, sourceUpper <= pause.end { return nil }
        let first: Int?, last: Int?
        if snap {
            first = scannedBoundary(model, source: sourceLower, start: true, on: axis)
            last = scannedBoundary(model, source: sourceUpper, start: false, on: axis)
        } else {
            first = words.firstIndex { $0.end > sourceLower }
            last = words.lastIndex { $0.start < sourceUpper }
        }
        guard let first, let last, first <= last else { return nil }
        return Set(words[first...last].map(\.id))
    }

    @Test(.timeLimit(.minutes(5)), arguments: [false, true])
    func dragSelectionMatchesTheFullScanWithFewWordComparisons(clip: Bool) async throws {
        let app = try makeApp()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }
        let model = EditorModel(document: VoxClipDocument(project: try makeProject(clip: clip), demo: true), app: app, preview: DemoPreviewEngine())
        defer { model.close() }
        await model.start()
        try #require(model.renderTimeline != nil && model.words.count == Self.wordCount)

        var seed: UInt64 = clip ? 0x5eed : 0xd4a6
        func next(_ limit: Double) -> Double {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(seed >> 11) / Double(1 << 53) * limit
        }
        var compared = 0
        for axis in [TimelineAxis.source, .edited] {
            let length = model.timelineLength(on: axis)
            for snap in [true, false] {
                for _ in 0..<150 {
                    let anchor = next(length), head = next(length)
                    model.selectionBoundaryProbesForAudit = 0
                    _ = model.selectTimeline(from: anchor, to: head, on: axis, snap: snap)
                    #expect(model.selectionBoundaryProbesForAudit <= 64,
                            "\(axis) snap \(snap): \(model.selectionBoundaryProbesForAudit) words compared for one drag event")
                    guard let expected = scannedSelection(model, from: anchor, to: head, on: axis, snap: snap) else { continue }
                    compared += 1
                    #expect(model.selectedWordIDs == expected, "\(axis) snap \(snap) from \(anchor) to \(head)")
                }
            }
        }
        #expect(compared > 400, "most drags were checked against the scan (\(compared))")
    }

    /// Review 2 of 06053f491: validation orders word starts, not ends. With an end earlier than the word before's, a drag
    /// selects what the full scan selected, both ways and with or without snapping.
    @Test func wordEndsOutOfOrderSelectWhatTheScanSelected() async throws {
        let app = try makeApp()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }
        var project = try makeProject(clip: false)
        project.transcript?.words = [TimedWord(id: "A", text: "A", start: 0, end: 1.0),
                                     TimedWord(id: "B", text: "B", start: 0.5, end: 0.7),
                                     TimedWord(id: "C", text: "C", start: 0.8, end: 1.2)]
        project.transcript?.durationSeconds = 2
        project.media.source.durationSeconds = 2
        project.edits = ProjectEdits()
        let model = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        defer { model.close() }
        await model.start()
        try #require(model.words.map(\.id) == ["A", "B", "C"])
        for axis in [TimelineAxis.source, .edited] {
            for snap in [true, false] {
                for (anchor, head) in [(0.05, 1.0), (1.0, 0.05)] {
                    _ = model.selectTimeline(from: anchor, to: head, on: axis, snap: snap)
                    let expected = try #require(scannedSelection(model, from: anchor, to: head, on: axis, snap: snap))
                    #expect(model.selectedWordIDs == expected, "\(axis) snap \(snap) from \(anchor) to \(head)")
                }
            }
        }
        _ = model.selectTimeline(from: 0.05, to: 1.0, on: .source, snap: true)
        #expect(model.selectedWordIDs == ["A"], "the scan's answer for the review's drag")
    }
}
#endif
