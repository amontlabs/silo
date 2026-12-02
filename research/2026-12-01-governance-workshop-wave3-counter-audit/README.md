# Counter-audit of the governance and Workshop fixes, and the two gate bugs they left open

1 December 2026, on polarzero's Mac (macOS 26.5, git 2.50.1, Node v26.10.0, vitest 5, OpenJDK 25,
TLC 2.19 from tla2tools 1.7.4, bash 3.2). This audit attacked two earlier audits' fixes and fixed
two bugs they left open:

- `research/2026-12-01-tools-governance-ci-keychain-audit/`, on the branch
  `audit/governance-security`, called Wave 2E below. Its fix is commit `eb5e4a257`.
- `research/2026-12-01-workshop-web-security-audit/`, on the branch `audit/workshop-web-security`,
  called Wave 2G below. Its fix is commit `ff0321af9`.
- The two gate bugs Wave 2E left open: its bug 5 (`tools/tla/tlc`) and its bug 10
  (`tools/ci/check.sh tests`).

Neither branch is merged. Their fixes were tested in scratch worktrees of each branch. Everything
that fails on `main` (`d83c1a5c0`) has a reproducer in this folder or a test beside the code, and
the commit after this report fixes it.

## Verdict

Wave 2G's two fixes hold. Wave 2E's fixes hold except two, bugs 1 and 4, which an agent can still get
past: both compare the tree with the merged plan only, so they do not protect what an owner's take
did after the merged plan. Each of the four cases below passes `plan check` on Wave 2E:

| Case | What the agent does after `Owner: take X`, while that commit is not yet in `origin/main` |
|---|---|
| A reword undone | X reworded the word `rule`. The agent writes the old `means` back and puts `rule` back in the `adds` of the entry that held it |
| A removal undone | X removed the property `classifier-never-acts`. The agent puts it back in its list and in the old entry's `adds` |
| An addition removed | X added the property `every-loss-is-a-gap`. The agent deletes it from its list and from X's `adds` |
| A taken entry deleted | The agent deletes `linux-vm-engine`, which the owner took on the branch |

This is not rare. `origin/main` in this checkout is 17 commits behind `main`, so the merge gate's
base can be older than a take the owner made a day before.
[`patches/wave2e-since-base-test.patch`](patches/wave2e-since-base-test.patch) shows the four cases
failing on Wave 2E. [`patches/wave2e-since-base-fix.patch`](patches/wave2e-since-base-fix.patch)
fixes them. Both apply with `git apply` on `audit/governance-security`.

On `main`, the commit after this report fixes three bugs: the two Wave 2E left open, and one new
bug, N1:

| # | Severity | Where | What |
|---|---|---|---|
| 5 | Medium | `tools/tla/tlc` | An action TLC never instantiates (`\E m \in Msgs : Send(m)` with `Msgs = {}`) passes the zero-dead-actions gate |
| 10 | Low | `tools/ci/check.sh` (`tests`) | A Node suite that ran no test passes the gate |
| N1 | Low | `website/src/workshop/Markdown.tsx:17`, `:22` | The heading expression takes cubic time on spaces inside a heading, and the link expression quadratic time on a line of `[`. Wave 2G fixed the same quadratic link label in `RichText.tsx` but not here |

## Wave 2E, fix by fix

