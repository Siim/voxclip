import Foundation
import Observation
import VoxClipCore

@MainActor @Observable final class AgentChatViewModel {
    enum Steps: String, CaseIterable {
        case show = "Show", hideSuccessful = "Hide successful", hide = "Hide"
    }

    struct Mention {
        let label: String
        let context: AgentTurn.Context
    }

    unowned let editor: EditorModel
    private(set) var status: AgentChatSession.Status = .idle
    private(set) var next: [String] = []
    private(set) var undoConfirmation: AgentTurns.UndoPlan?
    private(set) var notice: String?
    private(set) var chosenMode: AgentThread.Mode = .propose
    var draft = ""
    private(set) var attachments: [AgentTurn.Context] = []
    private(set) var focusRevision = 0
    private(set) var selectedProviderID: String?
    private var sending = 0
    private var closed = false
    @ObservationIgnored private var session: AgentChatSession?
    @ObservationIgnored private var sessionKey: String?

    init(editor: EditorModel) { self.editor = editor }

    var turns: [AgentTurn] { _ = editor.projectRevision; return editor.project.agentThread?.turns ?? [] }
    var mode: AgentThread.Mode { editor.project.agentThread?.mode ?? chosenMode }
    var isRunning: Bool { if case .running = status { true } else { sending > 0 && !status.isApprovalRequired } }
    var pendingCount: Int { turns.filter(\.isPending).count }
    var steps: Steps {
        get { Steps(rawValue: editor.app.string("ui.chat.steps")) ?? .hideSuccessful }
        set { editor.app.set("ui.chat.steps", .string(newValue.rawValue)) }
    }

    var provider: ProviderChoice? {
        let id = selectedProviderID ?? editor.app.string("llm.connector")
        return editor.app.providers.first { $0.id == id }
    }

