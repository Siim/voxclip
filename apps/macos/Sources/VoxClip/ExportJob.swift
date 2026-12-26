import SwiftUI
import Observation
import UniformTypeIdentifiers
import VoxClipCore
import VoxClipMedia

/// Per-editor job state survives view removal, tab changes and panel switches.
@MainActor @Observable final class ExportJobState {
    var checks: [String: [ClipExportReview]] = [:]
    #if DEBUG
    @ObservationIgnored var checkInputForTests: ((ExportJob, ExportCheckExpectation.Edit) -> ExportCheckInput)?
    #endif
    var isOpen = false
    var scope = ExportScope.fullVideo
    var requestedIDs: [String] = []
    var folderOverride: URL?
    var fileNamePattern = ""
    var shareTarget = "full"
    var draft = ShareCaptionDraft()
    var drafts: [String: ShareCaptionDraft] = [:]
    var copied = false
    var posting = PostingReviewState()
    var voxConvo = VoxConvoExportState()
    var timelineFiles: [URL] = []
    var timelineRunning = false
    var timelinePreparation: TimelineHandOffPreparation?
    @ObservationIgnored private(set) var captionCopyTimer: Timer?
    func captionCopied() {
        captionCopyTimer?.invalidate()
        copied = true
        let timer = Timer(timeInterval: 2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.copied = false
                self?.captionCopyTimer = nil
            }
        }
        captionCopyTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    func selectScope(_ scope: ExportScope, model: EditorModel) {
        if scope == .thisClip, requestedIDs.isEmpty {
            guard let clip = model.activeClip else { return }
            requestedIDs = [clip.id]
        }
        self.scope = scope
    }
    var opening = false
    var showsXTip = false

    func openedX() -> Bool {
        showsXTip = draft.disclosureLine != nil
        return showsXTip
    }
    func selectShareTarget(_ target: String, model: EditorModel) {
        if let previous = draft.draftTarget { draft.commit(model: model); drafts[previous] = draft }
        shareTarget = target
        if let saved = drafts[target] { draft = saved }
        else { draft.load(target: target, model: model) }
        copied = false; showsXTip = false
    }
}

