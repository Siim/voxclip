# Agent chat proposals on macOS

Each proposal in a chat reply checks for edits made outside the reply before it applies. Once the editor saves a proposal, the next proposal compares against that saved project, including any cut edges seated during the save.

## Paid offers (macOS and Windows)

Chat purchases and automatic paid work in Claude mode and Make it postable hold their approved amounts before sending. All three see the video's remaining cap after subtracting live holds. A standalone Make it postable run also respects the price approved for that click. A rewrite that can make multiple paid requests holds its approved allowance until it returns.

A provider-confirmed charge counts once, even above the hold and even if later decoding, saving, or import fails. This includes each accepted request in an automatic Rewrite, generated music, and successful synchronous illustration responses. Attach an asset only when it is saved; recovery of the same paid request does not charge again. Failure or cancellation releases only the unused hold. Holds exist only in memory while the work runs.

Spend and holds belong to the project that started the work. Switching projects in the editor uses the new project's cap and recorded spend; late receipts still settle against the original project budget.

Rewrite records a bill without marking an offer bought until it has saved an asset. Unfinished work can be retried from the open Rewrite with a fresh approval against the remaining video cap. A phrase with a usable, current paid take is left out of the retry quote, cap hold, and generation. On Windows, changing the voice makes the earlier takes stale: the retry includes those phrases, but the paid audio is kept. If the video cap refuses another attempt, Rewrite shows the refusal inline; nothing new is sent or charged.

## Proposal bar

The bar above the timeline appears for a pending turn. It names the newest turn and shows the selected change and the total. The arrows select and reveal that turn's changes; they stop at the ends. The shortcuts are ⇧⌥J and ⇧⌥K so ⌥K still adds a volume keyframe.

Keep accepts the pending turn; Keep All accepts every pending turn. Undo targets the newest pending turn. If undo would also revert other changes, the bar asks inline before applying it, just as the turn card does.

## Effect cards (macOS, issue #71 phase A)

Chat shows separate cards for blur, overlay text, zoom, emoji and sound. Play uses the clip's edited clock and adds up to 0.75 seconds on either side. Keep and Undo affect only that card. Undo all removes the turn's remaining effects in one edit, without removing its clips or other changes. Edit › Redo restores that effect batch if the project has not changed since.

Adjust opens inside the card. Blur can use a detected face or a free box; face alternatives are detected on the Mac and image frames are not sent for that step. Drag the box or a corner, or use the arrow keys while the box has focus. Start and End step by 0.1 seconds. Text uses Apply and a placement picker, emoji has a size control, and the sound picker uses the bundled sounds, whose durations set End. Zoom opens the existing Motion panel at its cue. Each applied adjustment is one editor undo step. The separate Ask Claude panel remains available in this phase.

The timeline tool accepts a blur with a known normalized source box. It uses bundled sounds for exact `whoosh`, `pop` and `ding` queries without searching for an asset. Other sound queries keep the existing asset flow.

## Timeline marks

Proposed edits remain on their normal lanes with a dashed AI-tint outline. Undoing just one change leaves its dashed box labelled “undone” until the turn is kept or undone. VoiceOver announces the change, state, and agent.

## Transcript marks

Pending cuts stay visible as struck words even when Show Cuts is off. Corrected or new words and words in proposed parts have an AI-tint underline. The first word of each marked story part has a numbered pill. Keeping or undoing the turn removes the pending marks without changing the Show Cuts setting.

## Viewer comparison

While a turn is pending, the viewer can switch between Before and Proposed. Before plays a temporary copy with the pending turns reversed, starting at the oldest pending proposal's baseline. Proposed plays the working project. Both use the normal live preview path; switching neither writes the project nor changes its export inputs. Keeping or undoing a turn returns the viewer to Proposed.
