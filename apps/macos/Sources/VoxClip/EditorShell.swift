import AppKit
import Observation
import SwiftUI
import VoxClipCore

// The v2 editor frame (ux/v2 notes.md §1, impl-plan V1a): an AppKit split tree under
// WorkspaceView, which keeps the sheets and the drop target. The Explorer is a plain
// split pane, not the floating sidebar; the tab row doubles as the title bar; the
// timeline is a bottom panel under the editor and right columns; a status bar spans
// the window. There is no toolbar.

/// The shell's fixed sizes, in points (notes.md §1).
enum ShellMetrics {
    /// The editor tab row and the right column's title row. The tab row is the title bar.
    static let titleRow: CGFloat = 38
    static let clipBar: CGFloat = 34
    static let statusBar: CGFloat = 24
    /// The Explorer's top band: the window buttons and the Explorer toggle; the list starts below it.
    static let explorerHeader: CGFloat = 44
    /// Title-row controls are centred on the window buttons' line, 19 pt from the top.
    static let controlCenter: CGFloat = 19
    /// Room for the window buttons at the start of the work area while the Explorer is hidden.
    static let windowButtons: CGFloat = 78
    static let iconButton: CGFloat = 24
    /// The editor and right columns keep at least this height above the timeline.
    static let topMinimum: CGFloat = 240
    /// Today's timeline strip; the timeline panel is never shorter.
    static let timelineMinimum: CGFloat = VCTokens.sizeTimelineHeight
    /// The timeline panel's floor while a change card is open; the card fits inside it (#114 W4).
    static let timelineWithCard: CGFloat = 230
    static let clipStrip: CGFloat = 40
}

/// L1 shell regions for layout evidence (DebugShell), in window points from the top left.
enum ShellRegion: String, CaseIterable, Codable, Sendable {
    case explorer, projectsRail, tabBar, clipBar, chat, rightTitle, viewer, panelHeader, panelBody, transcript, clipStrip, timeline, statusBar

    @MainActor var reference: CGRect { reference(in: CGSize(width: 1280, height: 800)) ?? .zero }

    @MainActor func reference(in size: CGSize) -> CGRect? {
        let width = Double(size.width), height = Double(size.height)
        let titleRow = Double(ShellMetrics.titleRow), clipBar = Double(ShellMetrics.clipBar), statusBar = Double(ShellMetrics.statusBar)
        let workHeight = height - statusBar
        let compact = width < WorkspaceLayout.chatWideBreakpoint
        let explorer = compact ? 0 : Double(VCTokens.sizeSidebarIdeal)
        let rail = compact ? WorkspaceLayout.projectsRailWidth : 0
        let navigation = explorer + rail
        let right = width >= WorkspaceShell.rightCollapseWidth ? (compact ? 360.0 : 380.0) : 0
        let timeline = WorkspaceLayout.defaultTimelineHeight(workHeight: workHeight, rightWidth: right)
        let strip = Double(ShellMetrics.clipStrip)
        let top = workHeight - timeline - strip
        let chat = width - navigation - right
        let viewer = Double(PanelHost.viewerHeight(width: CGFloat(right), height: CGFloat(top - titleRow)))
        let header = Double(PanelHost.headerHeight)
        switch self {
        case .explorer: return explorer > 0 ? CGRect(x: 0, y: 0, width: explorer, height: workHeight) : nil
        case .projectsRail: return rail > 0 ? CGRect(x: 0, y: 0, width: rail, height: workHeight) : nil
        case .tabBar: return CGRect(x: navigation, y: 0, width: chat, height: titleRow)
        case .clipBar: return CGRect(x: navigation, y: titleRow, width: chat, height: clipBar)
        case .chat: return CGRect(x: navigation, y: titleRow + clipBar, width: chat, height: top - titleRow - clipBar)
        case .rightTitle: return right > 0 ? CGRect(x: width - right, y: 0, width: right, height: titleRow) : nil
        case .viewer: return right > 0 ? CGRect(x: width - right, y: titleRow, width: right, height: viewer) : nil
        case .panelHeader: return right > 0 ? CGRect(x: width - right, y: titleRow + viewer, width: right, height: header) : nil
        case .panelBody, .transcript: return right > 0 ? CGRect(x: width - right, y: titleRow + viewer + header, width: right, height: top - titleRow - viewer - header) : nil
        case .clipStrip: return CGRect(x: navigation, y: top, width: width - navigation, height: strip)
        case .timeline: return CGRect(x: navigation, y: top + strip, width: width - navigation, height: timeline)
        case .statusBar: return CGRect(x: 0, y: workHeight, width: width, height: statusBar)
        }
    }
}

/// Hosts SwiftUI in the shell (impl-plan §4). Environment values do not cross hosting
/// boundaries, so every root gets the app and the scene accent here; the titlebar never
/// insets the content, and SwiftUI manages no toolbar or title from inside the shell.
@MainActor enum ShellHost {
    static func controller<Content: View>(_ content: Content, app: AppModel, sizing: NSHostingSizingOptions = []) -> NSViewController {
        let host = NSHostingController(rootView: content.environment(app).sceneAccent())
        host.safeAreaRegions = []
        host.sizingOptions = sizing
        host.sceneBridgingOptions = []
        return host
    }
}

/// Runs `render` now and again whenever an observable value it read changes, until cancelled.
@MainActor final class ShellObservation {
    private let render: () -> Void
    private var cancelled = false
    init(_ render: @escaping () -> Void) {
        self.render = render
        track()
    }
    func cancel() { cancelled = true }
    private func track() {
        guard !cancelled else { return }
        withObservationTracking { render() } onChange: { [weak self] in
            Task { @MainActor in self?.track() }
        }
    }
}

extension NSView {
    /// Makes this view a named VoiceOver group around its subviews (impl-plan V1b:
    /// "Explorer", "Editor", "Viewer and panel", "Timeline", "Status").
    func shellGroup(_ label: String) {
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(label)
    }
}

// MARK: - Views

