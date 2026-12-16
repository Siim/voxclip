import AppKit
import VoxClipCore

/// One change of a Rewrite proposal as the transcript shows it (ux/v2 notes.md §5, design.md
/// §6.3.5): a diff hunk with its ordinal, "Change {i}" in the transcript and the panel alike.
/// It is one or more §8.2 hunks: C2 gives one per change, and editing its words in the
/// change's place (`EditorModel.editChange`, a version from its thread) may split it into several, which still keep and
/// undo as one.
struct TranscriptChange: Equatable, Identifiable {
    /// The gutter glyph's precedence (notes.md §5): voice waveform > pencil > scissors.
    enum Kind: Int, Comparable {
        case cut, fix, voice
        static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }
    }
    /// Pending until reviewed (impl-plan item 7). A kept cut or fix is applied to the project and
    /// is gone from the transcript like a commit (notes.md §5), even when its words are restored
    /// or corrected again later; only ⌘Z of its Keep takes it back to pending. A kept voice
    /// change is included for takes and changes nothing yet, so it still shows. An excluded
    /// change shows its original words.
    enum State: Equatable { case pending, kept, excluded }
    /// One §8.2 hunk of the change: `VoiceLabDiffHunk`'s values.
    struct Part: Equatable {
        var kind: VoiceLabDiffHunkKind
        var sourceWordIDs: [String]
        var newTokens: [String]
        var correctedTexts: [String] = []
        var bridgeWordIDs: [String] = []
        var absorbedItemIDs: [String] = []
        /// An insertion part's place inside its change, when an edit split the change; C2's
        /// insertions are whole changes and use the change's anchor.
        var anchor: Anchor?
        init(kind: VoiceLabDiffHunkKind, sourceWordIDs: [String], newTokens: [String] = [], correctedTexts: [String] = [], bridgeWordIDs: [String] = [], absorbedItemIDs: [String] = [], anchor: Anchor? = nil) {
            self.kind = kind; self.sourceWordIDs = sourceWordIDs; self.newTokens = newTokens
            self.correctedTexts = correctedTexts; self.bridgeWordIDs = bridgeWordIDs; self.absorbedItemIDs = absorbedItemIDs; self.anchor = anchor
        }
        init(_ hunk: VoiceLabDiffHunk) {
            self.init(kind: hunk.kind, sourceWordIDs: hunk.sourceWordIds, newTokens: hunk.newTokens, correctedTexts: hunk.correctedTexts,
                      bridgeWordIDs: hunk.bridgeWordIds, absorbedItemIDs: hunk.absorbedItemIds)
        }
    }
    /// Where an insertion's new words go: after a word, or before the scope's first word.
    enum Anchor: Equatable { case after(String), before(String) }
    let ordinal: Int
    var parts: [Part]
    /// The source words the change covers, in order: its parts' words as C2 gave them. An edit
    /// diffs these words again, so the parts may cover fewer of them.
    let span: [String]
    /// An insertion has no source word; its words stand here.
    var anchor: Anchor?
    var state: State
    /// It can be kept, left out or edited. The Rewrite job clears it on a phrase in your voice it can't make now (Voice
    /// Lab off, a language with no voice check, a refused placement; design.md R2), which stays left out with no Keep,
    /// Undo or edit here or in the change list until the job includes it again.
    var reviewable = true
    var id: Int { ordinal }

    init(ordinal: Int, parts: [Part], anchor: Anchor? = nil, state: State = .pending) {
        self.ordinal = ordinal; self.parts = parts; self.anchor = anchor; self.state = state
        span = parts.flatMap(\.sourceWordIDs)
    }
    var kind: Kind {
        parts.contains { $0.kind == .voice } ? .voice : parts.contains { $0.kind == .textOnly } ? .fix : .cut
    }
    var isFree: Bool { kind != .voice }
}

/// What a change shows, in reading order: a source word it removes (struck), a source word it
/// keeps inside its extent (a bridge, or a word a fix leaves as it is: plain), and a run of
/// new words (the `change.add` tint), display-only text that maps to no word.
enum TranscriptChangeSegment: Equatable {
    case old(String)
    case kept(String)
    case new(String)

