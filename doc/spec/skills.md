# Skill library

[R57](../adr/R57-taste-lives-in-skills.md) defines the recipe format and request snapshot.

- The editor writes `<data dir>/skills/<name>/SKILL.md`. Editing a shipped recipe makes a local override. A new recipe must have a unique name and an unused folder, regardless of the header in that folder. An invalid header or inheritance chain cannot be saved.
- The editor checks resolved paths before writing. Aliases, symbolic links and junctions cannot redirect writes into shipped skills or outside the creator's skills folder.
- Saving archives the previous text in `versions/<n>.md` beside the creator's recipe. Keep the 20 newest archives. Restoring saves the archived text as the new current recipe. Reset archives the override, removes it, and reopens the shipped text. Reset is available even after the first archived version rotates out.
- `skills/preferences.json` holds preferences by header name, according to `shared/schemas/skill-preferences.schema.json`. Absent preferences mean on and not starred. Turning a skill off removes it from `/` and prevents it from being used by suggestions. Stars sort ahead of the other `/` results. A skill explicitly bound to an action can fall back to the shipped recipe with “Using the shipped [name]; yours is off”. Binding actions is separate from the editor.
- **Save as skill** uses the finished turn's connector and model once, with no tools. The request quotes its message, result and change labels as JSON evidence, not instructions. An API-key connector needs a priced confirmation within the video's cap. A valid reply opens as an unsaved recipe; an invalid reply shows an inline reason. Nothing in the source turn changes.
- Claude Code with an API key receives the approved amount as its print-mode budget. If that option isn't supported, the draft is not sent. Save as skill is unavailable with a Codex API key because VoxClip can't set a budget on that request. CLI plan sign-ins and local connectors don't need a quote.