/// Fixed-height rows at the top and bottom, and one view that fills the rest. A row lent to
/// another view (the right column shown over the editor) is left alone until it is back.
@MainActor final class ShellStackView: NSView {
    private var top: [(view: NSView, height: CGFloat)] = []
    private var bottom: [(view: NSView, height: CGFloat)] = []
    private var fillView: NSView?
    private let fill: String?
    var commandOverlay: NSView? { didSet { oldValue?.removeFromSuperview(); if let commandOverlay { addSubview(commandOverlay) }; needsLayout = true } }
    init(fill: String? = nil) {
        self.fill = fill
        super.init(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    func set(top: [(view: NSView, height: CGFloat)], fill: NSView, bottom: [(view: NSView, height: CGFloat)] = []) {
        for view in [self.top.map(\.view), [fillView].compactMap { $0 }, self.bottom.map(\.view)].joined() where view.superview === self { view.removeFromSuperview() }
        self.top = top; self.bottom = bottom; fillView = fill
        for view in top.map(\.view) + [fill] + bottom.map(\.view) { addSubview(view) }
        needsLayout = true
    }
    func setTopHeight(_ height: CGFloat, for view: NSView) {
        guard let index = top.firstIndex(where: { $0.view === view }), top[index].height != height else { return }
        top[index].height = height
        view.isHidden = height == 0
        needsLayout = true
    }

    func setBottom(_ view: NSView, height: CGFloat) {
        guard bottom.first?.view !== view || bottom.first?.height != height else { return }
        bottom = height > 0 ? [(view, height)] : []
        if height > 0 { reclaim(view) }
        needsLayout = true
    }
    override func layout() {
        super.layout()
        if let overlay = commandOverlay {
            let width = min(520, max(0, bounds.width - 16))
            overlay.frame = NSRect(x: max(8, bounds.width - width - 8), y: ShellMetrics.titleRow, width: width, height: min(350, max(0, bounds.height - ShellMetrics.titleRow - 32)))
        }
        var y: CGFloat = 0
        for row in top {
            if row.view.superview === self { row.view.frame = NSRect(x: 0, y: y, width: bounds.width, height: row.height) }
            y += row.height
        }
        var end = bounds.height
        for row in bottom.reversed() {
            end -= row.height
            if row.view.superview === self { row.view.frame = NSRect(x: 0, y: end, width: bounds.width, height: row.height) }
        }
        if let fillView, fillView.superview === self { fillView.frame = NSRect(x: 0, y: y, width: bounds.width, height: max(0, end - y)) }
    }
    /// Takes back the view it lent, moving it straight here so it never leaves the window.
    func reclaim(_ view: NSView) {
        guard view.superview !== self else { return }
        addSubview(view)
        needsLayout = true
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let fill else { return }
        DesignValues.nsColor(fill).setFill()
        bounds.fill()
    }
}

/// A row of the shell: its token fill, an optional bottom hairline, and controls at its
/// start and end, centred on the window buttons' line. A title row also moves the window
/// on a drag of its empty space and runs the system double-click action; its controls
/// get their own clicks. A hidden control takes no room.
@MainActor final class ShellBand: NSView {
    private let fill: String
    private let bottomLine: Bool
    let movesWindow: Bool
    var leadingInset: CGFloat = 0 { didSet { needsLayout = true } }
    var trailingInset: CGFloat = 8 { didSet { needsLayout = true } }
    var spacing: CGFloat = 4 { didSet { needsLayout = true } }
    /// The leading control that takes the room left before the trailing ones (the tabs).
    var fillsLeading: NSView? { didSet { needsLayout = true } }
    private(set) var leading: [NSView] = []
    private(set) var trailing: [NSView] = []
    init(fill: String, bottomLine: Bool, movesWindow: Bool, region: String) {
        self.fill = fill; self.bottomLine = bottomLine; self.movesWindow = movesWindow
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: ShellMetrics.titleRow))
        identifier = NSUserInterfaceItemIdentifier("voxclip.shell.\(region)")
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { movesWindow }

    /// Places `leading` from the start and `trailing` at the end. A view placed in another
    /// band moves here.
    func set(leading: [NSView], trailing: [NSView]) {
        for view in self.leading + self.trailing where view.superview === self && !(leading + trailing).contains(view) { view.removeFromSuperview() }
        self.leading = leading; self.trailing = trailing
        for view in leading + trailing where view.superview !== self { addSubview(view) }
        needsLayout = true
    }
    override func layout() {
        super.layout()
        let center = min(ShellMetrics.controlCenter, bounds.height / 2)
        var end = bounds.width - trailingInset
        for view in trailing.reversed() where view.superview === self && !view.isHidden {
            let size = Self.size(of: view)
            end -= size.width
            view.frame = NSRect(x: end, y: (center - size.height / 2).rounded(), width: size.width, height: size.height)
            end -= spacing
        }
        var x = leadingInset
        for view in leading where view.superview === self && !view.isHidden {
            var size = Self.size(of: view)
            if view === fillsLeading { size.width = max(0, end - x) }
            view.frame = NSRect(x: x, y: (center - size.height / 2).rounded(), width: size.width, height: size.height)
            x += size.width + spacing
        }
    }
    private static func size(of view: NSView) -> NSSize {
        let intrinsic = view.intrinsicContentSize
        let fitting = view.fittingSize
        return NSSize(width: intrinsic.width == NSView.noIntrinsicMetric ? fitting.width : intrinsic.width,
                      height: intrinsic.height == NSView.noIntrinsicMetric ? fitting.height : intrinsic.height)
    }
    override func draw(_ dirtyRect: NSRect) {
        DesignValues.nsColor(fill).setFill()
        bounds.fill()
        guard bottomLine else { return }
        DesignValues.nsColor("line.default").setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }
    override func mouseDown(with event: NSEvent) {
        guard movesWindow, let window else { super.mouseDown(with: event); return }
        if event.clickCount == 2 { Self.titleBarDoubleClick(window) } else { window.performDrag(with: event) }
    }
    /// The system's title-bar double-click action (Desktop & Dock settings). Fill has no
    /// public API, so it zooms like Zoom.
    static func titleBarDoubleClick(_ window: NSWindow) {
        let defaults = UserDefaults.standard
        let action = defaults.string(forKey: "AppleActionOnDoubleClick") ?? (defaults.bool(forKey: "AppleMiniaturizeOnDoubleClick") ? "Minimize" : "Maximize")
        switch action {
        case "Minimize": window.performMiniaturize(nil)
        case "None": break
        default: window.performZoom(nil)
        }
    }
}

/// A borderless 24 × 24 symbol button in a title row (notes.md `.icb`): text.tertiary.
@MainActor final class ShellIconButton: NSButton {
    init(symbol: String, size: CGFloat = 15, identifier: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: ShellMetrics.iconButton, height: ShellMetrics.iconButton))
        self.identifier = NSUserInterfaceItemIdentifier(identifier)
        isBordered = false
        setButtonType(.momentaryPushIn)
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        contentTintColor = DesignValues.nsColor("text.tertiary")
        title = ""
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: size, weight: .regular))
    }
    required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: NSSize { NSSize(width: ShellMetrics.iconButton, height: ShellMetrics.iconButton) }
    /// The accessible name, and the tooltip with its shortcut.
    func describe(_ name: String, shortcut: String? = nil) {
        setAccessibilityLabel(name)
        toolTip = shortcut.map { "\(name) (\($0))" } ?? name
    }
}

/// Export in the right title row (notes.md `.btn`): a neutral bordered button, bg.muted
/// with a line.edge outline, 24 high, radius 6, a 13 pt medium label. Not the orange tint
/// and not the system accent (impl-plan item 10). It reads "Export"; its accessible name
/// and tooltip carry the scope's full title.
@MainActor final class ShellExportButton: NSButton {
    static func colors(for appearance: NSAppearance) -> (fill: NSColor, pressed: NSColor, outline: NSColor, label: NSColor) {
        var resolved = (fill: NSColor.clear, pressed: NSColor.clear, outline: NSColor.clear, label: NSColor.clear)
        appearance.performAsCurrentDrawingAppearance {
            resolved = (DesignValues.nsColor("bg.muted").usingColorSpace(.sRGB) ?? .clear,
                        DesignValues.nsColor("bg.selectedRow").usingColorSpace(.sRGB) ?? .clear,
                        DesignValues.nsColor("line.edge").usingColorSpace(.sRGB) ?? .clear,
                        DesignValues.nsColor("text.primary").usingColorSpace(.sRGB) ?? .clear)
        }
        return resolved
    }
    /// "Export Video…" or "Export Clip…" (design §3.5).
    var exportTitle = "Export Video…"
    var handler: () -> Void = {}
    override var isEnabled: Bool { didSet { updateLabel() } }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 86, height: 24))
        identifier = NSUserInterfaceItemIdentifier("voxclip.shell.export")
        isBordered = false
        setButtonType(.momentaryPushIn)
        imagePosition = .imageLeading
        imageHugsTitle = true
        image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        target = self
        action = #selector(invoke)
        updateLabel()
    }
    required init?(coder: NSCoder) { nil }
    @objc private func invoke() { handler() }
    private func updateLabel() {
        let color = DesignValues.nsColor(isEnabled ? "text.primary" : "text.disabled")
        contentTintColor = color
        let label = exportTitle.hasPrefix("Keep All and Export") ? exportTitle : "Export"
        attributedTitle = NSAttributedString(string: label, attributes: [.font: VCType.body.nsFont(.medium), .foregroundColor: color])
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }
    override var intrinsicContentSize: NSSize {
        let padded: CGFloat = super.intrinsicContentSize.width + 20
        return NSSize(width: padded.rounded(.up), height: 24)
    }
    private var outline: NSBezierPath { NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6) }
    override func draw(_ dirtyRect: NSRect) {
        let path = outline
        DesignValues.nsColor(isHighlighted ? "bg.selectedRow" : "bg.muted").setFill()
        path.fill()
        DesignValues.nsColor("line.edge").setStroke()
        path.lineWidth = 1
        path.stroke()
        super.draw(dirtyRect)
    }
    override func drawFocusRingMask() { outline.fill() }
    override var focusRingMaskBounds: NSRect { bounds }
}

