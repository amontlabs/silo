# The tools, CI, TLC and Workshop fixes of three audits, attacked again and merged as one branch

Run on 2 December 2026, on polarzero's Mac (macOS 26.5, bash 3.2, Node v26.10.0, git 2.50.1, TLC
2.19 from tla2tools 1.7.4), with the shell parts also run on the Linux test machine (Ubuntu
x86_64, mawk 1.3.4, GNU sed 4.9, bash 5.3, Node v26.13.1).

The branch `chore/unified-hardening-audit` starts at `main` (`2b847a3b7`) and holds, in four
commits, the fixes of three audits that were never merged:

| Audit | Branch | Commits taken |
|---|---|---|
| Silo's own tooling (`tools/plan`, `tools/workshop`, `tools/ci/check.sh`) | `audit/governance-security` | `eb5e4a257` and the tests of `cb23d95cb` |
| The Workshop's web security | `audit/workshop-web-security` | `ff0321af9` and the tests and fake GitHub of `d463082b1` |
| A counter-audit of both | `t3/e9309566` | `28fab2814`, the Markdown tests of `e8c467370`, and its two patches to `tools/plan` (`wave2e-since-base-test.patch`, `wave2e-since-base-fix.patch`) |

Their reports stay on those branches. This page says what this audit found in the counter-audit's
fixes, what it fixed on top, and what every suite gives on the merged tree.

## Verdict on the counter-audit

Its fixes hold. Each attack below was run on the merged tree.

| Fix | Attack | Result |
|---|---|---|
| `plan check` replays each `Owner: take` since `origin/main` | The owner takes `no-detour` on a branch that `main` merges as its second parent; an agent then writes the old text of `rule` back | Refused. On the real history, with `origin/main` 74, 116 and 152 commits behind (1, 2 and 11 owner takes, with merges), the check gives no error beyond the known one |
| The same | The take is made on a branch that started before the base | Counted once merged; deleting the entry is refused |
| The same | The owner drops `model-tool` since the base; an agent deletes it, or turns it into a take with or without `"by": "agents"` | Refused, each |
| Rule 11 | An agent changes the `answer` or the `sets` of an entry the owner took since the base, in a commit named `Plan:` or left uncommitted, and keeps the verdict | Refused, each, and the same for an entry taken in the base |
| `\* ACTIONS:` in `tools/tla/tlc` | Two `ACTIONS` lines; tabs and commas; `Send` beside `SendReply`; an empty or misspelled line; a comment after the names; a regex in a name; the line inside `(* *)` | Each read as it should, or refused. `SendReply` in the report never stands for `Send` |
| The same | `--allow-dead-actions` | Skips the whole gate, as documented |
| `check.sh tests` | A suite with no test, only skipped tests, only todo tests, or a `describe` marked todo; a file with no test; a test that calls `process.exit(0)` itself; a file that throws or never settles after its tests | Refused, or failed by the runner's exit code. One case gets through; it is under "Not fixed" |
| `check.sh tests` | The website suite with its 3 skipped film checks and the todo sign-in test | Taken: 167 tests, 163 passed, 4 skipped or todo |
| `Markdown.tsx` | 20,000 `[`; 2,000 spaces inside a heading; `[a](`, `[a](x`, `[a]((x` and `[a](x(` each repeated 80,000 times | Linear: under 4 ms for each repeated opener |

Two of the attacks found something the counter-audit left. A third probe of `Markdown.tsx` found
one more. They are fixed in this branch, below.

## Fixed on top

| Where | What | Severity |
|---|---|---|
| `tools/plan` | An entry the agents took or dropped since the base could be deleted: only the owner's verdicts were protected | Low |
| `tools/tla/tlc` | On `main`, an action reached through `INSTANCE` that never fires passes the gate. The counter-audit's gate refused it, but only because it refused every name of the form `S!Step`, and its message blamed an empty `\E` | Medium on `main` |
| `tools/tla/tlc` | A `.cfg` saved with CRLF line ends was refused: `names what is not an action's name: SendReply^M` | Low |
| `website/src/workshop/Markdown.tsx` | A heading or a list item with many spaces followed by U+2028 or U+2029 took quadratic time: 843 ms at 50,000 spaces | Low |
| `website/src/workshop/Markdown.tsx` | `# C#` read "C": a closing `#` was removed even with no space before it | Low |
| `website/src/workshop/Markdown.tsx` | A list nested 2,000 deep threw `RangeError: Maximum call stack size exceeded` in render, and the page failed | Low |
| `tools/plan/README.md` | It still described the evidence the counter-audit's patch replaced | Doc |

Each was shown failing before its fix, by a test or a run:

- `tools/plan/test/governance-merges.test.js`, "an entry the agents took or dropped since the
  base is not deleted": `linux-vm-engine … deleted: the check accepted it`.
