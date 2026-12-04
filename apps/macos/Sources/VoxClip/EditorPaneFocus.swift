import SwiftUI

/// F6 order (impl-plan §3.2): Explorer → tab and clip-bar rows → transcript → viewer →
/// panel → timeline → status bar. A hidden Explorer, right column or timeline panel is no
/// stop; an Explorer or right column shown over the editor is.
enum EditorPane: CaseIterable {
    case sidebar, tabs, chat, viewer, panel, transcript, clipStrip, timeline, status, canvas
    static func order(explorerVisible: Bool, viewerVisible: Bool, timelineVisible: Bool, variant: WorkspaceVariant = .chatCentre) -> [Self] {
        let readingOrder: [Self] = switch variant {
        case .chatCentre: allCases.filter { $0 != .canvas }
        case .stageCentre: [.sidebar, .viewer, .panel, .transcript, .tabs, .chat, .clipStrip, .timeline, .status]
        case .twoPaneFocus: [.sidebar, .tabs, .chat, .canvas, .viewer, .panel, .transcript, .timeline, .clipStrip, .status]
        }
        return readingOrder.filter { pane in
            switch pane {
            case .sidebar: explorerVisible
            case .viewer, .panel, .canvas: viewerVisible
            case .timeline: timelineVisible
            case .tabs, .chat, .transcript, .clipStrip, .status: true
            }
        }
    }
    static func isCycleKey(code: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        code == 97 && modifiers.intersection([.command, .option]).isEmpty
    }
    static func entersSelectionBar(code: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        code == 48 && modifiers.intersection([.shift, .command, .option, .control]).isEmpty
    }
}

/// The shell's AppKit F6 stops in its window: the tab and clip-bar rows, the transcript's
/// text view and the status bar (EditorShellController). The SwiftUI panes take focus
/// through `EditorPaneFocus`.
@MainActor protocol ShellChromeFocus: AnyObject {
    /// The pane that holds keyboard focus when it is one of these stops.
    func paneHoldingFocus() -> EditorPane?
    /// Puts keyboard focus in one of these stops. For a SwiftUI pane it only lets go of
    /// an AppKit stop, so the next F6 starts from that pane; it returns false.
    @discardableResult func focus(_ pane: EditorPane) -> Bool
    /// Keyboard focus is in the Explorer or the right column shown over the editor.
    func overlayHoldsFocus() -> Bool
}

@MainActor struct EditorPaneFocus: ViewModifier {
    let model: EditorModel?
    let pane: EditorPane
    /// A pane that also hands focus between views shares this binding. A focusable
    /// view must have one binding, so F6 and a task handover observe and update
    /// the same owner when the first responder moves in or out of the pane.
    var focus: FocusState<Bool>.Binding? = nil
    var focusNative: (() -> Bool)? = nil
    @FocusState private var ownFocus: Bool
    private var focusBinding: FocusState<Bool>.Binding { focus ?? $ownFocus }
    /// The whole-pane ring marks a pane reached from the keyboard (⌃F6, Tab), not the focus a launch or a click gives it.
    @State private var ringVisible = false
    func body(content: Content) -> some View {
        content.focusable().focused(focusBinding).focusSection()
            .focusEffectDisabled(!ringVisible)
            .onChange(of: model?.paneFocusRequest) { _, _ in
                if model?.focusedPane == pane, focusNative?() != true {
                    ringVisible = true; focusBinding.wrappedValue = true
                }
            }
            .onChange(of: focusBinding.wrappedValue) { _, value in
                if value { model?.focusedPane = pane; ringVisible = ringVisible || NSApp.currentEvent?.type == .keyDown } else { ringVisible = false }
            }
    }
}

extension EditorModel {
    /// Moves `focusedPane` one stop along `order` and asks that pane to take focus.
    func movePaneFocus(backward: Bool, through order: [EditorPane]) {
        guard !order.isEmpty else { return }
        let index: Int = order.firstIndex(of: focusedPane) ?? order.firstIndex(of: .transcript) ?? 0
        let offset: Int = backward ? order.count - 1 : 1
        focusedPane = order[(index + offset) % order.count]
        paneFocusRequest += 1
    }
}

extension WorkspaceShell {
    /// F6 and ⇧F6 in this shell's window: the next or previous of its stops. It starts from
    /// the AppKit stop or the transcript holding focus, else the editor's last pane.
    func movePaneFocus(backward: Bool) {
        guard let editor, !showsHome else { return }
        if let holding = chromeFocus?.paneHoldingFocus() { editor.focusedPane = holding }
        editor.movePaneFocus(backward: backward, through: paneOrder)
        let pane = editor.focusedPane
        if chromeFocus?.focus(pane) != true, pane == .transcript { _ = focusTranscript(in: windowController?.window ?? editor.window) }
    }
}
