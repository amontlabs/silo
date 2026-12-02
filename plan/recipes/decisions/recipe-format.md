# The format of a recipe

## The choice

An agent's part, 22 November 2026. Your recipe for main is five short lines: the system, three
pieces, two packages, the hosts it reaches and the secret GITHUB_TOKEN. Silo started it from your
project's devcontainer and listed the one setting it could not carry over.

The options:

- A short list of Silo's own (recommended). You read a recipe in a minute, and a model writes one
  correctly. Silo starts one from your project's Dockerfile or devcontainer, and lists what it could
  not carry over. It costs a small new format to learn.
- An existing format as it is, such as a devcontainer or a Dockerfile. People and models know it
  already. It costs the exact rebuild, since these files run install scripts, and the same file
  gives different versions on different days. None of them describes a macOS computer.

Recommended: a short list of Silo's own. It keeps what an existing format gives you, a start from
your project's files, without the scripts that make two builds differ.

## Notes

Marked Notes in the design record. See "Against it" in `nix-under-recipes`.

## Borrowed from Docker Sandboxes and `docker/sandbox-kit-spec` (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-02-docker-sandboxes-comparison`. Two
mechanisms from Docker's November 2026 stack fit Silo's recipe layer cleanly:

- **Fail-closed preflight plan (from `sbx env plan` and Sandbox Kit v3 runtime conformance).** In
  `docker/sandbox-kit-spec` v3, a Kit descriptor requests capabilities rather than granting them to
  itself, and a conforming runtime must refuse execution when it cannot satisfy a required
  capability. `sbx env plan` similarly previews hosts, bindings, MCP registrations and ports before
  applying them. Adopting a fail-closed preflight plan aligns recipes with `rule-set-shows-grants`
  and `importing-changes-nothing`.
- **Importing OCI Sandbox Kits (`vnd.docker.sandbox.kit.descriptor`).** Because Sandbox Kit v3 is
  Apache 2.0 (announced for contribution to CNCF) and encodes `network-policy@1/@2`,
  `credential@1`, `resources@1` and `volume@1` in a standard OCI manifest annotation, Silo can
  import Kit descriptors alongside `devcontainer.json`, `Dockerfile` and `Brewfile` without
  depending on Docker's closed `sbx` runtime. Any `host-mount@1` capability is refused or offered
  as a one-time copy-in so `nothing-shared-from-your-device` continues to hold.