/// The Home title row's project search (it was the toolbar's search field).
@MainActor final class HomeSearchField: NSSearchField {
    override var intrinsicContentSize: NSSize { NSSize(width: 240, height: super.intrinsicContentSize.height) }
}

// MARK: - Splits

/// A split of the shell: 1 pt token hairlines, and a report when the user drags a
/// divider. NSSplitView gets mouseDown only on (or beside) a divider, because its panes
/// cover the rest, and `super.mouseDown` returns when the drag ends; window resizes,
/// toggles and collapses never come through here, so they never store a size.
@MainActor final class ShellSplitView: NSSplitView {
    var dividerToken = "line.default"
    var onDividerDrag: (() -> Void)?
    /// Runs with `true` before a divider drag starts and with `false` once it ends, whether
    /// or not it moved anything.
    var aroundDividerDrag: ((Bool) -> Void)?
    /// A divider is being dragged: the shell places no divider until the drag ends.
    private(set) var isDragging = false
    #if DEBUG
    var dividerMouseDowns = 0
    #endif
    override var dividerColor: NSColor { DesignValues.nsColor(dividerToken) }
    override func mouseDown(with event: NSEvent) {
        #if DEBUG
        dividerMouseDowns += 1
        #endif
        let before = arrangedSubviews.map(\.frame.size)
        aroundDividerDrag?(true)
        isDragging = true
        super.mouseDown(with: event)
        isDragging = false
        aroundDividerDrag?(false)
        guard arrangedSubviews.map(\.frame.size) != before else { return }
        onDividerDrag?()
    }
}

/// A split view controller around a ShellSplitView that reports every resize, so a
/// collapse by dragging reaches the layout.
@MainActor class ShellSplitController: NSSplitViewController {
    let divider = ShellSplitView()
    var onResize: (() -> Void)?
    init(vertical: Bool, identifier: String, dividerToken: String = "line.default") {
        super.init(nibName: nil, bundle: nil)
        divider.isVertical = vertical
        divider.dividerStyle = .thin
        divider.dividerToken = dividerToken
        divider.identifier = NSUserInterfaceItemIdentifier(identifier)
        splitView = divider
        NotificationCenter.default.addObserver(self, selector: #selector(splitDidResize(_:)), name: NSSplitView.didResizeSubviewsNotification, object: divider)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func splitDidResize(_ notification: Notification) { onResize?() }

    /// A divider that cannot be dragged now: a pane collapsed because the window is too
    /// narrow for it shows over the editor on request instead (impl-plan §3.5).
    var dividerLocked: ((Int) -> Bool)?
    override func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect, forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
        if dividerLocked?(dividerIndex) == true { return .zero }
        return super.splitView(splitView, effectiveRect: proposedEffectiveRect, forDrawnRect: drawnRect, ofDividerAt: dividerIndex)
    }

    static func item(_ controller: NSViewController, thickness: ClosedRange<CGFloat>? = nil, holding: Float, collapses: Bool) -> NSSplitViewItem {
        let item = NSSplitViewItem(viewController: controller)
        if let thickness {
            item.minimumThickness = thickness.lowerBound
            item.maximumThickness = thickness.upperBound
        }
        item.holdingPriority = NSLayoutConstraint.Priority(holding)
        item.canCollapse = collapses
        return item
    }
    /// Collapses or expands without animation: the layout flag is the truth, and a toggle
    /// is one step, so an animation would only lag behind it.
    static func setCollapsed(_ item: NSSplitViewItem, _ collapsed: Bool) {
        if item.isCollapsed != collapsed { item.isCollapsed = collapsed }
    }
}

/// A view controller for an AppKit view built in code.
@MainActor final class ShellViewController: NSViewController {
    private let root: NSView
    init(_ root: NSView, children: [NSViewController] = []) {
        self.root = root
        super.init(nibName: nil, bundle: nil)
        for child in children { addChild(child) }
    }
    required init?(coder: NSCoder) { nil }
    override func loadView() { view = root }
}

/// The editor and right columns, and over them below 904 the right column on request
/// (impl-plan §3.5): under the tab row, at the trailing edge, `overlayWidth` wide.
@MainActor final class ShellOverlayView: NSView {
    private let base: NSView
    var overlay: NSView? {
        didSet {
            guard overlay !== oldValue else { return }
            oldValue?.removeFromSuperview()
            if let overlay { addSubview(overlay) }
            needsLayout = true
        }
    }
    var overlayWidth: CGFloat = CGFloat(VCTokens.sizeRightColumnMin) { didSet { needsLayout = true } }
    init(_ base: NSView) {
        self.base = base
        super.init(frame: base.frame)
        addSubview(base)
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        base.frame = bounds
        let width = min(overlayWidth, bounds.width)
        overlay?.frame = NSRect(x: bounds.width - width, y: ShellMetrics.titleRow, width: width, height: max(0, bounds.height - ShellMetrics.titleRow))
    }
}

/// The right column shown over the editor (impl-plan §3.5): flat, on the chrome, with a
/// 1 pt `line.strong` edge on top of its content at the leading side, the boundary a
/// pane over content needs (3:1). No shadow.
@MainActor final class ShellRightOverlay: NSView {
    private let edge = ShellRule(token: "line.strong")
    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: CGFloat(VCTokens.sizeRightColumnMin), height: 400))
        identifier = NSUserInterfaceItemIdentifier("voxclip.shell.rightOverlay")
        shellGroup("Viewer and panel")
        addSubview(edge)
    }
    /// Shows `content` under the edge. Call it once this view is in the window: a hosting
    /// view moved straight from one superview to another in the same window keeps its
    /// SwiftUI state, and its views do not disappear and appear again.
    func adopt(_ content: NSView) {
        addSubview(content)
        addSubview(edge)
        needsLayout = true
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        for view in subviews where view !== edge { view.frame = bounds }
        edge.frame = NSRect(x: 0, y: 0, width: 1, height: bounds.height)
    }
    override func draw(_ dirtyRect: NSRect) {
        DesignValues.nsColor("bg.window").setFill()
        bounds.fill()
    }
}

/// A token-coloured line, drawn above its siblings.
@MainActor final class ShellRule: NSView {
    private let token: String
    init(token: String) {
        self.token = token
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        DesignValues.nsColor(token).setFill()
        bounds.fill()
    }
}

// MARK: - The shell

/// What the AppKit tree is built from. WorkspaceView reads it, so SwiftUI updates the
/// tree when it changes; the controls inside observe the editor themselves.
struct EditorShellState: Equatable {
    var editor: ObjectIdentifier?
    var showsHome: Bool
    var explorerVisible: Bool
    var projectsRailThickness: CGFloat
    var sidebarOverlay: Bool
    var rightVisible: Bool
    var rightOverlay: Bool
    var timelineVisible: Bool
    var changeCardVisible: Bool
    var variant: WorkspaceVariant
    var canvasTab: WorkspaceCanvasTab
    var homeQuery: String
    @MainActor init(shell: WorkspaceShell) {
        variant = shell.layout.variant
        canvasTab = shell.takingRecordingNotes ? .viewer : shell.layout.canvasTab
        editor = shell.editor.map(ObjectIdentifier.init)
        showsHome = shell.showsHome
        explorerVisible = shell.layout.explorerVisible
        projectsRailThickness = shell.layout.projectsRailThickness
        sidebarOverlay = shell.sidebarOverlay
        rightVisible = shell.stageColumnShown
        rightOverlay = shell.stageOverlayShown
        timelineVisible = shell.timelineShown
        changeCardVisible = shell.editor?.agentChat.changeCard != nil
        homeQuery = shell.homeQuery
    }
}