@MainActor struct ExportJobView: View {
    @Bindable var model: EditorModel
    @FocusState private var captionFocused: Bool
    private var job: ExportJobState { model.exportJob }
    private var publishOffer: VoxConvoExportOffer { VoxConvoExportOffer(model: model, targets: targets) }
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if model.exporting { running }
                    else if !job.timelineFiles.isEmpty { timelineResult }
                    else if !model.exports.isEmpty { result }
                    else { setup }
                }.padding(.horizontal, CaptionsPanelMetrics.inset).padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            footer
        }
        .font(VCType.callout.font())
        .background(DesignValues.color("bg.window"))
        .accessibilityElement(children: .contain).accessibilityLabel("Export job")
        .accessibilityIdentifier("voxclip.export.job")
        .onChange(of: captionFocused) { _, focused in if !focused { job.draft.commit(model: model) } }
        .onDisappear { job.draft.commit(model: model) }
    }
    private var running: some View {
        VStack(alignment: .leading, spacing: 12) {
            if job.timelineRunning {
                ProgressView("Saving editable timelines…")
            } else if let progress = job.voxConvo.progress {
                ProgressView(progress)
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { context in Text(model.exportStatus(at: context.date)) }
                ProgressView(value: Double(model.exportPercent) / 100).accessibilityLabel("Export progress")
                Text(model.exportProgress?.phase.rawValue.capitalized ?? "Preparing…").foregroundStyle(.secondary)
            }
            Button("Cancel") { model.exportTask?.cancel() }.accessibilityIdentifier("voxclip.export.cancel")
                .disabled(job.voxConvo.finalPost)
        }
    }
    private var timelineResult: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Editable timelines saved", systemImage: "checkmark.circle.fill").foregroundStyle(DesignValues.color("status.success"))
            ForEach(job.timelineFiles, id: \.self) { file in Text(file.lastPathComponent).draggable(file) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(job.timelineFiles) }
            if let error = model.exportError { InlineNotice(text: error) }
        }
    }
    private var result: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Exported", systemImage: "checkmark.circle.fill").foregroundStyle(DesignValues.color("status.success"))
            ForEach(model.exports, id: \.outputURL) { result in
                HStack { Image(systemName: "film"); Text(result.outputURL.lastPathComponent).lineLimit(1).truncationMode(.middle); Spacer(); Text(timecode(result.durationSeconds)).font(DesignValues.mono()) }.draggable(result.outputURL)
            }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(model.exports.map(\.outputURL)) }
            ForEach(model.exportClipIDs, id: \.self) { id in
                ForEach(job.checks[id] ?? []) { review in
                    ExportSelfCheckRows(review: review, centreCaptions: model.exportCaptionFix(review, clipID: id))
                }
            }
            VoxConvoExportReview(model: model)
            PostingHelpReview(model: model)
            DisclosureGroup("Share to X or LinkedIn…", isExpanded: model.app.boolBinding("ui.export.shareExpanded")) { shareControls.padding(.top, 8) }
            if let error = model.exportError { InlineNotice(text: error) }
        }
    }
    private var shareControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Caption for", selection: Binding(get: { job.shareTarget }, set: { job.selectShareTarget($0, model: model) })) {
                ForEach(model.exports, id: \.outputURL) { result in
                    let index = model.exports.firstIndex(where: { $0.outputURL == result.outputURL }) ?? 0
                    let target = model.exportClipIDs.indices.contains(index) ? model.exportClipIDs[index] : "full"
                    Text(target == "full" ? "Full edit" : model.scopeName(target)).tag(target)
                }
            }
            TextEditor(text: Binding(get: { job.draft.captionDraft }, set: { job.draft.edit($0); job.copied = false }))
                .focused($captionFocused).frame(height: 90).border(DesignValues.color("line.default"))
                .accessibilityLabel("Caption")
            if job.draft.disclosureLine != nil {
                Toggle("Add 'AI MODIFIED' line to the post", isOn: Binding(get: { job.draft.addDisclosure }, set: { job.draft.setDisclosure($0); job.copied = false }))
                    .accessibilityIdentifier("voxclip.export.postDisclosure")
                Text("Your video still shows the AI MODIFIED label.").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            HStack {
                if let weight = ShareText.weight(job.draft.captionDraft) { Text("\(weight)/280 X").foregroundStyle(weight > 280 ? DesignValues.color("status.warning") : Color.secondary) }
                Text("\(job.draft.captionDraft.unicodeScalars.count)/3,000 LinkedIn").foregroundStyle(.secondary)
            }.font(.system(size: 11, design: .monospaced))
            HStack {
                Button(job.copied ? "Caption copied." : "Copy caption") { copyText(job.draft.captionDraft); job.draft.commit(model: model); job.captionCopied(); model.announce("Caption copied.") }
                Button("Open X") { openShare("x") }.disabled(job.opening)
                Button("Open LinkedIn") { openShare("linkedin") }.disabled(job.opening)
            }
            if job.showsXTip { InlineNotice(text: ShareDisclosure.xMadeWithAITip) }
            Text("VoxClip copies the caption and reveals the file. Add the video in the browser; nothing is posted automatically.").font(.system(size: 11)).foregroundStyle(.secondary)
        }.onAppear { if job.draft.draftTarget == nil { job.selectShareTarget(model.exportClipIDs.first ?? "full", model: model) } }
    }
    private var setup: some View {
        VStack(alignment: .leading, spacing: VCTokens.spacingGroupGap) {
            CaptionPropertyRow("What", marker: "export.what") {
                Picker("What", selection: Binding(get: { job.scope }, set: { job.selectScope($0, model: model) })) {
                    if !model.exportTargets(.thisClip, requestedIDs: job.requestedIDs).isEmpty { exportOption(.thisClip) }
                    exportOption(.allClips)
                    exportOption(.fullVideo)
                }.labelsHidden().accessibilityLabel("What")
            }
            Text("ASPECT").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            Text("Reframed on your face, preview above").font(.system(size: 11)).foregroundStyle(.secondary)
            Picker("Aspect", selection: binding(\.aspect)) { Text("9:16").tag(AspectRatio.portrait); Text("1:1").tag(AspectRatio.square); Text("16:9").tag(AspectRatio.landscape); Text("Original").tag(AspectRatio.source) }.pickerStyle(.segmented)
            Divider()
            CaptionPropertyRow("Captions", marker: "export.captions") {
                Toggle("Burn in captions", isOn: Binding(get: { model.activeCaptions.styleId != "off" }, set: { model.setCaptionsEnabled($0) })).toggleStyle(.switch)
            }
            CaptionPropertyRow("Style", marker: "export.style") {
                Picker("Caption style", selection: Binding(get: { model.activeCaptions.styleId }, set: { model.setStyle($0) })) { Text("Off").tag("off"); ForEach(model.app.styles, id: \.id) { Text($0.name).tag($0.id) } }.labelsHidden().accessibilityLabel("Caption style")
            }
            Toggle("Also save .srt", isOn: binding(\.srt)).help(model.graphicsLeftOutNotice(targets) ?? "")
            CaptionPropertyRow("Quality", marker: "export.quality") {
                Picker("Quality", selection: binding(\.quality)) { Text("Standard").tag(ExportQuality.standard); Text("High").tag(ExportQuality.high) }.pickerStyle(.segmented).labelsHidden().accessibilityLabel("Quality")
            }
            Text("\(output.size.width) × \(output.size.height) · \(output.fps.formatted()) fps").font(.system(size: 11)).foregroundStyle(.secondary)
            Divider()
            CaptionPropertyRow("Save to", marker: "export.folder") {
                Text(folder.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")).lineLimit(1).truncationMode(.middle).help(folder.path).accessibilityLabel("Save to").accessibilityValue(folder.path)
                Button("Choose…") { chooseFolder() }.accessibilityLabel("Choose export folder")
            }
            CaptionPropertyRow("File name", marker: "export.name") {
                TextField("File name", text: Binding(get: { job.fileNamePattern }, set: { job.fileNamePattern = $0 })).accessibilityLabel("File name pattern")
            }
            Text("{project} · {clip} · {aspect} · .mp4").font(.system(size: 11)).foregroundStyle(.secondary)
            timelineHandOff
            publishOffer
            if let disclosure = model.exportDisclosure(targets) { Label(disclosure, systemImage: "waveform").font(.system(size: 11)).accessibilityIdentifier("voxclip.export.aiNotice") }
            if let note = model.captionError { InlineNotice(text: note) }
            if let error = model.exportError { InlineNotice(text: error) }
        }
    }
    private var timelineHandOff: some View {
        let selection = model.timelineHandOffSelection(targets, folder: folder)
        let reason = model.timelineExportUnavailable(selection)
        return VStack(alignment: .leading, spacing: 4) {
            Button("Save editable timeline (.fcpxml)") { model.beginTimelineExport(selection) }
                .disabled(reason != nil).help(reason ?? "Open in Final Cut Pro or DaVinci Resolve")
                .accessibilityIdentifier("voxclip.export.fcpxml")
            Text(reason ?? ["Keep the timeline and any companion media together. It isn’t a video to share.", model.graphicsLeftOutNotice(targets)]
                .compactMap { $0 }.joined(separator: " "))
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }.task(id: selection) { await model.prepareTimelineExport(selection) }
            .onDisappear { job.timelinePreparation = nil }
    }
    private var footer: some View {
        let approval = publishOffer.approval
        let aspects = approval == nil ? model.exportEntryAspects : nil
        let blockers = model.exportBlockers(targets, aspects: aspects)
        let startReason = model.exportStartReason(targets: targets, aspects: aspects)
        let reason: String? = if let first = blockers.first { first.reason }
            else if model.exportJob.voxConvo.running { EditorModel.voxConvoPostPendingReason }
            else if let recording = model.exportRecordingReason(targets) { recording }
            else if model.pendingExportLine != nil, !model.canExportTargets(targets) { model.exportUnavailable ?? "Choose clips to export." }
            else { nil }
        return VStack(alignment: .leading, spacing: 8) {
            Divider()
            if !model.exporting && model.exports.isEmpty && job.timelineFiles.isEmpty {
                Text(model.exportEstimate(targets)).font(.system(size: 11)).foregroundStyle(.secondary)
                if blockers.isEmpty, let reason {
                    Text(reason).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                ForEach(Array(blockers.enumerated()), id: \.offset) { _, blocker in
                    Text(blocker.reason).font(.system(size: 11)).foregroundStyle(.secondary)
                    if let fix = blocker.fix { Button(fix) { model.fixExportBlocker(blocker) } }
                }
                if let line = model.pendingExportLine {
                    Text(line).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                let title = model.exportPrimaryTitle(targets, aspects: aspects, publish: approval)
                Button { model.beginExport(targets: targets, folder: folder, aspects: aspects, publish: approval) } label: { Text(title).frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel(model.exportAccessibleName(title, targets: targets))
                    .accessibilityIdentifier("voxclip.export.primary").disabled(startReason != nil)
                    .help(startReason ?? "").accessibilityHint(startReason ?? "")
                Button("Cancel") { model.finishExportJob() }
            } else if !model.exporting {
                if model.exportError != nil, job.timelineFiles.isEmpty {
                    ForEach(Array(blockers.enumerated()), id: \.offset) { _, blocker in
                        Text(blocker.reason).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Button("Try again") { model.beginExport(targets: targets, folder: folder, aspects: aspects) }
                        .disabled(startReason != nil)
                        .help(startReason ?? "").accessibilityHint(startReason ?? "")
                }
                Button("Done") { model.finishExportJob() }.accessibilityIdentifier("voxclip.export.done").disabled(job.voxConvo.running)
            }
        }.padding(.horizontal, CaptionsPanelMetrics.inset).padding(.bottom, VCTokens.spacingGroupGap)
    }
    private func exportOption(_ scope: ExportScope) -> some View {
        let options = model.exportTargets(scope, requestedIDs: job.requestedIDs)
        let reason = model.exportRecordingReason(options)
        return Text(model.exportScopeLabel(scope, requestedIDs: job.requestedIDs))
            .tag(scope).disabled(options.isEmpty || reason != nil).help(reason ?? "").accessibilityHint(reason ?? "")
    }
    private var targets: [ExportTarget] { model.exportTargets(job.scope, requestedIDs: job.requestedIDs) }
    private var output: OutputSpec { ExportFingerprint.output(model.project) }
    private var folder: URL { model.exportPanelFolder }
    private func binding<Value>(_ key: WritableKeyPath<ProjectExport, Value>) -> Binding<Value> { Binding(get: { model.project.export[keyPath: key] }, set: { value in var project = model.project; project.export[keyPath: key] = value; model.replace(project, name: "Change export options") }) }
    private func chooseFolder() {
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true; panel.directoryURL = folder
        if panel.runModal() == .OK, let url = panel.url { job.folderOverride = nil; var project = model.project; project.export.folder = url.path; model.replace(project, name: "Change export folder") }
    }
    private func openShare(_ destination: String) {
        guard !job.opening else { return }
        job.draft.commit(model: model)
        let caption = job.draft.captionDraft, line = job.draft.addDisclosure ? job.draft.disclosureLine : nil
        copyText(caption); NSWorkspace.shared.activateFileViewerSelecting(model.exports.map(\.outputURL)); job.opening = true
        if destination == "x", job.openedX() { model.announce(ShareDisclosure.xMadeWithAITip) }
        Task {
            defer { job.opening = false }
            do {
                guard let url = try await Task.detached(priority: .userInitiated, operation: { try ShareText.url(destination, caption: caption, disclosureLine: line) }).value,
                      ShareText.allowsOpening(url) else { return }
                NSWorkspace.shared.open(url)
            } catch { model.exportError = await model.app.safeError(error, context: .share) }
        }
    }
}

@MainActor struct ShareCaptionDraft {
    private(set) var draftTarget: String?
    private(set) var captionDraft = ""
    private(set) var edited = false
    private(set) var disclosureLine: String?
    private(set) var addDisclosure = false
    mutating func load(target: String, model: EditorModel) {
        draftTarget = target; disclosureLine = model.shareDisclosureLine(target); edited = false; addDisclosure = false
        captionDraft = Self.removingLine(disclosureLine, from: SharePostText.capCaption(model.shareCaption(target)))
        // A track's licence asks for its credit in the post (music.md §5); appended once, kept if the user edits around it.
        captionDraft = SharePostText.capCaption(MusicCredits.postText(captionDraft, music: model.musicCredit(for: target)))
    }
    mutating func edit(_ value: String) {
        captionDraft = SharePostText.capCaption(value); edited = true
        if addDisclosure, let line = disclosureLine, !ShareDisclosure.isPresent(captionDraft, line: line) { addDisclosure = false }
    }
    mutating func setDisclosure(_ enabled: Bool, format: (String, String?) throws -> String = { try SharePostText.fieldText($0, line: $1) }) {
        addDisclosure = enabled && disclosureLine != nil
        let base = Self.removingLine(disclosureLine, from: captionDraft)
        let line = addDisclosure ? disclosureLine : nil
        // If the shared text rules cannot load, keep the user's opt-in honest. The
        // uncut caption is still available to copy or open in LinkedIn.
        captionDraft = (try? format(base, line)) ?? (line.map { base + "\n\n" + $0 } ?? base)
        edited = true
    }
    private static func removingLine(_ line: String?, from text: String) -> String {
        guard let line, text.contains(line) else { return text }
        return text.replacingOccurrences(of: line, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    mutating func commit(model: EditorModel) {
        guard edited, let target = draftTarget, !model.exports.isEmpty else { return }
        edited = false
        guard target == "full" || model.project.edits.clips.contains(where: { $0.id == target }) else { return }
        guard captionDraft != model.shareCaption(target) else { return }
        var project = model.project; project.share.captions[target] = captionDraft
        model.replace(project, name: "Edit share caption")
    }
}

enum ExportSelection {
    static func targets(requestedIDs: [String], selectedClips: [String]?) -> [ExportTarget] {
        if !requestedIDs.isEmpty { return requestedIDs.map(ExportTarget.clip) }
        return selectedClips?.map(ExportTarget.clip) ?? [.fullEdit]
    }
    static func folder(_ path: String) -> URL { URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL }
    static func baseName(_ value: String) -> String {
        let safe = String(value.components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ ")).inverted).joined(separator: "-").trimmingCharacters(in: .whitespaces).prefix(100))
        return safe.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) } ? safe : "VoxClip-export"
    }
    static func destination(base: String, folder: URL, writeSRT: Bool, fileExtension: String = "mp4", reserved: Set<String> = []) -> URL {
        var url = folder.appendingPathComponent(base).appendingPathExtension(fileExtension)
        var suffix = 2
        while reserved.contains(url.lastPathComponent.lowercased()) || FileManager.default.fileExists(atPath: url.path) || writeSRT && FileManager.default.fileExists(atPath: url.deletingPathExtension().appendingPathExtension("srt").path) {
            url = folder.appendingPathComponent("\(base) \(suffix)").appendingPathExtension(fileExtension)
            suffix += 1
        }
        return url
    }
}

enum ShareText {
    static func allowsOpening(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && ["x.com", "www.linkedin.com"].contains(url.host?.lowercased() ?? "")
    }
    /// nil only when shared/data/share-text.json failed the launch check, which Home already reports.
    static func weight(_ text: String) -> Int? { try? SharePostText.xWeight(text) }
    /// X truncation keeps the disclosure line whole and last (voice-lab.md §11.3); LinkedIn gets the caption as it is.
    static func url(_ destination: String, caption: String, disclosureLine: String?) throws -> URL? {
        let text = try destination == "x" ? SharePostText.composerText(caption, destination: .x, disclosureLine: disclosureLine) : caption
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let encoded = text.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: destination == "x" ? "https://x.com/intent/post?text=\(encoded)" : "https://www.linkedin.com/feed/?shareActive=true&text=\(encoded)")
    }
}

extension EditorModel {
    /// The disclosure line for a share target, from the plan its export rendered (voice-lab.md §11.1, §11.3), as Windows
    /// reads it from the job snapshot; nil when that render had no enabled AI segment. Edits made during or after the
    /// export don't change it, because the shared file is the one that was rendered.
    func shareDisclosureLine(_ target: String) -> String? { exportDisclosureLines[target] }
    /// Records the disclosure of the plan a target's export rendered, for the share text.
    func recordShareDisclosure(_ target: ExportTarget, disclosure: VoiceLabDisclosurePlan?) {
        exportDisclosureLines[ExportLedger.targetID(target)] = disclosure?.postText
    }
    func shareCaption(_ target: String) -> String {
        if let saved = project.share.captions[target] { return saved }
        let clip = project.edits.clips.first { $0.id == target }
        let lower = clip.flatMap { index($0.startWordId) } ?? 0, upper = clip.flatMap { index($0.endWordId) } ?? max(0, words.count - 1)
        guard lower <= upper else { return clip?.title ?? "" }
        let kept = words.enumerated().filter { (lower...upper).contains($0.offset) && !project.edits.cutWordIds.contains($0.element.id) }.map { text($0.element) }
        var sentence: [String] = []
        var ended = false
        for word in kept.prefix(40) { sentence.append(word); if let last = word.last, ".?!…".contains(last) { ended = true; break } }
        let first = sentence.joined(separator: " ") + (!ended && !sentence.isEmpty ? "…" : "")
        return [clip?.title, first].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
    static let voxConvoPostPendingReason = "Wait for the VoxConvo post to finish."
    static let exportAlreadyRunningReason = "An export is already running."

    /// Why an export of `targets` in `aspects` cannot start now, or nil when `beginExport` will run it.
    /// Every Mac export control asks this same question so buttons can't drift from `beginExport` (#146).
    func exportStartReason(targets: [ExportTarget], aspects: [AspectRatio]? = nil,
                           ignoringBlockerRules: Set<String> = []) -> String? {
        if exporting { return Self.exportAlreadyRunningReason }
        if exportJob.voxConvo.running { return Self.voxConvoPostPendingReason }
        let shapes = exportShapes(aspects)
        if let blocker = exportBlockers(targets, aspects: shapes).first(where: { !ignoringBlockerRules.contains($0.rule) }) {
            return blocker.reason
        }
        if let reason = exportRecordingReason(targets) { return reason }
        guard mediaExportable, canExportTargets(targets) else {
            return exportUnavailable ?? (targets.isEmpty ? "Choose clips to export." : "Keep at least one word before exporting.")
        }
        return nil
    }

    /// Renders `targets` into `folder`, each in the project's aspect, or in each of `aspects` (Make it postable's one
    /// click exports the clip style's shapes).
    /// `postTexts` (by clip id) are written beside each of that clip's videos as `<video name>.txt`. With `keepGoing`
    /// (Claude mode's Export all) a file that fails is named in `exportFileFailures` and the rest still render.
    func beginExport(targets: [ExportTarget], folder: URL, aspects: [AspectRatio]? = nil, postTexts: [String: String] = [:], keepGoing: Bool = false,
                     checkExports: Bool = true, publish: VoxConvoExportState.Approval? = nil) {
        guard exportStartReason(targets: targets, aspects: aspects) == nil else { return }
        let shapes = exportShapes(aspects)
        if pendingExportLine != nil {
            do {
                // Keeping the turns is a chat decision: the chat's passing line from before it goes (#114 I5). Running rows
                // stay whole (#112).
                let kept = try AgentTurns.keepAll(project, pinned: agentChat.pinnedTurnIDs)
                guard agentChat.decide({ replace(kept, name: "Keep All"); return pendingExportLine == nil }) else { return }
            } catch {
                exportError = "Couldn’t keep the pending turns. Your edits are all here."
                return
            }
        }
        // A new render has a new disclosure snapshot. Keep an edited caption, then
        // lazily load fresh drafts (and the off-default opt-in) from its result.
        exportJob.draft.commit(model: self)
        exportJob.draft = ShareCaptionDraft(); exportJob.drafts = [:]
        let posting = PostingReviewState()
        exportJob.posting = posting
        let voxConvo = VoxConvoExportState()
        exportJob.voxConvo = voxConvo
        exportJob.shareTarget = targets.compactMap { if case .clip(let id) = $0 { return id }; return nil }.first ?? "full"
        exportJob.copied = false; exportJob.showsXTip = false
        let renderSnapshot = renderSnapshot()
        let labelPosition = app.voiceLabLabelPosition
        let snapshot = renderSnapshot.project
        let pattern = exportJob.fileNamePattern.isEmpty ? app.string("export.fileNamePattern", fallback: "{project}-{clip}-{aspect}") : exportJob.fileNamePattern
        let openFolderAfter = app.bool("export.openFolderAfter", fallback: false)
        exportError = nil; exports = []; exportDisclosureLines = [:]; exportFileFailures = []; exporting = true; exportStartedAt = Date(); exportIndex = 1
        exportClipIDs = targets.compactMap { if case .clip(let id) = $0 { id } else { nil } }
        let jobs = targets.flatMap { target in shapes.map { (target, $0) } }
        exportTotal = jobs.count
        activeExportKey = jobs.first.map { ExportLedger.key($0.0, aspect: $0.1) }
        var targetNames: [String: String] = [:]
        for target in targets {
            switch target {
            case .fullEdit: targetNames["full"] = "Full Take"
            case .clip(let id): targetNames[id] = scopeName(id)
            }
        }
        let total = jobs.count
        announce(total == 1 ? "Exporting 1 video" : "Exporting \(total) videos")
        exportTask = Task { [weak self] in
            guard let self else { return }
            defer { exporting = false; exportProgress = nil; activeExportKey = nil }
            await app.log.write(LogEntry(level: .info, category: "export", message: "start targets=\(targets.count)"))
            var attempt: ExportRecord?
            do {
                if exportBlockedAsDemo { throw VoxClipError.notImplemented("synthetic-preview-only") }
                for (position, (target, aspectRatio)) in jobs.enumerated() {
                    try Task.checkCancellation()
                    do {
                        var shaped = snapshot
                        shaped.export.aspect = aspectRatio
                        let shapedRender = EditorRenderSnapshot(project: shaped, state: renderSnapshot.state, plan: renderSnapshot.plan,
                                                                reduceMotion: renderSnapshot.reduceMotion)
                        exportIndex = position + 1
                        let key = ExportLedger.key(target, aspect: shaped.export.aspect)
                        activeExportKey = key
                        failedExports[key] = nil
                        exportProgress = nil
                        let targetName = targetNames[ExportLedger.targetID(target)] ?? "Full Take"
                        attempt = app.exportLedger.entry(projectID: shaped.id, targetID: ExportLedger.targetID(target), aspect: shaped.export.aspect)
                            ?? ExportRecord(projectID: shaped.id, targetID: ExportLedger.targetID(target), exportedAt: Date(),
                                planFingerprint: "", styleId: shaped.captionSettings(forClip: ExportLedger.clipID(target)).styleId, aspect: shaped.export.aspect, outputPath: "", targetName: targetName)
                        attempt?.failed = true
                        attempt?.retryFolder = folder.path
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        let render = try await renderRequest(target: target, snapshot: shapedRender, labelPosition: labelPosition)
                        let fingerprint = try ExportFingerprint.value(shaped, target: target, labelPosition: labelPosition)
                        let name: String
                        switch target { case .fullEdit: name = "full"; case .clip(let id): name = shaped.edits.clips.first { $0.id == id }?.title ?? "clip" }
                        let aspect = shaped.export.aspect.rawValue.replacingOccurrences(of: ":", with: "x")
                        let base = ExportSelection.baseName(pattern.replacingOccurrences(of: "{project}", with: shaped.title ?? "Untitled").replacingOccurrences(of: "{clip}", with: name).replacingOccurrences(of: "{aspect}", with: aspect).replacingOccurrences(of: ".mp4", with: ""))
                        let url = ExportSelection.destination(base: base, folder: folder, writeSRT: shaped.export.srt)
                        guard url.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path else { throw VoxClipError.exportFailed("invalid destination") }
                        let srt = shaped.export.srt ? url.deletingPathExtension().appendingPathExtension("srt") : nil
                        // A clip's cover (ADR-R48) is written beside it as <name>-cover.jpg and embedded as its cover art.
                        let clipID: String? = if case .clip(let id) = target { id } else { nil }
                        let job = ExportJob(target: target, render: render, aspect: shaped.export.aspect, quality: shaped.export.quality, outputURL: url,
                                            writeSRT: shaped.export.srt, srtURL: srt, cover: ExportCover.forClip(clipID, in: shaped, render: render))
                        let result = try await exporter.export(job) { [weak self] value in Task { @MainActor in
                            guard let self, self.activeExportKey == key else { return }
                            let previousFraction: Double = self.exportProgress?.fraction ?? 0
                            let currentFraction: Double = value.fraction ?? 0
                            let previousQuarter: Double = previousFraction * 4
                            let currentQuarter: Double = currentFraction * 4
                            let before = Int(previousQuarter), after = Int(currentQuarter)
                            self.exportProgress = value
                            if after > before, after < 4 { self.announce("Rendering \(self.exportIndex) of \(total) · \(after * 25)%") }
                        } }
                        exports.append(result)
                        posting.record(target, name: targetName, result: result, render: render, snapshot: shapedRender)
                        if let loudness = result.loudness {
                            await app.log.write(LogEntry(level: .info, category: "export", message: loudness.logLine))
                        }
                        if case .clip(let id) = target, let text = postTexts[id], !text.isEmpty {
                            let note = result.outputURL.deletingPathExtension().appendingPathExtension("txt")
                            do { try Data(text.utf8).write(to: note, options: .atomic) }
                            catch {
                                await app.logFailure(error, context: .export)
                                exportFileFailures.append("\(note.lastPathComponent): the post text couldn't be saved.")
                            }
                        }
                        recordShareDisclosure(target, disclosure: render.voiceLab?.prepared.disclosure)
                        try app.exportLedger.record(ExportRecord(projectID: shaped.id, targetID: ExportLedger.targetID(target), exportedAt: Date(),
                            planFingerprint: fingerprint, styleId: shaped.captionSettings(forClip: ExportLedger.clipID(target)).styleId, aspect: shaped.export.aspect, outputPath: result.outputURL.path,
                            targetName: targetName, durationSeconds: result.durationSeconds, width: result.width, height: result.height,
                            byteSize: (try? result.outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init),
                            planFingerprintVersion: ExportFingerprint.version(for: shaped)))
                        attempt = nil
                        activeExportKey = nil
                        if checkExports, let clipID, FileManager.default.fileExists(atPath: result.outputURL.path) {
                            await checkClipExport(result.outputURL, job: job, clipID: clipID, project: shaped)
                        }
                        if total == 1, let publish {
                            voxConvo.capture(publish, target: target, fingerprint: fingerprint, result: result, render: render, snapshot: shapedRender)
                        }
                    } catch let error where keepGoing && !Self.isExportCancellation(error) {
                        // Export all: name this file and go on with the next one.
                        if let key = activeExportKey { failedExports[key] = folder }
                        if let failed = attempt { try? app.exportLedger.record(failed) }
                        attempt = nil; activeExportKey = nil
                        let message = await app.safeError(error, context: .export, messageContext: "export")
                        let name = targetNames[ExportLedger.targetID(target)] ?? "Full Take"
                        exportFileFailures.append("\(name) · \(aspectRatio.rawValue): " + (message.isEmpty ? "couldn't be saved." : message))
                    }
                }
                await app.log.write(LogEntry(level: .info, category: "export", message: "success targets=\(exports.count)"))
                let failures = exportFileFailures.filter { !$0.hasSuffix("the post text couldn't be saved.") }.count
                recordSummary(export: failures > 0 ? .failed : .succeeded)
                announce((failures > 0 ? "Saved \(exports.count) of \(total) videos" : "Saved \(exports.count) video\(exports.count == 1 ? "" : "s")") + " to \(FileManager.default.displayName(atPath: folder.path))")
                if openFolderAfter { NSWorkspace.shared.activateFileViewerSelecting(exports.map(\.outputURL)) }
                if !Task.isCancelled, voxConvo.finished != nil { await postVoxConvo(voxConvo) }
            } catch is CancellationError {
                if let key = activeExportKey { failedExports[key] = folder }
                if let attempt {
                    do { try app.exportLedger.record(attempt) }
                    catch { await app.log.write(LogEntry(level: .error, category: "export", message: "Could not save failed export state")) }
                }
                await app.log.write(LogEntry(level: .info, category: "export", message: "cancelled"))
            } catch VoxClipError.cancelled {
                if let key = activeExportKey { failedExports[key] = folder }
                if let attempt {
                    do { try app.exportLedger.record(attempt) }
                    catch { await app.log.write(LogEntry(level: .error, category: "export", message: "Could not save failed export state")) }
                }
                await app.log.write(LogEntry(level: .info, category: "export", message: "cancelled"))
            } catch {
                if let key = activeExportKey { failedExports[key] = folder }
                if let attempt {
                    do { try app.exportLedger.record(attempt) }
                    catch { await app.log.write(LogEntry(level: .error, category: "export", message: "Could not save failed export state")) }
                }
                exportError = await app.safeError(error, context: .export, messageContext: "export")
                recordSummary(export: .failed)
                if let exportError, !exportError.isEmpty { announce(exportError) }
            }
        }
    }

    private func checkClipExport(_ url: URL, job: ExportJob, clipID: String, project: Project) async {
        var report: ExportCheckReport?
        do {
            var state = try EditState(project: project)
            state?.activeClipId = clipID
            let edit = try ExportCheckExpectation.edit(render: job.render, state: state)
            report = try await fileExportCheck(url, job: job, project: project, edit: edit)
        } catch is CancellationError { return }
        catch { await app.logFailure(error, context: .export) }
        guard !Task.isCancelled else { return }
        let row = ClipExportReview(url: url, aspect: job.aspect, report: report,
            captionPosition: Self.exportCaptionPosition(project, aspect: job.aspect))
        exportJob.checks[clipID, default: []].removeAll { $0.aspect == job.aspect }
        exportJob.checks[clipID, default: []].append(row)
    }

    private func fileExportCheck(_ url: URL, job: ExportJob, project: Project, edit: ExportCheckExpectation.Edit) async throws -> ExportCheckReport {
        #if DEBUG
        if let input = exportJob.checkInputForTests { return ExportCheck.run(input(job, edit)) }
        #endif
        let hearing = if let shared = app.shared {
            await ExportChecker.localHearing(transcript: project.transcript, locations: app.locations, shared: shared)
        } else { nil as ExportChecker.Hearing? }
        let scratch = app.locations.root.appendingPathComponent("Scratch/export-check", isDirectory: true)
        return try await ExportChecker(hearing: hearing, scratch: scratch)
            .check(export: url, render: job.render, edit: edit, loudness: job.loudness).report
    }

    private static func exportCaptionPosition(_ project: Project, aspect: AspectRatio) -> CaptionPosition? {
        project.captions.positionByAspect[aspect.rawValue] ?? project.captions.position
    }

    func exportCaptionFix(_ review: ClipExportReview, clipID: String) -> (() -> Void)? {
        let centre = CaptionPosition(x: 0.5, y: 0.5)
        let targets: [ExportTarget] = [.clip(clipID)]
        let aspects = [review.aspect]
        guard capabilities.edit,
              project.edits.clips.contains(where: { $0.id == clipID }),
              review.captionPosition != centre, review.captionPosition == Self.exportCaptionPosition(project, aspect: review.aspect),
              exportStartReason(targets: targets, aspects: aspects, ignoringBlockerRules: ["caption_band"]) == nil else { return nil }
        return { [weak self] in
            guard let self, capabilities.edit,
                  review.captionPosition == Self.exportCaptionPosition(project, aspect: review.aspect),
                  exportStartReason(targets: targets, aspects: aspects, ignoringBlockerRules: ["caption_band"]) == nil else { return }
            var revised = project
            CaptionFineTuning.position(&revised.captions, aspect: review.aspect, point: centre)
            replace(revised, name: "Centre captions")
            beginExport(targets: targets, folder: review.url.deletingLastPathComponent(), aspects: aspects)
        }
    }
    nonisolated static func isExportCancellation(_ error: any Error) -> Bool {
        FailureDiagnostic.isCancellation(error)
    }
    func exportStatus(at now: Date) -> String {
        let total = max(1, exportTotal ?? exportClipIDs.count)
        guard let fraction = exportProgress?.fraction, fraction > 0, let started = exportStartedAt else { return "Rendering \(exportIndex) of \(total) · preparing…" }
        let completed = (Double(max(0, exportIndex - 1)) + min(1, fraction)) / Double(total)
        let remaining = max(0, now.timeIntervalSince(started) * (1 - completed) / completed)
        return "Rendering \(exportIndex) of \(total) · \(Int(min(1, fraction) * 100))% · about \(durationLabel(remaining)) left"
    }
}

extension EditorModel {
    var exportJobContext: String {
        let ids = exportJob.requestedIDs
        if exportJob.scope == .fullVideo { return "Full Edit" }
        if exportJob.scope == .allClips { return "All Clips" }
        return ids.count == 1 ? scopeName(ids.first) : "\(ids.count) Clips"
    }
    struct ExportBlocker: Equatable {
        let reason: String
        let fix: String?
        let rule: String
        var clipID: String? = nil
        var media: MediaReference? = nil
        var aspects: [AspectRatio] = []
    }

    var pendingExportLine: String? {
        let count = project.agentThread?.turns.count(where: \.isPending) ?? 0
        guard count > 0 else { return nil }
        return count == 1 ? "Keeps the pending turn, then exports what you hear." : "Keeps the \(count) pending turns, then exports what you hear."
    }

    private func exportShapes(_ aspects: [AspectRatio]?) -> [AspectRatio] {
        if let aspects, !aspects.isEmpty { return aspects }
        return [project.export.aspect]
    }

    func pendingExportTitle(_ aspects: [AspectRatio]?, posting: Bool = false) -> String? {
        guard pendingExportLine != nil else { return nil }
        let labels = exportShapes(aspects).map { $0 == .source ? "Original" : $0.rawValue }
        let action = posting ? "Keep All, Export & post" : "Keep All and Export"
        return "\(action) · \(labels.joined(separator: " + "))"
    }

    var exportPanelFolder: URL {
        exportJob.folderOverride ?? ExportSelection.folder(project.export.folder ?? app.string("export.folder", fallback: "~/Movies/VoxClip"))
    }

    var exportEntryAspects: [AspectRatio]? { pendingExportLine == nil ? nil : AgentChatViewModel.proposalExportAspects }

    var exportEntryTargets: [ExportTarget] {
        let ids = activeClip.map { [$0.id] } ?? []
        if exportJob.isOpen, exportJob.requestedIDs == ids { return exportTargets(exportJob.scope, requestedIDs: ids) }
        return [activeExportTarget]
    }

    var exportEntryBlockers: [ExportBlocker] { exportBlockers(exportEntryTargets, aspects: exportEntryAspects) }

    func activateExportEntry() {
        presentExport()
        guard let aspects = exportEntryAspects, exportJob.isOpen else { return }
        beginExport(targets: exportEntryTargets, folder: exportPanelFolder, aspects: aspects)
    }

    func exportBlockers(_ targets: [ExportTarget], aspects: [AspectRatio]? = nil) -> [ExportBlocker] {
        guard pendingExportLine != nil else { return [] }
        // Keeping the pending turns is the chat's decision, so it waits while a turn can publish, from File › Keep All and
        // Export and the Export panel as from the chat (#114 L1). An export with nothing to keep never waits.
        if let reason = agentChat.publishReason(to: "export") { return [.init(reason: reason, fix: nil, rule: "chat_running")] }
        if project.agentThread?.turns.contains(where: { turn in
            turn.isPending && turn.changes.contains { change in
                change.state == .applied &&
                    (try? AgentTurns.planUndo(project, turnId: turn.id, changeId: change.id).conflictingPaths.isEmpty) == false
            }
        }) == true {
            return [.init(reason: "A pending change conflicts with a later edit. Undo the later edit, then export again.",
                          fix: nil, rule: "pending_conflict")]
        }
        let shapes = exportShapes(aspects)
        let clock = ProjectClock.build(project)
        let words = Dictionary(clock.words.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sources = [project.media.source] + project.media.additionalSources
        let primaryURL = verifiedRecordingFiles.first { $0.region.key == project.media.source.contentKey }?.url ?? sourceURL
        var blockers: [ExportBlocker] = []
        for target in targets {
            let clipID = ExportLedger.clipID(target)
            let clip = project.edits.clips.first { $0.id == clipID }
            let parts = clip.map { $0.parts ?? [.init(id: $0.id, startWordId: $0.startWordId, endWordId: $0.endWordId)] } ?? []
            let footage = RenderCallerInputs.footage(project: project, clipID: clipID).map(\.entry)
            let footageBySource = Dictionary(grouping: footage, by: \.footage.sourceKey)
            let renderedRecordings = (try? RenderCallerInputs.timeline(project: project, clipID: clipID)).map { timeline in
                let starts: [Int64]
                switch timeline {
                case .legacy(let plan): starts = plan.kept.map(\.startSample)
                case .voiceLab(let plan): starts = plan.pieces.map(\.sourceStartSample)
                }
                return Set(starts.compactMap { Int(exactly: $0).flatMap { clock.resolve($0)?.key } })
            }
            var missingKeys: Set<String> = []
            for source in sources {
                let region = clock.regions.first { $0.key == source.contentKey }
                let recordingMissing = recordingIsConfirmedMissing(source.contentKey)
                let footage = footageBySource[source.footageKey] ?? []
                let footageMissing = !footage.isEmpty &&
                    JSONProjectStore.recordingURL(source, beside: primaryURL, projectURL: document.fileURL) == nil
                let affectedParts = parts.enumerated().compactMap { index, part -> Int? in
                    if recordingMissing, [part.startWordId, part.endWordId].contains(where: { clock.region(of: $0)?.key == source.contentKey }) { return index + 1 }
                    if footageMissing, let start = words[part.startWordId]?.start, let end = words[part.endWordId]?.end,
                       footage.contains(where: { $0.start < end && $0.end > start }) { return index + 1 }
                    return nil
                }
                let recordingUsed = renderedRecordings?.contains(source.contentKey) ?? (clipID == nil || !affectedParts.isEmpty)
                guard (recordingMissing && recordingUsed) || footageMissing else { continue }
                missingKeys.insert(source.contentKey)
                let name = region?.label ?? URL(fileURLWithPath: source.absolutePath, isDirectory: false).deletingPathExtension().lastPathComponent
                let numbers = affectedParts.isEmpty ? Array(1...max(parts.count, 1)) : affectedParts
                let labels = numbers.map(String.init)
                let whereUsed = labels.count == 1 ? "part \(labels[0])" : "parts \(labels.dropLast().joined(separator: ", ")) and \(labels[labels.count - 1])"
                let blocker = ExportBlocker(reason: "\(name) is missing. Locate it to export \(whereUsed). Your edits are all here.",
                                            fix: "Locate \(name)…", rule: "locate", media: source)
                if !blockers.contains(blocker) { blockers.append(blocker) }
            }
            guard let clipID else { continue }
            let style = app.styles.first { $0.id == project.captionSettings(forClip: clipID).styleId }
            let lines = TimelineCheck.run(project: project, clipId: clipID,
                                          targets: .init(names: shapes.map(\.rawValue), captionStyle: style, missingMediaKeys: missingKeys))
            for line in lines where line.severity == .blocker {
                if !missingKeys.isEmpty, line.rule == "missing_recording" || line.rule == "missing_footage" { continue }
                let affected = shapes.filter { line.text.contains("into the \($0.rawValue) ") }
                blockers.append(.init(reason: line.text, fix: line.fix, rule: line.rule, clipID: clipID, aspects: affected))
            }
        }
        return blockers
    }

    func fixExportBlocker(_ blocker: ExportBlocker) {
        guard let fix = blocker.fix else { return }
        guard pendingExportLine != nil, !exporting else { return }
        if let media = blocker.media {
            if let region = recordingRegions.first(where: { $0.key == media.contentKey }) { locateRecording(region) }
            else { locateExportFootage(media, label: URL(fileURLWithPath: media.absolutePath, isDirectory: false).deletingPathExtension().lastPathComponent) }
            return
        }
        var revised = project
        switch blocker.rule {
        case "caption_band":
            for aspect in blocker.aspects {
                var positionAspect = aspect
                if aspect == .source {
                    var original = project
                    original.export.aspect = .source
                    let size = ExportFingerprint.output(original, clipID: blocker.clipID).size
                    if let key = CaptionStyleResolver.preset(width: size.width, height: size.height),
                       project.captions.positionByAspect[key] != nil, let preset = AspectRatio(rawValue: key) {
                        positionAspect = preset
                    }
                }
                CaptionFineTuning.position(&revised.captions, aspect: positionAspect, point: .init(x: 0.5, y: 0.5))
            }
        case "title_band":
            for index in revised.clipEffects.indices where revised.clipEffects[index].clipId == blocker.clipID && revised.clipEffects[index].kind == .title {
                revised.clipEffects[index].position = .center
            }
        default:
            finishExportJob()
            if let clipID = blocker.clipID { setScope(clipID) }
            return
        }
        replace(revised, name: fix)
    }

    func exportPrimaryTitle(_ targets: [ExportTarget], aspects: [AspectRatio]? = nil, publish: VoxConvoExportState.Approval? = nil) -> String {
        if let title = pendingExportTitle(aspects, posting: publish != nil) { return title }
        if publish != nil { return "Export & post" }
        if exportError != nil { return "Try again" }
        if targets.count > 1 { return "Export \(targets.count) Clips" }
        if case .clip(let id) = targets.first { return "Export \(scopeName(id))" }
        return "Export Full Edit"
    }
    func exportEstimate(_ targets: [ExportTarget]) -> String {
        let duration = targets.reduce(0.0) { total, target in
            switch target { case .fullEdit: return total + editedDuration(nil)
            case .clip(let id): return total + editedDuration(project.edits.clips.first { $0.id == id }) }
        }
        let output = ExportFingerprint.output(project)
        let bytes = duration * Double(output.videoBitrate + output.audioBitrate) / 8
        return "\(timecode(duration)) · about \(max(1, Int((bytes / 1_000_000).rounded()))) MB · H.264"
    }
}