    /// A part's segments: removed words first, then the new words that replace them; a voice
    /// part's bridges, which it speaks with their own words, stay where they are between them.
    static func segments(_ part: TranscriptChange.Part, text: (String) -> String) -> [TranscriptChangeSegment] {
        var result: [TranscriptChangeSegment] = []
        var old: [String] = [], new: [String] = []
        func flush() {
            result += old.map(TranscriptChangeSegment.old)
            if !new.isEmpty { result.append(.new(new.joined(separator: " "))) }
            old = []; new = []
        }
        switch part.kind {
        case .cut:
            return part.sourceWordIDs.map(TranscriptChangeSegment.old)
        case .textOnly:
            for (id, corrected) in zip(part.sourceWordIDs, part.correctedTexts) {
                if corrected == text(id) { flush(); result.append(.kept(id)) } else { old.append(id); new.append(corrected) }
            }
            flush()
        case .voice:
            let bridges = Set(part.bridgeWordIDs)
            let tokens = part.newTokens
            var next = 0
            for id in part.sourceWordIDs {
                let own = EditingPrimitives.splitWords(text(id))
                if bridges.contains(id), !own.isEmpty,
                   let found = stride(from: next, through: tokens.count - own.count, by: 1).first(where: { Array(tokens[$0..<($0 + own.count)]) == own }) {
                    new = Array(tokens[next..<found])
                    flush()
                    result.append(.kept(id))
                    next = found + own.count
                } else { old.append(id) }
            }
            new = Array(tokens[min(next, tokens.count)...])
            flush()
        }
        return result
    }
}

/// One review a Keep made, which its undo step puts back: a change's state before and after it.
struct ProposalReview {
    let before: TranscriptChange.State
    let after: TranscriptChange.State
}

/// A Rewrite proposal in the transcript: its changes, in transcript order, the one the keys and
/// the Keep and Undo buttons act on, and the tab it belongs to (design.md §6.3.5). It changes
/// no project until a change is kept. V13 fills it from C2's hunks; V15's change list reads it.
struct TranscriptProposal: Equatable {
    /// Which proposal this is: the undo of a Keep puts change states back only into the
    /// proposal it was made in, never into one a later Rewrite put in its place.
    let id = UUID()
    /// The open clip it belongs to; nil for Full Take. It shows only while that tab is open.
    var clipID: String?
    /// The scope's title, "Rewrite clip 1": Keep All's undo name.
    var title: String
    var changes: [TranscriptChange]
    /// The ordinal of the change the keys and the buttons act on.
    var focused: Int?
    /// Moves when the focus moves by key or rotor, so the transcript scrolls the change into view.
    var revealRevision = 0
    /// Each change's talk with Claude, by ordinal (design.md §6.3 "Talk back to Claude"): gone once the change is kept or
    /// undone, and with the proposal.
    var threads: [Int: RewriteThread] = [:]

    init(clipID: String?, title: String, changes: [TranscriptChange]) {
        self.clipID = clipID; self.title = title; self.changes = changes
        focused = changes.first?.ordinal
    }
    /// C2's hunks (`ScopeRewriteDiff.hunks`), one change each, numbered from 1. An insertion
    /// before the plan's first item stands before `firstItemID`, the scope's first word.
    init(clipID: String?, title: String, hunks: [ScopeRewriteDiff.Hunk], firstItemID: String?) {
        let changes = hunks.enumerated().map { offset, hunk in
            let anchor: TranscriptChange.Anchor? = hunk.hunk.sourceWordIds.isEmpty ? hunk.insertionAfterItemID.map(TranscriptChange.Anchor.after) ?? firstItemID.map(TranscriptChange.Anchor.before) : nil
            return TranscriptChange(ordinal: offset + 1, parts: [TranscriptChange.Part(hunk.hunk)], anchor: anchor)
        }
        self.init(clipID: clipID, title: title, changes: changes)
    }
    subscript(ordinal: Int) -> TranscriptChange? { changes.first { $0.ordinal == ordinal } }
}

/// What the transcript buttons and keys do to the focused change (impl-plan item 7).
enum TranscriptChangeAction: String, Equatable { case keep, undo }

/// How a word or a run of new words belongs to a shown change, carried on its span, so the
/// fragment draws the change bar, the glyph and the treatments from the span alone and a
/// paragraph is written again when any of them changes.
struct TranscriptChangeMark: Equatable {
    enum Role: Equatable {
        /// A source word the change removes: the Show-cuts strike.
        case old
        /// A source word inside the change that stays: plain.
        case kept
        /// The change's new words: `change.add` at 19 %.
        case new
        /// An excluded change's original words, or the word its insertion follows: a dotted underline.
        case slot
        /// The blank the Keep and Undo buttons stand over.
        case spacer
    }
    /// The `vcUnderline` style of an excluded change's place: dotted.
    static let slotUnderline = 4
    let ordinal: Int
    let kind: TranscriptChange.Kind
    let role: Role
    /// The change waits for review: its lines show the change bar.
    let pending: Bool
    let focused: Bool
}

