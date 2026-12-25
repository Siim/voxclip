import AppKit
import QuartzCore
import VoxClipCore

// The v2 timeline's AppKit lanes (ux/v2 notes.md §6, impl-plan V7a, V7b and V9): overview,
// ruler with In/Out, V1 filmstrip, A1 audio, CC cues, FX Motion, headers, scrollers and playhead. No view is wider
// than the panel: the viewport maps time to points, and each lane draws only what it shows.
// The playhead is its own layer, moved by transform, so playback never redraws a lane.

/// The panel's rows below its toolbar, in points from the canvas top (notes.md §6).
enum TimelineMetrics {
    struct Row: Equatable {
        let y: CGFloat
        let height: CGFloat
        var maxY: CGFloat { y + height }
    }
    static let toolbar: CGFloat = 28
    static let editBar: CGFloat = 28
    /// The track headers' column. Lanes start after it.
    static let header: CGFloat = 112
    /// Lane after a fitted range, where the Out bracket and the last label sit (notes.md:
    /// 936 pt of time in a 944 pt lane).
    static let trailing: CGFloat = 8
    /// How near the pointer In, Out or a closed cut's seam must be to take a drag or a double-click.
    static let reach: CGFloat = 5
    /// How near a double-click restores a closed cut: half its 24 pt target (issue #136).
    static let seamReach = CGFloat(TimelineGraphics.minimumHitTarget / 2)
    /// The join row below A1 while a story clip has joins: a 24 pt control with a point above and below.
    static let joinRowHeight = CGFloat(TimelineGraphics.minimumHitTarget) + 2
    /// The join row with `lines` lines of controls (G3): each 24 pt with a point between and around them.
    static func joinRowHeight(lines: Int) -> CGFloat { CGFloat(max(1, lines)) * (CGFloat(TimelineGraphics.minimumHitTarget) + 1) + 1 }
    static let trimReach: CGFloat = 12
    static let overview = Row(y: 0, height: 24)
    static let ruler = Row(y: 24, height: 22)
    static let tracks = rows(.medium)
    /// Each lane's row; `joins` high (with its 1 pt gap) after A1 for the join row, or none.
    static func rows(_ height: TrackHeight, counts: [TimelineItemLane: Int] = [:], slivers: Set<TimelineItemLane> = [], joins: CGFloat = 0) -> [Row] {
        var y: CGFloat = 47
        return TimelineItemLane.allCases.map { lane in
            let value = slivers.contains(lane) ? 10 : height.heights[lane.index] * CGFloat(counts[lane] ?? 1)
            let joinRow: CGFloat = lane == .voice && joins > 0 ? joins + 1 : 0
            defer { y += value + 1 + joinRow }
            return Row(y: y, height: value)
        }
    }
    static var audio: Row { tracks[TimelineItemLane.voice.index] }
    static var tracksEnd: CGFloat { tracks.last?.maxY ?? ruler.maxY }
    static let height: CGFloat = tracksEnd + 10
}

/// What the lanes show of one axis: points per second and the time at the lane's left edge.
struct TimelineViewport: Equatable {
    var axis: TimelineAxis
    var ptPerSecond: Double
    /// Seconds on `axis` at the lane's x 0.
    var origin: Double
    /// The lane's width in points, after the track headers.
    var width: Double

    /// A fitted range keeps this much lane before and after it (f1: -1.0 s to 44.2 s).
    static let margin = 1.0

    func x(_ time: Double) -> Double { (time - origin) * ptPerSecond }
    func time(atX x: Double) -> Double { origin + x / ptPerSecond }
    var visible: ClosedRange<Double> { origin...(origin + max(0, width) / ptPerSecond) }

    /// `range` with a second of lane before and after it, in the lane less its trailing room.
    static func fitting(_ range: ClosedRange<Double>, width: Double, axis: TimelineAxis) -> TimelineViewport {
        let span = max(1, range.upperBound - range.lowerBound) + 2 * margin
        let usable = max(1, width - Double(TimelineMetrics.trailing))
        return TimelineViewport(axis: axis, ptPerSecond: usable / span, origin: range.lowerBound - margin, width: width)
    }

    /// The same zoom on `axis`, starting a second before `start` (notes.md §6: Source keeps
    /// Edited's points per second; only the axis changes).
    func switched(to axis: TimelineAxis, start: Double) -> TimelineViewport {
        TimelineViewport(axis: axis, ptPerSecond: ptPerSecond, origin: start - Self.margin, width: width)
    }

    /// Pages so `time` shows: when it is off either edge, the window starts a second before it, or a quarter of the view
    /// when the view spans under four seconds, so at a high zoom `time` and what follows it stay in view (L8).
    func showing(_ time: Double) -> TimelineViewport {
        let span: Double = max(0, width - Double(TimelineMetrics.trailing)) / ptPerSecond
        let end = origin + span
        guard time.isFinite, time < origin || time > end else { return self }
        var next = self
        next.origin = time - min(Self.margin, span / 4)
        return next
    }

    /// Scrolled by `points` (positive is later), kept within `content` and its margins.
    func panned(by points: Double, within content: ClosedRange<Double>) -> TimelineViewport {
        var next = self
        let lower = content.lowerBound - Self.margin
        let upper = max(lower, content.upperBound + Self.margin - max(0, width - Double(TimelineMetrics.trailing)) / ptPerSecond)
        next.origin = (origin + points / ptPerSecond).clamped(to: lower...upper)
        return next
    }
}

/// What the timeline shows of the editor, taken from the model when it changes.
struct TimelineContent: Equatable {
    var axis = TimelineAxis.edited
    /// The axis's length: the scope's output on Edited, the take on Source.
    var length = 0.0
    var takeLength = 0.0
    var displayRange: ClosedRange<Double> = 0...0
    var overviewRange: ClosedRange<Double> = 0...0
    var showsSurroundingContext = true
    /// The open clip, or nil on Full Take.
    var scope: String?
    /// The open clip in take time.
    var scopeSource: ClosedRange<Double>?
    /// In and Out on the axis.
    var inOut: ClosedRange<Double>?
    /// The selection on the axis.
    var selection: ClosedRange<Double>?
    /// The proposal's pending changes on the axis (V14, V15).
    var changes: [ClosedRange<Double>] = []
    var agentGhosts: [AgentProposalGhost] = []
    var cues: [TimelineCue] = []
    var itemLayout: TimelineItemLayout?
    var items: [TimelineItemDisplay] = []
    var musicGraphics = TimelineMusicGraphics()
    var clips: [TimelineOverviewClip] = []
    var workingClipIDs: Set<String> = []
    var story: StoryTimelineLayout?
    var partMarkers: [StoryTimelineLayout.Marker] = []
    /// The story clip's joins at their edits on the axis (issue #136).
    var joins: [TimelineJoinGraphic] = []
    var recordingRegions: [ProjectClock.Region] = []
    var recordingGaps: [Range<Double>] = []
    var recordingRate = 48_000.0
    /// The scope's pieces and the take's waveform, for A1, and on Source the cut ranges in it.
    var pieces = TimelinePieces([])
    var waveform: WaveformData?

    mutating func useStorySource(_ story: StoryTimelineLayout) {
        showsSurroundingContext = false
        let takeCuts = story.parts.flatMap { pieces.gaps(within: $0.take, minimum: TimelineContent.removedFloor) }.sorted { $0.lowerBound < $1.lowerBound }
        removed = takeCuts.flatMap { story.ranges(forSource: $0) }.sorted { $0.lowerBound < $1.lowerBound }
        pieces = story.sourcePieces(pieces)
        cues = cues.flatMap { cue in
            story.ranges(forSource: cue.range).map { range in
                let cuts = removed.compactMap { cut -> Range<Double>? in
                    let lower = max(cut.lowerBound, range.lowerBound), upper = min(cut.upperBound, range.upperBound)
                    return lower < upper ? lower..<upper : nil
                }
                return TimelineCue(range: range, text: cue.text, cuts: cuts)
            }
        }.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }
    var removed: [Range<Double>] = []
    /// Removed take shorter than this is sample rounding, not a cut: a real cut of any length is kept and the lanes
    /// cull what is under half a point at the zoom (G13).
    static let removedFloor = 0.0001
    /// The scope's kept words in take time while there is no waveform (design §5.4.10).
    var words: [Range<Double>] = []
}

/// The lanes and the playhead for one editor. It follows the model by itself: content
/// changes redraw the lanes that show them; playhead changes move only the playhead layers.
@MainActor final class TimelineCanvasView: NSView {
    let model: EditorModel
    let shell: WorkspaceShell?
    var headerWidth: CGFloat { (shell?.layout.windowWidth ?? Double(window?.frame.width ?? bounds.width)) < 1000 ? 64 : TimelineMetrics.header }
    let video = VideoLane()
    let captions = CaptionLane()
    let motion = TimelineConnectedLane(.effects)
    let music = TimelineConnectedLane(.music)
    let effects = TimelineConnectedLane(.titles)
    let pictures = TimelineConnectedLane(.pictures)
    let sounds = TimelineConnectedLane(.sounds)
    let trackClip = TimelineTrackClip()
    /// The join row's controls by the part each leads into (K7), so a pan never hands one join's control, and its focus,
    /// to another.
    private var storyJoinButtons: [String: NSButton] = [:]
    let headers = TimelineItemLane.allCases.map { TrackHeaderView(id: $0.rawValue, name: $0.title) }
    var trackLanes: [TimelineLane] { [captions, effects, pictures, motion, video, audio, sounds, music] }
    var connectedLanes: [TimelineConnectedLane] { [effects, pictures, motion, sounds, music] }
    func header(_ lane: TimelineItemLane) -> TrackHeaderView { headers[lane.index] }
    private var overviewExtraHeight: CGFloat { CGFloat(content.recordingRegions.count) * TimelineOverviewLane.recordingRowHeight }
    var rulerRow: TimelineMetrics.Row { .init(y: TimelineMetrics.ruler.y + overviewExtraHeight, height: TimelineMetrics.ruler.height) }
    var trackRows: [TimelineMetrics.Row] {
        var counts = content.itemLayout?.rowCounts.filter { $0.key != .video && $0.key != .voice } ?? [:]
        for ghost in content.agentGhosts where ghost.row > 0 {
            counts[ghost.lane] = max(counts[ghost.lane, default: 1], ghost.row + 1)
        }
        let joins: CGFloat = content.joins.isEmpty ? 0 : TimelineMetrics.joinRowHeight(lines: joinLines)
        return TimelineMetrics.rows(trackHeight, counts: counts, slivers: sliverLanes, joins: joins)
            .map { .init(y: $0.y + overviewExtraHeight, height: $0.height) }
    }
    /// The lanes drawn as 10 pt slivers: the collapsed ones until All tracks, an empty Words row (G19), and in a
    /// compact chat every empty lane.
    var sliverLanes: Set<TimelineItemLane> {
        var slivers = collapsedLanes
        var occupied = Set(content.items.map(\.item.lane) + content.agentGhosts.map(\.lane))
        if !content.cues.isEmpty { occupied.insert(.captions) }
        if !content.pieces.pieces.isEmpty { occupied.formUnion([.video, .voice]) }
        if !model.timelineAllTracks, !occupied.contains(.captions) { slivers.insert(.captions) }
        if compactChat { slivers.formUnion(Set(TimelineItemLane.allCases).subtracting(occupied)) }
        return slivers
    }
    /// The lanes the last layout collapsed (G5): their items are drawn in the sliver and take no pointer; VoiceOver and
    /// the keyboard still reach them, and selecting one opens its lane.
    private(set) var collapsedItemLanes: Set<TimelineItemLane> = []
    /// The rows the last layout placed the lanes in, so any change of rows (a selection opening a lane, G6) lays out again.
    private var laidOutRows: [TimelineMetrics.Row] = []
    /// The lanes collapsed to slivers until All tracks (issue #136): all but the words, the parts and the voice, and
    /// any lane holding a selected item or a proposal. A sliver keeps its items, editing and accessibility.
    private var collapsedLanes: Set<TimelineItemLane> {
        var keep = Set(content.agentGhosts.map(\.lane))
        let selected = model.timelineItemSelection
        for item in content.items where selected.contains(item.item.id) { keep.insert(item.item.lane) }
        return TimelineGraphics.collapsedLanes(allTracks: model.timelineAllTracks, keep: keep)
    }
    var compactChat = false {
        didSet { if compactChat != oldValue { needsLayout = true } }
    }
    /// The join row below A1 while a story clip has joins (issue #136).
    var joinRow: TimelineMetrics.Row? {
        guard !content.joins.isEmpty else { return nil }
        let voice = trackRows[TimelineItemLane.voice.index]
        return .init(y: voice.maxY + 1, height: TimelineMetrics.joinRowHeight(lines: joinLines))
    }
    /// The join row's lines at the current zoom (G3), from the last placement of its controls.
    private(set) var joinLines = 1
    /// All tracks (issue #136), inline in the header column beside the ruler: a checkbox, so its state is a shape.
    let allTracksToggle = NSButton(checkboxWithTitle: "All tracks", target: nil, action: nil)
    /// The join row's lane and its header.
    let joinLane = TimelineLane()
    let joinHeader = TrackHeaderView(id: "JN", name: "Joins")
    let horizontalScroller = TimelineScroller()
    let verticalScroller = TimelineScroller()
    var trackHeight: TrackHeight { shell?.layout.trackHeight ?? .medium }
    private(set) var verticalOffset = 0.0
    var onZoom: ((Double) -> Void)?
    private var zoomStep = 0
    let overview = TimelineOverviewLane()
    let ruler = TimelineRulerLane()
    let bed = TimelineTrackBed()
    let audio = TimelineAudioLane()
    let overlay = TimelineOverlayView()
    let itemOverlay = TimelineItemOverlay()
    var itemFragments: [TimelineItemFragment] = []
    private(set) var itemPlan: EditPlan?
    private var itemLayoutRevision: (project: Int, effects: Int)?
    private(set) var viewport = TimelineViewport(axis: .edited, ptPerSecond: 20, origin: -TimelineViewport.margin, width: 944)
    private(set) var content = TimelineContent()
    private var chatAim: AgentAim?

    func setChatAim(_ aim: AgentAim) {
        guard chatAim != aim else { return }
        chatAim = aim
        needsLayout = true
    }

    private var aimedRange: ClosedRange<Double>? {
        guard let aim = chatAim, aim.kind == .range, aim.clipId == model.renderedActiveClipID,
              let start = aim.start, let end = aim.end, let timeline = model.renderTimeline else { return nil }
        let lower = model.timelineTime(source: timeline.sourceTime(start), on: model.timelineAxis, edited: start)
        let upper = model.timelineTime(source: timeline.sourceTime(end), on: model.timelineAxis, edited: end)
        return lower < upper ? lower...upper : nil
    }
    /// The viewport fits the scope's Edited length and follows it; a pan that moves the
    /// view ends that until the scope or the take changes.
    private var fitted = true
    private var observations: [ShellObservation] = []
    lazy var interaction = TimelineInteraction(canvas: self)
    private let playheadElement = TimelineSliderElement()
    private let inElement = TimelineSliderElement()
    private let outElement = TimelineSliderElement()
    private let selectionElement = TimelineSelectionElement()
    private var lastProposalFocus: UUID?
    var itemAXGroups: [TimelineItemLane: NSAccessibilityElement] = [:]
    var itemAXKeyframes: [TimelineItemID: [Int: TimelineSliderElement]] = [:]
    var itemAXElements: [TimelineItemID: TimelineSliderElement] = [:]
    var itemAXEdges: [TimelineItemID: [TimelineSliderElement]] = [:]

    init(model: EditorModel, shell: WorkspaceShell? = nil) {
        self.model = model
        self.shell = shell
        zoomStep = model.timelineZoomStep
        let initialWidth: CGFloat = 1056
        let initialHeight: CGFloat = TimelineMetrics.height
        let initialSize: NSSize = NSSize(width: initialWidth, height: initialHeight)
        super.init(frame: NSRect(origin: .zero, size: initialSize))
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        identifier = NSUserInterfaceItemIdentifier("voxclip.timeline.canvas")
        for lane in [overview, ruler, bed] as [NSView] { addSubview(lane) }
        addSubview(trackClip)
        for lane in trackLanes { trackClip.addSubview(lane) }
        for header in headers { trackClip.addSubview(header) }
        trackClip.addSubview(joinLane)
        trackClip.addSubview(joinHeader)
        allTracksToggle.target = self
        allTracksToggle.action = #selector(toggleAllTracks)
        allTracksToggle.controlSize = .small
        allTracksToggle.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        allTracksToggle.setAccessibilityLabel("All tracks")
        allTracksToggle.setAccessibilityIdentifier("voxclip.timeline.allTracks")
        allTracksToggle.toolTip = "Show every track. Off, the timeline shows Words, Parts and Voice."
        addSubview(allTracksToggle)
        header(.voice).action = { [weak model] in
            guard let model else { return }
            let muted: Bool = model.previewMuted
            model.previewMuted = !muted
        }
        header(.captions).action = { [weak model] in
            guard let model else { return }
            model.setCaptionsEnabled(model.activeCaptions.styleId == "off")
        }
        header(.effects).action = { [weak self] in self?.openMotionCue() }
        header(.music).action = { [weak self] in
            guard let self else { return }
            (self.shell ?? self.model.app.shell).showMusic(for: self.model)
        }
        addSubview(overlay)
        addSubview(itemOverlay)
        addSubview(horizontalScroller); addSubview(verticalScroller)
        horizontalScroller.changed = { [weak self] fraction in self?.scroll(to: fraction) }
        verticalScroller.vertical = true
        verticalScroller.changed = { [weak self] fraction in
            guard let self else { return }
            self.verticalOffset = fraction * self.verticalMaximum
            self.layoutLanes()
        }
        configureAccessibility()
        toolTip = "Drag across the waveform to select words, then Cut selection. With Snapping off a drag keeps an exact range. Drag the ruler to scrub. Drag an In or Out bracket to trim by word. Double-click a cut to restore it."
        layoutLanes()
        observations = [
            ShellObservation { [weak self] in self?.renderContent() },
            ShellObservation { [weak self] in self?.followPlayhead() },
            ShellObservation { [weak self] in self?.followProposalFocus() },
            ShellObservation { [weak self] in
                guard let self else { return }
                let next = model.timelineZoomStep
                let delta = next - self.zoomStep
                self.zoomStep = next
                if delta != 0 { self.zoom(by: pow(1.4, Double(delta))) }
            },
            ShellObservation { [weak self] in
                guard let self else { return }
                _ = self.shell?.layout.trackHeight
                _ = self.shell?.layout.windowWidth
                _ = model.timelineAllTracks
                self.header(.voice).update(on: !model.previewMuted, enabled: true)
                self.header(.captions).update(on: model.activeCaptions.styleId != "off", enabled: model.capabilities.writable)
                self.layoutLanes()
            }
        ]
    }
    required init?(coder: NSCoder) { nil }

