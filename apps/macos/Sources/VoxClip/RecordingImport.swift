import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VoxClipCore
import VoxClipMedia

@MainActor final class PendingSpokenRecording {
    let reference: MediaReference
    let transcriptionEditor: EditorModel
    var label: String { ProjectClock.label(reference) }
    var transcriber: InlineTranscription { transcriptionEditor.transcription }

    init(reference: MediaReference, transcriptionEditor: EditorModel) {
        self.reference = reference
        self.transcriptionEditor = transcriptionEditor
    }

    var state: String {
        guard transcriber.isRunning else { return "Not transcribed" }
        let engine = transcriber.paid ? "Transcribing with ElevenLabs" : "Transcribing on this Mac"
        guard let progress = transcriptionEditor.progressFraction else { return engine }
        return "\(engine) · \(Int((progress.clamped(to: 0...1) * 100).rounded()))%"
    }
}

struct RecordingMediaInputs: Equatable, Sendable {
    let references: [MediaReference]
    let primary: MediaReference?
    let projectURL: URL?

    init(project: Project, projectURL: URL?) {
        let keys = Set(project.media.spokenSources?.map(\.sourceKey) ?? [])
        references = project.media.additionalSources.filter { keys.contains($0.contentKey) }
        primary = keys.isEmpty ? nil : project.media.source
        self.projectURL = projectURL
    }
}

struct RecordingMediaSnapshot: Equatable {
    let inputs: RecordingMediaInputs
    let resolutions: [String: RecordingMediaResolution]
}

struct RecordingIdentityCache: Sendable {
    private struct Candidate: Hashable, Sendable {
        let path: String
        let key: String
        let expectedSize: Int64
    }

    private struct Entry: Sendable {
        let size: Int
        let modified: Date
        let resolution: RecordingMediaResolution
    }

    private var entries: [Candidate: Entry] = [:]

    mutating func check(_ url: URL, _ reference: MediaReference, reusing previous: Self = .init(),
                        checking: (URL, MediaReference) -> RecordingMediaResolution) -> RecordingMediaResolution {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let modified = values.contentModificationDate else { return checking(url, reference) }
        let candidate = Candidate(path: url.path, key: reference.contentKey, expectedSize: reference.sizeBytes)
        if let entry = previous.entries[candidate], entry.size == size, entry.modified == modified {
            entries[candidate] = entry
            return entry.resolution
        }
        let resolution = checking(url, reference)
        if resolution != .missing { entries[candidate] = Entry(size: size, modified: modified, resolution: resolution) }
        return resolution
    }

    mutating func remember(_ fresh: Self) { entries.merge(fresh.entries) { _, latest in latest } }
}

extension EditorModel {
    var recordingCompanions: [MediaReference] {
        let active = Set(recordingRegions.map(\.key))
        var seen = active
        return project.media.additionalSources.filter { seen.insert($0.contentKey).inserted }
    }

    var addRecordingReason: String? {
        if !capabilities.edit { return "This project is read-only." }
        if !transcribed { return "Transcribe the first recording before adding another." }
        if recordingRegions.count >= 6 { return "A project can have up to six spoken recordings." }
        if pendingRecording != nil || recordingImportTask != nil { return "Finish or cancel the recording you're adding first." }
        return nil
    }

