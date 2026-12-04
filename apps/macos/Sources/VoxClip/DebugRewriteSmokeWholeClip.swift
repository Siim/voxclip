#if DEBUG
import AVFoundation
import Foundation
import VoxClipCore
import VoxClipMedia

// Revoice the whole clip (doc/release.md; ADR-R46, design.md R2 "How should it sound?"), over one clip of the script with
// most of its sentences rewritten. The voice is the scripted ElevenLabs through Rewrite's own take path (the script's
// parts, the guard, the takes' checks, the matched picture); fal.ai is the one stand-in: its lip sync returns at once at
// the tables' price, after the picture is matched, so nothing leaves the Mac.
// - S-revoice-whole: W1 the card with the callout, both prices from the tables and the chip; W2 Running then Review with
//   Script, Voice, Fit and Lip sync done, nothing in the clip yet; W3 Use Whole Clip is one undo step with the record,
//   the stage tag over the clip and the export's disclosure line; the project saves and reopens with it; Undo takes it out.
// - S-revoice-whole-claude: Claude mode's quote says stitched and the price fits the cap: revoiced with no click.
// - S-revoice-whole-over-cap: the price passes the cap: the patch goes on, the offer waits, nothing is sent.
// - S-revoice-whole-cancel: Cancel during the lip sync keeps the clip; Try Again pays only the lip sync.
// - S-revoice-whole-legacy-redo: A saved lipsync-2 take stays in use until Use on its sync-3 redo.
// - S-revoice-whole-cuts: the same clip with a cut "um" before each of its later sentences (voice-lab §8.14 item 3): the
//   parts tile the clip, so a filler before a part's first word is absorbed and the run reaches Review and Use (WK1).
// - S-revoice-whole-midtake: the clip opens mid-take on a word touching the one before it, with no silence (voice-lab §8.4,
//   a clip's own edges): the first part's hard seam is the clip's output edge, the run reaches Review and Use, and the full
//   take renders the clip's segments too (WM1, WM2).
// - S-revoice-whole-tightened: the clip's sentence pauses are tightened, so the clip as edited is shorter than its source span
//   (ADR-R46, "One timeline"): the price, the Fit line and the lip sync read the clip as edited, and Use puts in a picture of
//   the clip's own cuts at zoom 1 that renders the clip's edited length (WT1, WT2).
// - S-revoice-whole-short: the voice comes out 35% shorter than the clip (MVP45's 20.2 s for 31.3 s): the Fit step matches
//   the picture first, plays it 1.2×, lays the rest out on the pauses and trims; the lip sync is priced on that picture and
//   the record keeps its speed; the segment's sped cut renders at its own output length (WS1, WS2).
// - S-revoice-whole-retry: the short voice's sped picture fails its preparation once (MVP45's stale stop): Fit stops with what failed, logged
//   with its real case, no lip-sync call and no priced Try Again; a retry prepares the picture again on the paid voice and
//   reaches Review (WR1, WR2).

extension DebugRewriteSmoke {
    /// Five of the eight sentences said differently: well over 40% of the clip's words.
    nonisolated static let wholeClipChanges = [
        ("Today I want to show you how cloud tools edit video.", "This morning let me walk everyone through hosted apps cutting footage."),
        ("First we record a short clip in one take.", "Initially our team films brief material during single sessions."),
        ("Then we fix the words we got wrong.", "Afterwards mistakes get corrected wherever speech slipped."),
        ("We keep the pauses that sound natural and remove the ones that drag.", "Natural silences remain while slow gaps disappear completely."),
        ("Finally we export the clip and share it with our friends.", "Lastly everyone renders projects then posts them online quickly."),
    ]

    /// The clip and the Rewrite end a sentence before the recording does (the last sentence's 16 words).
    private static func wholeClipFixture() -> Fixture {
        let lastSentence = "That is the whole idea, and it only takes a few minutes from start to finish."
        let reply = replace(wholeClipChanges).replacingOccurrences(of: " " + lastSentence, with: "")
        var fixture = Fixture(rewrites: [.passage(reply)], voice: RewriteSmokeVoiceScript(exactFit: true))
        fixture.lastWord = baseScript.split(separator: " ").count - lastSentence.split(separator: " ").count - 1
        fixture.wholeClip = true
        return fixture
    }

    private static func wholeClipWrongWordsFixture() -> Fixture {
        var fixture = wholeClipFixture()
        let lastSentence = "That is the whole idea, and it only takes a few minutes from start to finish."
        func shortGaps(_ text: String) -> String {
            text.replacingOccurrences(of: ". ", with: "! ").replacingOccurrences(of: "friends!", with: "friends.")
        }
        fixture.script = shortGaps(fixture.script)
        let reply = replace(Array(wholeClipChanges.prefix(1))).replacingOccurrences(of: " " + lastSentence, with: "")
        fixture.rewrites = [.passage(shortGaps(reply))]
        fixture.voice.exactFit = false
        return fixture
    }

    /// The whole-clip clip with a cut "um" right before each later sentence, touching its first word: a part that starts
    /// there would have its seam beside the cut if the parts didn't tile the clip.
    private static func wholeClipCutsFixture() -> Fixture {
        var fixture = wholeClipFixture()
        let starts = ["First we", "Then we", "We keep", "The captions", "Every change", "Finally we"]
        for start in starts { fixture.script = fixture.script.replacingOccurrences(of: ". " + start, with: ". um " + start) }
        fixture.lastWord = (fixture.lastWord ?? 0) + starts.count
        fixture.cutFillers = true
        return fixture
    }

    /// The whole-clip clip opening mid-take: "And so" comes before it, and "so" ends exactly where the clip's first word
    /// starts, as Whisper's back-to-back word ends do, so no seam can sit in a silence before the clip.
    private static func wholeClipMidTakeFixture() -> Fixture {
        var fixture = wholeClipFixture()
        fixture.script = "And so " + fixture.script
        fixture.firstWord = 2
        fixture.lastWord = (fixture.lastWord ?? 0) + 2
        fixture.touchingAfter = 1
        return fixture
    }

    /// The whole-clip clip with every sentence pause tightened to 0.15 s: the clip as edited is about 3 s shorter than the
    /// source under its parts.
    private static func wholeClipTightenedFixture() -> Fixture {
        var fixture = wholeClipFixture()
        fixture.tightenPauses = true
        return fixture
    }

    /// The whole-clip clip with every take 35% shorter than its slot: the user's MVP45 voice (20.2 s for 0:31.3).
    private static func wholeClipShortFixture() -> Fixture {
        var fixture = wholeClipFixture()
        fixture.voice.lengthFactor = 0.65
        return fixture
    }

    private static func usedRevoiceFixture() -> Fixture {
        var fixture = wholeClipFixture()
        fixture.voice.exactFit = false
        return fixture
    }