- `main`'s `tools/tla/tlc` on a spec whose `S == INSTANCE SubDead` has a `Back` that never fires:
  exit 0. TLC's report has one line for the instance, `<S!Step line 4, col 1 to line 4, col 1 of
  module InstDead>: 2:2`, and no line for `S!Back`. Even a bare `INSTANCE Sub` shows only `Step`.
  With `EXTENDS Sub`, both actions get their own line.
- `website/src/workshop/markdown.test.tsx`: `expected 843.10 to be less than 250`,
  `expected 'C' to be 'C#'`, and `expected 5000 to be 32` for the depth of the nested list.

### How each is fixed

- `tools/plan`: `decidedVerdicts(versions)` gives every entry that any version of its file in the
  history of `HEAD` or the base gave a verdict, the owner's or the agents'. Such an entry's file must
  stay. Across `main`'s history, 259 entries were ever decided, 25 of them by the agents, and every
  one still has its file.
- `tools/tla/tlc`: a name in `\* ACTIONS:` may be qualified (`S!Step`). The message for a missing
  action names the three causes: an `\E` over an empty set, an action folded into another of the
  same `INSTANCE`, or a name that is not an action. Carriage returns are dropped from the `.cfg`.
  The selfcheck refuses a spec whose instanced `S!Back` never fires, by the gate's own message, and
  fails when qualified names are refused. Item 4 of "What the trial must pass" in
  `guides/engineering.md` says to define a trial's actions in the spec or a module it `EXTENDS`.
- `Markdown.tsx`: the heading and item expressions end at the spaces after the marker, and the
  text is the rest of the line. A closing run of `#` is removed only after a space or when it is
  all the text. Lists nest at most 32 deep; a deeper item stays at the 32nd level. Every one of
  the plan's notes parses exactly as before.

## Not fixed

- **A Node test still running when the process calls `process.exit(0)` disappears.** `node --test`
  then exits 0 and reports only the tests that finished before it, so `check.sh tests` takes the
  run. This is the same on `main`. Vitest refuses the same case itself (`process.exit unexpectedly
  called`, exit 1). Catching it in `node --test` would need the suites to run with
  `--test-isolation=none`, which changes how their files share a process.
- **The `\* ACTIONS:` list is only as complete as its writer.** A trial that leaves out `Send`
  passes. The guide says to read the list from the spec.
- **A commit named `Owner: take <id>` can be typed by anyone.** The first audit raised this as a
  plan challenge, with signed verdict commits as the answer. It is still the one way past rule 11.
- **`origin/main`, the base of `plan check`, is shared by every worktree of this repository.** An
  agent that moves it with `git update-ref` moves the base of every merge gate on this Mac until the
  next fetch. This is the same kind of trust as the commit subjects above.
- **A verdict removed by hand passes.** This is the documented way to change a decided entry's
  text. An owner's drop made since the base can be undone this way: the entry is then back before
  the owner, undecided.
- **On a shallow or partial clone**, the history of verdicts cannot be read, and only the merged
  plan and the owner's takes since the base protect a decided entry from deletion. CI fetches the
  whole history (`fetch-depth: 0`).
- **Anyone can stop sign-ins on a Workshop instance for a minute** (the first Workshop audit's W3):
  30 made-up callbacks a minute spend the instance's whole token exchange allowance. Fixing it
  needs a ruling on which caller address the server may trust. The test stays `todo`.

## The check of `plan/` reports one error, on purpose

`tools/ci/check.sh plan` on this branch, as on `main`:

```
plan/traffic/decisions/no-hook-for-a-denial.json: by: "no-hook-for-a-denial" has a verdict by the agents, and the owner ruled on it before. …
plan check: 1 error
```

The migration of 20 November gave this entry a verdict with no `by`, so the rule counts it as the
owner's, and the agents' take that followed breaks the rule. polarzero settles it with
`plan take no-hook-for-a-denial` or `plan drop no-hook-for-a-denial`. No agent writes its verdict,
and this branch leaves it as it is.

## Results on the merged tree

| Command | Result |
|---|---|
| `tools/tla/tlc --selfcheck`, bash 3.2 | ok: clean passed; unnamed actions, dead action, action never instantiated, dead action through `INSTANCE`, safety violation and livelock caught |
| `tools/ci/check.sh tests` | all checks passed. website: node 167 tests, 163 passed, 3 skipped (no films in `films/`), 1 todo (sign-ins); vitest 63 tests, 63 passed. `tools/plan`: 192 passed. `tools/workshop`: 31 passed |
| `npm run typecheck`, `npm run build` in `website/` | exit 0, exit 0 |
| `tools/ci/check.sh plan` | exit 1, the one error above and no other |
| The Swift and Zig verdict selfchecks of `check.sh`, run on their own | ok |
| The verdict and gate functions on the same logs, on the Linux machine | the same output as on the Mac |

The reproducers of the two tooling audits, run against this tree, all pass:

| Reproducer | Result |
|---|---|
| `plan-step-cwd.sh` | ok: `check.sh plan` checks this checkout's plan from any directory |
| `tlc-empty-domain.sh`, both versions | ok: refused |
| `xctest-expected-failure.sh` | ok: refused |
| `node-suite-verdict.sh` | ok: no test file, a file with no test and only skipped or todo tests refused; a passing suite taken |
| `node-suite-no-tests.sh` | prints `node --test`'s own exit codes, 0 each, which `check.sh` no longer takes alone |

## What was not verified

- The whole of `tools/ci/check.sh`: its `engine`, `app` and `links` parts did not run. The Swift
  verdict ran on its selfcheck's lines only.
- TLC itself on Linux. The parser and the gate ran there on the Mac's TLC output.
- The deep list in a real browser. It was rendered in jsdom only.
- GitHub's real rules on who may close or label an issue. The fake GitHub was changed to match
  GitHub's documentation, not compared with GitHub.