/// WorkspaceView's content: the shell controller.
@MainActor struct EditorShellView: NSViewControllerRepresentable {
    let shell: WorkspaceShell
    let state: EditorShellState
    func makeNSViewController(context: Context) -> EditorShellController { EditorShellController(shell: shell) }
    func updateNSViewController(_ controller: EditorShellController, context: Context) { controller.apply(state) }
    static func dismantleNSViewController(_ controller: EditorShellController, coordinator: ()) { controller.tearDown() }
    func sizeThatFits(_ proposal: ProposedViewSize, nsViewController: EditorShellController, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 1280, height: proposal.height ?? 800)
    }
}

/// The root of the shell (impl-plan V1a): a vertical stack of the content split and the
/// 24 pt status bar. The content split holds the Explorer and the work area: the editor
/// column and the right column over the timeline panel, or Home.
@MainActor final class EditorShellController: NSViewController, NSSearchFieldDelegate, ShellChromeFocus {
    let shell: WorkspaceShell
    let content = ShellSplitController(vertical: true, identifier: "voxclip.shell.content")
    private let explorerHeader = ShellBand(fill: "bg.window", bottomLine: false, movesWindow: true, region: "explorerHeader")
    private(set) var explorerItem: NSSplitViewItem?
    /// What `apply` last asked of the Explorer. Only a change from it is the user's: the
    /// layout can be ahead of the pane until SwiftUI applies it.
    private var explorerShown = true
    private let workArea = ShellStackView(fill: "bg.window")
    private var workHost: ShellViewController?
    private var workController: NSViewController?
    private var projectsRail: NSView?
    private var projectsRailWidth: NSLayoutConstraint?
    private(set) var statusBar: StatusBarView?
    private var applied: EditorShellState?
    private var sizedContent = false
    /// The editor's columns and timeline, while a project shows.
    private(set) var editorWork: EditorWorkController?
    /// Home's title row and Home, while Home shows.
    private(set) var homeBand: ShellBand?
    let homeSearch = HomeSearchField()
    private(set) var commandPalette: CommandPaletteView?
    private var commandObservation: ShellObservation?
    private lazy var homeCommands = CommandPaletteLauncher(shell: shell)
    /// Shows and hides the Explorer: in its header while it shows, else at the start of the work area's title row.
    let explorerToggle = ShellIconButton(symbol: "sidebar.left", identifier: "voxclip.shell.toggleExplorer")
    /// **New** in the Projects title band (design.md §3.4): the movie picker that starts a project. ⌘O stays Open.
    let explorerNew: NSButton = {
        let button = NSButton(title: "New", image: NSImage(systemSymbolName: "plus", accessibilityDescription: nil) ?? NSImage(), target: nil, action: nil)
        button.identifier = NSUserInterfaceItemIdentifier("voxclip.explorer.new")
        button.bezelStyle = .accessoryBarAction
        button.imagePosition = .imageLeading
        button.font = .systemFont(ofSize: VCTokens.sizeShelfRowText, weight: .medium)
        button.setAccessibilityLabel("New project")
        button.toolTip = "New project from a video"
        return button
    }()

    init(shell: WorkspaceShell) {
        self.shell = shell
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }

    /// The window frame of the shell: the system frame and corner radius, no toolbar, and
    /// the content under a transparent titlebar, whose title is hidden but still set for
    /// the Window menu and VoiceOver.
    static func prepare(_ window: NSWindow) {
        window.styleMask.insert(.fullSizeContentView)
        window.toolbar = nil
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
    }

