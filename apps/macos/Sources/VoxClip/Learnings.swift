import SwiftUI
import VoxClipCore

/// The creator's learnings (#113): the quiet line under an agent turn and Settings → Learnings.
@MainActor @Observable final class LearningsModel {
    private(set) var learnings: [Learning] = []
    private(set) var loadError: String?
    private(set) var focused: String?
    private(set) var busy: String?
    /// A price is bound to the rule and skill it was quoted for; rewording or retargeting drops it.
    private(set) var quote: (id: String, rule: String, skill: String, prepared: AgentSkillDraft.Prepared)?
    /// Inline messages for a row (a refused reword or skill change).
    private(set) var rowErrors: [String: String] = [:]
    /// Declined from a chat line in this session: the line shows "Declined." with Undo.
    private(set) var declinedHere: Set<String> = []
    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored private(set) var store: LearningsStore?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// A priced request on its way, until its reply is saved; a quit waits for it.
    @ObservationIgnored private(set) var paidRequest: Task<Void, Never>?
    /// A reply already paid for that learnings.json couldn't take, so it is only here. It carries what Settings shows of it,
    /// because its row may not load either. Approve again saves it without a new request.
    struct HeldReply: Identifiable {
        let id: String
        let request: String
        let rule: String
        let skill: String
        let edit: JSONValue
        var preview: SkillPassages.Preview { SkillPassages.preview(edit) }
    }
    private var held: [String: HeldReply] = [:]
    var heldReplies: [HeldReply] { held.values.sorted { $0.id < $1.id } }

    func attach(_ app: AppModel) {
        self.app = app
        store = LearningsStore(data: app.locations.root)
        reload()
    }

