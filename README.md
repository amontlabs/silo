# Silo

### Computers for agents, built on deterministic primitives.

Silo runs your usual agents and tools in isolated macOS and Linux computers, sitting outside their reach as a composable base.

https://github.com/user-attachments/assets/332f1f31-4163-4016-a3d4-4aacdaf499d6

[Website](https://silo.amontlabs.com) · [Workshop](https://silo.amontlabs.com/workshop) · [Product overview (2:41)](https://silo.amontlabs.com/?watch=overview) · [Technical overview (4:21)](https://silo.amontlabs.com/?watch=architecture)

## Why Silo exists

Agents are non-deterministic by nature, yet most agent tooling tries to control them either by asking another model to guess live or by placing rules and logs inside the environment the agent controls.

- People manually approve roughly 95% of permission prompts until they stop reading and turn approvals off.
- Prompt instructions get silently ignored mid-run.
- Auto-mode puts another probabilistic classifier in charge on your own machine, where it blocks normal work and can still be tricked next to your host files and keys.
- Same-machine hooks, allowlists, and logs sit inside the environment an agent with full access controls, so they can be altered, bypassed, or misreported.
- A plain virtual machine separates your host disk from the agent, but real keys still sit on disk inside the guest, external calls leave unchecked, and you still have to take the agent's word for what happened.

| | Probabilistic (guesses) | Deterministic (exact rules and facts) |
|---|---|---|
| **Inside** (agent can reach or bypass) | Auto-mode classifiers, prompt instructions, agent summaries | Same-machine hooks, local command allowlists |
| **Outside** (agent cannot reach or alter) | External classifiers reading logs | **Silo**: isolated computers with untamperable, deterministic primitives outside |

Silo moves control outside. You keep your usual agents, editors, and `localhost`. Your agents work with full `sudo` access inside isolated macOS and Linux computers on your machines, while Silo sits strictly outside the network and virtual disk boundary where nothing inside can reach or alter it.

Just as cryptographic primitives replaced self-reported trust with independent verification, Silo gives you deterministic low-level primitives instead of one opinionated wrapper. You can verify what happened directly from facts Silo saw itself, and you, your agents, or the community can build budgets, audits, and deploy guards on a base that holds.

## The primitives

1. **Isolated macOS and Linux computers.** Silo runs peer macOS and Linux virtual machines on your machines, created from base images, plain-text recipes, or checkpoints of another computer. Inside, agents have `sudo` and run whatever software the work needs (such as Docker, a browser, Xcode, or iOS Simulator) on their own screen without touching your mouse, focus, or ports. Nothing from your host is shared in unless you put it there, and nothing inside can turn Silo off. A plain-text recipe proposes the system image, packages, allowed hosts, secrets, and holds for your approval before anything runs.
2. **An untamperable outside record and receipts.** Disk writes and network calls, including every call to a model on the wire, land in an append-only, hash-chained record outside the computer that nothing inside can edit. Because shared folders break tools like Docker, Silo intercepts virtual disk writes outside the virtual machine and parses the filesystem journal for file changes. Process reports arrive from a small guest observer over a shared memory ring, stay marked unverified, and match facts only by exact identifiers. Classifier opinions are kept apart from facts as well. Each run produces an unopinionated receipt of model calls, hosts, and disk diffs, and the same record exports as JSON lines.
3. **Boundary rules and off-computer secrets.** Your real keys and tokens never enter a computer, and a compile-time check keeps secret values out of Silo's core state as well. Agents see only placeholders, swapped outside into declared fields strictly for allowed hosts and scrubbed from replies. Rules act only on facts at the boundary, on traffic going out or coming back, where deny beats hold and hold beats allow. Routine work runs without interruption while calls that matter hold for you. Reports and classifier opinions can trigger only protective precautions (hold a request, take a checkpoint, pause a computer, cut its network and secrets, or alert you). They have no path to grant access or destroy state.
4. **Whole-computer rewind and instant forks.** Silo takes automatic copy-on-write checkpoints of the whole virtual disk, covering files, packages, settings, and local state beyond Git, regardless of which agent program runs inside. Every rewind saves a checkpoint first and restores the disk in one click, while external calls already sent out stay done. Any checkpoint can be forked copy-on-write into parallel runs with zero copied secrets, and dropped computers wait in the bin.
5. **Small composable core, isolated extensions.** Silo's core holds only mechanisms and never domain policy. An extension can be pure rules with no virtual machine, or your own code running in a small isolated computer with its own boundary rules and outside record. To act on your other computers, an extension calls only the tools declared in its manifest. Those tools can read records, show alerts or panels, inspect traffic going out or coming back, test a waiting call in a disposable closed-network fork without secrets, or take protective actions such as holding, pausing, or denying. None of those tools can destroy state or grant access, and extensions can be tested by replaying past records first.

Example extensions built on these primitives:

- **Auto-mode, inverted** checks a held call from your prompt alone, blind to poisoned tool or web output.
- **Claims vs. facts** compares an agent's summary against recorded disk and wire facts to catch faked test passes, quiet logic changes, or edits left out of its summary.
- **Deploy and transaction guards** hold irreversible deploys or transactions at the boundary, simulate or dry-run them outside or in a disposable fork, and wait for your approval.
- **Spend budgets and package-age rules** price recorded model calls or hold new packages at the registry edge.

Silo is open source and runs locally with no account gate. It uses standard disk images, JSON-lines records readable with ordinary tools, signed PR receipts, and external secret stores such as 1Password, Vault, Doppler, or Infisical.

## Architecture and verification

https://github.com/user-attachments/assets/418f7b13-f3b1-4def-bb93-238fc55a29d6

Assume prompt injection or a hostile install script gets root inside a computer. Reading `.env` returns a placeholder instead of your key. Probing your host or local network is refused. A deploy call holds at the boundary while other work keeps going. If it wipes the project folder, you rewind to a checkpoint.

Three separate processes enforce that boundary:

1. **The virtual machine** runs Linux (patched `libkrun` with Silo's initrd-free arm64 Linux 6.12 kernel) or macOS (Apple's Virtualization framework, driven from Swift on the engine side), where the agent has full access inside.
2. **One dedicated helper per computer** (`silo-helper`) runs outside the guest and owns that computer's userspace network stack (`gvproxy`), virtual disk interception, TLS certificates, and only the secrets attached to it. If a helper crashes, only its computer stops, and helpers keep enforcing their active numbered rule version while the engine restarts.
3. **One core engine** (`silo-engine`) is written in single-threaded Zig with zero I/O and no agent-specific logic. Drivers, clock, and randomness sit behind interfaces. The native Swift Mac app (`Silo.app`) and the `silo` CLI talk only to the engine over an authenticated protocol.

Every network packet crosses the helper's userspace stack. Even in open mode, Silo resolves addresses outside and blocks your host, local network, private tunnels, and cloud metadata. In limited mode, Silo handles DNS at the boundary and rejects raw addresses or hidden hostnames. Tightening a rule cuts disallowed connections right away. Silo opens TLS only for model providers, hosts receiving secrets, package registries, and endpoints a rule inspects. Other traffic stays unread, and uninspectable traffic on an inspected host is refused. Terminal access uses a dedicated SSH key per computer with agent and port forwarding off. Editor links back to your Mac show as explicit channels, and Git pushes use HTTPS so tokens swap at the boundary instead of living inside.

Every boundary fails closed. A broken helper stops only its computer, certificate or decoding errors drop traffic, a full disk pauses with checkpoints intact, and a timed-out hold denies.

Verification is built alongside the code:

- Concurrent protocols are checked upfront with TLA+ models (`tools/tla/tlc`), with passing specs kept as dated evidence under [`research/`](research/README.md) while every permanent check runs in Zig.
- Deterministic fault simulators in Zig ([`engine/sim/`](engine/sim/)) drive the real core, event loop, recorder, storage, report-to-fact matcher, and helper across injected crashes, OOM, full disks, dropped facts, lying reports, and floods, shrinking failures to the shortest reproducing sequence.
- Guest-facing parsers are fuzzed ([`engine/test/fuzz_test.zig`](engine/test/fuzz_test.zig)), and hostile tests ([`engine/test/auth_hostile.zig`](engine/test/auth_hostile.zig)) attack the boundaries directly.

## What is in this repository

| Path | Holds |
|---|---|
| [`engine/`](engine/) | Zig core engine (`silo-engine`), per-computer helper (`silo-helper`), `silo` CLI, C client library, fault simulators, and tests |
| [`app/`](app/README.md) | Native Swift Mac app (`Silo.app`), tracing, and UI test scripts |
| [`vm/`](vm/README.md) | Arm64 Linux 6.12 kernel config and patches, patched `libkrun`, patched `gvproxy`, and base image scripts |
| [`plan/`](plan/README.md) | Public design of Silo, including the [product thesis](plan/PRODUCT.md), vocabulary, principles, properties, architectural decisions, and feature roadmap |
| [`website/`](website/README.md) | Public site at [silo.amontlabs.com](https://silo.amontlabs.com), the narrated walkthroughs, and [the Workshop](https://silo.amontlabs.com/workshop) |
| [`tools/`](tools/) | The `plan` CLI, Workshop GitHub tooling, TLC wrapper, and repository checks |
| [`research/`](research/README.md) | Dated engineering reports, audits, and prototypes cited by the plan |

## Status

Silo is built in public, one feature at a time, and is in heavy development. If you try it now, expect rough edges, breaking changes, no security guarantees, and no data migration between versions. Do not keep anything in it that is not backed up.

Follow the architecture map, planned and built capabilities, validated guarantees linked directly to their checks, and open decisions in [the Workshop](https://silo.amontlabs.com/workshop) ([Map](https://silo.amontlabs.com/workshop#map), [Features](https://silo.amontlabs.com/workshop#features), [Technical & Guarantees](https://silo.amontlabs.com/workshop#technical)) or in [`plan/`](plan/README.md). Signed-in visitors can upvote, comment, and propose features or technical ideas directly in the Workshop.

The earlier code is kept at the tag `legacy-2026-11-16` (branch `legacy`). The earlier plan is kept at the tag `plan-2026-11-18`.

## Security

Report vulnerabilities privately through [GitHub private vulnerability reporting](https://github.com/amontlabs/silo/security/advisories/new). See [`SECURITY.md`](SECURITY.md) for details.

## License

Silo is [MIT licensed](LICENSE).
