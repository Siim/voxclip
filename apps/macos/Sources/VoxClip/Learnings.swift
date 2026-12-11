import SwiftUI
import VoxClipCore

/// The creator's learnings (#113): the quiet line under an agent turn and Settings → Learnings.
@MainActor @Observable final class LearningsModel {
    private(set) var learnings: [Learning] = []
    private(set) var loadError: String?
    private(set) var focused: String?
    private(set) var busy: String?
    private(set) var quote: (id: String, prepared: AgentSkillDraft.Prepared)?
    /// Inline messages for a row (a refused reword or skill change).
    private(set) var rowErrors: [String: String] = [:]
    /// Declined from a chat line in this session: the line shows "Declined." with Undo.
    private(set) var declinedHere: Set<String> = []
    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored private(set) var store: LearningsStore?
    @ObservationIgnored private var task: Task<Void, Never>?

    func attach(_ app: AppModel) {
        self.app = app
        store = LearningsStore(data: app.locations.root)
        reload()
    }

    func reload() {
        guard let store else { return }
        do {
            learnings = try store.load()
            loadError = nil
        } catch {
            learnings = []
            loadError = LearningsStore.readFailure
        }
    }

    var offeredCount: Int { LearningsStore.offeredCount(learnings) }
    var tabTitle: String { offeredCount > 0 ? "Learnings \(offeredCount)" : "Learnings" }

    func learning(project: String, turn: String) -> Learning? {
        learnings.last { $0.projectId == project && $0.turnId == turn }
    }

    func focus(_ id: String?) { focused = id }

    static func lineLabel(_ learning: Learning) -> String { "Learned for \(learning.skill): \(learning.rule)" }

    func decline(_ id: String, fromChat: Bool = false) {
        change(id) { try $0.decline(id) }
        if fromChat { declinedHere.insert(id) }
        if quote?.id == id { quote = nil }
    }

    func undoDecline(_ id: String) {
        change(id) { try $0.restore(id) }
        declinedHere.remove(id)
    }

    func reword(_ id: String, _ rule: String) {
        guard learnings.first(where: { $0.id == id })?.rule != rule.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        change(id) { try $0.reword(id, rule: rule) }
    }

    func retarget(_ id: String, skill: String) {
        guard let app, let shared = app.shared else { return }
        let library = SkillEditorStore(shared: shared.root, data: app.locations.root).library()
        change(id) { try $0.retarget(id, skill: skill, library: library) }
    }

    var skillNames: [String] {
        guard let app, let shared = app.shared else { return [] }
        return SkillEditorStore(shared: shared.root, data: app.locations.root).library().entries.filter { $0.reason == nil }.map(\.name).sorted()
    }

    private func change(_ id: String, _ apply: (LearningsStore) throws -> Learning) {
        guard let store else { return }
        do {
            _ = try apply(store)
            rowErrors[id] = nil
        } catch {
            rowErrors[id] = (error as? LocalizedError)?.errorDescription ?? "VoxClip couldn’t change this rule."
        }
        reload()
    }

    // MARK: Approve

    /// Why Approve can't run for this rule, or nil. The open project's chat supplies key approval and the cap for paid connectors.
    func approveReason(_ learning: Learning) -> String? {
        if learning.state == .approved { return "This rule is already in \(learning.skill)." }
        if busy != nil { return "VoxClip is working a rule into a skill." }
        if quote != nil { return "Answer the price first." }
        guard let app, app.shared != nil else { return "The skill library is unavailable." }
        guard let connector = ConnectorID(rawValue: learning.connector) else { return "The connector that offered this rule is unavailable." }
        let chat = app.openChat(project: learning.projectId)
        switch connector {
        case .ollama, .lmstudio, .appleFoundation: return nil
        case .claudeCode, .codex:
            guard let signIn = app.cliSignIn(connector) else { return "Select this agent in the chat to check how it’s signed in." }
            if signIn != .apiKey { return nil }
        default: break
        }
        guard let chat else { return "Open the project this rule came from to approve it with an API key." }
        return chat.learningKeyApproved(connector) ? nil : AgentSkillDraft.keyApprovalReason
    }

    func priceReason(_ learning: Learning) -> String? {
        guard let prepared = quote?.prepared, quote?.id == learning.id, let amount = prepared.maximumUSD else { return nil }
        guard let chat = app?.openChat(project: learning.projectId) else { return "Open the project this rule came from to approve it with an API key." }
        if !chat.learningKeyApproved(prepared.connectorID) { return AgentSkillDraft.keyApprovalReason }
        guard let left = chat.capLeft, left >= amount else { return "This request would exceed the video's cap." }
        return chat.isRunning ? "Wait until the running turn finishes." : nil
    }

