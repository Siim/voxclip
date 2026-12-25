# ADR-R61: Agent chat fields older builds refuse need schema v10

Accepted 2026-12-11 · [Issue 111](https://github.com/Siim/voxclip/issues/111)

## Decision

Put every unreleased project field an older reader would refuse into one schema step, v10. From issue 111 that is a turn aimed at a picture mark (`kind: "mark"`, its `shape` and `sourceSeconds`) and a marked `region` on `media.footage[]` or `motionCues[]`. From issue 112 it is also a turn saved with `state: "queued"`: a request waiting in the chat queue. From fix round 1 it is also an Open Context Demo link's `url`, `start`, `end` or `source`. Other unreleased agent-chat fields join the same step, and readers refuse all of them below v10 in one check. It shares one unreleased v10 step with ADR-R60: the writer picks v10 when any v10 field from either is present.

The writer picks the lowest version the content needs: v10 while any v10 field is present, otherwise the version it would have written before. A v10 project whose v10 fields are gone is written at v9 while it holds recording notes (ADR-R59), otherwise at the v8 frame. The version is chosen only when saving: changes in memory, Undo and Redo included, are never checked against the file's current version. Writers look for every v10 field wherever it can appear, including a `shape` or `sourceSeconds` that another producer left on a non-mark aim, so a v10 file opens, saves and reopens as v10 while any of them remains. Readers accept v10 fields only in a v10 file. A reader that predates v10 refuses the file through its existing "made with a newer VoxClip" path.

## Alternatives

Keeping these fields at v8 lets an older v8 reader open the file as damaged, or drop the mark without saying so. A wire-compatible v8 representation would need a second form of the aim that newer builds also have to read.

## Consequences

Saving one marked turn, or a marked zoom, punch-in or B-roll, makes the file v10, so older builds ask to update instead of failing. Removing the last v10 field lowers the next save to v9 when notes remain, otherwise to the v8 frame. Both Cores replay `shared/fixtures/agent-chat/v10-cases.json` against the golden `v10-project.voxclip` and the noncanonical `v10-noncanonical.json`; the project schema checks the same cases and leaves the noncanonical aims outside it.
