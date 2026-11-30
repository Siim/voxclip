import SwiftUI
import VoxClipCore

#if DEBUG
enum DemoEditing {
    static func loadFixture(_ url: URL) throws -> Project {
        let root = try SharedResources.locate().root.appendingPathComponent("fixtures/projects").resolvingSymlinksInPath().standardizedFileURL
        let path = url.resolvingSymlinksInPath().standardizedFileURL
        guard path.path.hasPrefix(root.path + "/"), path.pathExtension == "voxclip" else { throw CocoaError(.fileReadNoPermission) }
        return try JSONProjectStore.decode(Data(contentsOf: path))
    }
}
#endif

/// A preview clock with no player. Demos use it, and so does the scratch editor that only transcribes a recording added to a project.
@MainActor final class DemoPreviewEngine: PreviewEngine {
    let events: AsyncStream<PreviewEvent>
    private let continuation: AsyncStream<PreviewEvent>.Continuation
    private(set) var installedTimeline: RenderTimeline?
    private var duration: Double { installedTimeline?.duration ?? 0 }
    private var timer: Task<Void, Never>?
    private(set) var isPlaying = false
    private(set) var editedTime = 0.0
    init() { (events, continuation) = AsyncStream.makeStream() }
    func load(_ request: RenderRequest) async throws { installedTimeline = request.timeline; editedTime = 0; emitTime() }
    func update(_ request: RenderRequest) async throws {
        editedTime = installedTimeline?.carry(editedTime, to: request.timeline) ?? 0
        installedTimeline = request.timeline; emitTime()
    }
    func seek(to editedTime: Double, exact: Bool) async throws { self.editedTime = min(duration, max(0, editedTime)); emitTime() }
    func play() {
        guard !isPlaying else { return }
        if editedTime >= duration { editedTime = 0 }
        isPlaying = true; continuation.yield(.playing(true))
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self else { return }
                editedTime = min(duration, editedTime + 0.05); emitTime()
                if editedTime >= duration { pause(); return }
            }
        }
    }
    func emitTime() { continuation.yield(.time(edited: editedTime, source: installedTimeline?.sourceTime(editedTime) ?? 0)) }
    func pause() { timer?.cancel(); timer = nil; isPlaying = false; continuation.yield(.playing(false)) }
    func close() { pause(); installedTimeline = nil; continuation.finish() }
}
