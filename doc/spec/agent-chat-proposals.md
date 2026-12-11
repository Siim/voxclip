# Agent chat proposals

An agent change row can store a one-line model `check` reason (at most 140 characters), a `review` state, a positive `version` and `decidedAt`, the time the creator last kept or undid it. Claude mode's automatic keeps leave `decidedAt` empty, and a change that leaves Keep or Undo (redo, revise) drops it. The review metadata is optional in the v8 project wire and is omitted when absent. For older rows, the review state follows the original apply, Keep and Undo decisions, and the version is 1. Review metadata does not change or replace the row's undo patch. A row's `clipId`, a revised row's `previousLabel`, `alternates`, `chosenAlternate` and `decidedAt` are written only in project schema v10 ([ADR-R60](../adr/R60-change-rows-name-their-clip.md), [ADR-R61](../adr/R61-agent-fields-need-v10.md)); older builds refuse such a file as made with a newer VoxClip.

In agent chat, `propose_timeline` accepts `check` on parts, new clips, word cuts, pause cuts, effects (including text overlays), and music. A part arrangement applies as one edit, but each changed part with a check has its own review row. Unchecked parts stay together in the arrangement row and do not inherit another part's reason. Only the edit that produced a patch inherits its reason. In Claude mode a reason remains attached for later review and does not hold up the run.

A checked replacement keeps the prior part in the arrangement checkpoint only when it has the same surviving neighbors in playback order, counting the start and end as boundaries. Undo restores that prior part. Otherwise the checked part is new, and undo removes it without bringing back another part. Replacements that share the same neighbors must keep their prior parts in the old order; if they do not, the arrangement stays together for review. An unchanged part makes no review row. If the parts cannot be split into valid arrangements, the arrangement stays together for review.

A new story's check belongs to its creation row, even when all its parts have checks. In that case the creation checkpoint holds the story's enclosing range; the part rows record the arrangement. A new stretch and its only part are the same change, so only one of them can carry a check.

The v3 chat prompt sends kinds of judgment rather than a quota. Less flags likely mistakes; Balanced also flags taste calls on story and openings; More also flags removals of a sentence or more. Claude mode always uses Less and answers its own questions.

The live Claude Code session and the step loop use the same review guidance and record proposals in the same change rows.

Keeping safe changes is one edit to the thread. It keeps only applied changes without a check, never the rows waiting for a judgment. A creator can keep or undo a flagged row on its own. Undoing a pending turn preserves independently kept rows in that turn, and is unavailable if an overlapping edit cannot be separated from those rows. Overlapping edits in later turns, even kept ones, are listed in the inline Undo confirmation.

Keeping a row that adds a clip also keeps that clip in the editor. Its pending badge clears while the turn's other review rows remain open.

Undo treats each cut word or pause as a separate member: later edits to other members are left in place and do not require confirmation. An inline Undo confirmation applies only to the changes and current values it showed. If the plan or a displayed value changes, Undo leaves the project alone and shows the updated confirmation.

Each proposal in a chat reply checks for edits made outside the reply before it applies. Once the editor saves a proposal, the next proposal compares against that saved project, including any cut edges seated during the save.

A proposal that revises a pending turn increments the replacement row's version. A checked range is compared with the checkpoint the replacement undoes to, even if the range has not changed since the pending turn. A story part's check also applies when it changes order relative to surviving parts, even if the part itself is unchanged. If the revised edit carries a check, the replacement waits for review in Propose mode and keeps the reason for later in Claude mode.