    /// Reads the learnings, first finishing any approval cut off after its skill was saved.
    func reload() {
        guard let store else { return }
        do {
            if let skills, let recovered = try? store.recover(skills: skills) { learnings = recovered } else { learnings = try store.load() }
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

    /// An evidence line: its summary, a chat message that may span lines, is shown with line breaks collapsed to spaces.
    static func evidenceLabel(_ evidence: Learning.Evidence) -> String {
        let summary = evidence.summary.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).joined(separator: " ")
        return switch evidence.kind {
        case .said: "You said: “\(summary)”"
        case .undid: "You undid: \(summary)"
        case .kept: "You kept: \(summary)"
        }
    }

    func decline(_ id: String, fromChat: Bool = false) {
        if busy == id { task?.cancel() }
        let skills = skills
        guard change(id, { try $0.decline(id, skills: skills) }) else { return }
        held[id] = nil
        if fromChat { declinedHere.insert(id) }
        if quote?.id == id { cancelQuote() }
    }

    func undoDecline(_ id: String) {
        let skills = skills
        change(id) { try $0.restore(id, skills: skills) }
        declinedHere.remove(id)
    }

    /// Saves a changed rule. False when it couldn't be saved; the row then shows why, and a price or a reply already paid
    /// for stays as it was.
    @discardableResult
    func reword(_ id: String, _ rule: String) -> Bool {
        guard learnings.first(where: { $0.id == id })?.rule != rule.trimmingCharacters(in: .whitespacesAndNewlines) else { return true }
        let skills = skills
        guard change(id, { try $0.reword(id, rule: rule, skills: skills) }) else { return false }
        if quote?.id == id { cancelQuote() }
        held[id] = nil
        return true
    }

    func retarget(_ id: String, skill: String) {
        guard let app, let shared = app.shared else { return }
        let skills = SkillEditorStore(shared: shared.root, data: app.locations.root)
        guard change(id, { try $0.retarget(id, skill: skill, skills: skills) }) else { return }
        if quote?.id == id { cancelQuote() }
        held[id] = nil
    }

    private var skills: SkillEditorStore? {
        guard let app, let shared = app.shared else { return nil }
        return SkillEditorStore(shared: shared.root, data: app.locations.root)
    }

    var skillNames: [String] {
        guard let app, let shared = app.shared else { return [] }
        return SkillEditorStore(shared: shared.root, data: app.locations.root).library().entries.filter { $0.reason == nil }.map(\.name).sorted()
    }

    @discardableResult
    private func change(_ id: String, _ apply: (LearningsStore) throws -> Learning) -> Bool {
        guard let store else { return false }
        defer { reload() }
        do {
            _ = try apply(store)
            rowErrors[id] = nil
            return true
        } catch {
            rowErrors[id] = (error as? LocalizedError)?.errorDescription ?? "VoxClip couldn’t change this rule."
            return false
        }
    }

    // MARK: Approve

    /// Why Approve can't run for this rule, or nil. The open project's chat supplies key approval and the cap for paid connectors.
    func approveReason(_ learning: Learning) -> String? {
        if learning.state == .approved { return "This rule is already in \(learning.skill)." }
        if let checking = checkingReason(learning) { return checking }
        if learning.state == .declined { return "Undo Decline to approve this rule." }
        if busy != nil { return "VoxClip is working a rule into a skill." }
        if quote != nil { return "Answer the price first." }
        guard let app, app.shared != nil else { return "The skill library is unavailable." }
        guard let connector = ConnectorID(rawValue: learning.connector) else { return "The connector that offered this rule is unavailable." }
        switch connector {
        case .ollama, .lmstudio, .appleFoundation: return nil
        default: break
        }
        // A priced rule is drafted only on a binding its own project's chat can name and allow (#112). That chat's one
        // classification of the binding decides here as it does for the line's Allow; with the project closed, the app's probe.
        guard let chat = app.openChat(project: learning.projectId) else {
            if connector == .claudeCode || connector == .codex {
                guard let signIn = app.cliSignIn(connector) else { return "Select this agent in the chat to check how it’s signed in." }
                if signIn != .apiKey { return nil }
            }
            return Self.openProjectReason
        }
        // The same write reason as the priced confirmation (KK5).
        if let reason = chat.writeReason { return reason }
        switch chat.pricedBinding(for: learning.connector, model: learning.model) {
        case .ready: return nil
        case .needsApproval: return AgentSkillDraft.keyApprovalReason
        case .unavailable(let reason): return reason
        }
    }

    static let openProjectReason = "Open the project this rule came from to draft this skill."

    /// A line's Allow as it renders (#112): the label and the exact offer its button grants.
    struct NeededApproval {
        let label: String
        let offer: AgentChatViewModel.PricedOffer
    }

    /// The binding a priced rule still needs this thread to allow, or nil (#112): its line then shows Allow inline. Only
    /// where Approve could follow: never on an approved, declined or still-checking rule.
    func neededApproval(_ learning: Learning) -> NeededApproval? {
        guard learning.state != .approved, learning.state != .declined, checkingReason(learning) == nil, quote == nil, busy == nil,
              let chat = app?.openChat(project: learning.projectId),
              let offer = chat.pricedOffer(for: learning.connector, model: learning.model) else { return nil }
        return NeededApproval(label: chat.pricedLabel(for: learning.connector, model: learning.model), offer: offer)
    }

    /// Why the learning line's Allow waits, or nil. The same write reason as the priced confirmation (KK5).
    func allowReason(_ learning: Learning) -> String? {
        guard neededApproval(learning) != nil else { return nil }
        return app?.openChat(project: learning.projectId)?.writeReason
    }

    /// The learning line's own Allow (#112): its project's chat allows exactly the offer the button showed; Approve then
    /// prices it. When anything changed since, nothing is granted and the line shows what it needs now.
    func allow(_ learning: Learning, offer: AgentChatViewModel.PricedOffer) async {
        if allowReason(learning) != nil { return }
        if let chat = app?.openChat(project: learning.projectId), chat.allowPriced(offer, row: learning.id),
           let refused = chat.allowRefusalReason(row: learning.id, for: learning.connector, model: learning.model) {
            rowErrors[learning.id] = refused
        }
        reload()
    }

    /// A rule whose approval may already be in its skill is read-only until recovery has checked that skill: reloading
    /// does it when Skills are available and learnings.json can be written.
    func checkingReason(_ learning: Learning) -> String? { learning.pending == nil ? nil : LearningsStore.checking }

    static let interruptedText = "Interrupted. The last try may have been charged."

    /// Approving with no reply while nothing here waits on it: VoxClip stopped, or the connector failed after sending.
    func isInterrupted(_ learning: Learning) -> Bool {
        learning.isInterrupted && busy != learning.id && held[learning.id]?.request != learning.request
    }

    /// "Approve", or "Try again" after an interruption, with the price once it is shown.
    func approveTitle(_ learning: Learning) -> String {
        let verb = isInterrupted(learning) ? "Try again" : "Approve"
        guard quote?.id == learning.id, let price = quote?.prepared.maximumUSD else { return verb }
        return "\(verb) · up to \(EditorModel.makeItDollars(price))"
    }

    func priceReason(_ learning: Learning) -> String? {
        guard let prepared = quote?.prepared, quote?.id == learning.id, let amount = prepared.maximumUSD else { return nil }
        guard let chat = app?.openChat(project: learning.projectId) else { return Self.openProjectReason }
        // A priced request writes its receipt into its project, so nothing is paid while that project can't take it (r25 E1,
        // E2): a missing recording, a read-only version, a switch or a close.
        if let reason = chat.writeReason { return reason }
        if !chat.keyApproved(prepared) { return AgentSkillDraft.keyApprovalReason }
        if let full = chat.receiptRoomReason { return full }
        guard let left = chat.capLeft, left >= amount else { return "This request would exceed the video's cap." }
        return chat.isRunning ? "Wait until the running turn finishes." : nil
    }

    @discardableResult
    func approve(_ learning: Learning) -> Task<Void, Never>? {
        guard approveReason(learning) == nil, let app, let shared = app.shared, let store else { return nil }
        let skills = SkillEditorStore(shared: shared.root, data: app.locations.root)
        if let paid = learning.request, learning.reply == nil, let reply = held[learning.id], reply.request == paid {
            // Claude answered and learnings.json couldn't take the reply: store it now and save, with no second request.
            complete(reply, store: store, skills: skills)
            return Task {}
        }
        let recipe = skills.library().entries.first { $0.name == learning.skill }.map { SkillPassages.hash($0.markdown) }
        if let paid = learning.request, learning.reply != nil, learning.recipe == recipe, let recipe {
            // Claude already answered this request for this recipe: finish the save, with no second request.
            guard begin(learning.id, rule: learning.rule, skill: learning.skill, recipe: recipe, store: store, skills: skills) == paid else { return nil }
            finish(learning.id, request: paid, store: store, skills: skills)
            return Task {}
        }
        busy = learning.id
        rowErrors[learning.id] = nil
        let task = Task { [weak self] in
            guard let self else { return }
            defer { if quote == nil { busy = nil }; self.task = nil }
            do {
                // It sends on the agent its approval is checked for (#112).
                let chat = app.openChat(project: learning.projectId)
                let connector = chat?.requestConnector(for: learning.connector) ?? app.connector(learning.connector)
                var binding: AgentChatBinding?
                if case .ready(let ready) = chat?.pricedBinding(for: learning.connector, model: learning.model) { binding = ready }
                let prepared = try await AgentSkillDraft.prepareLearning(learning, skills: skills, shared: shared, connector: connector,
                                                                         binding: binding)
                try Task.checkCancellation()
                if prepared.maximumUSD != nil {
                    // A priced quote is kept only for a binding this thread allowed; otherwise the line says what to do.
                    guard prepared.binding != nil, chat?.keyApproved(prepared) == true else {
                        // The real check found a key: the line offers Allow for that binding from now on (#112).
                        chat?.noteNeedsApproval(prepared.binding)
                        rowErrors[learning.id] = chat == nil ? Self.openProjectReason : AgentSkillDraft.keyApprovalReason
                        return
                    }
                    quote = (learning.id, learning.rule, learning.skill, prepared)
                    busy = nil
                    return
                }
                guard let request = begin(learning.id, rule: learning.rule, skill: learning.skill, recipe: prepared.recipe ?? "", store: store,
                                          skills: skills) else { return }
                let dispatch = AgentSkillDraft.Dispatch()
                do {
                    let edit = try await prepared.sendEdit(approved: false, approvedIn: nil, dispatch: dispatch)
                    try Task.checkCancellation()
                    complete(.init(id: learning.id, request: request, rule: learning.rule, skill: learning.skill, edit: edit), store: store, skills: skills)
                } catch { fail(learning.id, request: request, error, sent: dispatch.wasSent) }
            } catch is CancellationError {
            } catch {
                rowErrors[learning.id] = (error as? SkillEditorStore.EditError)?.message ?? "VoxClip couldn’t reach the connector. The skill is unchanged."
            }
        }
        self.task = task
        return task
    }

    /// Approve sends the wording shown: the draft is saved first. If it can't be saved, the row says why and nothing is sent.
    @discardableResult
    func approve(_ id: String, draft: String) -> Task<Void, Never>? {
        guard reword(id, draft), let current = learnings.first(where: { $0.id == id }) else { return nil }
        return approve(current)
    }

    /// The priced Approve or Try again, after saving the draft shown. A changed rule needs a new price, so nothing is sent then.
    @discardableResult
    func confirmQuote(_ id: String, draft: String) -> Task<Void, Never>? {
        guard reword(id, draft) else { return nil }
        return confirmQuote()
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
        let skills = SkillEditorStore(shared: shared.root, data: app.locations.root)
        guard let request = begin(learning.id, rule: quote.rule, skill: quote.skill, recipe: prepared.recipe ?? "", store: store, skills: skills) else {
            hold.release()
            return nil
        }
        busy = learning.id
        let task = Task { [weak self] in
            var captured = false
            // Charged once, when the request is sent: held against the cap now, and recorded on the project so a reopened
            // editor still counts it.
            let capture: @MainActor @Sendable () -> Void = {
                guard !captured else { return }
                captured = true
                _ = hold.capture(amount)
                chat.recordLearningCharge(project: learning.projectId, turnID: learning.turnId, skill: quote.skill, usd: amount)
            }
            let dispatch = AgentSkillDraft.Dispatch { Task { @MainActor in capture() } }
            let held = chat.holdCharge(.init(dispatch: dispatch, capture: { capture() },
                                             withdrawn: { [weak self] in
                                                 if self?.busy == learning.id { self?.task?.cancel() }
                                             }))
            defer {
                if let held { chat.releaseCharge(held) }
                if dispatch.wasSent { capture() }
                hold.release()
                self?.busy = nil
                self?.task = nil
                self?.paidRequest = nil
            }
            guard let self else { return }
            // A chat that already closed holds nothing: the request is withdrawn before it is sent.
            guard held != nil else {
                _ = dispatch.withdraw()
                withdrawn(learning.id, request: request, store: store)
                return
            }
            do {
                // The Core sends only when the thread approved this request's own binding (#112).
                let edit = try await chat.sendEdit(prepared, dispatch: dispatch)
                try Task.checkCancellation()
                complete(.init(id: learning.id, request: request, rule: quote.rule, skill: quote.skill, edit: edit), store: store, skills: skills)
            } catch {
                if dispatch.wasWithdrawn { withdrawn(learning.id, request: request, store: store) }
                else { fail(learning.id, request: request, error, sent: dispatch.wasSent) }
            }
        }
        self.task = task
        paidRequest = task
        return task
    }

    /// Binds a new request to the wording about to be sent. Nothing is dispatched when this fails.
    private func begin(_ id: String, rule: String, skill: String, recipe: String, store: LearningsStore, skills: SkillEditorStore) -> String? {
        do {
            let request = try store.begin(id, rule: rule, skill: skill, recipe: recipe, skills: skills).request
            rowErrors[id] = nil
            reload()
            return request
        } catch {
            rowErrors[id] = Self.message(error)
            reload()
            return nil
        }
    }

    static let unsavedLearnings = "VoxClip couldn’t save your learnings. Nothing was sent."

    private static func message(_ error: Error) -> String {
        (error as? SkillEditorStore.EditError)?.message ?? (error as? LearningsStore.ReadError)?.message ?? unsavedLearnings
    }

    static let replyHeld = "VoxClip couldn’t save your learnings. Approve again to save the rule; it won’t be charged again."

    /// Stores Claude's reply on the offer before the skill is saved. If learnings.json can't take it, the reply is
    /// held here and Settings says so.
    private func complete(_ reply: HeldReply, store: LearningsStore, skills: SkillEditorStore) {
        let id = reply.id
        do {
            _ = try store.record(id, request: reply.request, reply: reply.edit)
            held[id] = nil
            rowErrors[id] = nil
        } catch is LearningsStore.Superseded {
            held[id] = nil
            reload()
            return
        } catch {
            held[id] = reply
            rowErrors[id] = nil
            reload()
            return
        }
        finish(id, request: reply.request, store: store, skills: skills)
    }

    /// Stores a held reply and saves its rule, with no second request.
    func saveHeld(_ id: String) {
        guard let reply = held[id], let store, let skills else { return }
        complete(reply, store: store, skills: skills)
    }

    /// The rule whose paid reply learnings.json still can't take after one more try. Each is given once, by its request in
    /// `shown`; Settings shows every reply in `heldReplies`, whether or not its row loads.
    func unstoredReply(shown: inout Set<String>) -> String? {
        for reply in heldReplies { saveHeld(reply.id) }
        return heldReplies.first { shown.insert($0.request).inserted }?.id
    }

    private func finish(_ id: String, request: String, store: LearningsStore, skills: SkillEditorStore) {
        do { _ = try store.approve(id, request: request, skills: skills) }
        catch is LearningsStore.Superseded {}
        catch { rowErrors[id] = (error as? SkillEditorStore.EditError)?.message ?? Self.replyHeld }
        reload()
        if let app, app.skillsSettings.store != nil, !app.skillsSettings.hasUnsaved { app.skillsSettings.load(skills) }
    }

    static let closedBeforeSent = "The project closed before this was sent, so nothing was charged. Approve again to try."

    /// The request was withdrawn before it went out because its project closed (r24 D3): nothing was sent or charged.
    private func withdrawn(_ id: String, request: String, store: LearningsStore) {
        _ = try? store.notSaved(id, request: request, reason: Self.closedBeforeSent)
        reload()
    }

    /// A failed request. Once it went out it may have been charged, so unless Claude's reply itself was unusable, the offer
    /// keeps its request and shows as interrupted; the creator retries it knowingly. Before that, nothing started: Not saved.
    private func fail(_ id: String, request: String, _ error: Error, sent: Bool) {
        guard !(error is CancellationError), let store else { return }
        if sent && !(error is SkillEditorStore.EditError) {
            reload()
            return
        }
        let reason = (error as? SkillEditorStore.EditError)?.message ?? "VoxClip couldn’t reach the connector. The skill is unchanged."
        _ = try? store.notSaved(id, request: request, reason: reason)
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
                    .disabled(learnings.checkingReason(learning) != nil)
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
                        .disabled(learnings.checkingReason(learning) != nil)
                        .help(learnings.checkingReason(learning) ?? "")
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
                ForEach(model.heldReplies) { reply in HeldReplySection(model: model, reply: reply).id(Self.heldRow(reply.id)) }
                if let error = model.loadError { Text(error).foregroundStyle(.secondary) }
                if model.learnings.isEmpty && model.loadError == nil && model.heldReplies.isEmpty {
                    Text("No learnings yet. When you state a preference, or keep undoing the same kind of change, Claude may offer a rule for one of your skills here.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.learnings.reversed()) { learning in
                    LearningRow(app: app, model: model, learning: learning).id(learning.id)
                }
            }
            .formStyle(.grouped)
            .onAppear { model.reload(); if let id = model.focused { proxy.scrollTo(row(id), anchor: .top) } }
            .onChange(of: model.focused) { _, id in if let id { withAnimation { proxy.scrollTo(row(id), anchor: .top) } } }
        }
    }

