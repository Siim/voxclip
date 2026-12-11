# Skill vectors

- `bindings.json`: a deleted or otherwise unavailable selection still reports a fallback when a shipped recipe has the same name.
- `bindings.json`: an invalid `looks` override falls back and its planner notice appears alongside the separate discovery fallback.
- `bindings.json`: a valid override that drops an action from its `runs` leaves that action with no recipe from that name and no fallback notice.
- `bindings.json`: an override or preferred recipe turned off in preferences falls back to the shipped skill with one notice.
- `editor.json`: updated `runs` actions from placeholder names to valid `bindings.json` actions (`Claude mode` and `Find clips`), aligned fallback notice copy with `bindings.json`, and updated the unbound-override test expectation so a valid override without `runs:` drops the shipped binding instead of inheriting it.
- `request.json`: the chosen Claude mode recipe appears exactly once in the initial stretch plan and a clip-scoped follow-up. The Mac app also replays Change on that proposal with the same vector.
- `request.json`: `movedOverride` tests a valid creator override named `showreel` bound only to `Claude mode`, with an existing showreel suggestion, across discovery, planning and Mac Change.
- `bindings.json`: with the shipped default still on, a valid creator recipe that binds the action (`Showreel shape`, `Find clips`) runs ahead of it; among several creator recipes the first by name wins.
- `bindings.json` and `request.json` (`movedBack`): an enabled, valid chosen recipe that no longer declares the action (moved to `Showreel shape`) runs the action as if nothing were chosen, with no notice; only an off, invalid or deleted choice reports a fallback.
- `bindings.json` (`notice`) and `request.json` (`recipeBudgetOverride`): when an unavailable or too-long choice falls back to the creator's own override of the default, the notice names that recipe ("your default-recipe", "your story-clip") instead of claiming shipped text.
- `bindings.json` (`Make it postable` cases) and `request.json` (`inheritedOff`): `extends` reads effective entries. An off or invalid override of a base is replaced by the shipped base; an off creator-only base makes the child unavailable. Off or invalid creator text is never sent, even inherited.