    override func loadView() {
        let root = ShellStackView(fill: "bg.window")
        root.identifier = NSUserInterfaceItemIdentifier("voxclip.shell")
        view = root
        let list = ShellHost.controller(ExplorerView(shell: shell), app: shell.app)
        let explorerView = ShellStackView(fill: "bg.window")
        explorerView.identifier = NSUserInterfaceItemIdentifier("voxclip.shell.explorer")
        explorerView.shellGroup("Explorer")
        explorerView.set(top: [(explorerHeader, ShellMetrics.explorerHeader)], fill: list.view)
        let explorer = ShellViewController(explorerView, children: [list])
        explorerView.setFrameSize(NSSize(width: shell.layout.explorerWidth, height: 776))
        let explorerItem = ShellSplitController.item(explorer, thickness: CGFloat(WorkspaceLayout.explorerRange.lowerBound)...CGFloat(WorkspaceLayout.explorerRange.upperBound), holding: 260, collapses: true)
        self.explorerItem = explorerItem
        let work = ShellViewController(workArea)
        workHost = work
        workArea.setFrameSize(NSSize(width: shell.windowWidth - shell.layout.explorerWidth, height: 776))
        content.addSplitViewItem(explorerItem)
        content.addSplitViewItem(ShellSplitController.item(work, holding: 250, collapses: false))
        content.divider.onDividerDrag = { [weak self] in self?.explorerDragged() }
        content.onResize = { [weak self] in self?.syncCollapsed() }
        // Below 1,128 a collapsed Explorer opens as the overlay, never by a drag.
        content.dividerLocked = { [weak self] _ in
            guard let self, let explorerItem = self.explorerItem else { return false }
            return explorerItem.isCollapsed && self.shell.windowWidth < self.shell.explorerCollapseWidth
        }
        addChild(content)
        // A drag of the Explorer's divider stops where the editor and the right column keep
        // their minimums (impl-plan §3.5), so it never squeezes them or passes the width rule.
        content.divider.aroundDividerDrag = { [weak self] dragging in self?.limitExplorerDrag(dragging) }
        shell.chromeFocus = self
        commandObservation = ShellObservation { [weak self] in self?.renderCommands() }
        let status = StatusBarView(shell: shell)
        status.shellGroup("Status")
        statusBar = status
        let rail = ShellHost.controller(ProjectsRail(shell: shell), app: shell.app)
        rail.view.identifier = NSUserInterfaceItemIdentifier("voxclip.shell.projectsRail")
        rail.view.isHidden = true
        projectsRail = rail.view
        addChild(rail)
        let workspace = NSView()
        for column in [rail.view, content.view] {
            column.translatesAutoresizingMaskIntoConstraints = false
            workspace.addSubview(column)
            NSLayoutConstraint.activate([
                column.topAnchor.constraint(equalTo: workspace.topAnchor),
                column.bottomAnchor.constraint(equalTo: workspace.bottomAnchor),
            ])
        }
        let railWidth = rail.view.widthAnchor.constraint(equalToConstant: 0)
        projectsRailWidth = railWidth
        NSLayoutConstraint.activate([
            railWidth,
            rail.view.leadingAnchor.constraint(equalTo: workspace.leadingAnchor),
            content.view.leadingAnchor.constraint(equalTo: rail.view.trailingAnchor),
            content.view.trailingAnchor.constraint(equalTo: workspace.trailingAnchor),
        ])
        root.set(top: [], fill: workspace, bottom: [(status, ShellMetrics.statusBar)])
        explorerHeader.trailingInset = 8
        explorerToggle.target = self
        explorerToggle.action = #selector(toggleExplorer)
        explorerNew.target = self
        explorerNew.action = #selector(newProject)
        homeSearch.placeholderString = "Search projects"
        homeSearch.controlSize = .small
        homeSearch.font = VCType.callout.nsFont()
        homeSearch.sendsSearchStringImmediately = true
        homeSearch.delegate = self
        homeSearch.target = self
        homeSearch.action = #selector(homeSearchChanged(_:))
        homeSearch.setAccessibilityIdentifier("voxclip.home.search")
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowFullScreenChanged(_:)), name: name, object: nil)
        }
    }

    /// Builds or updates the tree for `state`.
    func apply(_ state: EditorShellState) {
        loadViewIfNeeded()
        let rebuild = applied.map { $0.editor != state.editor || $0.showsHome != state.showsHome } ?? true
        applied = state
        if rebuild { buildWorkArea() }
        explorerShown = state.explorerVisible
        if let explorerItem { ShellSplitController.setCollapsed(explorerItem, !state.explorerVisible) }
        projectsRail?.isHidden = state.projectsRailThickness == 0
        projectsRailWidth?.constant = state.projectsRailThickness
        editorWork?.apply(rightVisible: state.rightVisible, timelineVisible: state.timelineVisible, rightOverlay: state.rightOverlay,
                          variant: state.variant, canvasTab: state.canvasTab, changeCardVisible: state.changeCardVisible)
        if homeSearch.stringValue != state.homeQuery { homeSearch.stringValue = state.homeQuery }
        placeChrome()
    }

    private func renderCommands() {
        _ = shell.commandPaletteRequest
        if shell.showCommandPalette, let palette = commandPalette { palette.focus(); return }
        if shell.showCommandPalette, commandPalette == nil {
            let palette = CommandPaletteView()
            commandPalette = palette
            palette.onClose = { [weak self] in
                self?.shell.showCommandPalette = false
                (self?.view as? ShellStackView)?.commandOverlay = nil
                self?.commandPalette = nil
            }
            (view as? ShellStackView)?.commandOverlay = palette
            view.layoutSubtreeIfNeeded()
            palette.open()
        } else if !shell.showCommandPalette, let palette = commandPalette { palette.close() }
    }
    func tearDown() {
        commandPalette?.close()
        commandObservation?.cancel()
        editorWork?.tearDown()
        statusBar?.tearDown()
    }
    /// The Explorer item's maximum is `explorerMaximumWidth` only while its divider is dragged,
    /// when the window's width is fixed, and the Explorer's own 320 otherwise. A maximum that
    /// followed window resizes could catch the Explorer as it comes back from a narrow window
    /// and keep it narrower than its width.
    private func limitExplorerDrag(_ dragging: Bool) {
        let limit = CGFloat(dragging ? shell.explorerMaximumWidth : WorkspaceLayout.explorerRange.upperBound)
        guard let explorerItem, explorerItem.maximumThickness != limit else { return }
        explorerItem.maximumThickness = limit
    }

    private func buildWorkArea() {
        editorWork?.tearDown()
        workController?.removeFromParent()
        editorWork = nil
        homeBand = nil
        let next: NSViewController
        if !shell.showsHome, let editor = shell.editor {
            let work = EditorWorkController(model: editor, shell: shell)
            let width = workArea.bounds.width > 0 ? workArea.bounds.width : shell.windowWidth - shell.layout.explorerWidth
            work.view.setFrameSize(NSSize(width: width, height: max(ShellMetrics.topMinimum + 100, workArea.bounds.height)))
            editorWork = work
            next = work
        } else {
            let band = ShellBand(fill: "bg.window", bottomLine: true, movesWindow: true, region: "homeTitle")
            band.trailingInset = 8
            band.set(leading: [], trailing: [homeSearch, homeCommands])
            homeBand = band
            let home = ShellHost.controller(HomeView(shell: shell), app: shell.app)
            let stack = ShellStackView(fill: "bg.surface")
            stack.set(top: [(band, ShellMetrics.titleRow)], fill: home.view)
            next = ShellViewController(stack, children: [home])
        }
        workHost?.addChild(next)
        workController = next
        workArea.set(top: [], fill: next.view)
    }

    /// The Explorer toggle sits in the Explorer's header while it shows, else at the start
    /// of the work area's title row after the window buttons; the right column's controls
    /// move into the tab row while it is hidden.
    private func placeChrome() {
        let explorerShows = applied?.explorerVisible ?? true
        let titleRow = editorWork?.tabRow ?? homeBand
        let fullScreen = view.window?.styleMask.contains(.fullScreen) == true
        // Named for what the toggle does: it hides the Explorer shown over the editor too.
        explorerToggle.describe((explorerShows || applied?.sidebarOverlay == true ? EditorIconAction.hideSidebar : .showSidebar).name, shortcut: "⌃⌘S")
        if explorerShows {
            explorerHeader.set(leading: [], trailing: [explorerNew, explorerToggle])
            titleRow?.leadingInset = 0
            editorWork?.placeTabRow(explorerToggle: nil)
            if titleRow === homeBand { homeBand?.set(leading: [], trailing: [homeSearch, homeCommands]) }
        } else {
            explorerHeader.set(leading: [], trailing: [])
            titleRow?.leadingInset = fullScreen ? 8 : ShellMetrics.windowButtons
            editorWork?.placeTabRow(explorerToggle: explorerToggle)
            if titleRow === homeBand { homeBand?.set(leading: [explorerToggle], trailing: [homeSearch, homeCommands]) }
        }
    }

    @objc private func toggleExplorer() { shell.toggleSidebar() }
    @objc private func newProject() { chooseFile(app: shell.app, moviesOnly: true) }

    /// The window buttons leave the title rows in full screen and come back after it, and
    /// neither runs `apply`.
    @objc private func windowFullScreenChanged(_ notification: Notification) {
        guard let window = view.window, (notification.object as? NSWindow) === window else { return }
        placeChrome()
    }

    /// A divider drag that collapses or opens the Explorer reaches the layout.
    private func syncCollapsed() {
        guard let explorerItem else { return }
        let shows = !explorerItem.isCollapsed
        guard shows != explorerShown else { return }
        explorerShown = shows
        if shell.layout.explorerVisible != shows { shell.layout.explorerVisible = shows }
    }
    private func explorerDragged() {
        guard let explorerItem, !explorerItem.isCollapsed else { return }
        shell.layout.rememberExplorerWidth(Double(explorerItem.viewController.view.frame.width))
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // The timeline's starting height follows the work area's (impl-plan §3.5).
        let workHeight = Double(content.view.frame.height)
        if workHeight > 0, abs(shell.layout.workHeight - workHeight) > 0.5 { shell.layout.workHeight = workHeight }
        // The first real size places the Explorer's divider at its width, after this layout pass.
        guard !sizedContent, content.divider.bounds.width > 400 else { return }
        sizedContent = true
        Task { @MainActor [weak self] in self?.placeDivider() }
    }
    private func placeDivider() {
        guard let explorerItem, !explorerItem.isCollapsed else { return }
        content.divider.setPosition(CGFloat(shell.layout.explorerWidth), ofDividerAt: 0)
    }

    /// Typing posts a text change at once and sends the action a moment later; the cancel
    /// button and Escape clear the field and send only the action.
    func controlTextDidChange(_ notification: Notification) {
        guard (notification.object as? NSSearchField) === homeSearch else { return }
        followHomeSearch()
    }
    @objc private func homeSearchChanged(_ sender: NSSearchField) { followHomeSearch() }
    private func followHomeSearch() {
        if shell.homeQuery != homeSearch.stringValue { shell.homeQuery = homeSearch.stringValue }
    }

    // MARK: F6 (ShellChromeFocus)

    func paneHoldingFocus() -> EditorPane? {
        guard let responder = view.window?.firstResponder as? NSView else { return nil }
        if responder is TranscriptNSTextView { return .transcript }
        if let statusBar, responder.isDescendant(of: statusBar) { return .status }
        if let projectsRail, responder.isDescendant(of: projectsRail) { return .sidebar }
        if let clipStrip = editorWork?.clipStrip, responder.isDescendant(of: clipStrip) { return .clipStrip }
        if let work = editorWork, responder.isDescendant(of: work.canvasSwitcher) { return .canvas }
        if let work = editorWork, responder.isDescendant(of: work.tabRow) || responder.isDescendant(of: work.clipBar) { return .tabs }
        return nil
    }
    /// The tab and clip-bar rows take focus at the active tab (impl-plan V3a); the
    /// transcript is found in this window's tree; the status bar takes it itself.
    @discardableResult func focus(_ pane: EditorPane) -> Bool {
        guard let window = view.window else { return false }
        switch pane {
        case .canvas:
            guard let switcher = editorWork?.canvasSwitcher, !switcher.isHidden else { return false }
            return window.makeFirstResponder(switcher)
        case .tabs: return editorWork?.tabBar.focusActiveTab() ?? false
        case .transcript: return focusTranscript(in: window)
        case .status: return statusBar?.takeFocus() ?? false
        case .sidebar, .chat, .viewer, .panel, .clipStrip, .timeline:
            // EditorPaneFocus focuses these a moment later; the stop lets go now.
            if paneHoldingFocus() != nil { window.makeFirstResponder(nil) }
            return false
        }
    }
    /// The right column over the editor is this tree's `ShellRightOverlay`. The Explorer over
    /// the editor is SwiftUI in WorkspaceView, over this tree: while it shows, focus in the
    /// window outside this tree is in it.
    func overlayHoldsFocus() -> Bool {
        guard let responder = view.window?.firstResponder as? NSView else { return false }
        if let overlay = editorWork?.rightOverlay, responder.isDescendant(of: overlay) { return true }
        return shell.sidebarOverlay && !responder.isDescendant(of: view)
    }

}