    var providers: [ProviderChoice] { editor.app.providers.filter(Self.supports) }
    var placeholder: String {
        if isRunning { return "Queue a follow-up…" }
        return turns.isEmpty ? "Tell VoxClip what to make…" : "Tell VoxClip what to change…"
    }
    var draftReason: String? {
        if status.isApprovalRequired { return "Approve this key for the thread to send." }
        return disabledReason ?? (draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Enter a message to send." : nil)
    }
    var optionReason: String? {
        if isRunning { return "Stop the running turn to change this setting." }
        if status.isApprovalRequired { return "Answer the key approval first." }
        return nil
    }

    func providerReason(_ provider: ProviderChoice) -> String? {
        optionReason ?? editor.app.detectedConnectorStatus[provider.id].flatMap { connectorReason($0, provider: provider) }
    }

    func billing(_ provider: ProviderChoice) -> String {
        let connector = ConnectorID(rawValue: provider.id)
        if let connector, editor.app.cliSignIn(connector) == .apiKey { return "billed to your key" }
        switch connector {
        case .claudeCode: return "on your plan"
        case .codex: return "on your ChatGPT plan"
        case .anthropic, .openai: return "billed to your key"
        default: return ""
        }
    }

    func refreshProviders(all: Bool = false) async {
        guard !TestProcess.isRunning, !closed else { return }
        for provider in all ? providers : [provider].compactMap({ $0 }) {
            if Task.isCancelled { return }
            let result = await editor.app.connectorStatus(provider)
            if result == .ready, provider.id == self.provider?.id, case .unavailable = status { status = .idle }
        }
    }

    var disabledReason: String? {
        guard editor.capabilities.writable else {
            return "This project opened read-only, so the chat can't change it. Save a copy to edit."
        }
        guard let provider else {
            return "Choose an AI in Settings › AI to chat. Start from a recording, the panels and Export work without one."
        }
        guard Self.supports(provider) else {
            return "The chat needs Claude Code, Codex or an Anthropic or OpenAI key for now. Ask Claude and Find Clips still use \(editor.app.harnessModelName(provider))."
        }
        if let status = editor.app.detectedConnectorStatus[provider.id], let reason = connectorReason(status, provider: provider) { return reason }
        if case .unavailable(let status) = self.status { return connectorReason(status, provider: provider) }
        if let transcription { return "The chat starts when \(transcription.label) is transcribed · \(transcription.percent)%." }
        if !editor.capabilities.edit { return "Locate the recording to chat. Your edits are all here." }
        return nil
    }

    static func supports(_ provider: ProviderChoice) -> Bool {
        [ConnectorID.claudeCode, .codex, .anthropic, .openai].contains { $0.rawValue == provider.id }
    }

    func connectorReason(_ status: ConnectorStatus, provider: ProviderChoice) -> String? {
        switch status {
        case .ready: nil
        case .cliTooOld(let version, _): "\(provider.shortName) \(version) can't use VoxClip's chat tools. Update \(provider.shortName), or switch to Claude Code."
        case .cliMissing: "\(provider.shortName) isn't installed. Set it up in Settings › AI, or switch agents."
        case .cliSignedOut: "Sign in to \(provider.shortName) in Settings › AI, or switch agents."
        case .needsKey: "Add your \(provider.shortName) API key in Settings › AI, or switch agents."
        case .noModels: "Choose a model for \(provider.shortName) in Settings › AI."
        case .notRunning: "\(provider.shortName) isn't running. Start it, or switch agents."
        case .unavailable(let reason): reason
        }
    }

    private var transcription: AgentSuggestions.Transcription? {
        guard !editor.transcribed || editor.transcriptionStatus != nil else { return nil }
        let label = editor.recordingLabel(editor.project.media.source.contentKey)
        let percent = Int(((editor.progressFraction ?? 0).clamped(to: 0...1) * 100).rounded())
        return .init(label: label, percent: percent)
    }

    var chips: [AgentSuggestions.Chip] {
        AgentSuggestions.chips(state: .init(project: editor.project, lengthSeconds: Int(editor.sourceDuration.rounded()),
                                           transcribing: transcription, next: next))
    }

    var spendCap: Decimal? { editor.claudeMode.budget?.cap }
    var capLeft: Decimal? { editor.claudeMode.budget?.remaining }

    func syncProject() { session?.updateProject(editor.project) }

    func send(_ text: String, steer: Bool = false, context: [AgentTurn.Context] = []) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !closed, !text.isEmpty, !status.isApprovalRequired, disabledReason == nil, let session = currentSession() else { return }
        syncProject()
        if !isRunning { session.context = .init(clipID: editor.renderedActiveClipID, playhead: editor.playhead, capLeft: capLeft) }
        notice = nil
        sending += 1
        defer { sending -= 1 }
        let request = AgentTurn.Request(text: text, context: context)
        if steer { await session.steer(request) }
        else { await session.send(request) }
    }

    func submitDraft(steer: Bool = false) async {
        guard draftReason == nil else { return }
        let message = draft, context = attachments
        draft = ""
        attachments = []
        await send(message, steer: steer, context: context)
    }

    func focusComposer(includeSelection: Bool) {
        if includeSelection, let first = editor.selectedIDs.first, let last = editor.selectedIDs.last {
            attach(.init(kind: .words, clipId: editor.renderedActiveClipID, startWordId: first, endWordId: last))
        }
        focusRevision += 1
    }

    func attach(_ context: AgentTurn.Context) {
        if !attachments.contains(context) { attachments.append(context) }
    }

    func remove(_ context: AgentTurn.Context) { attachments.removeAll { $0 == context } }

    var mentions: [Mention] {
        let clock = ProjectClock.build(editor.project)
        let recordings = clock.regions.map { Mention(label: $0.label, context: .init(kind: .recording, sourceKey: $0.key)) }
        let clips = editor.project.edits.clips.flatMap { clip -> [Mention] in
            let context = AgentTurn.Context(kind: .clip, clipId: clip.id)
            let parts = (clip.parts ?? []).enumerated().map { index, part -> Mention in
                let context = AgentTurn.Context(kind: .part, clipId: clip.id, part: index + 1,
                    sourceKey: clock.region(of: part.startWordId)?.key, startWordId: part.startWordId, endWordId: part.endWordId)
                return Mention(label: "\(editor.scopeName(clip.id)) · \(attachmentLabel(context))", context: context)
            }
            return [Mention(label: attachmentLabel(context), context: context)] + parts
        }
        let panels = ["captions", "music", "rewrite", "export", "outline"].map {
            Mention(label: $0.capitalized, context: .init(kind: .panel, panel: $0))
        }
        return recordings + clips + panels
    }