    @discardableResult
    func approve(_ learning: Learning) -> Task<Void, Never>? {
        guard approveReason(learning) == nil, let app, let shared = app.shared, let store else { return nil }
        busy = learning.id
        rowErrors[learning.id] = nil
        let skills = SkillEditorStore(shared: shared.root, data: app.locations.root)
        let task = Task { [weak self] in
            guard let self else { return }
            defer { if quote == nil { busy = nil }; task = nil }
            do {
                let prepared = try await AgentSkillDraft.prepareLearning(learning, skills: skills, shared: shared, connector: app.connector(learning.connector))
                try Task.checkCancellation()
                if prepared.maximumUSD != nil {
                    quote = (learning.id, prepared)
                    busy = nil
                    return
                }
                let edit = try await prepared.sendEdit(approved: false)
                finish(learning.id, edit: edit, store: store, skills: skills)
            } catch { fail(learning.id, error) }
        }
        self.task = task
        return task
    }

    func cancelQuote() {
        quote = nil
        busy = nil
    }

    @discardableResult
    func confirmQuote() -> Task<Void, Never>? {
        guard let quote, let learning = learnings.first(where: { $0.id == quote.id }), priceReason(learning) == nil,
              let amount = quote.prepared.maximumUSD, let app, let shared = app.shared, let store,
              let chat = app.openChat(project: learning.projectId),
              let hold = chat.editor.videoSpendBudget.reservePurchase(amount, extra: 0) else { return nil }
        let prepared = quote.prepared
        self.quote = nil
        busy = learning.id
        let skills = SkillEditorStore(shared: shared.root, data: app.locations.root)
        let keyApproved = chat.learningKeyApproved(prepared.connectorID)
        let task = Task { [weak self] in
            var captured = false
            let capture: @MainActor @Sendable () -> Void = {
                guard !captured else { return }
                captured = true
                _ = hold.capture(amount)
            }
            let dispatch = AgentSkillDraft.Dispatch { Task { @MainActor in capture() } }
            defer {
                if dispatch.wasSent { capture() }
                hold.release()
                self?.busy = nil
                self?.task = nil
            }
            guard let self else { return }
            do {
                let edit = try await prepared.sendEdit(approved: true, keyApproved: keyApproved, dispatch: dispatch)
                finish(learning.id, edit: edit, store: store, skills: skills)
            } catch { fail(learning.id, error) }
        }
        self.task = task
        return task
    }

    private func finish(_ id: String, edit: JSONValue, store: LearningsStore, skills: SkillEditorStore) {
        do { _ = try store.approve(id, edit: edit, skills: skills) } catch { rowErrors[id] = (error as? LocalizedError)?.errorDescription }
        reload()
        if let app, app.skillsSettings.store != nil, !app.skillsSettings.hasUnsaved { app.skillsSettings.load(skills) }
    }

    private func fail(_ id: String, _ error: Error) {
        guard !(error is CancellationError), let store else { return }
        let reason = (error as? SkillEditorStore.EditError)?.message ?? "VoxClip couldn’t reach the connector. The skill is unchanged."
        _ = try? store.notSaved(id, reason: reason)
        reload()
    }

    /// Settings → Learnings at this rule. Opening Settings is the caller's job.
    func review(_ id: String) {
        focused = id
        app?.settingsPane = "learnings"
    }
}

/// One quiet line under an agent turn: "💡 Learned for music-bed: “…” Review · Decline". It never blocks or asks.
@MainActor struct AgentLearningLine: View {
    let learnings: LearningsModel
    let learning: Learning
    let review: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            if learnings.declinedHere.contains(learning.id) && learning.state == .declined {
                Text("Declined.").font(.caption).foregroundStyle(.secondary)
                Button("Undo") { learnings.undoDecline(learning.id) }.buttonStyle(.link).font(.caption)
                    .accessibilityLabel("Undo decline for \(learning.skill)")
            } else {
                (Text("💡 ") + Text(learning.state == .approved ? "Added to " : "Learned for ")
                    + Text(learning.skill).bold() + Text(": “\(learning.rule)”"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(LearningsModel.lineLabel(learning))
                Button("Review", action: review).buttonStyle(.link).font(.caption)
                    .accessibilityLabel("Review the rule for \(learning.skill)")
                if learning.state != .approved {
                    Button("Decline") { learnings.decline(learning.id, fromChat: true) }.buttonStyle(.link).font(.caption)
                        .accessibilityLabel("Decline the rule for \(learning.skill)")
                }
            }
        }
        .accessibilityIdentifier("voxclip.chat.learning")
    }
}

