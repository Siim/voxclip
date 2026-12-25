import Foundation
import Observation
import UniformTypeIdentifiers
import VoxClipCore
import VoxClipMedia

@MainActor protocol ContextDemoRecording: AnyObject {
    func unavailableReason(for kind: ContextDemoTargetKind) -> String?
    func targets() async throws -> [ContextDemoCaptureTarget]
    func prepare(target: ContextDemoTarget, window: ContextDemoCaptureTarget?, duration: Double,
                 document: ContextDemoDocument) async throws -> ContextDemoCaptureRequest
    func prepare(target: ContextDemoTarget, window: ContextDemoCaptureTarget?, duration: Double,
                 document: ContextDemoDocument, webActions: [ContextDemoWebAction],
                 allowsPageScripts: Bool) async throws -> ContextDemoCaptureRequest
    func prepare(desktopPlan: ContextDemoDesktopPlan, document: ContextDemoDocument) async throws -> ContextDemoCaptureRequest
    func recordDesktop(_ request: ContextDemoCaptureRequest,
                       current: @escaping @MainActor () -> ContextDemoDesktopCurrent?) async throws -> (asset: ContextDemoAsset, url: URL)
    func record(_ request: ContextDemoCaptureRequest, isCurrent: @escaping @MainActor () -> Bool) async throws -> (asset: ContextDemoAsset, url: URL)
    func finish()
    func cancel()
    func discard(_ asset: ContextDemoAsset)
    func verifiedURL(for asset: ContextDemoAsset) throws -> URL
}

extension ContextDemoRecording {
    func unavailableReason(for kind: ContextDemoTargetKind) -> String? { nil }

    func prepare(desktopPlan: ContextDemoDesktopPlan, document: ContextDemoDocument) async throws -> ContextDemoCaptureRequest {
        throw ContextDemoDesktopError.unsupportedAction
    }
    func recordDesktop(_ request: ContextDemoCaptureRequest,
                       current: @escaping @MainActor () -> ContextDemoDesktopCurrent?) async throws -> (asset: ContextDemoAsset, url: URL) {
        throw ContextDemoDesktopError.unsupportedAction
    }
    func prepare(target: ContextDemoTarget, window: ContextDemoCaptureTarget?, duration: Double,
                 document: ContextDemoDocument, webActions: [ContextDemoWebAction],
                 allowsPageScripts: Bool) async throws -> ContextDemoCaptureRequest {
        guard webActions.isEmpty, !allowsPageScripts else { throw ContextDemoPreparationError.invalidPlan }
        return try await prepare(target: target, window: window, duration: duration, document: document)
    }
}

enum ContextDemoUIError: Error {
    case unavailable(String)
    case staleReview
    case invalidResult
}

@MainActor @Observable final class ContextDemoSession {
    enum Phase: Equatable {
        case choosing, preparing, ready, recording, result, placed, stale, failed, closed
    }

    private enum PermissionStep {
        case refreshWindows, inspectWindow, review, start
    }

    struct PermissionNotice {
        let permission: ContextDemoPermission
        let url: URL

        var title: String {
            switch permission {
            case .screenRecording: "Open Screen Recording Settings"
            case .accessibility: "Open Accessibility Settings"
            }
        }

        var reason: String {
            switch permission {
            case .screenRecording:
                "Allow VoxClip in Screen & System Audio Recording to capture a window. If macOS asks you to quit and reopen VoxClip, reopen this project and start the step again."
            case .accessibility:
                "Allow VoxClip in Accessibility to inspect this window and use reviewed app actions. You can still record the window without app actions."
            }
        }
    }

    private struct PendingPermission {
        let step: PermissionStep
        let notice: PermissionNotice
        let editor: ContextDemoEditorSnapshot
    }

    /// The panel's starting points: the three recorded kinds, and the creator's own picture, which is stored as a still under
    /// `ContextDemoOwnPicture.target` rather than as a fourth target kind (schema v4 has three).
    enum StartingPoint: String, CaseIterable {
        case webPage, picture, codeProject, desktopApp
    }

    static let pictureTypes: [UTType] = [.png, .jpeg, .heic, .heif]
    /// What a chat link says while it waits (review 3c, `refusesChatLink`).
    static let placeOrDiscardFirst = "Place the finished recording or discard it with New Capture first, then follow the chat’s link again."
    static let busyForChatLink = "Context demo is still preparing or recording. Follow the chat’s link again when it’s done."
    /// What a saved chat link says in place of its address: the file doesn’t show who wrote it (review 3c).
    static let pasteTheAddress = "Paste the page’s address into Webpage URL. A chat link from a saved project doesn’t fill it in."

    struct ChatRange: Equatable {
        let clipID: String?
        let start: Double
        var end: Double?
        /// False for times on a clock nobody knows (review 3c): they show with the reason, never placed.
        var clockKnown = true
    }

    private(set) var phase = Phase.choosing
    var illustrationReviewRequest: IllustrativeCutawayReviewRequest?
    private(set) var targetKind = ContextDemoTargetKind.webPage
    /// The Image file starting point is chosen: no recording, review or permission, only a local still of the chosen file.
    private(set) var usesPicture = false
    private(set) var pictureName: String?
    /// The range the chat's Open Context Demo link filled in, on its clip's clock: where the capture or picture goes in the
    /// narration, and, until the creator changes the duration, how long it shows.
    private(set) var chatRange: ChatRange?
    /// The web address the chat's link filled in. While it is still the address in the field, the panel says beside the page
    /// JavaScript control that charts often need it; the control itself stays off until the creator turns it on.
    private(set) var chatAddress: String?
    /// Counts the times the chat's link filled the panel, so the panel can bring that control into view each time.
    private(set) var chatFills = 0
    private(set) var urlText = ""
    private(set) var projectURL: URL?
    let projectLaunch: ContextDemoProjectLaunchSession
    let desktopReview: ContextDemoDesktopReviewSession
    private(set) var webActions: [ContextDemoWebAction] = []
    private(set) var allowsPageScripts = false
    private(set) var windows: [ContextDemoCaptureTarget] = []
    private(set) var selectedWindowID: UInt32?
    private(set) var captureSeconds: Double = 10
    private(set) var request: ContextDemoCaptureRequest?
    private(set) var document: ContextDemoDocument?
    private(set) var recordedAsset: ContextDemoAsset?
    private(set) var previewURL: URL?
    private(set) var selectedPlacementID: String?
    private(set) var trimStart: Double = 0
    private(set) var trimEnd: Double = 0
    private(set) var editedStart: Double = 0
    private(set) var message: String?
    private(set) var loadingWindows = false
    private var pendingPermission: PendingPermission?
    @ObservationIgnored private weak var model: EditorModel?
    @ObservationIgnored private let backend: any ContextDemoRecording
    @ObservationIgnored private let pictures: IllustrativeCutawayAssets
    @ObservationIgnored private let permissions: any ContextDemoPermissions
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var windowOperation: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var windowGeneration = UUID()
    @ObservationIgnored private var snapshot: ContextDemoEditorSnapshot?
    @ObservationIgnored private var desktopInspectionSnapshot: ContextDemoEditorSnapshot?
    @ObservationIgnored private var replacingPlacementID: String?
    @ObservationIgnored private var securityScopedProjectURL: URL?
    @ObservationIgnored private var draftPlacementID = UUID().uuidString
    @ObservationIgnored private var timelineCache: (revision: Int, clip: String, selected: RenderTimeline, full: RenderTimeline)?
    @ObservationIgnored private var chatCache: (revision: Int, range: ChatRange, result: ContextDemoChatLink.Placement)?

