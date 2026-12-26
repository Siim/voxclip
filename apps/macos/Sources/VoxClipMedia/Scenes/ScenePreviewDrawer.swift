import Foundation
import VoxClipCore
import VoxClipSceneClient

/// The preview's drawing (scene plan 4b, decision 2; doc/spec/scenes.md section 18). What the installed composition's
/// scene lacks is made while the preview is paused, once the edits have been quiet for a moment: the paused frame first,
/// by itself, through a warm session, and composed again at once; then its mask; then the missing chunks, the playhead's
/// group first, from the playhead onwards and back; then the person's masks of each group. It says how far it is
/// (`PreviewSceneState`). Playing stops it between frames, because VoxClip never draws a page while a video plays: frames
/// not drawn yet play without the scene. A page that breaks a limit or crashes twice gives the clip back (look change 4).
///
/// One session is kept open, for the group being drawn (a session's data is fixed when it opens); it closes when the
/// scene is made, when the drawing moves to another group, and with the preview.
@MainActor final class ScenePreviewDrawer {
    private(set) var state: PreviewSceneState = .none
    /// Each new state, for the preview's events.
    var onState: ((PreviewSceneState) -> Void)?
    /// Rendered `frames` of `scene` now look different (drawn, masked, or the scene given up): a paused picture among
    /// them is composed again.
    /// Says `frames` of the scene are drawn; true when the player took the new picture (it can't while a seek is on its way).
    var onDrawn: ((SceneFrames, Range<Int>) -> Bool)?
    /// How long the edits must be quiet before anything is drawn.
    var quiet: Duration = .milliseconds(500)
    /// Views of the warm session: preview draws beside the editor, so fewer than an export.
    let views: Int

    private var scene: SceneFrames?
    /// The rendered frame the paused preview shows; nil while it plays.
    private(set) var paused: Int?
    private var quietFrom = ContinuousClock.now
    private var task: Task<Void, Never>?
    private var warm: (key: String, session: SceneSession)?
    /// The share of the scene's pictures with masks, as last read (reading it may read mask files).
    private var maskedShare: Double?
    #if DEBUG
    /// Tests: what was made, in order ("frame 50", "chunk 0:1", "mask 50", "masks 0", "open 0"), when the first drawing
    /// started, and the helpers started, by process number.
    private(set) var log: [String] = []
    private(set) var firstDrawAt: ContinuousClock.Instant?
    private(set) var helperPIDs: [Int32] = []
    #endif

    init(views: Int = max(1, min(2, ProcessInfo.processInfo.activeProcessorCount / 8))) { self.views = views }

    /// The composition installed now: its scene (nil without one; `madeFor` says why there is none) and the frame the
    /// paused preview shows (nil while it plays). A new scene counts as an edit: drawing waits until the edits are quiet.
    func show(_ scene: SceneFrames?, madeFor: [ClipShape], paused frame: Int?) {
        paused = frame
        if scene == nil { publish(madeFor.isEmpty ? .none : .noVariant(madeFor: madeFor)) }
        guard scene !== self.scene else { restart(); return }
        self.scene?.whenMissing(nil)
        // A chunk found damaged when read is gone, or the paused picture was composed without what the drawer counted as
        // there: what is there is worked out again, and drawn or made again. A frame composed lacking while drawing goes
        // on is the drawing's own business.
        scene?.whenMissing { [weak self, weak scene] frame in
            Task { @MainActor in
                guard let self, let scene, scene === self.scene else { return }
                if let frame, self.state != .ready || frame != self.paused { return }
                self.restart()
            }
        }
        self.scene = scene
        quietFrom = .now
        maskedShare = nil
        #if DEBUG
        firstDrawAt = nil
        #endif
        restart()
    }

    /// The preview is paused (again) on rendered `frame`. On the same frame (a seek that landed or stopped inside it) a
    /// redraw the player couldn't take is tried again.
    func pause(at frame: Int) {
        guard paused != frame else {
            if let scene { Task { await settle(scene) } }
            return
        }
        paused = frame
        restart()
    }

    /// The preview plays: drawing stops between frames until it is paused again (the state is still worked out).
    func play() {
        guard paused != nil else { return }
        paused = nil
        restart()
    }

