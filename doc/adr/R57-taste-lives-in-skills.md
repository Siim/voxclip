# ADR-R57: Taste lives in skills

VoxClip can send a short editing recipe with a chat message. Put the recipe in
Markdown where a creator can replace it. Keep tool contracts, validation,
spending, consent and timeline rules in code. A skill cannot grant permissions
or change the connector. `runs` is metadata; it does not bind built-in actions
yet.

A library contains folders with `SKILL.md` files. VoxClip reads shipped files
from `shared/skills` and then overlays `<data dir>/skills` by header name.
Both release packages include `shared/skills`.
Names are lowercase letters and digits separated by hyphens. Headers use
`---` delimiters and accept unquoted single-line `name`, `description`,
`category`, `extends` and `runs`. Separate each key and value with a colon
followed by a space or tab; only `description` accepts an indented `|`
or `>` block. No YAML aliases, anchors or tags. Category is one of Clips,
Story and pacing, Sound, Picture and captions, or Posting.

Resolve the comma-separated bases in order, then append the selected recipe.
Separate the bodies with a Markdown horizontal rule. An invalid header,
missing base or cycle gives the list a disabled row with a reason. A creator's
override of a base also applies to every recipe that extends it.
Escape closes the picker without changing the draft. Send can then send the
slash-prefixed message as written.

The saved chat request includes its resolved name and text, not a local path,
so editing a library file does not change a request that already ran. Prompt
version 2 sends the snapshot as taste, not as instructions to change the tools.
Since agent-chat prompt version 10, the recipe travels only as JSON data under
`skill` in the CURRENT USER MESSAGE AND CONTEXT (data) block, as the style kit
does, never as prompt prose. That holds for `/`, a suggestion binding and a
recipe with approved learnings alike.
Sending a skill while a clarification is open starts a new saved turn instead
of answering the old question. Any edits from the earlier turn remain reviewable.

Settings edits the creator library, never the shipped files. See the [skill
library spec](../spec/skills.md) for preferences, history, and fallback rules.
The resolved-path check stops accidental links and junctions; VoxClip runs with
the creator's rights, so a process that can swap folders between the check and
the write can already write there directly.

## Learnings

Claude may end a finished agent turn with one `learn` offer: a rule of at most
200 characters for one existing skill, with up to five pieces of evidence (the
creator's words in a turn, or a change they kept or undid). It offers one only
for a standing preference the creator stated, or the same kind of change undone
at least twice. Each request carries the skill names and the project's last 20
Keep and Undo decisions as data; VoxClip infers no rules itself. Both Cores
validate the offer and drop an invalid one without failing the turn.

Offers live in the creator's library, `<data dir>/learnings.json`, never in a
project, and are sent nowhere. Approve sends the rule and the current recipe to
the connector that offered it, once, and saves the quoted replacements through
the skill editor, so every learned rule is a version the creator can restore or
reset. See the [skill library spec](../spec/skills.md#learnings).

An approval binds one request to the rule, the skill and a hash of the recipe
it quotes, and its reply is saved only into that recipe. Neither the CLI
connectors nor the APIs make a request idempotent, so VoxClip never resends
one silently: a request cut off after it went out shows as Interrupted, and the
creator retries it with a fresh, priced click. A pending mark with a hash of
the text being saved lets recovery finish an approval cut off after the skill
was written, without guessing from history. A row with a mark changes only
after recovery has compared it with a readable skill, so it stays read-only while
Skills or learnings.json are unavailable. Stores on one library take turns
through a lock in the process, every write reads the file and checks its row
(there is no bulk save), and separate processes writing the same file are out
of scope, as with the rest of the same-user data directory. A paid request is
recorded as a purchase on the offering turn when it is sent, so the video's cap
still counts it after a restart.