    convenience init(model: EditorModel) {
        let desktopReview = ContextDemoDesktopReviewSession()
        let recorder = ContextDemoLocalRecorder(capture: ContextDemoCaptureService(assetRoot: model.app.locations.root),
            desktopReview: desktopReview)
        self.init(model: model, backend: recorder, permissions: ContextDemoSystemPermissions.shared, desktopReview: desktopReview)
    }

    init(model: EditorModel, backend: any ContextDemoRecording, permissions: any ContextDemoPermissions,
         projectLaunch: ContextDemoProjectLaunchSession? = nil,
         desktopReview: ContextDemoDesktopReviewSession? = nil, pictures: IllustrativeCutawayAssets? = nil) {
        self.model = model
        self.projectLaunch = projectLaunch ?? ContextDemoProjectLaunchSession()
        self.desktopReview = desktopReview ?? ContextDemoDesktopReviewSession()
        self.backend = backend
        self.pictures = pictures ?? IllustrativeCutawayAssets(root: model.app.locations.root)
        self.permissions = permissions
        self.document = model.contextDemoDocument
    }

    var busy: Bool { phase == .preparing || phase == .recording }
    var selectedWindow: ContextDemoCaptureTarget? { windows.first { $0.id == selectedWindowID } }
    var unavailableReason: String? {
        guard let model else { return "The source project is no longer open." }
        return model.contextDemoUnavailableReason ?? backend.unavailableReason(for: targetKind)
    }
    var showsReview: Bool { !usesPicture && (phase == .choosing || phase == .stale || phase == .failed) }
    var startingPoint: StartingPoint { usesPicture ? .picture : StartingPoint(rawValue: targetKind.rawValue) ?? .webPage }
    /// The result or placement on show is the creator's own picture.
    var showsPicture: Bool { selectedAsset.map { ContextDemoOwnPicture.isPicture($0.target) } ?? usesPicture }
    var canChoosePicture: Bool { usesPicture && !busy && phase != .closed && unavailableReason == nil && chatProblem == nil }
    /// The chat filled in this page's address: charts on it are often drawn by its JavaScript.
    var suggestsPageScripts: Bool { !usesPicture && targetKind == .webPage && chatAddress != nil && chatAddress == urlText }
    var canReview: Bool {
        chatProblem == nil && showsReview && pendingPermission?.step != .review && !projectLaunch.busy && !desktopReview.isDraining && unavailableReason == nil && captureSeconds.isFinite
            && (1...30).contains(captureSeconds) && (try? target()) != nil
    }
    var inputReason: String? {
        do { _ = try target(); return nil }
        catch { return Self.message(for: error) }
    }
    var canStart: Bool {
        phase == .ready && pendingPermission?.step != .start && !projectLaunch.busy && !desktopReview.isDraining && request != nil && unavailableReason == nil && isCurrent
            && (!desktopReview.usesActions || desktopCurrent(generation: generation) != nil)
    }
    var canRefreshWindows: Bool {
        !busy && !loadingWindows && phase != .closed && targetKind != .webPage && pendingPermission?.step != .refreshWindows
    }
    var canInspectDesktopWindow: Bool {
        !busy && !desktopReview.isDraining && phase != .closed && targetKind != .webPage && selectedWindow != nil
            && pendingPermission?.step != .inspectWindow
    }
    var permissionNotice: PermissionNotice? { pendingPermission?.notice }
    var waitingForDesktopInspection: Bool { pendingPermission?.step == .inspectWindow }
    var isCurrent: Bool {
        guard let model, let snapshot else { return false }
        return model.contextDemoIsCurrent(snapshot)
    }
    var selectedAsset: ContextDemoAsset? {
        if let recordedAsset { return recordedAsset }
        guard let placement = selectedPlacement else { return nil }
        return document?.assets.first { $0.id == placement.assetId }
    }
    var selectedPlacement: ContextDemoPlacement? {
        document?.placements.first { $0.id == selectedPlacementID }
    }
    var canApply: Bool {
        guard phase == .result || phase == .placed, isCurrent, let placement = draftPlacement,
              recordedAsset != nil || placement != selectedPlacement else { return false }
        return placementReason == nil
    }
    var placementReason: String? {
        guard phase == .result || phase == .placed, let asset = selectedAsset, let document,
              let placement = draftPlacement else { return nil }
        guard trimStart.isFinite, trimEnd.isFinite, editedStart.isFinite,
              trimStart >= 0, trimEnd > trimStart, trimEnd <= asset.durationSeconds, editedStart >= 0 else {
            return "Choose a capture in/out range within the recorded file and a nonnegative narration position."
        }
        do {
            let candidate = recordedAsset != nil || selectedPlacement == nil
                ? try document.placing(asset: asset, placement: placement, expectedRevision: document.revision)
                : try document.replacingPlacement(placement, expectedRevision: document.revision)
            return renderReason(candidate)
        } catch { return Self.message(for: error) }
    }

    /// Why preview and export couldn't draw `candidate` over the clip on show or the chat's clip: Place asks the renderer's
    /// own check first (`RenderCallerInputs.contextDemoScope`, review 2c), so it never commits what can't render.
    private func renderReason(_ candidate: ContextDemoDocument) -> String? {
        guard let model else { return nil }
        var clips: [String] = []
        for clip in [model.renderedActiveClipID, chatRange?.clipID].compactMap({ $0 }) where !clips.contains(clip) { clips.append(clip) }
        for clip in clips where model.project.edits.clips.contains(where: { $0.id == clip }) {
            do {
                let (selected, full) = try renderTimelines(clip)
                let scope = try RenderCallerInputs.contextDemoScope(document: candidate, clipID: clip, selected: selected, full: full)
                let prepared = try ContextDemoPlanner.prepare(document: candidate, project: model.project, timeline: full, scope: scope,
                                                              expectedRevision: candidate.revision)
                try prepared.verifyRenderedTimeline(selected)
            } catch { return ContextDemoChatLink.unrenderable }
        }
        return nil
    }

    /// A clip's timeline and the full take's, kept for the project revision they were built for: the panel asks on every redraw.
    private func renderTimelines(_ clip: String) throws -> (selected: RenderTimeline, full: RenderTimeline) {
        guard let model else { throw ContextDemoError.invalidNarration }
        if let cached = timelineCache, cached.revision == model.projectRevision, cached.clip == clip { return (cached.selected, cached.full) }
        let full = try RenderCallerInputs.timeline(project: model.project)
        let selected = try RenderCallerInputs.timeline(project: model.project, clipID: clip)
        timelineCache = (model.projectRevision, clip, selected, full)
        return (selected, full)
    }

