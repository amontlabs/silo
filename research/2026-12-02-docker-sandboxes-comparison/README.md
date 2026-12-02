# Docker Sandboxes and the November 2026 shift

An agent's technical comparison, 2 December 2026. This report records what Docker announced and documented for Docker Sandboxes (`sbx`), Docker Cloud Sandboxes, Docker AI Governance and the Docker Sandbox Kit Specification (`docker/sandbox-kit-spec`), how those mechanisms compare with Silo's plan, which concrete mechanisms are worth borrowing, and what should not be borrowed.

## What was found

On 19 November 2026 Docker published *"Meet the New Docker: Built to Run on Trust"*, shifting its runtime pitch around the premise that containers isolate static workloads while autonomous coding agents are untrusted actors that need hardware-virtualized microVMs and enforcement outside the VM. Docker Cloud Sandboxes launched earlier, on 24 September 2026.

### Mechanisms in Docker's stack

| Area | What Docker Sandboxes (`sbx`) and `docker/sandbox-kit-spec` do |
| --- | --- |
| **Runtime and distribution** | Standalone `sbx` CLI and `sbx tui` managing a local `sandboxd` daemon, without requiring Docker Desktop. Core runtime binaries and `sbx` are closed-source and require a Docker account sign-in even for local runs. Linux microVM guests only (dedicated kernel and private Docker Engine inside each VM); no macOS guests. |
| **Workspaces and Git** | Direct mode mounts the host project folder via `virtio-fs`. Clone mode (`sbx run --clone`) mounts the host repository read-only at `/run/sandbox/source`, runs the agent in an isolated clone inside the microVM, and exposes a local host Git remote (`git fetch sandbox-<name>`) so commits come back to the Mac without pushing to a remote host. Mountless persistent workspaces and named volumes (`sbx volume`) also exist. |
| **Host-side boundary and network rules** | Outbound traffic routes through a host forward proxy (`gateway.docker.internal:3128`) with deny-by-default allowlists. Locally (not on cloud sandboxes), `sbx policy allow network <host> --method ... --path ... --query ...` enforces Layer-7 HTTP method, path and query rules. Unapproved destinations pause and enter a pending approval queue (`sbx policy approval ls`, `inspect`, `respond`). |
| **Secrets** | Placeholder values sit inside the microVM while the host proxy swaps real credentials into outbound headers. `sbx secret set <name> --command '<cmd>'` resolves a secret by running a local command (for example `gh auth token`). The `credential@1` capability in `docker/sandbox-kit-spec` specifies intercepting OAuth token endpoints at the boundary and serving sentinel tokens with host-side refresh. SSH agent forwarding from the Mac is enabled by default with no per-host policy (already noted in `research/2026-11-24-secrets-not-sent-as-is`). |
| **MCP gateway** | `sbx mcp` (`add`, `ls`, `auth`) manages Model Context Protocol servers outside the sandbox, keeping MCP tokens off the guest and supporting per-tool approval gates (`@requireApproval`). |
| **SSH and editor wiring** | `sbx setup` detects host configuration and keys. `sbx setup ssh` writes host SSH entries (`<name>.sbx`) so VS Code, Cursor and desktop apps attach without manual config, and `--auto-create` wires desktop app profiles on macOS and Windows. |
| **Declarative plans and Sandbox Kits** | `sbx env plan` / `sbx env run` (`sbxenv.yaml`) previews requested hosts, bindings, MCP registrations and ports for approval before launch. `docker/sandbox-kit-spec` v3 (Apache 2.0, announced for contribution to CNCF) packages a `workload` root filesystem plus `mixin` overlays and typed capability requests (`network-policy@1/@2`, `credential@1`, `volume@1`, `host-mount@1`, `resources@1`) in standard OCI images via the manifest annotation `vnd.docker.sandbox.kit.descriptor`. Descriptors request authority rather than self-granting it; a conforming runtime must refuse to start if it cannot satisfy a required capability. The repository includes `kit-tck runtime`, a conformance test suite for independent third-party runtimes. |
| **Remote execution and snapshots** | `sbx move` transfers a sandbox between a laptop and Docker Cloud Sandboxes (`sbx --cloud run`, `sbx schedule`). `sbx template save` and the cloud SDK (`sandbox.snapshot()`) support `--capture-mode disk` and `--capture-mode all` (memory plus disk in cloud). |
| **Audit logs and receipts** | `sbx policy log` and Docker AI Governance write structured JSONL metadata records (policy allow/deny/hold decisions and lifecycle events). Docker's documentation explicitly states that these audit logs never record prompt content, agent output or tool parameter values. Session-level receipts (for example the Chainloop `sbx-kit-claude` mixin) run `chainloop trace` inside the sandbox, where an agent with full access can reach it; Chainloop also notes that Docker's HTTP/1.1 TLS-terminating host proxy does not pass its HTTP/2 gRPC uploads. |

