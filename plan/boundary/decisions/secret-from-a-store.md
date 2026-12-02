# A secret from a host command or the team's secret store

## The choice

An agent's part, updated 2 December 2026 (original choice 24 November 2026). A team keeps its GitHub
token and staging credentials in 1Password, or issues short-lived tokens through CLIs such as
`gh auth token`, `op read`, `aws` or `gcloud`. Today each member would copy each value into Silo's
prompt and copy it again after each rotation.

How the vendors do it in 2026. Docker Sandboxes (`sbx secret set github --command 'gh auth token'`,
documented in `research/2026-12-02-docker-sandboxes-comparison`) resolves a secret on the host by
running a user-configured local command, covering every CLI credential helper and password manager
CLI through one general mechanism. Separately, 1Password's OpenShell, Infisical's Agent Vault and
TRM Labs' Vault broker resolve store references on the host and keep placeholders inside the agent's
environment, matching Silo's placeholders (`secret-placeholder-v2`).

The options:

- Host command resolution first, with direct store references alongside it (recommended). You can
  bind a secret to a local host command (`gh auth token`, `op read op://Engineering/github-bot/token`,
  `gcloud auth print-access-token`) or a store reference. The engine runs the command on the host
  when a request uses the secret, under a timeout, keeps stdout in memory only, and swaps the value
  at the boundary. Because one command mechanism serves every password manager and CLI token helper,
  it fits `mechanism-not-use` without waiting for four bespoke vendor SDK integrations. Bad paths:
  the command is configured strictly by you on the host (never read from a repository, recipe or
  guest), standard error is never treated as a secret value, a non-zero exit or timeout refuses the
  outbound request and writes the refusal to the record, and the resolved bytes are never written to
  disk or the record. It costs spawning a host process when a secret is resolved or refreshed.
- Bespoke integrations per secret store only (the 24 November option). The secret holds
  `op://Engineering/github-bot/token` and the engine maintains one client per store (1Password,
  Vault, Doppler, Infisical). It costs four vendor integrations before covering CLIs such as
  `gh auth token` or `pass`.
- Values copied into Silo. It costs a copy per member and per rotation, and a revoked value that
  still works in Silo until someone notices.
- Values put in the computer with the store's own tool (`op run`). It breaks the property that a
  secret's value never enters a computer (`secret-values-v2`).

Recommended: host command resolution first (borrowed from Docker Sandboxes'
`sbx secret set --command`), with direct store references optional on top. Caching TTL, refresh on
401, and how the engine signs in to a store on a host nobody sits at are details settled when it is
built.