A proposal aimed at a change starts from that change's exact temporary inverse, leaving the other rows in place. It replaces only the aimed row, retaining its ID and recording the prior label for the version tooltip. A revision may touch only the original change's items: what it added, removed or modified. Items are clips, effects and overlays, motion cues including zooms and punch-ins, and music and sound, each by ID, and cut words and pauses by ID. A revision adds no new item, except cut words inside the original cut's span and replacements. Before the rule runs, an effect or motion cue of the revision that proposes the ID of an item the original change touched, or of one of the same kind on the same clip that it added, keeps that ID, so a change that moved an earlier turn's title and added a second one revises both in place. Each other new effect or cue then takes the ID of an effect or cue of the same kind on the same clip that the original change added and no item has taken, in the change's order. Any other gets an ID that no item outside the change uses, so revising one title of a proposal never replaces another title. Items then match by ID. Each new item left, such as another music track for the dropped track, stands in, one to one and in order, for an item of the same kind on the same clip that the original change added and the revision drops. A new item with no dropped partner is refused, so one title revised into two is refused. Each revised item overlaps its own original span, and a replacement the span of the item it stands in for: an effect or cue its span before or after the change, a clip some part of its source before or after the change. A clip the revision names keeps its place in the clip list. The same rule applies in the step loop and in live sessions. The revision is applied to the live project after the tool returns, so a note or hand edit saved while a track was preparing stays. If the inverse would take back another edit, or the proposal goes outside the aim, the proposal is refused without saving it. The prior label and target clip are optional fields on the row, written only in project v10.

Opening a speech-change row seeks to its cut, correction or pause on the current timeline and reveals the affected words in the transcript. A cut on the Edited axis seeks to the join, not the clip's start or the current playhead.

A Changes row shows the edited time of its affected speech or timed timeline item, including zoom and overlay effects. If a row affects speech in multiple story parts, it starts at the earliest affected point in playback order, not source order. A row without a time anchor shows “All”.

VoiceOver and Narrator read the row's time, change label, review state, distinct end marker and check reason. When the marker repeats the state, they read it only once.

A kept revision keeps its version in the Changes row, for example “Kept · v2”, in either review mode.

## One change card

Open a Needs you or Changes row, a timeline mark, or a change line in a chat turn to see one card above the timeline. A timeline mark can also be focused and invoked from the keyboard or screen reader. The card shows the edited time, the before and after text or values, and the check reason when there is one. Removed words are marked in the before line and announced by VoiceOver and Narrator. The timeline highlights the selected change.

A plain click released inside a timeline mark opens its card. Item handles and drags still edit the timeline, even where they overlap a mark. On a selected audio item, a press becomes a range selection only once it moves past the drag threshold, so a plain click anywhere in the mark away from the handles opens the card.

**Before / After** compares only that change. Before uses a temporary copy with the exact change undone; After uses the working project. Core picks the playback span for both apps. Core gets both projects: the version that plays and the project before the change, from its checkpoint. An item the change deleted takes its span from the project before the change, so both versions play around where it was. A reorder plays through the first join whose order changed, in both versions, with about 1.5 seconds of context on each side. That join is where the parts that render on each side first differ, so a part whose words are all cut does not count, even when it moves. If the card opens while another clip is active, the change's own clip opens first, so a title deleted from one clip plays in that clip. Neither selection saves anything. If the change cannot be restored by itself, the comparison is unavailable.

**Keep** only keeps the selected change. When it was waiting for review, the next Needs you change opens, or the card closes if none remain. **Revise** focuses the composer with the change as its aim. The row says “Revising…” while the request runs, then shows the new version on success; hover over it to see the prior label. **Undo** applies the stored inverse without asking the agent. If later changes overlap, the confirmation appears inside the card and names what else would be undone.

In a read-only project, Keep, Revise and Undo remain visible but disabled with the same read-only reason. A change row saved before rows named their clip revises the one clip whose parts contain every word and pause it cuts, even when only one clip is left. When no clip or several do, Revise stays visible but disabled with “This older change can't be revised. Undo it and ask again.”