    func tearDown() {
        observations.forEach { $0.cancel() }
        observations = []
        interaction.cancel()
        video.cancelLoads()
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool {
        model.focusedPane = .timeline
        return true
    }

    /// The lane's width after the headers.
    private var laneWidth: Double { max(1, Double(bounds.width - headerWidth)) }

    override func layout() {
        super.layout()
        layoutLanes()
    }

    /// A move to a display with another backing scale keeps the point frame, so no layout runs. Apply again so the
    /// seams the lanes draw, VoiceOver reads and a double-click restores follow the new device pixels (VM1).
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        apply()
    }

    private func layoutLanes() {
        let width = bounds.width
        overview.frame = NSRect(x: 0, y: TimelineMetrics.overview.y, width: width, height: TimelineMetrics.overview.height + overviewExtraHeight)
        ruler.frame = NSRect(x: 0, y: rulerRow.y, width: width, height: rulerRow.height)
        bed.frame = NSRect(x: 0, y: rulerRow.maxY, width: width, height: max(0, bounds.height - rulerRow.maxY))
        let rows = trackRows
        laidOutRows = rows
        collapsedItemLanes = sliverLanes.subtracting([.video, .voice])
        let trackRoom = max(0, bounds.height - rulerRow.maxY - 10)
        trackClip.frame = NSRect(x: 0, y: rulerRow.maxY, width: width, height: trackRoom)
        verticalOffset = verticalOffset.clamped(to: 0...verticalMaximum)
        for (index, lane) in trackLanes.enumerated() {
            let row = rows[index]
            lane.frame = NSRect(x: 0, y: row.y - rulerRow.maxY - verticalOffset, width: width, height: row.height)
            headers[index].frame = NSRect(x: 0, y: lane.frame.minY, width: headerWidth - 1, height: row.height)
            headers[index].toolTip = row.height == 10 ? headers[index].name : nil
        }
        let joinFrame = joinRow.map { NSRect(x: 0, y: $0.y - rulerRow.maxY - verticalOffset, width: width, height: $0.height) }
        joinLane.isHidden = joinFrame == nil
        joinHeader.isHidden = joinFrame == nil
        if let joinFrame {
            joinLane.frame = joinFrame
            joinHeader.frame = NSRect(x: 0, y: joinFrame.minY, width: headerWidth - 1, height: joinFrame.height)
        }
        for lane in [overview, ruler, bed, joinLane] + trackLanes { lane.headerWidth = headerWidth }
        let target = CGFloat(TimelineGraphics.minimumHitTarget)
        allTracksToggle.title = headerWidth < 100 ? "All" : "All tracks"
        allTracksToggle.state = model.timelineAllTracks ? .on : .off
        allTracksToggle.frame = NSRect(x: 8, y: rulerRow.y + rulerRow.height / 2 - target / 2, width: headerWidth - 14, height: target)
        overlay.headerWidth = headerWidth
        overlay.head.frame.origin.y = rulerRow.y + 11
        let lineHeight: CGFloat = max(0, min(trackClip.frame.maxY, rows.last!.maxY - verticalOffset) - rulerRow.maxY + 1)
        overlay.placeLine(y: rulerRow.maxY - 1, height: lineHeight)
        overlay.frame = bounds
        itemOverlay.frame = bounds
        // The viewport carries the width the lanes draw and clip to, to the device pixel (M3): every mark, seam, element
        // and restore is decided at that one width.
        if viewport.width != laneWidth {
            viewport = fitted ? fittedViewport(for: content) : TimelineViewport(axis: viewport.axis, ptPerSecond: viewport.ptPerSecond, origin: viewport.origin, width: laneWidth)
        }
        apply()
    }

    // MARK: Following the model

    /// Takes what the lanes show from the model. A new scope or take fits the viewport
    /// again. While it is fitted, Edited fits again when its length changes (a cut, a
    /// restore or a trim) or when it comes back from Source; `keepingZoom` skips that once,
    /// so an edge dropped on the timeline stays under the pointer. Source is take time,
    /// which cuts and trims do not move, so it keeps its view. A new axis keeps the zoom.
    /// It reads no playhead, so playback never runs it.
    func renderContent(keepingZoom: Bool = false) {
        _ = model.transcriptRevision
        let revision = model.projectRevision
        let effectsRevision = model.timelineEffectsRevision
        interaction.reconcile()
        let axis = model.timelineAxis
        var next = TimelineContent()
        next.axis = axis
        next.length = model.timelineLength(on: axis)
        next.takeLength = model.recordingTimelineDuration
        next.displayRange = model.timelineDisplayRange(on: axis)
        next.overviewRange = model.timelineOverviewRange
        next.showsSurroundingContext = !model.focusesClip
        next.scope = model.scopeBounds == nil ? nil : model.activeClip?.id
        next.scopeSource = model.scopeSourceRange
        next.inOut = model.timelineInOut(on: axis)
        next.selection = model.timelineSelection(on: axis)
        next.changes = model.timelinePendingChanges(on: axis)
        next.clips = model.timelineOverviewClips
        next.workingClipIDs = model.agentChat.activeWorkerClipIDs
        next.pieces = model.timelinePieces
        next.story = model.storyTimeline
        next.partMarkers = next.story?.markers(on: axis, pieces: next.pieces) ?? []
        if let parts = model.activeClip?.parts, let story = next.story {
            // Only parts the edit keeps join, and only to the kept part before them (G11).
            let kept = Set(story.parts.filter { $0.edited != nil }.map(\.position))
            next.joins = TimelineGraphics.joins(parts: parts, kept: next.partMarkers.filter { kept.contains($0.position) }
                .map { (position: $0.position, time: $0.range.lowerBound) })
        }
        if model.hasSeveralRecordings, let clock = model.recordingClock {
            next.recordingRegions = clock.regions
            next.recordingRate = Double(clock.sampleRate)
            next.recordingGaps = clock.guardGaps.map { Double($0.lowerBound) / next.recordingRate..<Double($0.upperBound) / next.recordingRate }
        }
        next.waveform = model.waveform
        // A gap between recordings holds no take, so it is never hatched as removed (G12).
        next.removed = axis == .source ? TimelineGraphics.removed(model.timelineRemovedRanges(next.pieces), excluding: next.recordingGaps) : []
        next.words = next.waveform == nil ? model.timelineKeptWords : []
        next.cues = model.timelineCaptionCues(on: axis, removed: next.removed)
        let sameItems = itemLayoutRevision?.project == revision && itemLayoutRevision?.effects == effectsRevision
            && axis == content.axis && next.scope == content.scope
        if sameItems {
            next.itemLayout = content.itemLayout
            next.items = content.items
        } else if let plan = model.itemEditPlan {
            itemLayoutRevision = (project: revision, effects: effectsRevision)
            itemPlan = plan
            let layout = TimelineItems.layout(project: model.project, plan: plan, scope: model.itemEditScope, axis: axis)
            next.itemLayout = layout
            next.items = layout.items.map { item in
                var range: Range<Double>?
                if case .part(let id) = item.id, let position = model.activeClip?.parts?.firstIndex(where: { $0.id == id }) {
                    range = next.partMarkers.first { $0.position == position }?.range
                }
                return model.timelineItemDisplay(item, axis: axis, story: next.story, partRange: range)
            }
        } else { itemPlan = nil; itemLayoutRevision = nil }
        let staged = model.stagedTimelineDucking
        if let plan = itemPlan, let track = next.items.lazy.compactMap(\.audio?.music).first {
            let contour = staged.flatMap { $0.revision == revision ? $0.contour : nil }
            if sameItems && (contour == nil ? content.musicGraphics.usesFallback : content.musicGraphics.contour == contour) {
                next.musicGraphics = content.musicGraphics
            } else {
                next.musicGraphics = model.timelineMusicGraphics(track: track, plan: plan, staged: contour)
            }
        }
        if axis == .source, let story = next.story, !story.usesRecordingClock { next.useStorySource(story) }
        next.agentGhosts = model.timelineAgentGhosts(in: next)
        video.setSource(model.timelineFilmstripSource)
        video.mediaName = model.timelineMediaName
        let previous = content
        if previous.scope != next.scope && rendered {
            model.selectTimelineItems([])
        } else if !model.timelineItemSelection.isEmpty {
            let remaining = model.timelineItemSelection.intersection(next.items.lazy.map(\.item.id))
            if remaining != model.timelineItemSelection { model.selectTimelineItems(remaining) }
        }
        content = next
        if next.joins != previous.joins { indexJoins() }
        if !rendered || next.scope != previous.scope || next.takeLength != previous.takeLength
            || next.showsSurroundingContext != previous.showsSurroundingContext {
            rendered = true
            fitted = true
            viewport = fittedViewport(for: next)
        } else if fitted, !keepingZoom, next.axis == .edited || next.story != nil, next.axis != previous.axis || next.length != previous.length {
            viewport = fittedViewport(for: next)
        } else if next.axis != previous.axis {
            let start = next.axis == .source && next.story == nil ? next.scopeSource?.lowerBound ?? 0 : 0
            viewport = viewport.switched(to: next.axis, start: start)
        } else if next.displayRange != previous.displayRange, !next.showsSurroundingContext {
            viewport = fitted ? fittedViewport(for: next) : viewport.panned(by: 0, within: next.displayRange)
        }
        apply()
    }
    /// The first content has been taken, so later ones keep the viewport unless the scope changes.
    private var rendered = false
    /// The playhead's last times, kept by `followPlayhead`, so drawing reads no playhead.
    private var playheadEdited = 0.0
    private var playheadSource = 0.0
    /// On Source in a story, in the part playing at the output time: a take time two parts share (one's end, the
    /// other's start) is drawn where it plays.
    private var playheadTime: Double {
        content.axis == .edited ? playheadEdited : content.story?.time(forSource: playheadSource, edited: playheadEdited) ?? playheadSource
    }

    /// The viewport that fits the scope's output on Edited and its uncut span on Source.
    private func fittedViewport(for content: TimelineContent) -> TimelineViewport {
        let range: ClosedRange<Double> = if content.story != nil { content.displayRange }
            else if content.axis == .source { content.scopeSource ?? content.displayRange }
            else { 0...max(1, content.length) }
        return TimelineViewport.fitting(range, width: laneWidth, axis: content.axis)
    }

    /// Follows the playhead: moves its layers, and pages the viewport when it leaves it.
    func followPlayhead() {
        playheadEdited = model.playhead
        playheadSource = model.sourceTime
        let shownTime = content.showsSurroundingContext ? playheadTime : playheadTime.clamped(to: content.displayRange)
        let paged = viewport.showing(shownTime)
        // A scrub or a trim keeps the view under the pointer; an overview drag pages it.
        if paged != viewport, interaction.followsPlayhead {
            viewport = paged
            apply()
        } else {
            placePlayhead()
        }
    }

    private func placePlayhead() {
        let overviewX = overview.x(playheadSource)
        overlay.movePlayhead(laneX: viewport.x(playheadTime), overviewX: overviewX)
        let x = headerWidth + viewport.x(playheadTime).clamped(to: 0...laneWidth)
        playheadElement.setAccessibilityFrameInParentSpace(NSRect(x: x - 5, y: rulerRow.y, width: 10, height: max(22, trackClip.frame.maxY - rulerRow.y)))
        overlay.placeOverviewLabels(overview.labels(playheadX: overviewX), top: TimelineMetrics.overview.y)
    }

    /// Gives each lane what it draws. A lane redraws only when its own input changed.
    func apply() {
        planJoinRow()
        // A selection that opens or closes a lane, or a join row that gains a line, lays the lanes out again (G3, G6).
        guard trackRows == laidOutRows else { layoutLanes(); return }
        let window: ClosedRange<Double>
        let visible = viewport.visible
        if let story = content.story {
            let ranges = story.parts.filter { part in
                guard let visiblePart = content.axis == .source ? part.display : part.edited else { return false }
                return visiblePart.overlaps(visible.lowerBound..<visible.upperBound)
            }.map(\.take)
            let lower = ranges.map(\.lowerBound).min() ?? 0
            window = lower...(ranges.map(\.upperBound).max() ?? lower)
        } else if content.axis == .source { window = visible }
        else {
            let lower = model.timelineSourceTime(max(0, visible.lowerBound), on: .edited)
            let upper = model.timelineSourceTime(min(content.length, visible.upperBound), on: .edited)
            window = lower...max(lower, upper)
        }
        let overviewRange = content.overviewRange
        let windowLower = window.lowerBound.clamped(to: overviewRange)
        let windowUpper = window.upperBound.clamped(to: overviewRange)
        overview.state = TimelineOverviewLane.State(clips: content.clips, takeLength: content.takeLength,
                                                    sourceRange: overviewRange, window: windowLower...max(windowLower, windowUpper),
                                                    takeLabel: durationLabel(overviewRange.upperBound - overviewRange.lowerBound),
                                                    recordings: content.recordingRegions, parts: content.story?.parts ?? [], rate: content.recordingRate,
                                                    workingClipIDs: content.workingClipIDs)
        ruler.state = TimelineRulerLane.State(viewport: viewport, inOut: shownInOut, selection: content.selection, changes: content.changes,
                                             trimHint: interaction.trimHint, partMarkers: content.partMarkers, storySource: content.axis == .source ? content.story : nil,
                                             recordings: content.recordingRegions, recordingGaps: content.recordingGaps, recordingRate: content.recordingRate,
                                             fps: model.timelineFrameRate)
        bed.state = TimelineTrackBed.State(width: Double(bounds.width))
        // On Source A1 dims outside the In/Out the ruler shows, the dragged edge included.
        audio.state = TimelineAudioLane.State(viewport: viewport, pieces: content.pieces, waveform: content.waveform, removed: content.removed,
                                              words: content.words, inOut: content.axis == .source ? shownInOut : nil,
                                              clip: content.axis == .source ? content.inOut : nil, takeLength: content.takeLength,
                                              showsSurroundingContext: content.showsSurroundingContext, partMarkers: content.partMarkers,
                                              storySource: content.axis == .source ? content.story : nil,
                                              recordings: content.partMarkers.contains(where: { $0.recording != nil }) ? content.recordingRegions : [],
                                              recordingGaps: content.recordingGaps, recordingRate: content.recordingRate)
        // From 100 pt/s A1 shows where each word starts and ends (issue #41).
        let edges = viewport.ptPerSecond >= TimelineAudioLane.wordTickZoom ? model.timelineWordEdges(in: visible, on: content.axis) : (starts: [], ends: [])
        audio.state.wordStarts = edges.starts; audio.state.wordEnds = edges.ends
        video.state = VideoLane.State(viewport: viewport, pieces: content.pieces, inOut: content.axis == .source ? shownInOut : nil,
                                      clip: content.axis == .source ? content.inOut : nil, takeLength: content.takeLength,
                                      showsSurroundingContext: content.showsSurroundingContext, partMarkers: content.partMarkers,
                                      storySource: content.axis == .source ? content.story : nil,
                                      recordings: content.recordingRegions, recordingGaps: content.recordingGaps, recordingRate: content.recordingRate)
        video.requestFrames()
        captions.state = CaptionLane.State(viewport: viewport, cues: content.cues, inOut: content.axis == .source ? shownInOut : nil)
        for (index, lane) in trackLanes.enumerated() {
            let kind = TimelineItemLane.allCases[index]
            lane.agentGhosts = TimelineAgentGhostDrawing(viewport: viewport, rowHeight: trackHeight.heights[index],
                                                         ghosts: content.agentGhosts.filter { $0.lane == kind })
        }
        updateTimelineItems()
        updateScrollers()
        updateEdgeCursors()
        onZoom?(zoomValue)
        let top = rulerRow.maxY
        let aim = aimedRange
        let wash: NSRect? = (aim ?? content.selection).map { range in
            let lower = viewport.x(range.lowerBound), upper = viewport.x(range.upperBound)
            return NSRect(x: lower, y: top, width: max(0, upper - lower), height: max(0, min(trackClip.frame.maxY, trackRows.last!.maxY - verticalOffset) - top))
        }
        overlay.showWash(wash, aimed: aim != nil)
        overlay.showBrackets(aim == nil ? wash : nil)
        applyMarks()
        placePlayhead()
        layoutAccessibility()
        layoutItemAccessibility()
        layoutSeamElements()
        layoutStoryJoinMarkers()
    }

    /// A join's row texts, longest first ("J · 0.4 s → Part 2", "J · 0.4 s", "J"), spoken label, glyph and control widths,
    /// measured when the join first comes into view and kept while it stays the same (G16, K4).
    private struct JoinText {
        let join: TimelineJoinGraphic
        let texts: [String]
        let spoken: String
        let image: NSImage
        let widths: [Double]
    }
    /// The story's joins in edit order (K4), rebuilt only when they change.
    private var joinIndex = TimelineJoinIndex.empty
    /// Measured join texts by the part each join leads into.
    private var joinTexts: [Int: JoinText] = [:]
    /// The joins in view and where their controls sit, from the last `planJoinRow`.
    private var joinPlan: [(text: JoinText, slot: TimelineJoinSlot)] = []
    private lazy var joinSizer = Self.joinButton(target: nil)

