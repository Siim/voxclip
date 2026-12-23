import SwiftUI
import VoxClipCore

/// Explorer sections are view preferences, shared between windows; no project edit.
enum ExplorerSection: String, CaseIterable {
    case take, clips, outline, suggested, voices, exports, recent, groups, history
    var key: String { "ui.explorer.\(rawValue)" }
    var title: String { self == .history ? "Import history" : rawValue.capitalized }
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

/// One project row of the Library view (design.md §3.4): the same template for Recent, group members and import sections.
struct ShelfRowModel: Equatable {
    /// The reference as listed; `drag` carries its resolved path.
    let reference: ShelfReference
    let title: String
    var line: ShelfLine
    /// The file a click opens; nil when the project can't be opened from this row.
    let url: URL?
    /// A group or import row checks the project ID before it opens (path repair).
    var expectedProjectID: String? = nil
    var item: RecentProject? = nil
    var media: MediaStatus = .loading
    /// The open project: a click selects its Full Take.
    var isOpen = false
    var file: ShelfFileState = .available
    var openedAt: Date?
    var drag: ShelfReference { reference }

    /// "title, state", keeping the Recent rows' spoken video states.
    /// A file warning speaks first, ahead of any media state: "title, project missing". Video warnings keep the Recent rows'
    /// spoken words ("video not found"), and an unsaved reference keeps "unsaved project, unavailable".
    var spokenLabel: String {
        switch file {
        case .unsaved: return "\(title), unsaved project, unavailable"
        case .projectMissing, .projectUnreadable: return "\(title), \(line.text.lowercased())"
        case .videoMissing: return "\(title), \(MediaStatus.missing.spokenState ?? line.text.lowercased())"
        case .videoUnreadable: return "\(title), \(MediaStatus.unreadable.spokenState ?? line.text.lowercased())"
        case .available: break
        }
        if line.kind == .review || line.kind == .job { return "\(title), \(line.text.lowercased())" }
        return media.spokenState.map { "\(title), \($0)" } ?? title
    }
    /// "duration, opened day".
    @MainActor var spokenValue: String { item.map { "\(durationLabel($0.duration)), opened \(RecentProjects.relativeDay(openedAt ?? $0.modified))" } ?? "" }
}

extension WorkspaceShell {
    /// The open project's line, for Full Take and its member rows: the editor's video state, then Needs review, then the
    /// running job (transcription before export), then the meta, in the shared precedence (design.md §3.4).
    static func openProjectLine(media: MediaStatus, transcribing: Bool, fraction: Double?, exportPercent: Int?, needsReview: Bool, meta: String) -> ShelfLine {
        var file = ShelfFileState.available
        if media == .missing { file = .videoMissing } else if media == .unreadable { file = .videoUnreadable }
        var job: ShelfJob?
        if transcribing { job = .transcribing(fraction: fraction) } else if let exportPercent { job = .exporting(fraction: Double(exportPercent) / 100) }
        return ProjectShelf.status(file: file, needsReview: needsReview, job: job, meta: meta)
    }

    /// The open editor's live line.
    static func openProjectLine(_ editor: EditorModel, needsReview: Bool) -> ShelfLine {
        var exportPercent: Int?
        if case .exporting(let percent) = editor.exportRowStatus(target: .fullEdit) { exportPercent = percent }
        let meta: String = SidebarStyle.fullTakeMeta(editor)
        return openProjectLine(media: editor.mediaStatus, transcribing: editor.progress != nil, fraction: editor.progressFraction,
                               exportPercent: exportPercent, needsReview: needsReview, meta: meta)
    }

    /// Mac Home and the editor list at most 12 recent projects.
    static let shelfRecentLimit = 12

    /// Manual groups start collapsed; their state is kept per group ID, never per name.
    func shelfGroupExpanded(_ id: String) -> Bool { app.bool("ui.explorer.group.\(id)", fallback: false) }
    func setShelfGroupExpanded(_ id: String, _ expanded: Bool) { app.set("ui.explorer.group.\(id)", .bool(expanded)) }
    /// Automatic sections under Import history start expanded once Import history is open.
    func shelfHistoryExpanded(_ id: String) -> Bool { app.bool("ui.explorer.history.\(id)", fallback: true) }
    func setShelfHistoryExpanded(_ id: String, _ expanded: Bool) { app.set("ui.explorer.history.\(id)", .bool(expanded)) }

    func beginCreatingGroup() {
        renamingGroup = nil
        setExplorerExpanded(.groups, true)
        creatingGroup = true
    }

    /// Recent without the open project's file.
    var shelfRecentURLs: [URL] {
        let open = document?.fileURL?.standardizedFileURL
        return app.recent.filter { $0.standardizedFileURL != open }
    }

    /// The verified copies: the open project, then each Recent file whose read found its project.
    var shelfKnownLocations: [ShelfReference] {
        [currentGroupedProject?.reference].compactMap { $0 } + app.recent.compactMap { app.recentProjects.items[$0]?.importedProject?.reference }
    }

    /// This week and the folder · day sections, over the imports, the loaded recents and the open project.
    func shelfAutomaticSections(now: Date) -> [ProjectGroup] {
        let current = currentGroupedProject
        let recent = app.recent.compactMap { app.recentProjects.items[$0]?.importedProject }
        let projects = current.map { selected in [selected] + recent.filter { !ProjectGroups.matches(selected.reference, $0.reference) } } ?? recent
        return ProjectGroups.automatic(ProjectGroups.automaticProjects(imports: app.projectImports, recent: projects), now: now)
    }

