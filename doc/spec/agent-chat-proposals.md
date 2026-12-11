# Agent chat proposals

An agent change row can store a one-line model `check` reason (at most 140 characters), a `review` state and a positive `version`. The review metadata is optional in the v8 project wire and is omitted when absent. For older rows, the review state follows the original apply, Keep and Undo decisions, and the version is 1. Review metadata does not change or replace the row's undo patch.

In agent chat, `propose_timeline` accepts `check` on parts, new clips, word cuts, pause cuts, effects (including text overlays), and music. A part arrangement applies as one edit, but each changed part with a check has its own review row. Unchecked parts stay together in the arrangement row and do not inherit another part's reason. Only the edit that produced a patch inherits its reason. In Claude mode a reason remains attached for later review and does not hold up the run.

A checked replacement keeps the prior part in the arrangement checkpoint only when it has the same surviving neighbors in playback order, counting the start and end as boundaries. Undo restores that prior part. Otherwise the checked part is new, and undo removes it without bringing back another part. Replacements that share the same neighbors must keep their prior parts in the old order; if they do not, the arrangement stays together for review. An unchanged part makes no review row. If the parts cannot be split into valid arrangements, the arrangement stays together for review.

A new story's check belongs to its creation row, even when all its parts have checks. In that case the creation checkpoint holds the story's enclosing range; the part rows record the arrangement. A new stretch and its only part are the same change, so only one of them can carry a check.

The v3 chat prompt sends kinds of judgment rather than a quota. Less flags likely mistakes; Balanced also flags taste calls on story and openings; More also flags removals of a sentence or more. Claude mode always uses Less and answers its own questions.

The live Claude Code session and the step loop use the same review guidance and record proposals in the same change rows.

Keeping safe changes is one edit to the thread. It keeps only applied changes without a check, never the rows waiting for a judgment. A creator can keep or undo a flagged row on its own. Undoing a pending turn preserves independently kept rows in that turn, and is unavailable if an overlapping edit cannot be separated from those rows. Overlapping edits in later turns, even kept ones, are listed in the inline Undo confirmation.

Keeping a row that adds a clip also keeps that clip in the editor. Its pending badge clears while the turn's other review rows remain open.

An inline Undo confirmation applies only to the changes it showed. If that undo plan has changed, the creator reviews it again before any edits are taken back.

Each proposal in a chat reply checks for edits made outside the reply before it applies. Once the editor saves a proposal, the next proposal compares against that saved project, including any cut edges seated during the save.

A proposal that revises a pending turn increments the replacement row's version. A checked range is compared with the checkpoint the replacement undoes to, even if the range has not changed since the pending turn. A story part's check also applies when it changes order relative to surviving parts, even if the part itself is unchanged. If the revised edit carries a check, the replacement waits for review in Propose mode and keeps the reason for later in Claude mode.

Opening a speech-change row seeks to its cut, correction or pause on the current timeline and reveals the affected words in the transcript. A cut on the Edited axis seeks to the join, not the clip's start or the current playhead.

A Changes row shows the edited time of its affected speech or timed timeline item, including zoom and overlay effects. If a row affects speech in multiple story parts, it starts at the earliest affected point in playback order, not source order. A row without a time anchor shows “All”.

VoiceOver and Narrator read the row's time, change label, review state, distinct end marker and check reason. When the marker repeats the state, they read it only once.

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
Send the tag on its own or add a message. Bound suggestion chips keep their
labels and send the same kind of recipe snapshot. Without a recipe, the ordinary
chat and built-in actions still work. See [ADR-R57](../adr/R57-taste-lives-in-skills.md).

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
