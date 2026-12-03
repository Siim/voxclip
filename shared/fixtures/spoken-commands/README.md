# Spoken edit command vectors

[`vectors.json`](vectors.json) uses hand-authored synthetic speech so each command and sentence boundary is explicit. Each case lists source `words` in order, optional `alreadyCut` IDs, and the expected `commandCount` and `cutWordIds`. IDs are opaque and expected cuts are unordered. Do not add real transcript text.

Words start at their zero-based index unless `start` supplies seconds on the source timeline. Each word lasts one second, so gaps explicitly represent pauses.

The contraction cases distinguish repeated grammar (`we’re`, `don’t`) from repeated content (`Don’s lantern`, `Don … lantern`). Changing apostrophe style must not change the cut, and a hyphenated command still matches as before.

A restart-only case includes a marked break before the command because a restart can supply only the right boundary.