    /// Why the chat's range can't place anything (a removed clip, a start past the clip's end, a clip preview can't draw
    /// over), shown in the panel with **Use the playhead**. Review and Choose Image wait until the creator uses it.
    var chatProblem: String? {
        if case .unusable(let reason)? = chatResult() { return reason }
        return nil
    }

    /// Drops the chat's range: the next review or picture goes at the playhead.
    func useThePlayhead() {
        guard !busy, phase != .closed else { return }
        chatRange = nil
    }
    private var draftPlacement: ContextDemoPlacement? {
        guard let asset = selectedAsset else { return nil }
        return ContextDemoPlacement(id: selectedPlacementID ?? draftPlacementID, assetId: asset.id,
            source: TimeRange(start: trimStart, end: trimEnd), editedStartSeconds: editedStart)
    }

    func chooseKind(_ kind: ContextDemoTargetKind) {
        guard kind != targetKind || usesPicture, !busy, phase != .closed else { return }
        projectLaunch.stop()
        invalidateReview()
        usesPicture = false
        pictureName = nil
        targetKind = kind
    }
    func chooseStartingPoint(_ point: StartingPoint) {
        guard point != startingPoint, !busy, phase != .closed else { return }
        guard point == .picture else {
            if let kind = ContextDemoTargetKind(rawValue: point.rawValue) { chooseKind(kind) }
            return
        }
        projectLaunch.stop()
        invalidateReview()
        usesPicture = true
    }

    /// Makes the chosen PNG, JPEG or HEIF file a draft still at the narration position, ready to trim and place like a
    /// recording. Nothing is recorded and no permission is asked; the draft file is removed unless it is placed.
    func choosePicture(_ url: URL) {
        guard !busy, phase != .closed, let model else { return }
        if let chatProblem { message = chatProblem; return }
        if !usesPicture { chooseStartingPoint(.picture) }
        guard usesPicture else { return }
        invalidateReview()
        pictureName = url.lastPathComponent
        if let reason = unavailableReason { message = reason; return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let bytes = try IllustrativeCutawayAssets.readImage(at: url)
            let document = try model.contextDemoDraftDocument()
            let position = try replacingPlacementID.flatMap { id in document.placements.first { $0.id == id }?.editedStartSeconds }
                ?? chatPlacement()?.position ?? model.contextDemoPlayheadPosition()
            let token = generation
            snapshot = model.contextDemoSnapshot()
            self.document = document
            editedStart = (position * document.narration.sampleRate).rounded() / document.narration.sampleRate
            phase = .preparing
            let pictures = self.pictures
            operation = Task { [weak self] in
                do {
                    // The still runs the longest a placement may, so a longer length never needs the file chosen again.
                    let draft = try await pictures.preparePicture(bytes, projectID: document.projectId, reviewID: UUID(),
                        duration: IllustrativeCutawayAssets.pictureMaximumSeconds)
                    guard let self, self.generation == token, !Task.isCancelled else {
                        try? pictures.discard(draft.asset)
                        return
                    }
                    guard self.isCurrent else {
                        try? pictures.discard(draft.asset)
                        self.followEditor()
                        return
                    }
                    do { _ = try document.addingAsset(draft.asset, expectedRevision: document.revision) }
                    catch { try? pictures.discard(draft.asset); throw error }
                    self.recordedAsset = draft.asset
                    self.previewURL = draft.url
                    self.trimStart = 0
                    self.trimEnd = self.pictureLength(self.chatPlacement()?.length ?? self.captureSeconds, asset: draft.asset, document: document)
                    self.phase = .result
                    self.operation = nil
                } catch {
                    guard let self, self.generation == token, !Task.isCancelled else { return }
                    self.fail(error)
                }
            }
        } catch { fail(error) }
    }

    /// How long a picture shows: the chosen seconds, within its still and the narration after its position, on the sample grid.
    private func pictureLength(_ seconds: Double, asset: ContextDemoAsset, document: ContextDemoDocument) -> Double {
        let available = min(seconds, asset.durationSeconds, max(0, document.narration.durationSeconds - editedStart))
        return floor(available * document.narration.sampleRate) / document.narration.sampleRate
    }
    func setURL(_ text: String) {
        guard text != urlText, !busy, phase != .closed else { return }
        invalidateReview()
        urlText = text
    }
    func setAllowsPageScripts(_ allowed: Bool) {
        guard allowed != allowsPageScripts, !busy, phase != .closed else { return }
        invalidateReview()
        allowsPageScripts = allowed
    }
    func appendWebAction(_ action: ContextDemoWebAction) {
        guard !busy, phase != .closed, targetKind == .webPage else { return }
        do {
            switch action {
            case .navigate: throw ContextDemoPreparationError.invalidPlan
            case .scroll, .pause, .followLink: break
            }
            _ = try ContextDemoWebPlan.prepare(url: urlText, revision: "draft", actions: webActions + [action])
            invalidateReview()
            webActions.append(action)
        } catch { message = Self.message(for: error) }
    }
    func appendWebLink(elementID: String, destination: String) {
        guard !busy, phase != .closed, targetKind == .webPage else { return }
        do { appendWebAction(.followLink(elementID: elementID, destination: try ContextDemoURLPolicy.validate(destination))) }
        catch { message = Self.message(for: error) }
    }
    func removeWebAction(at index: Int) {
        guard !busy, phase != .closed, webActions.indices.contains(index) else { return }
        invalidateReview()
        webActions.remove(at: index)
    }
    func useProjectPreviewURL(_ text: String) {
        guard !busy, !projectLaunch.busy, phase != .closed else { return }
        do {
            _ = try ContextDemoURLPolicy.validate(text)
            setURL(text)
            chooseKind(.webPage)
        } catch { message = Self.message(for: error) }
    }
    func chooseProject(_ url: URL) {
        guard !busy, !desktopReview.isDraining, phase != .closed else { return }
        invalidateReview()
        securityScopedProjectURL?.stopAccessingSecurityScopedResource()
        securityScopedProjectURL = url.startAccessingSecurityScopedResource() ? url : nil
        projectURL = url
        projectLaunch.chooseDirectory(url)
    }
    func chooseWindow(_ id: UInt32?) {
        guard selectedWindowID != id, !busy, phase != .closed else { return }
        invalidateReview()
        selectedWindowID = id
    }
    /// Why a chat link can't start the draft afresh now, said in the panel's message line, or nil when it can (review 3c):
    /// not while a capture or picture is being prepared or recorded, and not while a finished recording waits unplaced, as
    /// it has no other copy and only the creator places or discards it. An unplaced copy of an imported picture is cleared
    /// by the link as before. The caller then changes nothing else: not the clip, the playhead or the draft.
    func refusesChatLink() -> String? {
        let reason: String
        if busy { reason = Self.busyForChatLink }
        else if let recordedAsset, !ContextDemoOwnPicture.isPicture(recordedAsset.target) { reason = Self.placeOrDiscardFirst }
        else { return nil }
        message = reason
        return reason
    }

