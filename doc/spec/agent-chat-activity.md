# Agent chat activity

In Claude Code and Codex chat, streamed thoughts and actual MCP tool calls feed the same Working header. Claude Code can show partial thinking and text within a block. Codex shows completed reasoning summaries, not CLI tool announcements. The thought line is short and redacted, and does not show structured replies or worker output. Live tool calls use their existing step keys and clip targets. Stop closes the endpoint and cancels the CLI process tree; work that was already saved stays in the turn.

The session publishes an in-memory snapshot alongside its existing status. It records when the turn starts, the active harness call (including its clip ID when given), and completed calls in order with their start and end times. A refusal finishes its step without ending the turn. Resuming the same turn keeps its steps; starting another turn clears them. If a new send is blocked or stopped before its turn starts, the snapshot reports that status without the previous turn's ID, times, or steps. The thought summary resets for each turn; the snapshot does not retain raw connector output.

Both apps ship [the same label table](../../shared/fixtures/agent-activity/step-labels.json). Its keys match the available chat tools. The session publishes keys, not display strings.

Make it postable and Claude mode share the series planner. Each clip that starts planning gets a worker with its own start and end times. Workers follow the planner through planning, backoff, checking, and completion. The planner captures the worker state at each change, so chat receives checking before done even if both changes occur before the UI catches up. Backoff uses the retry delay the connector already chose. A cancelled series closes any unfinished workers without changing the app's existing cancellation behaviour.

The chat view model resolves the active label, names workers as “Clip N”, and announces each tool step once. It exposes elapsed turn time and whether to show Stop. Its folded summary uses the number of finished calls and their total time in `m:ss` form. Only the existing working line displays the active label; there are no new regions or panels.

Tool step announcements queue behind current speech. Other announcements keep their usual priority.
