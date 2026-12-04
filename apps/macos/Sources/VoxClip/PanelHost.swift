import SwiftUI
import VoxClipCore

// The right column under its title row (ux/v2 notes.md §1 and §7, impl-plan V4): the
// viewer, a 30 pt panel header, and one panel whose job changes. The header names the job
// and the open tab, and switches between the jobs that can act now.

/// A job of the right column's one panel (notes.md §7).
enum PanelJob: String, CaseIterable, Sendable {
    case transcript, captions, music, picture, rewrite, voice, takes, director, demo, motion, export, makeIt, askClaude, timelineEdit

    var title: String {
        switch self {
        case .transcript: "Transcript"
        case .export: "Export"
        case .captions: "Captions"
        case .music: "Music"
        case .picture: "Look"
        case .rewrite: "Rewrite"
        case .voice: "Voice"
        case .takes: "Takes"
        case .director: "Director"
        case .demo: "Context demo"
        case .motion: "Motion"
        case .makeIt: "Make it postable"
        case .askClaude: "Ask Claude"
        case .timelineEdit: "Timeline edit"
        }
    }
    /// The switcher's glyph, in the mockup's order: captions, pencil, waveform, chat.
    var symbol: String {
        switch self {
        case .transcript: "text.alignleft"
        case .export: "square.and.arrow.up"
        case .captions: "captions.bubble"
        case .music: "music.note"
        case .picture: "camera.filters"
        case .rewrite: "pencil"
        case .voice: "waveform"
        case .takes: "square.stack"
        case .director: "bubble.left"
        case .demo: "record.circle"
        case .motion: "viewfinder"
        case .makeIt: "sparkles"
        case .askClaude: "sparkles"
        case .timelineEdit: "timeline.selection"
        }
    }

    /// The jobs that can act in `model` now, in switcher order (design: "a control that
    /// cannot act is not shown"). Captions always, the job of the task open on the active
    /// tab (Rewrite; Voice and Takes with V16–V18, Director with Phase 1), and Export while
    /// its job is open (VX), which a render keeps open on any tab.
    @MainActor static func available(in model: EditorModel) -> [PanelJob] {
        var jobs: [PanelJob] = [.transcript, .captions, .music]
        if model.project.media.source.video != nil { jobs.append(.picture) }
        if let task = model.panelTask { jobs.append(task.job) }
        if (model.hasVoiceJob || model.currentVoiceFeedback != nil), !jobs.contains(.voice) { jobs.append(.voice) }
        if model.exportJob.isOpen { jobs.append(.export) }
        if model.capabilities.writable || model.contextDemoDocument != nil || model.contextDemoSession != nil { jobs.append(.demo) }
        if model.motionCueEditing != nil { jobs.append(.motion) }
        if model.makeIt.shown != nil { jobs.append(.makeIt) }
        if model.askClaude.isOpen { jobs.append(.askClaude) }
        if model.timelineEditor != nil { jobs.append(.timelineEdit) }
        return jobs
    }
}

/// The job picked in the switcher, beside the task and the turn that were open then. A task
/// opened later, or a new run of the same task, shows its job again (the job follows the task).
struct PanelJobChoice {
    let job: PanelJob
    weak var task: DirectorTask?
    let turn: Int
    var voiceTurn: Int = 0
    weak var rewrite: RewriteSession?
    var besideRewrite = false
    var confirmationRevision: Int?
    weak var makeItRun: MakeItRun?
}

extension EditorModel {
    /// The task the panel shows: the active tab's Rewrite session's. Text Rewrite needs no Voice Lab (impl-plan V13).
    var panelTask: DirectorTask? {
        guard let rewrite, rewrite.task.state != .running || rewrite.sendApproved else { return nil }
        return rewrite.task
    }
    var hasVoiceJob: Bool { voiceChange != nil || (app.voiceLabSession.showEnrollment && app.voiceLabSession.flow.owner === self) }
    func openVoiceJob() {
        guard capabilities.ai else { return }
        let session = app.voiceLabSession
        if session.showEnrollment, let owner = session.flow.owner, owner !== self {
            announce("Finish making your voice in the other project first."); return
        }
        session.flow.owner = self; session.flow.originTask = openRewrite?.task
        session.flow.originTurn = openRewrite?.task.turn ?? 0
        session.flow.turn += 1
        session.openEnrollment(project: VoiceLabSession.trainingProject(editor: self, name: app.shell.projectTitle), startAnalysis: false)
        // Opening first use itself does not decode media or download a model.
        if !app.speakerModelLibrary.installed || !session.enabled { session.analysis?.cancel(); session.projectAudio = .noProject }
        if app.shell.editor === self, !app.shell.viewerShown { app.shell.toggleViewer() }
        announce("Your voice. Step 1 of 2.")
    }
}