### Observed failure modes in Docker's design

- **`virtio-fs` host escape (CVE-2026-77179, CVSS 9.4):** A symlink fallback bug in Docker Sandboxes' macOS `virtio-fs` host server allowed a guest to read and write arbitrary files outside the mounted workspace on the Mac host (patched in `sbx` 0.42.0). Docker's own troubleshooting documentation also notes slow `git status` and directory scans over shared workspaces.
- **DNS egress bypass (CVE-2026-12039):** Prior to `sbx` 0.33.0, the embedded DNS server forwarded arbitrary queries to the host resolver outside the HTTP/S egress allowlist (already confirmed in `research/2026-11-24-record-and-spend`).
- **One VM per sandbox:** Spawning a dedicated VM per task or agent session multiplies idle RAM cost on a Mac (noted in Hacker News launch threads in `research/2026-11-24-real-pains/evidence/5-isolation.md`).
- **Default SSH agent forwarding:** Forwarding the host SSH agent socket with no per-host or session-bind policy lets a compromised guest request signatures for any host the key can access (`research/2026-11-25-credential-brokering`).

## Where Silo differs structurally

1. **Untamperable outside record of model calls and disk diffs.** Docker's audit logs omit prompts, outputs and tool calls by design, and receipt tools like Chainloop run inside the guest. Silo sits outside the network and virtual disk edges, reads model traffic and disk changes between automatic APFS copy-on-write checkpoints, separates facts from unverified reports and classifier opinions, and produces unopinionated receipts.
2. **Deterministic core and isolated outside extensions.** Silo's engine holds mechanisms only (`mechanism-not-use`), runs extensions in isolated peer computers over the record, and restricts reports and opinions to protective precautions that never grant access or destroy data (`less-sure-less-power`).
3. **Peer macOS and Linux computers with zero host folder sharing.** Silo keeps each computer on its own virtual disk (`nothing-shared-from-your-device`) with automatic whole-disk checkpoints and forks, and supports macOS guests alongside Linux.
4. **Open-source, local-first engine with no account gate.** Silo's Zig engine, Swift Mac app and `silo` CLI are MIT-licensed and require no login to run locally.

## Mechanisms to borrow vs. leave out

### Worth borrowing from Docker Sandboxes

