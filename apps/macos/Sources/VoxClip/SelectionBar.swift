import AppKit
import SwiftUI
import VoxClipCore

func selectionBarFrame(lineRects: [CGRect], visibleRect: CGRect, barSize: CGSize, toolbarInset: CGFloat) -> CGRect {
    let lines = lineRects.filter { !$0.isEmpty }.sorted { $0.minY < $1.minY }
    guard let first = lines.first, let last = lines.last, barSize.width <= visibleRect.width - 8 else { return .zero }
    let left = min(max(first.minX - 4, visibleRect.minX + 4), visibleRect.maxX - barSize.width - 4)
    let top = max(visibleRect.minY, toolbarInset)
    let candidates = [first.minY - 8 - barSize.height, last.maxY + 8]
    for origin in candidates {
        let frame = CGRect(origin: CGPoint(x: left, y: origin), size: barSize)
        if frame.minY >= top, frame.maxY <= visibleRect.maxY, !lines.contains(where: { $0.intersects(frame) }) { return frame }
    }
    return .zero
}

@MainActor struct SelectionBar: View {
    let model: EditorModel
    var focusRequest = 0
    var compact = false
    /// Set when even the compact bar is wider than the text: Ask Claude and the selection edits move into the menu.
    var tight = false
    var forceOpaque = false
    var policyOverride: EditorAccessibilityPolicy?
    var editWord: (() -> Void)?
    /// "✦ Rewrite as ▾" opens or closes the tone strip under the bar (design.md §6.3.1); nil hides the verb.
    var rewriteAs: (() -> Void)?
    var stripOpen = false
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focused: Bool
    private var policy: EditorAccessibilityPolicy {
        let system = EditorAccessibilityPolicy.system
        return policyOverride ?? EditorAccessibilityPolicy(reduceMotion: system.reduceMotion,
            reduceTransparency: reduceTransparency || system.reduceTransparency,
            increaseContrast: contrast == .increased || system.increaseContrast)
    }
    var body: some View {
        surface
            .fixedSize(horizontal: true, vertical: false)
            .frame(height: 36)
            .tint(DesignValues.accentText)
            .onExitCommand(perform: dismiss)
            .task(id: focusRequest) { if focusRequest > 0 { focused = true } }
    }
    private var controls: some View {
        HStack(spacing: 4) {
            if compact {
                compactActions
            } else {
                expandedActions
            }
            if !tight { workspaceSelectionActions }
        }
        .buttonStyle(.plain)
        .font(.system(size: 13))
        .foregroundStyle(DesignValues.color("text.primary"))
        .padding(.horizontal, 6)
    }
    @ViewBuilder private var expandedActions: some View {
            if let editWord {
                Button(action: editWord) { label("Edit word", "") }
                    .disabled(!model.capabilities.edit)
                    .focused($focused)
                    .help("Select a word and type to replace it in the transcript and captions. The audio stays the same.")
                    .accessibilityIdentifier("voxclip.selectionBar.editWord")
            }
            if let reason = model.storyRewriteReason(), !model.selectedIDs.isEmpty {
                Button {} label: { label("✦ Rewrite as ▾", "⇧⌘R") }
                    .disabled(true).help(reason).accessibilityLabel("Rewrite as").accessibilityHint(reason)
                    .accessibilityIdentifier("voxclip.selectionBar.rewriteAs")
            } else if let rewriteAs, !model.selectedIDs.isEmpty, model.capabilities.ai {
                Button(action: rewriteAs) { label("\u{2726} Rewrite as \u{25BE}", "⇧⌘R") }
                    .disabled(!model.capabilities.edit)
                    .background(stripOpen ? DesignValues.color("bg.selectedRow") : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .help("Rewrite these words in a tone. ⇧⌘R uses your default, \(model.defaultRewriteItem?.title ?? "Fix mistakes").")
                    .accessibilityLabel("Rewrite as")
                    .accessibilityValue(stripOpen ? "Tones shown" : "")
                    .accessibilityIdentifier("voxclip.selectionBar.rewriteAs")
            }
            if editWord != nil {
                addRecordingPartButton
                Menu {
                    if model.askClaudeWordSelection != nil {
                        askClaudeButton { Text("Ask Claude") }
                    }
                    Button("Make Clip") { makeClip() }.disabled(!model.capabilities.edit)
                    Button("Cut") { cut() }.disabled(!model.capabilities.edit)
                } label: { Image(systemName: "ellipsis").frame(minWidth: 26, minHeight: 26) }
                    .menuStyle(.borderlessButton).fixedSize()
                    .accessibilityLabel("More selection actions").help("More selection actions")
            } else {
                rangeActions
            }
    }
    @ViewBuilder private var compactActions: some View {
        if let editWord {
            Button(action: editWord) { label("Edit word", "") }
                .disabled(!model.capabilities.edit)
                .focused($focused)
                .accessibilityIdentifier("voxclip.selectionBar.editWord")
        } else {
            Button { makeClip() } label: { label("Make Clip", "") }
                .disabled(!model.capabilities.edit)
                .focused($focused)
                .help(makeClipHelp)
            Button { cut() } label: { label("Cut", "") }
                .disabled(!model.capabilities.edit)
            if model.askClaudeWordSelection != nil, !tight {
                askClaudeButton { label("Ask Claude", "") }
                    .accessibilityIdentifier("voxclip.selectionBar.askClaude")
            }
        }
        Menu {
            if tight {
                if editWord == nil, model.askClaudeWordSelection != nil { askClaudeButton { Text("Ask Claude") } }
                ForEach(AgentSuggestions.WorkspaceAction.allCases.filter { $0.edit != nil }, id: \.self) { action in
                    let reason = model.workspaceEditReason(action, selection: true)
                    Button(action.label) { model.runWorkspaceEdit(action, selection: true); dismiss() }
                        .disabled(reason != nil)
                        .accessibilityHint(reason ?? "")
                }
            }
            if let reason = model.storyRewriteReason(), !model.selectedIDs.isEmpty {
                Button("Rewrite as") {}.disabled(true).accessibilityHint(reason)
            } else if let rewriteAs, !model.selectedIDs.isEmpty, model.capabilities.ai {
                Button(stripOpen ? "Hide Rewrite Tones" : "Rewrite as", action: rewriteAs).disabled(!model.capabilities.edit)
            }
            if let title = model.recordingPartSelectionTitle {
                Button(title) { model.addSelectionAsStoryPart(); dismiss() }
                    .disabled(!model.capabilities.edit || model.addStoryPartReason != nil)
                    .accessibilityHint(model.addStoryPartReason ?? "")
            }
            if editWord != nil {
                if model.askClaudeWordSelection != nil { askClaudeButton { Text("Ask Claude") } }
                Button("Make Clip") { makeClip() }.disabled(!model.capabilities.edit)
                Button("Cut") { cut() }.disabled(!model.capabilities.edit)
            }
        } label: { Image(systemName: "ellipsis").frame(minWidth: 26, minHeight: 26) }
            .menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel("More selection actions").help("More selection actions")
        .frame(height: 36)
    }
    private func askClaude() { model.openAskClaudeOnSelection(); dismiss() }
    private func askClaudeButton<Label: View>(@ViewBuilder label: () -> Label) -> some View {
        let reason = model.askClaudeWordSelectionReason
        return Button(action: askClaude, label: label)
            .disabled(reason != nil)
            .help(reason ?? "Open Chat with these words attached")
            .accessibilityHint(reason ?? "")
    }
    private func makeClip() { model.makeClip(); dismiss() }
    private func cut() { model.cutSelection(); dismiss() }
    @ViewBuilder private var rangeActions: some View {
        if model.askClaudeWordSelection != nil {
            askClaudeButton { label("\u{2726} Ask Claude", "") }
                .accessibilityLabel("Ask Claude")
                .accessibilityIdentifier("voxclip.selectionBar.askClaude")
            Divider().frame(height: 18)
        }
        Button { makeClip() } label: { label("Make Clip", "⌥⌘K") }
            .disabled(!model.capabilities.edit)
            .background(Color(nsColor: .unemphasizedSelectedContentBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .focused($focused)
            .help(makeClipHelp)
        addRecordingPartButton
        Button { cut() } label: { label("Cut", "⌫") }
            .disabled(!model.capabilities.edit)
    }
    private var workspaceSelectionActions: some View {
        ForEach(AgentSuggestions.WorkspaceAction.allCases.filter { $0.edit != nil }, id: \.self) { action in
            let reason = model.workspaceEditReason(action, selection: true)
            Button {
                model.runWorkspaceEdit(action, selection: true)
                dismiss()
            } label: {
                if compact || editWord != nil {
                    Image(systemName: action == .cutFillers ? "text.badge.minus" : action == .tightenPauses ? "waveform" : "arrow.uturn.backward")
                        .frame(minWidth: 26, minHeight: 26)
                } else {
                    label(action.label, action == .restoreCuts ? "⇧⌫" : "")
                }
            }
            .disabled(reason != nil)
            .help(reason ?? action.label)
            .accessibilityLabel(action.label)
            .accessibilityHint(reason ?? "")
            .accessibilityIdentifier("voxclip.selectionBar.\(action.rawValue)")
        }
    }
    @ViewBuilder private var addRecordingPartButton: some View {
        if let title = model.recordingPartSelectionTitle {
            Button { model.addSelectionAsStoryPart(); dismiss() } label: { label(title, "") }
                .disabled(!model.capabilities.edit || model.addStoryPartReason != nil)
                .accessibilityHint(model.addStoryPartReason ?? "")
                .accessibilityIdentifier("voxclip.selectionBar.addRecordingPart")
        }
    }
    @ViewBuilder private var surface: some View {
        if forceOpaque || policy.opaqueSelectionBar {
            controls.background(DesignValues.color("bg.elevated"), in: RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).stroke(DesignValues.color("line.strong"), lineWidth: 1) }
        } else if #available(macOS 26, *) {
            controls.glassEffect(.regular, in: .rect(cornerRadius: 10))
        } else {
            controls.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        }
    }
    private func label(_ title: String, _ shortcut: String) -> some View {
        HStack(spacing: 6) {
            Text(title)
            if !shortcut.isEmpty { Text(shortcut).font(DesignValues.mono(11)).foregroundStyle(DesignValues.color("text.secondary")) }
        }.padding(.horizontal, 8).frame(minWidth: EditorAccessibilityPolicy.minimumTarget, minHeight: 26).contentShape(Rectangle())
    }
    private var makeClipHelp: String {
        if let clip = model.sortedClips.first(where: { $0.startWordId == model.selectedIDs.first && $0.endWordId == model.selectedIDs.last }), let number = model.clipNumber(clip.id) {
            return "Clip \(number) already covers these words."
        }
        return "Make Clip (⌥⌘K)"
    }
}