    static var wholeClipScenarios: [Definition] { [
        Definition(id: "S-voice-full-take", title: "find Voice on Full Take without a rewrite, Use, and redo from the same panel",
                   requiresCompletion: false, fixture: wholeClipShortFixture()) { harness in
            try await harness.voiceFullTake()
        },
        Definition(id: "S-voice-too-long", title: "Voice shows why a take over five minutes can’t be lip-synced",
                   requiresCompletion: false, fixture: wholeClipFixture()) { harness in
            try await harness.voiceFullTake(tooLong: true)
        },
        Definition(id: "S-revoice-whole", title: "a heavily rewritten clip: How should it sound? → Revoice Whole Clip → Review → Use, one undo step, saved",
                   requiresCompletion: false, fixture: wholeClipFixture()) { harness in
            try await harness.revoiceWholeClip()
        },
        Definition(id: "S-revoice-whole-adopt", title: "a new Rewrite prices the journaled parts for their word checks only",
                   requiresCompletion: false, fixture: wholeClipFixture()) { harness in
            try await harness.quoteAdoptableWholeClip()
        },
        Definition(id: "S-rewrite-used-revoice", title: "open Rewrite on the same clip after using its lip-synced revoice",
                   requiresCompletion: false, fixture: usedRevoiceFixture()) { harness in
            try await harness.rewriteUsedRevoice()
        },
        Definition(id: "S-whole-clip-keeps-unavailable-draft", title: "Use Whole Clip keeps the unavailable phrase's draft",
                   requiresCompletion: false, fixture: wholeClipFixture()) { harness in
            try await harness.wholeClipKeepsUnavailableDraft()
        },
        Definition(id: "S-rewrite-used-revoice-partial", title: "Rewrite inside a used lip-sync offers a free Undo before sending",
                   requiresCompletion: false, fixture: usedRevoiceFixture()) { harness in
            try await harness.rewriteUsedRevoice(partial: true)
        },
        Definition(id: "S-revoice-whole-selected-voice", title: "one click reaches lip sync without checking the generated speaker or retrying",
                   requiresCompletion: false, fixture: wholeClipFixture()) { harness in
            try await harness.revoiceWholeClip(driftFirstTake: true)
        },
        Definition(id: "S-revoice-whole-cuts", title: "a rewritten clip with a cut filler before each sentence: the parts tile the clip and reach Review",
                   requiresCompletion: false, fixture: wholeClipCutsFixture()) { harness in
            try await harness.revoiceWholeClip(cuts: true)
        },
        Definition(id: "S-revoice-whole-midtake", title: "a rewritten clip that opens mid-take on a word touching the one before it: Review and Use",
                   requiresCompletion: false, fixture: wholeClipMidTakeFixture()) { harness in
            try await harness.revoiceWholeClip(midTake: true)
        },
        Definition(id: "S-revoice-whole-tightened", title: "a rewritten clip with tightened pauses: the voice is laid out on the clip as edited, priced, fitted and rendered at its edited length",
                   requiresCompletion: false, fixture: wholeClipTightenedFixture()) { harness in
            try await harness.revoiceWholeClip(tightened: true)
        },
        Definition(id: "S-revoice-whole-short", title: "a rewritten clip whose voice is 35% short: the picture is matched at Fit and sped up 1.2×, then laid out, lip synced at that speed and rendered",
                   requiresCompletion: false, fixture: wholeClipShortFixture()) { harness in
            try await harness.revoiceWholeClip(short: true)
        },
        Definition(id: "S-revoice-whole-retry", title: "the picture's preparation fails once: Fit stops with its reason and no lip sync; a retry starts clean and reaches Review",
                   requiresCompletion: false, fixture: wholeClipShortFixture()) { harness in
            try await harness.retryWholeClipAfterAPictureFailure()
        },
        Definition(id: "S-revoice-whole-same-failure", title: "the same part says the wrong words twice: verified parts stay and the stop offers only free next steps",
                   requiresCompletion: false, fixture: wholeClipWrongWordsFixture()) { harness in
            try await harness.stopWholeClipAfterTwoWordFailures()
        },
        Definition(id: "S-revoice-whole-fal-short", title: "the whole clip's lip sync through the real run: fal.ai's result comes back 5 frames short with its own audio, is cut back to the voice, and Use puts it in",
                   requiresCompletion: false, fixture: wholeClipFixture()) { harness in
            try await harness.revoiceWholeClipThroughFal()
        },
        Definition(id: "S-revoice-whole-claude", title: "✦ Claude does it all revoices a stitched clip whole within the cap, with no click",
                   requiresCompletion: false, fixture: wholeClipFixture()) { harness in
            try await harness.revoiceWholeClipAutomatically(budget: 8)
        },
        Definition(id: "S-revoice-whole-over-cap", title: "over the cap Claude patches and offers the whole clip; nothing is sent",
                   requiresCompletion: false, fixture: wholeClipFixture()) { harness in
            try await harness.revoiceWholeClipAutomatically(budget: Decimal(string: "0.01")!)
        },
        Definition(id: "S-revoice-whole-cancel", title: "Cancel during the lip sync keeps the clip; Try Again pays only the lip sync",
                   requiresCompletion: false, fixture: wholeClipFixture()) { harness in
            try await harness.cancelWholeClip()
        },
        Definition(id: "S-revoice-whole-legacy-redo", title: "A saved lipsync-2 take stays in use until its sync-3 Redo is used",
                   requiresCompletion: false, fixture: wholeClipFixture()) { harness in
            try await harness.redoLegacyWholeClip()
        },
    ] }
}

extension DebugRewriteSmoke.Harness {
    /// fal.ai's stand-in: the picture is matched through Rewrite's own path, then the lip sync "returns" at the tables'
    /// price. `hold` keeps it running until Cancel.
    @MainActor final class WholeClipLipsync {
        var calls: [WholeClipRevoice.Lipsync] = []
        var hold = false
        var waiting: CheckedContinuation<Void, Never>?
        /// Resumed once: when the lip sync starts, or when the run ends without reaching it.
        var started: CheckedContinuation<Void, Never>?
        /// Fails the picture's first duration render (S-revoice-whole-retry); counts the renders asked for.
        var failPictureOnce = false
        var renders = 0
        func reached() { started?.resume(); started = nil }
    }

    private func installWholeClipStandIn() -> WholeClipLipsync {
        let lipsync = WholeClipLipsync()
        if let app = editor?.app { app.providerKeyStoreOverride = RewriteSmokeFalKey(base: app.providerKeyStore) }
        editor?.wholeClipPrepared = { [weak self] plan in
            if let real = plan.prepareDurationRender {
                plan.prepareDurationRender = { project, scope in
                    lipsync.renders += 1
                    if lipsync.failPictureOnce { lipsync.failPictureOnce = false; throw VoiceLabProjectError.staleRenderContract }
                    return try await real(project, scope)
                }
            }
            guard let self, let project = self.editor?.project else { return }
            self.recordFitting(plan, edited: try? VoiceLabOutputPlanner.build(project, scope: .clip("clip-whole")))
        }
        editor?.wholeClipSmoke = { session, whole in
            whole.backend?.lipsync = { [weak session] _, factor, model, progress in
                guard let session else { throw CancellationError() }
                _ = try await session.wholeClipMatchPicture()
                lipsync.calls.append(model)
                lipsync.reached()
                progress(0.5)
                if lipsync.hold { await withCheckedContinuation { lipsync.waiting = $0 } }
                try Task.checkCancellation()
                let price = try whole.backend?.lipsyncPrice(model) ?? nil
                // As the live step: the record's retime is the Fit step's picture speed (ADR-R46).
                return .init(model: model, usd: price ?? 0, factor: factor)
            }
            whole.backend?.match = { _ in .init(take: 0.81, anchorBaseline: 0.54, realSpeech: nil) }
        }
        return lipsync
    }

    private var speechRequests: Int {
        RewriteSmokeHTTP.script.withLock { $0.requests }.filter { $0.contains("text-to-speech") || $0.contains("text-to-dialogue") }.count
    }

    /// Opens the Rewrite and shows the card, priced.
    private func openWholeClip(required: Bool = false) async throws -> (RewriteSession, WholeClipRevoiceSession) {
        try await start()
        guard let session else { throw DebugRewriteSmoke.Failure.setup("no Rewrite") }
        session.showProposal()
        guard let whole = session.wholeClip else {
            if required { throw DebugRewriteSmoke.Failure.setup("no whole-clip card to price") }
            throw DebugRewriteSmoke.Failure.missing("the How should it sound? card", session.task.cards.map(\.id).joined(separator: ", "))
        }
        await whole.refreshQuote()
        session.showProposal()
        return (session, whole)
    }

