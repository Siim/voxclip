import Foundation
import VoxClipCore

/// Voices one planned rewrite with Rewrite's own session and take plan (doc/design.md §6.7): the planner's words are the
/// session's proposal, and the driver takes the steps a creator would, in the panel's own controls, within the run's
/// budget. Each priced step is checked against the budget before it runs; the click on ✦ Make it postable is its
/// approval, so the existing quote, approval and spend ledger paths authorize it. It never discards paid work the video
/// could still use, never sends the words to the AI again on its own, and stops (leaving Rewrite open) where the creator
/// is needed: it never answers a question it may not (Discard Takes, the close's Discard and Close).
@MainActor final class MakeItRewriteDriver {
    let editor: EditorModel
    let request: MakeItRewriteRequest
    private var session: RewriteSession?
    private var joinNotes: [Int] = []
    /// The control the last step pressed, for the smoke's observation.
    private var pressed: String?
    /// Phrases kept as recorded because the use-time guard blocked them (voice-lab §6.9): no click of the creator's.
    private var keptBlocked: [Int] = []
    /// Set once the driver finished the Rewrite with every phrase as recorded.
    private var finishedAsRecorded: MakeItRewriteOutcome.Result?

    init(editor: EditorModel, request: MakeItRewriteRequest) { self.editor = editor; self.request = request }

    /// The footer, link and chip controls the driver may press, in the order a creator reaches for them. Discard, Done,
    /// Keep original words, Keep My Original Audio, Ask again and Try again are never pressed: each gives up a take or sends
    /// again. Keep My Words (changes too long for the video, nothing paid) gives up nothing, so a run never waits on the
    /// creator for it (ai.md §12.9). Keep My Original Audio shows only over paid takes Use couldn't put in, so the run stops
    /// there with the takes kept in Rewrite (`useStopped`).
    static let order = ["approveTakeQuote", "useTakes", "chooseTake", "takeQuote-", "prepareTakes", "makeTakes", "keepFixing",
                        "withinSentence", "revoiceAll", "mergePhrases", "freshPrice", "reviewTakes", "showTakes", "keepMyWords",
                        "chooseDuration", "keepAll", "useTake"]
    /// Controls whose click costs money; they run only within the budget.
    static func pricedID(_ id: String) -> Bool { id.hasPrefix("takeQuote-") || id.hasPrefix("approveTakeQuote") || id.hasPrefix("keepFixing") }

    func run() async -> MakeItRewriteOutcome {
        let voiceLabOn: Bool = editor.app.voiceLabRewriteEnabled
        guard voiceLabOn else {
            return MakeItRewriteOutcome(result: .unavailable("Turn on Voice Lab and make your voice to voice rewrites. Nothing was sent."))
        }
        // An open Rewrite with paid work (takes, or a whole clip's voice or lip sync) is the creator's to finish, where they
        // can see it; one on no tab (its clip gone) can't be, so it closes and says so (`EditorModel.closeRewrite`).
        if let open = editor.openRewrite, open.isOpen {
            guard !open.asksBeforeClosing, editor.closeRewrite(returnFocus: false) else {
                return MakeItRewriteOutcome(result: .needsYou("Finish the open Rewrite first. " + open.paidWorkKept.kept + "."))
            }
        }
        guard let session = open() else {
            return MakeItRewriteOutcome(result: .needsYou("Rewrite couldn't place these words. Change to try it yourself."))
        }
        self.session = session
        session.onAutomaticTakeCharge = request.purchaseSaved
        defer { session.onAutomaticTakeCharge = nil }
        #if DEBUG
        await editor.makeItGeneration?(session)
        #endif
        // The same free fit round a Rewrite reply gets (ai.md §12.9); a line still too long then keeps its words.
        if !session.blockedVoiceOrdinals.isEmpty { await session.beginAutomaticWordingFit() }
        let before = Set(editor.project.voiceLab.segments.map(\.id))
        var spent = Decimal(0)
        for _ in 0..<32 {
            await settle()
            spent = max(spent, session.takePlan?.spent.usd ?? Decimal(0))
            #if DEBUG
            if let pressed { await editor.makeItStepObserver?(pressed) }
            #endif
            pressed = nil
            guard session.isOpen else { break }
            if let blocked = await step(session, spent: spent) {
                spent = max(spent, session.takePlan?.spent.usd ?? Decimal(0))
                return MakeItRewriteOutcome(result: blocked, spent: spent, joinNotes: joinNotes, keptAsRecorded: keptBlocked.count)
            }
        }
        spent = max(spent, session.takePlan?.spent.usd ?? Decimal(0))
        let added = editor.project.voiceLab.segments.map(\.id).filter { !before.contains($0) }
        if !added.isEmpty, !session.isOpen {
            return MakeItRewriteOutcome(result: .voiced(segments: added), spent: spent, joinNotes: joinNotes, keptAsRecorded: keptBlocked.count)
        }
        let note = (session.task.footer.note ?? "").split(separator: "\n").first.map(String.init) ?? ""
        return MakeItRewriteOutcome(result: .needsYou(note.isEmpty ? "Rewrite is waiting for you. Change to finish it." : note), spent: spent, joinNotes: joinNotes)
    }