With the card open and focus outside text entry, use **K** to keep, **R** to revise, **X** to undo, **\** to switch preview, **↑** and **↓** to step within the list, and **Esc** to close. While focus is inside a change card that has alternates, **Tab** cycles versions; everywhere else, and while the versions wait for a turn, **Tab** stays ordinary focus traversal, and **Shift-Tab** is never taken. Only the current focus decides: on macOS the card sits in its own AppKit host and the key monitor checks the first responder's ancestry, with no cached focus state. The composer keeps normal text and navigation keys while it has focus. In Changes, stepping follows Needs you, Safe · Applied, then Done if it is expanded. The turn-level shortcuts stay the same.

### Alternate versions

When a taste call has a real second option — a hook, an ending, a pause length, a library music bed, or a part choice — `propose_timeline` can include one or two `alternates` alongside the main proposal (2 to 3 versions in all, at most once per turn, never for mechanical fixes). Versions are for free changes only: a version set is refused when any version needs a purchase (a voice rewrite or a bed that must be made), with “Versions are for free changes only. Offer a paid rewrite or a new music bed as one change, not as a version.” The prompt and the live `propose_timeline` schema say the same. A version that changes nothing is refused with “Every alternate version must change the project.”, whether it is A, B or C; both Cores judge every version of the set in one place, so the reason doesn't depend on the slot. A saved version must carry a non-empty patch: the project schema and both readers refuse an empty one, and Preview and Choose refuse one without changing anything. Paid versions are follow-up [#129](https://github.com/Siim/voxclip/issues/129). Both Cores validate that every version is valid on its own, stays inside the current aim, targets the same change slot and kind, and produces a distinct result. A slot is the change kind plus its target: a music version's slot is the exact set of tracks it changes, so a version that touches two tracks only matches versions that touch the same two, and an item edit in a music version must name a music item on the clip's timeline.

The change row stores `alternates` (`A`, `B`, optional `C`, each with a label, undo patch and optional `check`) and `chosenAlternate` in project schema v10. The schema models the set as a whole: both fields or neither, the IDs `A`, `B`, then `C` in that order, and a two-version set's choice is `A` or `B` (JSON Schema can't compare the choice with the IDs present, but the IDs are fixed by position, so the set's length decides the letters it may name). Version **A** applies at dispatch so the project always plays a valid edit; the remaining versions stay unapplied on the row. In Propose mode the row waits under **Needs you** (skipped by **Keep safe changes**). In Claude mode, Core picks the first unflagged version (version **A** unless a plan or model check flags it and a later version is cleaner), keeps it, and leaves the others on the row under **Done** (`1 other version` or `2 other versions`).

On the change card, clickable **A** / **B** / **C** pills and **Tab** (while focus is inside the card) cycle versions without saving. Each version shows only its own check reason; a version without one shows none. Switching to another version loads a temporary preview against **Before** through the change card's preview span; **Before · After (`\`)** compares the showing version against Before. Reopening a card always resets the preview to the applied version, even when it is already open, so the label and playback agree. On Windows, the card updates its keyed parts in place, wraps its action row and version text cleanly on narrow stages (down to 220 px), and moves focus to the selected version pill (falling back to **Next version**) when cycling disables the focused action. **Keep `<letter>` (`K`)** applies that version if it is not yet applied, marks the change kept and withdraws the other versions as one undo step (including when picking another version from a Claude-mode **Done** row). **Undo (`X`)** removes the change regardless of which version is applied. **Revise (`R`)** aims at the change and replaces the whole version set. Every stored version of a revision must pass the same item rule a lone revised proposal gets (the original change's items plus the exact inverse); if one fails, the whole set is refused with that rule's text. A revision made only of quotes is refused like any paid version set, and the row stays as it was. In Claude mode a revision with versions keeps only the revised row; the turn's other rows keep their own state.

While the turn that published the versions is running or parked on a question, it can still save its rows again, so the pills, version rows, **Next version** and **Keep `<letter>`** stay visible but disabled with the inline reason “Wait for this turn to finish.”, **Tab** moves focus on as usual, and Core refuses the choice. Once the turn finishes, the versions can be chosen.