    fileprivate func voiceFullTake(tooLong: Bool = false) async throws {
        guard let editor, let session else { throw DebugRewriteSmoke.Failure.setup("no project") }
        if tooLong {
            var longTake = editor.project
            longTake.media.source.durationSeconds *= 20
            longTake.transcript?.durationSeconds = longTake.media.source.durationSeconds
            if let words = longTake.transcript?.words {
                longTake.transcript?.words = words.map { word in
                    var stretched = word
                    stretched.start *= 20
                    stretched.end *= 20
                    return stretched
                }
            }
            editor.replace(longTake, name: "Long take")
        }
        let lipsync = try installFalShortResult(exactPicture: true)
        let before = speechRequests
        let aiBefore = await connector?.sendCount
        _ = editor.setScope(nil)
        editor.openWholeClipVoice()
        guard let voice = editor.openRewrite, voice !== session, let whole = voice.wholeClip else {
            throw DebugRewriteSmoke.Failure.missing("Full Take Voice panel", "no whole-clip card")
        }
        await adopt(voice)
        await whole.refreshQuote()
        try await observe("open Voice on Full Take")
        let aiAfter = await connector?.sendCount
        makeItAppend([wholeClipCheck("VF-find", voice.task.cards.first == .wholeClip && voice.changedPhrasesUnavailable == "There are no changed phrases."
            && speechRequests == before && lipsync.models.isEmpty && aiAfter == aiBefore, "Voice opens at the top and opens without sending")])
        if tooLong {
            let reason = "Lip sync takes up to 5 min. Make a clip first."
            let seen = steps.last?.snapshot.texts.contains { $0.contains(reason) } ?? false
            let disabled = steps.last?.snapshot.controls.contains { $0.id == "wholeClipRevoice" && !$0.enabled } == true
            let explained = steps.last?.snapshot.disabledReasons["wholeClipRevoice"] == reason
            makeItAppend([wholeClipCheck("VF-limit", voice.wholeClipUnavailable == reason && seen && disabled && explained,
                                         voice.wholeClipUnavailable ?? "no disabled reason")])
            return
        }
        guard let primary = voice.wholeClipPrimary(), primary.title.hasPrefix("Revoice Whole Take · "), primary.priced else {
            throw DebugRewriteSmoke.Failure.missing("priced Revoice Whole Take", voice.wholeClipPrimary()?.title ?? "no action")
        }
        let edited = RewriteSession.corrected(editor.project).filter { $0.kind == .word && !editor.cutWordIDs.contains($0.id) }
        makeItAppend([wholeClipCheck("VF-script", whole.script?.words == edited.count, "voices the kept Full Take words")])
        try await runWholeClip(voice, whole, title: primary.title)
        guard whole.phase == .review else { throw DebugRewriteSmoke.Failure.setup(phaseText(whole)) }
        try await act("click Use Whole Clip", clicked: "wholeClipUse") { await voice.useWholeClip().value }
        guard let record = voice.usedWholeClip, record.clipId == WholeClipRevoice.fullTakeID,
              voice.wholeClipPrimary()?.priced == true else {
            throw DebugRewriteSmoke.Failure.missing("used Voice panel with Redo", phaseText(whole))
        }
        let usedSpeech = speechRequests
        let reopened = try await reopenUsedWholeClip()
        guard let redo = reopened.wholeClipPrimary(), redo.title.hasPrefix("Redo Voice and Lip Sync · ≈"), redo.priced else {
            throw DebugRewriteSmoke.Failure.missing("priced Redo Voice and Lip Sync after reopen", reopened.wholeClipPrimary()?.title ?? "no action")
        }
        try await act("click Redo Voice and Lip Sync", clicked: redo.id) {
            redo.perform()
            await reopened.wholeClip?.waitForRun()
        }
        guard let candidate = reopened.wholeClip, candidate.phase == .review else {
            throw DebugRewriteSmoke.Failure.setup("redo did not reach review: " + (reopened.wholeClip.map(phaseText) ?? "no card"))
        }
        let kept = reopened.usedWholeClip == record
        let redoSpeech = speechRequests
        try await act("Use the redone take", clicked: "wholeClipUse") { await reopened.useWholeClip().value }
        let redoSubmits = await lipsync.http.submits
        makeItAppend([wholeClipCheck("VF-redo", kept && candidate.phase == .used && reopened.usedWholeClip?.id != record.id
            && redoSpeech > usedSpeech && redoSubmits == 2 && lipsync.models == [.sync3, .sync3],
            "one priced click after reopen sends a new voice and picture; the earlier version stays until Use")])
        let picture = try await reopenUsedWholeClip()
        guard let current = picture.usedWholeClip, let lip = picture.wholeClipLipRedo(), lip.priced else {
            throw DebugRewriteSmoke.Failure.missing("priced Redo Lip Sync Only after reopen", phaseText(candidate))
        }
        let voiceAssets = picture.project.voiceLab.assets
        try await act("click Redo Lip Sync Only", clicked: lip.id) {
            lip.perform()
            await picture.wholeClip?.waitForRun()
        }
        let keptPicture = picture.wholeClip?.phase == .review && picture.usedWholeClip == current
        let recovered = try await reopenUsedWholeClip()
        guard let retry = recovered.wholeClipPrimary(retry: true), retry.title == "Try Again · free" else {
            throw DebugRewriteSmoke.Failure.missing("free recovery of the paid picture", recovered.wholeClip.map(phaseText) ?? "no card")
        }
        try await act("recover the paid lip sync after reopen", clicked: retry.id) {
            retry.perform()
            await recovered.wholeClip?.waitForRun()
        }
        let paidPictureBack = recovered.wholeClip?.phase == .review && recovered.usedWholeClip == current
            && lipsync.imports.last?.recovered == true && lipsync.paymentPermissions.last == false
        try await act("Use the new lip sync", clicked: "wholeClipUse") { await recovered.useWholeClip().value }
        let pictureSubmits = await lipsync.http.submits
        makeItAppend([wholeClipCheck("VF-lip", keptPicture && paidPictureBack && recovered.usedWholeClip?.id != current.id
            && recovered.project.voiceLab.assets == voiceAssets && speechRequests == redoSpeech && pictureSubmits == 3
            && lipsync.models == [.sync3, .sync3, .sync3, .sync3],
            "one priced click sends only new lip sync over the saved voice; reopening recovers it without a submit")])
        let paid = recovered.project.voiceLab.assets
        recovered.backToMyRecording()
        makeItAppend([wholeClipCheck("VF-original", recovered.usedWholeClip == nil && recovered.project.voiceLab.assets == paid,
                                     "Back to My Recording retains the paid assets")])
    }

    private func reopenUsedWholeClip(clipID: String? = nil) async throws -> RewriteSession {
        guard let previous = editor else { throw DebugRewriteSmoke.Failure.setup("no editor to reopen") }
        let project = try JSONProjectStore.decode(JSONProjectStore.encode(previous.project))
        let reopened = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        reopened.mediaResolved = true
        reopened.refresh()
        reopened.waveform = previous.waveform
        reopened.lipsyncSmoke = previous.lipsyncSmoke
        previous.close()
        editor = reopened
        reopened.openWholeClipVoice(clipID: clipID)
        guard let voice = reopened.openRewrite, let whole = voice.wholeClip else {
            throw DebugRewriteSmoke.Failure.setup("no Voice panel after reopening the project")
        }
        await adopt(voice)
        await whole.refreshQuote()
        return voice
    }

    private func wholeClipCheck(_ invariant: String, _ passed: Bool, _ detail: String) -> DebugRewriteSmoke.Check {
        DebugRewriteSmoke.Check(invariant: invariant, passed: passed, detail: detail)
    }

    private func phaseText(_ whole: WholeClipRevoiceSession) -> String {
        switch whole.phase {
        case .choose: "choose"
        case .running: "running"
        case .review: "review"
        case .used: "used"
        case .stopped(let line): "stopped: " + line
        }
    }

    /// What the panel shows after Use: "proposal" (the used card), "R3" when it says "Nothing was applied", else the state.
    private func usedPanel(_ session: RewriteSession) -> String {
        let r3 = session.task.cards.contains { card in
            if case .text(let line) = card { return line.contains("Nothing was applied") }
            return false
        }
        if r3 { return "R3" }
        if case .proposal = session.task.state { return "proposal" }
        return "\(session.task.state)"
    }

    /// W1: the card, its callout, and both prices from the tables.
    private func checkChoose(_ session: RewriteSession, _ whole: WholeClipRevoiceSession) throws -> String {
        guard let shared = app.shared, let quote = whole.quote, let script = whole.script, let project = editor?.project else {
            throw DebugRewriteSmoke.Failure.setup("no quote")
        }
        let catalog = try VoiceLabPriceCatalog(data: Data(contentsOf: shared.root.appendingPathComponent("catalog/voice-lab.json")))
        // The lip sync is priced on the clip as edited, with Rewrite's one-second handles (ADR-R46) and the upload's tail margin.
        let edited = try VoiceLabOutputPlanner.build(project, scope: .clip("clip-whole"))
        let seconds = edited.mapTime(script.sentences.last?.end ?? 0) - edited.mapTime(script.sentences.first?.start ?? 0) + 2
        let expected = try WholeClipRevoice.price(characters: script.characters, ttsModel: VoiceLabWordingFit.modelID,
                                                  videoSeconds: LipsyncLimits.uploadSeconds(seconds),
                                                  lipsync: .sync3, catalog: catalog)
        let expectedMaximum: Decimal? = if let voice = expected.voice.usd, let lipsync = expected.lipsync.usd,
                                           let check = RewriteSession.wordCheckUSD(catalog) {
            voice + check * Decimal(script.parts.count) + lipsync
        } else { nil }
        let primary = session.wholeClipPrimary()?.title ?? ""
        let price = quote.wholeUSD.map(VoiceLabCostPresentation.format) ?? "none"
        makeItAppend([
            wholeClipCheck("W1", session.task.cards.contains(.wholeClip) && whole.phase == .choose && quote.reason != nil
                    && quote.wholeUSD == expectedMaximum && quote.patchUSD != nil
                    && primary == "Revoice Whole Take · " + price,
                "card \(session.task.cards.contains(.wholeClip)) · reason \(quote.reason.map(WholeClipRevoice.callout) ?? "none") · whole \(price) (tables \(expectedMaximum.map(VoiceLabCostPresentation.format) ?? "none")) · patch \(quote.patchUSD.map(VoiceLabCostPresentation.format) ?? "none") · [\(primary)]"),
        ])
        return primary
    }

    /// Clicks the card's primary and waits for the run.
    private func runWholeClip(_ session: RewriteSession, _ whole: WholeClipRevoiceSession, title: String) async throws {
        try await act("click [\(title)]", clicked: "wholeClipRevoice") {
            session.wholeClipPrimary()?.perform()
            await whole.waitForRun()
        }
    }