extension WorkspaceShell {
    func revealTranscript(for editor: EditorModel, find: Bool = false) {
        if !viewerShown { toggleViewer() }
        choosePanelJob(.transcript, for: editor)
        if find {
            editor.wantsTranscriptFocus = false
            editor.findVisible = true
        } else {
            editor.wantsTranscriptFocus = !editor.findVisible
        }
    }

    func focusChat(for editor: EditorModel, includeSelection: Bool = true) {
        layout.chatVisible = true
        editor.wantsTranscriptFocus = false
        editor.agentChat.focusComposer(includeSelection: includeSelection)
    }

    func toggleChat(for editor: EditorModel) {
        if layout.chatVisible { layout.chatVisible = false }
        else { focusChat(for: editor, includeSelection: false) }
    }

    func showRewriteFailure() {
        guard let editor, let session = editor.openRewrite, session.failureStatus != nil else { return }
        choose(session.project.edits.activeClipId.map(SidebarItem.clip) ?? .fullTake, byClick: false)
        if !viewerShown { toggleViewer() }
        choosePanelJob(.rewrite, for: editor)
        editor.focusedPane = .panel
        editor.paneFocusRequest += 1
        _ = chromeFocus?.focus(.panel)
    }

    /// The panel's job for `model` in this window: a newly opened question or run, else the
    /// job picked in the switcher while it can act and either no task is open or the
    /// task and turn it was picked beside are still the open ones, else the open task's job,
    /// else Captions. A job that does not show keeps its own state: an export renders on
    /// behind Captions, Rewrite or its question. In memory only, per window: no undo step and
    /// no document change (impl-plan §3.3).
    func panelJob(for model: EditorModel) -> PanelJob {
        let jobs = PanelJob.available(in: model)
        let task = model.openRewrite?.task
        let flow = model.app.voiceLabSession.flow
        let awaitingSend = model.openRewrite.map { $0.task.state == .running && !$0.sendApproved } == true
        let selected: PanelJobChoice?
        if let choice = panelChoice, !choice.besideRewrite || choice.rewrite?.isOpen == true || choice.job == .export && model.exportJob.isOpen,
           task == nil || choice.task === task && (choice.turn == (task?.turn ?? 0) || awaitingSend),
           choice.voiceTurn == flow.turn, jobs.contains(choice.job) { selected = choice } else { selected = nil }
        if let asking = model.panelTask, asking.confirm != nil,
           selected?.task !== asking || selected?.confirmationRevision != asking.confirmationRevision { return asking.job }
        if model.timelineEditor != nil { return .timelineEdit }
        if let run = model.makeIt.active, jobs.contains(.makeIt), !model.sendConfirmation.isPresented,
           selected?.makeItRun !== run { return .makeIt }
        if model.askClaude.inView, jobs.contains(.askClaude) { return .askClaude }
        if let selected { return selected.job }
        if model.hasVoiceJob, flow.originTask === task, flow.originTurn == (task?.turn ?? 0) { return .voice }
        if task == nil, model.currentVoiceFeedback != nil { return .voice }
        return model.panelTask?.job ?? .transcript
    }
    /// The timeline can be the only visible pane. Reveal the inspector on the same window.
    func showMusic(for model: EditorModel) {
        if !viewerShown { toggleViewer() }
        choosePanelJob(.music, for: model)
    }
    func showPicture(for model: EditorModel) {
        guard model.project.media.source.video != nil else { return }
        if !viewerShown { toggleViewer() }
        choosePanelJob(.picture, for: model)
    }
    /// The switcher's pick. Picking Export records the job it was opened from for its Done.
    func choosePanelJob(_ job: PanelJob, for model: EditorModel) {
        guard PanelJob.available(in: model).contains(job) else { return }
        guard job != .timelineEdit else { return }
        if layout.variant.timelineInCanvas { layout.canvasTab = job == .transcript ? .transcript : .viewer }
        model.showFindClips = false
        model.wantsTranscriptFocus = job == .transcript && !model.findVisible
        if model.timelineEditor != nil { model.resetTimelineEditor() }
        let current = panelJob(for: model)
        model.askClaude.inView = job == .askClaude
        if current == .voice, job != .voice { model.app.voiceLabSession.leaveVoiceControls(owner: model) }
        if job == .export, current != .export { exportReturnJob = current }
        if current == .demo, job != .demo { model.contextDemoSession?.cancel() }
        if current == .motion, job != .motion { model.motionCueEditing = nil }
        if job == .demo, model.contextDemoSession == nil || model.contextDemoSession?.phase == .closed {
            model.contextDemoSession = ContextDemoSession(model: model)
        }
        let rewrite = model.openRewrite
        let task = rewrite?.task
        panelChoice = PanelJobChoice(job: job, task: task, turn: task?.turn ?? 0,
                                     voiceTurn: model.app.voiceLabSession.flow.turn,
                                     rewrite: rewrite, besideRewrite: rewrite != nil,
                                     confirmationRevision: task.flatMap { $0.confirm == nil ? nil : $0.confirmationRevision },
                                     makeItRun: model.makeIt.active)
    }
    /// The Export job's Done: back to the job it was opened from while that can act, else Captions.
    func leaveExportJob(for model: EditorModel) {
        choosePanelJob(PanelJob.available(in: model).contains(exportReturnJob) ? exportReturnJob : .transcript, for: model)
    }
}

