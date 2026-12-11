# Agent chat proposals

An agent change row can store a one-line model `check` reason (at most 140 characters), a `review` state and a positive `version`. The review metadata is optional in the v8 project wire. For older rows, the review state follows the original apply, Keep and Undo decisions, and the version is 1. Review metadata does not change or replace the row's undo patch.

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

A proposal refused by the aim check records no change row. In Propose mode, a checked edit inside the aim appears under **Needs you** with its reason.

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

## Queued and parallel requests (macOS and Windows, issue #112)

The chat composer remains enabled while Claude or Codex is working. Sending adds a queued request bubble with `×` to cancel before it starts; `⌘/Ctrl+Enter` still steers a running turn.

Scheduling follows the request's aim (`shared/fixtures/agent-chat/queue-cases.json`):

- **Different clips run in parallel** (up to 3 concurrent), each with its own turn, its own live harness session or step loop, and its own spend hold.
- **Same-clip requests run FIFO** in the order asked.
- **Whole-project requests** (clip aim with no clip, a `@styleKit` request, a words aim, or a project-wide change) act as barriers: they wait for active or paused turns to finish, and later requests wait behind them.

While concurrent turns are active or paused, each running turn is isolated to its own clip. A proposal that would touch another clip or project-wide state is refused with `Another request is working on Clip N. Ask again after it finishes.` (or `Another request is working on this project. Ask again after it finishes.`) without mutating the project. Rows, checks, versions, and Undo remain per turn (ADR-R55); undoing across overlapping edits uses the existing inline overlap confirmation.

Each running request reserves its quoted spend inside the shared per-video cap (`MakeItBudget` / `AgentSpendBudget`) alongside chat offers and Make it postable. A request whose quote exceeds the remaining cap waits as `Waiting for cap` with the shortfall explained and starts automatically when earlier holds release or the cap increases.

A turn that asks a question pauses only that turn: other clips keep running while same-clip queued requests wait behind the paused turn until answered. A `/skill` (or `@styleKit`) sent while a question is open is always queued as a new request—it never answers or silently stops the open question, even across chained follow-up questions (#99 S2). Claude mode uses the same parallel scheduling and never asks per-run questions.

Parallel chat turns that edit another clip or only update the chat thread skip pausing active-clip playback and skip rebuilding the open clip's preview and transcript layout; resolving Before comparison or editing the active clip still updates the preview normally.

### Queue durability and spend (round 2)

- **Every waiting request is saved.** A request that waits in the queue is saved as a `queued` turn. That includes one sent while another turn runs, one put back to wait for the first spending approval, and steering a turn never delivered. A turn only moves forward (`queued` → `running` → done or stopped). Recording refuses to replace a started turn with an older queued snapshot. If a saved request launches but its CLI can't reach VoxClip's tools, its empty turn is removed.
- **A full chat refuses inline.** When a request would queue but the thread can't save it (200 protected turns or the size limit), the send is refused before anything is queued or sent. The composer shows and announces `This chat is full. Start a new chat or remove queued requests.` Nothing is kept only in memory.
- **Spending approval.** Allow and Decline apply as soon as the creator answers, even while another clip's connector check is still running; a later check keeps the card already shown. Nothing is promoted, and so nothing is held, while approval is pending or the queue waits for Resume. Allow launches the waiting requests. Decline drops the requests whose own check asked. Other waiting requests stay queued with no hold until the creator presses **Resume**.
- **Billing is checked again at launch.** A request queued while a CLI used a seat carries a zero quote. If the CLI uses an API key by the time the request launches, it is re-quoted and holds the new amount before anything is sent; at the cap it waits in the queue. A thread that still needs approval asks first.
- **Cancellation.** A send whose caller already cancelled never queues. On Mac the send checks again after its quote resolves and right before launch, and a parallel submission gets the same cancellation handling as the first. On Windows a preflight cancelled while it waits behind another clip's save is never saved for spending approval. On Windows each send's token stays tied to its own request: cancelling it later removes the request if still queued, or stops that turn. A stop that lands between a request's check and its run means it never starts. After waiting behind another clip's save, a turn checks Stop again before saving its edit.
- **A refused save fails the tool call.** If the project refuses to save a proposal, the step fails with `This change couldn't be saved, so it wasn't made.` and the model receives `ok: false`.
- **Steering a paid turn holds a step quote.** `⌘/Ctrl+Enter` on a running metered turn holds one more reply's quote for that turn first. If the cap can't cover it, the steer is refused inline, for example `Needs $0.06 more — $0.00 left of $0.12 cap. Nothing was sent.`, and nothing is added to the turn.
- **Paid chat output charges the video budget.** When a metered turn finishes, pauses on a question, or is stopped after paid replies, it charges what it used against the video cap shared with other AI jobs (see the budget invariant below). The charge is the reported tokens, priced like card planning (input and cache at 5/4 and output at 10 times the listed input rate), or the quote when usage is unknown. It is rounded up to the cent. The charge is taken from the turn's holds and the rest of them is released. The turn records a `Bought: Chat reply · $0.06` event, the same purchase record a reopened editor sums (`shared/fixtures/agent-chat/chat-charge-cases.json`).

### Budget invariant (round 3)

The video budget always equals the durable charges plus the live holds. A charge is made once, and only for work that was sent. Every hold is released exactly once. Nothing is sent without a hold that covers its quote. Both Cores run the money cases in `shared/fixtures/agent-chat/chat-charge-cases.json` (`sessions`).

- **Pausing settles every hold of the turn.** When a paid turn pauses on a question, it charges what it spent against its first hold and its steer holds as one pool, then releases the rest of each. A paused turn holds nothing, so it never counts the same money as both charged and reserved.
- **An answer funds a new reply.** Answering a paused question re-quotes the reply and takes a fresh hold inside the cap before anything is sent. When the cap can't cover it, the answer is refused inline with the cap reason, for example `Needs $0.06 more — $0.00 left of $0.06 cap. Nothing was sent.`, and the question stays open. An empty or spent hold never counts as funding, and the original quote is never charged again.
- **The unknown-usage fallback charges sent work only.** A steer's quote joins the fallback only when the steer goes out with a request. A steer still waiting when the turn pauses or stops is never charged and its hold is released; after a pause it rides along with the answer's reply.
- **Spend outlives its history rows.** When the 200-row history evicts a turn with purchases, the thread adds that turn's spent total to `evictedSpend`, a decimal string such as `"0.09"`. A terminal save the thread refuses, for example at its size cap, records its charge there as well. `evictedSpend` needs schema v10, the same gate as queued turns. A reopened editor counts surviving bought events plus `evictedSpend` (`shared/fixtures/agent-chat/evicted-spend-cases.json`).
- **A refusal stays with its request.** When a request was accepted but its preflight then can't save it while it waits (the chat is full), the reason appears and is announced on that request's composer line. Another turn's Working status can't hide it and that turn's finish can't overwrite it. The request's text and attachments return to an empty draft.