A Revise turn replaces the row it is aimed at, so while it is running or parked on a question that row's **Keep**, version choice and **Undo** are disabled with the same reason, on any row, with or without versions (`revisingAims` / `RevisingAims` on the session). The hold follows publication, not retry state: a turn that failed, was stopped or was cancelled holds nothing, even when it is saved for a retry, and **Stop** on a parked question ends that turn, keeping its transcript. Both sessions record the aimed row when the turn takes aim, and a steer's row when the steer is accepted; until the steer goes out or is dropped, both the current aim and the steered row are held. A retry takes the hold again when it starts. If the row was kept, chosen or undone anyway before the revision arrives, the revision is refused as stale (“stale: the aimed change was kept or undone while this turn ran. Nothing changed.”) and the project stays as the creator left it (vectors `reviseAfterKeep` and `steerAfterKeep`).

Each app has one gate for keeping, choosing or undoing a row. The card's buttons and its **K** and **X** keys, the undo confirmation, the chat's turn **Keep** and **Keep All**, the review inbox's **Keep all** and the proposal bar all ask it, so a blocked key changes nothing and announces the reason once. When an open card starts waiting, both apps announce “Wait for this turn to finish.” once and keep the inline text. The proposal bar's **Keep** (and **Keep All**) is disabled with the same reason as help text while the turn it would keep has a held row.

The card never grows past its pane. On the Mac, a card taller than the timeline pane gives it scrolls its body and keeps its action row (Compare, Next version, Revise, Undo, Keep) at the bottom; in a narrow Stage, Revise, Undo and Keep move to a row of their own. The timeline canvas keeps its share of the pane, and the pane's 230 pt floor while a card is open is unchanged.

All versions come from one model reply with no extra calls, and none of them costs anything to hear or keep. A bed that must be made is still offered, as one priced change, quoted on the clip's rendered length (a story clip's parts, not its whole word span), the same on both Cores (vector `musicBedQuote`). A purchase whose offer was declined before its receipt arrived keeps its receipt, matched by the offer's stable ID: the spend is recorded and the asset kept (vector `lateReceiptOnDeclinedOffer`). VoiceOver and Narrator announce “Version A of N” with the version text, expose the selected state on both the version pills and rows (SelectionItem / IsSelected on Windows), and read every action with its keyboard shortcut. On Windows the pills and rows are a single-selection container that always has one version selected: **Select** replaces the selection, adding another version or removing the selected one throws `InvalidOperationException`, and every version's state changes before any selection event goes out. Shared validation vectors live in `shared/fixtures/agent-chat/alternates-cases.json` and shared replays in `shared/fixtures/agent-chat/replays/alternates.json`.

## Request aim

Chat saves a single aim with each new turn: the clip, a paused moment, a range on the edited clip clock (or the project clock in Full Take), transcript word IDs from one recording, or one change. Moment and range times clamp to the output, a range has to span at least a frame, and a word aim needs at least one word. Older turns without an aim still open. The prompt shows that aim separately from attachments, with timed words for ranges and word selections and before/after values for a change.

For a range or words aim, the timeline tool checks every proposal before preparing assets or changing the project. Word-anchored cuts, pause cuts, corrections, rewrites and effects must stay entirely inside the aim. Whole-clip settings and revisions that would undo an earlier turn need a new request with a wider aim.

A mark points at the paused picture without restricting the time span of an edit. It is one source frame: the recording (`recordingKey`), the local time on it (`sourceSeconds`) and a box, arrow or scribble in normalized source coordinates, with the origin at top left. Its clip-clock `seconds` is only where that frame now sits: after each project change and on Send, it is mapped again from the source time. If a trim or delete removed the frame from the aimed clip, the composer drops the mark and shows “The marked frame was cut. Mark it again.” Every request checks its marks again as it goes out, not when they were queued: the first message's, each steer's and each picture's, also when chat tries again after a network error. A cut mark then goes as the clip aim with no image or coordinates, and the composer shows the same line. The viewer reverses its crop, flip and quarter turns when storing a mark. The viewer draws the mark from that stored source shape through its current crop, flip, quarter turns and reframing, and redraws it whenever any of them changes, so it stays on the marked content. A box must be at least one percent of the source on each side; arrows and scribbles need distinct points inside the picture. The tag reads **Mark at 0:12 · Clip 1**.