/// The proposal as the open tab shows it: the changes in view and, by word, what each word is
/// to them. `EditorModel.proposalDisplay` makes it; the transcript's content includes it, so
/// a focus move or a Keep writes only the paragraphs it changes.
struct TranscriptProposalDisplay: Equatable {
    struct Shown: Equatable {
        let ordinal: Int
        let kind: TranscriptChange.Kind
        let state: TranscriptChange.State
        /// How many changes the proposal holds: "Proposed change 1 of 5".
        let count: Int
        /// "Proposed change 1 of 5: removed to, to the; inserted your, in the".
        let description: String
        /// The first and last word positions it touches, for the overview ruler and its times.
        let words: ClosedRange<Int>
    }
    struct Run: Equatable {
        let mark: TranscriptChangeMark
        let text: String
    }
    var shown: [Shown] = []
    var marks: [String: TranscriptChangeMark] = [:]
    var before: [String: [Run]] = [:]
    var after: [String: [Run]] = [:]
    var focused: Int?
    /// The buttons the focused change shows; none where the project cannot change.
    var actions: [TranscriptChangeAction] = []
    var pending: Bool { shown.contains { $0.state == .pending } }
    func shown(_ ordinal: Int) -> Shown? { shown.first { $0.ordinal == ordinal } }
}

/// The take as a proposal reads it, taken from the editor once per use: the document's project
/// sits behind a lock, and a proposal reads many words on every render.
private struct TranscriptChangeReader {
    let words: [TimedWord]
    let wordIndex: [String: Int]
    let corrections: [String: String]
    let cutWordIDs: Set<String>
    @MainActor init(_ model: EditorModel) {
        words = model.words; wordIndex = model.wordIndex; corrections = model.project.edits.corrections; cutWordIDs = model.cutWordIDs
    }
    /// A word as it reads, corrected; empty for an id not in the take.
    func text(_ id: String) -> String { wordIndex[id].map { corrections[id] ?? words[$0].text } ?? "" }
    /// A cut or fix part is in the project: its words are cut, or read as corrected.
    func applied(_ part: TranscriptChange.Part) -> Bool {
        switch part.kind {
        case .cut: part.sourceWordIDs.allSatisfy(cutWordIDs.contains)
        case .textOnly: zip(part.sourceWordIDs, part.correctedTexts).allSatisfy { id, corrected in wordIndex[id] != nil && text(id) == corrected }
        case .voice: false
        }
    }
    func isApplied(_ change: TranscriptChange) -> Bool { change.isFree && change.parts.allSatisfy(applied) }
    func isPunctuationOnly(_ change: TranscriptChange) -> Bool {
        func letters(_ text: String) -> String { String(String.UnicodeScalarView(text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })) }
        return !change.parts.isEmpty && change.parts.allSatisfy { part in
            part.kind == .textOnly && part.correctedTexts.count == part.sourceWordIDs.count
                && zip(part.sourceWordIDs, part.correctedTexts).allSatisfy { letters(text($0)) == letters($1) }
        }
    }
    /// Where a change's words go: the words it removes, the absorbed items it re-voices over,
    /// and its new-word runs, each after the segment word before it, or before the one after
    /// it, or, for an insertion, at its anchor.
    func layout(_ change: TranscriptChange) -> (old: Set<String>, absorbed: [String], before: [String: [String]], after: [String: [String]], inserted: [String]) {
        var old = Set<String>(), absorbed: [String] = [], before: [String: [String]] = [:], after: [String: [String]] = [:], inserted: [String] = []
        for part in change.parts {
            let segments = TranscriptChangeSegment.segments(part, text: text)
            func id(_ segment: TranscriptChangeSegment) -> String? {
                switch segment { case .old(let id), .kept(let id): id; case .new: nil }
            }
            for (position, segment) in segments.enumerated() {
                switch segment {
                case .old(let id): old.insert(id)
                case .kept: break
                case .new(let text):
                    inserted.append(text)
                    if let previous = segments[..<position].reversed().lazy.compactMap(id).first { after[previous, default: []].append(text) }
                    else if let next = segments[(position + 1)...].lazy.compactMap(id).first { before[next, default: []].append(text) }
                    else if case .after(let anchor) = part.anchor ?? change.anchor { after[anchor, default: []].append(text) }
                    else if case .before(let anchor) = part.anchor ?? change.anchor { before[anchor, default: []].append(text) }
                }
            }
            for id in part.absorbedItemIDs where !part.sourceWordIDs.contains(id) && !absorbed.contains(id) { absorbed.append(id); old.insert(id) }
        }
        return (old, absorbed, before, after, inserted)
    }
    /// What a change removes and inserts as the transcript reads them, in reading order: the transcript's rotor and the
    /// panel's change list read the same words.
    func words(_ change: TranscriptChange) -> (removed: [String], inserted: [String]) {
        let layout = layout(change)
        let removed = (change.span + layout.absorbed).filter(layout.old.contains)
            .sorted { (wordIndex[$0] ?? .max) < (wordIndex[$1] ?? .max) }
        return (removed.map(text), layout.inserted)
    }
}

