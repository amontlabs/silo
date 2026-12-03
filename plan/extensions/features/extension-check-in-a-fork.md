# Checking a request in a disposable fork

## The choice

An agent's part, 3 December 2026. An agent in a computer named `work` runs a database migration or
starts a deploy, and the request waits at the boundary. An extension installed on `work` with the
fork-check tool asks Silo to spin up a disposable copy-on-write fork from a checkpoint of `work`,
with the fork's network closed and no secrets attached, and runs the proposed migration check against
`work`'s real local database and files. The check exits non-zero because a table would be dropped.
Silo stops and discards the disposable fork automatically, hands the extension the exit status,
bounded output and the disk changes Silo saw from the fork, and the extension answers `hold` with
those findings in your ask. `work` itself was never touched. The same tool covers a push tested
against a build or test command, or a package install tried against the computer's real dependency
tree before the request crosses the boundary.

The known practice is running a dry-run against an ephemeral clone, such as a Neon database branch
for a migration or a CI check before a merge. Three things differ here. Silo clones the target
computer's actual disk copy-on-write rather than an approximate mock. The fork runs with its network
closed and no boundary secrets, so code on the disk cannot reach external hosts or leak keys while
checked. And the extension's result stays an opinion that can only deny, hold, alert or let the
request go on to your rules, never grant access or write anything back to the target computer.

The options:

- Build it (recommended). Extensions can check a waiting migration, deploy, push or package install
  against the target computer's real state before anything leaves the boundary, while leaving the
  target computer unchanged. It costs time while the check runs (so slow checks hold first and run
  during the hold), memory and a Mac running-computer slot during the check, and treating the
  fork-check tool as a read path from the target computer's disk when importing the extension.
- Inspect only the request text and the record, with no fork check. An extension reads the request
  body (`request-content-to-an-extension`) or asks a model to estimate its effect. It costs real
  execution evidence: reading a migration file or lockfile diff does not show whether it runs
  cleanly against the target computer's actual state.
- Rely on agents inside the target computer forking on their own (`agents-making-computers`). An
  agent with full access inside can alter what it runs or misreport the result. Here Silo launches
  the closed fork and records the exit status, disk changes and denied network attempts itself.

Recommended: build it. Copy-on-write forks (`forking-a-computer`) and closed-network runs
(`fork-run-closed`) are already part of Silo, and wiring them into a bounded extension tool turns
those mechanisms into preflight checks for high-impact boundary requests.

## Facts, unverified output and opinions

An agent's part, 3 December 2026. The target computer's disk may hold code an agent wrote, so Silo
keeps what it observed apart from what code inside the fork printed (`facts-before-reports`,
`engine-runs-task-checks`):

- **Facts in the record.** Which extension invoked the fork-check tool, the target computer and
  checkpoint id, the command Silo launched, that the fork's network stayed closed from start to end
  (`fork-run-closed`), every denied network attempt inside the fork, the disk diff from the
  checkpoint, the exit status or timeout, and that Silo stopped and discarded the fork.
- **Unverified output.** Standard output and error printed inside the disposable fork, capped in
  size and marked unverified, because code on the target disk can print a fake pass.
- **Opinion beside the record.** The extension's structured opinion and explanation
  (`extension-gives-an-opinion`, `explanation-in-an-ask`), stored apart from the record. An opinion
  never grants anything (`precaution-grants-nothing`, `grant-needs-a-fact-or-you`): answering "let
  it go on" still leaves the waiting request to the rules (`deny-beats-hold-beats-allow`).

## Bad paths

An agent's part, 3 December 2026.

| What happens | Outcome |
|---|---|
| The check hits Silo's wait limit (`classifier-wait-limit`) or the manifest's command limit | Silo stops and discards the disposable fork itself, records the timeout as a fact, and ends the boundary wait per the precaution's setting (deny or hold for you, never silently bypassing a precaution on flood). |
| The check takes longer than the client's timeout (`hold-limit-length`, such as 60 seconds for `aws` or Railway) | The extension answers `hold` immediately (or a rule holds the request first) and runs the disposable fork check during the hold, attaching its findings to the ask when done. |
| The Mac is at its running-computer limit (`computers-per-mac`), both macOS virtual-machine slots are busy, or the extension's concurrent fork-check cap is reached | Silo refuses to start the fork with a named error and records the refusal as a fact. Nothing waits indefinitely. |
| The extension's computer crashes, the helper dies, or the engine restarts mid-check | Silo reconciles and stops and discards the orphaned disposable fork (`engine-reconciles`, `engine-takes-back-helpers`). Nothing leaks into the bin. |
| Code inside the disposable fork tries to reach the network, read a secret, or fork another computer | The network is closed and every attempt is denied and recorded as a fact. No boundary secrets are attached (`secret-value-never-inside`), rotating logins are scrubbed before boot (`forking-a-computer`), and the disposable fork has no `silo` control channel. |
| An extension tries to fork-check a computer it was not granted at install, or write back into the target computer | Refused by the engine and recorded as a fact (`extension-uses-only-named-tools`). No write-back path exists (`no-tool-grants-or-destroys`). |
| A fork-check fact would wake the extension again in a loop | Record lines from a fork-check carry wake depth, so an extension never wakes itself (`extension-that-protects` audit notes), and concurrent check forks per extension are capped. |
| An extension uses a fork-check to read files on the target computer | Importing the extension shows the fork-check tool as a read path from each chosen computer to the extension's computer, and onward to any hosts the extension's own network rules allow (`grant-shows-its-paths`). |

## What touches existing decisions

An agent's part, 3 December 2026. This feature builds on `extension-tools` ("Which tools Silo offers
is settled when they are built") without replacing it, and respects `no-tool-grants-or-destroys`,
`extension-uses-only-named-tools`, `precaution-grants-nothing`, `grant-needs-a-fact-or-you` and
`budget-of-a-fork`. Four points sit next to existing decisions and should be settled cleanly before
building:

- **`kinds-of-action-v2` (taken).** The action table files general `fork` as granting and `stop` and
  `drop` as destructive. A disposable check fork grants no computer new ability (network closed, no
  secrets, no write-back to the target computer) and discarding it erases only the temporary disk
  made for that single check, never the target computer, any checkpoint, or user work. A small
  decision before build should file the disposable check fork in the compile-time action table
  distinct from creating a persistent peer fork or dropping a user's computer.
- **`how-a-fork-ends` and `drop-and-bin` (taken).** Those say a dropped fork waits in the bin.
  Disposable check forks are discarded automatically instead of filling the bin, while their
  tool-use facts and diff summaries stay in the record.
- **`extension-code-in-its-own-computer` (in force).** The extension's own program still runs only
  in its own computer, and nothing of an extension runs inside Silo or on the host. The check
  command the extension asks Silo to run executes inside the closed disposable fork of the target
  computer.
- **`budget-of-a-fork` (open).** Because a disposable check fork runs with its network closed, it
  makes no metered model calls of its own. Any model call the extension's own computer makes to
  interpret the check result is metered on the extension's computer (`extension-spend`), and if a
  later variant ever permitted a metered host in a check fork it would still spend from the target
  computer's budget (`budget-of-a-fork`).