    /// Sorts the story's joins for lookup by view, and keeps only the measured texts of joins that stayed the same.
    private func indexJoins() {
        joinIndex = TimelineJoinIndex(content.joins)
        var kept: [Int: JoinText] = [:]
        for join in content.joins { if let text = joinTexts[join.position], text.join == join { kept[join.position] = text } }
        joinTexts = kept
    }

    private static func joinButton(target: AnyObject?) -> NSButton {
        let button = NSButton(title: "", target: target, action: #selector(TimelineCanvasView.openStoryJoin(_:)))
        button.bezelStyle = .accessoryBarAction
        button.controlSize = .small
        button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        button.imagePosition = .imageLeading
        // A control bounded by a narrow lane ends its text with an ellipsis rather than running over (K9).
        button.cell?.lineBreakMode = .byTruncatingTail
        return button
    }

    private func joinText(_ join: TimelineJoinGraphic) -> JoinText {
        if let known = joinTexts[join.position], known.join == join { return known }
        let speech = TimelineSpeech.localized
        let texts = [join.rowLabel(speech), join.label(speech), join.minimalLabel(speech)]
        let image = TimelineJoinGlyph.image(for: join)
        joinSizer.image = image
        let widths: [Double] = texts.map { text in
            joinSizer.title = text
            return Double(joinSizer.fittingSize.width)
        }
        let measured = JoinText(join: join, texts: texts, spoken: join.accessibilityLabel(speech), image: image, widths: widths)
        joinTexts[join.position] = measured
        return measured
    }

    /// Places the join controls in view (G3, G16, K9): each centred on its picture edit, on the first line of the join row
    /// it clears, with the longest text that fits the lane. Reads only the joins in view and sets the row's lines.
    private func planJoinRow() {
        let lane = laneWidth
        let visible = viewport.origin...(viewport.origin + Double(lane) / max(viewport.ptPerSecond, .leastNonzeroMagnitude))
        let shown: [JoinText] = joinIndex.edits(in: visible).map(joinText)
        let controls = shown.map { TimelineJoinControl(centre: viewport.x($0.join.pictureTime), widths: $0.widths) }
        let slots = TimelineGraphics.joinRow(controls, laneWidth: lane)
        joinPlan = Array(zip(shown, slots))
        let highest: Int = slots.map(\.line).max() ?? 0
        joinLines = highest + 1
    }

    /// One control per join in view in the join row (issue #136): its silhouette and "J · 0.4 s → Part 2", at least
    /// 24 pt each way, never over another. VoiceOver reads "J-cut, voice leads by 0.4 s into Part 2"; a click opens it.
    private func layoutStoryJoinMarkers() {
        let plan = joinPlan
        let parts = model.activeClip?.parts ?? []
        func key(_ position: Int) -> String { parts.indices.contains(position) ? parts[position].id : "#\(position)" }
        let wanted = Set(plan.map { key($0.text.join.position) })
        for (id, button) in storyJoinButtons where !wanted.contains(id) {
            // A focused control that leaves the view hands focus to the timeline, never to another join.
            if window?.firstResponder === button { window?.makeFirstResponder(self) }
            button.removeFromSuperview()
            storyJoinButtons[id] = nil
        }
        guard let row = joinRow else { return }
        let top: CGFloat = row.y - rulerRow.maxY - verticalOffset + 1
        let target = CGFloat(TimelineGraphics.minimumHitTarget)
        for item in plan {
            let id = key(item.text.join.position)
            let button = storyJoinButtons[id] ?? {
                let button = Self.joinButton(target: self)
                trackClip.addSubview(button)
                storyJoinButtons[id] = button
                return button
            }()
            button.tag = item.text.join.position
            let title = item.text.texts[min(item.slot.text, item.text.texts.count - 1)]
            if button.title != title { button.title = title }
            if button.image !== item.text.image { button.image = item.text.image }
            if button.toolTip != item.text.spoken {
                button.setAccessibilityLabel(item.text.spoken)
                button.toolTip = item.text.spoken
            }
            let y: CGFloat = top + CGFloat(item.slot.line) * (target + 1)
            button.frame = NSRect(x: headerWidth + CGFloat(item.slot.left), y: y, width: CGFloat(item.slot.width), height: target)
            let hidden = !button.frame.intersects(trackClip.bounds)
            // A focused control a reflow moves out of the tracks hands focus to the timeline too (L6), before AppKit would
            // pass it to the next key view, which may be another join.
            if hidden, window?.firstResponder === button { window?.makeFirstResponder(self) }
            button.isHidden = hidden
        }
    }

    /// The join controls in view, in edit order.
    private var joinButtonsInView: [NSButton] {
        let parts = model.activeClip?.parts ?? []
        return joinPlan.compactMap { item in
            let position = item.text.join.position
            return storyJoinButtons[parts.indices.contains(position) ? parts[position].id : "#\(position)"]
        }
    }

    /// The Source hatch on V1 and A1, a J or L join's step on A1 (the join row's control draws it too), and a picture
    /// transition's ramps on V1 (issue #136), in lane points. Only marks that reach the view are built (G16).
    private func applyMarks() {
        let origin = viewport.origin, pps = viewport.ptPerSecond
        let header = headerWidth
        let visible = viewport.visible
        let shown = content.axis == .source ? content.removed.filter { $0.upperBound > visible.lowerBound && $0.lowerBound < visible.upperBound } : []
        let spans = TimelineGraphics.hatchSpans(shown, origin: origin, pointsPerSecond: pps, width: viewport.width)
        let hatches: [ClosedRange<CGFloat>] = spans.map { (header + CGFloat($0.lowerBound))...(header + CGFloat($0.upperBound)) }
        var steps: [TimelineLaneMarks.Step] = []
        var ramps: [TimelineLaneMarks.Ramp] = []
        for join in joinIndex.marks(reaching: visible) {
            let xs = join.xs(origin: origin, pointsPerSecond: pps)
            if join.audioOffset != 0 {
                steps.append(.init(picture: header + CGFloat(xs.picture), voice: header + CGFloat(xs.voice)))
            }
            if let ramp = xs.ramp {
                let shape = TimelineLaneMarks.shape(join.transition)
                ramps.append(.init(lower: header + CGFloat(ramp.lowerBound), upper: header + CGFloat(ramp.upperBound), shape: shape))
            }
        }
        let device = seamDevice
        seamMarks = content.axis == .edited
            ? TimelineGraphics.seamMarks(content.pieces, origin: origin, pointsPerSecond: pps, width: viewport.width,
                                         scale: device.scale, offset: device.offset) : []
        let cuts: [CGFloat] = seamMarks.map { header + CGFloat($0.x) }
        audio.marks = TimelineLaneMarks(hatches: hatches, steps: steps, cuts: cuts)
        video.marks = TimelineLaneMarks(hatches: hatches, ramps: ramps, cuts: cuts)
    }

    /// The closed cuts the lanes draw at this zoom (G18), from the shared rule: what a double-click restores and what
    /// VoiceOver reads.
    private(set) var seamMarks: [TimelineSeamMark] = []
    /// The seam elements by the cut they name (G17), so VoiceOver keeps its place across redraws.
    private var seamElements: [Double: NSAccessibilityElement] = [:]

    /// What a double-click at `point` restores, on either axis (K2, L1): the one rule. Only the open V1 and A1 rows restore,
    /// by lane, as they show: a collapsed strip, the join row or a row scrolled out of the tracks restores nothing. In
    /// those rows Edited restores the drawn seam within reach, the one VoiceOver reads, and Source the cut word or pause
    /// under the pointer, only where its hatch is drawn (M2): the blank lane before or after the take restores nothing.
    func restoreCut(at point: NSPoint) {
        guard let lane = openLane(at: point), lane == .video || lane == .voice else { return }
        let x = Double(point.x - headerWidth)
        switch content.axis {
        case .edited:
            guard let seam = TimelineGraphics.seamMark(near: x, in: seamMarks, reach: Double(TimelineMetrics.seamReach)) else { return }
            model.restoreCut(at: seam.cut.time, on: .edited, tolerance: 0.5 / viewport.ptPerSecond)
        case .source:
            let hatches: [ClosedRange<CGFloat>] = lane == .video ? video.marks.hatches : audio.marks.hatches
            guard hatches.contains(where: { $0.contains(point.x) }) else { return }
            model.restoreCut(at: viewport.time(atX: x), on: .source, tolerance: Double(TimelineMetrics.seamReach) / viewport.ptPerSecond)
        }
    }

    /// The lane whose open row shows `point` in the tracks, or nil on a sliver, the join row, the header or outside the
    /// tracks.
    func openLane(at point: NSPoint) -> TimelineItemLane? {
        guard trackClip.frame.contains(point), point.x >= headerWidth else { return nil }
        let rows = trackRows, slivers = sliverLanes
        return TimelineItemLane.allCases.first { lane in
            let row = rows[lane.index]
            return !slivers.contains(lane) && point.y >= row.y - verticalOffset && point.y < row.y - verticalOffset + row.height
        }
    }

    /// Where viewport x 0 lands in device pixels: the backing scale and the signed device x (L2), so the cuts the lanes
    /// draw, VoiceOver reads and a double-click restores are the ones that show once snapped.
    private var seamDevice: (scale: Double, offset: Double) {
        #if DEBUG
        if let auditSeamDevice { return auditSeamDevice }
        #endif
        guard let window else { return (2, Double(headerWidth) * 2) }
        let origin: NSRect = window.convertToBacking(NSRect(origin: convert(NSPoint(x: headerWidth, y: 0), to: nil), size: .zero))
        return (Double(window.backingScaleFactor), Double(origin.minX))
    }

    /// Each drawn closed cut as an element that says what it removed ("Cut, 1.2 s removed"), 24 pt wide across V1 and
    /// A1 where they show (issue #136, G17). Edited only: Source shows the removed take itself, hatched.
    private func layoutSeamElements() {
        let rows = trackRows
        let video = rows[TimelineItemLane.video.index], voice = rows[TimelineItemLane.voice.index]
        let shownRows = NSRect(x: 0, y: video.y - verticalOffset, width: bounds.width, height: voice.maxY - video.y).intersection(trackClip.frame)
        let speech = TimelineSpeech.localized
        var next: [Double: NSAccessibilityElement] = [:]
        for mark in seamMarks where !shownRows.isEmpty {
            let span = TimelineGraphics.hitSpan(centre: Double(headerWidth) + mark.x, extent: 0)
            let element = seamElements[mark.cut.time] ?? NSAccessibilityElement()
            element.setAccessibilityParent(self)
            element.setAccessibilityRole(.staticText)
            element.setAccessibilityLabel(mark.accessibilityLabel(speech))
            element.setAccessibilityFrameInParentSpace(NSRect(x: span.lowerBound, y: Double(shownRows.minY),
                                                              width: span.upperBound - span.lowerBound, height: Double(shownRows.height)))
            next[mark.cut.time] = element
        }
        seamElements = next
    }

    /// The seam elements in time order.
    private func cutSeamElements() -> [Any] {
        seamMarks.compactMap { seamElements[$0.cut.time] }
    }

    @objc private func toggleAllTracks() {
        model.timelineAllTracks = allTracksToggle.state == .on
        layoutLanes()
    }

    @objc private func openStoryJoin(_ sender: NSButton) {
        guard let parts = model.activeClip?.parts, parts.indices.contains(sender.tag), sender.tag > 0 else { return }
        let id = parts[sender.tag].id
        model.storyJoinPartID = model.storyJoinPartID == id ? nil : id
    }

    /// In and Out on the axis, with the edge being dragged at the word it would land on.
    private var shownInOut: ClosedRange<Double>? { interaction.inOut(content.inOut) }

    private var edgeCursorRects: [NSRect] = []
    private func updateEdgeCursors() {
        let rulerRects: [NSRect] = content.inOut.flatMap { edges in
            guard model.capabilities.edit, content.story == nil else { return nil }
            let lane = NSRect(x: headerWidth, y: rulerRow.y, width: laneWidth, height: rulerRow.height)
            return [edges.lowerBound, edges.upperBound].map { time in
                NSRect(x: headerWidth + viewport.x(time) - TimelineMetrics.trimReach, y: lane.minY,
                       width: 2 * TimelineMetrics.trimReach, height: lane.height).intersection(lane)
            }.filter { !$0.isEmpty }
        } ?? []
        let rects = rulerRects + itemEdgeCursorRects
        guard rects != edgeCursorRects else { return }
        edgeCursorRects = rects; self.window?.invalidateCursorRects(for: self)
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        for rect in edgeCursorRects { addCursorRect(rect, cursor: .resizeLeftRight) }
    }

    // MARK: Pointer and keys

    func agentChange(at point: NSPoint) -> String? {
        guard trackClip.frame.contains(point) else { return nil }
        for lane in trackLanes {
            let local = lane.convert(point, from: self)
            guard lane.bounds.contains(local) else { continue }
            if let hit = lane.agentGhosts.ghosts.last(where: { ghost in
                ghost.rects(viewport: viewport, header: headerWidth, height: lane.agentGhosts.rowHeight,
                            width: lane.bounds.width).contains { $0.insetBy(dx: -3, dy: 0).contains(local) }
            }) { return hit.changeID }
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        interaction.mouseDown(event)
    }

    func openMotionCue(id: String? = nil) {
        model.openMotionCueJob(id: id, in: shell ?? model.app.shell)
    }
    override func mouseDragged(with event: NSEvent) { interaction.mouseDragged(event) }
    override func mouseUp(with event: NSEvent) { interaction.mouseUp(event) }

    #if DEBUG
    func auditViewport(_ next: TimelineViewport) { fitted = false; viewport = next; apply() }
    /// Stands in for the window's backing scale and device origin, which a windowless test canvas has none of.
    var auditSeamDevice: (scale: Double, offset: Double)?
    #endif
    var verticalMaximum: Double {
        max(0, Double(trackRows.last!.maxY - rulerRow.maxY) - trackClip.bounds.height)
    }
    func fitClip() {
        interaction.cancel()
        fitted = true
        viewport = fittedViewport(for: content)
        apply()
    }
    /// Shows `time` and the `line`th line of `lane` (its whole row when nil). The join row is planned for the new viewport
    /// first, since a join line it gains or loses moves the rows below it (K8): the vertical reveal uses where the lane
    /// will be, not where it was.
    func revealItem(time: Double?, lane: TimelineItemLane, line: Int?) {
        if let time, !viewport.visible.contains(time) {
            fitted = false
            viewport = viewport.showing(time).panned(by: 0, within: content.displayRange)
        }
        planJoinRow()
        let row = trackRows[lane.index]
        let height = trackHeight.heights[lane.index]
        let top: CGFloat = line.map { row.y + CGFloat($0) * height } ?? row.y
        let bottom: CGFloat = line == nil ? row.maxY : min(row.maxY, top + height)
        let available = trackClip.frame.height
        let lower = top - rulerRow.maxY
        let upper = bottom - rulerRow.maxY - available
        verticalOffset = min(lower, max(upper, verticalOffset)).clamped(to: 0...verticalMaximum)
        layoutLanes()
    }

    private func followProposalFocus() {
        guard let focus = model.agentChat.proposalFocus, focus.token != lastProposalFocus else { return }
        lastProposalFocus = focus.token
        renderContent()
        if let item = focus.item, model.timelineItemSelection != [item], content.items.contains(where: { $0.item.id == item }) {
            model.selectTimelineItems([item])
        }
        revealItem(time: focus.time, lane: focus.lane, line: focus.row)
    }
    var zoomMinimum: Double {
        fittedViewport(for: content).ptPerSecond
    }
    var zoomMaximum: Double { max(300, zoomMinimum * 8) }
    var zoomValue: Double { log(max(zoomMinimum, viewport.ptPerSecond) / zoomMinimum) / log(zoomMaximum / zoomMinimum) }
    func setZoom(_ value: Double) { zoom(by: zoomMinimum * pow(zoomMaximum / zoomMinimum, value.clamped(to: 0...1)) / viewport.ptPerSecond) }
    func zoom(by factor: Double, anchor: Double? = nil) {
        guard factor.isFinite, factor > 0 else { return }
        interaction.cancel()
        let x = anchor ?? viewport.x(playheadTime).clamped(to: 0...laneWidth)
        let time = viewport.time(atX: x)
        viewport.ptPerSecond = (viewport.ptPerSecond * factor).clamped(to: zoomMinimum...zoomMaximum)
        viewport.origin = time - x / viewport.ptPerSecond
        viewport = viewport.panned(by: 0, within: content.displayRange)
        fitted = false
        apply()
    }
    func pan(by points: Double) {
        let next = viewport.panned(by: points, within: content.displayRange)
        guard next != viewport else { return }
        interaction.cancel()
        fitted = false; viewport = next; apply()
    }
    func scroll(to fraction: Double) {
        let length = content.displayRange.upperBound - content.displayRange.lowerBound
        let span = max(0, length + 2 - viewport.width / viewport.ptPerSecond)
        let origin = content.displayRange.lowerBound - 1 + fraction.clamped(to: 0...1) * span
        pan(by: (origin - viewport.origin) * viewport.ptPerSecond)
    }
    private func updateScrollers() {
        let total = max(1, content.displayRange.upperBound - content.displayRange.lowerBound + 2)
        let visible = viewport.width / viewport.ptPerSecond
        horizontalScroller.frame = NSRect(x: headerWidth + 4, y: bounds.height - 8, width: max(0, bounds.width - headerWidth - 12), height: 8)
        horizontalScroller.update(portion: visible / total, fraction: (viewport.origin - content.displayRange.lowerBound + 1) / max(1e-9, total - visible))
        verticalScroller.frame = NSRect(x: bounds.width - 8, y: rulerRow.maxY, width: 8, height: trackClip.bounds.height)
        verticalScroller.update(portion: trackClip.bounds.height / max(1, trackClip.bounds.height + verticalMaximum), fraction: verticalOffset / max(1, verticalMaximum))
    }
    override func magnify(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        zoom(by: max(0.1, 1 + event.magnification), anchor: Double(point.x - headerWidth).clamped(to: 0...laneWidth))
    }
    override func scrollWheel(with event: NSEvent) {
        let scale = event.hasPreciseScrollingDeltas ? 1.0 : 10.0
        let horizontal = event.scrollingDeltaX != 0 ? event.scrollingDeltaX : (event.modifierFlags.contains(.shift) ? event.scrollingDeltaY : 0)
        if horizontal != 0 { pan(by: -horizontal * scale) }
        else if event.scrollingDeltaY != 0, verticalMaximum > 0 {
            verticalOffset = (verticalOffset - event.scrollingDeltaY * scale).clamped(to: 0...verticalMaximum)
            layoutLanes()
        } else { super.scrollWheel(with: event) }
    }

    override func keyDown(with event: NSEvent) {
        if interaction.keyDown(event) { return }
        if selectedItemIDs.isEmpty, let window {
            switch TimelineItemShortcut(event) {
            case .next: window.selectKeyView(following: self); return
            case .previous: window.selectKeyView(preceding: self); return
            default: break
            }
        }
        super.keyDown(with: event)
    }
    override func keyUp(with event: NSEvent) {
        if !interaction.keyUp(event) { super.keyUp(with: event) }
    }
    override func flagsChanged(with event: NSEvent) {
        interaction.flagsChanged(event.modifierFlags)
        super.flagsChanged(with: event)
    }


    // MARK: Accessibility

    /// The playhead slider (its spoken value is design §5.2's) and, while a clip is open,
    /// its In and Out handles, which VoiceOver adjusts a word at a time.
    private func configureAccessibility() {
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Timeline")
        playheadElement.setAccessibilityParent(self)
        playheadElement.setAccessibilityLabel("Playhead")
        playheadElement.setAccessibilityIdentifier("voxclip.timeline.playhead")
        playheadElement.read = { [weak self] in
            guard let self else { return (0, 0...0, "") }
            let axis = self.model.timelineAxis
            return (self.model.timelinePlayhead(on: axis), 0...max(0, self.model.timelineLength(on: axis)), self.model.timelineAccessibilityValue)
        }
        playheadElement.adjust = { [weak self] up in _ = self?.model.stepTimeline(up ? 1 : -1, sentence: false) }
        selectionElement.setAccessibilityParent(self)
        selectionElement.setAccessibilityIdentifier("voxclip.timeline.selection")
        selectionElement.read = { [weak self] in
            guard let self, let range = self.model.timelineSelection(on: self.model.timelineAxis) else { return "No selection" }
            if self.model.timelineRange != nil, let readout = self.model.timelineRangeReadout { return "Exact range, \(readout)" }
            return "\(self.model.selectedWordIDs.count) words, \(timelineSpokenTime(range.lowerBound)) to \(timelineSpokenTime(range.upperBound)), \(self.model.timelineAxis == .source ? "source" : "edited")"
        }
        for (element, start) in [(inElement, true), (outElement, false)] {
            element.setAccessibilityParent(self)
            element.setAccessibilityIdentifier(start ? "voxclip.timeline.in" : "voxclip.timeline.out")
            element.read = { [weak self] in
                guard let self, let clip = self.model.activeClip, let index = self.model.index(start ? clip.startWordId : clip.endWordId),
                      self.model.words.indices.contains(index) else { return (0, 0...0, "") }
                let source = start ? self.model.words[index].start : self.model.words[index].end
                return (source, 0...max(0, self.model.sourceDuration), timecode(source))
            }
            element.adjust = { [weak self] up in self?.model.adjustTrim(start: start, offset: up ? 1 : -1) }
        }
    }

    private func layoutAccessibility() {
        let inOut = shownInOut
        let playheadX = headerWidth + viewport.x(playheadTime).clamped(to: 0...laneWidth)
        playheadElement.setAccessibilityFrameInParentSpace(NSRect(x: playheadX - 5, y: rulerRow.y, width: 10, height: max(22, trackClip.frame.maxY - rulerRow.y)))
        let laneRuler = NSRect(x: headerWidth, y: rulerRow.y, width: laneWidth, height: rulerRow.height)
        let selection = content.selection.map { NSRect(x: headerWidth + viewport.x($0.lowerBound), y: laneRuler.minY, width: max(1, viewport.x($0.upperBound) - viewport.x($0.lowerBound)), height: laneRuler.height).intersection(laneRuler) } ?? laneRuler
        selectionElement.setAccessibilityFrameInParentSpace(selection.isNull ? laneRuler : selection)
        if let inOut, let number = model.activeClip.flatMap({ model.clipNumber($0.id) }) {
            inElement.setAccessibilityLabel("Clip \(number) start")
            outElement.setAccessibilityLabel("Clip \(number) end")
            for (element, time) in [(inElement, inOut.lowerBound), (outElement, inOut.upperBound)] {
                let x = headerWidth + viewport.x(time)
                element.setAccessibilityFrameInParentSpace(NSRect(x: x - 5, y: rulerRow.y, width: 10, height: rulerRow.height))
            }
        }
    }

    override func accessibilityChildren() -> [Any]? {
        let times: [Any] = content.inOut == nil || model.activeClip == nil || content.story != nil
            ? [playheadElement] : [playheadElement, inElement, outElement]
        let lanes = TimelineItemLane.allCases.flatMap { lane -> [Any] in
            let view = trackLanes[lane.index]
            let ghosts = view.agentGhosts.ghosts.compactMap { ghost -> NSAccessibilityElement? in
                guard let rect = ghost.rects(viewport: viewport, header: headerWidth,
                    height: view.agentGhosts.rowHeight, width: bounds.width).first else { return nil }
                let frame = convert(rect, from: view).intersection(trackClip.frame)
                guard !frame.isEmpty else { return nil }
                let element = TimelineAgentChangeElement()
                element.open = { [weak self] in self?.model.agentChat.openTimelineChange(ghost.changeID) }
                element.setAccessibilityParent(self)
                element.setAccessibilityRole(.button)
                element.setAccessibilityLabel(ghost.accessibilityLabel)
                element.setAccessibilityFrameInParentSpace(frame)
                return element
            }
            return [header(lane)] + (itemAXGroups[lane].map { [$0] } ?? []) + ghosts
        }
        return times + [selectionElement, allTracksToggle] + lanes + joinButtonsInView.filter { !$0.isHidden } + cutSeamElements()
            + [horizontalScroller, verticalScroller].filter { !$0.isHidden }
    }
}

final class TimelineAgentChangeElement: NSAccessibilityElement {
    nonisolated(unsafe) var open: @MainActor () -> Void = {}
    override func accessibilityPerformPress() -> Bool {
        let open = open
        MainActor.assumeIsolated { open() }
        return true
    }
}

/// Spoken selection summary reads the same IDs as the transcript, including folded cuts.
final class TimelineSelectionElement: NSAccessibilityElement {
    nonisolated(unsafe) var read: @MainActor () -> String = { "No selection" }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityLabel() -> String? { "Timeline selection" }
    override func accessibilityValue() -> Any? {
        let read = read
        return MainActor.assumeIsolated { read() }
    }
}

/// An adjustable time on the timeline for VoiceOver: the playhead, In or Out. AppKit asks
/// for accessibility on the main thread.
final class TimelineSliderElement: NSAccessibilityElement {
    /// Set once on the main actor, before VoiceOver can ask.
    nonisolated(unsafe) var read: @MainActor () -> (value: Double, range: ClosedRange<Double>, spoken: String) = { (0, 0...0, "") }
    nonisolated(unsafe) var adjust: @MainActor (Bool) -> Void = { _ in }
    private func value() -> (value: Double, range: ClosedRange<Double>, spoken: String) {
        let read = read
        return MainActor.assumeIsolated { read() }
    }
    private func step(_ up: Bool) -> Bool {
        let adjust = adjust
        MainActor.assumeIsolated { adjust(up) }
        return true
    }
    override func accessibilityRole() -> NSAccessibility.Role? { .slider }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityValue() -> Any? { NSNumber(value: value().value) }
    override func accessibilityMinValue() -> Any? { NSNumber(value: value().range.lowerBound) }
    override func accessibilityMaxValue() -> Any? { NSNumber(value: value().range.upperBound) }
    override func accessibilityValueDescription() -> String? { value().spoken }
    override func accessibilityPerformIncrement() -> Bool { step(true) }
    override func accessibilityPerformDecrement() -> Bool { step(false) }
}

// MARK: - Lanes

/// A lane: a flipped, layer-backed view that draws only when its state changes and never
/// takes the pointer (the canvas does). `invalidations` and `draws` count for the
/// playhead-without-redraw checks.
@MainActor class TimelineLane: NSView {
    var agentGhosts = TimelineAgentGhostDrawing() {
        didSet { if agentGhosts != oldValue && (!agentGhosts.ghosts.isEmpty || !oldValue.ghosts.isEmpty) { invalidate() } }
    }
    var headerWidth = TimelineMetrics.header { didSet { if oldValue != headerWidth { invalidate() } } }
    /// Hatches, a join's step and a transition's ramps over the lane's content (issue #136).
    var marks = TimelineLaneMarks() { didSet { if marks != oldValue { invalidate() } } }
    #if DEBUG
    /// Where the last draw put each part title's backing (K1), for the tests.
    var partTitles: [CGRect] = []
    #endif
    private(set) var invalidations = 0
    private(set) var draws = 0
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
    func invalidate() { invalidations += 1; needsDisplay = true }
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { invalidate() }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        invalidate()
    }
    override func draw(_ dirtyRect: NSRect) {
        draws += 1
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        // Only within the lane: a cached display can ask for more than its bounds.
        DesignValues.nsColor("bg.window").setFill()
        dirtyRect.intersection(bounds).fill()
        context.saveGState()
        context.clip(to: bounds)
        drawLane(in: context)
        marks.draw(in: context, header: headerWidth, size: bounds.size)
        drawOverMarks(in: context)
        agentGhosts.draw(in: context, header: headerWidth, width: bounds.width)
        context.restoreGState()
        // The headers' hairline (notes.md §6: 1 pt line.default beside the 112 pt headers).
        DesignValues.nsColor("line.default").setFill()
        NSRect(x: headerWidth - 1, y: 0, width: 1, height: bounds.height).fill()
    }
    func drawLane(in context: CGContext) {}
    /// What sits over the lane's marks: V1's part titles, so a transition's ramps never cross them (K1).
    func drawOverMarks(in context: CGContext) {}

    @discardableResult func drawStoryParts(_ parts: [StoryTimelineLayout.Marker], viewport: TimelineViewport,
                                           context: CGContext, tint: Bool, jumps: Bool = false) -> [CGFloat] {
        var seams: [CGFloat] = []
        let font = VCType.mini.nsMono()
        for part in parts {
            let left = headerWidth + viewport.x(part.range.lowerBound)
            let right = headerWidth + viewport.x(part.range.upperBound)
            guard right > headerWidth, left < bounds.width else { continue }
            let color = part.recording.map { RecordingPresentation.nsColor($0, alternate: part.alternateRecordingShade) }
                ?? StoryClipPresentation.nsColor(part.position)
            if tint {
                context.setFillColor(color.withAlphaComponent(part.alternateRecordingShade ? 0.10 : 0.16).cgColor)
                context.fill(CGRect(x: left, y: 0, width: right - left, height: bounds.height))
                context.setFillColor(color.cgColor)
                context.fill(CGRect(x: left, y: 0, width: right - left, height: 2))
            }
            if let seam = part.seamLabel, left >= headerWidth {
                seams.append(left)
                context.setFillColor(NSColor.white.cgColor)
                context.fill(CGRect(x: left - 1.5, y: 0, width: 3, height: bounds.height))
                if jumps {
                    let width = Self.width(seam, font: font) + 5
                    let x = left + 4 + width <= min(right, bounds.width) ? left + 4 : left - width - 4
                    if x >= headerWidth { drawPartLabel(seam, x: x, right: bounds.width, font: font, color: .white) }
                }
            }
            if jumps, let gain = part.gainLabel, left >= headerWidth {
                let labelWidth = (part.seamLabel.map { Self.width($0, font: font) + 11 } ?? 4)
                drawPartLabel(gain, x: left + labelWidth, right: right, font: font, color: color)
            }
        }
        return seams
    }

    /// Each part's title at its start ("3 · 0:30", or "3" where the part is narrow), over the lane's marks (K1). Debug
    /// builds keep where each title's backing went, for the tests.
    func drawPartTitles(_ parts: [StoryTimelineLayout.Marker], viewport: TimelineViewport) {
        let font = VCType.mini.nsMono()
        #if DEBUG
        var titles: [CGRect] = []
        #endif
        for part in parts {
            let left = headerWidth + viewport.x(part.range.lowerBound)
            let right = headerWidth + viewport.x(part.range.upperBound)
            guard right > headerWidth, left < bounds.width, left >= headerWidth else { continue }
            let color = part.recording.map { RecordingPresentation.nsColor($0, alternate: part.alternateRecordingShade) }
                ?? StoryClipPresentation.nsColor(part.position)
            let title = right - left >= Self.width(part.label, font: font) + 8 ? part.label : "\(part.position + 1)"
            let backing = drawPartLabel(title, x: left + 4, right: right, font: font, color: color)
            #if DEBUG
            if let backing { titles.append(backing) }
            #endif
        }
        #if DEBUG
        partTitles = titles
        #endif
    }

    func drawRecordingGaps(_ gaps: [Range<Double>], viewport: TimelineViewport, context: CGContext, label: Bool = false) {
        guard viewport.axis == .source else { return }
        for gap in gaps {
            let leading = headerWidth + viewport.x(gap.lowerBound)
            let trailing = headerWidth + viewport.x(gap.upperBound)
            let left = max(headerWidth, leading), right = min(bounds.width, trailing)
            guard right > left else { continue }
            let rect = CGRect(x: left, y: 0, width: right - left, height: bounds.height)
            context.saveGState()
            context.clip(to: rect)
            context.setFillColor(DesignValues.nsColor("bg.sunken").cgColor)
            context.fill(rect)
            context.setStrokeColor(DesignValues.nsColor("text.tertiary").withAlphaComponent(0.45).cgColor)
            context.setLineWidth(1)
            for x in stride(from: rect.minX - rect.height, to: rect.maxX, by: 5) {
                context.move(to: CGPoint(x: x, y: rect.maxY))
                context.addLine(to: CGPoint(x: x + rect.height, y: 0))
            }
            context.strokePath()
            if label {
                let title = "Between recordings"
                let font = VCType.mini.nsMono()
                if Self.width(title, font: font) + 8 < rect.width {
                    drawPartLabel(title, x: left + 3, right: right, font: font, color: DesignValues.nsColor("text.primary"))
                }
            }
            context.restoreGState()
        }
    }

    @discardableResult func drawPartLabel(_ label: String, x: CGFloat, right: CGFloat, font: NSFont, color: NSColor) -> CGRect? {
        let width = Self.width(label, font: font) + 5
        guard x + width <= min(right, bounds.width) else { return nil }
        let backing = CGRect(x: x, y: 4, width: width, height: 13)
        NSColor.black.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: backing, xRadius: 2, yRadius: 2).fill()
        Self.draw(label, font: font, color: color, x: x + 2, baseline: 14)
        return backing
    }