    /// Opens Rewrite on the planned words: the session's reply is the planner's text, reviewed as any reply is.
    private func open() -> RewriteSession? { Self.openSession(editor: editor, clipID: request.clipID, range: request.range, text: request.text) }

    /// Rewrite over `range` with `text` as its reply, reviewed as any reply is (also a whole clip's, MakeItWholeClip.swift).
    static func openSession(editor: EditorModel, clipID: String, range: ClosedRange<Int>, text: String) -> RewriteSession? {
        let app = editor.app
        let provider = app.providers.first { $0.id == app.string("llm.connector") }
        let connector = provider.map { provider in
            RewriteConnector(connector: app.connector(provider.id), model: app.string("llm.model.\(provider.id)", fallback: provider.defaultModel ?? ""),
                             name: provider.shortName, group: provider.group, plan: provider.id == "codex" ? "ChatGPT plan" : "Claude plan")
        }
        let envelope = editor.waveform.map { AudioEnvelope(sampleRate: Double(editor.project.media.source.audio?.sampleRate ?? 48_000), levels: $0.fine) }
        let prices = app.shared.flatMap { try? VoiceLabPriceCatalog.load(shared: $0) }
        let session = RewriteSession(editor: editor, scope: .selection(range), envelope: envelope, connector: connector, prices: prices, forClipID: clipID,
            consent: { [weak editor] in
                guard let editor, let provider else { return false }
                return await editor.rewriteConsent(provider: provider)
            })
        editor.openRewrite = session
        do { try session.receivePassage(text) } catch { editor.closeRewrite(returnFocus: false); return nil }
        session.finishRun(seconds: 0)
        guard session.isOpen, session.review != nil else { editor.closeRewrite(returnFocus: false); return nil }
        return session
    }

    /// One step: a question first (only the takes' own price may be approved), then a join-only take, then the
    /// furthest-reaching control. Nil to go on; a result to stop with.
    private func step(_ session: RewriteSession, spent: Decimal) async -> MakeItRewriteOutcome.Result? {
        let task = session.task
        if let confirm = task.confirm {
            guard confirm.confirm.id.hasPrefix("approveTakeQuote") else {
                if confirm.confirm.id == "allowVoiceProvider" { return .needsYou("Allow ElevenLabs in Rewrite to voice this fix. Nothing was sent.") }
                return .needsYou(confirm.question.split(separator: "\n").first.map(String.init) ?? "Rewrite is asking you something.")
            }
            return await press(confirm.confirm, session: session, spent: spent)
        }
        if acceptJoinOnlyTakes(session) { return nil }
        if keepBlockedPhrases(session) { return nil }
        if let finished = await finishAsRecorded(session, spent: spent) { return finished }
        switch Self.next(in: session) {
        case .press(let action): return await press(action, session: session, spent: spent)
        case .stop(let result): return result
        }
    }