    /// W2: Review, every step done, nothing in the clip yet.
    private func checkReview(_ whole: WholeClipRevoiceSession, segmentsBefore: Int) {
        let lines = WholeClipRevoiceSession.Step.allCases.map { step -> String in
            if case .done(let line) = whole.steps[step] { return line }
            return "\(step): \(String(describing: whole.steps[step]))"
        }
        let done = WholeClipRevoiceSession.Step.allCases.allSatisfy { if case .done = whole.steps[$0] { true } else { false } }
        makeItAppend([wholeClipCheck("W2", whole.phase == .review && done && (lines[2].contains("video matched") || lines[2].contains("picture 1.")) && whole.spent > 0
                && (editor?.project.voiceLab.segments.count ?? -1) == segmentsBefore,
            phaseText(whole) + " · " + lines.joined(separator: " | ") + " · spent \(VoiceLabCostPresentation.format(whole.spent))")])
    }

    /// W3: Use Whole Clip as one undo step with the record; the stage tag, the disclosure, save and reopen; Undo.
    private func useAndCheck(_ session: RewriteSession, _ whole: WholeClipRevoiceSession, model: WholeClipRevoice.Lipsync,
                             fullTake: Bool = false, afterUse: (() -> Void)? = nil) async throws {
        guard let editor else { return }
        let steps = editor.undoSteps
        let savedURL = session.savedProposalURL
        let wasSaved = savedURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        try await act("click [Use Whole Clip]", clicked: "wholeClipUse") {
            await session.useWholeClip().value
        }
        let project = editor.project
        let record = project.voiceLab.wholeClipRevoices?.first
        let reopened = try? JSONProjectStore.decode(JSONProjectStore.encode(project))
        let prepared = try? VoiceLabRenderContract.prepare(project, scope: .clip("clip-whole"), labelPosition: .topRight)
        let stage = WholeClipRevoice.isRevoiced(clipId: "clip-whole", in: project)
        let reopenedSame = reopened?.voiceLab.wholeClipRevoices == project.voiceLab.wholeClipRevoices
        // Use is Rewrite's own commit: the panel stays on the proposal with the used card, never R3's "Nothing was applied".
        let panel = usedPanel(session)
        let savedRecordGone = savedURL.map { !FileManager.default.fileExists(atPath: $0.path) } ?? false
        makeItAppend([wholeClipCheck("W3-record", wasSaved && savedRecordGone,
            "saved Rewrite before Use: \(wasSaved) · removed after Use: \(savedRecordGone)")])
        makeItAppend([wholeClipCheck("W3", whole.phase == .used && panel == "proposal" && editor.undoSteps == steps + 1 && record?.lipsyncModel == model.rawValue
                && record.map { $0.segmentIds.allSatisfy { id in project.voiceLab.segments.contains { $0.id == id } } } == true
                && reopened?.voiceLab.wholeClipRevoices == project.voiceLab.wholeClipRevoices && stage
                && prepared?.disclosure.postText == WholeClipRevoice.disclosureLine,
            phaseText(whole) + " · panel \(panel) · undo steps +\(editor.undoSteps - steps) · record \(record.map { "\($0.segmentIds.count) segments, \($0.lipsyncModel), retime \($0.videoRetime)" } ?? "none")"
                + " · reopened \(reopened?.voiceLab.wholeClipRevoices?.count ?? 0) same \(reopenedSame) · stage \(stage) · post text \(prepared?.disclosure.postText ?? "none")")])
        if fullTake { checkFullTake(project, record: record) }
        afterUse?()
        // The step list's Undo (Claude mode), as one undo step: the record goes and its segments are off.
        if let record { editor.removeWholeClip(record) }
        let undone = editor.project.voiceLab.wholeClipRevoices == nil && record.map { record in
            editor.project.voiceLab.segments.filter { record.segmentIds.contains($0.id) }.allSatisfy { !$0.enabled } } == true
        makeItAppend([wholeClipCheck("W4", undone && editor.undoSteps == steps + 2, undone ? "Undo takes the whole clip out" : "the record survived Undo")])
        completed = record != nil; ended = true
    }

    /// WM1: the clip opens on a word that touches the one before it, and the first part's window opens the clip with a hard
    /// seam at the clip's own start.
    private func checkMidTakeEdge(_ session: RewriteSession, _ whole: WholeClipRevoiceSession) {
        guard let project = editor?.project, let words = project.transcript?.words, let clip = project.edits.clips.first,
              let index = words.firstIndex(where: { $0.id == clip.startWordId }), index > 0 else {
            makeItAppend([wholeClipCheck("WM1", false, "no clip opening mid-take")])
            return
        }
        let windows = session.wholeClipPlan?.phrases.map(\.window) ?? []
        let first = windows.min { $0.startSample < $1.startSample }
        let touching = words[index - 1].end == words[index].start
        let seam = first.map { "\($0.leftSeam.kind) at \($0.leftSeam.time)" } ?? "none"
        makeItAppend([wholeClipCheck("WM1", touching && first?.leftSeam.kind == .hard && first?.start == words[index].start
                && whole.phase == .review,
            "\(words[index - 1].text) ends \(words[index - 1].end), \(words[index].text) starts \(words[index].start) · \(windows.count) windows · first seam \(seam) · \(phaseText(whole))")])
    }

    /// WM2: the full take renders the used clip's segments, with the source before the clip beside the opening seam.
    private func checkFullTake(_ project: Project, record: WholeClipRevoiceRecord?) {
        let prepared = Result { try VoiceLabRenderContract.prepare(project, scope: .full, labelPosition: .topRight) }
        let ids = Set(record?.segmentIds ?? [])
        let pieces = (try? prepared.get())?.outputPlan.pieces ?? []
        let opening = pieces.firstIndex { ids.contains($0.segmentId ?? "") }
        let besideSource = opening.map { $0 > 0 && pieces[$0 - 1].kind == .source } ?? false
        let detail: String
        switch prepared {
        case .success: detail = "full take prepares · \(pieces.count) pieces · source before the clip \(besideSource)"
        case .failure(let error): detail = "full take refused: \(error)"
        }
        makeItAppend([wholeClipCheck("WM2", (try? prepared.get()) != nil && besideSource, detail)])
    }

    /// MVP46: the whole clip's lip sync through Rewrite's own run and import, with only fal.ai stood in (WF1).
    func revoiceWholeClipThroughFal() async throws {
        let fal = try installFalShortResult()
        editor?.wholeClipPrepared = { [weak self] plan in
            guard let self, let project = self.editor?.project else { return }
            self.recordFitting(plan, edited: try? VoiceLabOutputPlanner.build(project, scope: .clip("clip-whole")))
        }
        editor?.wholeClipSmoke = { _, whole in whole.backend?.match = { _ in .init(take: 0.81, anchorBaseline: 0.54, realSpeech: nil) } }
        if recoveryPhase == "reopen" {
            guard let session else { throw DebugRewriteSmoke.Failure.setup("no reopened Rewrite") }
            session.start()
            await settle()
            session.showProposal()
            guard let whole = session.wholeClip, whole.isStopped, whole.restoredParts > 0,
                  whole.restoredPartsBack == whole.restoredParts, await connector?.records.isEmpty == true else {
                throw DebugRewriteSmoke.Failure.setup("the reopened clip did not restore all voice parts and its proposal")
            }
            await whole.refreshQuote()
            session.showProposal()
            try await observe("reopen the clip before spending anything")
            let playButton = steps.last?.snapshot.controls.contains { $0.source == "evidence" && $0.id == "wholeClipPlaySavedVoice" && $0.enabled } == true
            var decodedParts = 0
            try await session.previewSavedVoice { wav in
                let player = try AVAudioPlayer(data: wav)
                player.volume = 0
                guard player.duration > 0, player.play() else { throw DebugRewriteSmoke.Failure.setup("unplayable saved voice") }
                player.stop()
                decodedParts += 1
            }
            let playable = playButton && decodedParts == whole.restoredParts && speechRequests == 0 && RewriteSmokeHTTP.script.withLock { $0.checks } == 0
            guard let retry = session.wholeClipPrimary(retry: true) else { throw DebugRewriteSmoke.Failure.setup("no recovery action") }
            let checksOnly = whole.restoredVoiceChosen && whole.retryUSD != nil && whole.retryUSD == whole.restoredRetryVoiceUSD
            try await act("reopen and click [\(retry.title)]", clicked: retry.id) {
                retry.perform(); await whole.waitForRun()
            }
            let submissions = await fal.http.submits, line = await fal.line()
            makeItAppend([wholeClipCheck("WF-reopen", playable && checksOnly && whole.phase == .review && speechRequests == 0 && submissions == 0
                && fal.paymentPermissions == [false] && fal.imports.count == 1 && fal.imports[0].recovered,
                "\(phaseText(whole)) · \(decodedParts) playable saved parts before retry · \(speechRequests) new speech requests · \(line) · recovery button: \(retry.title)")])
            try await useAndCheck(session, whole, model: .sync3)
            return
        }
        let (session, whole) = try await openWholeClip()
        let primary = try checkChoose(session, whole)
        let before = editor?.project.voiceLab.segments.count ?? 0
        try await runWholeClip(session, whole, title: primary)
        checkReview(whole, segmentsBefore: before)
        let line = await fal.line(), passed = await fal.passed()
        makeItAppend([wholeClipCheck("WF1", whole.phase == .review && passed, phaseText(whole) + " · " + line)])
        try await useAndCheck(session, whole, model: .sync3)
    }