    /// `string` with its baseline at `baseline`.
    static func draw(_ string: String, font: NSFont, color: NSColor, x: CGFloat, baseline: CGFloat) {
        NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color]).draw(at: NSPoint(x: x, y: baseline - font.ascender))
    }
    static func width(_ string: String, font: NSFont) -> CGFloat { NSAttributedString(string: string, attributes: [.font: font]).size().width }
}

/// A clip's number in the overview strip, drawn by the overlay so that stepping it off the
/// playhead moves a layer instead of redrawing the strip.
struct TimelineOverviewLabel: Equatable {
    let text: String
    let x: CGFloat
    let baseline: CGFloat
    /// The open tab's clip: t1; the others t2.
    let open: Bool
}

/// The overview strip (notes.md §6): the whole take as a flat lane, every clip as a block
/// and the visible window. The overlay draws the block labels and the playhead.
@MainActor final class TimelineOverviewLane: TimelineLane {
    static let recordingRowHeight: CGFloat = 14
    struct State: Equatable {
        var clips: [TimelineOverviewClip] = []
        var takeLength = 0.0
        var sourceRange: ClosedRange<Double>?
        /// The viewport in take time.
        var window: ClosedRange<Double>?
        var takeLabel = ""
        var recordings: [ProjectClock.Region] = []
        var parts: [StoryTimelineLayout.Part] = []
        var rate = 48_000.0
        var workingClipIDs: Set<String> = []
    }
    var state = State() {
        didSet {
            guard state != oldValue else { return }
            if state.clips != oldValue.clips { rows = TimelineOverview.rows(for: state.clips.map(\.source)) }
            if state.workingClipIDs != oldValue.workingClipIDs || !state.workingClipIDs.isEmpty &&
                (state.clips != oldValue.clips || state.sourceRange != oldValue.sourceRange) { needsLayout = true }
            invalidate()
        }
    }
    /// Each clip's row: overlapping clips and proposals stack.
    private var rows: [Int] = []
    private let workerShimmer = CAGradientLayer()
    var reduceWorkerMotion = false { didSet { if reduceWorkerMotion != oldValue { needsLayout = true } } }
    static let labelFont = VCType.mini.nsMono()

