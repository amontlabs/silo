# What polarzero decides, and what agents decide

Put forward after polarzero said on 18 November 2026 that agreeing with engine statements
polarzero cannot assess brings nothing.

The rest of the line: polarzero says where an explanation lost them and what they have seen go
wrong in practice, which becomes cases for the simulator's fakes. Mechanisms are checked against
the promises by the simulator, by reviews and by engineers polarzero trusts.

## Widened on 22 November 2026

polarzero, asked whether agents should take the entries about engineering practice themselves:
"it doesn't really make sense to me that I'd need to go through all the decisions about generic
engineering practices if you're confident they are good and applicable, but rather spend my time on
what's specific to silo". On the bar an agent proposed, which included contradicting nothing
polarzero had decided: "maybe if really I decided something strong, but I mean if earlier I accepted
something without much thought and there is a new, better practice, it shouldn't be refused just
for the sake of it". And: "I want you to do all of that, and for me to have remaining only
opinionated decisions".

polarzero's reason: the practices come from engineers polarzero trusts (TigerStyle, Guillotine,
Zig), and polarzero takes part when the work starts, so anything not understood or not liked shows
then.

Order of the work, as polarzero set it: first every decision, taken ones included, is read for
contradictions and cleaned up; then the plan tool records an entry taken by agents, and the
Workshop shows it as decided by agents; then the entries that meet the bar are taken, and only
the opinionated ones go to polarzero.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-tools-governance-ci-keychain-audit` and
`research/2026-12-01-governance-workshop-wave3-counter-audit` (on their audit branches, not yet on
`main`). Three ways past polarzero's part remain after the governance fixes:

- **A commit subject anyone can type.** An agent commits `Owner: take agents-decide` with a decision
  that sets a principle, and the merge gate passes. Proposed: polarzero signs verdict commits with
  an SSH key kept on the Mac behind Touch ID, the repository holds an `allowed_signers` file, and
  the check takes as evidence only a commit whose signature verifies.
- **A copy under a new id.** A copy of an owner-ruled entry's text under a new id, taken `--by
  agents`, passes, and only review catches it. Proposed: an agents' decision may not share its
  `asks` with an entry polarzero ruled on, and the judge names the closest owner-ruled entry.
- **A base that lags.** The merge gate's base is `origin/main`, which can lag `main` by many
  commits; every rule that compares with the base must protect what happened between the base and
  `HEAD`. Proposed: the orchestrator pushes `main` before each merge gate, or `plan check` takes as
  its base the newest commit of `main` it can read.