    func wholeClipKeepsUnavailableDraft() async throws {
        _ = installWholeClipStandIn()
        try await start()
        guard let session, let editor, var proposal = session.ownProposal,
              let index = proposal.changes.indices.first(where: {
                  let change = proposal.changes[$0]
                  return change.kind == .voice && session.voiceReview(change.ordinal)?.timing?.fits == true
              }) else {
            throw DebugRewriteSmoke.Failure.setup("no voice proposal")
        }
        let ordinal = proposal.changes[index].ordinal
        let skipped = session.changes[ordinal - 1].hunk
        proposal.changes[index].state = .excluded
        editor.proposal = proposal
        session.showProposal()
        guard let whole = session.wholeClip, let url = session.draftProposalURL else {
            throw DebugRewriteSmoke.Failure.setup("no whole-clip card or draft")
        }
        await whole.refreshQuote()
        try await act("make the whole-clip take") {
            whole.start()
            await whole.waitForRun()
        }
        guard whole.phase == .review else { throw DebugRewriteSmoke.Failure.setup("no Review: " + phaseText(whole)) }
        session.leftOutUnavailable.insert(ordinal)
        try await act("click [Use Whole Clip]", clicked: "wholeClipUse") { await session.useWholeClip().value }
        let draft = RewriteSavedProposalStore.load(url)
        let originalWords = skipped.sourceWordIds.compactMap { id in editor.project.transcript?.words.first { $0.id == id }?.text }
        let keptOriginal = editor.project.voiceLab.wholeClipRevoices?.first?.script.contains(originalWords.joined(separator: " ")) == true
        makeItAppend([wholeClipCheck("whole-clip-unavailable-draft",
            whole.phase == .used && !originalWords.isEmpty && keptOriginal && draft?.changes.count == 1 &&
                draft?.changes.first?.hunk.newTokens == skipped.newTokens && draft?.changes.first?.state == "pending",
            "phase \(whole.phase), kept original \(keptOriginal), saved changes \(draft?.changes.count ?? 0)")])
    }

    func rewriteUsedRevoice(partial: Bool = false) async throws {
        RewriteSmokeHTTP.script.withLock { script in
            if !script.exactFit {
                script.exactFit = true
                script.lengthFactor = 0.65
            }
        }
        let lipsync = installWholeClipStandIn()
        let (first, whole) = try await openWholeClip()
        try await runWholeClip(first, whole, title: try checkChoose(first, whole))
        guard whole.phase == .review else {
            throw DebugRewriteSmoke.Failure.setup("the first revoice did not reach Review: " + phaseText(whole))
        }
        try await act("click [Use Whole Clip]", clicked: "wholeClipUse") { await first.useWholeClip().value }
        guard let editor, whole.phase == .used, lipsync.calls == [.sync3],
              let record = editor.project.voiceLab.wholeClipRevoices?.first else {
            throw DebugRewriteSmoke.Failure.setup("the first clip was not lip-synced and used")
        }
        let before = speechRequests
        let sends = await connector?.sendCount
        let prior = editor.project.voiceLab
        first.close()
        let scope: RewriteScope = partial ? .selection(1...3) : .clip("clip-whole")
        let newOpening = "Today I will show how online tools cut video."
        let scripted = RewriteSmokeConnector(rewrites: [.patch(line: "[0-10]", text: newOpening)])
        let nextConnector = partial ? first.connector : RewriteConnector(connector: scripted, model: "smoke", name: "Smoke AI", group: "local", plan: "")
        let next = RewriteSession(editor: editor, scope: scope, envelope: first.envelope,
                                  connector: nextConnector, prices: first.prices, consent: { true })
        editor.rewrite = next
        await adopt(next)
        try await start()
        let actions = modelActions().map(\.0)
        if partial {
            let copy = next.task.cards.contains(.text("This part was already revoiced. Undo that revoice to rewrite it."))
            let noSend = await connector?.sendCount == sends
            makeItAppend([wholeClipCheck("WU1", copy && noSend && !actions.contains(where: \.priced) && editor.project.voiceLab == prior,
                "inline recovery \(copy) · no send \(noSend) · [\(actions.map(\.title).joined(separator: "] ["))]")])
            try await click(["undoUsedRevoice"])
            let current = editor.project.voiceLab
            let off = current.segments.filter { record.segmentIds.contains($0.id) }.allSatisfy { !$0.enabled }
            let again = modelActions().contains { $0.0.id == "rewriteAgain" && !$0.0.priced }
            makeItAppend([wholeClipCheck("WU2", off && current.wholeClipRevoices == nil && current.assets == prior.assets
                && current.videoAssets == prior.videoAssets && speechRequests == before && lipsync.calls == [.sync3] && again,
                "old revoice off \(off) · assets kept \(current.assets == prior.assets && current.videoAssets == prior.videoAssets) · Rewrite Again \(again)")])
            return
        }
        guard let revoice = next.wholeClip else { throw DebugRewriteSmoke.Failure.setup("no whole-clip offer after opening Rewrite again") }
        await revoice.refreshQuote()
        guard let primary = next.wholeClipPrimary(), primary.priced else { throw DebugRewriteSmoke.Failure.setup("no priced whole-clip replacement") }
        makeItAppend([wholeClipCheck("WU1", speechRequests == before && lipsync.calls == [.sync3] && editor.project.voiceLab == prior,
            "[\(primary.title)] · \(speechRequests - before) new speech requests · earlier revoice stays")])
        try await runWholeClip(next, revoice, title: primary.title)
        guard revoice.phase == .review else {
            throw DebugRewriteSmoke.Failure.setup("the second revoice did not reach Review: " + phaseText(revoice))
        }
        let stillInUse = editor.project.voiceLab.wholeClipRevoices == [record]
        let undoManager = UndoManager(); undoManager.groupsByEvent = false; editor.undoManager = undoManager
        let undoSteps = editor.undoSteps
        undoManager.beginUndoGrouping()
        try await act("click [Use Whole Clip] again", clicked: "wholeClipUse") { await next.useWholeClip().value }
        undoManager.endUndoGrouping()
        let rewritten = editor.project.voiceLab
        let replaced = rewritten.wholeClipRevoices?.count == 1 && rewritten.wholeClipRevoices?.first?.id != record.id
            && rewritten.wholeClipRevoices?.first?.script.hasPrefix(newOpening) == true
        let disabled = rewritten.segments.filter { record.segmentIds.contains($0.id) }.count == record.segmentIds.count
            && !rewritten.segments.contains { record.segmentIds.contains($0.id) && $0.enabled }
        makeItAppend([wholeClipCheck("WU2", stillInUse && revoice.phase == .used && replaced && disabled && editor.undoSteps == undoSteps + 1,
            "\(phaseText(revoice)) · earlier revoice stayed until Use \(stillInUse) · replaced \(replaced) · earlier segments kept but off \(disabled)")])
        try await act("Undo the second Use") { undoManager.undo() }
        let restored = editor.project.voiceLab.wholeClipRevoices == [record] && editor.project.voiceLab.segments == prior.segments
        makeItAppend([wholeClipCheck("WU3", restored && revoice.phase == .review,
            "earlier revoice restored \(restored) · new paid work back on \(phaseText(revoice))")])
    }