    /// Fills in what the chat's link carries, from a fresh start (`clearDraft`): its starting point (Image file for a
    /// picture, Webpage URL for a page or an address; a link with neither keeps the one shown), its address and its range.
    /// Like typing into the panel, it only changes the draft: nothing loads or records. With `asksForAddress` (a saved link
    /// whose address nobody in this session gave) it opens Webpage URL empty and says in one line to paste the address.
    func fillFromChat(address: String?, clipID: String?, start: Double?, end: Double?, source: StartingPoint? = nil,
                      asksForAddress: Bool = false, clockKnown: Bool = true) {
        guard !busy, phase != .closed else { return }
        clearDraft()
        chatFills += 1
        if let point = source ?? (address == nil && !asksForAddress ? nil : .webPage) { chooseStartingPoint(point) }
        if let address, startingPoint == .webPage {
            urlText = address
            chatAddress = address
        }
        if let start, let end {
            let range = ChatRange(clipID: clipID, start: start, end: end, clockKnown: clockKnown)
            // An unusable range stays, so the panel says why beside Use the playhead.
            if case .usable(_, let length?)? = chatResult(range) { setCaptureSeconds(min(30, max(1, length.rounded(.up)))) }
            chatRange = range
        }
        // Last, as a new duration starts the review afresh; shown until the creator types or pastes into the field (`setURL`).
        if address == nil, asksForAddress, startingPoint == .webPage { message = Self.pasteTheAddress }
    }

    /// The chat range through `ContextDemoChatLink.placement`, the one way from the clip's clock to the narration, kept for
    /// the project revision it was worked out for.
    private func chatResult(_ range: ChatRange? = nil) -> ContextDemoChatLink.Placement? {
        guard let range = range ?? chatRange, let model else { return nil }
        guard range.clockKnown else { return .unusable(ContextDemoChatLink.unknownClock) }
        if let cached = chatCache, cached.revision == model.projectRevision, cached.range == range { return cached.result }
        let result = ContextDemoChatLink.placement(project: model.project, clipID: range.clipID, start: range.start, end: range.end)
        chatCache = (model.projectRevision, range, result)
        return result
    }

    /// The chat range's position and length when it can place something.
    private func chatPlacement() -> (position: Double, length: Double?)? {
        guard case .usable(let position, let length)? = chatResult() else { return nil }
        return (position, length)
    }

    func setCaptureSeconds(_ value: Double) {
        guard value.isFinite, (1...30).contains(value), value != captureSeconds, !busy, phase != .closed else { return }
        // A duration the creator picks replaces the chat's length; its position stays.
        chatRange?.end = nil
        if phase == .result, let asset = recordedAsset, ContextDemoOwnPicture.isPicture(asset.target), let document {
            // A chosen picture keeps its draft: only how long it shows changes.
            captureSeconds = value
            trimStart = 0
            trimEnd = pictureLength(value, asset: asset, document: document)
            return
        }
        invalidateReview(preservingDesktopInspection: true)
        captureSeconds = value
    }
    func setTrim(start: Double, end: Double, editedStart: Double) {
        guard !busy, phase != .closed else { return }
        guard let rate = document?.narration.sampleRate, rate.isFinite, rate > 0 else { return }
        trimStart = start.isFinite ? (start * rate).rounded() / rate : start
        if let asset = selectedAsset, end.isFinite, end >= asset.durationSeconds {
            trimEnd = floor(end * rate) / rate
        } else { trimEnd = end.isFinite ? (end * rate).rounded() / rate : end }
        self.editedStart = editedStart.isFinite ? (editedStart * rate).rounded() / rate : editedStart
    }

    func becameActive() {
        guard let pending = pendingPermission else { return }
        guard let model, model.contextDemoIsCurrent(pending.editor), phase != .closed else {
            pendingPermission = nil
            return
        }
        guard permissions.status(for: pending.notice.permission) == .granted else { return }
        pendingPermission = nil
        switch pending.step {
        case .refreshWindows: refreshWindows()
        case .inspectWindow: inspectDesktopWindow()
        case .review: review()
        case .start: start()
        }
    }

    private func requirePermissions(_ required: [ContextDemoPermission], for step: PermissionStep) -> Bool {
        guard let model else { return false }
        for permission in required {
            var status = permissions.status(for: permission)
            if status == .notAsked { status = permissions.request(permission) }
            guard status == .granted else {
                let notice = PermissionNotice(permission: permission, url: permissions.settingsURL(for: permission))
                pendingPermission = PendingPermission(step: step, notice: notice, editor: model.contextDemoSnapshot())
                return false
            }
        }
        pendingPermission = nil
        return true
    }

    func inspectDesktopWindow() {
        guard canInspectDesktopWindow, let window = selectedWindow,
              requirePermissions([.accessibility], for: .inspectWindow) else { return }
        invalidateReview()
        desktopReview.inspect(window: window)
        if desktopReview.snapshot != nil { desktopInspectionSnapshot = model?.contextDemoSnapshot() }
    }

    func appendDesktopAction(_ action: ContextDemoDesktopAction) {
        guard !busy, !desktopReview.isDraining, phase != .closed, targetKind != .webPage,
              desktopReview.matches(window: selectedWindow), let model, let desktopInspectionSnapshot,
              model.contextDemoIsCurrent(desktopInspectionSnapshot) else { return }
        invalidateReview(preservingDesktopInspection: true)
        desktopReview.append(action, duration: captureSeconds)
    }

    func removeDesktopAction(at index: Int) {
        guard !busy, !desktopReview.isDraining, phase != .closed else { return }
        invalidateReview(preservingDesktopInspection: true)
        desktopReview.removeAction(at: index)
    }

    private func desktopCurrent(generation token: UUID) -> ContextDemoDesktopCurrent? {
        guard generation == token, phase != .closed, isCurrent, let model, let request,
              let plan = desktopReview.plan, request == plan.request,
              desktopReview.matches(window: selectedWindow), let desktopInspectionSnapshot,
              model.contextDemoIsCurrent(desktopInspectionSnapshot) else { return nil }
        return ContextDemoDesktopCurrent(request: request, sourceContentKey: model.project.media.source.contentKey)
    }