    private var laneWidth: CGFloat { max(1, bounds.width - headerWidth - TimelineMetrics.trailing) }
    private var range: ClosedRange<Double> { state.sourceRange ?? 0...max(0, state.takeLength) }
    func x(_ time: Double) -> CGFloat {
        headerWidth + CGFloat((time - range.lowerBound) / max(0.001, range.upperBound - range.lowerBound)) * laneWidth
    }
    func time(atX x: CGFloat) -> Double {
        (range.lowerBound + Double((x - headerWidth) / laneWidth) * (range.upperBound - range.lowerBound)).clamped(to: range)
    }
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize.width != frame.width
        super.setFrameSize(newSize)
        if changed { invalidate(); needsLayout = true }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { workerShimmer.removeAllAnimations() }
        else { needsLayout = true }
    }

    override func layout() {
        super.layout()
        let marks = state.clips.enumerated().compactMap { index, clip -> CGRect? in
            guard state.workingClipIDs.contains(clip.id) else { return nil }
            let left = max(headerWidth, x(clip.source.lowerBound))
            let right = min(headerWidth + laneWidth, x(clip.source.upperBound))
            guard right > left else { return nil }
            let band = band(index)
            return CGRect(x: left, y: band.y, width: right - left, height: band.height)
        }
        guard let first = marks.first else {
            workerShimmer.removeAllAnimations()
            workerShimmer.removeFromSuperlayer()
            return
        }
        let extent = marks.reduce(first) { $0.union($1) }
        let path = CGMutablePath()
        for mark in marks {
            path.addRoundedRect(in: mark.offsetBy(dx: -extent.minX, dy: -extent.minY), cornerWidth: 1.5, cornerHeight: 1.5)
        }
        let mask = CAShapeLayer()
        mask.path = path
        let tint = DesignValues.nsColor("clip.label")
        let faint = tint.withAlphaComponent(0.28).cgColor
        let bright = tint.withAlphaComponent(0.8).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        workerShimmer.frame = extent
        workerShimmer.mask = mask
        workerShimmer.startPoint = CGPoint(x: 0, y: 0.5)
        workerShimmer.endPoint = CGPoint(x: 1, y: 0.5)
        if workerShimmer.superlayer == nil { layer?.addSublayer(workerShimmer) }
        if reduceWorkerMotion || window == nil {
            workerShimmer.removeAllAnimations()
            workerShimmer.colors = [bright, bright]
            workerShimmer.locations = nil
        } else {
            workerShimmer.colors = [faint, bright, faint]
            workerShimmer.locations = [0, 0, 0.15]
            if workerShimmer.animation(forKey: "workerShimmer") == nil {
                let sweep = CABasicAnimation(keyPath: "locations")
                sweep.fromValue = [0.0, 0.0, 0.15]
                sweep.toValue = [0.85, 1.0, 1.0]
                sweep.duration = 1.7
                sweep.repeatCount = .infinity
                workerShimmer.add(sweep, forKey: "workerShimmer")
            }
        }
        CATransaction.commit()
    }

    /// The bands blocks sit in: one 10 pt band, or two 8 pt bands once clips overlap.
    private var bands: [(y: CGFloat, height: CGFloat)] { rows.contains { $0 > 0 } ? [(3.5, 8), (12.5, 8)] : [(7, 10)] }
    private func band(_ index: Int) -> (y: CGFloat, height: CGFloat) {
        let bands = bands
        return bands[min(rows.indices.contains(index) ? rows[index] : 0, bands.count - 1)]
    }

    /// The block labels, in lane coordinates: in blocks of 14 pt or more, 4 pt in, stepping
    /// 5 pt past the playhead when they would sit under it (notes.md §6).
    func labels(playheadX: CGFloat) -> [TimelineOverviewLabel] {
        state.clips.enumerated().compactMap { index, clip in
            let lower = x(clip.source.lowerBound), upper = x(clip.source.upperBound)
            guard upper - lower >= 14 else { return nil }
            let start = lower + 4
            let band = band(index)
            return TimelineOverviewLabel(text: String(clip.number), x: start - 3 <= playheadX && playheadX <= start + 8 ? playheadX + 5 : start,
                                         baseline: band.y + band.height / 2 + 3.2, open: clip.open)
        }
    }

    override func drawLane(in context: CGContext) {
        let lane = NSRect(x: headerWidth, y: 2, width: laneWidth, height: 20)
        DesignValues.nsColor("timeline.lane").setFill()
        NSBezierPath(roundedRect: lane, xRadius: 2, yRadius: 2).fill()
        let paper = DesignValues.nsColor("clip.label")
        for (index, clip) in state.clips.enumerated() {
            let paper = clip.partIndex.map { StoryClipPresentation.nsColor($0) } ?? paper
            let band = band(index)
            let lower = x(clip.source.lowerBound), upper = x(clip.source.upperBound)
            if clip.proposal {
                let block = NSBezierPath(roundedRect: NSRect(x: lower + 0.5, y: band.y + 0.5, width: max(0, upper - lower - 1), height: band.height - 1), xRadius: 1.5, yRadius: 1.5)
                paper.withAlphaComponent(clip.open ? 0.22 : 0.05).setFill()
                block.fill()
                block.lineWidth = 1
                block.setLineDash([2, 1.6], count: 2, phase: 0)
                paper.withAlphaComponent(0.6).setStroke()
                block.stroke()
            } else {
                paper.withAlphaComponent(clip.open ? 0.42 : 0.24).setFill()
                NSBezierPath(roundedRect: NSRect(x: lower, y: band.y, width: max(0, upper - lower), height: band.height), xRadius: 1.5, yRadius: 1.5).fill()
            }
        }
        if let window = state.window {
            let lower = x(window.lowerBound), upper = x(window.upperBound)
            let frame = NSBezierPath(roundedRect: NSRect(x: lower - 2, y: 1.5, width: max(0, upper - lower) + 4, height: 21), xRadius: 2.5, yRadius: 2.5)
            frame.lineWidth = 1
            DesignValues.nsColor("text.secondary").setStroke()
            frame.stroke()
        }
        // The header: "Take" and its length (f1). In the narrow 64 pt header the word gives way to the length rather
        // than touch it: they keep the label gap between them (doc/design.md §16.1), as the narrow lane headers keep
        // only V1 and A1.
        let length = VCType.label.nsMono()
        let lengthX = headerWidth - 6 - Self.width(state.takeLabel, font: length)
        let word = VCType.small.nsFont()
        if 10 + Self.width("Take", font: word) + VCTokens.spacingLabelGap <= lengthX {
            Self.draw("Take", font: word, color: DesignValues.nsColor("text.tertiary"), x: 10, baseline: 16)
        }
        Self.draw(state.takeLabel, font: length, color: DesignValues.nsColor("text.disabled"), x: lengthX, baseline: 16)
        for (index, recording) in state.recordings.enumerated() {
            let row = TimelineMetrics.overview.height + CGFloat(index) * Self.recordingRowHeight
            let color = RecordingPresentation.nsColor(recording)
            let duration = Double(recording.durationSamples) / state.rate
            let offset = Double(recording.offsetSamples) / state.rate
            Self.draw(recording.label, font: Self.labelFont, color: color, x: 10, baseline: row + 10)
            context.setFillColor(DesignValues.nsColor("timeline.lane").cgColor)
            context.fill(CGRect(x: headerWidth, y: row + 1, width: laneWidth, height: Self.recordingRowHeight - 2))
            for part in state.parts where offset <= part.take.lowerBound && part.take.lowerBound < offset + duration {
                let lower = headerWidth + ((part.take.lowerBound - offset) / max(0.001, duration)) * laneWidth
                let upper = headerWidth + ((part.take.upperBound - offset) / max(0.001, duration)) * laneWidth
                context.setFillColor(color.withAlphaComponent(part.alternateRecordingShade ? 0.32 : 0.54).cgColor)
                context.fill(CGRect(x: lower, y: row + 2, width: max(1, upper - lower), height: Self.recordingRowHeight - 4))
                let number = String(part.position + 1)
                if upper - lower >= Self.width(number, font: Self.labelFont) + 4 {
                    Self.draw(number, font: Self.labelFont, color: DesignValues.nsColor("text.primary"), x: lower + 2, baseline: row + 10)
                }
            }
        }
    }
}

/// The ruler (notes.md §6): Resolve-style timecode labels in its top half, 1 s ticks, the
/// selection bar over the pending changes' bars, In/Out brackets the full height, and darker
/// ground outside In/Out. The playhead's head is the overlay's.
@MainActor final class TimelineRulerLane: TimelineLane {
    /// The timecode labels the last draw placed, in lane points, for the checks.
    private(set) var labels: [ClosedRange<CGFloat>] = []
    struct State: Equatable {
        var viewport = TimelineViewport(axis: .edited, ptPerSecond: 20, origin: -1, width: 944)
        var inOut: ClosedRange<Double>?
        var selection: ClosedRange<Double>?
        var changes: [ClosedRange<Double>] = []
        var trimHint: String?
        var partMarkers: [StoryTimelineLayout.Marker] = []
        var storySource: StoryTimelineLayout?
        var recordings: [ProjectClock.Region] = []
        var recordingGaps: [Range<Double>] = []
        var recordingRate = 48_000.0
        /// The take's frame rate, for frame ticks at the closest zoom.
        var fps = 30.0
    }
    var state = State() { didSet { if state != oldValue { invalidate() } } }
    static let labelFont = VCType.label.nsMono()

    private func x(_ time: Double) -> CGFloat { headerWidth + CGFloat(state.viewport.x(time)) }

    override func drawLane(in context: CGContext) {
        let height = bounds.height
        let lane = NSRect(x: headerWidth, y: 0, width: max(0, bounds.width - headerWidth), height: height)
        let inX = state.inOut.map { x($0.lowerBound) }, outX = state.inOut.map { x($0.upperBound) }
        if let inX, let outX {
            DesignValues.nsColor("timeline.rulerOut").setFill()
            lane.fill()
            let lower = max(lane.minX, inX), upper = min(lane.maxX, outX)
            DesignValues.nsColor("bg.window").setFill()
            if upper > lower { NSRect(x: lower, y: 0, width: upper - lower, height: height).fill() }
        }
        context.saveGState()
        context.clip(to: lane)
        let laneEnd = headerWidth + CGFloat(state.viewport.width) - TimelineMetrics.trailing
        // A part boundary's stroke runs through the ruler, so a timecode keeps clear of it as of In and Out (G1).
        let boundaries: [Double] = state.partMarkers.filter { $0.seamLabel != nil }.map { Double(x($0.range.lowerBound)) }
        let brackets = [inX, outX].compactMap { $0 }.map(Double.init) + boundaries
        labels = []
        let major = DesignValues.nsColor("text.disabled"), minor = DesignValues.nsColor("timeline.tick"), label = DesignValues.nsColor("timeline.rulerLabel")
        for tick in TimelineRuler.ticks(visible: state.viewport.visible, ptPerSecond: state.viewport.ptPerSecond) where tick.time >= 0 {
            let tickX = x(tick.time)
            if tick.major {
                major.setFill()
                NSRect(x: tickX, y: 2, width: 1, height: height - 2).fill()
                let text = SMPTETimecode.format(seconds: state.storySource?.sourceTime(tick.time) ?? tick.time)
                let width = Double(Self.width(text.dimPrefix + text.value, font: Self.labelFont))
                guard let start = TimelineRuler.labelX(tickX: Double(tickX), width: width, brackets: brackets, inBracket: inX.map(Double.init), laneEnd: Double(laneEnd)) else { continue }
                labels.append(CGFloat(start)...CGFloat(start + width))
                Self.draw(text.dimPrefix, font: Self.labelFont, color: major, x: CGFloat(start), baseline: 10)
                Self.draw(text.value, font: Self.labelFont, color: label, x: CGFloat(start) + Self.width(text.dimPrefix, font: Self.labelFont), baseline: 10)
            } else {
                minor.setFill()
                NSRect(x: tickX, y: 16, width: 1, height: 6).fill()
            }
        }
        // 0.5 s, 0.1 s or frame ticks between the seconds, half as tall (issue #41).
        minor.setFill()
        for time in TimelineRuler.subsecondTicks(visible: state.viewport.visible, ptPerSecond: state.viewport.ptPerSecond, fps: state.fps) where time >= 0 {
            NSRect(x: x(time), y: 19, width: 1, height: 3).fill()
        }
        // Pending changes as 3 pt `change.add` bars, under the selection's (notes.md §6).
        DesignValues.nsColor("change.add").setFill()
        for change in state.changes { NSRect(x: x(change.lowerBound), y: 19, width: max(1, x(change.upperBound) - x(change.lowerBound)), height: 3).fill() }
        if let selection = state.selection {
            DesignValues.nsColor("tint.default").setFill()
            NSRect(x: x(selection.lowerBound), y: 19, width: max(1, x(selection.upperBound) - x(selection.lowerBound)), height: 3).fill()
        }
        if let inX, let outX {
            let brackets = NSBezierPath()
            brackets.move(to: NSPoint(x: inX + 0.75, y: height)); brackets.line(to: NSPoint(x: inX + 0.75, y: 0.75)); brackets.line(to: NSPoint(x: inX + 4.75, y: 0.75))
            brackets.move(to: NSPoint(x: outX - 0.75, y: height)); brackets.line(to: NSPoint(x: outX - 0.75, y: 0.75)); brackets.line(to: NSPoint(x: outX - 4.75, y: 0.75))
            brackets.lineWidth = 1.5
            DesignValues.nsColor("clip.label").setStroke()
            brackets.stroke()
            if let hint = state.trimHint {
                let font = Self.labelFont
                let width = ceil((hint as NSString).size(withAttributes: [.font: font]).width) + 10
                let handle = hint.hasPrefix("In:") ? inX : outX
                let left = max(lane.minX, min(lane.maxX - width, handle + 5))
                DesignValues.nsColor("bg.selectedRow").setFill()
                NSBezierPath(roundedRect: CGRect(x: left, y: 2, width: width, height: height - 4), xRadius: 3, yRadius: 3).fill()
                Self.draw(hint, font: font, color: DesignValues.nsColor("text.primary"), x: left + 5, baseline: height / 2 + font.xHeight / 2)
            }
        }
        drawStoryParts(state.partMarkers, viewport: state.viewport, context: context, tint: false)
        if state.viewport.axis == .source {
            for recording in state.recordings {
                let left = max(headerWidth, x(Double(recording.offsetSamples) / state.recordingRate))
                let right = min(bounds.width, x(Double(recording.endSample) / state.recordingRate))
                guard right > left else { continue }
                let color = RecordingPresentation.nsColor(recording)
                context.setFillColor(color.cgColor)
                context.fill(CGRect(x: left, y: height - 2, width: right - left, height: 2))
                drawPartLabel(recording.label, x: left + 3, right: right, font: VCType.mini.nsMono(), color: color)
            }
            drawRecordingGaps(state.recordingGaps, viewport: state.viewport, context: context, label: true)
        }
        context.restoreGState()
    }
}

/// Background under the clipped track viewport and its overlay scrollers.
@MainActor final class TimelineTrackBed: TimelineLane {
    struct State: Equatable { var width = 0.0 }
    var state = State() { didSet { if state != oldValue { invalidate() } } }
    override func drawLane(in context: CGContext) {
        DesignValues.nsColor("timeline.lane").setFill()
        NSRect(x: headerWidth, y: 0, width: max(0, bounds.width - headerWidth), height: bounds.height).fill()
    }
}

/// A1 (notes.md §6): the scope's audio as pieces on `timeline.audioPiece` with a 1 pt
/// `timeline.piece` outline, radius 2, 1 pt inside the 44 pt row. The waveform is per-point
/// columns from the take's pyramid: a peak column (`timeline.wave` at 62%) around an RMS core
/// (`timeline.wave`), nothing in silence. AI patches are an `ai.tint` 10% fill with no outline.
/// Edited is a ripple: pieces butt and each cut is one 1 pt `timeline.seam`. Source is take
/// time: each removed range is empty lane with a dashed `timeline.cutOutline` and its audio
/// ghosted (`timeline.ghostWave`), and media outside In/Out shows at 32%, from the edge the
/// ruler shows while In or Out is dragged. With no waveform (media missing, or on another
/// computer) each kept word is one 8 pt capsule in `timeline.wave`, 2 pt in from its ends
/// (design §5.4.10). Each lane point is one waveform column, the tallest of the ranges that
/// share it, and pieces under 3 pt join their neighbour's box.
@MainActor final class TimelineAudioLane: TimelineLane {
    struct State: Equatable {
        var viewport = TimelineViewport(axis: .edited, ptPerSecond: 20, origin: -1, width: 944)
        var pieces = TimelinePieces([])
        var waveform: WaveformData?
        /// Source view's removed ranges (`EditorModel.timelineRemovedRanges`), in take time.
        var removed: [Range<Double>] = []
        /// The kept words in take time, drawn as capsules while there is no waveform.
        var words: [Range<Double>] = []
        /// In and Out in take time on Source, outside which media dims, with the edge being
        /// dragged where the ruler shows it; nil on Edited and on Full Take.
        var inOut: ClosedRange<Double>?
        /// The open clip in take time on Source, which the pieces and removed ranges fill. A
        /// drag of In or Out past it shows the take it adds as kept media.
        var clip: ClosedRange<Double>?
        var takeLength = 0.0
        var showsSurroundingContext = true
        var partMarkers: [StoryTimelineLayout.Marker] = []
        var storySource: StoryTimelineLayout?
        var recordings: [ProjectClock.Region] = []
        var recordingGaps: [Range<Double>] = []
        var recordingRate = 48_000.0
        /// Word starts and ends on the axis, shown as ticks from `wordTickZoom` (issue #41).
        var wordStarts: [Double] = []
        var wordEnds: [Double] = []
    }
    var state = State() { didSet { if state != oldValue { invalidate() } } }