    /// What the driver does next in `session`'s footer and chips: the first control of `order` it shows, else it stops.
    /// Use that couldn't put paid takes in (the footer offers Keep My Original Audio, which leaves every take out) stops
    /// with the takes kept in Rewrite, and names why.
    enum Next { case press(PanelAction), stop(MakeItRewriteOutcome.Result) }
    static func next(in session: RewriteSession) -> Next {
        let task = session.task
        var actions = [task.footer.primary, task.footer.link].compactMap { $0 }
        for card in task.cards { if case .nextSteps(let steps) = card { actions += steps.chips.map(\.action) } }
        if task.footer.primary?.id == "keepOriginalAudio", session.hasUnusedPaidWork { return .stop(useStopped(session)) }
        for id in order {
            if let action = actions.first(where: { $0.id.hasPrefix(id) }) { return .press(action) }
        }
        return .stop(.needsYou((task.footer.note ?? "").split(separator: "\n").first.map(String.init) ?? "Rewrite is waiting for you."))
    }

    /// "Use couldn't put the takes in: {why}. Your paid takes are kept in Rewrite."
    static func useStopped(_ session: RewriteSession) -> MakeItRewriteOutcome.Result {
        let why = session.takePlanFailure.map(session.takePlanCopy) ?? session.problem
        let line = why.trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = line.isEmpty ? "" : " " + (line.hasSuffix(".") ? line : line + ".")
        return .needsYou("Use couldn't put the takes in:" + reason + " Your paid takes are kept in Rewrite.")
    }

    /// Presses `action`; a priced one only while its price fits what is left of the budget.
    private func press(_ action: PanelAction, session: RewriteSession, spent: Decimal) async -> MakeItRewriteOutcome.Result? {
        var price: Decimal?
        if action.priced || Self.pricedID(action.id) {
            price = action.id.hasPrefix("keepFixing") ? session.autoFix.capped?.usd : session.takePlan?.estimate?.usd
            guard let budget = request.budget, let price, spent + price <= budget else { return .overCap(nextUSD: price) }
        }
        let pending = session.takesTask
        pressed = "Make it postable presses [\(action.title)]"
        action.perform()
        // An approved price also lets Rewrite fix stuck phrases on its own; that allowance stays inside the budget.
        if let price, let budget = request.budget, session.autoFix.armed {
            session.autoFix.allowance = min(session.autoFix.allowance, max(0, budget - spent - price))
        }
        if let started = session.takesTask, pending.map({ $0 != started }) ?? true { await started.value }
        return nil
    }

    /// A take whose only problem is the join's loudness is chosen (lead decision for Make it postable); its review row
    /// says "join may sound slightly louder · ▶". True when one was chosen.
    private func acceptJoinOnlyTakes(_ session: RewriteSession) -> Bool {
        guard let plan = session.takePlan, !session.takesBusy else { return false }
        // Rewrite now chooses such a take itself (ADR-R39); the review still names its join.
        for phrase in plan.phrases where !phrase.leftOut && phrase.selected?.row.hasJoinAdvisory == true && !joinNotes.contains(phrase.id) {
            joinNotes.append(phrase.id)
        }
        for phrase in plan.phrases where !phrase.leftOut {
            if let selected = phrase.selected, selected.row.selectable, !selected.row.requiresJoinAdvisoryAcceptance { continue }
            let candidate = phrase.selected.flatMap { $0.row.selectable && $0.row.requiresJoinAdvisoryAcceptance ? $0 : nil }
                ?? phrase.takes.first { $0.row.selectable && $0.row.requiresJoinAdvisoryAcceptance }
            guard let take = candidate else { continue }
            var chosen = false
            session.mutateLipsync(phrase: phrase.id) { chosen = plan.select(take: take.id, phrase: phrase.id) }
            if chosen {
                pressed = "Make it postable uses phrase \(phrase.id + 1)'s take (join advisory only)"
                if !joinNotes.contains(phrase.id) { joinNotes.append(phrase.id) }
                session.autoChooseVideo(plan)
                session.showProposal()
                return true
            }
        }
        return false
    }