extension TranscriptChange {
    /// "Proposed change 1 of 5: removed to, to the; inserted your, in the", with ", left out" or ", kept" after a review;
    /// the panel's list says "Change 1 of 5: …" (design.md §6.3.5: one ordinal for both).
    func description(prefix: String = "Proposed change", count: Int, removed: [String], inserted: [String]) -> String {
        func trimmed(_ text: String) -> String { text.hasSuffix(",") || text.hasSuffix(";") ? String(text.dropLast()) : text }
        var parts: [String] = []
        if !removed.isEmpty { parts.append("removed " + trimmed(removed.joined(separator: " "))) }
        if !inserted.isEmpty { parts.append("inserted " + inserted.map(trimmed).joined(separator: ", ")) }
        let reviewed = state == .excluded ? ", left out" : state == .kept ? ", kept" : ""
        return "\(prefix) \(ordinal) of \(count): " + parts.joined(separator: "; ") + reviewed
    }
}

/// A change as the Rewrite job's change list reads it (impl-plan V15): the words it removes and inserts, the words it
/// would leave, and whether the project already holds it.
struct TranscriptChangeReading: Equatable {
    let change: TranscriptChange
    let removed: [String]
    let inserted: [String]
    /// Its span as it would read: `EditorModel.changeText(_:)`.
    let text: String
    /// A cut or fix whose words the project already holds.
    let applied: Bool
}

extension EditorModel {
    /// The proposal as the open tab shows it, or nil when it belongs to another tab. Shown are
    /// the changes not kept into the project and not already in it whose words are in the take,
    /// less punctuation-only fixes (notes.md §5: never drawn; Keep All still applies them).
    var proposalDisplay: TranscriptProposalDisplay? {
        guard let proposal, proposal.clipID == project.edits.activeClipId else { return nil }
        let reader = TranscriptChangeReader(self), index = reader.wordIndex
        let visible = proposal.changes.filter { change in
            !(change.isFree && change.state == .kept) && !reader.isPunctuationOnly(change) && !reader.isApplied(change) && change.span.allSatisfy { index[$0] != nil }
                && (change.anchor.map { anchor in
                    switch anchor { case .after(let id), .before(let id): index[id] != nil }
                } ?? true) && !(change.span.isEmpty && change.anchor == nil)
        }
        var display = TranscriptProposalDisplay()
        // The focused change, or, when it is no longer shown, the first pending one shown.
        display.focused = visible.contains { $0.ordinal == proposal.focused } ? proposal.focused : (visible.first { $0.state == .pending } ?? visible.first)?.ordinal
        for change in visible {
            let focused = change.ordinal == display.focused
            func mark(_ role: TranscriptChangeMark.Role) -> TranscriptChangeMark {
                TranscriptChangeMark(ordinal: change.ordinal, kind: change.kind, role: role, pending: change.state == .pending, focused: focused)
            }
            // What it removes and inserts, in every state: the rotor reads a change left out too.
            let layout = reader.layout(change)
            let (removed, inserted) = reader.words(change)
            var positions: [Int] = change.span.compactMap { index[$0] }
            if change.state == .excluded {
                for id in change.span { display.marks[id] = mark(.slot) }
                if change.span.isEmpty, let anchor = change.anchor {
                    switch anchor { case .after(let id), .before(let id): display.marks[id] = mark(.slot) }
                }
            } else {
                for id in change.span + layout.absorbed {
                    if layout.old.contains(id) { display.marks[id] = mark(.old) }
                    else if change.parts.contains(where: { $0.sourceWordIDs.contains(id) }) { display.marks[id] = mark(.kept) }
                }
                positions += layout.absorbed.compactMap { index[$0] }
                for (id, runs) in layout.before { display.before[id, default: []] += runs.map { .init(mark: mark(.new), text: $0) } }
                for (id, runs) in layout.after { display.after[id, default: []] += runs.map { .init(mark: mark(.new), text: $0) } }
            }
            if positions.isEmpty, let anchor = change.anchor {
                switch anchor { case .after(let id), .before(let id): positions += index[id].map { [$0] } ?? [] }
            }
            let lower = positions.min() ?? 0, upper = positions.max() ?? lower
            // The ordinal the change list shares (design.md §6.3.5), of all the proposal's changes.
            let count = proposal.changes.count
            display.shown.append(.init(ordinal: change.ordinal, kind: change.kind, state: change.state, count: count,
                                       description: change.description(count: count, removed: removed, inserted: inserted), words: lower...upper))
        }
        if let focused = display.focused, capabilities.edit, let change = proposal[focused], change.reviewable {
            switch change.state {
            case .pending: display.actions = [.keep, .undo]
            case .kept: display.actions = [.undo]
            case .excluded: display.actions = [.keep]
            }
        }
        return display
    }

