# Agent chat activity

The session publishes an in-memory snapshot alongside its existing status. It records when the turn starts, the active harness call (including its clip ID when given), and completed calls in order with their start and end times. A refusal finishes its step without ending the turn. Resuming the same turn keeps its steps; starting another turn clears them. The thought summary is empty; this model does not capture raw connector output.