    func quoteAdoptableWholeClip() async throws {
        _ = installWholeClipStandIn()
        let (first, whole) = try await openWholeClip(required: true)
        guard let editor, let voicePrice = whole.quote?.voiceUSD, voicePrice > 0 else {
            throw DebugRewriteSmoke.Failure.setup("no first voice price")
        }
        let undo = UndoManager(); undo.groupsByEvent = false; editor.undoManager = undo
        try await runWholeClip(first, whole, title: try checkChoose(first, whole))
        guard whole.phase == .review, let plan = first.wholeClipPlan else {
            throw DebugRewriteSmoke.Failure.setup("no paid parts to adopt")
        }
        try await act("click [Use Whole Clip]", clicked: "wholeClipUse") {
            undo.beginUndoGrouping()
            await first.useWholeClip().value
            undo.endUndoGrouping()
        }
        guard whole.phase == .used, editor.closeRewrite(returnFocus: false) else {
            throw DebugRewriteSmoke.Failure.setup("the used Rewrite didn't close")
        }
        await plan.invalidation?.value
        undo.undo()
        let next = RewriteSession(editor: editor, scope: first.rewriteScope, envelope: first.envelope,
                                  connector: first.connector, prices: first.prices, consent: { true })
        editor.rewrite = next
        await adopt(next)
        let (again, card) = try await openWholeClip(required: true)
        let reads = speechRequests
        let offer = again.wholeClipPrimary()
        let quoted = card.quote
        let expectedChecks = first.prices.flatMap(RewriteSession.wordCheckUSD).map { $0 * Decimal(plan.phrases.count) }
        let checkOnly = quoted?.voiceUSD == 0 && expectedChecks != nil && quoted?.wordChecksUSD == expectedChecks
        makeItAppend([wholeClipCheck("WA1", checkOnly && offer?.priced == true && quoted?.wholeUSD != whole.quote?.wholeUSD,
            "new card \(offer?.title ?? "none") · voice \(String(describing: quoted?.voiceUSD)) · checks \(String(describing: quoted?.wordChecksUSD)) (expected \(String(describing: expectedChecks)))")])
        try await runWholeClip(again, card, title: offer?.title ?? "Revoice Whole Clip")
        makeItAppend([wholeClipCheck("WA2", card.phase == .review && speechRequests == reads,
            "\(phaseText(card)) · new speech requests \(speechRequests - reads)")])
    }

    func revoiceWholeClip(cuts: Bool = false, midTake: Bool = false, tightened: Bool = false, short: Bool = false,
                         driftFirstTake: Bool = false) async throws {
        let lipsync = installWholeClipStandIn()
        let (session, whole) = try await openWholeClip()
        let primary = try checkChoose(session, whole)
        let before = editor?.project.voiceLab.segments.count ?? 0
        if driftFirstTake {
            RewriteSmokeHTTP.script.withLock { $0.rejectedSpeakerRequests = [$0.syntheses + 1] }
            whole.backend?.match = { _ in nil }
        }
        let requestsBefore = speechRequests
        let checksBefore = RewriteSmokeHTTP.script.withLock { $0.checks }
        try await runWholeClip(session, whole, title: primary)
        checkReview(whole, segmentsBefore: before)
        if driftFirstTake {
            let parts = session.wholeClipPlan?.phrases ?? []
            let checked = RewriteSmokeHTTP.script.withLock { $0.checks } - checksBefore
            let tookSelectedVoice = !parts.isEmpty && parts.allSatisfy { phrase in
                phrase.takes.count == 1 && phrase.selected?.row.voiceCheck == .selectedVoice
                    && phrase.selected?.row.qa?.values.speakerScore == nil
            }
            makeItAppend([wholeClipCheck("WV1", whole.phase == .review && tookSelectedVoice && whole.match == nil
                && speechRequests - requestsBefore == parts.count && checked == parts.count,
                "\(phaseText(whole)) · \(parts.count) parts · \(speechRequests - requestsBefore) speech requests · \(checked) word checks")])
        }
        if cuts { checkCutsAbsorbed(session, whole) }
        if midTake { checkMidTakeEdge(session, whole) }
        if tightened { checkEditedTimeline(session, whole) }
        if short { checkSpedPicture(session, whole) }
        makeItAppend([wholeClipCheck("W5", lipsync.calls == [.sync3] && whole.voice.map { $0.parts >= 1 } == true,
            "lip sync \(lipsync.calls.map(\.name)) · \(whole.voice?.parts ?? 0) parts · \(speechRequests) speech requests")])
        let after: (() -> Void)? = tightened ? { [weak self] in self?.checkEditedRender() }
            : short ? { [weak self, weak whole] in self?.checkSpedRender(whole?.picture) } : nil
        try await useAndCheck(session, whole, model: .sync3, fullTake: midTake, afterUse: after)
    }

    /// WS1: a voice 35% short is checked at Fit: its picture is the clip's own cuts sped up evenly (1.2×, the cap) with the
    /// rest laid out on the pauses, the Fit line names the speed, and the lip sync is priced on that picture's output.
    private func checkSpedPicture(_ session: RewriteSession, _ whole: WholeClipRevoiceSession) {
        guard let picture = whole.picture, let voice = whole.voice, let phrases = session.wholeClipPlan?.phrases, !phrases.isEmpty else {
            makeItAppend([wholeClipCheck("WS1", false, "no picture at Fit: \(phaseText(whole))")]); return
        }
        let fit: String = { if case .done(let line) = whole.steps[.fit] { return line } else { return "\(String(describing: whole.steps[.fit]))" } }()
        let video = session.wholeClipEditedSeconds ?? 0
        let sped = phrases.allSatisfy { phrase in phrase.videoChoice == .cut && (phrase.selected?.row.audio?.fit.plan.pictureSpeed ?? 1) > 1 }
        let catalog = try? VoiceLabPriceCatalog.load(shared: SharedResources.locate())
        let expected = catalog.flatMap { try? WholeClipRevoice.lipsyncPrice(videoSeconds: LipsyncLimits.uploadSeconds(picture.outputSeconds + 2),
                                                                            lipsync: .sync3, catalog: $0).usd }
        let priced = (try? whole.backend?.lipsyncPrice(.sync3)) ?? nil
        makeItAppend([wholeClipCheck("WS1", voice.seconds < video * 0.75 && abs(picture.speed - WholeClipRevoice.maximumPictureSpeed) < 0.002
                && picture.laidOut && fit.contains("picture 1.20× and laid out on the clip's pauses") && sped
                && picture.outputSeconds < video && priced != nil && priced == expected,
            "voice \(WholeClipRevoiceSession.clock(voice.seconds)) for \(WholeClipRevoiceSession.clock(video)) · \(fit) · speed \(String(format: "%.4f", picture.speed)) · output \(String(format: "%.2f", picture.outputSeconds)) s · lip sync \(priced.map(VoiceLabCostPresentation.format) ?? "none") (expected \(expected.map(VoiceLabCostPresentation.format) ?? "none"))")])
    }

    /// WS2: after Use, the record keeps the picture's speed and the clip's segment is a sped cut (zoom 1, its factor) that
    /// validates and renders at its own output length.
    private func checkSpedRender(_ picture: WholeClipRevoiceSession.Picture?) {
        guard let project = editor?.project, let record = project.voiceLab.wholeClipRevoices?.first, let picture else {
            makeItAppend([wholeClipCheck("WS2", false, "no record or picture")]); return
        }
        let videos = project.voiceLab.segments.filter { record.segmentIds.contains($0.id) }.compactMap { $0.candidates[$0.selectedCandidateIndex].recipe?.video }
        let bases = videos.map { $0.mode == .lipsync ? $0.lipsyncBase : $0 }
        let rate = Double(project.media.source.audio?.sampleRate ?? 48_000)
        let sped = !bases.isEmpty && bases.allSatisfy { $0.mode == .cut && ($0.retimeFactor ?? 1) > 1 && VoiceLabNaturalPacing.validCuts($0, sampleRate: rate) }
        let prepared = try? VoiceLabRenderContract.prepare(project, scope: .clip("clip-whole"), labelPosition: .topRight)
        let rendered = prepared?.outputPlan.duration ?? 0
        makeItAppend([wholeClipCheck("WS2", sped && abs(record.videoRetime - picture.speed) < 1e-9 && prepared != nil
                && rendered >= picture.outputSeconds - 0.05,
            "\(bases.map { "\($0.mode) zoom \($0.zoom ?? 0) · \($0.cuts?.count ?? 0) cuts · factor \($0.retimeFactor.map { String(format: "%.4f", $0) } ?? "none")" }.joined(separator: ", ")) · record \(String(format: "%.4f", record.videoRetime)) · renders \(String(format: "%.2f", rendered)) s for \(String(format: "%.2f", picture.outputSeconds)) s of picture")])
    }

    /// WT1: the clip as edited is shorter than the source under its parts, and the Fit line, the voice's layout and the
    /// picture read the clip as edited, not the source.
    private func checkEditedTimeline(_ session: RewriteSession, _ whole: WholeClipRevoiceSession) {
        guard let project = editor?.project, let edited = try? VoiceLabOutputPlanner.build(project, scope: .clip("clip-whole")),
              let phrases = session.wholeClipPlan?.phrases, !phrases.isEmpty else {
            makeItAppend([wholeClipCheck("WT1", false, "no plan or edited clip")]); return
        }
        let source = phrases.reduce(0.0) { $0 + $1.window.end - $1.window.start }
        let seconds = session.wholeClipEditedSeconds ?? 0
        let fit: String = { if case .done(let line) = whole.steps[.fit] { return line } else { return "\(String(describing: whole.steps[.fit]))" } }()
        let laid = phrases.allSatisfy { phrase in phrase.selected?.row.audio?.fit.plan.editedTimeline == true }
        let choices = phrases.map { $0.videoChoice.map { "\($0)" } ?? "none" }
        makeItAppend([wholeClipCheck("WT1", !project.edits.cutPauseIds.isEmpty && seconds < source - 1 && abs(seconds - edited.duration) < 0.5
                && fit.contains("for \(WholeClipRevoiceSession.clock(seconds)) of video") && laid && phrases.allSatisfy { $0.videoChoice == .cut },
            "\(project.edits.cutPauseIds.count) tightened pauses · source \(String(format: "%.2f", source)) s · as edited \(String(format: "%.2f", seconds)) s (clip \(String(format: "%.2f", edited.duration)) s) · \(fit) · laid out \(laid) · picture \(choices)")])
    }

