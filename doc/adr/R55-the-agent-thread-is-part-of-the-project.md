# ADR-R55: The agent thread is part of the project

Accepted 2026-11-27 · [Issue 34](https://github.com/Siim/voxclip/issues/34)

## Decision

Store one `agentThread` in the `.voxclip` file. Write schema v8 only when a thread exists. A project without chat keeps its previous version, including v7 for spoken companions. A v7 reader refuses v8 before validating its contents.

Store the effects of accepted reducer calls as per-change field patches, with the prior values as the checkpoint. Use stable IDs for array members. Keeping a turn commits no new media edits; its changes are already live. Undo restores just that turn when later edits are disjoint and requires confirmation before rolling back overlapping changes. Paid media stays in its existing asset store when a placement is undone.

Requests on different clips run in parallel (issue 112), so their turns are disjoint by construction. Set-valued fields undo per member: undoing Clip 1's cut keeps Clip 2's cut of a different word (issue 110). A change's Keep, Revise and Undo act on it while other clips' turns run, and wait only for a request whose scope overlaps that change's clips.

## Alternatives

A sidecar would let an older build open the project, but the thread could be lost when a project is moved or saved separately. Two writes could also disagree on whether changes are applied. A session-only thread would lose the checkpoint on restart. Whole-project snapshots would let Undo overwrite unrelated edits and grow with project size rather than change size.

## Consequences

A revision edits the live clip in place and replaces the pending checkpoint using the original undo baseline.
A revision of one change row may touch only that change's items: clips, effects and overlays, motion cues and music by ID, and cut words. It adds no new item except cut words inside the original cut and replacements. The revision's new effects and cues first take the IDs of the change's own effects and cues of the same kind on the same clip, in the change's order, and never an ID of an item outside the change. Items then match by ID, and each new item left stands in, one to one and in order, for an item of the same kind on the same clip that the original change added and the revision drops, such as a swapped music track. Each clip, effect or cue overlaps its own span before or after the change, and a replacement the span of the item it stands in for. Anything else is refused and nothing is saved. The revision is applied to the live project, so edits made while its tool ran stay.
Proposing a rewrite saves a revoice quote with the replacement text and source word IDs; it does not generate audio.
The timeline check compares clip style and platform limits with the speed-adjusted export duration.
Stopping during connector preflight drops that request without creating a turn.

The thread travels and autosaves with the project. Pending changes remain applied on reopen; interrupted running turns are marked stopped. The history is limited to 200 cards and roughly 2 MiB, with pending checkpoints and the newest 30 kept checkpoints taking priority. Manual undo and the card's undo have separate responsibilities. See [editing §14](../spec/editing.md#14-agent-turns).