Choose a mark tool while paused, then drag on the picture. With the box tool focused, Enter starts a centered box, arrow keys move it, Shift with an arrow resizes it, and Enter finishes it. Clear returns to the clip aim. Undo mark is separate from project undo.

Only Send shares the mark with the selected connector. Image-capable connectors receive one marked JPEG (320 px or smaller on its long edge); text-only connectors receive the frame time, shape and coordinates. The composer describes that fallback. The JPEG goes with the message that carried the mark: the first message, or a steer at any step of a turn. Several marked steers that go out in one step each carry their own JPEG, in order, at most 3 per request; the rest go as their time and coordinates, and the composer shows “Only 3 pictures go at once, so Claude gets the other marks’ positions.” (vector `shared/fixtures/agent-chat/replays/mark-steers.json`). A mark held back by that limit sends its picture when it is steered again; a picture that went out doesn't go twice in one turn. A live Claude Code or Codex session gets a mark steered mid-turn with its next request, as text when it cannot take images. The JPEG never becomes part of the project or thread history. A mark restored from a saved turn (**Ask again** or a reopened project) captures its frame again at Send through the same path. One Core mapping places its source frame on the clip: the edited time through the edit plan, which the picture's label says, and the rendered time after the clip's speed and speed ramps, where the Mac viewer's composition shows that frame (vector `shared/fixtures/agent-chat/mark-speed.json`). Only the viewer takes that picture again, through the same pipeline and look as the first capture, and only when it shows the mark's clip, is paused and shows the After state; the time comes from the composition the viewer has installed. Otherwise Claude gets the mark's time and coordinates and the composer shows “Picture not available, so Claude gets the mark’s position.” A restored mark never reads its recording file directly, so the picture never shows unedited, cropped-away or blurred-away content. **Undo mark** on a restored mark returns to the clip aim.

Timeline effects can take the mark’s optional `region`. Blur holds that source region unless tracking is used. Zoom and punch-in aim toward its visible center. A title uses the closest placement, and B-roll fills the marked area rather than replacing the entire picture. The renderer reapplies the clip’s framing to resolve that source region. The saved motion cue or footage entry keeps the region, so the edit reopens as applied.

A proposal refused by the aim check records no change row. In Propose mode, a checked edit inside the aim appears under **Needs you** with its reason.

**Edit now instead** sends the note text as a new request and points at the corresponding moment on the Full Take clock when the recording is attached. For an unattached recording, the request still names the recording and its source time. The note is removed only when Chat accepts the request.

The live Claude Code session and the step loop check the latest aim before preparing a proposal. If the creator steers during preparation, both check it again before saving. A proposal outside the new aim is refused with the new range in the reason. In a live session, the steer's message still queues as a follow-up; its aim applies to the tools in the current session right away.

A range that covers the whole of an untouched pause can tighten it without the neighboring words. If pacing or an earlier cut has already shortened the pause, in the aimed clip or in the story open while the edit runs, pointing at the remaining silence alone does not authorize changes to the pause; the range needs the words on both sides.

## Editing skills (macOS and Windows)

Type `/` at the start of the composer to list recipes by category. Filter by
name or description; use ↑ and ↓ to move, Return to pick, or Esc to close.
Disabled recipes show why they cannot run. A picked recipe is a removable tag
beside the aim tag. Picking or clearing a recipe leaves the aim in place.
Send the tag on its own or add a message. A shape chip shows its bound recipe
next to the shape and sends the recipe snapshot separately from the chat note.
Other bound suggestion chips keep their labels and send the same kind of recipe
snapshot. Find Clips, Claude mode and Make it postable use `runs` to resolve
their recipes; choosing another recipe does not expand the tools, change
consent, or spend. Without a recipe, the ordinary chat and built-in actions
still work. See [ADR-R57](../adr/R57-taste-lives-in-skills.md).

