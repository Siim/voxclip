import SwiftUI
import VoxClipCore

@MainActor struct ShelfViewSwitch: View {
    let shell: WorkspaceShell
    @FocusState private var focused: ProjectsPanelViewMode?
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 0) {
            segment(.library, "Library")
            segment(.activity, "Activity")
        }.padding(2).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(contrast == .increased ? Color.primary : DesignValues.color("line.default")))
            .padding(.horizontal, 12).padding(.bottom, 8)
            .accessibilityElement(children: .contain).accessibilityLabel("Projects view")
            .accessibilityIdentifier("voxclip.explorer.viewSwitch")
            .onKeyPress(.leftArrow) { select(.library); return .handled }
            .onKeyPress(.rightArrow) { select(.activity); return .handled }
    }

    private func select(_ mode: ProjectsPanelViewMode) {
        focused = mode
        guard shell.projectsView != mode else { return }
        shell.projectsView = mode
        AccessibilityNotification.Announcement(mode == .library ? "Library view" : "Activity view").post()
    }

    private func segment(_ mode: ProjectsPanelViewMode, _ title: String) -> some View {
        let selected = shell.projectsView == mode
        return Button { select(mode) } label: {
            Text(title).font(.system(size: VCTokens.sizeShelfLabelText, weight: selected ? .semibold : .regular))
                .foregroundStyle(DesignValues.color(selected ? "text.primary" : "text.secondary"))
                .frame(maxWidth: .infinity).frame(height: 24).contentShape(Rectangle())
                .background(selected ? DesignValues.color("bg.selectedRow") : Color.clear, in: RoundedRectangle(cornerRadius: 4))
        }.buttonStyle(.plain).focused($focused, equals: mode)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityIdentifier("voxclip.explorer.view." + mode.rawValue)
            .columnLayoutEvidence("explorer.view." + mode.rawValue, text: title)
    }
}