    func attachmentLabel(_ context: AgentTurn.Context) -> String {
        if context.kind == .clip, let id = context.clipId { return editor.scopeName(id) }
        if context.kind == .recording, let key = context.sourceKey { return editor.recordingLabel(key) }
        let fallback = contextLabel(context)
        guard let startID = context.startWordId, let endID = context.endWordId else { return fallback }
        let clock = ProjectClock.build(editor.project)
        guard let start = clock.words.first(where: { $0.id == startID }), let end = clock.words.first(where: { $0.id == endID }),
              let region = clock.region(of: startID), region.key == clock.region(of: endID)?.key else { return fallback }
        let offset = Double(region.offsetSamples) / Double(clock.sampleRate)
        func time(_ seconds: Double) -> String {
            let value = Int(max(0, seconds - offset))
            return "\(value / 60):\(String(format: "%02d", value % 60))"
        }
        return "\(fallback) · \(region.label) \(time(start.start))–\(time(end.end))"
    }

    func close() {
        closed = true
        session?.stop()
        session = nil
    }

    func stop() { session?.stop() }

    func respond(_ approval: AgentChatApproval, allow: Bool) async { await session?.respond(to: approval, allow: allow) }

    func setMode(_ mode: AgentThread.Mode) {
        guard optionReason == nil, self.mode != mode else { return }
        chosenMode = mode
        var project = editor.project
        if project.agentThread != nil { project.agentThread?.mode = mode; update(project, name: "Change chat mode") }
        if project.agentThread == nil { sessionKey = nil }
    }

    func selectProvider(_ provider: ProviderChoice) {
        guard providerReason(provider) == nil, Self.supports(provider) else { return }
        selectedProviderID = provider.id
        sessionKey = nil
        status = .idle
    }

    private func currentSession() -> AgentChatSession? {
        if isRunning || status.isApprovalRequired { return session }
        guard let shared = editor.app.shared, let provider else { return nil }
        let model = editor.app.effectiveModel(for: provider)
        let key = [provider.id, model, editor.app.string("llm.cliPath.\(provider.id)")].joined(separator: "\n")
        if sessionKey == key { return session }
        do {
            let connector = editor.app.connector(provider.id)
            let session = try AgentChatSession(project: editor.project, shared: shared, connector: connector,
                model: model, effort: provider.decisionEffort ?? .high, defaultMode: mode, projectURL: editor.document.fileURL)
            session.onChange = { [weak self, weak session] in
                guard let self, let session, self.session === session else { return }
                self.status = session.status
                self.next = session.next
                self.update(session.project, name: "Chat proposal")
            }
            self.session = session
            sessionKey = key
            return session
        } catch { notice = error.localizedDescription; return nil }
    }

    private func update(_ project: Project, name: String) {
        guard project != editor.project else { return }
        editor.replace(project, name: name, joinsEarlierUndo: name == "Chat proposal", fromAgentChat: true)
    }

    func keep(_ id: String) { change("Keep turn") { try AgentTurns.keep($0, turnId: id) } }
    func keepAll() { change("Keep all turns", AgentTurns.keepAll) }
    func redo(_ id: String, change changeID: String) {
        change("Redo chat change") { try AgentTurns.redo($0, turnId: id, changeId: changeID) }
    }

    func undoReason(_ id: String, change: String? = nil) -> String? {
        if isRunning { return "Stop the running turn to undo a change." }
        do { _ = try AgentTurns.planUndo(editor.project, turnId: id, changeId: change); return nil }
        catch { return reason(for: error) }
    }

