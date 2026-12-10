# ADR-R57: Run Claude Code chat over a project-pinned live harness

Status: accepted for #98. Amends [ADR-R52](R52-project-harness-mcp.md) for the in-app host only. ADR-R56 already identifies the default workspace layout.

## Decision

Start one Claude Code print-mode generation per chat request. The app binds an HTTP listener to `127.0.0.1` on a system-assigned port and generates a new bearer secret. Windows uses a `TcpListener` bound to `IPAddress.Loopback`; it does not reserve a system HTTP URL or require an elevated account. macOS binds `NWListener` to the same loopback address. Both close the listener when the turn ends, stops or fails. No LAN interface, remote endpoint or on-disk project selector is exposed.

The transport accepts JSON-RPC `POST /mcp` and returns JSON (or an empty acknowledgment for notifications). It checks Host, rejects browser Origins, and requires the bearer secret before dispatch. One live connection configuration is passed through a temporary MCP file outside the CLI working directory. VoxClip does not persist the secret, edit Claude settings or attach to a saved CLI session. Paths in MCP config are host-owned, not tool arguments.

Stdio and HTTP share their platform's MCP message handling. The live host supplies only the agent-chat tool definitions and dispatches to the same tools, validation, change recording and undo as the step loop. It pins the session to the open project's identity. It cannot grant permissions, spend, record consent, export, post or change settings. A paid action remains a quote for a creator to approve in VoxClip.

Claude's built-ins and slash commands are disabled, the one VoxClip server is the strict MCP config, and only its named tools are allowed. Safe mode and empty setting sources exclude user customizations; administrator-managed policy remains under the CLI's control. Claude owns sign-in. The connector streams thoughts and the final structured `agent_turn` result. A revision starts fresh with the pending turn summary and changes, not a persisted CLI session. API and local connectors and Codex retain the VoxClip-run step loop for now.
