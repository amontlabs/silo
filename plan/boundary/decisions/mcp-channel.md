# Reaching MCP servers through the boundary

## The choice

An agent's part, 2 December 2026, from `research/2026-12-02-docker-sandboxes-comparison`. An agent
in `main` uses Model Context Protocol (MCP) servers for Linear, Slack and a staging Postgres
database. If those local stdio MCP servers run inside `main`, their tokens or database credentials
must live inside `main` or pass through arbitrary non-HTTP protocols, and the agent with `sudo` can
inspect or bypass any in-guest MCP wrapper.

Borrowed from Docker Sandboxes (`sbx mcp add`, `sbx mcp auth` and per-tool `@requireApproval`
gates), where an outside MCP gateway holds MCP server credentials on the host and mediates tool
calls across the sandbox edge. Silo already parses remote HTTP MCP calls in
`operation-of-a-request`, and imports existing MCP settings in `first-run-offers-to-bring-in`, but
had no dedicated boundary channel for hosting or mediating MCP servers outside the computer.

The options:

- A boundary MCP channel (recommended). MCP servers that hold secrets or talk to external or host
  services run outside `main` (in their own isolated extension computer by default, per
  `extension-code-in-its-own-computer`, or as a user-approved host service where needed). Inside
  `main`, agent programs connect to a local MCP endpoint served by the boundary over vsock. Secrets
  never enter `main`, every tool call and reply metadata are recorded as facts outside `main`, and
  Silo's rules, precautions and held asks govern individual servers and tools before execution. It
  adds a ninth entry to `channel-list` and a new protocol bridge at the boundary.
- Keep MCP servers inside `main`. Remote HTTP MCP servers continue to rely on placeholder swaps
  and `operation-of-a-request`. Local stdio MCP servers either hold raw credentials inside `main`
  (breaking `secret-values-v2`) or cannot be used without exposing secrets.
- Ban local MCP servers altogether. It costs real workflows that depend on local stdio MCP servers
  for databases, issue trackers and internal tools.

Recommended: a boundary MCP channel.

## Bad paths to design before building

- **Untrusted tool outputs:** an MCP reply can carry prompt-injection text back into `main`, and
  can accidentally echo a credential; the boundary scrubs configured secret values from MCP replies
  before forwarding them into the computer, the same way HTTP responses are scrubbed.
- **Third-party MCP server code:** running an unreviewed npm or Python MCP server directly on the
  Mac would break host isolation; running third-party MCP servers inside isolated extension
  computers with only their declared hosts and secrets keeps the Mac out of reach.
- **Crashes, timeouts and schema changes:** if an MCP server crashes, hangs or changes its advertised
  tool list (tool-definition poisoning), the boundary fails the waiting call cleanly, records the
  change as a fact, and holds calls to newly added or modified tool definitions until approved.