    /// WT2: after Use, the clip's segment holds the clip's own cuts at zoom 1, and the clip renders at its edited length.
    private func checkEditedRender() {
        guard let project = editor?.project, let record = project.voiceLab.wholeClipRevoices?.first else {
            makeItAppend([wholeClipCheck("WT2", false, "no record")]); return
        }
        let videos = project.voiceLab.segments.filter { record.segmentIds.contains($0.id) }.compactMap { $0.candidates[$0.selectedCandidateIndex].recipe?.video }
        let prepared = try? VoiceLabRenderContract.prepare(project, scope: .clip("clip-whole"), labelPosition: .topRight)
        var plain = project
        plain.voiceLab.segments = plain.voiceLab.segments.map { var segment = $0; segment.enabled = false; return segment }
        plain.voiceLab.wholeClipRevoices = nil
        let edited = (try? VoiceLabOutputPlanner.build(plain, scope: .clip("clip-whole")))?.duration ?? 0
        let rendered = prepared?.outputPlan.duration ?? 0
        let zoomOne = videos.allSatisfy { $0.mode == .cut && $0.zoom == VoiceLabNaturalPacing.EDITED_CUT_ZOOM && ($0.cuts?.count ?? 0) >= 1 }
            || videos.allSatisfy { $0.mode == .source }
        makeItAppend([wholeClipCheck("WT2", !videos.isEmpty && zoomOne && prepared != nil && rendered <= edited + 0.05 && rendered > edited - 1.5
                && record.videoRetime >= 1 && record.videoRetime <= WholeClipRevoice.maximumPictureSpeed,
            "\(videos.map { "\($0.mode) zoom \($0.zoom ?? 0) · \($0.cuts?.count ?? 0) cuts" }.joined(separator: ", ")) · renders \(String(format: "%.2f", rendered)) s for \(String(format: "%.2f", edited)) s as edited · retime \(record.videoRetime)")])
    }

    /// WK1: the clip has cut fillers, at least one right before a later part's first word, and every one lies inside a
    /// placed window, so no seam sits beside a cut.
    private func checkCutsAbsorbed(_ session: RewriteSession, _ whole: WholeClipRevoiceSession) {
        guard let project = editor?.project, let words = project.transcript?.words, let script = whole.script else { return }
        let cuts = Set(project.edits.cutWordIds)
        let fillers = words.filter { cuts.contains($0.id) }
        let windows = session.wholeClipPlan?.phrases.map(\.window) ?? []
        let absorbed = fillers.filter { filler in windows.contains { $0.start <= filler.start && filler.end <= $0.end } }
        // A part boundary that has a cut filler right before its first source word.
        let firsts = script.parts.dropFirst().compactMap { $0.sourceWordIds.first }
        let beside = firsts.filter { id in
            guard let index = words.firstIndex(where: { $0.id == id }), index > 0 else { return false }
            return cuts.contains(words[index - 1].id)
        }
        makeItAppend([wholeClipCheck("WK1", !fillers.isEmpty && !beside.isEmpty && absorbed.count == fillers.count && whole.phase == .review,
            "\(fillers.count) cut fillers, \(beside.count) before a part's first word · \(script.parts.count) parts · \(windows.count) windows absorb \(absorbed.count) · \(phaseText(whole))")])
    }

    /// Claude mode's live services over this clip: quote, the automatic choice against `budget`, then the revoice.
    func revoiceWholeClipAutomatically(budget: Decimal) async throws {
        _ = installWholeClipStandIn()
        guard let editor else { return }
        // Claude mode's Rewrite gets the scripted ElevenLabs, as the Make it postable scenes' does.
        editor.makeItGeneration = { [weak self] session in await self?.adopt(session) }
        defer { editor.makeItGeneration = nil }
        guard let words = editor.project.transcript?.words, let clip = editor.project.edits.clips.first,
              let last = words.firstIndex(where: { $0.id == clip.endWordId }) else { throw DebugRewriteSmoke.Failure.setup("no clip") }
        // The planner's rewrites, as Make it postable maps them: each changed sentence's range and its new words.
        let text = words.map(\.text)
        var rewrites: [(range: ClosedRange<Int>, text: String)] = []
        for (old, new) in DebugRewriteSmoke.wholeClipChanges {
            let tokens = old.split(separator: " ").map(String.init)
            if let start = text.indices.first(where: { Array(text[$0..<min(text.count, $0 + tokens.count)]) == tokens }) {
                rewrites.append((start...(start + tokens.count - 1), new))
            }
        }
        let request = WholeClipAutoRequest(clipID: "clip-whole", range: 0...last, rewrites: rewrites, budget: budget)
        let requestsBefore = speechRequests
        var quote: WholeClipAutoQuote?
        try await act("✦ Claude does it all quotes the whole clip") { quote = await MakeItServices.liveWholeClipQuote(request, editor: editor) }
        let choice = WholeClipRevoice.autoChoice(quote?.reason, price: quote?.price, remaining: budget)
        var outcome: WholeClipAutoOutcome?
        try await act("✦ Claude does it all chooses \(choice)") {
            if case .revoice = choice { outcome = await MakeItServices.liveRevoiceWholeClip(request, editor: editor) }
        }
        let record = editor.project.voiceLab.wholeClipRevoices?.first
        if budget >= 1 {
            let revoiced = if case .revoiced = outcome { true } else { false }
            makeItAppend([wholeClipCheck("WC1", quote?.reason != nil && choice == .revoice(price: quote?.price ?? 0) && revoiced && record != nil
                    && (quote?.price ?? 0) <= budget,
                "quote \(quote?.price.map(VoiceLabCostPresentation.format) ?? "none") within \(budget) · \(String(describing: outcome)) · record \(record?.id ?? "none")")])
            completed = record != nil
        } else {
            let price = quote?.price ?? 0
            makeItAppend([wholeClipCheck("WC2", quote?.reason != nil && choice == .patchAndOffer(price: price) && outcome == nil
                    && record == nil && speechRequests == requestsBefore,
                "quote \(VoiceLabCostPresentation.format(price)) over \(budget): \(choice) · \(speechRequests - requestsBefore) speech requests · record \(record?.id ?? "none")")])
            completed = true
        }
        ended = true
    }

    func cancelWholeClip() async throws {
        let lipsync = installWholeClipStandIn()
        lipsync.hold = true
        let (session, whole) = try await openWholeClip()
        let primary = try checkChoose(session, whole)
        let project = editor?.project
        try await act("click [\(primary)], then Cancel during the lip sync", clicked: "wholeClipCancel") {
            await withCheckedContinuation { continuation in
                lipsync.started = continuation
                session.wholeClipPrimary()?.perform()
                Task { await whole.waitForRun(); lipsync.reached() }
            }
            whole.cancel()
            lipsync.waiting?.resume(); lipsync.waiting = nil
            await whole.waitForRun()
        }
        let speech = speechRequests
        let logged = RewriteSmokeHTTP.script.withLock { $0.requests }.count
        // The clip is what Cancel keeps: its words, cuts, pauses, corrections, source and Voice Lab segments and records
        // (`voiceTakeIdentity`). VoxClip's own speaking-rate samples, which the paid parts calibrate, are no edit of it.
        let clipBefore = project?.voiceTakeIdentity(scope: .clip("clip-whole"), enclosingClipID: "clip-whole")
        let clipAfter = editor?.project.voiceTakeIdentity(scope: .clip("clip-whole"), enclosingClipID: "clip-whole")
        let unchanged = clipBefore != nil && clipBefore == clipAfter
        // Try Again over the paid voice pays only the lip sync: the price of the matched picture's lip sync, no voice.
        let lipsyncPrice = (try? whole.backend?.lipsyncPrice(.sync3)) ?? nil
        let retryUSD = whole.retryUSD
        let lipsyncOnly = retryUSD != nil && retryUSD == lipsyncPrice
        makeItAppend([wholeClipCheck("WX1", whole.isStopped && phaseText(whole).contains("Cancelled. Your clip is unchanged.") && unchanged && lipsyncOnly,
            phaseText(whole) + " · clip unchanged \(unchanged) · Try Again \(retryUSD.map { "\($0)" } ?? "none") for the lip sync's \(lipsyncPrice.map { "\($0)" } ?? "none")")])
        lipsync.hold = false
        let retry = session.wholeClipPrimary(retry: true)
        try await act("click [\(retry?.title ?? "Try Again")]", clicked: "wholeClipRetry") {
            retry?.perform()
            await whole.waitForRun()
        }
        makeItAppend([wholeClipCheck("WX2", whole.phase == .review && speechRequests == speech && lipsync.calls == [.sync3, .sync3],
            phaseText(whole) + " · \(speechRequests - speech) new speech requests · lip sync \(lipsync.calls.map(\.name)) · requests "
                + RewriteSmokeHTTP.script.withLock { $0.requests }.dropFirst(logged).joined(separator: ", "))])
        completed = whole.phase == .review; ended = true
    }