    func recordingURL(_ reference: MediaReference) -> URL {
        if let url = recordingResolution(reference.contentKey)?.url { return url }
        let original = URL(fileURLWithPath: reference.absolutePath, isDirectory: false)
        if FileManager.default.fileExists(atPath: original.path) { return original }
        if let relative = reference.relativePath, let documentURL = document.fileURL {
            let candidate = documentURL.deletingLastPathComponent().appendingPathComponent(relative)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return JSONProjectStore.footageURL(original, beside: sourceURL)
    }

    var recordingMediaInputs: RecordingMediaInputs { .init(project: project, projectURL: document.fileURL) }
    var checksPrimaryRecording: Bool { project.media.spokenSources?.isEmpty == false }
    var requiresExactPrimaryLocate: Bool { !project.media.additionalSources.isEmpty }

    private func recordingResolution(_ key: String) -> RecordingMediaResolution? {
        guard let recordingMedia, recordingMedia.inputs == recordingMediaInputs else { return nil }
        return recordingMedia.resolutions[key]
    }

    var verifiedRecordingFiles: [RenderRecording] {
        let resolutions = recordingMedia?.inputs == recordingMediaInputs ? recordingMedia?.resolutions : nil
        return RenderCallerInputs.recordingFiles(project: project, primary: sourceURL, projectURL: document.fileURL,
                                                 recordingResolutions: resolutions ?? [:])
    }

    @discardableResult
    func refreshRecordingMedia(for snapshot: Project? = nil, usingLatest: Bool = false,
                               checking: @escaping @Sendable (URL, MediaReference) -> RecordingMediaResolution = JSONProjectStore.recordingIdentity) async -> [String: RecordingMediaResolution] {
        let inputs = RecordingMediaInputs(project: snapshot ?? project, projectURL: document.fileURL)
        guard let primary = inputs.primary else { return [:] }
        let isCurrent = !document.demo && inputs == recordingMediaInputs
        if isCurrent { recordingMediaRevision &+= 1 }
        let revision = recordingMediaRevision
        let previous = recordingIdentityCache
        let check = Task {
            let result: ([String: RecordingMediaResolution], RecordingIdentityCache) = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    var cache = RecordingIdentityCache()
                    func resolve(_ reference: MediaReference, beside: URL) -> RecordingMediaResolution {
                        JSONProjectStore.resolveRecording(reference, beside: beside, projectURL: inputs.projectURL) { url, reference in
                            cache.check(url, reference, reusing: previous, checking: checking)
                        }
                    }
                    let saved = URL(fileURLWithPath: primary.absolutePath, isDirectory: false)
                    let resolvedPrimary = resolve(primary, beside: saved)
                    var resolved = [primary.contentKey: resolvedPrimary]
                    for reference in inputs.references where resolved[reference.contentKey] == nil {
                        resolved[reference.contentKey] = resolve(reference, beside: resolvedPrimary.url ?? saved)
                    }
                    continuation.resume(returning: (resolved, cache))
                }
            }
            let (resolutions, cache) = result
            if isCurrent, revision == recordingMediaRevision {
                recordingMediaCheck = nil
                if !isLeaving, inputs == recordingMediaInputs {
                    recordingIdentityCache = cache
                    publishRecordingMedia(resolutions, inputs: inputs)
                }
            }
            return resolutions
        }
        if isCurrent { recordingMediaCheck = check }
        let resolutions = await check.value
        guard usingLatest, isCurrent else { return resolutions }
        while !Task.isCancelled, inputs == recordingMediaInputs, let latest = recordingMediaCheck {
            _ = await latest.value
        }
        guard inputs == recordingMediaInputs, let recordingMedia, recordingMedia.inputs == inputs else { return [:] }
        return recordingMedia.resolutions
    }

    static func failedPreviewRecordingBindings(_ bindings: [RenderRecording], inputs: RecordingMediaInputs) async -> [String: RecordingMediaResolution] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let references = [inputs.primary].compactMap { $0 } + inputs.references
                var failures: [String: RecordingMediaResolution] = [:]
                for binding in bindings {
                    guard let reference = references.first(where: { $0.contentKey == binding.key }) else { continue }
                    let resolution = JSONProjectStore.recordingIdentity(at: binding.url, matching: reference)
                    if resolution.url == nil { failures[binding.key] = resolution }
                }
                continuation.resume(returning: failures)
            }
        }
    }

    func publishFailedPreviewRecordingBindings(_ failures: [String: RecordingMediaResolution], inputs: RecordingMediaInputs) {
        guard inputs == recordingMediaInputs, let recordingMedia, recordingMedia.inputs == inputs else { return }
        recordingMediaRevision &+= 1
        recordingMediaCheck = nil
        recordingIdentityCache = RecordingIdentityCache()
        let resolutions = recordingMedia.resolutions.merging(failures) { _, failure in failure }
        publishRecordingMedia(resolutions, inputs: inputs)
    }

    private func publishRecordingMedia(_ resolutions: [String: RecordingMediaResolution], inputs: RecordingMediaInputs) {
        let checked = RecordingMediaSnapshot(inputs: inputs, resolutions: resolutions)
        guard recordingMedia != checked else { return }
        let previous = recordingMedia?.inputs == inputs ? recordingMedia?.resolutions : nil
        let bindings = (preview.installedRecordings ?? []) + pendingPreviewRecordings
        let invalidated = bindings.filter { resolutions[$0.key]?.url != $0.url }
        recordingMedia = checked
        if !invalidated.isEmpty {
            rebindRecordingPreview(invalidatedReason: invalidated.lazy.compactMap { self.recordingMissingReason($0.region) }.first)
        } else if previewRecordingRebinding {
            let restored = recordingRenderRegions().contains { region in
                previous?[region.key]?.url == nil && resolutions[region.key]?.url != nil
            }
            if restored { schedulePreviewUpdate(mediaChanged: false) }
        }
        followWaveformKey()
    }

    func recordingRenderRegions(for target: ExportTarget? = nil, in snapshot: Project? = nil) -> [ProjectClock.Region] {
        let timeline = snapshot == nil && (target == nil || target == activeExportTarget) ? renderTimeline
            : try? RenderCallerInputs.timeline(project: snapshot ?? project, clipID: target.flatMap(ExportLedger.clipID))
        guard let timeline, let clock = snapshot.map(ProjectClock.build) ?? recordingClock, clock.regions.count > 1 else { return [] }
        let starts: [Int64]
        switch timeline {
        case .legacy(let plan): starts = plan.kept.map(\.startSample)
        case .voiceLab(let plan): starts = plan.pieces.map(\.sourceStartSample)
        }
        return starts.compactMap { Int(exactly: $0).flatMap { clock.region(at: $0) } }
    }

    func recordingRenderReason(for target: ExportTarget? = nil, in snapshot: Project? = nil) -> String? {
        guard checksPrimaryRecording, recordingRegions.contains(where: { recordingIsMissing($0.key) }) else { return nil }
        return recordingRenderRegions(for: target, in: snapshot).lazy.compactMap { self.recordingMissingReason($0) }.first
    }

    func recordingIsMissing(_ key: String) -> Bool {
        if document.demo { return false }
        if key == project.media.source.contentKey, !checksPrimaryRecording { return mediaMissing }
        return recordingResolution(key)?.url == nil
    }

    func recordingIsConfirmedMissing(_ key: String) -> Bool {
        (key == project.media.source.contentKey && !checksPrimaryRecording && mediaMissing) || recordingResolution(key) == .missing
    }

    func recordingMissingReason(_ region: ProjectClock.Region) -> String? {
        guard recordingIsMissing(region.key) else { return nil }
        if (!checksPrimaryRecording && region.prefix.isEmpty) || recordingResolution(region.key) == .missing {
            return "\(region.label) is missing. Locate it to use its words."
        }
        if recordingResolution(region.key) == .changed {
            return "\(region.label) changed on disk. Locate the original to use its words."
        }
        return "Checking for the original recording."
    }

    func recordingLocateDisabledReason(_ region: ProjectClock.Region) -> String? {
        if !capabilities.writable { return "This project is read-only." }
        if !recordingIsMissing(region.key) { return "The original recording is available." }
        if (checksPrimaryRecording || !region.prefix.isEmpty) && recordingResolution(region.key) == nil { return "Checking for the original recording." }
        return nil
    }

    func removeRecordingReason(_ region: ProjectClock.Region) -> String? {
        if !capabilities.edit { return "This project is read-only." }
        let outcome = RecordingEdits.apply(.removeSpokenSource(key: region.key), project: project)
        if case .failure(let refusal) = outcome {
            for clip in project.edits.clips {
                let count = clip.playParts.filter { recordingClock?.region(of: $0.startWordId) == region }.count
                if count == 1 { return "\(scopeName(clip.id)) uses 1 part from \(region.label). Remove that part first." }
                if count > 1 { return "\(scopeName(clip.id)) uses \(count) parts from \(region.label). Remove those parts first." }
            }
            return refusal.message
        }
        return nil
    }

    func chooseRecordingFile() {
        guard addRecordingReason == nil, let url = Self.recordingFilePanel() else { return }
        addRecording(at: url)
    }

    func addRecording(at url: URL, companion: MediaReference? = nil, onThisMac: Bool = false) {
        guard addRecordingReason == nil, url.isFileURL else { return }
        recordingImportError = nil
        recordingImportTask = Task { [weak self] in
            guard let self else { return }
            defer { recordingImportTask = nil }
            do {
                let imported = try await VoxClipDocument(importing: url)
                let probe = try await AVMediaProbe().probe(url)
                try Task.checkCancellation()
                var source = imported.project.media.source
                guard source.contentKey != project.media.source.contentKey,
                      !recordingRegions.contains(where: { $0.key == source.contentKey }) else {
                    recordingImportError = "This recording is already in the transcript."
                    return
                }
                guard probe.isPlayable, probe.video != nil, probe.audio != nil, probe.durationSeconds > 0 else {
                    recordingImportError = "Choose a video with audio to add a recording."
                    return
                }
                if let companion {
                    guard companion.contentKey == source.contentKey else { throw VoxClipError.mediaMissing(ProjectClock.label(companion)) }
                    source = companion
                    source.absolutePath = url.path
                }
                source.durationSeconds = probe.durationSeconds
                source.video = probe.video
                source.audio = probe.audio
                let key = source.contentKey, cache = app.locations.cache, recent = app.recent
                let cached = await Task.detached(priority: .utility) {
                    RecordingTranscriptCache.read(key, cache: cache, recent: recent, localOnly: false)
                }.value
                try Task.checkCancellation()
                if let cached, try await commitRecording(source, transcript: cached) { return }
                var scratch = imported.project
                scratch.media.source = source
                imported.replaceProject(scratch)
                let transcribing = EditorModel(document: imported, app: app, preview: DemoPreviewEngine())
                transcribing.markRecordingMediaReady()
                let pending = PendingSpokenRecording(reference: source, transcriptionEditor: transcribing)
                transcribing.recordingTranscriptRecipient = { [weak self, weak pending] transcript in
                    guard let self, let pending, pendingRecording === pending else { return }
                    Task { [weak self, weak pending] in
                        guard let self, let pending, pendingRecording === pending else { return }
                        _ = try? await commitRecording(pending.reference, transcript: transcript, pending: pending)
                    }
                }
                pendingRecording = pending
                await pending.transcriber.open(automatic: true, onThisMac: onThisMac)
                pending.transcriber.remember = false
            } catch is CancellationError {} catch {
                recordingImportError = await app.safeError(error, context: .importMedia)
            }
        }
    }

    private func commitRecording(_ source: MediaReference, transcript: Transcript, pending: PendingSpokenRecording? = nil) async throws -> Bool {
        let label = ProjectClock.label(source)
        let original = project
        let gain = try? await RecordingLoudness.match(primary: sourceURL, project: original,
            recording: URL(fileURLWithPath: source.absolutePath, isDirectory: false), transcript: transcript)
        try Task.checkCancellation()
        guard !isLeaving, pendingRecording === pending, project.media.source.contentKey == original.media.source.contentKey else { return false }
        var base = project
        if let existing = base.media.additionalSources.firstIndex(where: { $0.contentKey == source.contentKey }) {
            base.media.additionalSources[existing] = source
        } else {
            base.media.additionalSources.append(source)
        }
        if applyRecordingEdit(.addSpokenSource(key: source.contentKey, label: nil, transcript: transcript, gainDb: gain),
                              preparing: base, message: "Added recording \(label)") {
            pendingRecording = nil
            recordingImportError = nil
            chooseRecordingTranscript(.recording(source.contentKey), announceChange: false)
            return true
        } else {
            recordingImportError = storyPartError
            return false
        }
    }

    func resetRecordingLevel(_ region: ProjectClock.Region) {
        guard capabilities.edit, let index = project.media.spokenSources?.firstIndex(where: { $0.sourceKey == region.key }),
              let gain = project.media.spokenSources?[index].gainDb, gain != 0 else { return }
        var next = project
        next.media.spokenSources?[index].gainDb = 0
        replace(next, name: "Don't match level")
    }

    func cancelRecordingImport() {
        recordingImportTask?.cancel()
        pendingRecording?.transcriber.close()
        pendingRecording = nil
    }

    func locateRecording(_ region: ProjectClock.Region) {
        guard recordingLocateDisabledReason(region) == nil else { return }
        if region.prefix.isEmpty, !requiresExactPrimaryLocate { locateMedia(); return }
        guard let url = Self.recordingFilePanel() else { return }
        Task { await relinkRecording(region, to: url) }
    }

    @discardableResult
    func relinkRecording(_ region: ProjectClock.Region, to url: URL) async -> Bool {
        let isPrimary = region.key == project.media.source.contentKey
        let source = isPrimary ? (requiresExactPrimaryLocate ? project.media.source : nil)
            : project.media.additionalSources.first(where: { $0.contentKey == region.key })
        guard capabilities.writable, let reference = source else { return false }
        return await relinkRecordingSource(reference, label: region.label, isPrimary: isPrimary, to: url)
    }

    func locateExportFootage(_ reference: MediaReference, label: String) {
        guard capabilities.writable, let url = Self.recordingFilePanel() else { return }
        Task { await relinkRecordingSource(reference, label: label, isPrimary: false, to: url) }
    }

    private func relinkRecordingSource(_ reference: MediaReference, label: String, isPrimary: Bool, to url: URL) async -> Bool {
        let projectURL = document.fileURL
        let (resolution, relative, cache) = await Task.detached(priority: .userInitiated) {
            var cache = RecordingIdentityCache()
            let resolution = cache.check(url, reference, checking: JSONProjectStore.recordingIdentity)
            return (resolution, projectURL.flatMap { JSONProjectStore.relativePath(source: url, projectURL: $0) }, cache)
        }.value
        let index = project.media.additionalSources.firstIndex(of: reference)
        guard !Task.isCancelled, capabilities.writable,
              isPrimary ? requiresExactPrimaryLocate && project.media.source == reference : index != nil else { return false }
        guard case .found = resolution else {
            recordingImportError = "Choose the original file for \(label). Your edits are safe."
            return false
        }
        var next = project
        var located = reference
        located.absolutePath = url.path
        located.relativePath = document.fileURL == projectURL ? relative : nil
        if isPrimary { next.media.source = located }
        else if let index { next.media.additionalSources[index] = located }
        let projectUnchanged = next == project
        let oldResolutions = recordingMedia?.inputs == recordingMediaInputs ? recordingMedia?.resolutions : nil
        recordingMediaRevision &+= 1
        recordingMediaCheck = nil
        recordingIdentityCache.remember(cache)
        if isPrimary, !mediaResolved { markRecordingMediaReady() }
        if isPrimary { replaceLocated(next) } else { replace(next, name: "Locate media") }
        recordingImportError = nil
        if var resolutions = oldResolutions {
            resolutions[reference.contentKey] = resolution
            publishRecordingMedia(resolutions, inputs: recordingMediaInputs)
        } else {
            await refreshRecordingMedia()
        }
        if projectUnchanged { await updatePreview(load: false) }
        return true
    }

    func openRecordingOnItsOwn(_ region: ProjectClock.Region) {
        guard !recordingIsMissing(region.key), let source = project.media.additionalSources.first(where: { $0.contentKey == region.key }) else { return }
        openMovie(recordingURL(source), app: app)
    }

    private static func recordingFilePanel() -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }
}

struct RecordingLocateButton: View {
    let editor: EditorModel
    let region: ProjectClock.Region

    var body: some View {
        let reason = editor.recordingLocateDisabledReason(region)
        Button("Locate…") { editor.locateRecording(region) }
            .disabled(reason != nil)
            .help(reason ?? "Locate the original for \(region.label).")
            .accessibilityHint(reason ?? "")
    }
}

@MainActor struct AddRecordingMenu: View {
    let editor: EditorModel

    var body: some View {
        Menu {
            ForEach(editor.recordingCompanions, id: \.contentKey) { source in
                Button("\(ProjectClock.label(source)) · in this project as B-roll") {
                    editor.addRecording(at: editor.recordingURL(source), companion: source)
                }
            }
            Button("Choose a file…") { editor.chooseRecordingFile() }
        } label: { Label("Add a recording", systemImage: "plus").font(.system(size: 11)) }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(editor.addRecordingReason != nil)
        .accessibilityHint(editor.addRecordingReason ?? "")
    }
}