    func refreshWindows() {
        guard canRefreshWindows else { return }
        guard let reason = backend.unavailableReason(for: .desktopApp) else {
            guard requirePermissions([.screenRecording], for: .refreshWindows) else { return }
            let token = UUID()
            windowGeneration = token
            loadingWindows = true
            windowOperation = Task { [weak self, backend] in
                do {
                    let targets = try await backend.targets()
                    guard let self, self.windowGeneration == token, !Task.isCancelled, self.phase != .closed else { return }
                    self.windows = targets
                    self.loadingWindows = false
                    if self.desktopReview.snapshot != nil, !self.desktopReview.matches(window: self.selectedWindow) {
                        self.invalidateReview()
                    }
                    if let selected = self.selectedWindowID, !targets.contains(where: { $0.id == selected }) {
                        self.chooseWindow(nil)
                    }
                    self.message = targets.isEmpty ? "No recordable app windows were found. Open the app, then refresh the list." : nil
                } catch {
                    guard let self, self.windowGeneration == token, !Task.isCancelled else { return }
                    self.loadingWindows = false
                    self.message = Self.message(for: error)
                }
            }
            return
        }
        message = reason
    }

    func review() {
        guard canReview, let model else { return }
        if desktopReview.usesActions {
            guard let desktopInspectionSnapshot, model.contextDemoIsCurrent(desktopInspectionSnapshot),
                  desktopReview.matches(window: selectedWindow) else {
                invalidateReview()
                message = ContextDemoDesktopError.stalePlan.errorDescription
                return
            }
        }
        let required: [ContextDemoPermission] = desktopReview.usesActions ? [.screenRecording, .accessibility] : [.screenRecording]
        guard requirePermissions(required, for: .review) else { return }
        invalidateReview(preservingDesktopInspection: true)
        do {
            let target = try target()
            let document = try model.contextDemoDraftDocument()
            let expected = model.contextDemoSnapshot()
            let token = generation
            snapshot = expected
            self.document = document
            let position = try replacingPlacementID.flatMap { id in document.placements.first { $0.id == id }?.editedStartSeconds }
                ?? chatPlacement()?.position ?? model.contextDemoPlayheadPosition()
            editedStart = (position * document.narration.sampleRate).rounded() / document.narration.sampleRate
            phase = .preparing
            let window = selectedWindow
            let seconds = captureSeconds
            let actions = targetKind == .webPage ? webActions : []
            let pageScripts = targetKind == .webPage && allowsPageScripts
            let desktopPlan = targetKind == .webPage ? nil : try desktopReview.prepare(
                request: ContextDemoCaptureRequest(id: UUID().uuidString, planId: document.planId,
                    revision: document.revision, target: target, durationSeconds: seconds, window: window?.binding),
                sourceContentKey: model.project.media.source.contentKey)
            operation = Task { [weak self, backend] in
                do {
                    let request: ContextDemoCaptureRequest
                    if let desktopPlan {
                        request = try await backend.prepare(desktopPlan: desktopPlan, document: document)
                        guard request == desktopPlan.request else { throw ContextDemoDesktopError.stalePlan }
                    } else {
                        request = try await backend.prepare(target: target, window: window, duration: seconds,
                            document: document, webActions: actions, allowsPageScripts: pageScripts)
                    }
                    try request.validate()
                    guard let self, self.generation == token, !Task.isCancelled else { return }
                    guard self.isCurrent else { self.followEditor(); return }
                    guard request.target == target, request.planId == document.planId, request.revision == document.revision,
                          request.durationSeconds == seconds else { throw ContextDemoUIError.staleReview }
                    if target.kind == .webPage, !actions.isEmpty || pageScripts {
                        let expected = try ContextDemoAutomation.prepare(request: request, actions: actions)
                        guard expected.request == request else { throw ContextDemoUIError.staleReview }
                    }
                    self.request = request
                    self.phase = .ready
                    self.operation = nil
                } catch {
                    guard let self, self.generation == token, !Task.isCancelled else { return }
                    self.fail(error)
                }
            }
        } catch { fail(error) }
    }

    func start() {
        guard canStart, let request else { return }
        let desktopActions = desktopReview.usesActions
        let required: [ContextDemoPermission] = desktopActions ? [.screenRecording, .accessibility] : [.screenRecording]
        guard requirePermissions(required, for: .start) else { return }
        let token = generation
        phase = .recording
        message = nil
        operation = Task { [weak self, backend] in
            do {
                let result: (asset: ContextDemoAsset, url: URL)
                if desktopActions {
                    result = try await backend.recordDesktop(request) { [weak self] in
                        self?.desktopCurrent(generation: token)
                    }
                } else {
                    result = try await backend.record(request) { [weak self] in
                        guard let self else { return false }
                        return self.generation == token && self.isCurrent
                    }
                }
                guard let self, self.generation == token, !Task.isCancelled else {
                    backend.discard(result.asset)
                    return
                }
                guard self.isCurrent else {
                    backend.discard(result.asset)
                    self.followEditor()
                    return
                }
                guard result.asset.requestId == request.id, result.asset.target == request.target,
                      result.asset.durationSeconds.isFinite, result.asset.durationSeconds > 0,
                      result.asset.durationSeconds <= request.durationSeconds + 0.5,
                      let document = self.document else {
                    backend.discard(result.asset)
                    throw ContextDemoUIError.invalidResult
                }
                do {
                    _ = try document.addingAsset(result.asset, expectedRevision: document.revision)
                    guard result.url.isFileURL, try backend.verifiedURL(for: result.asset) == result.url else {
                        throw ContextDemoUIError.invalidResult
                    }
                }
                catch { backend.discard(result.asset); throw error }
                self.recordedAsset = result.asset
                self.previewURL = result.url
                self.trimStart = 0
                let wanted = self.chatPlacement()?.length ?? .infinity
                let available = min(result.asset.durationSeconds, wanted, max(0, document.narration.durationSeconds - self.editedStart))
                self.trimEnd = floor(available * document.narration.sampleRate) / document.narration.sampleRate
                self.phase = .result
                self.operation = nil
            } catch {
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.fail(error)
            }
        }
    }

    func finishRecording() {
        guard phase == .recording else { return }
        backend.finish()
    }

    func cancel() {
        guard phase != .closed else { return }
        pendingPermission = nil
        projectLaunch.stop()
        desktopReview.invalidateInspection()
        desktopInspectionSnapshot = nil
        guard phase == .preparing || phase == .ready || phase == .recording else {
            backend.cancel()
            return
        }
        generation = UUID()
        operation?.cancel()
        operation = nil
        backend.cancel()
        request = nil
        snapshot = nil
        phase = recordedAsset == nil ? .choosing : .result
        message = nil
    }

    func followEditor() {
        guard phase != .closed, let model else { return }
        if let pendingPermission, !model.contextDemoIsCurrent(pendingPermission.editor) { self.pendingPermission = nil }
        if let desktopInspectionSnapshot, !model.contextDemoIsCurrent(desktopInspectionSnapshot) {
            desktopReview.invalidateInspection()
            self.desktopInspectionSnapshot = nil
            backend.cancel()
        }
        if let snapshot, !model.contextDemoIsCurrent(snapshot) {
            if let recordedAsset, ContextDemoOwnPicture.isPicture(recordedAsset.target) {
                // An unplaced picture that no longer fits goes, file and all, the way a new link clears it.
                clearDraft()
                message = "The source narration, selection or project changed, so the picture you chose was removed. Choose it again to place it. Your media and edits are safe."
            } else {
                generation = UUID()
                operation?.cancel()
                operation = nil
                backend.cancel()
                request = nil
                self.snapshot = nil
                phase = .stale
                message = "The source narration, selection or project changed. Review a new capture before placing this result. Your media and edits are safe."
            }
        }
        document = model.contextDemoDocument
    }