    /// A phrase the use-time guard blocked is kept as recorded with no click (lead decision for Make it postable and
    /// ✦ Claude does it all); the other phrases go on. True when one was kept.
    private func keepBlockedPhrases(_ session: RewriteSession) -> Bool {
        guard let plan = session.takePlan, !session.takesBusy else { return false }
        let waiting = plan.phrases.filter(RewriteSession.waitsOnBlock)
        guard !waiting.isEmpty else { return false }
        for phrase in waiting {
            session.keepOriginal(phrase: phrase.id)
            if !keptBlocked.contains(phrase.id) { keptBlocked.append(phrase.id) }
        }
        pressed = "Make it postable keeps \(ClipTakePlan.phraseList(waiting.map { $0.id + 1 })) as recorded (not the voice owner)"
        return true
    }

    /// Nothing is left to voice (every phrase kept as recorded, or a source that can't be read): the Rewrite's text fixes
    /// are applied as free edits when it has any, and the Rewrite ends. Nil while there is something to voice.
    func finishAsRecorded(_ session: RewriteSession, spent: Decimal) async -> MakeItRewriteOutcome.Result? {
        guard !session.takesBusy, !session.wordingIsLocked,
              let primary = session.task.footer.primary, primary.id == "apply" || primary.id == "closeRewrite" else { return nil }
        // Settled: the guard blocked every phrase, the source can't be read, every phrase keeps its audio (its take could
        // not go into the video, or its rounds ended), or no change is left to voice (each too long for its slot).
        let plan = session.takePlan
        let settled = plan.map { $0.settledWithBlocks || RewriteSession.settlesPlan($0.failure) || $0.phrases.allSatisfy(\.leftOut) }
            ?? session.includedVoice.isEmpty
        guard settled else { return nil }
        let problem = plan?.problem ?? ""
        let reason = !keptBlocked.isEmpty ? "It doesn't sound like your voice here, so nothing was sent."
            : !problem.isEmpty ? problem : session.autoFix.notes.last ?? "Your words stay as recorded."
        pressed = "Make it postable presses [\(primary.title)]"
        // Every phrase keeps its recorded audio by Rewrite's own rules, so none of its paid takes can go in: the Rewrite is
        // complete. Done, or Apply N text fixes once the fixes are in, closes it with no question left up, as both did before
        // closing asked about such takes (S-duration-claude, DC1); nothing waits on the creator for takes no phrase can use.
        editor.closingUnasked {
            primary.perform()
            if session.isOpen { editor.closeRewrite(returnFocus: false) }
        }
        return .keptAsRecorded(primary.id == "apply" ? reason + " Its text fixes are applied." : reason)
    }

    /// Waits until the session has nothing in flight. The limit only stops a session that never settles.
    private func settle(timeout: Double = 600) async {
        let start = ProcessInfo.processInfo.systemUptime
        var calm = 0
        while ProcessInfo.processInfo.systemUptime - start < timeout {
            if busy { calm = 0 } else { calm += 1; if calm >= 3 { return } }
            try? await Task.sleep(for: .milliseconds(calm > 0 ? 5 : 40))
        }
    }

    private var busy: Bool {
        guard let session, session.isOpen else { return false }
        if case .running = session.task.state { return true }
        if session.isProposing || session.takesBusy || session.isReasking || session.wordingFit.running { return true }
        if session.wordingFit.measured?.preparing == true || session.takePlan?.lipsync.usingTakes == true || session.autoFix.work != nil { return true }
        return false
    }
}