    /// What the last draw put on the lane, in lane points, for the checks.
    struct Drawn: Equatable {
        /// The seams' x (each a 1 pt line just left of it).
        var seams: [CGFloat] = []
        var partSeams: [CGFloat] = []
        /// Source view's removed ranges in view, in take time.
        var gaps: [Range<Double>] = []
        /// The lane points whose waveform column drew a peak, each once.
        var columns = 0
        /// Of those, the ones drawn outside In/Out at 32%.
        var dimmed = 0
        /// Piece boxes drawn (pieces under 3 pt share their neighbour's).
        var boxes = 0
        /// Word capsules drawn in place of a waveform.
        var capsules = 0
        /// Word start and end ticks drawn.
        var wordTicks = 0
    }
    private(set) var drawn = Drawn()

    /// Media outside In/Out on Source (notes.md §6).
    static let outsideOpacity: CGFloat = 0.32
    /// The peak columns' opacity over the core's colour.
    static let peakOpacity: CGFloat = 0.62
    /// A piece fills the row less 1 pt above and below; the waveform keeps 1.5 pt more each side.
    nonisolated static let pieceInset: CGFloat = 1
    static let waveInset: CGFloat = 1.5
    /// Seams closer than this to the last one drawn are left out, so a zoomed-out take with
    /// cuts every few points stays a waveform rather than a row of seams (the shared rule, G18).
    static let seamSpacing = CGFloat(TimelineGraphics.seamSpacing)
    /// Pieces narrower than this join the box before them (or the box after a narrower one)
    /// when less than a point of lane separates them, so a fitted hour of short pieces stays
    /// one box rather than none.
    nonisolated static let narrowPiece: CGFloat = 3
    /// Where a lane lands in device pixels (H1, K6, L3), signed as the context's transform has it: device pixels per point
    /// across and down (negative down in a flipped context) and the device x and y of lane point 0, so a fractional,
    /// negative or flipped placement counts.
    struct Device: Equatable {
        var scale: CGFloat = 2
        var x: CGFloat = 0
        var yScale: CGFloat = 2
        var y: CGFloat = 0
    }
    /// `context`'s device placement, from its whole user-to-device transform.
    nonisolated static func device(_ context: CGContext) -> Device {
        let transform = context.userSpaceToDeviceSpaceTransform
        return Device(scale: transform.a, x: transform.tx, yScale: transform.d, y: transform.ty)
    }
    /// The zero line's rows in a lane `height` tall (H1, K6): a whole number of device pixels, at least one, on the pixel
    /// rows at the middle, so it never blends into the rows either side. `scale` and `offset` place lane y 0 in device
    /// pixels as the shared `devicePixel` rule takes them.
    nonisolated static func zeroLine(height: CGFloat, scale: CGFloat, offset: CGFloat = 0) -> (y: CGFloat, height: CGFloat) {
        let line = TimelineGraphics.zeroLine(height: Double(height), scale: Double(scale), offset: Double(offset))
        return (CGFloat(line.y), CGFloat(line.height))
    }
    /// The zero line's rows in a lane `height` tall drawn at `device` (L3).
    nonisolated static func zeroLine(height: CGFloat, device: Device) -> (y: CGFloat, height: CGFloat) {
        zeroLine(height: height, scale: device.yScale, offset: device.y)
    }
    /// A closed cut's seam (issue #136): 2 pt of `cut.stroke` ending at `x` between 1 pt `timeline.seam` edges, so a
    /// cut reads as a coral stroke with a light or dark rule, never as colour alone, and the rule keeps the coral 3:1
    /// apart from the waveform under it (G14). Edge, stroke, edge, each on whole device pixels (K6).
    nonisolated static func cutSeam(at x: CGFloat, height: CGFloat, device: Device = Device(scale: 1)) -> [CGRect] {
        let seam = TimelineGraphics.seamStrokes(at: Double(x), scale: Double(device.scale), offset: Double(device.x))
        return [seam.leftRule, seam.coral, seam.rightRule].map { span in
            CGRect(x: span.lowerBound, y: 0, width: span.upperBound - span.lowerBound, height: Double(height))
        }
    }
    static func fillCutSeams(_ rects: [CGRect], in context: CGContext) {
        guard !rects.isEmpty else { return }
        let strokes = stride(from: 1, to: rects.count, by: 3).map { rects[$0] }
        let edges = rects.indices.filter { $0 % 3 != 1 }.map { rects[$0] }
        context.setFillColor(DesignValues.nsColor("timeline.seam").cgColor)
        context.fill(edges)
        context.setFillColor(DesignValues.nsColor("cut.stroke").cgColor)
        context.fill(strokes)
    }
    /// The seams a lane draws on Edited, in lane points: `cuts`, the closed cuts the canvas keeps by the shared rule (G18,
    /// L2), and each change of recording (a 1 pt rule just left of it).
    static func editedSeams(_ pieces: TimelinePieces, viewport: TimelineViewport, header: CGFloat, cuts: [CGFloat]) -> (cuts: [CGFloat], recordings: [CGFloat]) {
        let visible = viewport.visible
        let recordings: [CGFloat] = pieces.indices(overlapping: visible.lowerBound..<max(visible.lowerBound, visible.upperBound), on: .edited)
            .filter { pieces.isSeam(at: $0) && !pieces.isPartSeam(at: $0) && pieces.isRecordingSeam(at: $0) }
            .map { header + CGFloat(viewport.x(pieces.pieces[$0].edited.lowerBound)) }
        return (cuts, recordings)
    }
    /// Fills an Edited lane's seams across `height`, each on whole device pixels after the context's whole transform
    /// (H1, K6); returns every seam's x in order, where its coral or rule ends.
    static func drawEditedSeams(_ seams: (cuts: [CGFloat], recordings: [CGFloat]), height: CGFloat, in context: CGContext) -> [CGFloat] {
        let device = device(context)
        let scale: CGFloat = device.scale != 0 ? device.scale : 1
        func snap(_ x: CGFloat) -> CGFloat {
            (CGFloat(TimelineGraphics.devicePixel(Double(x), scale: Double(scale), offset: Double(device.x))) - device.x) / scale
        }
        let recordings: [CGFloat] = seams.recordings.map(snap)
        let rule: CGFloat = max(1, abs(scale).rounded()) / abs(scale)
        context.setFillColor(DesignValues.nsColor("timeline.seam").cgColor)
        context.fill(recordings.map { CGRect(x: $0 - rule, y: 0, width: rule, height: height) })
        let cuts: [[CGRect]] = seams.cuts.map { cutSeam(at: $0, height: height, device: device) }
        fillCutSeams(cuts.flatMap { $0 }, in: context)
        return (cuts.map { $0[1].maxX } + recordings).sorted()
    }
    /// The zoom, in points per second, from which A1 ticks each word's start and end.
    static let wordTickZoom = 100.0
    /// A word tick's height: a start hangs from the row's top, an end stands on its bottom.
    static let wordTick: CGFloat = 5

    private var laneRight: CGFloat { bounds.width }
    private func x(_ time: Double) -> CGFloat { headerWidth + CGFloat(state.viewport.x(time)) }

    /// Where the lane landed in device pixels in the last draw (K6).
    private var drawDevice = Device()

    override func drawLane(in context: CGContext) {
        drawn = Drawn()
        drawDevice = Self.device(context)
        let lane = NSRect(x: headerWidth, y: 0, width: max(0, bounds.width - headerWidth), height: bounds.height)
        DesignValues.nsColor("timeline.lane").setFill()
        lane.fill()
        context.saveGState()
        context.clip(to: lane)
        if state.viewport.axis == .edited { drawEdited(in: context) } else { drawSource(in: context) }
        drawn.partSeams = drawStoryParts(state.partMarkers, viewport: state.viewport, context: context, tint: true, jumps: true)
        drawRecordingGaps(state.recordingGaps, viewport: state.viewport, context: context)
        drawWordTicks(in: context)
        context.restoreGState()
    }

    /// 1 pt `timeline.tick` marks at the word edges: a start's from the row's top, an end's,
    /// just inside the word, from its bottom. What a word drag grabs, and how the words sit on the audio.
    private func drawWordTicks(in context: CGContext) {
        guard !state.wordStarts.isEmpty || !state.wordEnds.isEmpty else { return }
        let top = Self.pieceInset, bottom = bounds.height - Self.pieceInset - Self.wordTick
        let ticks = state.wordStarts.map { CGRect(x: x($0), y: top, width: 1, height: Self.wordTick) }
            + state.wordEnds.map { CGRect(x: x($0) - 1, y: bottom, width: 1, height: Self.wordTick) }
        context.setFillColor(DesignValues.nsColor("timeline.tick").cgColor)
        context.fill(ticks)
        drawn.wordTicks = ticks.count
    }

    /// Pieces butt; a seam at every cut.
    private func drawEdited(in context: CGContext) {
        let pieces = state.pieces
        let visible = state.viewport.visible
        let shown = pieces.indices(overlapping: visible.lowerBound..<max(visible.lowerBound, visible.upperBound), on: .edited)
        var kept = paint(), ai: [CGRect] = []
        var recordings: [String: Paint] = [:]
        for index in shown {
            let piece = pieces.pieces[index]
            if piece.kind == .ai { ai.append(pieceRect(piece.edited)); continue }
            let sample = piece.source.lowerBound * state.recordingRate
            if let region = state.recordings.first(where: { Double($0.offsetSamples) <= sample + 0.5 && sample < Double($0.endSample) }) {
                var regionPaint = recordings.removeValue(forKey: region.key) ?? paint()
                regionPaint.piece(x(piece.edited.lowerBound), x(piece.edited.upperBound))
                columns(piece.edited, offset: piece.source.lowerBound - piece.edited.lowerBound, into: &regionPaint)
                recordings[region.key] = regionPaint
            } else {
                kept.piece(x(piece.edited.lowerBound), x(piece.edited.upperBound))
                columns(piece.edited, offset: piece.source.lowerBound - piece.edited.lowerBound, into: &kept)
            }
        }
        fillAI(ai, in: context)
        draw(&kept, in: context, wave: "timeline.wave")
        for region in state.recordings {
            guard var regionPaint = recordings.removeValue(forKey: region.key) else { continue }
            draw(&regionPaint, in: context, wave: "recording.\(region.colourIndex + 1)")
        }
        let seams = Self.editedSeams(pieces, viewport: state.viewport, header: headerWidth, cuts: marks.cuts)
        drawn.seams = Self.drawEditedSeams(seams, height: bounds.height, in: context)
    }

    /// Take time: kept pieces where they are, removed ranges as empty lane with a dashed
    /// outline and ghosted audio, media outside In/Out dimmed. While In or Out is dragged,
    /// the take it adds shows as kept media and what it drops dims, as the ruler shows it.
    private func drawSource(in context: CGContext) {
        let pieces = state.pieces
        let visible = state.viewport.visible
        let window = visible.lowerBound..<max(visible.lowerBound, visible.upperBound)
        func inView(_ lower: Double, _ upper: Double) -> Range<Double>? {
            lower < upper && lower < window.upperBound && upper > window.lowerBound ? lower..<upper : nil
        }
        // Ranges a drag adds before and after the clip.
        var before: Range<Double>?, after: Range<Double>?
        if let inOut = state.inOut {
            var outside = paint()
            for range in state.showsSurroundingContext ? [inView(0, inOut.lowerBound), inView(inOut.upperBound, state.takeLength)].compactMap({ $0 }) : [] {
                outside.piece(x(range.lowerBound), x(range.upperBound))
                columns(range, offset: 0, into: &outside)
            }
            context.saveGState()
            context.setAlpha(Self.outsideOpacity)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            drawn.dimmed = draw(&outside, in: context, wave: "timeline.wave")
            context.endTransparencyLayer()
            context.restoreGState()
            if let clip = state.clip {
                before = inView(inOut.lowerBound, min(inOut.upperBound, clip.lowerBound))
                after = inView(max(inOut.lowerBound, clip.upperBound), inOut.upperBound)
            }
            // What a drag drops from the clip shows only dimmed.
            context.saveGState()
            context.clip(to: CGRect(x: x(inOut.lowerBound), y: 0, width: max(0, x(inOut.upperBound) - x(inOut.lowerBound)), height: bounds.height))
        }
        var ghost = paint()
        let outline = CGMutablePath()
        for gap in state.removed where gap.overlaps(window) {
            drawn.gaps.append(gap)
            let rect = pieceRect(gap)
            if rect.width >= 2 { outline.addRect(rect.insetBy(dx: 0.5, dy: 0.5)) }
            columns(gap, offset: state.storySource?.offset(at: gap.lowerBound + 1e-9) ?? 0, into: &ghost)
        }
        context.addPath(outline)
        context.setStrokeColor(DesignValues.nsColor("timeline.cutOutline").cgColor)
        context.setLineWidth(1)
        context.setLineDash(phase: 0, lengths: [3, 3])
        context.strokePath()
        context.setLineDash(phase: 0, lengths: [])
        draw(&ghost, in: context, wave: "timeline.ghostWave")
        var kept = paint(), ai: [CGRect] = []
        func keep(_ range: Range<Double>) {
            kept.piece(x(range.lowerBound), x(range.upperBound))
            columns(range, offset: state.storySource?.offset(at: range.lowerBound + 1e-9) ?? 0, into: &kept)
        }
        if let before { keep(before) }
        for index in pieces.indices(overlapping: window, on: .source) {
            let piece = pieces.pieces(on: .source)[index]
            if piece.kind == .ai { ai.append(pieceRect(piece.source)); continue }
            keep(piece.source)
        }
        if let after { keep(after) }
        fillAI(ai, in: context)
        draw(&kept, in: context, wave: "timeline.wave")
        if state.inOut != nil { context.restoreGState() }
    }

    /// A piece's box for `range` on the axis: 1 pt in from the row's top and bottom, ending
    /// 1 pt short of the next piece.
    private func pieceRect(_ range: Range<Double>) -> CGRect {
        let lower = x(range.lowerBound), upper = x(range.upperBound)
        return CGRect(x: lower, y: Self.pieceInset, width: max(0, upper - lower - 1), height: bounds.height - 2 * Self.pieceInset)
    }

    private func fillAI(_ rects: [CGRect], in context: CGContext) {
        guard !rects.isEmpty else { return }
        context.setFillColor(DesignValues.nsColor("ai.tint").withAlphaComponent(0.10).cgColor)
        context.fill(rects)
    }

    /// The waveform columns of `range` on the axis, whose take time is the axis time plus
    /// `offset`: one per lane point, each from the pyramid level that fits it. A point two
    /// ranges share (a piece ends inside it) keeps the taller of their columns. With no
    /// waveform, the kept words' capsules instead.
    private func columns(_ range: Range<Double>, offset: Double, into paint: inout Paint) {
        guard let waveform = state.waveform else { capsules(range, offset: offset, into: &paint); return }
        guard state.viewport.ptPerSecond > 0 else { return }
        let lower = max(headerWidth, x(range.lowerBound).rounded(.down)), upper = min(laneRight, x(range.upperBound).rounded(.up))
        guard lower < upper else { return }
        let half = bounds.height / 2 - Self.pieceInset - Self.waveInset
        var column = lower
        while column < upper {
            let start = max(range.lowerBound, state.viewport.time(atX: Double(column - headerWidth)))
            let end = min(range.upperBound, state.viewport.time(atX: Double(column + 1 - headerWidth)))
            if end > start {
                let value = waveform.column(from: start + offset, to: end + offset, span: 1 / state.viewport.ptPerSecond)
                paint.column(Int(column - headerWidth), peak: CGFloat(value.peak) * half, core: CGFloat(value.core) * half)
            }
            column += 1
        }
    }

    /// The kept words of `range` on the axis (take time = axis time + `offset`) as capsules.
    private func capsules(_ range: Range<Double>, offset: Double, into paint: inout Paint) {
        let words = state.words, lower = range.lowerBound + offset, upper = range.upperBound + offset
        var index = 0, end = words.count
        while index < end {
            let middle = (index + end) / 2
            if words[middle].lowerBound < lower { index = middle + 1 } else { end = middle }
        }
        while index > 0, words[index - 1].upperBound > lower { index -= 1 }
        let mid = bounds.height / 2
        while index < words.count, words[index].lowerBound < upper {
            let word = words[index].clamped(to: lower..<upper)
            index += 1
            let left = x(word.lowerBound - offset) + 2, right = x(word.upperBound - offset) - 2
            guard right - left >= 1 else { continue }
            let radius = min(4, (right - left) / 2)
            paint.words.addRoundedRect(in: CGRect(x: left, y: mid - 4, width: right - left, height: 8), cornerWidth: radius, cornerHeight: radius)
            drawn.capsules += 1
        }
    }

    /// A paint for this lane's width and height.
    private func paint() -> Paint {
        var paint = Paint(origin: headerWidth, points: Int(max(0, bounds.width - headerWidth).rounded(.up)), height: bounds.height)
        paint.zeroLine = state.waveform != nil
        paint.device = drawDevice
        return paint
    }

    /// Fills `paint` and records what it drew. Returns its waveform columns.
    @discardableResult private func draw(_ paint: inout Paint, in context: CGContext, wave: String) -> Int {
        let drew = paint.draw(in: context, wave: wave)
        drawn.columns += drew.columns
        drawn.boxes += drew.boxes
        return drew.columns
    }