    func retryWholeClipAfterAPictureFailure() async throws {
        let lipsync = installWholeClipStandIn()
        lipsync.failPictureOnce = true
        let (session, whole) = try await openWholeClip()
        let primary = try checkChoose(session, whole)
        try await runWholeClip(session, whole, title: primary)
        let speech = speechRequests
        let fit: String = { if case .failed(let line) = whole.steps[.fit] { return line } else { return "\(String(describing: whole.steps[.fit]))" } }()
        let actions = session.wholeClipStoppedActions()
        makeItAppend([wholeClipCheck("WR1", whole.isStopped && whole.failure?.step == .fit && fit.hasPrefix("The picture couldn't be matched to the voice:")
                && !fit.contains("The job could not be completed") && whole.failure?.kind.contains("VoiceLabProjectError") == true
                && lipsync.calls.isEmpty && actions.map(\.id) == ["wholeClipPatch"] && !actions.contains { $0.priced },
            "\(phaseText(whole)) · fit \(fit) · kind \(whole.failure?.kind ?? "none") · lip sync \(lipsync.calls.map(\.name)) · [\(actions.map(\.title).joined(separator: "] ["))]")])
        let renders = lipsync.renders
        try await act("Try Again over the paid voice") {
            session.startWholeClip()
            await whole.waitForRun()
        }
        makeItAppend([wholeClipCheck("WR2", whole.phase == .review && speechRequests == speech && lipsync.calls == [.sync3] && lipsync.renders > renders,
            "\(phaseText(whole)) · \(speechRequests - speech) new speech requests · \(lipsync.renders - renders) new renders · lip sync \(lipsync.calls.map(\.name))")])
        completed = whole.phase == .review; ended = true
    }

    func redoLegacyWholeClip() async throws {
        let lipsync = try installFalShortResult(exactPicture: true)
        let (session, whole) = try await openWholeClip()
        let primary = try checkChoose(session, whole)
        try await runWholeClip(session, whole, title: primary)
        try await act("click [Use Whole Clip]", clicked: "wholeClipUse") { await session.useWholeClip().value }
        guard let editor, var legacy = session.usedWholeClip, whole.phase == .used else {
            throw DebugRewriteSmoke.Failure.setup("no used take to reopen")
        }
        var project = editor.project
        legacy.lipsyncModel = WholeClipRevoice.Lipsync.lipsync2.rawValue
        project.voiceLab.wholeClipRevoices = [legacy]
        for index in project.voiceLab.segments.indices where legacy.segmentIds.contains(project.voiceLab.segments[index].id) {
            let selected = project.voiceLab.segments[index].selectedCandidateIndex
            if project.voiceLab.segments[index].candidates[selected].recipe?.video.mode == .lipsync {
                project.voiceLab.segments[index].candidates[selected].recipe?.video.model = legacy.lipsyncModel
            }
        }
        editor.replace(project, name: "Legacy lipsync-2 fixture")
        let speech = speechRequests
        let reopened = try await reopenUsedWholeClip(clipID: legacy.clipId)
        let voiceAssets = reopened.project.voiceLab.assets, videoAssets = reopened.project.voiceLab.videoAssets
        let savedVideo = reopened.project.voiceLab.segments.filter { legacy.segmentIds.contains($0.id) }
            .compactMap { $0.candidates[$0.selectedCandidateIndex].recipe?.video }
            .filter { $0.mode == .lipsync }
        makeItAppend([wholeClipCheck("WU0", !savedVideo.isEmpty && savedVideo.allSatisfy { $0.model == legacy.lipsyncModel },
            "reopened with \(savedVideo.count) saved lipsync-2 picture recipes")])
        let source = try reopened.wholeClipPictureRedoSource(legacy)
        let estimate = try source.estimate(.sync3)
        guard let redo = reopened.wholeClipLipRedo(), let amount = estimate.usd else {
            throw DebugRewriteSmoke.Failure.setup("no priced Redo Lip Sync Only")
        }
        let firstRun = lipsync.models
        let kept = reopened.usedWholeClip == legacy && !firstRun.isEmpty && firstRun.allSatisfy { $0 == .sync3 }
        let priced = redo.priced && redo.title == "Redo Lip Sync Only · " + VoiceLabCostPresentation.format(amount)
        try await act("click [\(redo.title)]", clicked: redo.id) {
            redo.perform()
            await reopened.wholeClip?.waitForRun()
        }
        let reviewKept = reopened.usedWholeClip == legacy && reopened.wholeClip?.phase == .review
        try await act("Use sync-3 redo", clicked: "wholeClipUse") { await reopened.useWholeClip().value }
        let ready = reopened.usedWholeClip?.lipsyncModel == WholeClipRevoice.Lipsync.sync3.rawValue
        let earlierAssetsKept = videoAssets?.allSatisfy { reopened.project.voiceLab.videoAssets?.contains($0) == true } == true
        let redoModels = Array(lipsync.models.dropFirst(firstRun.count))
        makeItAppend([wholeClipCheck("WU1", kept && priced && reviewKept && ready && earlierAssetsKept
                && reopened.project.voiceLab.assets == voiceAssets && speechRequests == speech && redoModels == firstRun,
            "[\(redo.title)] · legacy kept until Use \(reviewKept) · \(speechRequests - speech) new speech requests · lip sync \(lipsync.models.map(\.name))")])
        completed = ready; ended = true
    }

    func stopWholeClipAfterTwoWordFailures() async throws {
        let lipsync = installWholeClipStandIn()
        let (session, whole) = try await openWholeClip()
        let prepared = editor?.wholeClipPrepared
        editor?.wholeClipPrepared = { plan in
            prepared?(plan)
            RewriteSmokeHTTP.script.withLock { voice in
                voice.misheardScript = plan.phrases.last?.text
                if !voice.exactFit { voice.seconds = voice.fitting.mapValues { $0 * 0.98 } }
            }
        }
        guard let primary = session.wholeClipPrimary()?.title else { throw DebugRewriteSmoke.Failure.setup("no revoice quote") }
        try await runWholeClip(session, whole, title: primary)
        let parts = session.wholeClipPlan?.phrases.count ?? 0
        let firstScripts = RewriteSmokeHTTP.script.withLock { $0.synthesisScripts }
        let firstPrice = whole.quote?.wholeUSD
        let retryPrice = whole.retryUSD
        let retry = session.wholeClipStoppedActions().first
        makeItAppend([wholeClipCheck("WQ1", parts > 1 && whole.failure?.part == parts && firstScripts.count == parts
            && retryPrice.map { price in firstPrice.map { price < $0 } ?? false } == true
            && retry?.id == "wholeClipRetry" && retry?.priced == true,
            "\(phaseText(whole)) · \(firstScripts.count) takes for \(parts) parts · retry \(String(describing: retryPrice)) of \(String(describing: firstPrice))")])
        try await act("click [\(retry?.title ?? "Try Again")]", clicked: "wholeClipRetry") {
            retry?.perform()
            await whole.waitForRun()
        }
        let scripts = RewriteSmokeHTTP.script.withLock { $0.synthesisScripts }
        let reason = phaseText(whole)
        let actions = session.wholeClipStoppedActions()
        let visible = steps.last?.snapshot.controls.filter { $0.id.hasPrefix("wholeClip") }.map(\.title).sorted()
        makeItAppend([wholeClipCheck("WQ2", firstScripts.last.map { scripts == firstScripts + [$0] } == true
            && lipsync.calls.isEmpty && reason.contains("Part \(parts)") && reason.contains("twice") && reason.contains("kept")
            && actions.map(\.title) == ["Voice Only the Changed Phrases", "Edit the Words"]
            && visible == actions.map(\.title).sorted()
            && !actions.contains(where: \.priced) && whole.retryUSD == nil && session.wholeClipPrimary(retry: true) == nil,
            "\(reason) · \(scripts.count - firstScripts.count) new takes · [\(actions.map(\.title).joined(separator: "] ["))]")])
        ended = whole.isStopped
    }
}
#endif
