# Silo

What Silo is for, and what holds in every part of it. The parts are listed in
[`parts.json`](parts.json); each has its own page. This page names statements and decisions by id
and does not repeat them: `plan show <id>` gives each one.

## Thesis

Agents are inherently non-deterministic, yet most agent tooling treats them like semi-trusted
teammates: it interrupts every step for approval, runs uncertain classifiers inside the user's
laptop to police the agent live, or trusts hooks and logs that live inside the same environment the
agent controls. Stacking probabilistic guesses on top of a probabilistic agent yields unpredictable
behavior; placing deterministic hooks inside the guest still leaves them within reach of an agent
with full access. Neither gives ground truth or a boundary that holds.

| | Probabilistic (guesses) | Deterministic (exact rules and facts) |
|---|---|---|
| **Inside** (agent can reach or bypass) | Auto-mode classifiers, prompt rules, agent self-summaries | In-guest hooks, local command allowlists |
| **Outside** (agent cannot reach or alter) | External LLM judges watching logs | **Silo**: isolated computers with untamperable, deterministic primitives outside |

Silo treats agents as untrusted tools and separates raw autonomy inside from predictable,
deterministic control outside. Your usual agents and tools run with full access inside isolated
macOS and Linux computers (`full-access-inside`, `computers-are-peers`), while Silo stays strictly
outside the network and virtual disk edges where nothing inside can reach (`one-position`). From
that one position, Silo provides untamperable, deterministic, composable primitives: isolated
computers, an outside record that separates facts from inside reports and opinions, exact boundary
rules, secrets kept off the computer, and copy-on-write checkpoints and forks (`record`, `boundary`,
`the-shape`).

## Positioning

Silo is open-source runtime containment and deterministic control infrastructure for autonomous
agents, not a convenience wrapper around local virtual machines.

- **Predictable guarantees around non-deterministic agents.** Deterministic rules act only on exact
  outside facts, while Silo's own state machine is a pure deterministic core verified under fault
  simulation. Probabilistic classifiers still have a place, but strictly outside as isolated
  extensions limited to protective precautions that can hold, checkpoint, pause or alert and can
  never grant access or destroy data (`less-sure-less-power`, `grant-needs-a-fact-or-you`,
  `precaution-grants-nothing`).
- **Untamperable by position, not by convention.** Because the network edge, virtual disk journal,
  secret swap and recorder all run outside the guest address space, an agent with full access inside
  cannot inspect, silence or forge what Silo sees or enforces (`one-position`,
  `facts-before-reports`).
- **Primitives to build upon, not one opinionated wrapper.** Like cryptographic primitives replaced
  self-reported trust with independent verification, Silo's engine holds only mechanisms and never
  domain policy (`mechanism-or-use`, `mechanism-not-use`). Anyone (you, your agents or external
  tools) can verify what actually happened from the outside record and compose custom validation,
  budgets, deploy guards or AI control extensions upon a solid, untamperable base.

## For

The first user is polarzero, on a Mac (`who-it-is-for`). The MVP starts with a Linux computer on
the Mac, one settled engine API driving the Swift Mac app and the `silo` command, boundary secret
placeholders, the outside record, disk checkpoints and forks, model calls at the boundary, and
receipts with copy and export (`mvp-scope`). Where computers run beyond the user's first machine:
`where-it-runs` (with `where-computers-run` still to decide). The sentence for the home page is
still to decide: `one-sentence`. What Silo cannot see from outside is still to decide:
`what-silo-cannot-see`.

## Why it is so

- **The agent is treated as hostile** (`security-framing`). Inside its computer:
  `full-access-inside`. All computers are peers (`computers-are-peers`). Where limits are set:
  `where-limits-are-set`, `boundary`.
- Whatever would give a computer more than it has: `what-an-agent-inside-may-do`.
- **The record is the core of the product** (`the-shape`, `facts-before-reports`). Silo tells apart
  what it saw, what it was told and what is only an opinion (`fact`, `report`, `opinion`).
- **What Silo does by itself depends on how sure it is** (`less-sure-less-power`). Only a fact or
  you can grant (`grant-needs-a-fact-or-you`), and a precaution can only protect
  (`precaution-grants-nothing`).
- **The core holds the mechanism, and a use of it is an extension** (`mechanism-or-use`,
  `mechanism-not-use`). Spend and budgets ship with Silo as an extension
  (`spend-and-budgets-ship-as-an-extension`). Which others do is still to decide
  (`what-ships-with-silo`, `first-extensions-that-ship`).
- **Each thing is done in the most reliable way that can do it**, a rule wherever a rule can do it
  (`which-way-first`, still to decide).
- **Every addition answers the same questions** (`questions-for-an-addition`): what kind each of
  its actions is (`kind-before-design`), what triggers it, and what its bad paths are
  (`bad-paths-principle`, still to decide).
- **How much security work comes now:** `security-is-not-the-focus`.

What Silo is not: `what-silo-is-not`. What it does not build is still to decide:
`what-silo-does-not-build`.

## Two examples

You let an agent run inside a computer with every approval off. It ends its turn with "All tests
pass." Silo read the model calls at the boundary and compared the disk between checkpoints. The
receipt shows the failing test command and the files that actually changed beside the agent's own
words, and the `silo` command prints the same record as JSON lines for you, another agent or an
extension to read.

You want an agent to try a tool you do not trust yet. You fork your computer from a checkpoint
(`computers-are-peers`, `git-words`), where the agent has `sudo` and nothing asks for approval
(`full-access-inside`). Checkpoints are taken on their own (`the-shape`). If the try goes wrong,
you restore a checkpoint, or you drop the fork and it waits in the bin (`git-words`,
`drop-and-bin`).