    /// Pieces and their waveform, gathered and filled in one pass each: one box per run of
    /// pieces that butt where any is under `narrowPiece`, and one column per lane point.
    private struct Paint {
        let origin: CGFloat
        let height: CGFloat
        var boxes = CGMutablePath()
        var outlines = CGMutablePath()
        var boxCount = 0
        /// Per lane point from `origin`, the tallest peak and core (in points from the middle).
        var peaks: [CGFloat]
        var cores: [CGFloat]
        var words = CGMutablePath()
        /// With a measured envelope, each box's zero line: silence stays flat on it (issue #136).
        var zeroLine = false
        /// Device pixels per point where it draws, so the zero line fills whole pixel rows (H1).
        var device = TimelineAudioLane.Device()
        private var zeroLines: [CGRect] = []
        /// The box being gathered, in lane x: from its first piece's start to its last's end.
        private var pending: (lower: CGFloat, upper: CGFloat)?
        init(origin: CGFloat, points: Int, height: CGFloat) {
            self.origin = origin
            self.height = height
            peaks = [CGFloat](repeating: 0, count: points)
            cores = [CGFloat](repeating: 0, count: points)
        }
        /// A piece from `lower` to `upper` in lane x, in order. Its box ends 1 pt short of
        /// the next piece's.
        mutating func piece(_ lower: CGFloat, _ upper: CGFloat) {
            if let current = pending, lower - current.upper < 1,
               upper - lower < TimelineAudioLane.narrowPiece || current.upper - current.lower < TimelineAudioLane.narrowPiece {
                pending = (current.lower, max(current.upper, upper))
                return
            }
            flush()
            pending = (lower, upper)
        }
        private mutating func flush() {
            guard let current = pending else { return }
            pending = nil
            let inset = TimelineAudioLane.pieceInset
            let rect = CGRect(x: current.lower, y: inset, width: max(0, current.upper - current.lower - 1), height: height - 2 * inset)
            guard rect.width > 0 else { return }
            boxCount += 1
            let radius = min(2, rect.width / 2)
            boxes.addRoundedRect(in: rect, cornerWidth: radius, cornerHeight: radius)
            if zeroLine, rect.width >= 3 {
                let line = TimelineAudioLane.zeroLine(height: height, device: device)
                zeroLines.append(CGRect(x: rect.minX + 1, y: line.y, width: rect.width - 2, height: line.height))
            }
            if rect.width >= 3 {
                let inner = rect.insetBy(dx: 0.5, dy: 0.5), corner = min(1.5, inner.width / 2)
                outlines.addRoundedRect(in: inner, cornerWidth: corner, cornerHeight: corner)
            }
        }
        mutating func column(_ index: Int, peak: CGFloat, core: CGFloat) {
            guard peaks.indices.contains(index) else { return }
            peaks[index] = max(peaks[index], peak)
            cores[index] = max(cores[index], core)
        }
        @MainActor mutating func draw(in context: CGContext, wave: String) -> (columns: Int, boxes: Int) {
            flush()
            if boxCount > 0 {
                context.addPath(boxes)
                context.setFillColor(DesignValues.nsColor("timeline.audioPiece").cgColor)
                context.fillPath()
                context.addPath(outlines)
                context.setStrokeColor(DesignValues.nsColor("timeline.piece").cgColor)
                context.setLineWidth(1)
                context.strokePath()
            }
            // The zero line under the envelope; nothing under half a point above it, so silence is flat.
            if !zeroLines.isEmpty {
                context.setFillColor(DesignValues.nsColor("timeline.tick").cgColor)
                context.fill(zeroLines)
            }
            let mid = height / 2
            var peakRects: [CGRect] = [], coreRects: [CGRect] = []
            for (index, peak) in peaks.enumerated() where peak >= 0.5 {
                peakRects.append(CGRect(x: origin + CGFloat(index), y: mid - peak, width: 1, height: 2 * peak))
            }
            for (index, core) in cores.enumerated() where core >= 0.5 {
                coreRects.append(CGRect(x: origin + CGFloat(index), y: mid - core, width: 1, height: 2 * core))
            }
            let color = DesignValues.nsColor(wave)
            context.setFillColor(color.withAlphaComponent(color.alphaComponent * TimelineAudioLane.peakOpacity).cgColor)
            context.fill(peakRects)
            context.setFillColor(color.cgColor)
            context.fill(coreRects)
            context.addPath(words)
            context.fillPath()
            return (peakRects.count, boxCount)
        }
    }
}

/// Above the lanes, never drawing: the selection wash over the tracks, and the playhead in
/// the overview and through the ruler and tracks, each a layer moved by transform.
@MainActor final class TimelineOverlayView: NSView {
    /// The overlay right of the track headers, clipped to itself: the wash and the playhead
    /// live in it, in lane coordinates, so neither draws over the headers (notes.md §6).
    var headerWidth = TimelineMetrics.header { didSet { placeLaneClip() } }
    let laneClip = CALayer()
    let wash = CALayer()
    let playhead = CALayer()
    let head = CAShapeLayer()
    let line = CALayer()
    let overviewPlayhead = CALayer()
    /// The selected range's brackets: a 1.5 pt edge with 6 pt ticks at each end, over the wash (issue #136).
    let brackets = CAShapeLayer()
    /// Window-coloured halos a point either side of the needle and the brackets, so each stays 3:1 over the waveform
    /// and the wash (G14).
    let lineHalo = CALayer()
    let bracketHalo = CAShapeLayer()
    static let bracketStroke: CGFloat = 1.5
    static let bracketTick: CGFloat = 6
    /// Moves of the playhead layers, for the per-tick budget checks.
    private(set) var playheadMoves = 0
    override init(frame: NSRect) {
        super.init(frame: frame)
        // A layer-hosting view: its layers are its content.
        let root = CALayer()
        root.isGeometryFlipped = true
        layer = root
        wantsLayer = true
        for layer in [laneClip, wash, bracketHalo, brackets, playhead, head, lineHalo, line, overviewPlayhead] { layer.actions = ["position": NSNull(), "bounds": NSNull(), "transform": NSNull(), "hidden": NSNull(), "frame": NSNull(), "path": NSNull()] }
        brackets.isHidden = true
        bracketHalo.isHidden = true
        brackets.fillColor = nil
        bracketHalo.fillColor = nil
        brackets.lineWidth = Self.bracketStroke
        bracketHalo.lineWidth = Self.bracketStroke + 2
        bracketHalo.lineJoin = .miter
        brackets.lineJoin = .miter
        laneClip.masksToBounds = true
        // The head: 10.5 × 10.6 in the ruler's lower half; the line: 1 pt from the ruler's
        // foot through the tracks (notes.md §6). Both hang from x 0 of `playhead`.
        let top = TimelineMetrics.ruler.y + 11
        let path = CGMutablePath()
        path.move(to: CGPoint(x: -5.25, y: 0)); path.addLine(to: CGPoint(x: 5.25, y: 0)); path.addLine(to: CGPoint(x: 5.25, y: 4.6))
        path.addLine(to: CGPoint(x: 0, y: 10.6)); path.addLine(to: CGPoint(x: -5.25, y: 4.6)); path.closeSubpath()
        head.path = path
        head.frame = CGRect(x: 0, y: top, width: 0, height: 10.6)
        placeLine(y: TimelineMetrics.ruler.maxY - 1, height: TimelineMetrics.tracksEnd - TimelineMetrics.ruler.maxY + 1)
        playhead.addSublayer(lineHalo)
        playhead.addSublayer(line)
        playhead.addSublayer(head)
        playhead.frame = CGRect(x: 0, y: 0, width: 0, height: TimelineMetrics.tracksEnd)
        overviewPlayhead.frame = CGRect(x: -0.75, y: TimelineMetrics.overview.y + 1, width: 1.5, height: 22)
        laneClip.addSublayer(wash)
        laneClip.addSublayer(bracketHalo)
        laneClip.addSublayer(brackets)
        laneClip.addSublayer(playhead)
        root.addSublayer(laneClip)
        root.addSublayer(overviewPlayhead)
        placeLaneClip()
        applyColors()
    }
    required init?(coder: NSCoder) { nil }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        placeLaneClip()
    }
    private func placeLaneClip() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        laneClip.frame = CGRect(x: headerWidth, y: 0, width: max(0, bounds.width - headerWidth), height: bounds.height)
        brackets.frame = laneClip.bounds
        CATransaction.commit()
    }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }
    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            // The needle is ink, so it never reads as a coral cut seam (issue #136).
            let needle = DesignValues.nsColor("timeline.playhead").cgColor
            line.backgroundColor = needle
            head.fillColor = needle
            overviewPlayhead.backgroundColor = needle
            wash.backgroundColor = DesignValues.nsColor("tint.wash").cgColor
            brackets.strokeColor = DesignValues.nsColor("accent.text").cgColor
            let halo = DesignValues.nsColor("bg.window").cgColor
            lineHalo.backgroundColor = halo
            bracketHalo.strokeColor = halo
        }
        for (layer, label) in zip(labelLayers, labels) { layer.foregroundColor = labelColor(open: label.open) }
    }
    /// The needle from `y`, `height` tall, with its halo.
    func placeLine(y: CGFloat, height: CGFloat) {
        line.frame = CGRect(x: -0.5, y: y, width: 1, height: height)
        lineHalo.frame = CGRect(x: -1.5, y: y, width: 3, height: height)
    }
    /// The playhead `laneX` into the ruler and tracks (off them, clipped away) and at
    /// `overviewX` in the overview.
    func movePlayhead(laneX: Double, overviewX: CGFloat) {
        playheadMoves += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playhead.transform = CATransform3DMakeTranslation(CGFloat(laneX), 0, 0)
        overviewPlayhead.transform = CATransform3DMakeTranslation(overviewX, 0, 0)
        CATransaction.commit()
    }
    private var labelLayers: [CATextLayer] = []
    private var labels: [TimelineOverviewLabel] = []
    /// The overview's block labels, `top` down the overlay. Only a moved label's layer moves.
    func placeOverviewLabels(_ next: [TimelineOverviewLabel], top: CGFloat) {
        guard next != labels else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        while labelLayers.count < next.count {
            let layer = CATextLayer()
            layer.font = TimelineOverviewLane.labelFont
            layer.fontSize = TimelineOverviewLane.labelFont.pointSize
            layer.contentsScale = window?.backingScaleFactor ?? 2
            layer.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(), "hidden": NSNull(), "foregroundColor": NSNull()]
            self.layer?.insertSublayer(layer, below: overviewPlayhead)
            labelLayers.append(layer)
        }
        let font = TimelineOverviewLane.labelFont
        for (index, layer) in labelLayers.enumerated() {
            guard next.indices.contains(index) else { layer.isHidden = true; continue }
            let label = next[index]
            let previous = labels.indices.contains(index) ? labels[index] : nil
            if previous?.text != label.text || previous?.open != label.open || layer.isHidden {
                layer.string = label.text
                layer.foregroundColor = labelColor(open: label.open)
            }
            layer.isHidden = false
            layer.frame = CGRect(x: label.x, y: top + label.baseline - font.ascender, width: TimelineLane.width(label.text, font: font) + 2, height: ceil(font.ascender - font.descender) + 1)
        }
        labels = next
        CATransaction.commit()
    }
    private func labelColor(open: Bool) -> CGColor {
        var color = NSColor.clear.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { color = DesignValues.nsColor(open ? "text.primary" : "text.secondary").cgColor }
        return color
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        labelLayers.forEach { $0.contentsScale = window?.backingScaleFactor ?? 2 }
    }

    /// The selected range's brackets around `rect` (lane coordinates): each edge with a tick inward at the top and
    /// the bottom, over the wash. Nil hides them.
    func showBrackets(_ rect: NSRect?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        brackets.isHidden = rect == nil
        bracketHalo.isHidden = rect == nil
        if let rect {
            let inset: CGFloat = Self.bracketStroke / 2
            let tick: CGFloat = min(Self.bracketTick, rect.width / 2)
            let left = rect.minX + inset, right = rect.maxX - inset
            let top = rect.minY + inset, bottom = rect.maxY - inset
            let path = CGMutablePath()
            path.addLines(between: [CGPoint(x: left + tick, y: top), CGPoint(x: left, y: top), CGPoint(x: left, y: bottom), CGPoint(x: left + tick, y: bottom)])
            path.addLines(between: [CGPoint(x: right - tick, y: top), CGPoint(x: right, y: top), CGPoint(x: right, y: bottom), CGPoint(x: right - tick, y: bottom)])
            brackets.path = path
            bracketHalo.path = path
        }
        CATransaction.commit()
    }

    /// The selection's 7% wash over the tracks, in lane coordinates, or none.
    func showWash(_ rect: NSRect?, aimed: Bool = false) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        wash.isHidden = rect == nil
        wash.borderColor = aimed ? DesignValues.nsColor("tint.default").withAlphaComponent(0.65).cgColor : nil
        wash.borderWidth = aimed ? 1 : 0
        if let rect { wash.frame = rect }
        CATransaction.commit()
    }
}

/// The track sizes, V1/A1/CC/FX/M1 (notes.md §6).
enum TrackHeight: String, CaseIterable {
    case small, medium, large
    var label: String { switch self { case .small: "S"; case .medium: "M"; case .large: "L" } }
    var heights: [CGFloat] { switch self { case .small: [20, 20, 20, 20, 28, 32, 20, 20]; case .medium: [24, 24, 24, 24, 36, 44, 24, 24]; case .large: [28, 28, 28, 28, 52, 64, 40, 40] } }
}

@MainActor final class TimelineTrackClip: NSView {
    override var isFlipped: Bool { true }
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true; layer?.masksToBounds = true }
    required init?(coder: NSCoder) { nil }
}

/// Only actionable controls: CC changes the document's captions, A1 mutes preview only.
@MainActor final class TrackHeaderView: NSView {
    let trackID: String
    let name: String
    let button = NSButton()
    var action: (() -> Void)?
    private(set) var on = true
    private static let idFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
    private static let nameFont = NSFont.systemFont(ofSize: 11)
    init(id: String, name: String) {
        trackID = id; self.name = name
        super.init(frame: .zero)
        wantsLayer = true
        button.isBordered = false
        button.target = self; button.action = #selector(press)
        button.imagePosition = .imageOnly
        button.setAccessibilityIdentifier("voxclip.timeline.header.\(id)")
        button.isHidden = id == "V1"
        addSubview(button)
        update(on: true, enabled: true)
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    @objc private func press() { action?() }
    func update(on: Bool, enabled: Bool) {
        self.on = on
        button.isEnabled = enabled
        button.isHidden = !showsButton
        let symbol = trackID == "FX" ? "plus" : trackID == "M1" ? "music.note" : trackID == "CC" ? (on ? "eye" : "eye.slash") : (on ? "speaker.wave.1" : "speaker.slash")
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        button.contentTintColor = DesignValues.nsColor("text.tertiary")
        button.setAccessibilityLabel("\(trackID) \(name), \(trackID == "CC" ? (on ? "shown" : "hidden") : (on ? "audible" : "muted"))")
        button.toolTip = trackID == "CC" ? (on ? "Hide captions" : "Show captions") : (on ? "Mute preview" : "Unmute preview")
        if trackID == "FX" {
            button.setAccessibilityLabel("Edit clip motion cues")
            button.toolTip = "Add or edit clip motion cues"
        }
        if trackID == "M1" {
            button.setAccessibilityLabel("Choose background music")
            button.toolTip = "Browse background music"
        }
        needsDisplay = true
    }
    /// A collapsed lane's header shows only its id, small; its tooltip names it (issue #136).
    private var isSliver: Bool { bounds.height > 0 && bounds.height <= 10 }
    override func setFrameSize(_ newSize: NSSize) {
        let sliver = isSliver
        super.setFrameSize(newSize)
        if sliver != isSliver { needsDisplay = true }
    }
    /// A collapsed lane keeps its header button (Edit clip motion cues, Choose background music): a main action stays findable.
    private var showsButton: Bool { ["A1", "CC", "FX", "M1"].contains(trackID) }
    private static let sliverFont = NSFont.monospacedSystemFont(ofSize: 8, weight: .semibold)
    override func layout() {
        super.layout()
        button.frame = NSRect(x: bounds.width - 24, y: (bounds.height - 22) / 2, width: 22, height: 22)
        button.isHidden = !showsButton
    }
    override func draw(_ dirtyRect: NSRect) {
        DesignValues.nsColor("bg.window").setFill(); bounds.fill()
        if isSliver {
            TimelineLane.draw(trackID, font: Self.sliverFont, color: DesignValues.nsColor("text.tertiary"), x: 10, baseline: bounds.midY + Self.sliverFont.xHeight / 2)
            return
        }
        let font = Self.idFont
        TimelineLane.draw(trackID, font: font, color: DesignValues.nsColor("text.secondary"), x: 10, baseline: bounds.midY + font.xHeight / 2)
        if bounds.width >= 100 {
            let nameFont = Self.nameFont, x: CGFloat = trackID == "CC" ? 29 : 34
            // Long lane names ("Zoom, looks & speed") end in an ellipsis before the button; VoiceOver reads the whole name.
            let fitted = Self.fitted(name, font: nameFont, width: bounds.width - x - (button.isHidden ? 6 : 28))
            TimelineLane.draw(fitted, font: nameFont, color: DesignValues.nsColor("text.tertiary"), x: x, baseline: bounds.midY + nameFont.xHeight / 2)
        }
    }
    private static func fitted(_ text: String, font: NSFont, width: CGFloat) -> String {
        func fits(_ value: String) -> Bool { (value as NSString).size(withAttributes: [.font: font]).width <= width }
        guard !fits(text) else { return text }
        var value = text
        while !value.isEmpty && !fits(value + "…") { value.removeLast() }
        return value.trimmingCharacters(in: .whitespaces) + "…"
    }
    override func isAccessibilityElement() -> Bool { trackID == "V1" }
    override func accessibilityLabel() -> String? { "\(trackID) \(name)" }
    override func accessibilityValue() -> Any? { nil }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
}

/// A four-point overlay thumb. Its full eight-point strip takes drags; VoiceOver adjusts
/// it in pages. No view grows with the take's duration.
@MainActor final class TimelineScroller: NSControl {
    var vertical = false
    var changed: ((Double) -> Void)?
    private(set) var portion = 1.0
    private(set) var fraction = 0.0
    private var dragOffset = 0.0
    override var isFlipped: Bool { true }
    var thumb: NSRect {
        let length = vertical ? bounds.height : bounds.width
        let size = min(length, max(24, length * portion))
        let origin = (length - size) * fraction
        return vertical ? NSRect(x: 2, y: origin, width: 4, height: size) : NSRect(x: origin, y: 2, width: size, height: 4)
    }
    func update(portion: Double, fraction: Double) {
        self.portion = portion.clamped(to: 0...1); self.fraction = fraction.clamped(to: 0...1)
        isHidden = portion >= 0.999; needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        DesignValues.nsColor("timeline.scroller").setFill()
        NSBezierPath(roundedRect: thumb, xRadius: 2, yRadius: 2).fill()
    }
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let coordinate = vertical ? p.y : p.x
        dragOffset = thumb.contains(p) ? coordinate - (vertical ? thumb.minY : thumb.minX) : (vertical ? thumb.height : thumb.width) / 2
        move(event)
    }
    override func mouseDragged(with event: NSEvent) { move(event) }
    private func move(_ event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let length = vertical ? bounds.height - thumb.height : bounds.width - thumb.width
        changed?(((vertical ? p.y : p.x) - dragOffset) / max(1, length))
    }
    override func isAccessibilityElement() -> Bool { !isHidden }
    override func accessibilityRole() -> NSAccessibility.Role? { .scrollBar }
    override func accessibilityLabel() -> String? { vertical ? "Timeline tracks" : "Timeline scroll" }
    override func accessibilityValue() -> Any? { NSNumber(value: fraction) }
    override func accessibilityMinValue() -> Any? { 0 }
    override func accessibilityMaxValue() -> Any? { 1 }
    override func accessibilityPerformIncrement() -> Bool { changed?(min(1, fraction + max(0.05, portion))); return true }
    override func accessibilityPerformDecrement() -> Bool { changed?(max(0, fraction - max(0.05, portion))); return true }
}