    /// The view's rows: each section lists a project once. Only the open project leaves Recent; groups and Import history
    /// list all their members, the open one as its current-project row.
    func shelfProjection(now: Date = .now) -> ShelfProjection {
        let groups: [ShelfGroupInput] = app.projectGroups.entries.map { ShelfGroupInput(id: $0.id, name: $0.name, members: $0.projects, expanded: shelfGroupExpanded($0.id)) }
        let history: [ShelfGroupInput] = shelfAutomaticSections(now: now).map { ShelfGroupInput(id: $0.id, name: $0.name, members: $0.projects, expanded: shelfHistoryExpanded($0.id)) }
        // Recent is keyed by file; the row keeps its project ID for membership.
        let recent: [ShelfReference] = shelfRecentURLs.map { (url: URL) -> ShelfReference in
            ShelfReference(id: groupReference(for: url).id, path: url.standardizedFileURL.path)
        }
        let input = ShelfInput(open: currentGroupedProject?.reference, recent: recent, recentLimit: Self.shelfRecentLimit, groups: groups,
                               history: history, historyExpanded: explorerExpanded(.history))
        return ProjectShelf.project(input)
    }

    /// The Recent files the projection lists, in order, matched by file: two files with one project ID both show.
    func shelfRecentRowURLs(_ projection: ShelfProjection) -> [URL] {
        let byPath: [String: URL] = Dictionary(shelfRecentURLs.map { ($0.standardizedFileURL.path, $0) }, uniquingKeysWith: { first, _ in first })
        return projection.recent.compactMap { (reference: ShelfReference) -> URL? in reference.path.flatMap { byPath[$0] } }
    }

    /// A Recent row: the file opens as listed.
    func shelfRow(url: URL) -> ShelfRowModel {
        let url = url.standardizedFileURL
        let recents = app.recentProjects, item = recents.items[url]
        let summary = app.projectSummaries.projects[groupReference(for: url).id]
        let meta = item.map { ProjectShelf.meta(duration: durationLabel($0.duration), day: RecentProjects.relativeDay(summary?.lastOpenedAt ?? $0.modified), clips: $0.keptClips) } ?? ""
        return ShelfRowModel(reference: groupReference(for: url), title: ProjectShelf.title(saved: item?.title, path: url.path),
                             line: ProjectShelf.status(file: recents.fileState(url) ?? .available, needsReview: (summary?.pendingDecisionCount ?? 0) > 0, job: nil, meta: meta),
                             url: url, item: item, media: recents.status(url), file: recents.fileState(url) ?? .available, openedAt: summary?.lastOpenedAt)
    }

    /// A group or import member: its file is found by project ID; a missing or unsaved member says so and doesn't open.
    func shelfRow(_ reference: ShelfReference) -> ShelfRowModel {
        // The open project, matched by ID only: a stale path never stands for another project.
        if let current = currentGroupedProject, current.reference.id == reference.id {
            let reviewing: Bool = (editor?.pendingDecisions ?? 0) > 0
            let line: ShelfLine = editor.map { Self.openProjectLine($0, needsReview: reviewing) } ?? ShelfLine(kind: .meta, text: "")
            let fileURL: URL? = document?.fileURL
            let item: RecentProject? = fileURL.flatMap { app.recentProjects.items[$0] }
            let media: MediaStatus = editor?.mediaStatus ?? .none
            var file = ShelfFileState.available
            if media == .missing { file = .videoMissing } else if media == .unreadable { file = .videoUnreadable }
            return ShelfRowModel(reference: current.reference, title: projectTitle, line: line, url: fileURL, item: item, media: media, isOpen: true, file: file)
        }
        let cache = app.recentProjects
        let path = verifiedPath(reference) ?? reference.path
        let location = path.map { URL(fileURLWithPath: $0, isDirectory: false).standardizedFileURL }
        let loadedID = location.flatMap { cache.items[$0]?.importedProject?.reference.id }
        let verified = loadedID == reference.id ? path : nil
        switch ProjectGroups.memberFile(reference, resolvedPath: verified) {
        case .available(let path):
            let row = shelfRow(url: URL(fileURLWithPath: path, isDirectory: false))
            return ShelfRowModel(reference: ShelfReference(id: reference.id, path: path), title: row.title, line: row.line, url: row.url,
                                 expectedProjectID: reference.id, item: row.item, media: row.media, file: row.file, openedAt: row.openedAt)
        case .unsaved:
            return ShelfRowModel(reference: reference, title: ProjectShelf.title(saved: nil, path: nil),
                                 line: ProjectShelf.status(file: .unsaved, needsReview: false, job: nil, meta: ""), url: nil, file: .unsaved)
        case .missing:
            let state: ShelfFileState = loadedID != nil ? .projectMissing : location.flatMap { cache.failed[$0] } ?? .available
            // A member that is still loading can be clicked: the click reads its file and checks the project ID.
            return ShelfRowModel(reference: reference, title: ProjectShelf.title(saved: nil, path: reference.path),
                                 line: ProjectShelf.status(file: state, needsReview: false, job: nil, meta: ""), url: state == .available ? location : nil,
                                 expectedProjectID: reference.id, file: state)
        }
    }
}

extension WorkspaceShell {
    func explorerExpanded(_ section: ExplorerSection) -> Bool { app.bool(section.key, fallback: ![.voices, .exports, .history].contains(section)) }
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
        if invokeShelf(row) { return }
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
    /// "Find More Clips" on a row runs with the current note when an AI is chosen, or opens the inline form when none is.
    var canFindMoreClips: Bool { editor.map { $0.capabilities.ai && !$0.words.isEmpty && !$0.finding } ?? false }
    func findMoreClips() {
        guard canFindMoreClips, let editor else { return }
        if editor.findConnector == nil { editor.requestFindClips() } else { editor.findClips() }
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