| # | Verdict | What was tried |
|---|---|---|
| 1 | **Bypassed** | It refuses a statement added, reworded, moved or removed by hand against the merged plan. It allows the keys the owner's yes does not cover: a word's `not`, a principle's `known_as` and `why`, a property's `kind`, `from`, `check` and `at`. It also allows a `plan take` that `replaces` a decision and moves its ids to the new entry's `adds`, so there is no false positive. Its evidence is the latest `Owner: take <holder>` since the base whose list holds the same text. An edit that brings back the merged plan's text needs no evidence, so the first three cases in the table above pass |
| 2 | Holds | An owner's verdict on a merged branch, edited out before the merge, still keeps the agents out. That includes a branch merged in an octopus merge of three branches (`readVersions` reads each parent with `-m`). A move to another part keeps the id, since the id comes from the file name. A commit that no branch merged is not in the merged history, as the rule says |
| 3 | Holds | Blobless and treeless clones make the history not whole (Wave 2E's test). Any `git` failure gives null, which refuses |
| 4 | **Bypassed** | It protects only the entries that have a verdict in the merged plan. An entry the owner took or dropped since the base can be deleted (the fourth case in the table). Across the whole history of `main`, 234 entries were ruled on by the owner and none of their files is gone, so protecting every entry the owner ever ruled on breaks nothing today |
| 6 | Holds | `HISTORY_ENV` turns off replace refs and grafts in `readSteps`, `readVersions`, `repo.js`'s `git` and `loadRef` |
| 7 | Holds | `swift_tests_selfcheck` and `zig_tests_selfcheck` of Wave 2E's `check.sh` pass when run on their own. A clean run that mixes XCTest and Swift Testing is taken. A failure message that quotes "Expected failure in -[" without the `file:line:` prefix is not refused. No other spelling of a skipped, cancelled or expected failure was found for Swift 6.3.2 |
| 8 | Holds | `doctor` reports any permission whose name is not in `APP_PERMISSIONS`. It compares names and not levels: `metadata: write` would pass, but GitHub offers no such level |
| 9 | Holds | `plan_check` runs from `$ROOT` |

`--by agents` on a decision that `replaces` an owner-taken decision that adds statements is refused
by the take itself ("would still add computer, fork, …"). Rewording `answer` or `sets` on a taken
entry while keeping its verdict is refused by rule 11, which existed before Wave 2E.

### The fix for bugs 1 and 4, in the patch

`checkChange` gets the plan before and after each `Owner: take` commit since the base, parents
first (`ownerTakesSince` in `cli/repo.js`, which reads each with `loadRef`). It starts from the
merged plan's statements. Then, for each of those takes, every statement the take added, reworded,
moved, gave to another entry or removed takes the state the take left it in. The tree must match
the result. The `taken`/`removed` evidence of Wave 2E is no longer needed and is removed.

For deletions, an entry is decided when it has a verdict in the merged plan, in one of those takes,
or when `ownerRuledIn(...).ids()` (the owner's verdicts in the whole history) holds it. A decided
entry's file must still exist; it may move to another part.

With the patch, `tools/plan` passes 187 tests (Wave 2E's 182 and the 5 of
`test/governance-since-base.test.js`). `plan check` on `main`'s plan gives the same single error
that Wave 2E reports (`no-hook-for-a-denial`).

## Wave 2G, fix by fix

| Fix | Verdict | What was tried |
|---|---|---|
| W1 | Holds | No path from GitHub's state to Built is left in `plan.ts`. A proposal is Built only through the plan. Entry markers count only on issues whose one Workshop label is `workshop:entry` (`reduceIssue`, `snapshot.mjs:68-75`). Only the App and collaborators can set that label, so a marker a visitor writes in their own issue's body or a comment is ignored. An entry's row never shows the body of its thread, so a visitor who edits their suggestion after the plan took it changes nothing on the entry. A visitor can still close their own proposal as "not planned" and see it shown as Declined; Wave 2G raised that itself (its plan challenge 2) |
| W2 | Holds | `TOKEN` in `RichText.tsx` stays linear on every input tried, from 2,000 to 8,000 characters each: a line of `[`, repeated `[a](http://`, repeated `[a](http://x(`, `http://` then dots, a backtick then letters, nested `(a)` groups in an address. Each took under 0.3 ms at 8,000 |

All the other regular expressions of `website/src/workshop/` (`plan.ts`, `routes.ts`),
`website/server/` (`snapshot.mjs`, `workshop.mjs`, `issues.mjs`) and `website/src/home.ts` are
anchored or run on text cut to 120 characters or less. Only `Markdown.tsx` has a problem (N1
below). No new HTML sink was found. `innerHTML` in `home.ts` holds only numbers computed from the
films' own timelines, and no page component sets HTML from GitHub text.

## The bugs on `main`

### 5. An action TLC never instantiated passes the dead-action gate (Medium)

**Where:** `tools/tla/tlc:90` (`dead_actions_in`) on `main`.

TLC splits `\E m \in Msgs : Send(m)` into one action per element of `Msgs`. When `Msgs = {}`, it
makes no action at all, and its coverage report leaves `Send` out. The gate reads only that report.
The plan's decision `protocol-model-before-code` and item 4 of the guide's "What the trial must pass"
promise zero dead actions. A trial whose node or message set is empty by mistake passes as if every
action fired.

TLC gives no other sign: no warning, and the report has no line for `Send` or for the `\E` in
`Next`. The gate cannot see what is not there, so the trial names its actions, and the gate checks
that each named action is in the report.

**Reproducer:** [`repro/tlc-empty-domain.sh`](repro/tlc-empty-domain.sh). On `main`:

```
BUG: tools/tla/tlc passed a spec whose action Send never fired; its coverage block:
<Init line 5, col 1 to line 5, col 4 of module EmptyDomain>: 1:1
<Inc line 6, col 1 to line 6, col 3 of module EmptyDomain>: 2:2
<Reset line 7, col 1 to line 7, col 5 of module EmptyDomain>: 0:1
<TypeOK line 11, col 1 to line 11, col 6 of module EmptyDomain>
```

### 10. A Node suite that ran no test passes the gate (Low)

**Where:** `tools/ci/check.sh:22` (`tests`) on `main`.

`tests` takes npm's exit code for the website, plan and Workshop suites. `node --test` exits 0 in
three cases where nothing ran:

- the suite has no test file;
- a file holds no test (Node then counts the file itself as one passing test named by its path, so
  the summary says `ℹ tests 1`, `ℹ pass 1`);
- every test is skipped or todo.

The decision `every-check-runs` says a check that ran no case fails.

**Reproducer:** [`repro/node-suite-verdict.sh`](repro/node-suite-verdict.sh). On `main`:

```
empty: node --test exit 0, check.sh: taken
none: node --test exit 0, check.sh: taken
skipped: node --test exit 0, check.sh: taken
passed: node --test exit 0, check.sh: taken
BUG: check.sh takes a Node suite that ran no test
```

### N1. The notes' Markdown freezes on spaces inside a heading (Low)

**Where:** `website/src/workshop/Markdown.tsx:17` (`HEADING`) and `:22` (`plainLinks`), on `main`
and on Wave 2G's branch.

`HEADING` is `/^(#{1,6})\s+(.*?)\s*#*\s*$/`. When the line does not end in spaces and `#`, the
expression tries every way to share each run of spaces between `(.*?)`, `\s*` and `\s*`. A heading
`# a` followed by n spaces and `b` costs, in a fresh Node process:

| n | Time |
|---|---|
| 1,000 | 185 ms |
| 2,000 | 1,988 ms |
| 3,000 | 6,920 ms |

`plainLinks`'s link label, `[^\]\n]+`, may hold `[`, the quadratic case Wave 2G fixed in
`RichText.tsx`: a line of 20,000 `[` takes 565 ms.

Only the plan's notes go through `Markdown`, and they come from this repository, not from visitors.
A notes file with such a line, written by an agent, freezes the page of every visitor who opens it.

**Reproducer:** two tests in `website/src/workshop/markdown.test.tsx`. On `main`:

```
× reads a heading with a long run of spaces inside it in linear time, less its closing #s 2049ms
× reads a line of "[" in linear time: a link's label holds no "[", so it is the innermost bracketed text 699ms
AssertionError: expected 2033.0500420000003 to be less than 250
AssertionError: expected 697.8000830000001 to be less than 250
```

## Fixed in the follow-up commit

### 5: the trial names its actions

The `.cfg` names the spec's actions on a line that TLC reads as a comment:

```
SPECIFICATION Spec
\* ACTIONS: Inc Reset Send
CONSTANT Msgs = {}
INVARIANT TypeOK
```

On a run TLC passes, without `--allow-dead-actions`, `tools/tla/tlc` now fails in four cases:

- TLC printed no coverage report;
- an action in the report fired zero times, as before;
- the `.cfg` names no actions;
- an action named there is not in the report.

It reads the `.cfg` that `-config` names, or else the spec's own. For the case above it prints:

```
tlc: actions named in …/EmptyDomain.cfg are not in TLC's coverage report, so they never fired: TLC never instantiated them (an \E over an empty set), or they are not actions of the next-state relation: Send
```

Item 4 of "What the trial must pass" in `guides/engineering.md` says the same. Wave 2E's
reproducer, whose `.cfg` names no actions, is refused too ("names no actions").

`--selfcheck` gained three cases, each refused with the gate's own message:

- a `.cfg`, given with `-config`, that names no actions;
- the dead action, which was already a case and is now checked for the gate's message (before, any
  failure of TLC counted);
- the empty `\E`.

The selfcheck catches each rule taken out: without the check of the names, it says "EmptyDomain
was not refused"; without the check that a list exists, "Unnamed was refused, but not by the gate".

The list depends on its writer. A trial that names only what TLC already reports is still blind to
the action it left out. The guide therefore says to read the actions from the spec. Reading them
from the spec in the tool was weighed and set aside: TLC names an action after the innermost
definition it splits through (`\/`, `\E` over a constant set, an operator call). A copy of that
rule written in shell would refuse helpers such as `Send(m) == msgs' = msgs \cup {m}`, which many
specs call from inside an action.

### 10: each suite says it ran tests

`tests` runs each suite through `node_suite`, which prints what it printed and then checks its log
(`node_tests_verdict`). The suite fails unless:

- the log holds the expected number of runs: 2 for the website (`node --test`, then `vitest`), 1
  for the plan tool and 1 for the Workshop tool;
- each run ran tests, passed at least one, and cancelled none;
- no `node --test` file held no test.

A test skipped or todo beside tests that ran is allowed, and the count says it. The website skips
three film checks when `films/` is empty, and Wave 2G adds one todo test. Color codes are removed
first, since runners print them when `FORCE_COLOR` or `CI` asks.

`tests` first runs `node_tests_selfcheck`. It runs `node --test` on small suites and adds vitest's
summary lines to some of them. It takes:

- a suite whose test passed beside a skipped and a todo test, plain and in color;
- a `node --test` run and a vitest run that passed tests.

It refuses:

- no test file;
- a file with no test;
- only skipped and todo tests;
- a cancelled test;
- a log that lacks a run;
- vitest runs with only skipped and todo tests, or with no test.

Each of the four rules taken out of the verdict makes the selfcheck fail.

`tools/ci/check.sh tests` on this tree:

```
== tests-verdict: ok (0 s)
website: node: 165 tests, 162 passed, 3 skipped or todo; vitest: 57 tests, 57 passed, 0 skipped or todo
tools/plan: node: 177 tests, 177 passed, 0 skipped or todo
tools/workshop: node: 29 tests, 29 passed, 0 skipped or todo
all checks passed
```

### N1: the heading is read from its end

`HEADING` is now `/^(#{1,6})\s+(.*)$/`. `headingText` takes away the closing spaces, `#`s and
spaces one character at a time, from the end, which gives the same text as before. A link's label
in `plainLinks` is `[^[\]\n]+`, as in Wave 2G's `RichText.tsx`: `[a [b](docs/x.md) c` now gives
`[a b c`, as CommonMark reads it. Both tests pass in three runs out of three, the file in about
0.7 s.

## Plan challenges

- **The merge gate's base is `origin/main`, which can lag `main` by many commits.** Here it lags by
  17. Every rule of `plan check` that compares with the base must protect what happened between the
  base and `HEAD`. Wave 2E's bugs 1 and 4 missed it, and so could the next rule. Case: the owner
  takes a decision on `main`, an agent's branch starts from `main`, the agent undoes the take, and
  the gate compares with the older `origin/main`. In its place: the orchestrator pushes `main`
  before each merge gate, or `plan check` takes as its base the newest commit of `main` that it can
  read, and not only `origin/main`.
- **A trial names its actions in its `.cfg` (bug 5).** `protocol-model-before-code` promises zero dead
  actions, and TLC cannot show an action it never instantiated. Without the list, no gate can keep
  that promise. With it, the promise holds only as far as the list is complete. The guide now says to
  read the list from the spec. The other answer is to change the promise to "every action TLC
  instantiated fired", which is what the gate checked before.

## What was verified, and what was not

Verified on this Mac:

- The four Wave 2E cases, failing on `eb5e4a257` with the test patch (4 failures, and the test of
  legitimate takes passing) and passing with the fix patch. `tools/plan` with both patches: 187
  tests, 187 pass. `plan check` on the real plan with both patches gives the single error Wave 2E
  reports, and takes under a second.
- Wave 2E's octopus-merge and `replaces` cases, in scratch tests that were not kept.
- Wave 2E's Swift and Zig verdict selfchecks, run on their own.
- `tools/tla/tlc --selfcheck` on this tree, and both TLC reproducers (this folder's and Wave 2E's)
  refused.
- `repro/node-suite-verdict.sh` failing on `main` and passing on this tree, the mutations of the
  Node verdict, and `tools/ci/check.sh tests` on this tree.
- The Markdown tests failing on `main` and passing on this tree; `npm run typecheck` in `website/`.
- The timings of Wave 2G's `TOKEN` and of the old `HEADING` and `plainLinks`.

Not verified:

- `tools/ci/check.sh app`, `engine`, `build` and `links`, and the whole check: the rules leave the
  whole check to the orchestrator. The Swift verdict was only run on its selfcheck's lines and two
  made-up runs.
- Wave 2G's website suite under the new Node verdict. Its todo test was not run here; the selfcheck
  takes a suite with a todo test beside one that passed.
- GitHub's real rules on who may close or label an issue; Wave 2G's fake GitHub was read, not
  compared with GitHub.
- CI on Linux with GNU `sed` and `awk`: the new shell was run with macOS's bash 3.2, BSD `sed` and
  `awk` only.
