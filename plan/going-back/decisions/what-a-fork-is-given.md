# What is a fork given, and can it push code by itself

## The choice

An agent's part, 22 November 2026. An agent finishes a fix in a fork and runs `git push`. Either it
goes through, or it is refused until you allow it. polarzero decided that code leaves a fork through Git
at any time, and this decision says what a fork is given, so it would replace that one.

The options:

- Push needs your yes (recommended). A fork cannot push until you, or a rule you set, allow it. You
  can also bring its commits back to the computer it came from. It costs one more step to get code
  out.
- Push as its parent. A fork can push wherever the computer it came from can, with no step from you.
  It costs the limit on a fork that runs something you do not trust, which can then push too.

Recommended: push needs your yes. A fork is made for risky tries. A rule you write once removes the
extra step for the forks you trust.

The answer also drops read-only access to repositories, which this entry gave every fork. That
follows your decision that no destination is special, and it is part of the question in
`reaching-a-computer`. A fork then reads a private repository with a secret that only reads, which a
rule of yours gives it.

Silo keeps a push from happening by giving the fork no secret that can write. A Git credential kept
as a file on the disk would still be copied, as a sign-in is (`fork-and-sign-in`). The audit's
finding is in the notes of `code-leaves-through-git`.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from
`research/2026-12-02-wave4e-counter-and-recipes-security-audit`. main holds your late yes for a push. You fork main to try something. Both main's agent and
the fork's copy of it send the push, and both are forwarded (TLC, 8 states). "A fork never has more
than its parent" does not forbid it, since a copy of a yes is not more. Proposed, added: "A fork
starts with no ask, no answer and no late yes of its parent; a request from the fork is asked about
anew."

## Local Git fetch from Docker Sandboxes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-02-docker-sandboxes-comparison`. Docker
Sandboxes' `--clone` mode isolates an agent in a private clone and wires a local Git remote on the
host (`git fetch sandbox-<name>`) so commits come back to the Mac without pushing work-in-progress
branches to GitHub. In Silo, the same local Git fetch workflow works over the computer's existing
SSH channel (`git fetch silo-<computer>`), giving local commit review on your Mac or parent
computer while keeping zero `virtio-fs` host folder sharing (avoiding the class of macOS host
escape seen in Docker Sandboxes' `CVE-2026-77179`). The fetch is initiated by you from outside,
never pushed by the fork, and obeys the same hostile-computer copy cautions checked in
`research/2026-12-02-ssh-transfer-and-apfs-punch-probes` (Git object transfer only, never executing
remote hooks on the host).