/// The editor's part of the shell for one project: the editor column (tab row, clip-bar
/// row, transcript) beside the right column (title row, viewer and panel), over the
/// timeline panel, whose top edge (line.edge) is its resize handle. The editor column
/// hosts every editor state under the clip-bar row (`TranscriptColumn`). Below 904 the
/// right column's viewer and panel show over the editor on request: the same host, lent
/// to the overlay, so there is only ever one.
@MainActor final class EditorWorkController: ShellSplitController {
    let model: EditorModel
    let shell: WorkspaceShell
    /// The editor column beside the right column.
    let columns = ShellSplitController(vertical: true, identifier: "voxclip.editor.split")
    let tabRow = ShellBand(fill: "bg.window", bottomLine: true, movesWindow: true, region: "tabBar")
    /// The clip bar under the tab row (impl-plan V3b): the scope's verbs, the Ask field and the harness picker.
    let clipBar: ClipBarView
    private(set) var clipStrip: NSView?
    private let rightTitle = ShellBand(fill: "bg.window", bottomLine: true, movesWindow: true, region: "rightTitle")
    /// The editor's tabs (impl-plan V3a), filling the tab row up to its trailing controls.
    let tabBar: EditorTabBarView
    /// Show cuts at the tab row's end, before ⋯ (notes.md §1; impl-plan V8b).
    let showCuts: ShowCutsToggle
    let surroundingContext: SurroundingContextToggle
    private let chatToggle = NSButton(title: "Chat", target: nil, action: nil)
    private let chatCap = NSTextField(labelWithString: "")
    let export = ShellExportButton()
    let timelineToggle = ShellIconButton(symbol: "rectangle.bottomthird.inset.filled", identifier: "voxclip.shell.toggleTimeline")
    let rightToggle = ShellIconButton(symbol: "sidebar.right", identifier: "voxclip.shell.toggleRight")
    /// The right column's viewer and panel (`PanelHost`): in the column under its title
    /// row, or in the overlay over the editor while that shows.
    private(set) var rightColumnHost: NSViewController!
    private var rightStack: ShellStackView!
    private let stageStack = ShellStackView(fill: nil)
    private var timelineStack: ShellStackView!
    private var timelineContent: NSView!
    let canvasSwitcher = NSSegmentedControl(labels: WorkspaceCanvasTab.allCases.map(\.rawValue),
                                            trackingMode: .selectOne, target: nil, action: nil)
    private var variant: WorkspaceVariant = .chatCentre
    private var timelineInStage = false
    private var rearranging = false
    private var editorItem: NSSplitViewItem!
    private(set) var rightItem: NSSplitViewItem!
    private(set) var timelineItem: NSSplitViewItem!
    private var topItem: NSSplitViewItem!
    /// The columns, with the right column over them on request below 904.
    private var top: ShellOverlayView!
    private var topController: ShellViewController!
    /// The right column over the editor, while it shows.
    private(set) var rightOverlay: ShellRightOverlay?
    /// What the dividers were last placed for, so a size the split cannot take is not retried.
    private var placedFor: [CGFloat] = []
    private var placing = false
    /// What `apply` last asked of the right column and the timeline. Only a change from it
    /// is the user's: the layout can be ahead of the panes until SwiftUI applies it.
    private var rightShown = true
    private var timelineShown = true
    private var changeCardVisible = false
    private var displayedTimelineHeight: CGFloat {
        max(CGFloat(shell.layout.timelineHeight), changeCardVisible ? ShellMetrics.timelineWithCard : 0)
    }
    private var observations: [ShellObservation] = []
    private lazy var commandLauncher = CommandPaletteLauncher(shell: shell)
    private var explorerToggle: NSView?
    private var sized = false

    init(model: EditorModel, shell: WorkspaceShell) {
        self.model = model
        self.shell = shell
        tabBar = EditorTabBarView(shell: shell, model: model)
        clipBar = ClipBarView(model: model, shell: shell)
        showCuts = ShowCutsToggle(model: model)
        surroundingContext = SurroundingContextToggle(model: model)
        super.init(vertical: false, identifier: "voxclip.shell.work", dividerToken: "line.edge")
        build()
    }
    required init?(coder: NSCoder) { nil }

    private func build() {
        let app = shell.app
        let chat = ShellHost.controller(WorkspaceChatRegion(model: model, shell: shell), app: app)
        let rewriteNotice = ShellHost.controller(ClipUnappliedRewriteNotice(model: model), app: app)
        chat.view.identifier = NSUserInterfaceItemIdentifier("voxclip.shell.chat")
        let editorStack = ShellStackView(fill: "bg.surface")
        editorStack.identifier = NSUserInterfaceItemIdentifier("voxclip.shell.editor")
        editorStack.shellGroup("Chat")
        let noticeView = rewriteNotice.view
        noticeView.isHidden = true
        editorStack.set(top: [(tabRow, ShellMetrics.titleRow), (noticeView, 0), (clipBar, ShellMetrics.clipBar)], fill: chat.view)
        observations.append(ShellObservation { [weak model, weak editorStack, weak noticeView] in
            guard let model, let editorStack, let noticeView else { return }
            editorStack.setTopHeight(model.activeClipUnappliedRewrite == nil ? 0 : 44, for: noticeView)
        })
        let editorColumn = ShellViewController(editorStack, children: [rewriteNotice, chat])

        let right = ShellHost.controller(RightColumnHost(model: model, shell: shell), app: app)
        rightColumnHost = right
        let rightStack = ShellStackView(fill: "bg.window")
        self.rightStack = rightStack
        rightStack.identifier = NSUserInterfaceItemIdentifier("voxclip.shell.right")
        rightStack.shellGroup("Stage")
        canvasSwitcher.target = self
        canvasSwitcher.action = #selector(changeCanvasTab)
        canvasSwitcher.setAccessibilityLabel("Canvas view")
        stageStack.set(top: [(canvasSwitcher, 0)], fill: right.view)
        rightStack.set(top: [(rightTitle, ShellMetrics.titleRow)], fill: stageStack)
        canvasSwitcher.isHidden = true
        let rightColumn = ShellViewController(rightStack, children: [right])

        let timeline = ShellHost.controller(TimelinePanel(model: model, shell: shell), app: app)
        let timelineStack = ShellStackView(fill: "bg.window")
        self.timelineStack = timelineStack
        timelineContent = timeline.view
        timelineStack.identifier = NSUserInterfaceItemIdentifier("voxclip.shell.timeline")
        timelineStack.shellGroup("Timeline")
        timelineStack.set(top: [], fill: timeline.view)
        let timelinePane = ShellViewController(timelineStack, children: [timeline])

        let layout = shell.layout
        let width = max(800, shell.windowWidth - (layout.explorerVisible ? layout.explorerWidth : 0))
        editorStack.setFrameSize(NSSize(width: width - layout.rightWidth, height: 560))
        rightStack.setFrameSize(NSSize(width: layout.rightWidth, height: 560))
        editorItem = Self.item(editorColumn, holding: 250, collapses: false)
        editorItem.minimumThickness = WorkspaceLayout.chatMinimum
        rightItem = Self.item(rightColumn, thickness: CGFloat(WorkspaceLayout.rightRange.lowerBound)...CGFloat(WorkspaceLayout.rightRange.upperBound), holding: 251, collapses: true)
        columns.addSplitViewItem(editorItem)
        columns.addSplitViewItem(rightItem)
        columns.divider.onDividerDrag = { [weak self] in self?.rightDragged() }
        columns.onResize = { [weak self] in self?.syncCollapsed() }
        // Below 904 a collapsed right column opens over the editor, never by a drag.
        columns.dividerLocked = { [weak self] _ in
            guard let self, let rightItem = self.rightItem else { return false }
            return rightItem.isCollapsed && self.shell.windowWidth < self.shell.rightColumnCollapseWidth
        }

        columns.view.setFrameSize(NSSize(width: width, height: 560))
        timelineStack.setFrameSize(NSSize(width: width, height: layout.timelineHeight))
        top = ShellOverlayView(columns.view)
        top.identifier = NSUserInterfaceItemIdentifier("voxclip.shell.columns")
        let clips = ShellHost.controller(WorkspaceClipStrip(shell: shell, editor: model), app: app)
        clips.view.identifier = NSUserInterfaceItemIdentifier("voxclip.shell.clipStrip")
        clipStrip = clips.view
        let upperWorkspace = ShellStackView(fill: "bg.window")
        upperWorkspace.set(top: [], fill: top, bottom: [(clips.view, ShellMetrics.clipStrip)])
        topController = ShellViewController(upperWorkspace, children: [columns, clips])
        topItem = Self.item(topController, holding: 250, collapses: false)
        topItem.minimumThickness = ShellMetrics.topMinimum
        timelineItem = Self.item(timelinePane, thickness: CGFloat(WorkspaceLayout.timelineRange.lowerBound)...CGFloat(WorkspaceLayout.timelineRange.upperBound), holding: 251, collapses: true)
        addSplitViewItem(topItem)
        addSplitViewItem(timelineItem)
        divider.onDividerDrag = { [weak self] in self?.timelineDragged() }
        onResize = { [weak self] in self?.syncCollapsed() }

        rightTitle.trailingInset = 8
        rightTitle.spacing = 6
        tabRow.trailingInset = 8
        tabRow.fillsLeading = tabBar
        // Tab from the active tab goes on into the clip bar (F6 reaches the row at the active tab).
        tabBar.nextKeyViewAfterTabs = clipBar
        timelineToggle.target = self
        timelineToggle.action = #selector(toggleTimeline)
        rightToggle.target = self
        rightToggle.action = #selector(toggleRight)
        chatToggle.identifier = NSUserInterfaceItemIdentifier("voxclip.shell.toggleChat")
        chatToggle.image = NSImage(systemSymbolName: "rectangle.righthalf.inset.filled", accessibilityDescription: nil)
        chatToggle.imagePosition = .imageLeading
        chatToggle.bezelStyle = .accessoryBarAction
        chatToggle.controlSize = .small
        chatToggle.target = self
        chatToggle.action = #selector(toggleChat)
        chatCap.font = VCType.body.nsFont(.medium)
        chatCap.textColor = .secondaryLabelColor
        export.handler = { [weak self] in self?.model.activateExportEntry() }
        placeTabRow(explorerToggle: nil)
        observations = []
        observations.append(ShellObservation { [weak self] in self?.renderExport() })
        observations.append(ShellObservation { [weak self] in self?.renderChatToolbar() })
        observations.append(ShellObservation { [weak self] in self?.renderViewerControls() })
        observations.append(ShellObservation { [weak self] in self?.followSizes() })
        observations.append(ShellObservation { [weak self] in self?.showCuts.render() })
        observations.append(ShellObservation { [weak self] in self?.renderSurroundingContext() })
        observations.append(ShellObservation { [weak self] in self?.clipBar.render() })
    }

