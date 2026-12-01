# Silo

Computers for agents, built on deterministic primitives. Run your usual agents and tools with full access inside isolated macOS and Linux computers on your machines, while Silo sits outside their reach with predictable, untamperable control, truth, secrets and recovery.

## Why Silo exists

Agents are non-deterministic by nature, yet most agent tooling tries to control them either by asking another model to guess live or by placing rules and logs inside the same environment the agent controls.

- Asking for approval on every command cripples what an agent is for.
- Running auto-mode asks an uncertain model to police itself inside your own laptop, making behavior unpredictable: blocking normal work, burning tokens and still getting tricked next to your files and keys.
- Reading logs, hooks or summaries produced inside the agent's environment means relying on a system an agent with full access can alter, bypass or misreport.
- Building guardrails, budgets or review checks upon any of that builds on sand, because nothing underneath holds ground truth or a real boundary.

| | Probabilistic (guesses) | Deterministic (exact rules and facts) |
|---|---|---|
| **Inside** (agent can reach or bypass) | Auto-mode classifiers, prompt instructions, self-summaries | In-guest hooks, local command allowlists |
| **Outside** (agent cannot reach or alter) | External LLM judges watching logs | **Silo**: isolated computers with untamperable, deterministic primitives outside |

Silo flips the model. Treat every agent as an untrusted tool, give it full access inside its own macOS or Linux computer with your usual tools so it can work without friction, and put deterministic, predictable guarantees strictly outside the network and virtual disk edges where nothing inside (not even `sudo`) can reach or alter them.

The structural shift is the same one cryptographic primitives brought to systems that used to rely on self-reported trust. Instead of shipping one opinionated safety wrapper or asking you to trust what an agent claims, Silo provides the missing low-level primitives for isolation, untamperable observability and deterministic outside control. You can verify what actually happened yourself, and you, your agents or the community can build extensions and guardrails upon primitives that actually hold.

## The primitives

1. **Isolated computers.** Peer macOS and Linux virtual machines on your machines, created from base images or plain-text recipes. Run your usual agents and tools inside with full access, and nothing from your host enters unless you put it there.
2. **An untamperable outside record.** Silo captures model calls and network traffic on the wire and file changes from virtual disk writes, keeping outside facts strictly separate from unverified inside reports and classifier opinions.
3. **Outside rules and secrets.** Exact facts drive deterministic rules at the boundary (allow, hold or deny). Real secrets stay off the virtual machine, replaced by placeholders inside and swapped on outbound requests only to allowed hosts. Uncertain opinions and inside reports can trigger only protective precautions (hold, checkpoint, pause or alert) and can never grant access or destroy data.
4. **Whole-machine checkpoints and forks.** Copy-on-write disk checkpoints cover files, packages, settings and local databases beyond Git. Restore a computer to a checkpoint, or fork any computer from a checkpoint to try risky work and drop it into the bin when done.
5. **Unopinionated core, isolated extensions.** The core holds only mechanisms, never domain policy. Spend budgets, package-age rules, said-vs-done checks, deploy guards and custom checks run as extensions in their own isolated computers on top of the same record and boundary primitives.

## Status

Silo is built in public, one feature at a time. The architecture, guarantees, decisions and roadmap live in [`plan/`](plan/README.md) and on [the Workshop](https://silo.amontlabs.com/workshop). There is nothing ready for production use yet.

The earlier code is kept at the tag `legacy-2026-11-16` (branch `legacy`). The earlier plan is kept at the tag `plan-2026-11-18`.

## Licence

Silo is [MIT licensed](LICENSE).
