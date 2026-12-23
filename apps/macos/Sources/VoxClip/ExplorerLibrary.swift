import SwiftUI
import VoxClipCore

/// The library sections stay at the Explorer's bottom; long lists scroll within
/// their own bounded area so they cannot squeeze out project navigation.
@MainActor struct ExplorerLibrarySections: View {
    @Bindable var shell: WorkspaceShell
    let editor: EditorModel
    private func contentHeight(exports: Int, voices: Int) -> CGFloat {
        let headers = shell.explorerShowsVoices ? 2 : 1
        let voiceCount = shell.explorerShowsVoices && shell.explorerExpanded(.voices) ? voices : 0
        let exportCount = shell.explorerExpanded(.exports) ? exports : 0
        return CGFloat(headers) * ExplorerMetrics.rowHeight + CGFloat(voiceCount + exportCount) * ExplorerMetrics.libraryRowHeight + CGFloat(headers)
    }
    var body: some View {
        let count = editor.exportsCount
        let exports = shell.explorerExpanded(.exports) ? editor.exportsList.rows : []
        let voices = shell.explorerVoices
        ScrollView {
            VStack(spacing: 0) {
                if shell.explorerShowsVoices {
                    VStack(spacing: 0) {
                        libraryDivider
                        ExplorerHeader(shell: shell, section: .voices, count: voices.count)
                        if shell.explorerExpanded(.voices) {
                            ForEach(voices) { ExplorerVoiceRow(entry: $0) }
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(ExplorerSection.voices.accessibilityLabel(count: voices.count))
                }
                VStack(spacing: 0) {
                    libraryDivider
                    ExplorerHeader(shell: shell, section: .exports, count: count)
                    if shell.explorerExpanded(.exports) {
                        ForEach(exports) { ExplorerExportRow(editor: editor, row: $0) }
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(ExplorerSection.exports.accessibilityLabel(count: count))
            }
            .padding(.horizontal, 12)
        }
        .frame(height: min(contentHeight(exports: count, voices: voices.count), 260))
        .background(DesignValues.color("bg.window"))
        .columnLayoutEvidence("explorer.library")
    }
    private var libraryDivider: some View {
        Rectangle().fill(DesignValues.color("line.default")).frame(height: 1).accessibilityHidden(true)
    }
}

@MainActor struct ExplorerVoiceRow: View {
    let entry: ExplorerVoiceEntry
    var body: some View {
        Button { openVoxClipSettings(pane: "voiceLab") } label: { content }
            .buttonStyle(.plain)
            .help(entry.accessibilityLabel)
            .contextMenu { Button("Manage in Settings") { openVoxClipSettings(pane: "voiceLab") } }
            .accessibilityLabel(entry.accessibilityLabel).accessibilityHint("Manage in Settings")
            .accessibilityActions { Button("Manage in Settings") { openVoxClipSettings(pane: "voiceLab") } }
            .columnLayoutEvidence("explorer.voice", text: entry.accessibilityLabel)
    }
    private var content: some View {
        HStack(spacing: 8) {
            Image(systemName: "person").font(.system(size: 13)).frame(width: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(entry.name).font(.system(size: 13)).frame(height: 15)
                Text(entry.made).font(.system(size: 11)).foregroundStyle(DesignValues.color("text.tertiary")).frame(height: 13)
            }.lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            Text(entry.state).font(.system(size: 11)).fixedSize()
                .foregroundStyle(DesignValues.color(entry.needsAttention ? "status.warning" : "text.tertiary"))
                .columnLayoutEvidence("explorer.voice.state", text: entry.state)
        }
        .foregroundStyle(DesignValues.color("text.primary"))
        .frame(height: ExplorerMetrics.libraryRowHeight).contentShape(Rectangle())
    }
}

@MainActor struct ExplorerExportRow: View {
    let editor: EditorModel
    let row: ExportsListModel.Row
    @State private var hasFile = false
    var body: some View {
        HStack(spacing: 8) {
            ExplorerExportThumbnail(editor: editor, row: row)
            VStack(alignment: .leading, spacing: 0) {
                Text(row.title).font(.system(size: 13)).frame(height: 15)
                HStack(spacing: 0) {
                    Text(row.duration).font(DesignValues.mono(11)).fixedSize()
                        .columnLayoutEvidence("explorer.export.duration", text: row.duration)
                    Text(" · " + [row.resolution, row.size, row.time].joined(separator: " · ")).font(.system(size: 11))
                        .columnLayoutEvidence("explorer.export.facts", text: [row.resolution, row.size, row.time].joined(separator: " · "))
                }.foregroundStyle(DesignValues.color("text.tertiary")).frame(height: 13)
            }.lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            if row.status.warning {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 11))
                    .foregroundStyle(DesignValues.color("status.warning")).accessibilityHidden(true)
                    .columnLayoutEvidence("explorer.exportWarning", text: row.status.rawValue)
            }
            actionMenu
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .help(actionMenuHelp).accessibilityLabel("Export actions for \(row.title)")
        }
        .foregroundStyle(DesignValues.color("text.primary"))
        .frame(height: ExplorerMetrics.libraryRowHeight).contentShape(Rectangle())
        .task(id: row.record) {
            let url = row.outputURL
            hasFile = await Task.detached(priority: .utility) { url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }.value
        }
        .help(row.accessibilityLabel).onTapGesture(count: 2, perform: open)
        .contextMenu { actions }
        .accessibilityElement(children: .combine).accessibilityLabel(row.accessibilityLabel)
        .accessibilityActions { actions }
        .columnLayoutEvidence("explorer.export", text: row.accessibilityLabel)
    }
    private var recordingReason: String? { editor.recordingRenderReason(for: row.target) }
    private var actionMenuHelp: String {
        guard row.status == .failed else { return "Show in Finder; more export actions in the menu" }
        if editor.canPresentExport(row, retry: true) { return "Retry; more export actions in the menu" }
        return recordingReason ?? "Export actions"
    }

    @ViewBuilder private var actionMenu: some View {
        if row.status == .failed {
            if editor.canPresentExport(row, retry: true) {
                Menu { actions } label: { actionIcon("arrow.clockwise") } primaryAction: {
                    editor.presentExport(row, retry: true)
                }
            } else {
                Menu { actions } label: { actionIcon("ellipsis") }
            }
        } else {
            Menu { actions } label: { actionIcon("arrow.up.right.square") } primaryAction: { reveal() }
        }
    }

    private func actionIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 11)).frame(width: 24, height: 24)
    }

    @ViewBuilder private var actions: some View {
        Button("Show in Finder", action: reveal).disabled(!hasFile)
        Button("Open", action: open).disabled(!hasFile)
        Button("Export again") { editor.presentExport(row) }
            .disabled(!editor.canPresentExport(row)).help(recordingReason ?? "").accessibilityHint(recordingReason ?? "")
        if row.status == .failed {
            Button("Retry") { editor.presentExport(row, retry: true) }
                .disabled(!editor.canPresentExport(row, retry: true)).help(recordingReason ?? "").accessibilityHint(recordingReason ?? "")
        }
    }
    private func reveal() { if hasFile, let url = row.outputURL { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
    private func open() { if hasFile, let url = row.outputURL { NSWorkspace.shared.open(url) } }
}

/// Decode the exported file itself: later edits must not change its thumbnail.
@MainActor private struct ExplorerExportThumbnail: View {
    let editor: EditorModel
    let row: ExportsListModel.Row
    @State private var frame: CGImage?
    var body: some View {
        MediaThumbnail(status: .none, sources: StandInSources(frame: frame), surface: .row, cornerRadius: 3)
            .frame(width: ExplorerMetrics.thumbnailSize.width, height: ExplorerMetrics.thumbnailSize.height)
            .accessibilityHidden(true)
            .task(id: row.record) {
                frame = nil
                guard let url = row.outputURL else { return }
                let result = await ThumbnailCache.shared.frame(of: url, contentKey: row.id + url.path + String(row.record.exportedAt.timeIntervalSinceReferenceDate),
                    at: 0, scope: 0...max(0, row.record.durationSeconds ?? 0), filling: ExplorerMetrics.thumbnailSize, cache: editor.app.locations.cache)
                guard !Task.isCancelled else { return }
                if case .frame(let image)? = result { frame = image }
            }
    }
}