/// Settings → Learnings: every rule Claude offered, rewordable inline, with its skill, evidence, Approve and Decline.
@MainActor struct LearningsSettings: View {
    @Bindable var app: AppModel

    var body: some View {
        let model = app.learnings
        ScrollViewReader { proxy in
            Form {
                if let error = model.loadError { Text(error).foregroundStyle(.secondary) }
                if model.learnings.isEmpty && model.loadError == nil {
                    Text("No learnings yet. When you state a preference, or keep undoing the same kind of change, Claude may offer a rule for one of your skills here.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.learnings.reversed()) { learning in
                    LearningRow(app: app, model: model, learning: learning).id(learning.id)
                }
            }
            .formStyle(.grouped)
            .onAppear { model.reload(); if let id = model.focused { proxy.scrollTo(id, anchor: .top) } }
            .onChange(of: model.focused) { _, id in if let id { withAnimation { proxy.scrollTo(id, anchor: .top) } } }
        }
    }
}

@MainActor private struct LearningRow: View {
    let app: AppModel
    let model: LearningsModel
    let learning: Learning
    @State private var draft = ""
    @FocusState private var editing: Bool

    private var editable: Bool { learning.state != .approved }

    var body: some View {
        Section {
            TextField("Rule", text: $draft, axis: .vertical)
                .focused($editing)
                .disabled(!editable)
                .onSubmit { model.reword(learning.id, draft) }
                .onChange(of: editing) { _, now in if !now { model.reword(learning.id, draft) } }
                .accessibilityLabel("Rule for \(learning.skill)")
            Picker("Skill", selection: Binding(get: { learning.skill }, set: { model.retarget(learning.id, skill: $0) })) {
                ForEach(Array(Set(model.skillNames + [learning.skill])).sorted(), id: \.self) { Text($0).tag($0) }
            }
            .disabled(!editable)
            ForEach(Array(learning.evidence.enumerated()), id: \.offset) { _, evidence in evidenceRow(evidence) }
            if let error = model.rowErrors[learning.id] { Text(error).font(.caption).foregroundStyle(.secondary) }
            status
            actions
        } header: {
            Text(learning.createdAt.formatted(date: .abbreviated, time: .shortened))
        }
        .listRowBackground(model.focused == learning.id ? Color.accentColor.opacity(0.08) : nil)
        .onAppear { draft = learning.rule }
        .onChange(of: learning.rule) { _, rule in if !editing { draft = rule } }
        .accessibilityIdentifier("voxclip.learnings.row.\(learning.id)")
    }

    @ViewBuilder private func evidenceRow(_ evidence: Learning.Evidence) -> some View {
        let label = switch evidence.kind {
        case .said: "You said: “\(evidence.summary)”"
        case .undid: "You undid: \(evidence.summary)"
        case .kept: "You kept: \(evidence.summary)"
        }
        if let changeID = evidence.changeId, let chat = app.openChat(project: learning.projectId),
           let change = chat.turns.first(where: { $0.id == evidence.turnId })?.changes.first(where: { $0.id == changeID }) {
            Button(label) { chat.revealProposal(turnID: evidence.turnId, change: change) }.buttonStyle(.link)
        } else {
            Text(label).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var status: some View {
        switch learning.state {
        case .approved: Text("Approved. It’s in \(learning.skill) as a new version.").font(.caption).foregroundStyle(.secondary)
        case .declined:
            HStack {
                Text("Declined.").font(.caption).foregroundStyle(.secondary)
                Button("Undo") { model.undoDecline(learning.id) }.buttonStyle(.link).font(.caption)
            }
        case .notSaved: Text("\(SkillPassages.notSavedPrefix) \(learning.reason ?? "")").font(.caption).foregroundStyle(.secondary)
        case .offered: EmptyView()
        }
    }

    @ViewBuilder private var actions: some View {
        if learning.state != .approved {
            if model.busy == learning.id { Text("Working the rule into \(learning.skill)…").font(.caption).foregroundStyle(.secondary) }
            if model.quote?.id == learning.id, let price = model.quote?.prepared.maximumUSD {
                Text("Billed to your key.").font(.caption).foregroundStyle(.secondary)
                HStack {
                    ChatAction(title: "Approve · up to \(EditorModel.makeItDollars(price))", reason: model.priceReason(learning)) { model.confirmQuote() }
                    Button("Not now") { model.cancelQuote() }.controlSize(.small)
                }
            } else {
                HStack(alignment: .top) {
                    ChatAction(title: "Approve", reason: model.approveReason(learning)) { model.approve(learning) }
                    if learning.state != .declined {
                        Button("Decline") { model.decline(learning.id) }.controlSize(.small)
                            .accessibilityLabel("Decline the rule for \(learning.skill)")
                    }
                }
            }
        }
    }
}