    func selectPlacement(_ id: String) {
        guard !busy, phase != .closed, let model else { return }
        replacingPlacementID = nil
        invalidateReview()
        document = model.contextDemoDocument
        guard let document, let placement = document.placements.first(where: { $0.id == id }),
              let asset = document.assets.first(where: { $0.id == placement.assetId }) else { return }
        do {
            previewURL = try verifiedURL(for: asset)
            selectedPlacementID = id
            trimStart = placement.source.start
            trimEnd = placement.source.end
            editedStart = placement.editedStartSeconds
            snapshot = model.contextDemoSnapshot()
            phase = .placed
        } catch { fail(error) }
    }

    @discardableResult func apply() -> Bool {
        guard canApply, let model, var next = document, let placement = draftPlacement, let snapshot else { return false }
        do {
            if let recordedAsset { next = try next.placing(asset: recordedAsset, placement: placement, expectedRevision: next.revision) }
            else { next = try next.replacingPlacement(placement, expectedRevision: next.revision) }
            let picture = (recordedAsset ?? selectedAsset).map { ContextDemoOwnPicture.isPicture($0.target) } ?? false
            let name = selectedPlacementID == nil ? (picture ? "Place picture" : "Place context demonstration") : recordedAsset == nil
                ? (picture ? "Trim picture" : "Trim context demonstration") : (picture ? "Replace with picture" : "Replace context demonstration")
            guard try model.commitContextDemoDocument(next, expected: snapshot, name: name) else { return false }
            document = model.contextDemoDocument
            recordedAsset = nil
            selectedPlacementID = placement.id
            replacingPlacementID = nil
            // The chat's range is used up: the next capture or picture goes at the playhead.
            chatRange = nil
            self.snapshot = model.contextDemoSnapshot()
            request = nil
            phase = .placed
            message = picture ? "Picture placed. Your narration continues underneath. Undo removes it."
                : "Demonstration placed. Your source narration continues underneath; capture audio is muted."
            return true
        } catch {
            if !isCurrent { followEditor() }
            else { message = Self.message(for: error) }
            return false
        }
    }

    func replaceSelected() {
        guard !busy, let id = selectedPlacementID, phase != .closed else { return }
        replacingPlacementID = id
        invalidateReview()
        selectedPlacementID = id
        phase = .choosing
        message = "Choose and review a new recording. The existing demonstration stays in the project until you apply its replacement."
    }

    @discardableResult func removeSelected() -> Bool {
        guard !busy, phase != .closed, let model, let id = selectedPlacementID,
              let document = model.contextDemoDocument else { return false }
        do {
            let next = try document.removingPlacement(id: id, expectedRevision: document.revision)
            guard try model.commitContextDemoDocument(next, expected: model.contextDemoSnapshot(), name: "Remove context demonstration") else { return false }
            replacingPlacementID = nil
            invalidateReview()
            self.document = model.contextDemoDocument
            message = "Demonstration removed. Your source media and narration are unchanged. Undo restores the placement."
            return true
        } catch { fail(error); return false }
    }

    func close() {
        guard phase != .closed else { return }
        let desktopOperation = desktopReview.usesActions || desktopReview.isDraining
            || request?.actions.first?.id == "desktop-plan" ? operation : nil
        cancel()
        projectLaunch.close()
        windowGeneration = UUID()
        windowOperation?.cancel()
        windowOperation = nil
        loadingWindows = false
        discardDraft()
        let scopedProjectURL = securityScopedProjectURL
        securityScopedProjectURL = nil
        if desktopReview.isDraining || desktopOperation != nil {
            Task { @MainActor [desktopReview, desktopOperation] in
                if let desktopOperation { await desktopOperation.value }
                await desktopReview.drain()
                scopedProjectURL?.stopAccessingSecurityScopedResource()
            }
        } else { scopedProjectURL?.stopAccessingSecurityScopedResource() }
        phase = .closed
    }

    func newCapture() {
        guard !busy, phase != .closed else { return }
        replacingPlacementID = nil
        invalidateReview()
    }

    private func target() throws -> ContextDemoTarget {
        if usesPicture { throw ContextDemoUIError.unavailable("Choose a PNG, JPEG or HEIF picture, or drop one on this panel.") }
        switch targetKind {
        case .webPage:
            let url = try ContextDemoURLPolicy.validate(urlText)
            return ContextDemoTarget(kind: .webPage, displayName: url.host ?? "Webpage", locator: url.absoluteString)
        case .codeProject:
            guard let projectURL, projectURL.isFileURL, selectedWindow != nil else {
                throw ContextDemoUIError.unavailable("Choose a project folder and the exact running app window to record. No project command runs automatically.")
            }
            return ContextDemoTarget(kind: .codeProject, displayName: projectURL.lastPathComponent, locator: projectURL.absoluteString)
        case .desktopApp:
            guard let window = selectedWindow else {
                throw ContextDemoUIError.unavailable("Choose the exact running app window to record.")
            }
            return ContextDemoTarget(kind: .desktopApp, displayName: window.applicationName, locator: window.binding.bundleID)
        }
    }