1. **Command-backed host secret resolution** (from `sbx secret set <name> --command '...'`): one general host mechanism covers `gh auth token`, `op read`, `aws`, `gcloud`, `pass` and Vault CLIs without maintaining bespoke integrations for each store first.
2. **Local host Git remote for pulling commits out of a computer or fork** (from `sbx run --clone`'s `git fetch sandbox-<name>`): lets commits return to a repository on the Mac over Silo's SSH channel without pushing unfinished branches to a remote host and without mounting a host folder via `virtio-fs`.
3. **Outside MCP channel / gateway** (from `sbx mcp` and `@requireApproval`): keeps local or remote MCP server credentials off `main`, records every MCP tool call as a fact outside the computer, and applies Silo's rules, holds and precautions to MCP calls.
4. **Fail-closed capability preflight and `docker/sandbox-kit-spec` import** (from `sbx env plan` and Sandbox Kit v3 `vnd.docker.sandbox.kit.descriptor`): show every host, secret, channel and resource a recipe or imported Kit requests before creating or starting a computer, refuse to start if a required capability cannot be fulfilled, and allow importing OCI Sandbox Kits alongside `devcontainer.json`, `Dockerfile` and `Brewfile` (refusing or converting `host-mount@1` to a one-time copy-in).
5. **Staging REST HTTP method, path and query rules ahead of full API operation parsers** (from `sbx policy allow network --method --path --query` and `network-policy@2`): delivers immediate per-endpoint filtering right after MVP while keeping `operation-of-a-request`'s deeper GraphQL, AWS, Git, MCP and SQL parsers intact.
6. **Zero-prompt named SSH entries for editors and desktop apps** (confirmed by `sbx setup ssh` / `<name>.sbx`), while keeping Silo's `ForwardAgent no` default.

### Not worth borrowing, and why Silo does not sit on top of `sbx`

- **Do not sit on top of Docker Sandboxes (`sbx`).** `sbx` is closed-source, Linux-only and requires a Docker login. Its daemon (`sandboxd`) owns the hypervisor, virtual disk and egress proxy and does not expose block write hooks, APFS copy-on-write checkpoints, synchronous VM pause/resume, TLS interception hooks for reading model calls and denying individual tool calls, or a device-tree report ring. Wrapping `sbx` would force Silo either inside the guest (breaking `one-position`) or into a thin launcher over a closed CLI.
- **Keep compatibility at the open spec layer instead.** `docker/sandbox-kit-spec` v3 is Apache 2.0 and provides `kit-tck runtime` for independent runtimes. Post-MVP, Silo can import Kit descriptors and optionally implement a `kit-tck` adapter without depending on `sbx`.
- **Do not adopt `virtio-fs` host folder mounts, one-VM-per-session defaults, metadata-only logs or mandatory local logins.**

## What this changes in the plan

| Entry id | Change |
| --- | --- |
| `one-sentence` | Sync proposed answer with the current home page wording in `website/index.html` (`Computers for agents, built on deterministic primitives...`), replacing the obsolete November 28 draft. |
| `what-to-say` | Update proposed five-sentence explanation to match the deterministic outside primitives framing (`website/index.html`, `README.md`, `plan/PRODUCT.md`). |
| `presenting-it` | Align presentation notes with the current home page and README thesis instead of warning against the phrase "computers for agents". |
| `objections` | Update the "Sandbox products already exist." answer to reflect Docker Sandboxes' current boundary, secret and snapshot features and state the actual structural difference (outside record of model calls and disk diffs, macOS guests, open source without login). |
| `secret-from-a-store` and `secrets-from-a-store` | Lead with a host command resolver (from `sbx secret set --command`) as the general mechanism (`mechanism-not-use`), with direct secret-store references alongside it. |
| `what-a-fork-is-given` | Add a local host Git fetch remote over Silo's SSH channel (from `sbx run --clone`'s local Git remote workflow, without `virtio-fs` mounts). |
| `mcp-channel` (new) and `channel-list` | Propose a boundary-mediated outside MCP channel (from `sbx mcp`), keeping MCP credentials off `main` and recording every MCP tool call as a fact. |
| `recipe-format` and `nix-under-recipes` | Add `docker/sandbox-kit-spec` OCI Kits as an importable source alongside `devcontainer.json`, `Dockerfile` and `Brewfile`, add fail-closed capability preflight (from `sbx env plan` and Sandbox Kit v3), and record the OCI-layer / `kit-tck` trade-off beside Nix. |
| `operation-of-a-request` | Note staging HTTP method, path and query rules first (matching `sbx policy` / `network-policy@2`) before deeper GraphQL, AWS, Git, MCP and SQL parsers. |
| `reaching-a-computer` | Record `sbx setup ssh` (`<name>.sbx`) as confirmation of named SSH entries for editors and desktop apps while keeping `ForwardAgent no`. |
| `where-computers-run` | Note Docker Cloud Sandboxes (`sbx move`, cloud memory snapshots, scheduled runs) as context for unattended execution when a laptop sleeps. |

## What was not verified

- Every Docker claim in this report comes from web search summaries of Docker's 19 November 2026 announcement, `docs.docker.com/ai/sandboxes/`, `github.com/docker/sandbox-kit-spec`, Chainloop's documentation for `sbx-kit-claude`, and public CVE summaries (`CVE-2026-77179`, `CVE-2026-12039`) checked on 2 December 2026.
- `sbx` and `kit-tck` were not installed or run locally, and the raw Go schema files inside `docker/sandbox-kit-spec` were not read line by line.
- Exact `kit-tck runtime` adapter interface details must be read directly from `github.com/docker/sandbox-kit-spec` before designing any post-MVP Kit importer or conformance adapter.