    private static func heldRow(_ id: String) -> String { "held-" + id }
    private func row(_ id: String) -> String { app.learnings.heldReplies.contains { $0.id == id } ? Self.heldRow(id) : id }
}

/// A paid reply that is only in memory: the save error, and what Claude's edit adds and removes, to copy.
@MainActor private struct HeldReplySection: View {
    let model: LearningsModel
    let reply: LearningsModel.HeldReply

    var body: some View {
        let preview = reply.preview
        Section {
            Text(reply.rule)
            Text(LearningsModel.replyHeld).font(.caption).foregroundStyle(.secondary)
            if !preview.added.isEmpty { passage("Adds to \(reply.skill)", preview.added) }
            if !preview.removed.isEmpty { passage("Removes from \(reply.skill)", preview.removed) }
            // The rule's own row has Approve, when it loaded.
            if !model.learnings.contains(where: { $0.id == reply.id }) { Button("Approve") { model.saveHeld(reply.id) } }
        } header: {
            Text("Not saved yet")
        }
        .accessibilityIdentifier("voxclip.learnings.held.\(reply.id)")
    }

    private func passage(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(text).font(.callout.monospaced()).textSelection(.enabled)
        }
    }
}

@MainActor private struct LearningRow: View {
    let app: AppModel
    let model: LearningsModel
    let learning: Learning
    @State private var draft = ""
    @FocusState private var editing: Bool

