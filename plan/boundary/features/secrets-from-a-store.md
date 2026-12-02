# Secrets from a host command or password manager

## The choice

An agent's part, updated 2 December 2026 (original choice 24 November 2026). A team's credentials
live in 1Password or come from short-lived CLI helpers such as `gh auth token`. A recipe names
`GITHUB_TOKEN`, and each member's Silo should resolve its value on the host with that member's own
access.

The options:

- Build it starting with host command resolution, then optional direct store integrations
  (recommended), as `secret-from-a-store` says. Borrowed from Docker Sandboxes'
  `sbx secret set --command` (`research/2026-12-02-docker-sandboxes-comparison`), one command
  mechanism covers `gh`, `op`, `vault`, `aws` and `gcloud` immediately. It costs spawning a bounded
  host command on resolve or refresh.
- Leave it out. Values are typed into Silo's prompt. It costs a copy per member and per rotation.

Recommended: build it, starting with host command resolution so every CLI secret store works at
once.