    func tearDown() {
        observations.forEach { $0.cancel() }
        observations = []
        tabBar.tearDown()
        clipBar.tearDown()
        showRightOverlay(false, refocus: false)
    }

    /// Collapses or shows the right column and the timeline, shows the right column over the
    /// editor on request while it is collapsed below 904, and moves the right column's
    /// controls into the tab row while it is collapsed. The timeline panel carries play and
    /// the timecode, and the viewer's hover transport does while the panel is hidden; with
    /// the right column collapsed only the panel can, so neither its toggle nor a drag of its
    /// edge can hide it then (notes.md §1).
    func apply(rightVisible: Bool, timelineVisible: Bool, rightOverlay: Bool = false,
               variant: WorkspaceVariant = .chatCentre, canvasTab: WorkspaceCanvasTab = .viewer, changeCardVisible: Bool = false) {
        self.changeCardVisible = changeCardVisible
        applyArrangement(variant, canvasTab: canvasTab, timelineVisible: timelineVisible)
        rightShown = rightVisible
        Self.setCollapsed(rightItem, !rightVisible)
        timelineShown = timelineVisible && !variant.timelineInCanvas
        Self.setCollapsed(timelineItem, !timelineShown)
        showRightOverlay(rightOverlay && !rightVisible)
        stageStack.setBottom(timelineContent, height: timelineInStage ? displayedTimelineHeight : 0)
        schedulePlacement()
        timelineToggle.describe((timelineVisible ? EditorIconAction.hideTimeline : .showTimeline).name)
        placeTabRow(explorerToggle: explorerToggle)
        renderChatToolbar()
        renderViewerControls()
    }

    private func applyArrangement(_ next: WorkspaceVariant, canvasTab: WorkspaceCanvasTab, timelineVisible: Bool) {
        let nextTimelineInStage = next.timelineInCanvas && timelineVisible
        canvasSwitcher.selectedSegment = WorkspaceCanvasTab.allCases.firstIndex(of: canvasTab) ?? 0
        guard variant != next || timelineInStage != nextTimelineInStage else { return }
        let window = view.window
        let responder = window?.firstResponder as? NSView
        let leavingCanvasFocus = !next.timelineInCanvas && responder?.isDescendant(of: canvasSwitcher) == true
        let previousPane = model.focusedPane
        rearranging = true
        defer { rearranging = false }
        if variant.stageBeforeChat != next.stageBeforeChat {
            columns.removeSplitViewItem(rightItem)
            columns.insertSplitViewItem(rightItem, at: next.stageBeforeChat ? 0 : 1)
        }
        variant = next
        timelineInStage = nextTimelineInStage
        stageStack.setTopHeight(next.timelineInCanvas ? 30 : 0, for: canvasSwitcher)
        if !timelineInStage {
            stageStack.setBottom(timelineContent, height: 0)
            timelineStack.reclaim(timelineContent)
        }
        schedulePlacement()
        if leavingCanvasFocus {
            window?.makeFirstResponder(nil)
            if previousPane == .transcript { _ = focusTranscript(in: window) }
            return
        }
        if let window, let responder, responder.window === window, window.makeFirstResponder(responder) { return }
        if previousPane == .chat { shell.focusChat(for: model, includeSelection: false) }
        else if let window, next.timelineInCanvas { window.makeFirstResponder(canvasSwitcher) }
    }

    @objc private func changeCanvasTab() {
        let tabs = WorkspaceCanvasTab.allCases
        guard tabs.indices.contains(canvasSwitcher.selectedSegment) else { return }
        shell.selectCanvasTab(tabs[canvasSwitcher.selectedSegment])
    }

    private func renderViewerControls() {
        let showsViewer = shell.showsViewerPane(for: shell.panelJob(for: model))
        timelineItem.canCollapse = rightShown && showsViewer
        timelineToggle.isEnabled = variant.timelineInCanvas || timelineItem.canCollapse || !timelineShown
        let action: EditorIconAction = showsViewer && (rightShown || rightOverlay != nil) ? .hideViewer : .showViewer
        rightToggle.describe(action.name, shortcut: "⌥⌘I")
    }

    /// Shows the right column over the editor when it is asked for, and takes it down when
    /// it goes. The overlay borrows the collapsed column's own `RightColumnHost`, so a
    /// hidden copy never runs the viewer's and the panel's tasks and focus a second time.
    /// The host moves straight between the two, in the window, so its SwiftUI state and
    /// tasks (Rewrite's) carry over. Focus left in the overlay as it goes moves to the
    /// transcript, unless the column shows.
    private func showRightOverlay(_ show: Bool, refocus: Bool = true) {
        if show, rightOverlay == nil {
            let panel = ShellRightOverlay()
            top.overlayWidth = CGFloat(shell.layout.rightWidth)
            top.overlay = panel
            panel.adopt(stageStack)
            rightOverlay = panel
        } else if !show, let panel = rightOverlay {
            let window = view.window
            let heldFocus = (window?.firstResponder as? NSView)?.isDescendant(of: panel) == true
            rightStack.reclaim(stageStack)
            top.overlay = nil
            rightOverlay = nil
            if refocus, heldFocus, rightItem.isCollapsed { focusTranscript(in: window) }
        }
    }