## Learning line (macOS and Windows, issue #113)

When a finished turn offered a rule, one quiet caption line sits under its
reply: "💡 Learned for music-bed: “Keep music at least 12 dB under my voice.”"
with **Review** and **Decline**. It never blocks, asks nothing and is the same
in Claude mode. **Review** opens Settings → Learnings at that rule. **Decline**
collapses the line to "Declined." with **Undo** for the rest of the session; a
rule declined earlier shows no line. An approved rule reads "Added to <skill>"
with **Review** only. At the chat's 420 px minimum the text wraps to two lines
and then trims, with the whole rule in its tooltip and accessible name, and
**Review** and **Decline** stay visible beside it. VoiceOver and Narrator read "Learned for <skill>: <rule>",
name the actions "Review the rule for <skill>" and "Decline the rule for
<skill>", and announce a new offer when the turn ends. See
[ADR-R57](../adr/R57-taste-lives-in-skills.md#learnings) and the
[skill library spec](skills.md#learnings).

## Paid offers (macOS and Windows)

Chat purchases and automatic paid work in Claude mode and Make it postable hold their approved amounts before sending. All three see the video's remaining cap after subtracting live holds. A standalone Make it postable run also respects the price approved for that click. A rewrite that can make multiple paid requests holds its approved allowance until it returns.

A provider-confirmed charge counts once, even above the hold and even if later decoding, saving, or import fails. This includes each accepted request in an automatic Rewrite, generated music, and successful synchronous illustration responses. Attach an asset only when it is saved; recovery of the same paid request does not charge again. Failure or cancellation releases only the unused hold. Holds exist only in memory while the work runs.

Spend and holds belong to the project that started the work. Switching projects in the editor uses the new project's cap and recorded spend; late receipts still settle against the original project budget.

Rewrite records a bill without marking an offer bought until it has saved an asset. Unfinished work can be retried from the open Rewrite with a fresh approval against the remaining video cap. A phrase with a usable, current paid take is left out of the retry quote, cap hold, and generation. On Windows, changing the voice makes the earlier takes stale: the retry includes those phrases, but the paid audio is kept. If the video cap refuses another attempt, Rewrite shows the refusal inline; nothing new is sent or charged.

## Proposal bar

The Make it postable planner uses prompt version 21 for its story-part join instructions and reply schemas.

On Mac, `check` uses the actual picture track bounds when the recording is available. If the picture ends before the recording does, the report gives the shorter duration that preview and export use.

`propose_timeline` can set `transition`, `transitionSeconds` and `audioOffsetSeconds` on a part after the first. Use a transition only where time or place changes. Leave a plain cut between parts from the same moment, and use J/L audio only to smooth a join. `check` notes when a transition is shortened or falls back to a cut because either side lacks footage.

The bar above the timeline appears for a pending turn. It names the newest turn and shows the selected change and the total. The arrows select and reveal that turn's changes; they stop at the ends. The shortcuts are ⇧⌥J and ⇧⌥K so ⌥K still adds a volume keyframe.

Keep accepts the pending turn; Keep All accepts every pending turn. Undo targets the newest pending turn. If undo would also revert other changes, the bar asks inline before applying it, just as the turn card does.

## Effect cards (macOS and Windows, issue #71)

Keeping or undoing a Look card affects the look only, even when the same proposal first adds other controls such as speed.

Chat shows separate cards for blur, pixelate, overlay text (title and lower third), zoom, emoji and bundled or library sound effects. Each card shows its title, state badge (`Preview`, `Kept`, `Undone`, `Changed`, or `Removed`), source time range, detail line, and per-card actions: **▶ Play**, **Keep**, **Undo**, and **Adjust** (**Done** while open). **▶ Play** switches to the effect's clip scope, uses the clip's edited clock with up to 0.75 seconds of context on either side, and respects the same recording playback hold as Play. **Keep** and **Undo** affect only that card. **Undo all** removes the turn's remaining actionable effects in one undo step without removing its clips or other changes; **Edit › Redo** (inline and via the Edit menu) restores that batch if the project has not changed since. Under any effect turn, **Ask again** reattaches the turn's context and focuses the chat composer; **Done** closes inline Adjust when open.

If an effect or motion cue is edited outside the chat after it was proposed, its card switches to **Changed** (keeping the proposed values visible) and refuses Play, Keep, Undo, Undo all, Adjust and Zoom handoff with “This effect changed outside the chat.” If it is removed outside the chat, its card switches to **Removed** (distinct from **Undone**) with “This effect was removed outside the chat.” Both the UI and Core reducers enforce these stale-card guards so an older card can never overwrite or delete a later manual edit.

**Adjust** opens inline inside the card and each applied edit is one editor undo step:

- **Blur and pixelate.** Shows “Claude chose … · Change Claude’s choice” (switching to “Target: … · Change Claude’s choice” after manual retargeting) and lets the user pick a detected face or a free box. Face alternatives are detected locally on device (`ClipEffectVision` on macOS; `WindowsAskClaudeVision` `FaceDetector` on Windows) without sending image frames. **Follow** switches between “Hold still”, “A face”, and “The moving subject” (Windows follows faces only and notes inline that “The moving subject” holds the box still). On the viewer, the dashed effect box maps through the clip's flip, rotation and export crop (`mapRect`/`unmapRect`) and supports drag-to-move, four corner resize handles, and arrow-key nudge when focused.
- **Timing, text, emoji, sound, zoom.** **Start** and **End** step by 0.1 seconds (sound effects fix End from the sound's duration). Overlay text edits inline with **Apply** and a **Position** picker; emoji exposes a **Size** stepper; sound exposes a bundled sound picker (`Whoosh`, `Pop`, `Ding`). **Edit the zoom in Motion ↗** opens the Motion panel at that cue on macOS and switches to the clip, reveals the viewer, and focuses the zoom cue on the timeline on Windows.

The timeline tool (`propose_timeline`) accepts `blur` with a known normalized source `rect` and resolves exact `whoosh`, `pop` and `ding` `soundEffect` queries to bundled CC0 sounds without searching for an asset; other sound queries keep the existing asset flow. Whole-clip changes and paid offers (voice rewrites, generated music, illustrations, Make it postable) remain inline rows in the turn card and keep their existing review and approval flows.

The standalone Ask Claude panel is retired on both macOS and Windows. Every **✦ Ask Claude** entry (word selection bar/flyout, timeline range/edit bar, clip row **⋯** menu) focuses Agent Chat with the selection, time range or clip attached as context; Chat displays any AI setup, unsupported-connector or read-only gate inline.

## Timeline marks

Proposed edits remain on their normal lanes with a dashed AI-tint outline. Undoing just one change leaves its dashed box labelled “undone” until the turn is kept or undone. VoiceOver announces the change, state, and agent.

## Transcript marks

Pending cuts stay visible as struck words even when Show Cuts is off. Corrected or new words and words in proposed parts have an AI-tint underline. The first word of each marked story part has a numbered pill. Keeping or undoing the turn removes the pending marks without changing the Show Cuts setting.

## Viewer comparison

While a turn is pending, the viewer can switch between Before and Proposed. Before plays a temporary copy with the pending turns reversed, starting at the oldest pending proposal's baseline. Proposed plays the working project. Both use the normal live preview path; switching neither writes the project nor changes its export inputs. Keeping or undoing a turn returns the viewer to Proposed.