/// V1's linked pieces. Decode results only invalidate V1; playback moves the overlay.
@MainActor final class VideoLane: TimelineLane {
    struct State: Equatable {
        var viewport = TimelineViewport(axis: .edited, ptPerSecond: 20, origin: -1, width: 944)
        var pieces = TimelinePieces([])
        var inOut: ClosedRange<Double>?
        var clip: ClosedRange<Double>?
        var takeLength = 0.0
        var showsSurroundingContext = true
        var partMarkers: [StoryTimelineLayout.Marker] = []
        var storySource: StoryTimelineLayout?
        var recordings: [ProjectClock.Region] = []
        var recordingGaps: [Range<Double>] = []
        var recordingRate = 48_000.0
    }
    var state = State() { didSet { if state != oldValue { invalidate() } } }
    var mediaName = "" { didSet { if mediaName != oldValue { invalidate() } } }
    private(set) var cache: FilmstripCache?
    private var source: FilmstripSource?
    private var images: [Int64: CGImage] = [:]
    private var generation = 0
    private var requested: [Int64] = []
    private var requestedTolerance: Int64?
    private let cacheFactory: @MainActor (FilmstripSource) -> FilmstripCache
    init(frame: NSRect = .zero, cacheFactory: @escaping @MainActor (FilmstripSource) -> FilmstripCache = { FilmstripCache(source: $0) }) {
        self.cacheFactory = cacheFactory
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { nil }
    private var requestTask: Task<Void, Never>?
    #if DEBUG
    var everyFrame: CGImage? { didSet { invalidate() } }
    #endif
    private(set) var names = 0
    private(set) var tiles = 0
    private(set) var seams: [CGFloat] = []
    /// Where the last draw put the part titles' backings.
    private(set) var dimmed = 0
    private func x(_ time: Double) -> CGFloat { headerWidth + state.viewport.x(time) }
    func setSource(_ next: FilmstripSource?) {
        guard source != next else { return }
        cancelLoads()
        source = next; images = [:]; requested = []
        cache = next.map(cacheFactory)
        invalidate()
    }
    @discardableResult func cancelLoads() -> Task<Void, Never>? {
        generation += 1; requested = []; requestedTolerance = nil
        requestTask?.cancel(); requestTask = nil
        return cache.map { cache in Task { await cache.cancelAll() } }
    }
    private struct Span { let axis: Range<Double>; let source: Range<Double>; var opacity = 1.0; var coalesced = false }
    private func spans() -> [Span] {
        let axis = state.viewport.axis, visible = state.viewport.visible
        var result: [Span] = []
        for index in state.pieces.indices(overlapping: visible.lowerBound..<visible.upperBound, on: axis) {
            let piece = state.pieces.pieces(on: axis)[index]
            let range = axis == .edited ? piece.edited : piece.source
            if axis == .source, let io = state.inOut {
                let lower = max(range.lowerBound, io.lowerBound), upper = min(range.upperBound, io.upperBound)
                let offset = state.storySource?.offset(at: lower + 1e-9) ?? 0
                if upper > lower { result.append(Span(axis: lower..<upper, source: (lower + offset)..<(upper + offset))) }
            } else { result.append(Span(axis: range, source: piece.source)) }
        }
        // At a fitted hour a kept piece can be narrower than one point. Share a visual
        // box across those neighbours, as A1 does; otherwise subtracting a seam hides V1.
        var grouped: [Span] = []
        for var span in result {
            let narrow = (span.axis.upperBound - span.axis.lowerBound) * state.viewport.ptPerSecond < 3
            if narrow, let last = grouped.last, last.coalesced, span.source.lowerBound >= last.source.upperBound,
               state.storySource == nil,
               (span.axis.lowerBound - last.axis.upperBound) * state.viewport.ptPerSecond < 1 {
                grouped[grouped.count - 1] = Span(axis: last.axis.lowerBound..<span.axis.upperBound,
                                                source: last.source.lowerBound..<span.source.upperBound, coalesced: true)
            } else { span.coalesced = narrow; grouped.append(span) }
        }
        result = grouped
        if axis == .source, let io = state.inOut {
            if state.showsSurroundingContext, io.lowerBound > 0 { result.append(Span(axis: 0..<io.lowerBound, source: 0..<io.lowerBound, opacity: 0.32)) }
            if state.showsSurroundingContext, io.upperBound < state.takeLength { result.append(Span(axis: io.upperBound..<state.takeLength, source: io.upperBound..<state.takeLength, opacity: 0.32)) }
            if let clip = state.clip {
                if io.lowerBound < clip.lowerBound { result.append(Span(axis: io.lowerBound..<clip.lowerBound, source: io.lowerBound..<clip.lowerBound)) }
                if io.upperBound > clip.upperBound { result.append(Span(axis: clip.upperBound..<io.upperBound, source: clip.upperBound..<io.upperBound)) }
            }
        }
        return result
    }
    private struct Tile { let rect: CGRect; let frame: Int64 }
    private func tileLayout(_ span: Span, rect: CGRect) -> [Tile] {
        guard rect.width >= 3 else { return [] }
        // The empty name band stays on narrow pieces too (f1 / zoom-timeline), so
        // the filmstrip keeps one height across a cut; only the text needs 60 pt.
        let top = 11.0
        let height = max(1, rect.height - top - 1)
        let width = height * 16 / 9
        let lower = max(rect.minX + 1, headerWidth), upper = min(rect.maxX - 1, bounds.width)
        guard upper > lower else { return [] }
        let first = floor((lower - rect.minX) / width)
        let cell = TimelineFilmstrip.cellFrames(tileWidth: width, ptPerSecond: state.viewport.ptPerSecond)
        var result: [Tile] = []
        var left = rect.minX + first * width
        while left < upper {
            let middle = state.viewport.time(atX: left + width / 2 - headerWidth)
            let scale = (span.source.upperBound - span.source.lowerBound) / max(1e-9, span.axis.upperBound - span.axis.lowerBound)
            var time = span.source.lowerBound + (middle - span.axis.lowerBound) * scale
            if state.viewport.axis == .edited, span.coalesced {
                let axisTime = middle.clamped(to: span.axis.lowerBound...max(span.axis.lowerBound, span.axis.upperBound - 1e-7))
                if let index = state.pieces.indices(overlapping: axisTime..<(axisTime + 1e-7), on: .edited).first {
                    let piece = state.pieces.pieces[index]
                    let fraction = (axisTime - piece.edited.lowerBound) / max(1e-9, (piece.edited.upperBound - piece.edited.lowerBound))
                    time = piece.source.lowerBound + fraction * (piece.source.upperBound - piece.source.lowerBound)
                }
            }
            let safe = time.clamped(to: span.source.lowerBound...max(span.source.lowerBound, span.source.upperBound - 1.0 / 30))
            result.append(Tile(rect: CGRect(x: left, y: 1 + top, width: width, height: height), frame: TimelineFilmstrip.frame(at: safe, cellFrames: cell)))
            left += width
        }
        return result
    }
    private func rect(_ span: Span) -> CGRect {
        let width = x(span.axis.upperBound) - x(span.axis.lowerBound)
        return CGRect(x: x(span.axis.lowerBound), y: 1, width: max(0, width - (width >= 3 ? 1 : 0)), height: max(0, bounds.height - 2))
    }
    func requestFrames() {
        guard let cache else { return }
        let frames = spans().flatMap { tileLayout($0, rect: rect($0)) }.map(\.frame)
        var seen = Set<Int64>()
        let wanted = frames.filter { seen.insert($0).inserted }
        let tolerance = max(0.1, Double(TimelineFilmstrip.cellFrames(tileWidth: 40, ptPerSecond: state.viewport.ptPerSecond)) / 60)
        let toleranceClass = FilmstripFrameKey(0, tolerance: tolerance).toleranceTicks
        guard wanted != requested || toleranceClass != requestedTolerance else { return }
        // Frames still shown stay until a decode at the new tolerance replaces them, also across a step to a looser
        // tolerance (zooming out). A step to a tighter one drops them: a looser frame never stands in at a closer zoom.
        let keeps = requestedTolerance.map { toleranceClass >= $0 } ?? false
        images = keeps ? images.filter { seen.contains($0.key) } : [:]
        requested = wanted; requestedTolerance = toleranceClass; generation += 1
        let generation = generation, source = source
        requestTask?.cancel()
        requestTask = Task { [weak self] in
            await cache.want(wanted, tolerance: tolerance, generation: generation) { [weak self] frame, image in
                guard let self, self.generation == generation, self.source == source, self.requested.contains(frame) else { return }
                self.images[frame] = image; self.invalidate()
            }
        }
    }
    override func drawLane(in context: CGContext) {
        names = 0; tiles = 0; dimmed = 0; seams = []
        let lane = CGRect(x: headerWidth, y: 0, width: max(0, bounds.width - headerWidth), height: bounds.height)
        context.setFillColor(DesignValues.nsColor("timeline.lane").cgColor); context.fill(lane)
        context.saveGState(); context.clip(to: lane)
        let boxes = CGMutablePath(), borders = CGMutablePath()
        for span in spans() {
            let rect = rect(span)
            guard rect.maxX > headerWidth, rect.minX < bounds.width, rect.width > 0 else { continue }
            let path = CGPath(roundedRect: rect, cornerWidth: 2, cornerHeight: 2, transform: nil)
            if span.opacity == 1 { boxes.addPath(path); borders.addRoundedRect(in: rect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 2, cornerHeight: 2) }
        }
        context.setFillColor(DesignValues.nsColor("timeline.videoPiece").cgColor); context.addPath(boxes); context.fillPath()
        for span in spans() {
            let rect = rect(span)
            guard rect.maxX > headerWidth, rect.minX < bounds.width, rect.width >= 3 else { continue }
            context.saveGState()
            if span.opacity < 1 {
                dimmed += 1
                context.setAlpha(span.opacity)
                context.beginTransparencyLayer(auxiliaryInfo: nil)
                context.setFillColor(DesignValues.nsColor("timeline.videoPiece").cgColor)
                context.addPath(CGPath(roundedRect: rect, cornerWidth: 2, cornerHeight: 2, transform: nil))
                context.fillPath()
            }
            context.saveGState()
            context.clip(to: rect.insetBy(dx: 1, dy: 1))
            if state.partMarkers.isEmpty, !span.coalesced, rect.width >= 60 {
                names += 1
                Self.draw(mediaName, font: .systemFont(ofSize: 9), color: DesignValues.nsColor("text.tertiary"), x: rect.minX + 4, baseline: 10)
            }
            for tile in tileLayout(span, rect: rect) {
                var image = images[tile.frame]
                #if DEBUG
                image = everyFrame ?? image
                #endif
                if let image {
                    // CGContext images are bottom-up in a flipped AppKit lane.
                    context.saveGState()
                    context.translateBy(x: tile.rect.minX, y: tile.rect.maxY)
                    context.scaleBy(x: 1, y: -1)
                    context.clip(to: CGRect(origin: .zero, size: tile.rect.size))
                    let scale = max(tile.rect.width / CGFloat(image.width), tile.rect.height / CGFloat(image.height))
                    let width: CGFloat = CGFloat(image.width) * scale
                    let height: CGFloat = CGFloat(image.height) * scale
                    let imageRect = CGRect(x: (tile.rect.width - width) / 2, y: (tile.rect.height - height) / 2, width: width, height: height)
                    context.draw(image, in: imageRect)
                    context.restoreGState()
                    tiles += 1
                }
            }
            context.restoreGState()
            if span.opacity < 1 {
                context.setStrokeColor(DesignValues.nsColor("timeline.piece").cgColor)
                context.setLineWidth(1)
                context.addPath(CGPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 2, cornerHeight: 2, transform: nil))
                context.strokePath()
                context.endTransparencyLayer()
            }
            context.restoreGState()
        }
        context.setStrokeColor(DesignValues.nsColor("timeline.piece").cgColor); context.setLineWidth(1); context.addPath(borders); context.strokePath()
        if state.viewport.axis == .edited {
            // Over the thumbnails, as on A1 (G7, G18).
            let edited = TimelineAudioLane.editedSeams(state.pieces, viewport: state.viewport, header: headerWidth, cuts: marks.cuts)
            seams = TimelineAudioLane.drawEditedSeams(edited, height: bounds.height, in: context)
        }
        drawStoryParts(state.partMarkers, viewport: state.viewport, context: context, tint: true)
        drawRecordingGaps(state.recordingGaps, viewport: state.viewport, context: context)
        context.restoreGState()
    }

    /// The part titles over the transition ramps, so a dissolve, dip or slide never crosses "3 · 0:30" (K1).
    override func drawOverMarks(in context: CGContext) {
        context.saveGState()
        context.clip(to: NSRect(x: headerWidth, y: 0, width: max(0, bounds.width - headerWidth), height: bounds.height))
        drawPartTitles(state.partMarkers, viewport: state.viewport)
        context.restoreGState()
    }
}

/// CC uses the actual caption layout pages, and stays empty until the first preview load.
@MainActor final class CaptionLane: TimelineLane {
    struct State: Equatable {
        var viewport = TimelineViewport(axis: .edited, ptPerSecond: 20, origin: -1, width: 944)
        var cues: [TimelineCue] = []
        var inOut: ClosedRange<Double>?
    }
    var state = State() { didSet { if state != oldValue { fits = [:]; invalidate() } } }
    private var fits: [Int: TimelineCueText.Fit] = [:]
    private(set) var textBlocks: [CGFloat] = []
    private(set) var ellipses = 0
    private(set) var blocks: [CGRect] = []
    private func x(_ time: Double) -> CGFloat { headerWidth + state.viewport.x(time) }
    override func drawLane(in context: CGContext) {
        textBlocks = []; ellipses = 0; blocks = []
        let lane = CGRect(x: headerWidth, y: 0, width: max(0, bounds.width - headerWidth), height: bounds.height)
        context.setFillColor(DesignValues.nsColor("timeline.lane").cgColor); context.fill(lane)
        context.saveGState(); context.clip(to: lane)
        let visible = state.viewport.visible
        let font = NSFont.systemFont(ofSize: 11)
        for index in TimelineCaptions.indices(of: state.cues, overlapping: visible.lowerBound..<visible.upperBound) {
            let cue = state.cues[index]
            let width = max(0, x(cue.range.upperBound) - x(cue.range.lowerBound) - 1)
            let height = min(20, max(0, bounds.height))
            let rect = CGRect(x: x(cue.range.lowerBound), y: (bounds.height - height) / 2, width: width, height: height)
            blocks.append(rect)
            let path = CGPath(roundedRect: rect, cornerWidth: 2, cornerHeight: 2, transform: nil)
            context.setFillColor(DesignValues.nsColor("timeline.cue").cgColor); context.addPath(path); context.fillPath()
            context.saveGState(); context.addPath(path); context.clip()
            if width >= 24 {
                let fit = fits[index] ?? TimelineCueText.fit(cue.text, width: width, ellipsisWidth: Self.width("…", font: font), measure: { Self.width($0, font: font) })
                if let fit {
                    fits[index] = fit; textBlocks.append(width)
                    let baseline = rect.midY + font.xHeight / 2
                    Self.draw(fit.text, font: font, color: DesignValues.nsColor("timeline.cueText"), x: rect.minX + 4, baseline: baseline)
                    if fit.ellipsis {
                        ellipses += 1
                        Self.draw("…", font: font, color: DesignValues.nsColor("text.disabled"), x: rect.minX + 5 + Self.width(fit.text, font: font), baseline: baseline)
                    }
                }
            }
            for cut in cue.cuts {
                context.setFillColor(DesignValues.nsColor("timeline.lane").withAlphaComponent(0.42).cgColor)
                context.fill(CGRect(x: x(cut.lowerBound), y: rect.minY, width: max(0, x(cut.upperBound) - x(cut.lowerBound)), height: height))
            }
            if let io = state.inOut {
                for range in [cue.range.lowerBound..<max(cue.range.lowerBound, min(cue.range.upperBound, io.lowerBound)), min(cue.range.upperBound, max(cue.range.lowerBound, io.upperBound))..<cue.range.upperBound] where !range.isEmpty {
                    context.setFillColor(DesignValues.nsColor("timeline.lane").withAlphaComponent(0.68).cgColor)
                    context.fill(CGRect(x: x(range.lowerBound), y: rect.minY, width: x(range.upperBound) - x(range.lowerBound), height: height))
                }
            }
            context.restoreGState()
        }
        context.restoreGState()
    }
}