    /// The change's words as it would leave them: its span read through its parts. A thread's
    /// first version is these words.
    func changeText(_ ordinal: Int) -> String {
        guard let change = proposal?[ordinal] else { return "" }
        let reader = TranscriptChangeReader(self), layout = reader.layout(change)
        guard !change.span.isEmpty else { return layout.inserted.joined(separator: " ") }
        var words: [String] = []
        for id in change.span {
            words += layout.before[id] ?? []
            if !layout.old.contains(id) { words.append(reader.text(id)) }
            words += layout.after[id] ?? []
        }
        return words.joined(separator: " ")
    }

    /// Every change of the proposal as the Rewrite job's change list reads it, in transcript order (impl-plan V15): kept
    /// and left-out changes too, which the transcript no longer draws.
    var changeReadings: [TranscriptChangeReading] {
        guard let proposal else { return [] }
        let reader = TranscriptChangeReader(self)
        return proposal.changes.map { change in
            let (removed, inserted) = reader.words(change)
            return TranscriptChangeReading(change: change, removed: removed, inserted: inserted, text: changeText(change.ordinal),
                                           applied: reader.isApplied(change))
        }
    }

    /// The take time each pending change spans, from its first word to its last, for the
    /// overview ruler and the timeline ruler's `change.add` marks.
    var pendingChangeSpans: [ClosedRange<Double>] {
        guard let display = proposalDisplay else { return [] }
        return display.shown.filter { $0.state == .pending }.compactMap { shown in
            guard words.indices.contains(shown.words.lowerBound), words.indices.contains(shown.words.upperBound) else { return nil }
            return words[shown.words.lowerBound].start...max(words[shown.words.lowerBound].start, words[shown.words.upperBound].end)
        }
    }
    /// The changes of `clipID`'s proposal that wait for a review (notes.md §5): pending, reviewable, not a
    /// punctuation-only fix and not already in the project. Kept and undone (left out) changes never count, nor does
    /// one with no Keep or Undo (`reviewable`), as the change list counts. The tab's dirty dot, the status bar's
    /// "{n} changes to review" and the Explorer Outline's green dots read them.
    func unreviewedChanges(clipID: String?) -> [TranscriptChange] {
        guard let proposal, proposal.clipID == clipID else { return [] }
        let reader = TranscriptChangeReader(self)
        return proposal.changes.filter { $0.state == .pending && $0.reviewable && !reader.isPunctuationOnly($0) && !reader.isApplied($0) }
    }
    /// The clip's tab shows the dirty dot while its proposal has changes not yet reviewed (notes.md §5).
    func hasUnreviewedChanges(clipID: String?) -> Bool { !unreviewedChanges(clipID: clipID).isEmpty }
    /// A change on the open tab that waits for a review touches the take's words `range` (word indices): the Explorer
    /// Outline's green dot for that paragraph. An insertion counts at the word it stands beside.
    func hasUnreviewedChange(inWords range: Range<Int>) -> Bool {
        let index = wordIndex
        return unreviewedChanges(clipID: project.edits.activeClipId).contains { change in
            let beside: [String] = change.anchor.map { anchor in
                switch anchor { case .after(let id), .before(let id): [id] }
            } ?? []
            return (change.span + beside).contains { index[$0].map(range.contains) ?? false }
        }
    }