    func undo(_ id: String, change changeID: String? = nil) {
        guard !isRunning else { return }
        do {
            let plan = try AgentTurns.planUndo(editor.project, turnId: id, changeId: changeID)
            if plan.requiresConfirmation { undoConfirmation = plan }
            else { applyUndo(plan) }
        } catch { notice = reason(for: error) }
    }

    func cancelUndo() { undoConfirmation = nil }
    func applyUndo(_ plan: AgentTurns.UndoPlan) {
        undoConfirmation = nil
        change("Undo chat change") { try AgentTurns.undo($0, plan: plan, confirmed: true) }
    }

    private func change(_ name: String, _ apply: (Project) throws -> Project) {
        guard !isRunning, editor.capabilities.edit else { return }
        do { notice = nil; update(try apply(editor.project), name: name) }
        catch { notice = reason(for: error) }
    }

    private func reason(for error: Error) -> String {
        if case AgentTurns.Refusal.unavailable(let reason) = error { return reason }
        if case AgentTurns.Refusal.conflict(let reason) = error { return reason }
        return "This change can't be undone from the chat."
    }

    func clip(for change: AgentChange) -> ClipRange? {
        editor.project.edits.clips.first { clip in
            change.patch.contains { $0.path.contains("[id=\(clip.id)]") }
        }
    }

    func play(_ change: AgentChange?, in shell: WorkspaceShell) {
        let clip = change.flatMap(clip(for:)) ?? editor.activeClip
        if let clip { shell.choose(.clip(clip.id), byClick: false) }
        guard let timeline = editor.renderTimeline else { return }
        let first = clip?.parts?.first?.startWordId ?? clip?.startWordId
        let source = first.flatMap(editor.index).map { max(0, editor.words[$0].start - 1.25) } ?? editor.sourceTime
        let end = (clip?.endWordId).flatMap(editor.index).map { editor.words[$0].end } ?? editor.sourceDuration
        editor.seekPreview(edited: timeline.mapTime(source), source: source, on: timeline, stop: timeline.mapEndTime(end), play: true)
    }

    func follow(_ link: AgentTurn.Link, in shell: WorkspaceShell) {
        let clip = link.target.flatMap { id in editor.project.edits.clips.first { $0.id == id } }
        if let clip { shell.choose(.clip(clip.id), byClick: false) }
        if let target = link.target, let wordIndex = editor.index(target) {
            let word = editor.words[wordIndex]
            editor.selectedWordIDs = [word.id]
            editor.seek(source: word.start)
        }
        switch link.panel {
        case "captions": shell.choosePanelJob(.captions, for: editor)
        case "music": shell.showMusic(for: editor)
        case "rewrite": editor.runRewrite(scope: clip.map { .clip($0.id) })
        case "export": editor.presentExport(clipIDs: clip.map { [$0.id] })
        case "settingsAI": openVoxClipSettings(pane: "ai")
        case "outline": shell.layout.explorerVisible = true
        default: break
        }
    }

    func openOffer(_ offer: AgentTurn.Offer) {
        guard offer.state == .offered, editor.capabilities.edit, !isRunning else { return }
        if let route = editor.app.agentChatOfferOverride { route(offer); return }
        guard let clip = offer.target.flatMap({ id in editor.project.edits.clips.first { $0.id == id } }) else { return }
        let shell = editor.app.shell
        shell.choose(.clip(clip.id), byClick: false)
        switch offer.kind {
        case .generateMusic:
            if let brief = offer.brief { editor.musicPanel.prompt = brief }
            shell.showMusic(for: editor)
        case .revoice, .lipSync: editor.runRewrite(scope: .clip(clip.id))
        case .illustration: editor.openGeneratedIllustrationReview()
        case .makeItPostable: editor.makeItPostable(clip.id)
        }
    }
}

private extension AgentChatSession.Status {
    var isApprovalRequired: Bool { if case .approvalRequired = self { true } else { false } }
}
