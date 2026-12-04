import SwiftUI
import VoxClipCore

/// Explorer sections are view preferences, shared between windows; no project edit.
enum ExplorerSection: String, CaseIterable {
    case take, clips, outline, suggested, voices, exports, recent
    var key: String { "ui.explorer.\(rawValue)" }
    var title: String { rawValue.capitalized }
    func accessibilityLabel(count: Int, title: String? = nil) -> String { "\(title ?? self.title), \(count) \(count == 1 ? "item" : "items")" }
}

enum ExplorerMetrics {
    static let rowHeight: CGFloat = 28
    /// f14: library rows have a title and metadata, unlike the one-line navigation rows.
    static let libraryRowHeight: CGFloat = 40
    static let outlineHeight: CGFloat = 24
    static let thumbnailSize = CGSize(width: 36, height: 20)
}

/// Stable take paragraph ids and ranges, filtered to the open tab, never re-split per clip.
struct ExplorerOutlineEntry: Identifiable, Equatable {
    let id: Int
    let words: Range<Int>
    let time: String
    let title: String
    let pendingHunk: Bool
    let aiVoice: Bool
    var partID: String? = nil
    var recording: ProjectClock.Region? = nil
    var alternateRecordingShade = false
    var accessibilityLabel: String {
        (partID == nil ? "" : "Part \(id + 1), ") + (recording.map { "recording \($0.label), " } ?? "") + "\(time), \(title)" + (pendingHunk ? ", pending change" : "") + (aiVoice ? ", AI voice" : "")
    }
}

extension WorkspaceShell {
    func explorerExpanded(_ section: ExplorerSection) -> Bool { app.bool(section.key, fallback: section != .voices && section != .exports) }
    func setExplorerExpanded(_ section: ExplorerSection, _ expanded: Bool) { app.set(section.key, .bool(expanded)) }

    var outlineEntries: [ExplorerOutlineEntry] {
        guard let editor, !showsHome else { return [] }
        let words = editor.words
        let scope = editor.scopeBounds.map { $0.lowerBound..<($0.upperBound + 1) } ?? 0..<words.count
        let grid = editor.sourceGrid
        func entry(_ index: Int, _ range: Range<Int>, partID: String? = nil, recording: ProjectClock.Region? = nil, alternate: Bool = false) -> ExplorerOutlineEntry {
            let start = words[range.lowerBound].start, end = words[range.upperBound - 1].end
            let offset = recording.map { Double($0.offsetSamples) / Double(editor.recordingClock?.sampleRate ?? 48_000) } ?? 0
            let time = partID == nil ? TranscriptGutter.timecode(start) : "\(storyTakeTime(start - offset))–\(storyTakeTime(end - offset))"
            return ExplorerOutlineEntry(id: index, words: range, time: time,
                title: words[range.prefix(6)].map { editor.text($0) }.joined(separator: " "),
                pendingHunk: outlineHasPendingHunk?(range) ?? false,
                aiVoice: editor.project.voiceLab.segments.contains { $0.enabled && grid.overlaps(start, end, start: $0.replace.start, end: $0.replace.end) },
                partID: partID, recording: recording, alternateRecordingShade: alternate)
        }
        if let clip = editor.activeClip, clip.parts != nil, let ranges = clip.playPartIndices(in: words) {
            let showRecordings = editor.storyRecordingRegions.count > 1
            var previous: ProjectClock.Region?
            var alternate = false
            return zip(clip.playParts, ranges).enumerated().map { position, item in
                let region = editor.hasSeveralRecordings ? editor.recordingClock?.region(of: item.0.startWordId) : nil
                alternate = region != nil && previous == region && !alternate
                previous = region
                var result = entry(position, item.1.lowerBound..<(item.1.upperBound + 1), partID: item.0.id, recording: region, alternate: alternate)
                if !showRecordings { result.recording = nil }
                return result
            }
        }
        return TranscriptParagraphs.split(words: words).enumerated().compactMap { index, range in
            range.overlaps(scope) ? entry(index, range) : nil
        }
    }

    func scrollToOutline(_ index: Int) {
        guard let editor, let entry = outlineEntries.first(where: { $0.id == index }) else { return }
        revealTranscript(for: editor)
        if let partID = entry.partID { editor.selectedStoryPartID = partID }
        if let region = entry.recording {
            editor.chooseRecordingTranscript(.recording(region.key), scrollTo: editor.words[entry.words.lowerBound].id)
            return
        }
        editor.outlineScrollWordID = editor.words[entry.words.lowerBound].id
        editor.scopeScrollRevision += 1
    }

    func showStoryPartInTake(_ entry: ExplorerOutlineEntry) {
        guard let editor, editor.words.indices.contains(entry.words.lowerBound) else { return }
        let word = editor.words[entry.words.lowerBound]
        choose(.fullTake)
        editor.outlineScrollWordID = word.id
        editor.scopeScrollRevision += 1
        editor.select(word.id)
    }