    /// Focuses a change, as ⌥↓, ⌥↑, a click on its new words and the Proposed changes rotor do,
    /// and reads it out. The selection moves with the focus, as a code editor's cursor moves to
    /// the next change: words selected outside the change are let go, so Return then edits the
    /// change and not a word left selected elsewhere (design.md §6.3.5).
    func focusChange(_ ordinal: Int, announcing: Bool = true) {
        guard var proposal, proposal[ordinal] != nil else { return }
        proposal.focused = ordinal
        proposal.revealRevision += 1
        self.proposal = proposal
        // Focusing a change again opens the thread Esc folded (design.md §6.3).
        if rewriteThread.folded == RewriteThreadState.Key(proposal: proposal.id, ordinal: ordinal) { rewriteThread.folded = nil }
        let display = proposalDisplay
        let inside = !selectedWordIDs.isEmpty && selectedWordIDs.allSatisfy { display?.marks[$0]?.ordinal == ordinal }
        if !inside, !selectedWordIDs.isEmpty || !selectedPauseIDs.isEmpty { selectedWordIDs = []; selectedPauseIDs = [] }
        if announcing, let shown = display?.shown(ordinal) { announce(shown.description) }
    }
    /// ⌥↓ and ⌥↑ (impl-plan §3.2): the next or previous change shown, from the focused one.
    @discardableResult func focusNextChange(_ step: Int) -> Bool {
        guard let display = proposalDisplay, !display.shown.isEmpty else { return false }
        let current = display.shown.firstIndex { $0.ordinal == display.focused }
        let next = current.map { $0 + step } ?? (step > 0 ? 0 : display.shown.count - 1)
        guard display.shown.indices.contains(next) else { return false }
        focusChange(display.shown[next].ordinal)
        return true
    }
    /// The focus after a review: the next pending change shown, wrapping, in `order`, the
    /// changes shown before the review, else the first shown.
    private func advanceFocus(after ordinal: Int, order: [Int]) {
        guard var proposal, let display = proposalDisplay else { return }
        let start = order.firstIndex(of: ordinal) ?? -1
        let rotated = order.count > 0 ? (1...order.count).map { order[(start + $0 + order.count) % order.count] } : []
        if let next = rotated.first(where: { candidate in display.shown(candidate)?.state == .pending }) {
            proposal.focused = next; proposal.revealRevision += 1
        } else if display.shown(ordinal) == nil { proposal.focused = display.shown.first?.ordinal }
        self.proposal = proposal
    }
    /// The cuts and corrections that apply a change's free parts; Use Takes applies the pending ones with the take.
    func commands(_ change: TranscriptChange) -> [EditCommand] {
        let reader = TranscriptChangeReader(self)
        var commands: [EditCommand] = []
        for part in change.parts {
            switch part.kind {
            case .cut:
                let ids = part.sourceWordIDs.filter { !reader.cutWordIDs.contains($0) }
                if !ids.isEmpty { commands.append(.cutSelection(ids: ids)) }
            case .textOnly:
                for (id, text) in zip(part.sourceWordIDs, part.correctedTexts) where reader.text(id) != text { commands.append(.correct(id: id, text: text)) }
            case .voice: break
            }
        }
        return commands
    }
    /// Keep (⌘↩, impl-plan item 7): a cut or fix applies as one undo step, "Keep change {i}",
    /// whose undo also puts that change back as it was, pending or left out; a voice change is
    /// included for takes, with no project change and no undo step. Either is `.kept` from then on.
    /// A change that can't be reviewed (`reviewable`) is not kept, and nothing is announced.
    @discardableResult func keepChange(_ ordinal: Int) -> Bool {
        openRewrite?.stopWordingFit(refresh: false)
        guard capabilities.edit, var proposal, let index = proposal.changes.firstIndex(where: { $0.ordinal == ordinal }),
              proposal.changes[index].reviewable else { return false }
        let change = proposal.changes[index], order = proposalDisplay?.shown.map(\.ordinal) ?? []
        guard change.state != .kept else { return false }
        if confirmPaidProposalChange({ [weak self] in _ = self?.keepChange(ordinal) }) { return false }
        let id = proposal.id, focused = proposal.focused
        proposal.changes[index].state = .kept
        proposal.threads[ordinal] = nil
        // A cut's or fix's commands, or a voice change's free parts (an edit split it), apply with it.
        let free = commands(change)
        if !free.isEmpty {
            guard apply(free, name: "Keep change \(ordinal)") else { return false }
            registerProposalUndo(id: id, focused: focused, reviews: [ordinal: ProposalReview(before: change.state, after: .kept)])
        }
        self.proposal = proposal
        advanceFocus(after: ordinal, order: order)
        announce("Kept change \(ordinal)")
        return true
    }
    /// Undo (⌘⌫, impl-plan item 7): the change is excluded, its row left out in the change list.
    /// The project does not change and no undo step is added.
    @discardableResult func excludeChange(_ ordinal: Int) -> Bool {
        openRewrite?.stopWordingFit(refresh: false)
        guard capabilities.edit, var proposal, let index = proposal.changes.firstIndex(where: { $0.ordinal == ordinal }),
              proposal.changes[index].reviewable, proposal.changes[index].state != .excluded else { return false }
        if confirmPaidProposalChange({ [weak self] in _ = self?.excludeChange(ordinal) }) { return false }
        let order = proposalDisplay?.shown.map(\.ordinal) ?? []
        proposal.changes[index].state = .excluded
        proposal.threads[ordinal] = nil
        self.proposal = proposal
        advanceFocus(after: ordinal, order: order)
        announce("Undid change \(ordinal)")
        return true
    }
    @discardableResult func keepFocusedChange() -> Bool { proposalDisplay?.focused.map { keepChange($0) } ?? false }
    @discardableResult func excludeFocusedChange() -> Bool { proposalDisplay?.focused.map { excludeChange($0) } ?? false }
    /// Keep All (impl-plan item 7): every change still pending. The free ones apply as one
    /// undo step named for the scope ("Rewrite clip 1") and the voice ones are included for
    /// takes; all of them are `.kept`, so a later edit of their words never brings them back.
    @discardableResult func keepAllChanges(textOnly: Bool = false) -> Bool {
        openRewrite?.stopWordingFit(refresh: false)
        guard capabilities.edit, var proposal else { return false }
        let reader = TranscriptChangeReader(self)
        let kept = proposal.changes.filter { $0.state == .pending && !reader.isApplied($0) && (!textOnly || $0.isFree) }
        guard !kept.isEmpty else { return false }
        if !textOnly, confirmPaidProposalChange({ [weak self] in _ = self?.keepAllChanges() }) { return false }
        let id = proposal.id, focused = proposal.focused
        var reviews: [Int: ProposalReview] = [:]
        let ordinals = Set(kept.map(\.ordinal))
        for index in proposal.changes.indices where proposal.changes[index].state == .pending {
            if textOnly, !ordinals.contains(proposal.changes[index].ordinal) { continue }
            proposal.changes[index].state = .kept
            if !textOnly { proposal.threads[proposal.changes[index].ordinal] = nil }
            reviews[proposal.changes[index].ordinal] = ProposalReview(before: .pending, after: .kept)
        }
        let free = kept.flatMap(commands)
        // Its undo step also takes every change it kept back to pending.
        if !free.isEmpty {
            guard apply(free, name: proposal.title) else { return false }
            if pendingRewriteFinish?.isFinished != true { registerProposalUndo(id: id, focused: focused, reviews: reviews) }
        }
        self.proposal = proposal
        if !textOnly { announce(kept.count == 1 ? "Applied 1 change" : "Applied \(kept.count) changes") }
        return true
    }