    /// The tab row: the Explorer toggle while the Explorer is hidden, the tabs, then Show cuts
    /// and ⋯, and the right column's controls while it is hidden. The tab bar keeps its own
    /// drag gap after the tabs (`EditorTabMetrics.dragGap`), so Show cuts never takes it.
    func placeTabRow(explorerToggle: NSView?) {
        self.explorerToggle = explorerToggle
        let rightShows = rightItem.map { !$0.isCollapsed } ?? true
        let contextControls: [NSView] = model.scopeBounds == nil ? [] : [surroundingContext]
        let controls: [NSView] = contextControls + [showCuts]
        let toolbar: [NSView] = [chatCap, chatToggle, export, timelineToggle, rightToggle]
        tabRow.set(leading: [explorerToggle, tabBar].compactMap { $0 }, trailing: rightShows ? controls : controls + toolbar)
        rightTitle.fillsLeading = commandLauncher
        rightTitle.set(leading: rightShows ? [commandLauncher] : [], trailing: rightShows ? toolbar : [])
    }

    private func renderChatToolbar() {
        let chatShown = shell.layout.chatVisible || model.recordingNotesMode != nil
        let pending = model.agentChat.pendingCount
        let badge = !chatShown && pending > 0
        let title = NSMutableAttributedString(string: "Chat")
        if badge {
            title.append(NSAttributedString(string: "  "))
            title.append(NSAttributedString(string: "\(pending)", attributes: [
                .font: VCType.body.nsFont(.semibold), .backgroundColor: NSColor.quaternaryLabelColor,
            ]))
        }
        chatToggle.attributedTitle = title
        let action = chatShown ? "Hide Chat" : "Show Chat"
        chatToggle.setAccessibilityLabel(badge ? "\(action), \(pending) pending \(pending == 1 ? "turn" : "turns")" : action)
        chatToggle.toolTip = "\(action) (⌃⌘C)"
        chatCap.stringValue = model.agentChat.capLeft.map { "\(EditorModel.makeItDollars($0)) left" } ?? ""
        chatCap.isHidden = chatCap.stringValue.isEmpty
        tabRow.needsLayout = true
        rightTitle.needsLayout = true
    }

    private func renderSurroundingContext() {
        surroundingContext.render()
        placeTabRow(explorerToggle: explorerToggle)
    }

    private func renderExport() {
        // Its title and reasons come from the project, which only projectRevision makes observable.
        _ = model.projectRevision
        let title = model.exportTitle
        let reason: String? = if model.pendingExportLine != nil {
            model.exportStartReason(targets: model.exportEntryTargets, aspects: model.exportEntryAspects)
        } else {
            model.exportUnavailable
        }
        export.exportTitle = title
        export.isEnabled = model.pendingExportLine != nil ? model.capabilities.writable && !model.document.demo : reason == nil && model.canExport
        export.setAccessibilityLabel(model.exportAccessibleName(title, targets: model.activeClip.map { [.clip($0.id)] } ?? [.fullEdit]))
        export.setAccessibilityHelp(reason)
        export.toolTip = reason ?? model.pendingExportLine ?? "\(title) (⌘E)"
    }

    @objc private func toggleTimeline() { shell.toggleTimeline() }
    @objc private func toggleRight() { shell.toggleViewerPane() }
    @objc private func toggleChat() { shell.toggleChat(for: model) }

    // MARK: Sizes

    /// A divider drag that collapses or opens a pane reaches the layout. The right column
    /// goes through its toggle, which keeps the width rule's bookkeeping: the Explorer hidden
    /// to make room comes back, and showing it where the transcript would be too narrow hides
    /// the Explorer.
    private func syncCollapsed() {
        guard !rearranging else { return }
        guard let rightItem, let timelineItem else { return }
        let right = !rightItem.isCollapsed, timeline = !timelineItem.isCollapsed
        if right != rightShown {
            rightShown = right
            if !variant.timelineInCanvas && shell.layout.rightVisible != right { shell.toggleViewer() }
        }
        if timeline != timelineShown {
            timelineShown = timeline
            if !variant.timelineInCanvas && shell.layout.timelineVisible != timeline { shell.layout.timelineVisible = timeline }
        }
    }
    private func rightDragged() {
        guard !rightItem.isCollapsed, variant == .chatCentre else { return }
        shell.layout.rememberRightWidth(Double(rightItem.viewController.view.frame.width))
    }
    private func timelineDragged() {
        guard !timelineItem.isCollapsed else { return }
        shell.layout.rememberTimelineHeight(Double(timelineItem.viewController.view.frame.height))
    }
    override func viewDidLayout() {
        super.viewDidLayout()
        // The first real size places the dividers, after this layout pass: the right column
        // at its width and the timeline at its height. Later sizes place them again when the
        // window's size moved what the layout asks for (impl-plan §3.5).
        if !sized {
            guard divider.bounds.height > 300, columns.divider.bounds.width > 400 else { return }
            sized = true
        }
        schedulePlacement()
    }
    /// The layout's sizes changed: the window resized, a column showed or hid, or a drag ended.
    private func followSizes() {
        let layout = shell.layout
        _ = (layout.rightWidth, layout.timelineHeight)
        rightItem.minimumThickness = CGFloat(layout.rightMinimumWidth)
        rightItem.maximumThickness = variant == .chatCentre ? CGFloat(WorkspaceLayout.rightRange.upperBound) : .greatestFiniteMagnitude
        top?.overlayWidth = CGFloat(layout.rightWidth)
        schedulePlacement()
    }
    /// What the dividers should be placed for now: the layout's sizes and the space they share.
    private var placement: [CGFloat] {
        [CGFloat(shell.layout.rightWidth), displayedTimelineHeight, columns.divider.bounds.width, divider.bounds.height,
         rightItem.isCollapsed ? 0 : 1, timelineItem.isCollapsed ? 0 : 1]
    }
    private func schedulePlacement() {
        guard sized, !placing, placement != placedFor else { return }
        placing = true
        Task { @MainActor [weak self] in self?.placeDividers() }
    }
    /// Places the right column at the layout's width and the timeline at its height. A drag
    /// in progress wins; it reports its size when it ends.
    private func placeDividers() {
        placing = false
        guard !divider.isDragging, !columns.divider.isDragging else { return }
        let layout = shell.layout
        if !rightItem.isCollapsed, abs(rightItem.viewController.view.frame.width - CGFloat(layout.rightWidth)) > 0.5 {
            let stage = CGFloat(layout.rightWidth)
            let position = variant.stageBeforeChat ? stage : columns.divider.bounds.width - stage - columns.divider.dividerThickness
            columns.divider.setPosition(position, ofDividerAt: 0)
        }
        if !timelineItem.isCollapsed, abs(timelineItem.viewController.view.frame.height - displayedTimelineHeight) > 0.5 {
            divider.setPosition(divider.bounds.height - displayedTimelineHeight - divider.dividerThickness, ofDividerAt: 0)
        }
        placedFor = placement
    }
}

/// The right column's root under its title row: `PanelHost` at the column's size, and while
/// it shows over the editor an Escape that nothing in it uses hides it (Escape outside it is
/// MainWindow's).
@MainActor private struct RightColumnHost: View {
    let model: EditorModel
    let shell: WorkspaceShell
    var body: some View {
        GeometryReader { geometry in
            PanelHost(model: model, shell: shell, width: geometry.size.width, height: geometry.size.height)
        }
        .onExitCommand(perform: shell.rightOverlay ? { shell.rightOverlay = false } : nil)
    }
}
