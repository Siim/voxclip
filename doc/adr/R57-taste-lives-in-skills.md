# ADR-R57: Taste lives in skills

VoxClip can send a short editing recipe with a chat message. Put the recipe in
Markdown where a creator can replace it. Keep tool contracts, validation,
spending, consent and timeline rules in code. A skill cannot grant permissions
or change the connector. `runs` binds a recipe to one or more built-in actions.

A library contains folders with `SKILL.md` files. VoxClip reads shipped files
from `shared/skills` and then overlays `<data dir>/skills` by header name.
Both release packages include `shared/skills`.
Names are lowercase letters and digits separated by hyphens. Headers use
`---` delimiters and accept unquoted single-line `name`, `description`,
`category`, `extends` and `runs`. Separate each key and value with a colon
followed by a space or tab; only `description` accepts an indented `|`
or `>` block. No YAML aliases, anchors or tags. Category is one of Clips,
Story and pacing, Sound, Picture and captions, or Posting.

`runs` is a comma-separated list from `shared/fixtures/skills/bindings.json`.
Both Cores reject unknown actions. A valid creator override of a shipped skill
replaces that skill's text everywhere and binds only the actions its own `runs`
declares; the shipped copy of that name no longer runs anything. Actions dropped
by a valid override run with no recipe from that name and no fallback notice.
A built-in action prefers a matching creator choice, then an enabled, valid
creator recipe bound to it (first by name), then its default binding. A choice
that is on and valid but no longer binds the action has moved and is ignored
without a notice. Fallback with an inline notice happens only when a choice or
override is off, invalid, deleted, or too long for the model; the notice names
the text that went out (the shipped recipe, or the creator's own override of the
default). Requests carry
each skill name once with its effective text. A recipe without `runs` still works
from chat. The planner includes the relevant shape and look recipes and includes
the B-roll recipe only when there is companion footage to choose from.

Resolve the comma-separated bases in order, then append the selected recipe.
Separate the bodies with a Markdown horizontal rule. An invalid header,
missing base or cycle gives the list a disabled row with a reason. A creator's
override of a base also applies to every recipe that extends it while it is on and
valid; otherwise the child inherits the shipped base, and a child of an off
creator-only base is unavailable.
Escape closes the picker without changing the draft. Send can then send the
slash-prefixed message as written.

The saved chat request includes its resolved name and text, not a local path,
so editing a library file does not change a request that already ran. An unsent
draft keeps only the picked skill's name and reads its effective text at send, so
a Save or Restore in Settings reaches it; a skill that became unavailable leaves
the draft. Prompt
version 2 sends the snapshot as taste, not as instructions to change the tools.

Claude mode sends its bound recipe as taste on planner requests even when existing clip suggestions let it skip discovery.
The shipped story, showreel and single-stretch skills each give the same guidance on the opening hook and complete payoff.
If the existing token estimate puts a bound creator recipe over one quarter of the selected model's context window, use the shipped recipe instead and say so inline. Never truncate the creator's recipe.
The picker lists Default and the available creator recipes. A saved override that becomes unavailable falls back with a notice even if it had the same name as a shipped recipe. Report each binding's fallback on its own inline line.
Sending a skill while a clarification is open starts a new saved turn instead
of answering the old question. Any edits from the earlier turn remain reviewable.

Settings edits the creator library, never the shipped files. See the [skill
library spec](../spec/skills.md) for preferences, history, and fallback rules.
The resolved-path check stops accidental links and junctions; VoxClip runs with
the creator's rights, so a process that can swap folders between the check and
the write can already write there directly.
