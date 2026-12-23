import Foundation
import VoxClipCore

extension EditorModel {
    var pendingDecisions: Int {
        if let chat = existingAgentChat { return chat.needsYouCount }
        return (project.agentThread?.turns ?? []).filter { $0.state != .queued }.reduce(0) { count, turn in
            count + turn.changes.filter { turn.reviewState(for: $0) == .needsYou }.count
        }
    }

    func recordDecisionChange() {
        guard app.projectSummaries.projects[project.id]?.pendingDecisionCount != pendingDecisions else { return }
        recordSummary()
    }

    func activitySummary(export: ProjectJobState? = nil, transcription: ProjectJobState? = nil) -> ProjectSummary {
        let prior = app.projectSummaries.projects[project.id]
        return ProjectSummary(projectID: project.id, title: WorkspaceShell.projectTitle(project, fileURL: document.fileURL),
                              editedDurationSeconds: editedDuration(nil), sourceDurationSeconds: sourceDuration,
                              clipCount: project.edits.clips.filter { $0.origin == .manual || $0.selected }.count,
                              pendingDecisionCount: pendingDecisions, lastOpenedAt: prior?.lastOpenedAt, lastModifiedAt: project.modifiedAt,
                              lastExportState: export ?? prior?.lastExportState ?? .none,
                              lastTranscriptionState: transcription ?? prior?.lastTranscriptionState ?? (project.transcript == nil ? .none : .succeeded),
                              hasAIVoice: containsAISpeech())
    }

    func recordSummary(opened: Bool = false, export: ProjectJobState? = nil, transcription: ProjectJobState? = nil) {
        guard !document.demo, !document.isVersion, document.fileURL != nil else { return }
        let summary = activitySummary(export: export, transcription: transcription)
        let now = Date()
        guard opened || app.projectSummaries.projects[project.id] != summary else { return }
        let change: @Sendable (inout ProjectSummaryStore) -> Void = { store in
            store.recordSave(summary)
            if opened { store.recordOpen(summary, at: now) }
        }
        change(&app.projectSummaries)
        guard let file = app.summaryFile else { return }
        let previous = app.summaryWrite
        app.summaryWrite = Task {
            await previous?.value
            try? await file.update(change)
        }
    }
}

struct ActivityLane: Identifiable {
    let kind: ProjectActivitySection.Kind
    let rows: [ShelfOccurrence]
    var id: String { kind.rawValue }
    var title: String {
        switch kind { case .needsYou: "Needs you"; case .inProgress: "In progress"; case .ready: "Ready" }
    }
    var key: String { "ui.explorer.activity." + id }
}

extension WorkspaceShell {
    var projectsView: ProjectsPanelViewMode {
        get { ProjectsPanelViewMode(rawValue: app.string("ui.explorer.view")) ?? .library }
        set {
            app.set("ui.explorer.view", .string(newValue.rawValue))
            shelfFocus = nil
            repairID = nil
        }
    }

    var activityLanes: [ActivityLane] { activityRows(query: shelfFilter.query) }

    var activitySelection: SidebarItem? {
        guard projectsView == .activity, !showsHome,
              let current = activityLanes.flatMap(\.rows).first(where: { $0.row.isOpen }) else { return nil }
        return .shelf(current.id)
    }

    private func activityRows(query: String) -> [ActivityLane] {
        var occurrences = shelfOccurrences
        let open = currentGroupedProject?.reference
        if let open { occurrences.insert(.init(row: shelfRow(open), source: "open", id: open.id), at: 0) }
        if !query.isEmpty {
            let groups = app.projectGroups.entries.map { ShelfMembership(id: $0.id, name: $0.name, ids: $0.projects.map(\.id)) }
            occurrences = ShelfSearch.match(query, occurrences.map(\.candidate), groups).map { occurrences[$0.index] }
        }
        // A file whose project ID isn't known counts by its path, as in the filter, so every missing file is listed.
        func listed(_ reference: ShelfReference) -> ShelfReference {
            reference.hasProjectID ? reference : ShelfReference(id: reference.path ?? "", path: reference.path)
        }
        let byID = Dictionary(occurrences.map { (listed($0.row.reference).id, $0) }, uniquingKeysWith: { first, _ in first })
        let input = ShelfInput(open: open.flatMap { byID[$0.id] == nil ? nil : $0 }, recent: occurrences.map { listed($0.row.reference) },
                               recentLimit: nil, groups: [], history: [], historyExpanded: true)
        let live = editor.map { ProjectActivityLive(summary: $0.activitySummary(), isTranscribing: $0.progress != nil,
                                                   isExporting: $0.exporting, isClaudeWorking: $0.existingAgentChat?.isRunning == true) }
        let sections = ProjectActivityProjection.project(input, summaries: Array(app.projectSummaries.projects.values), live: live,
                                                         files: byID.mapValues(\.row.file))
        return sections.map { section in
            ActivityLane(kind: section.kind, rows: section.rows.compactMap { reference in
                guard var occurrence = byID[reference.id] else { return nil }
                if occurrence.row.line.kind == .meta {
                    let summary = occurrence.row.isOpen ? live?.summary : app.projectSummaries.projects[reference.id]
                    if summary?.lastExportState == .failed { occurrence.row.line = ShelfLine(kind: .warning, text: "Export failed") }
                    else if summary?.lastTranscriptionState == .failed { occurrence.row.line = ShelfLine(kind: .warning, text: "Transcription failed") }
                    else if occurrence.row.isOpen, let editor, editor.exporting { occurrence.row.line = ShelfLine(kind: .job, text: "Exporting \(editor.exportPercent)%") }
                    else if occurrence.row.isOpen, live?.isClaudeWorking == true { occurrence.row.line = ShelfLine(kind: .job, text: "Claude working") }
                }
                occurrence.id = "explorer.row.activity.\(section.kind.rawValue)." + (reference.hasProjectID ? reference.id : ShelfSearch.encode(reference.id))
                return occurrence
            })
        }
    }

    var reviewWaiting: [ShelfOccurrence] {
        guard showsHome, projectsView == .library else { return [] }
        let waiting = activityRows(query: "").flatMap(\.rows).filter { $0.row.line.kind == .review && ($0.row.isOpen || $0.row.item != nil) }
        return waiting.sorted { left, right in
            if left.row.isOpen != right.row.isOpen { return left.row.isOpen }
            return (left.row.openedAt ?? left.row.item?.modified ?? .distantPast) > (right.row.openedAt ?? right.row.item?.modified ?? .distantPast)
        }
    }

    func jumpToWaitingReview(_ row: ShelfRowModel) async {
        if row.isOpen { choose(.fullTake, byClick: true) }
        else {
            guard let url = row.url else { return }
            await openRecent(url, expectedProjectID: row.reference.id)
            await started?.value
        }
        guard let editor, editor.project.id == row.reference.id, editor.pendingDecisions > 0 else { return }
        layout.chatVisible = true
        let chat = editor.agentChat
        chat.reviewTab = .changes
        if let first = chat.waitingReviewRows.first { chat.openReviewRow(first) }
        else { editor.focusedPane = .chat }
    }
}