    /// No composition any more: stops drawing and ends the warm session.
    func close() {
        scene?.whenMissing(nil)
        scene = nil; paused = nil
        let old = task
        old?.cancel()
        task = Task { [weak self] in
            await old?.value
            await self?.closeWarm()
        }
        publish(.none)
    }

    private func restart() {
        let old = task
        old?.cancel()
        guard let scene else {
            // A clip without a scene: nothing runs unless a session of an earlier scene is still open.
            task = warm == nil && old == nil ? nil : Task { [weak self] in await old?.value; await self?.closeWarm() }
            return
        }
        task = Task { [weak self] in
            await old?.value
            await self?.run(scene)
        }
    }

    private enum Work {
        case frame(Int, group: Int)
        case mask(Int)
        case chunk(Int, group: Int)
        case masks(group: Int)
    }

    private func run(_ scene: SceneFrames) async {
        guard scene === self.scene, !Task.isCancelled else { return }
        if let problem = scene.problem {
            publish(Self.state(problem))
            return await closeWarm()
        }
        // A paused picture composed without its mask reads the masks again: a file lost since they counted as made
        // (second review, G) must not leave the old share standing.
        await refresh(scene, masks: maskedShare == nil || paused.map(scene.composedLacking) == true)
        guard state != .ready else { return await settle(scene) }
        let wait = quietFrom + quiet - .now
        if wait > .zero { try? await Task.sleep(for: wait) }
        var crashed: Set<Int> = []
        while !Task.isCancelled, scene === self.scene, let frame = paused {
            guard let work = await Self.next(scene, at: frame) else {
                // Nothing left to draw, though the state may not know yet: someone else drew it.
                await refresh(scene, masks: true)
                break
            }
            do { try await perform(work, scene) }
            catch {
                guard !Task.isCancelled, scene === self.scene else { return }
                let group = Self.group(of: work, scene)
                if let error = error as? SceneError {
                    await closeWarm()
                    // A crashed helper is started once more for its group; a second crash, or a broken limit, gives the clip back.
                    if case .helperCrashed = error, let group, !crashed.contains(group) { crashed.insert(group); continue }
                    if let group { SceneFrames.noteBroken(scene.keys[group], error) }
                    return await stop(scene, error.description)
                }
                return await stop(scene, (error as? VoxClipError).map(Self.words) ?? "\(error)")
            }
            guard !Task.isCancelled, scene === self.scene else { return }
            await refresh(scene, masks: { if case .chunk = work { false } else { true } }())
        }
        guard !Task.isCancelled, scene === self.scene else { return }
        await settle(scene)
    }

    /// Nothing is left to draw for the paused frame (review 4b, 15): a paused picture composed without what is there now
    /// (drawn by another writer, or while it played) is composed again, and the session closes once the scene is made.
    /// The redraw counts only when the player took it; while a seek is on its way it can't, and it is tried again where
    /// the seek lands or stops (`pause(at:)`, second review, I).
    private func settle(_ scene: SceneFrames) async {
        if let frame = paused, await Self.completed(scene, frame), scene === self.scene, paused == frame,
           onDrawn?(scene, frame..<(frame + 1)) == true {
            scene.forgetLacking(frame)
        }
        if state == .ready { await closeWarm() }
    }

    @concurrent nonisolated private static func completed(_ scene: SceneFrames, _ frame: Int) async -> Bool {
        scene.completedSinceComposed(frame)
    }

    private static func state(_ problem: String) -> PreviewSceneState {
        problem == SceneFrames.needsOK ? .needsOK : .unavailable(problem)
    }

    private static func words(_ error: VoxClipError) -> String {
        if case .exportFailed(let message) = error { return message }
        return "\(error)"
    }

    /// The scene can't be shown: this composition plays as without it, and a paused picture is composed again.
    private func stop(_ scene: SceneFrames, _ reason: String) async {
        scene.giveUp(reason)
        publish(Self.state(scene.problem ?? reason))
        _ = onDrawn?(scene, 0..<scene.input.frameCount)
        await closeWarm()
    }

    private static func group(of work: Work, _ scene: SceneFrames) -> Int? {
        switch work {
        case .frame(_, let group), .chunk(_, let group), .masks(let group): group
        case .mask(let n): scene.input.group(of: n)
        }
    }