    private var editable: Bool { learning.state != .approved && model.busy != learning.id && model.checkingReason(learning) == nil }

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
        let label = LearningsModel.evidenceLabel(evidence)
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
                    .disabled(model.checkingReason(learning) != nil)
            }
        case .notSaved: Text("\(SkillPassages.notSavedPrefix) \(learning.reason ?? "")").font(.caption).foregroundStyle(.secondary)
        case .approving where model.isInterrupted(learning):
            Text(LearningsModel.interruptedText).font(.caption).foregroundStyle(.secondary)
        case .offered, .approving: EmptyView()
        }
    }

    @ViewBuilder private var actions: some View {
        if learning.state != .approved {
            if model.busy == learning.id { Text("Working the rule into \(learning.skill)…").font(.caption).foregroundStyle(.secondary) }
            if model.quote?.id == learning.id, model.quote?.prepared.maximumUSD != nil {
                Text("Billed to your key.").font(.caption).foregroundStyle(.secondary)
                HStack {
                    ChatAction(title: model.approveTitle(learning), reason: model.priceReason(learning)) {
                        model.confirmQuote(learning.id, draft: draft)
                    }
                    Button("Not now") { model.cancelQuote() }.controlSize(.small)
                }
            } else {
                if let needed = model.neededApproval(learning) {
                    // The rule's own binding asks first, here on its line (#112); Approve then shows the price. The button
                    // grants the offer it rendered.
                    ChatAction(title: "Allow \(needed.label) for This Thread", reason: model.allowReason(learning)) {
                        Task { await model.allow(learning, offer: needed.offer) }
                    }
                    .accessibilityIdentifier("voxclip.learning.allow")
                }
                HStack(alignment: .top) {
                    ChatAction(title: model.approveTitle(learning), reason: model.approveReason(learning)) {
                        model.approve(learning.id, draft: draft)
                    }
                    if learning.state != .declined {
                        Button("Decline") { model.decline(learning.id) }.controlSize(.small)
                            .disabled(model.checkingReason(learning) != nil)
                            .accessibilityLabel("Decline the rule for \(learning.skill)")
                    }
                }
            }
        }
    }
}