/// The right column under its title row (former `RightColumnContents`), `width` × `height`:
/// the viewer, the panel header and the panel body, on the chrome.
@MainActor struct PanelHost: View {
    @Bindable var model: EditorModel
    let shell: WorkspaceShell
    let width: CGFloat
    let height: CGFloat
    var fineTune = false
    #if DEBUG
    /// Harnesses start the pointer over the viewer, to show the hover transport.
    var hovering = false
    #endif

    /// notes.md §1: a 30 pt header (1 pt hairlines above and below its 28 pt row).
    static let headerHeight: CGFloat = 30
    /// The panel body keeps at least this much below the header, so its job stays usable in
    /// the shortest column: at the 960 × 600 window minimum (324 × 322), Captions keeps its
    /// STYLE row, a 77 pt gallery that shows its first row of tiles whole, and two property
    /// rows (V5), and a resting Rewrite a 99 pt scroll. It is no more than the 1280 × 700 body
    /// (165), so the box stays 16:9 at 1280 × 700 and above.
    static let bodyMinimum: CGFloat = 160
    /// The viewer's height in a column `width` × `height`: 16:9 of the width (227 at 404),
    /// unless that would leave the panel body under `bodyMinimum`; then the box gives way
    /// (132 at 960 × 600) and the frame inside it is fitted to what is left.
    static func viewerHeight(width: CGFloat, height: CGFloat) -> CGFloat {
        min(ViewerSection.boxHeight(forWidth: width), max(0, height - headerHeight - bodyMinimum))
    }