    /// Native List primary action is double-click. Return keeps its existing Keep/Rename path.
    func pinExplorerRows(_ rows: Set<SidebarItem>) {
        guard rows.count == 1, let row = rows.first else { return }
        choose(row, byClick: true)
        if case .clip(let id) = row, let tab = tabs.open.first(where: { $0.clipID == id }) { tabs.keepOpen(tab) }
    }

    /// The row's "Rewrite Clip {n}" can act: AI editing is available (V13's `RewriteEntryPolicy.canRun`; text Rewrite
    /// needs no Voice Lab) and the clip keeps a word.
    func canRewriteExplorerClip(_ id: String) -> Bool {
        guard let editor, RewriteEntryPolicy.canRun(editable: editor.capabilities.ai, scope: .clip(id)),
              editor.storyRewriteReason(for: .clip(id)) == nil,
              !editor.isSuggestion(id) || editor.capabilities.edit,
              let clip = editor.project.edits.clips.first(where: { $0.id == id }),
              clip.parts == nil,
              let lower = editor.index(clip.startWordId), let upper = editor.index(clip.endWordId), lower <= upper else { return false }
        return editor.words[lower...upper].contains { !editor.cutWordIDs.contains($0.id) }
    }

    /// "Rewrite Clip {n}" on a row: opens the clip's tab, pins it so the session's work stays with it (a preview tab
    /// with an open Rewrite is pinned), lets go of the word selection, so the scope now is the clip as the clip bar and
    /// Edit › Rewrite read it, and runs V13's Rewrite on the clip with the clip bar's field text.
    /// A suggestion is kept first, in one undo step with no prompt, then opens exactly as a kept clip does.
    func rewriteExplorerClip(_ id: String, as tone: RewriteStripItem? = nil) {
        guard canRewriteExplorerClip(id), let editor else { return }
        if editor.isSuggestion(id), !editor.keepForRowAction(id) { return }
        choose(.clip(id))
        tabs.keepOpen(tabs.active)
        editor.selectedWordIDs = []
        editor.selectedPauseIDs = []
        // "Rewrite as ▾" (design.md §6.3.1): the chosen tone, at once; the field shows its instruction.
        if let tone { editor.rewriteAs(tone, scope: .clip(id)) } else { editor.runRewrite(scope: .clip(id)) }
    }

    /// "Export Clip…" on a row. A suggestion can export once it can be kept.
    func canExportExplorerClip(_ id: String) -> Bool {
        guard let editor else { return false }
        return editor.canExportTarget(.clip(id)) && editor.mediaExportable && (!editor.isSuggestion(id) || editor.capabilities.edit)
    }
    /// Opens the Export job on the clip; a suggestion is kept first, in one undo step with no prompt, as for Rewrite.
    func exportExplorerClip(_ id: String) {
        guard canExportExplorerClip(id), let editor else { return }
        if editor.isSuggestion(id), !editor.keepForRowAction(id) { return }
        editor.presentExport(clipIDs: [id])
    }
    /// "Captions" on a row: selects the clip and shows the Captions job for it. Changes nothing in the project.
    func captionExplorerClip(_ id: String) {
        guard let editor else { return }
        choose(.clip(id))
        choosePanelJob(.captions, for: editor)
    }
    /// "Find More Clips" on a row: one click runs Find Clips with the popover's current style when an AI is chosen, and
    /// opens the popover (which says how to choose one) when none is. New clips land in Suggested.
    var canFindMoreClips: Bool { editor.map { $0.capabilities.ai && !$0.words.isEmpty && !$0.finding } ?? false }
    func findMoreClips() {
        guard canFindMoreClips, let editor else { return }
        if editor.findConnector == nil { editor.requestFindClips(from: .sidebar) } else { editor.findClips() }
    }
}

/// Voice management remains in Settings. Only visible consent records are projected;
/// the enabled setting is required in every build, independently of Settings visibility.
struct ExplorerVoiceEntry: Identifiable, Equatable {
    let id: String
    let name: String
    let made: String
    let needsAttention: Bool
    var state: String { needsAttention ? "Needs attention" : "Ready" }
    var accessibilityLabel: String { "\(name), \(made), \(state)" }
    init(record: VoiceConsentRecord, needsAttention: Bool) {
        id = record.id; name = record.voiceName
        let date = UTCTimestamp.date(from: record.createdAt)
        let day = date?.formatted(date: .abbreviated, time: .omitted) ?? String(record.createdAt.prefix(10))
        let sources = Set(record.samples.map(\.source))
        let source = sources == ["project"] ? "video audio" : sources == ["readAloud"] ? "a read-aloud" : "recorded audio"
        made = "made \(day) from \(source)"
        self.needsAttention = needsAttention
    }
}

extension WorkspaceShell {
    var explorerShowsVoices: Bool { !showsHome && app.bool("voiceLab.enabled") }
    var explorerVoices: [ExplorerVoiceEntry] {
        guard explorerShowsVoices else { return [] }
        let session = app.voiceLabSession
        return session.visibleRecords.map { record in
            let attention = record.status != .active || session.deleting.contains(record.id)
                || session.operations.contains { $0.recordID == record.id && !$0.finished }
            return ExplorerVoiceEntry(record: record, needsAttention: attention)
        }
    }
}
