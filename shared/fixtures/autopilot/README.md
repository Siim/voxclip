# Autopilot vectors

- `plan-frames-cases.json`, `plan-parts-cases.json`, `plan-tone-cases.json`, `plan-v2-cases.json` and `plan-validation-cases.json`: refreshed the prompt digest for v23, which combines saved recording notes with taste moved to skills; expected edits did not change.
- `../skills/request.json`: checks the new request-only taste block and the creator’s chosen discovery recipe without a provider call.
- `../skills/request.json` (`existingStretch`): a pre-existing stretch suggestion skips discovery but still includes the chosen Claude mode recipe in its planner request.
- `../skills/request.json` (`shapeGuidance`): fixed stretch and showreel plans get the same hook and payoff guidance as story clips, from their skills rather than the prompt.
- `../skills/request.json` (`recipeBudget`): a recipe at one quarter of the model's context is sent whole; one byte over this boundary replaces the recipe with the shipped one and reports the fallback.