    private func invalidateReview(preservingDesktopInspection: Bool = false) {
        pendingPermission = nil
        if !preservingDesktopInspection {
            desktopReview.invalidateInspection()
            desktopInspectionSnapshot = nil
        }
        generation = UUID()
        draftPlacementID = UUID().uuidString
        operation?.cancel()
        operation = nil
        backend.cancel()
        request = nil
        snapshot = nil
        discardDraft()
        selectedPlacementID = replacingPlacementID
        phase = .choosing
        message = nil
    }
    /// Everything a previous link, page or picture left in the draft goes (review 2c): the address and its page JavaScript
    /// choice and page actions, any review or permission wait, an unplaced picture and its file, a replacement target and the
    /// chat's range. The starting point stays. A placed picture is the project's and is never touched, through Undo and Redo
    /// too: only the unplaced draft (`recordedAsset`) is discarded.
    private func clearDraft() {
        replacingPlacementID = nil
        invalidateReview()
        pictureName = nil
        urlText = ""
        chatAddress = nil
        allowsPageScripts = false
        webActions = []
        chatRange = nil
    }
    private func discardDraft() {
        previewURL = nil
        if let recordedAsset {
            if ContextDemoOwnPicture.isPicture(recordedAsset.target) { try? pictures.discard(recordedAsset) }
            else { backend.discard(recordedAsset) }
        }
        recordedAsset = nil
    }
    private func verifiedURL(for asset: ContextDemoAsset) throws -> URL {
        ContextDemoOwnPicture.isPicture(asset.target) ? try pictures.verifiedURL(for: asset) : try backend.verifiedURL(for: asset)
    }
    private func fail(_ error: Error) {
        operation = nil
        if error is CancellationError || (error as? ContextDemoError) == .cancelled {
            phase = .choosing
            message = nil
            return
        }
        phase = .failed
        message = Self.message(for: error)
        if let app = model?.app { Task { await app.logFailure(error, context: .contextDemo) } }
    }
    static func message(for error: Error) -> String {
        switch error {
        case let error as ContextDemoDesktopError: error.errorDescription ?? "The exact selected window could not be automated. Manual recording remains available."
        case let error as ContextDemoPreparationError: error.userMessage
        case let error as ContextDemoBrowserError: error.userMessage
        case let error as ContextDemoCaptureError:
            switch error {
            case .permissionRequired, .permissionDenied:
                "VoxClip couldn’t use Screen Recording access. Your media and edits are safe."
            case .targetUnavailable, .ambiguousTarget:
                "The selected window is unavailable or ambiguous. Refresh the window list and review the exact app window again."
            case .staleReview:
                "The selected app window or capture review changed or expired. Review the capture again."
            case .alreadyRecording:
                "A demonstration recording is still stopping. Wait for it to finish before starting another."
            case .encoderUnavailable:
                "The local H.264 recording encoder is unavailable. No capture was placed."
            case .fileBudgetExceeded:
                "The recording exceeded the 64 MiB local file limit and was discarded. Review a shorter capture."
            case .unsafeStorage:
                "The local demonstration storage is unsafe or unavailable. No capture was placed."
            case .invalidRecording:
                "The recorded file could not be verified as a usable local video. No capture was placed."
            case .startTimedOut, .finalizationTimedOut, .failedToStart, .interrupted, .invalidRequest:
                "The local recording did not complete safely. Review a shorter capture and try again. Your source media and edits are safe."
            }
        case IllustrativeCutawayAssetError.invalidImage:
            "Couldn’t use this picture. Choose a PNG, JPEG or HEIF file of up to 16 MB, at least 64 pixels on each side. Your media and edits are safe."
        case IllustrativeCutawayAssetError.invalidVideo:
            "Couldn’t prepare this picture. Nothing was placed. Your media and edits are safe."
        case ContextDemoUIError.unavailable(let reason): reason
        case ContextDemoUIError.staleReview, ContextDemoError.staleRevision, ContextDemoError.staleNarration:
            "The reviewed capture or source narration changed. Review it again before continuing. Your media and edits are safe."
        case ContextDemoError.unsupportedProjectPersistence:
            "Demonstration persistence is not connected to this project format yet. Nothing was placed or saved. Your media and edits are safe."
        case ContextDemoError.invalidPlacement, ContextDemoError.overlappingPlacements:
            "The trim must fit the narration and must not overlap another demonstration. Nothing was changed."
        case is CancellationError, ContextDemoError.cancelled: ""
        default:
            "The demonstration could not be prepared or recorded. Nothing was placed. Your media and edits are safe."
        }
    }
}

@MainActor final class ContextDemoWebCaptureLifetime {
    private(set) var isCancelled = false
    private(set) var browserFinished = false
    private(set) var browserFailure: Error?
    private var action: Task<Void, Never>?
    private var closed = false
    private let cancelCapture: @MainActor () -> Void
    private let stopBrowser: @MainActor () -> Void
    private let closeBrowser: @MainActor () -> Void

    init(cancelCapture: @escaping @MainActor () -> Void, stopBrowser: @escaping @MainActor () -> Void,
         closeBrowser: @escaping @MainActor () -> Void) {
        self.cancelCapture = cancelCapture
        self.stopBrowser = stopBrowser
        self.closeBrowser = closeBrowser
    }

    func retainAction(_ task: Task<Void, Never>) {
        guard !isCancelled, !closed else { task.cancel(); return }
        action = task
    }

    func actionsFinished() {
        guard !isCancelled, !closed else { return }
        browserFinished = true
    }

    func actionsFailed(_ error: Error) {
        guard !isCancelled, !closed else { return }
        browserFailure = error
        cancel()
    }

    func invalidate() { actionsFailed(ContextDemoBrowserError.targetUnavailable) }

    func cancel() {
        guard !isCancelled, !closed else { return }
        isCancelled = true
        cancelCapture()
        action?.cancel()
        stopBrowser()
    }

    func drainActions() async {
        action?.cancel()
        stopBrowser()
        if let action { await action.value }
        action = nil
    }

    func closeAfterCaptureDrained() {
        guard !closed else { return }
        closed = true
        closeBrowser()
    }
}

@MainActor final class ContextDemoLocalRecorder: ContextDemoRecording {
    private let capture: ContextDemoCaptureService
    private let desktopReview: ContextDemoDesktopReviewSession
    private let inspector = ContextDemoProjectInspector()
    private var reviewed: ContextDemoReviewedCapture?
    private var projectFacts: ContextDemoProjectSnapshot?
    private var browserReview: ContextDemoBrowserReview?
    private var reviewedPageScripts = false
    private var browser: ContextDemoBrowserSession?
    private var webCapture: ContextDemoWebCaptureLifetime?

    init(capture: ContextDemoCaptureService = ContextDemoCaptureService(),
         desktopReview: ContextDemoDesktopReviewSession? = nil) {
        self.capture = capture
        self.desktopReview = desktopReview ?? ContextDemoDesktopReviewSession()
    }

    func targets() async throws -> [ContextDemoCaptureTarget] { try await capture.targets() }

    func prepare(desktopPlan: ContextDemoDesktopPlan, document: ContextDemoDocument) async throws -> ContextDemoCaptureRequest {
        guard !desktopReview.isDraining else { throw ContextDemoDesktopError.alreadyRunning }
        guard webCapture == nil else { throw ContextDemoCaptureError.alreadyRecording }
        cancel()
        return try await desktopReview.prepareCapture(plan: desktopPlan, document: document, capture: capture)
    }

    func recordDesktop(_ request: ContextDemoCaptureRequest,
                       current: @escaping @MainActor () -> ContextDemoDesktopCurrent?) async throws -> (asset: ContextDemoAsset, url: URL) {
        guard webCapture == nil else { throw ContextDemoCaptureError.alreadyRecording }
        let result = try await desktopReview.record(request: request, capture: capture, current: current)
        return (result.asset, result.url)
    }

    func prepare(target: ContextDemoTarget, window: ContextDemoCaptureTarget?, duration: Double,
                 document: ContextDemoDocument) async throws -> ContextDemoCaptureRequest {
        try await prepare(target: target, window: window, duration: duration, document: document,
            webActions: [], allowsPageScripts: false)
    }