    /// Registers, in the step a Keep's cuts and corrections make, putting back the reviews that
    /// Keep made (`reviews`, by ordinal) and the focus, so ⌘Z takes what it kept back to pending
    /// (or left out) and ⌘⇧Z keeps them again. A change reviewed since keeps its later review:
    /// ⌘Z of a Keep never brings back, waiting, a change left out or kept after it, so its
    /// takes are never offered again. It acts only on the proposal it was made in: once a
    /// later Rewrite replaces or clears the proposal, the step undoes the project alone, and
    /// the changes' words as an edit left them stay.
    private func registerProposalUndo(id: UUID, focused: Int?, reviews: [Int: ProposalReview]) {
        undoManager?.registerUndo(withTarget: self) { model in
            guard !model.agentChat.turnCanPublish else { return }
            guard var proposal = model.proposal, proposal.id == id else { return }
            var undone: [Int: ProposalReview] = [:]
            for index in proposal.changes.indices {
                let ordinal = proposal.changes[index].ordinal
                guard let review = reviews[ordinal], proposal.changes[index].state == review.after else { continue }
                proposal.changes[index].state = review.before
                undone[ordinal] = ProposalReview(before: review.after, after: review.before)
            }
            model.registerProposalUndo(id: id, focused: model.proposal?.focused, reviews: undone)
            proposal.focused = focused
            model.proposal = proposal
        }
    }