    var body: some View {
        let job = shell.panelJob(for: model)
        let showsTask = (job == .rewrite || job == .voice) && !(job == .voice && (model.hasVoiceJob || model.currentVoiceFeedback != nil))
        // A story clip's Voice panel shows its disabled options instead of the task, unless a question is open.
        let storyVoice: ClipRange? = job == .voice && model.voiceChange == nil ? model.storyClip(for: nil) : nil
        VStack(spacing: 0) {
            workspaceNotices
                .columnLayoutEvidence("stage.notices")
            if shell.showsViewerPane(for: job) {
                viewer.modifier(EditorPaneFocus(model: model, pane: .viewer))
            }
            PanelHeader(model: model, shell: shell, job: job, lookInTitle: job == .picture && !pictureHeaderPinned)
            Group {
                if model.showFindClips {
                    ScrollView { FindClipsForm(model: model) }
                        .columnLayoutEvidence("findClips.form")
                        .modifier(EditorPaneFocus(model: model, pane: .panel))
                }
                // One branch for the Director panel, whether a question is open or not: answering the question must not
                // rebuild the panel, or the keyboard can't go back to where it was (DirectorTaskTests).
                else if let task = model.panelTask, task.confirm != nil || (showsTask && storyVoice == nil) {
                    DirectorPanel(task: task, model: model)
                }
                else if let story = storyVoice {
                    ScrollView { StoryVoiceOptions(model: model, clip: story).padding(14) }
                        .modifier(EditorPaneFocus(model: model, pane: .panel))
                }
                else if job == .voice, model.hasVoiceJob { DirectorVoiceSteps(session: model.app.voiceLabSession, model: model) }
                else if job == .voice, let feedback = model.currentVoiceFeedback { VoiceRewriteDone(model: model, feedback: feedback) }
                else if job == .transcript, !shell.layout.variant.timelineInCanvas || shell.layout.canvasTab == .transcript {
                    TranscriptColumn(model: model, shell: shell)
                        .columnLayoutEvidence("stage.transcript")
                        .background(TranscriptFocusOnShow(model: model))
                }
                else if job == .picture { picture }
                else if job == .music {
                    ScrollView { MusicSection(model: model).padding(.horizontal, 14).padding(.bottom, 12) }
                        .scrollBounceBehavior(.basedOnSize)
                        .modifier(EditorPaneFocus(model: model, pane: .panel))
                }
                else if job == .export { ExportJobView(model: model).modifier(EditorPaneFocus(model: model, pane: .panel)) }
                else if job == .demo, let session = model.contextDemoSession { ContextDemoPanel(session: session, model: model) }
                else if job == .motion, let editing = model.motionCueEditing { MotionCuePanel(model: model, editing: editing, shell: shell) }
                else if job == .timelineEdit, let route = model.timelineEditor {
                    TimelineEditorPanel(model: model, shell: shell, route: route).id(route)
                }
                else if job == .makeIt, let run = model.makeIt.shown { MakeItPanel(model: model, run: run).modifier(EditorPaneFocus(model: model, pane: .panel)) }
                else if job == .askClaude, model.askClaude.isOpen { AskClaudePanel(model: model).modifier(EditorPaneFocus(model: model, pane: .panel)) }
                else if job != .transcript { CaptionsSection(model: model, fineTune: fineTune, width: width).modifier(EditorPaneFocus(model: model, pane: .panel)) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .controlSize(.small)
            .columnLayoutEvidence("panel.body")
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .background(DesignValues.color("bg.window"))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voxclip.editor.right")
    }
    /// The Picture panel's body is this tall at least for its Look and Amount rows to stay pinned (looks spec §3.1); in a
    /// shorter body they scroll with it and the title row carries the look and Compare.
    static let pictureHeaderMinimumBody: CGFloat = 300
    private var pictureHeaderPinned: Bool {
        height - Self.viewerHeight(width: width, height: height) - Self.headerHeight >= Self.pictureHeaderMinimumBody
    }
    /// Picture (looks spec §3.1): the look controls of the open clip, else the clip list, then Illustrate a phrase.
    @ViewBuilder private var picture: some View {
        let pinned = pictureHeaderPinned && model.lookPanel != nil
        VStack(spacing: 0) {
            if pinned {
                ClipLookControls(model: model, part: .header).padding(.horizontal, 14).padding(.vertical, 10)
                    .columnLayoutEvidence("picture.header")
                Rectangle().fill(DesignValues.color("line.default")).frame(height: 1).accessibilityHidden(true)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if model.currentClipControls != nil { ClipLookControls(model: model, part: pinned ? .body : .full) }
                        else { pictureClipPicker }
                        Divider()
                        illustratePhrase
                    }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onAppear { scrollToLook(proxy) }
                .onChange(of: model.looks.scrollTarget) { scrollToLook(proxy) }
            }
        }
        .modifier(EditorPaneFocus(model: model, pane: .panel))
        .onChange(of: model.focusedPane) { if model.focusedPane != .panel, model.looks.comparing { model.setLookCompare(false) } }
    }
    /// The Clip section's link scrolls Picture to the clip's look, under All when Suggested doesn't hold it.
    private func scrollToLook(_ proxy: ScrollViewProxy) {
        guard let target = model.looks.scrollTarget, let panel = model.lookPanel else { return }
        if !panel.looks(in: model.looks.category).contains(where: { $0.id == target }) { model.looks.category = ClipLookPanel.all }
        DispatchQueue.main.async { proxy.scrollTo(target, anchor: .center); model.looks.scrollTarget = nil }
    }
    @ViewBuilder private var illustratePhrase: some View {
        switch IllustrativeCutawaySession(model: model).readiness {
        case .ready(let selection):
            Button { model.openGeneratedIllustrationReview() } label: {
                Label("Illustrate a phrase…", systemImage: "photo")
            }.help("Review an illustration for “\(selection.phrase)”.")
        case .unavailable(let reason):
            Label("Illustrate a phrase…", systemImage: "photo").foregroundStyle(.secondary)
            Text(reason).font(VCType.small.font()).foregroundStyle(DesignValues.color("text.secondary"))
        }
    }
    private var pictureClipPicker: some View {
        let clips = model.project.edits.clips.filter { !model.isSuggestion($0.id) }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Open a clip to choose its look.").font(VCType.body.font(.semibold))
            if clips.isEmpty {
                Text("Select words in the transcript and choose Make Clip from Selection to give that passage its own look.")
                    .font(VCType.callout.font()).foregroundStyle(DesignValues.color("text.secondary"))
            }
            ForEach(clips, id: \.id) { clip in
                Button { shell.choose(.clip(clip.id), byClick: false); shell.showPicture(for: model) } label: {
                    Label(model.scopeName(clip.id), systemImage: "film")
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private var workspaceNotices: some View {
        VStack(spacing: 0) {
            if let notice = shell.notice {
                HStack {
                    InlineNotice(text: notice)
                    if let action = shell.leaveNoticeAction {
                        Button(action, action: shell.stopWorkFromLeaveNotice).padding(.trailing, 12)
                    }
                }
            }
            if let notice = model.projectSaveNotice { InlineNotice(text: notice) }
            if let error = model.error, !error.isEmpty { InlineNotice(text: error) }
            if let error = model.previewError, !error.isEmpty, model.stagePreviewError == nil { InlineNotice(text: error) }
            MediaRelinkBanner(model: model)
            if !model.document.demo, model.mediaMissing {
                Button("Locate…") { model.locateMedia() }.accessibilityIdentifier("voxclip.relink.locate")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
    private var viewer: ViewerSection {
        #if DEBUG
        ViewerSection(model: model, columnWidth: width, boxHeight: Self.viewerHeight(width: width, height: height), timelineVisible: shell.layout.timelineVisible, hovering: hovering)
        #else
        ViewerSection(model: model, columnWidth: width, boxHeight: Self.viewerHeight(width: width, height: height), timelineVisible: shell.layout.timelineVisible)
        #endif
    }
}

/// The panel header (notes.md `.phd`): the job's title (13 semibold) and the open tab's name
/// (12, text.tertiary), then the switcher, 26 × 22 icons 1 apart at the trailing edge.
@MainActor struct PanelHeader: View {
    let model: EditorModel
    let shell: WorkspaceShell
    let job: PanelJob
    /// Picture in a short body: the title row carries the look's name and Compare (looks spec §3.1, mockup frame 5).
    var lookInTitle = false
    var body: some View {
        // The tab's name follows the scope and the clips' numbering, which only these make observable.
        let scope = model.renderedActiveClipID, _ = model.projectRevision
        let context = job == .export ? model.exportJobContext : model.scopeName(scope)
        if lookInTitle, let look = model.lookPanel { lookRow(look, context: context) } else { row(context) }
    }

    /// Picture in a short body (mockup frame 5): "Picture ▾ · Warm Print, edited · 70%" and Compare. The switcher folds into
    /// the job's menu so the look's name keeps its room.
    private func lookRow(_ look: ClipLookPanel, context: String) -> some View {
        let jobs = PanelJob.available(in: model)
        return HStack(spacing: 7) {
            Menu {
                ForEach(jobs, id: \.self) { item in
                    Button { shell.choosePanelJob(item, for: model) } label: {
                        Label(item.title, systemImage: item == job ? "checkmark" : item.symbol)
                    }
                }
            } label: {
                Text(job.title).font(VCType.body.font(.semibold)).foregroundStyle(DesignValues.color("text.primary"))
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("Panels")
            .accessibilityLabel("Panel, \(job.title)")
            .accessibilityIdentifier("voxclip.panel.title")
            .columnLayoutEvidence("panel.title", text: job.title)
            Text("\u{00B7} \(look.lookValue)").font(VCType.callout.font()).foregroundStyle(DesignValues.color("text.secondary"))
                .lineLimit(1).truncationMode(.tail)
                .layoutPriority(1)
                .accessibilityLabel("\(context), look \(look.lookValue)")
                .accessibilityIdentifier("voxclip.panel.context")
                .columnLayoutEvidence("panel.context", text: look.lookValue)
            Spacer(minLength: 4)
            ClipLookCompareButton(model: model, panel: look, iconOnly: true)
        }
        .modifier(PanelHeaderChrome())
    }

    private func row(_ context: String) -> some View {
        let jobs = PanelJob.available(in: model)
        return Group {
            if shell.layout.usesCompactPanelMenu {
                rowContent(context) { workspacePanelMenu(jobs) }
            } else {
                ViewThatFits(in: .horizontal) {
                    rowContent(context) { fullSwitcher(jobs) }
                    rowContent(context) { compactSwitcher(jobs) }
                    if job != .export, model.clipSpeedBadge != nil {
                        rowContent(context, showScope: false) { compactSwitcher(jobs) }
                    }
                    rowContent(context) { workspacePanelMenu(jobs) }
                }
            }
        }
        .modifier(PanelHeaderChrome())
    }

    private func rowContent(_ context: String, showScope: Bool = true, @ViewBuilder switcher: () -> some View) -> some View {
        HStack(spacing: 0) {
            heading(context, showScope: showScope)
            Spacer(minLength: 4)
            switcher()
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Panel")
        }
    }

    private func heading(_ context: String, showScope: Bool) -> some View {
        HStack(spacing: 0) {
            if job != .music && job != .picture {
                Text(job.title).font(VCType.body.font(.semibold)).foregroundStyle(DesignValues.color("text.primary"))
                    .fixedSize().accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("voxclip.panel.title")
                    .columnLayoutEvidence("panel.title", text: job.title)
                if showScope { Spacer(minLength: 0).frame(maxWidth: 7).layoutPriority(-1) }
            }
            if showScope {
                Text(context).font(VCType.callout.font()).foregroundStyle(DesignValues.color("text.tertiary"))
                    .lineLimit(1).truncationMode(.tail)
                    .layoutPriority(job == .music || job == .picture ? 1 : 0)
                    .accessibilityAddTraits(job == .music || job == .picture ? .isHeader : [])
                    .accessibilityIdentifier("voxclip.panel.context")
                    .columnLayoutEvidence("panel.context", text: context)
            }
            if job != .export, let speed = model.clipSpeedBadge {
                // The open clip plays at another speed (design.md §6.9).
                Text(speed).font(VCType.small.font(.semibold)).monospacedDigit().foregroundStyle(DesignValues.color("text.secondary"))
                    .fixedSize()
                    .padding(.leading, showScope ? 7 : 2)
                    .accessibilityLabel(showScope ? "Speed \(speed)" : "\(context), speed \(speed)")
                    .accessibilityIdentifier("voxclip.panel.speed")
                    .columnLayoutEvidence("panel.speed", text: speed)
            }
        }
    }

    private func workspacePanelMenu(_ jobs: [PanelJob]) -> some View {
        Menu("Panels") {
            ForEach(jobs, id: \.self) { item in
                Button { shell.choosePanelJob(item, for: model) } label: {
                    if item == job { Label(item.title, systemImage: "checkmark") } else { Text(item.title) }
                }
            }
        }
        .menuStyle(.borderlessButton).fixedSize()
        .accessibilityValue(job.title)
        .accessibilityIdentifier("voxclip.panel.menu")
        .columnLayoutEvidence("panel.menu", text: jobs.map(\.rawValue).joined(separator: ","))
    }

    private func fullSwitcher(_ jobs: [PanelJob]) -> some View {
        jobButtons(jobs, labelCaptions: jobs.count > 4 && job == .transcript).fixedSize()
    }

    @ViewBuilder private func compactSwitcher(_ jobs: [PanelJob]) -> some View {
        if jobs.count <= 4 {
            jobButtons(jobs, compactChat: true)
        } else {
            let pinned = jobs.filter { $0 == .transcript || $0 == .captions || $0 == .music || $0 == .picture || $0 == job }
            let overflow = jobs.filter { !pinned.contains($0) }
            HStack(spacing: 2) {
                jobButtons(pinned, compactChat: true)
                Menu {
                    ForEach(overflow, id: \.self) { item in
                        Button { shell.choosePanelJob(item, for: model) } label: {
                            Label(item.title, systemImage: item == job ? "checkmark" : item.symbol)
                        }
                    }
                } label: { Image(systemName: "ellipsis.circle").frame(width: 26, height: 22) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("More panels").accessibilityLabel("More panels")
                .columnLayoutEvidence("panel.more", text: overflow.map(\.rawValue).joined(separator: ","))
            }
        }
    }

    private func jobButtons(_ jobs: [PanelJob], labelCaptions: Bool = false, compactChat: Bool = false) -> some View {
        let textOnlyMedia = compactChat && job != .export && model.clipSpeedBadge != nil
        return HStack(spacing: 1) {
            ForEach(jobs, id: \.self) { item in
                PanelJobButton(job: item, selected: item == job, showsCaptionsTitle: labelCaptions, compactChat: compactChat,
                               textOnly: textOnlyMedia && (item == .music || item == .picture)) { shell.choosePanelJob(item, for: model) }
            }
        }
    }
}

/// A switcher icon (notes.md `.icb`): text.tertiary, or text.primary on bg.selectedRow
/// (radius 5) for the job that shows. VoiceOver reads it as a tab of the panel.
@MainActor private struct PanelJobButton: View {
    let job: PanelJob
    let selected: Bool
    var showsCaptionsTitle = false
    var compactChat = false
    var textOnly = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if !textOnly { Image(systemName: job.symbol).font(.system(size: 13)) }
                if (job == .transcript && !compactChat) || job == .music || job == .picture || (job == .captions && showsCaptionsTitle) {
                    Text(job.title).font(VCType.callout.font(.medium))
                }
            }
                .foregroundStyle(DesignValues.color(selected ? "text.primary" : (job == .music || job == .picture) ? "text.secondary" : "text.tertiary"))
                .fixedSize()
                .padding(.horizontal, textOnly ? 2 : 0)
                .frame(minWidth: textOnly ? 26 : job == .music ? 56 : job == .picture ? 66 : 26, minHeight: 22)
                .fixedSize(horizontal: textOnly, vertical: false)
                .background(selected ? DesignValues.color("bg.selectedRow") : .clear, in: .rect(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(job.title)
        .accessibilityLabel(job.title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityIdentifier("voxclip.panel.job.\(job.rawValue)")
        .columnLayoutEvidence("panel.job.\(job.rawValue)")
    }
}

/// The panel header's 30 pt row: its padding, hairlines above and below, and its accessibility container.
private struct PanelHeaderChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.leading, 14).padding(.trailing, 6)
            .frame(height: PanelHost.headerHeight - 2)
            .padding(.vertical, 1)
            .frame(maxWidth: .infinity)
            .background(DesignValues.color("bg.window"))
            .overlay(alignment: .top) { Rectangle().fill(DesignValues.color("line.default")).frame(height: 1) }
            .overlay(alignment: .bottom) { Rectangle().fill(DesignValues.color("line.default")).frame(height: 1) }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("voxclip.panel.header")
            .columnLayoutEvidence("panel.header")
    }
}