    func prepare(target: ContextDemoTarget, window: ContextDemoCaptureTarget?, duration: Double,
                 document: ContextDemoDocument, webActions: [ContextDemoWebAction],
                 allowsPageScripts: Bool) async throws -> ContextDemoCaptureRequest {
        guard !desktopReview.isDraining else { throw ContextDemoDesktopError.alreadyRunning }
        cancel()
        guard target.kind == .webPage || (webActions.isEmpty && !allowsPageScripts) else {
            throw ContextDemoPreparationError.invalidPlan
        }
        guard duration.isFinite, (1...30).contains(duration) else { throw ContextDemoCaptureError.invalidRequest }
        if target.kind == .webPage {
            let request = ContextDemoCaptureRequest(id: UUID().uuidString, planId: document.planId,
                revision: document.revision, target: target, durationSeconds: duration)
            let review = try ContextDemoAutomation.prepare(request: request, actions: webActions)
            browserReview = review
            reviewedPageScripts = allowsPageScripts
            webProjectID = document.projectId
            return review.request
        }
        guard let window else { throw ContextDemoCaptureError.targetUnavailable }
        var actions = [ContextDemoReviewedAction(id: "capture-window", summary:
            "Record only \(window.applicationName) — \(window.windowTitle), window \(window.id), for up to \(Int(duration)) seconds. No other windows, microphone or system audio are recorded."),
            ContextDemoReviewedAction(id: "manual-interactions", summary:
            "You demonstrate the actions in this window. VoxClip does not click, type, change files or run commands automatically.")]
        if target.kind == .codeProject {
            guard let directory = URL(string: target.locator) else { throw ContextDemoPreparationError.invalidDirectory }
            let approval = try ContextDemoProjectReadApproval.approve(selectedDirectory: directory)
            let facts = try await inspector.inspect(approval: approval)
            try Task.checkCancellation()
            projectFacts = facts
            actions.append(ContextDemoReviewedAction(id: "project-facts", summary:
                "Use the selected project folder \(directory.lastPathComponent). Read-only facts checked: \(facts.files.map(\.name).joined(separator: ", ")). No dependencies, scripts or server will be started."))
        }
        let request = ContextDemoCaptureRequest(id: UUID().uuidString, planId: document.planId,
            revision: document.revision, target: target, durationSeconds: duration, window: window.binding, actions: actions)
        reviewed = try await capture.prepare(request: request, projectId: document.projectId)
        return request
    }

    func record(_ request: ContextDemoCaptureRequest, isCurrent: @escaping @MainActor () -> Bool) async throws -> (asset: ContextDemoAsset, url: URL) {
        guard desktopReview.plan == nil, !desktopReview.isDraining else { throw ContextDemoDesktopError.stalePlan }
        guard isCurrent() else { throw ContextDemoUIError.staleReview }
        if request.target.kind == .webPage { return try await recordWebPage(request, isCurrent: isCurrent) }
        guard let reviewed, reviewed.request == request else { throw ContextDemoCaptureError.staleReview }
        if let projectFacts { try await inspector.validateCurrent(projectFacts) }
        try Task.checkCancellation()
        guard isCurrent() else { throw ContextDemoUIError.staleReview }
        let result = try await capture.start(reviewedPlan: reviewed, currentRequest: request)
        self.reviewed = nil
        return (result.asset, result.url)
    }

    private func recordWebPage(_ request: ContextDemoCaptureRequest, isCurrent: @escaping @MainActor () -> Bool) async throws -> (asset: ContextDemoAsset, url: URL) {
        guard webCapture == nil else { throw ContextDemoCaptureError.alreadyRecording }
        guard let review = browserReview, review.request == request, let projectID = webProjectID else {
            throw ContextDemoPreparationError.stalePlan
        }
        let approval = try review.approve(currentRequest: request)
        let allowsPageScripts = reviewedPageScripts
        let browser = ContextDemoBrowserSession()
        let lifetime = ContextDemoWebCaptureLifetime(cancelCapture: { [weak self, weak browser] in
            guard let self, let browser, self.browser === browser else { return }
            self.capture.cancel()
        }, stopBrowser: { browser.stop() }, closeBrowser: { browser.cancel() })
        self.browser = browser
        webCapture = lifetime
        browserReview = nil
        webProjectID = nil
        browser.onInvalidated = { [weak self, weak browser, weak lifetime] in
            guard let self, let browser, let lifetime,
                  self.browser === browser, self.webCapture === lifetime else { return }
            lifetime.invalidate()
        }
        defer {
            lifetime.closeAfterCaptureDrained()
            if self.browser === browser { self.browser = nil }
            if webCapture === lifetime { webCapture = nil }
        }
        do {
            let target = try browser.start(review: review, approval: approval, currentRequest: request,
                allowsPageScripts: allowsPageScripts)
            let captureRequest = try review.captureRequest(window: target.window)
            let captureReview = try await capture.prepare(request: captureRequest, projectId: projectID)
            try Task.checkCancellation()
            _ = try browser.validatedCaptureTarget()
            guard webCapture === lifetime, !lifetime.isCancelled, isCurrent() else { throw ContextDemoPreparationError.stalePlan }
            let result = try await capture.start(reviewedPlan: captureReview, currentRequest: captureRequest) { [weak self, weak browser, weak lifetime] in
                guard let self, let browser, let lifetime, self.webCapture === lifetime else { return }
                guard !lifetime.isCancelled, isCurrent() else { lifetime.cancel(); return }
                lifetime.retainAction(Task { [weak self, weak lifetime, browser] in
                    do {
                        try await browser.run { [weak self, weak lifetime] in
                            guard let self, let lifetime, self.webCapture === lifetime,
                                  !lifetime.isCancelled, isCurrent() else { return nil }
                            return request
                        }
                        guard let self, let lifetime, self.webCapture === lifetime, !Task.isCancelled else { return }
                        lifetime.actionsFinished()
                    } catch {
                        guard let self, let lifetime, self.webCapture === lifetime, !Task.isCancelled else { return }
                        lifetime.actionsFailed(error)
                    }
                })
            }
            let actionsFinished = lifetime.browserFinished && lifetime.browserFailure == nil && !lifetime.isCancelled
            await lifetime.drainActions()
            guard actionsFinished, !lifetime.isCancelled else {
                try capture.discard(result.asset)
                throw lifetime.browserFailure ?? ContextDemoBrowserError.navigationTimedOut
            }
            do {
                try Task.checkCancellation()
                _ = try browser.validatedCaptureTarget()
                guard isCurrent() else { throw ContextDemoPreparationError.stalePlan }
            } catch {
                try capture.discard(result.asset)
                throw error
            }
            return (result.asset, result.url)
        } catch {
            lifetime.cancel()
            await lifetime.drainActions()
            throw lifetime.browserFailure ?? error
        }
    }

    private var webProjectID: String?

    func finish() { capture.finish() }
    func cancel() {
        desktopReview.cancelCapture()
        if let webCapture { webCapture.cancel() } else { capture.cancel() }
        reviewed = nil
        projectFacts = nil
        webProjectID = nil
        browserReview = nil
        reviewedPageScripts = false
    }
    func discard(_ asset: ContextDemoAsset) { try? capture.discard(asset) }
    func verifiedURL(for asset: ContextDemoAsset) throws -> URL { try capture.verifiedURL(for: asset) }
}