    /// The next thing to make for a preview paused on rendered `frame`, or nil when the scene is made. Reads the cache
    /// and the mask files, off the main thread.
    @concurrent nonisolated private static func next(_ scene: SceneFrames, at frame: Int) async -> Work? {
        let input = scene.input
        if let g = input.group(of: frame) {
            if !scene.isDrawn(frame) { return .frame(frame, group: g) }
            if !scene.masksMade([frame..<(frame + 1)]) { return .mask(frame) }
        }
        let groups = input.groups
        let order = Array(groups.indices.filter { groups[$0].frames.upperBound > frame })
            + groups.indices.filter { groups[$0].frames.upperBound <= frame }.reversed()
        let jobs = scene.jobs
        for g in order {
            let local = min(max(0, frame - groups[g].frames.lowerBound), groups[g].frames.count - 1)
            if let chunk = SceneDrawQueue.missing(jobs[g], store: scene.store, around: local).first { return .chunk(chunk, group: g) }
        }
        for g in order where !scene.masksMade([groups[g].frames]) { return .masks(group: g) }
        return nil
    }

    private func perform(_ work: Work, _ scene: SceneFrames) async throws {
        #if DEBUG
        if firstDrawAt == nil { firstDrawAt = .now }
        #endif
        let input = scene.input
        switch work {
        case .frame(let n, let g):
            try await scene.drawAlone(n, with: session(scene, group: g))
            note("frame \(n)")
            _ = onDrawn?(scene, n..<(n + 1))
        case .mask(let n):
            try await scene.prepareMasks([n..<(n + 1)])
            note("mask \(n)")
            _ = onDrawn?(scene, n..<(n + 1))
        case .chunk(let chunk, let g):
            try await SceneDrawQueue.drawChunk(chunk, of: scene.jobs[g], with: session(scene, group: g), store: scene.store)
            note("chunk \(g):\(chunk)")
            let first = input.groups[g].frames.lowerBound + chunk * SceneFrameStore.framesPerFile
            _ = onDrawn?(scene, first..<min(input.groups[g].frames.upperBound, first + SceneFrameStore.framesPerFile))
        case .masks(let g):
            try await scene.prepareMasks([input.groups[g].frames])
            note("masks \(g)")
            _ = onDrawn?(scene, input.groups[g].frames)
        }
    }

    /// The warm session for group `g` of `scene`: the open one when it is for that group, else a new one (the old closed).
    private func session(_ scene: SceneFrames, group g: Int) async throws -> SceneSession {
        let job = scene.jobs[g]
        if let warm, warm.key == job.key.value, warm.session.failure == nil { return warm.session }
        await closeWarm()
        guard let helper = scene.helper else { throw SceneError.helperUnavailable("The scene helper could not start.") }
        var spec = job.spec
        spec.views = views
        let session = try await SceneSession.open(spec, helper: helper)
        note("open \(g)")
        #if DEBUG
        helperPIDs.append(session.helperPID)
        #endif
        // A scene replaced while this one opened gets no session of the old one.
        guard scene === self.scene else { await session.close(); throw CancellationError() }
        warm = (job.key.value, session)
        return session
    }

    private func closeWarm() async {
        guard let warm else { return }
        self.warm = nil
        await warm.session.close()
    }

    /// Publishes how far `scene` is; `masks` reads the masks' share again (it may read files), else the last one counts.
    private func refresh(_ scene: SceneFrames, masks: Bool) async {
        let drawn = await scene.drawnShare()
        var masked = maskedShare ?? 0
        if scene.needsMasks, masks || maskedShare == nil { masked = await scene.maskedShare() }
        guard scene === self.scene else { return }
        if let problem = scene.problem { return publish(Self.state(problem)) }
        maskedShare = masked
        let share = scene.needsMasks ? (drawn + masked) / 2 : drawn
        publish(share >= 1 ? .ready : .drawing((share * 100).rounded(.down) / 100))
    }

    private func publish(_ next: PreviewSceneState) {
        guard next != state else { return }
        state = next
        onState?(next)
    }

    private func note(_ line: String) {
        #if DEBUG
        log.append(line)
        #endif
    }
}