    /// New words in a change's place (design.md §6.3.5), as a version from its thread puts them (§6.3 "Talk back to
    /// Claude"): the local diff of the change's words and the new text replaces its parts. Nothing is sent. An empty text turns it into a cut of its
    /// words; a text equal to them leaves nothing to change, so the change is left out.
    @discardableResult func editChange(_ ordinal: Int, text: String) -> Bool {
        openRewrite?.stopWordingFit(refresh: false)
        guard var proposal, let slot = proposal.changes.firstIndex(where: { $0.ordinal == ordinal }), proposal.changes[slot].reviewable else { return false }
        if confirmPaidProposalChange({ [weak self] in _ = self?.editChange(ordinal, text: text) }) { return false }
        var change = proposal.changes[slot]
        let trimmed = EditingPrimitives.jsTrim(text)
        let reader = TranscriptChangeReader(self)
        let source: [TimedWord] = change.span.compactMap { id in
            reader.wordIndex[id].map { position in var word = reader.words[position]; word.text = reader.text(id); return word }
        }
        if source.isEmpty {
            guard !trimmed.isEmpty else { return excludeChange(ordinal) }
            change.parts = [.init(kind: .voice, sourceWordIDs: [], newTokens: EditingPrimitives.splitWords(trimmed))]
        } else if trimmed.isEmpty {
            change.parts = [.init(kind: .cut, sourceWordIDs: source.map(\.id))]
        } else {
            guard let diff = try? VoiceLabWordDiff.diff(source: source, newText: trimmed) else { return false }
            guard !diff.hunks.isEmpty else { return excludeChange(ordinal) }
            // An insertion stands before the word that owns the source token at its index, or after the last word.
            let owners = source.flatMap { word in Array(repeating: word.id, count: max(1, EditingPrimitives.splitWords(word.text).count)) }
            change.parts = diff.hunks.map { hunk in
                var part = TranscriptChange.Part(hunk)
                if hunk.sourceWordIds.isEmpty { part.anchor = owners.indices.contains(hunk.sourceStartIndex) ? .before(owners[hunk.sourceStartIndex]) : source.last.map { .after($0.id) } }
                return part
            }
        }
        change.state = .pending
        proposal.changes[slot] = change
        self.proposal = proposal
        return true
    }
    /// The fit meter line for new words in a voice change's place (voice-lab.md §8.9.1): "about
    /// 2.1 s for a 2.3 s gap: fits". Nil without the take's audio envelope, for an insertion,
    /// for a cut, or where the change cannot be placed.
    func changeFit(_ ordinal: Int, text: String) -> String? {
        let trimmed = EditingPrimitives.jsTrim(text)
        guard let change = proposal?[ordinal], !trimmed.isEmpty, let waveform, let first = change.span.first, let last = change.span.last else { return nil }
        let envelope = AudioEnvelope(sampleRate: Double(project.media.source.audio?.sampleRate ?? 48_000), levels: waveform.fine)
        let scope: VoiceLabOutputScope = project.edits.activeClipId.map(VoiceLabOutputScope.clip) ?? .full
        let reader = TranscriptChangeReader(self)
        let transcript = reader.words.map { word -> TimedWord in var corrected = word; corrected.text = reader.text(word.id); return corrected }
        do {
            let window = try VoiceLabWindowPlanner.place(project: project, scope: scope, envelope: envelope, firstWordId: first, lastWordId: last)
            let silence = try VoiceLabWindowPlanner.lendableSilence(project: project, scope: scope, window: window)
            let patch = (window.leftBridgeWordIds.map(reader.text) + [trimmed] + window.rightBridgeWordIds.map(reader.text)).joined(separator: " ")
            let inputs = RewriteReview.Inputs(transcript: transcript, project: project, scope: scope, envelope: envelope,
                prices: nil, synthesisModel: rewrite?.currentSynthesisModel, voiceCalibration: rewrite?.voiceCalibration)
            let rate = try VoiceLabPhraseTiming.speakingRate(transcript: RewriteReview.timingTranscript(inputs))
            let hunk = rewrite?.changes.indices.contains(ordinal - 1) == true ? rewrite?.changes[ordinal - 1].hunk : nil
            let annotations = VoiceLabAudioTags.reanchored(hunk?.audioTags ?? [],
                from: hunk?.newTokens.joined(separator: " ") ?? trimmed, to: trimmed)
            let shifted = VoiceLabAudioTags.shifted(annotations, by: window.leftBridgeWordIds.map(reader.text).flatMap { EditingPrimitives.splitWords($0) }.count)
            return try VoiceLabPaceMatching.measure(text: patch, rate: rate, window: window, incomingSilence: silence.incoming,
                outgoingSilence: silence.outgoing, sourceSampleRate: project.media.source.audio?.sampleRate ?? 48_000,
                supportsPace: inputs.synthesisModel != "eleven_v4", hardJoinSmoothing: true, audioTags: shifted, modelID: inputs.synthesisModel ?? "",
                sourceItems: RewriteReview.timingTranscript(inputs), sourceEnvelope: envelope,
                rateMultiplier: VoiceLabWordingFit.multiplier(inputs.rateSamples)).copy
        } catch { return nil }
    }
    private func confirmPaidProposalChange(_ perform: @escaping @MainActor () -> Void) -> Bool {
        guard let rewrite, rewrite.ownProposal?.id == proposal?.id else { return false }
        return rewrite.confirmPaidProposalChange(perform: perform)
    }
    /// Which change Return edits (design.md §6.3.5): the focused one with no words selected, the
    /// one whose words the selection lies in, or the focused one when the selection spans several
    /// changes and holds some of its words, as a Rewrite's scope does; nil, for a selection
    /// outside every change, leaves Return to Correct Spelling.
    var changeForReturn: Int? {
        guard openRewrite?.wordingIsLocked != true else { return nil }
        guard let display = proposalDisplay, let focused = display.focused, !display.actions.isEmpty else { return nil }
        guard !selectedWordIDs.isEmpty else { return focused }
        let ordinals = Set(selectedWordIDs.map { display.marks[$0]?.ordinal })
        if ordinals.count == 1, let ordinal = ordinals.first ?? nil { return ordinal }
        return ordinals.contains(focused) ? focused : nil
    }
}
