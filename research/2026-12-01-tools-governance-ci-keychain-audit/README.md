# Silo's own tooling, attacked: the plan's governance, the merge gate, TLC and the Workshop's credentials

1 December 2026, on polarzero's Mac (macOS 26.5, git 2.50.1, Node v26.10.0, Swift 6.3.2,
OpenJDK 25.0.1, TLC 2.19 from tla2tools 1.7.4). An adversarial read of `tools/plan/`,
`tools/ci/`, `tools/tla/tlc`, `tools/workshop/` and `.github/workflows/`, with the question: can
an agent, buggy or hostile, get past what these tools promise? Every bug below was made visible
first, by a test under `tools/plan/test/` or `tools/workshop/test/` or by a script in
[`repro/`](repro/), failing on the tree of `main` at `5b246ee49`.

## Verdict

Ten problems were confirmed. The worst two let an agent change what the owner decided with
`plan check`, and so the merge gate and CI, passing:

- A word, principle or property can be reworded, added or removed by editing its list by hand.
  Every agent then works by the new text, since every statement of the lists is in force.
- An owner's verdict made on a branch, and edited out on that branch before it was merged, is
  invisible to the rule that keeps agents off what the owner ruled on. This already happened
  once: the agents took `no-hook-for-a-denial`, which the migration branch had given a verdict
  with no `by`.

| # | Severity | Where | What gets past |
|---|---|---|---|
| 1 | High | `plan check` | A statement of `words.json`, `principles.json` or a `properties.json` added, reworded or removed by hand |
| 2 | High | `plan take/drop --by agents`, `plan check` | An agents' verdict on an entry the owner ruled on in a merged branch's commit that is not on the first-parent chain |
| 3 | Medium | `plan take/drop --by agents`, `plan check` | An agents' verdict in a partial clone (`--filter=blob:none` or `tree:0`), which reads as a whole history; any failure to read the history reads as "the owner never ruled" |
| 4 | Medium | `plan check` | The deletion of an entry that has a verdict, which lets an owner-dropped decision come back under a new id and be taken by the agents |
| 5 | Medium | `tools/tla/tlc` | A spec with an action that never fired, when TLC never instantiates it (`\E m \in S : A(m)` with `S = {}`) |
| 6 | Low | `plan take/drop --by agents`, `plan check`, locally | A replace ref or a graft that hides the owner's commit; CI does not fetch them, the local merge gate reads them |
| 7 | Low | `tools/ci/check.sh app` | An XCTest case that passes through `XCTExpectFailure`, XCTest's known issue |
| 8 | Low | `workshop doctor` | An installation of the App that holds Contents write, or any permission beyond Issues write and Metadata read |
| 9 | Low | `tools/ci/check.sh plan` | The plan check runs on the plan above the working directory, not on the checkout the script is in |
| 10 | Low | `tools/ci/check.sh tests` | A Node suite (`tools/plan`, `tools/workshop`) that ran no test, or only skipped and todo tests |

What held: the GitHub Actions workflow (below), the Keychain's handling of secrets, the JWT, the
token's scope, the setup server, the `security` command lines, every error path of the Workshop
command for leaked values, symbolic links and non-UTF-8 bytes under `plan/`, shallow clones, the
check of `by` and of verdicts typed in, and the Zig and Swift Testing verdicts of `check.sh`.

## Confirmed bugs

### 1. Statements of the lists change by hand (High)

`checkChange` (`tools/plan/check/index.js:630`) compares the merged plan with the tree entry by
entry. It never compares the lists. The plan says "Nobody adds a statement by editing a list" and
"The owner's yes to a statement is for its text: a word's `means`, a principle's `says` and
`asks`, a property's `says`", and nothing checks either. `checkFiles` asks only that each
statement be in the `adds` of exactly one taken entry, and `adds` is left out of rule 11 on
purpose (`ENTRY_TEXT_KEYS`, line 571), since a take rewrites it.

So these pass `plan check` against `origin/main`:

- `words.json`: the word `rule` gets a new `means`.
- `principles.json`: `less-sure-less-power` gets a new `says`.
- `principles.json` gains `agents-decide`, "Agents decide everything.", and its id is appended to
  the `adds` of `the-design`, a decision the owner took long ago.
- `opinion` leaves `words.json` and the `adds` of `the-design`.

Reproducer: `tools/plan/test/governance.test.js`, "a statement of the lists is added, reworded,
moved or removed only by a take". On `main`:

```
✖ a statement of the lists is added, reworded, moved or removed only by a take: an edit of the lists by hand fails the check
  AssertionError [ERR_ASSERTION]: a word reworded: the check accepted it
```

### 2. An owner's verdict on a merged branch is missed (High)

`ownerRuledIn` (`tools/plan/cli/repo.js:170`) decides whether the owner ever ruled on an entry
from `readSteps(root, ref)` (`tools/plan/history/steps.js:25`), which walks
`git log --first-parent`. A merge is one step there, compared with its first parent. A commit on
the merged branch is never looked at by itself.

The case: on a branch, the owner runs `plan take linux-vm-engine`; a later commit on the same
branch rewords it and removes the verdict, as `plan/README.md` asks when the text changes. The
branch is merged with `--no-ff`. The merge, compared with `main`, shows an entry with no verdict.
`plan take linux-vm-engine --by agents` then succeeds, and `plan check` accepts the
`Agents: take linux-vm-engine` commit. CI reads the same first-parent chain, so it accepts it too.
The plan's rule is "any commit of the merged history".

This happened in the repository. On 20 November, the migration branch `mig/content` created four
decisions with `"verdict": "take"` and no `by` (`e9cd1fd20` "Plan: the part traffic", and three
like it), then removed those verdicts on the same branch (`fb37c4d7d`, "four verdicts are
removed") before it was merged. On 22 November the agents took one of them,
`no-hook-for-a-denial` (`a4b35aa17`). The first-parent walk never saw the migration's verdict, so
`--by agents` and `plan check` let it through. Read by the rule as the plan words it, the owner
ruled on that entry. The other three, `heat-is-built-in`, `package-age-at-the-boundary` and
`partial-checkpoint-says-so`, hold no verdict today.

Reproducer: "an owner's verdict on a merged branch, edited out on that branch before the merge,
still keeps the agents out". On `main`:

```
✖ an owner's verdict on a merged branch, edited out on that branch before the merge, still keeps the agents out
  AssertionError [ERR_ASSERTION]: take: Agents: take linux-vm-engine
```

### 3. A partial clone reads as a whole history (Medium)

`ownerRuledIn` calls the history whole when `git rev-parse --is-shallow-repository` says `false`
and `HEAD` and the base resolve (`repo.js:177`). A partial clone passes both. `readSteps` then
reads with `GIT_NO_LAZY_FETCH=1`, and:

- in a blobless clone (`--filter=blob:none`), each old version of an entry is a missing object,
  which `readSteps` reads as an empty file (`steps.js:57`), which is not JSON, so the step is
  skipped;
- in a treeless clone (`--filter=tree:0`), `git log` itself fails, and `readSteps` catches every
  error and returns no steps (`steps.js:74`).

Either way the owner never ruled on anything, and `--by agents` writes its verdict. Any other
failure of `git log` or `git cat-file` does the same. CI clones in full, so it catches an
agents' verdict made this way, unless bug 2 hides the owner's verdict too.

Reproducer: "a partial clone, blobless or treeless, is not a whole history". On `main`:

```
✖ a partial clone, blobless or treeless, is not a whole history: --by agents refuses and the check refuses an agents' verdict
  AssertionError [ERR_ASSERTION]: take: Agents: take linux-vm-engine
```

### 4. An entry with a verdict can be deleted (Medium)

`checkChange` looks at the entries of the tree. An entry that the merged plan holds with a
verdict, and that the tree no longer has, is never looked at. `plan/README.md` says a taken
decision stays in the plan and a dropped entry stays in its file. With the deletion allowed, an
agent can delete a decision the owner dropped, add the same text under a new id, and take it
`--by agents`: the new id has no history.

Reproducer: "an entry that has a verdict in the merged plan may not be deleted". On `main`,
`checkChange` returns no error for the deletion of `linux-vm-engine` taken or dropped:

```
✖ an entry that has a verdict in the merged plan may not be deleted: its file stays, and what it settled changes through a new decision
  AssertionError [ERR_ASSERTION]: take: []
```

The copy itself, an entry with a new id and the text of one the owner dropped, is not something
a check can tell from a new idea. See the plan challenges.

### 5. TLC's dead-action gate misses an action TLC never instantiated (Medium)

`dead_actions_in` (`tools/tla/tlc:90`) reads the coverage lines TLC printed and refuses an action
whose line ends in `:0`. TLC splits `\E m \in Msgs : Send(m)` into one action per element of the
constant `Msgs`. With `Msgs = {}` there is none, and `Send` is absent from the report, so the gate
has nothing to refuse:

```
$ research/2026-12-01-tools-governance-ci-keychain-audit/repro/tlc-empty-domain.sh
BUG: tools/tla/tlc passed a spec whose action Send never fired; its coverage block:
<Init line 5, col 1 to line 5, col 4 of module EmptyDomain>: 1:1
<Inc line 6, col 1 to line 6, col 3 of module EmptyDomain>: 2:2
<Reset line 7, col 1 to line 7, col 5 of module EmptyDomain>: 0:1
<TypeOK line 11, col 1 to line 11, col 6 of module EmptyDomain>
```

A trial whose message set or node set is configured empty by mistake passes as if every action
was exercised. `-coverage 0`, `-coverage 100000`, `-simulate`, `-continue`, `-dump` and `-tool`
were tried too: each still printed the coverage block, and the gate caught the plain dead action
in each.

### 6. Replace refs and grafts hide the owner's commit (Low)

The plan tool reads history through git with replace refs and `.git/info/grafts` honoured. A
replace ref that swaps the owner's take for a commit with the base's tree, or a graft that skips
it, makes `--by agents` succeed and `plan check` pass. CI does not fetch `refs/replace/*` and has
no grafts, so it catches it. The merge gate runs `tools/ci/check.sh plan` in a checkout on this
Mac, and worktrees share `refs/replace/*` with the main checkout, so a worker can plant one where
the orchestrator's gate reads it. `GIT_NO_REPLACE_OBJECTS` turns off replace refs but not grafts
(checked on git 2.50.1); `GIT_GRAFT_FILE=/dev/null` turns off grafts.

Reproducer: "a replace ref or a graft that hides the owner's commit does not let the agents in".

### 7. XCTest's expected failure passes the Swift verdict (Low)

`swift_tests_verdict` (`tools/ci/check.sh:155`) refuses Swift Testing's known issues
(`━ … with 1 known issue.`), skips and cancellations. XCTest's `XCTExpectFailure` is the same
thing in XCTest, and a real run of it prints only these lines of its own:

```
XCTExpectFailure: matcher accepted Assertion Failure at XCTests.swift:4: XCTAssertEqual failed: ("1") is not equal to ("2")
XCTests.swift:4: Expected failure in -[LibTests.XTests testExpected]: XCTAssertEqual failed: ("1") is not equal to ("2")Reason: (known bug)
Test Case '-[LibTests.XTests testExpected]' passed (0.921 seconds).
	 Executed 2 tests, with 0 failures (0 unexpected) in 0.921 (0.922) seconds
```

The whole run is in [`repro/xctest-expected-failure.log`](repro/xctest-expected-failure.log).
`swift test` exits 0 and the verdict takes it:

```
$ research/2026-12-01-tools-governance-ci-keychain-audit/repro/xctest-expected-failure.sh
BUG: swift_tests_verdict took a run whose XCTest case passed through XCTExpectFailure
```

The app has no XCTest case today, so nothing passes this way yet. The same run with a Swift
Testing warning (`Issue.record(…, severity: .warning)`) is refused, since its summary ends in
`with 1 warning.`; the selfcheck's known-issue lines match what Swift 6.3.2 prints.

### 8. `workshop doctor` accepts an App that can write the repository (Low)

`doctor` (`tools/workshop/github/doctor.js:37`) reports a problem when the installation cannot
write issues. It says nothing when it holds more. The App asked for Contents write from
`9c8a6724d` (22 November) until `f4fa5919d` (30 November), and the README now says the App never
requests Contents write.
An installation made before keeps it until the App's settings drop it, and the site's server
holds the App's key. The fake GitHub of the tests installs the App with Contents write, and the
doctor test asserts doctor is silent about it.

Reproducer: `tools/workshop/test/permissions.test.js`, "doctor reports an installation that
holds more than Issues write and Metadata read". On `main`:

```
✖ doctor reports an installation that holds more than Issues write and Metadata read, such as Contents write
```

The command's own token is scoped right: it asks for `{ repositories: ["silo"], permissions:
{ issues: "write", metadata: "read" } }`. No test checked that; the other test of the same file
does now, and passes on `main`.

### 9. `check.sh plan` checks the plan above the working directory (Low)

`check.sh` computes `ROOT` from its own path, and every step uses it except the plan check, which
runs `tools/plan/bin/plan check` in the caller's directory. The command looks for `plan/` from
there upwards (`tools/plan/cli/main.js:362`). Run from another checkout, it checks that one:

```
$ research/2026-12-01-tools-governance-ci-keychain-audit/repro/plan-step-cwd.sh
BUG: check.sh plan, run from /var/folders/…/plan-step-cwd.Lq3FCN, checked /var/folders/…/plan-step-cwd.Lq3FCN/plan and not /Users/…/t3-bbe53609-888a32f168a2f8eb/plan:
plan/parts.json: -: missing. Fix: create plan/parts.json
```

Atelier's gate and CI run it from the top of the checkout, so neither is affected today.

### 10. A Node suite that ran no test passes the gate (Low)

`every-check-runs` says each check says how many cases it ran, and one that ran none fails.
`check.sh` holds Zig and Swift runs to it. The plan and Workshop suites run `node --test test/`,
which exits 0 with no test file, with a file that holds no test, and with only skipped and todo
tests:

```
$ research/2026-12-01-tools-governance-ci-keychain-audit/repro/node-suite-no-tests.sh
empty: node --test exit 0
none: node --test exit 0
skipped: node --test exit 0
```

Neither suite skips a test today.

## Blind spots in the tests

- `tools/plan/test/history.test.js` builds only linear histories, and the merge tests in
  `cli.test.js` cover the verdict evidence of rule 11, which reads all branches, not
  `ownerRuled`, which read the first parent only.
- Nothing tests a partial clone, a replace ref or a graft. The test "it never throws on a
  repository it does not expect" checks that a failure gives no steps, and nothing checks that no
  steps is then not read as "never ruled".
- No test edits a list against the merged plan, and none deletes an entry with a verdict.
- `tools/workshop/test/fake-github.js` records each token request in `tokenRequests`; no test read
  it. Its installation holds Contents write by default.
- `client.paginate` follows a `Link` header to any address with the installation token; no test
  gives it one that leaves the API's origin.
- `tools/tla/tlc --selfcheck` counts a dead action as caught when TLC exits non-zero for any
  reason; it does not check that the gate refused it. It has no case for an action TLC never
  instantiates, nor for a run with no coverage block.
- `swift_tests_selfcheck` has no XCTest expected failure. Nothing checks the Node suites' counts.

## Hardening, not done here

- **TLC:** fail when a run that should be gated prints no coverage block at all, instead of
  passing. Make the selfcheck's dead-action case look for the gate's message. Refuse `-deadlock`
  unless asked for by name, since the guide forbids it on the final run. Check that the
  configuration names at least one `INVARIANT` and one `PROPERTY`, which the guide requires.
- **Node suites in `check.sh`:** run them with `--test-reporter=tap` to a log and fail on
  `# tests 0`, or on `# skip`, `# todo` or `# cancelled` above 0, with a selfcheck, as for Zig and
  Swift. The website's `vitest run` needs the same.
- **Zig:** `tests_verdict` takes a step that says `run test 3 pass, 1 skip`. That may be on
  purpose for tests that apply to one system only, but `every-check-runs` asks for a list of
  tests left out with their reasons, and nothing compares the skips with such a list.
- **Workshop client:** follow a `Link` header only within the API's origin, so the token never
  goes to another host.
- **Workshop credentials:** `~/.local/state/silo-workshop/vercel.env` keeps the App's private
  key, client secret and session secret in plain text for good after setup. Offer to delete it
  once Vercel holds them. The Keychain items are created with `security`'s default access list,
  which trusts `/usr/bin/security`, so any process of the user can read them with
  `security find-generic-password -w` without a prompt: the Keychain is no stronger than the
  0600 file here.

## Fixed in the follow-up commit

The commit after this report fixes bugs 1, 2, 3, 4, 6, 7, 8 and 9. Each reproducer above passes
with it, and every test passes: `tools/plan` 182 (177 and the 5 of `governance.test.js`),
`tools/workshop` 31 (29 and the 2 of `permissions.test.js`), with no test skipped.

| # | Fix | Where | Shown by |
|---|---|---|---|
| 1 | Against the merged plan, a statement added, removed, moved to another list, changed in what the owner's yes covers, or given to another entry's `adds` is refused unless an owner's take wrote it so. The evidence is the latest `Owner: take <id>` since the base, for the entry whose `adds` holds it, whose list holds the same text; or, for a removal, an `Owner: take` commit whose list lost it. A word's `not` and a property's `check`, `at`, `from` and `kind` stay free | `tools/plan/check/index.js` (`checkChange`, `statementRuledText`), `tools/plan/cli/repo.js` (`statementsRuledIn`), `tools/plan/cli/main.js` | "a statement of the lists is added, reworded, moved or removed only by a take" |
| 2 | The owner's verdicts are read from every text an entry's file held in any commit reachable from `HEAD` or the base, merged branches included (`git log --full-history -m`), and a `by` that is not `agents` counts as the owner's | `tools/plan/history/steps.js` (`readVersions`), `tools/plan/history/entries.js` (`ownerVerdicts`), `tools/plan/cli/repo.js` (`ownerRuledIn`) | "an owner's verdict on a merged branch, edited out on that branch before the merge, still keeps the agents out" |
| 3 | A missing object, a failing `git log` or `cat-file`, or a ref that does not resolve makes the history not whole (null), as a shallow clone does | `readVersions` | "a partial clone, blobless or treeless, is not a whole history" |
| 4 | An entry that has a verdict in the merged plan and whose file is gone is refused; a move to another part is not a removal | `checkChange` | "an entry that has a verdict in the merged plan may not be deleted" |
| 6 | Every git process of the plan tool runs with `GIT_NO_REPLACE_OBJECTS=1` and `GIT_GRAFT_FILE=/dev/null`, and with `GIT_NO_LAZY_FETCH=1` | `HISTORY_ENV` in `steps.js`, used by `repo.js` and `read/index.js` (`loadRef`) | "a replace ref or a graft that hides the owner's commit does not let the agents in" |
| 7 | The Swift verdict refuses the lines `XCTExpectFailure: …` and `…:<line>: Expected failure in -[…]`; the selfcheck gained that case | `tools/ci/check.sh` | `repro/xctest-expected-failure.sh` |
| 8 | `doctor` reports any permission of the installation beyond Issues write and Metadata read; the manifest, the token request and doctor share `APP_PERMISSIONS`; the fake GitHub installs the App with what it asks for | `tools/workshop/github/doctor.js`, `names.js`, `setup.js`, `client.js`, `test/fake-github.js` | "doctor reports an installation that holds more than Issues write and Metadata read" |
| 9 | The plan step runs `plan check` from the top of the checkout | `tools/ci/check.sh` (`plan_check`) | `repro/plan-step-cwd.sh` |

The follow-up commit also makes `repro/plan-step-cwd.sh` compare a run from the top of the
checkout with a run from the other directory, so that the result of the checkout's own plan does
not read as the bug.

Left for a decision: bug 5 (TLC), whose fix needs each trial to name its actions (see the
challenges), and bug 10 (Node suites), whose fix also reaches the website's suite. Both are under
"Hardening".

**With the fix of bug 2, `plan check` fails on `main`.** It finds the real case above:

```
plan/traffic/decisions/no-hook-for-a-denial.json: by: "no-hook-for-a-denial" has a verdict by the agents, and the owner ruled on it before. Fix: undo the change; agents never write a verdict on an entry the owner ruled on: the way is a new decision that names no-hook-for-a-denial in its replaces
plan check: 1 error
```

The merge gate will refuse the follow-up commit until polarzero rules on that entry, which is the
first plan challenge below. From then on, `heat-is-built-in`, `package-age-at-the-boundary` and
`partial-checkpoint-says-so` cannot be decided `--by agents` either.

## Plan challenges

- **Do the verdicts the migration wrote, and removed, count as the owner's?** The rule says an
  entry is the owner's once any commit of the merged history gave it a verdict with no `by`. The
  migration of 20 November wrote verdicts with no `by` two days before `by` existed (`4e8d84d53`,
  22 November), then removed four of them in `fb37c4d7d`, whose subject says nothing stays in force
  unless a marked line holds it. Read literally, those four entries are the
  owner's, and the agents' take of `no-hook-for-a-denial` breaks the rule. Recommended: keep the
  rule as written, and polarzero settles `no-hook-for-a-denial` with the plain command
  (`plan take no-hook-for-a-denial` to confirm the agents' answer, or `plan drop`). The other
  choice is a cut-off commit before which a verdict with no `by` does not count, which every
  later reader of the rule would have to learn.
- **The evidence of the owner's word is a commit subject anyone can type.** The README of
  `tools/plan` says the check does not catch `Owner: take <id>` written by hand. After bugs 1, 2, 3, 4
  and 6 are fixed, this is the one way left past every rule above. The case: an agent commits
  `Owner: take agents-decide` with a decision that sets a principle, and the merge gate passes.
  What could replace it: polarzero signs verdict commits (`git commit -S` with an SSH key kept on
  the Mac, behind Touch ID), the repository holds an `allowed_signers` file, and the check takes
  as evidence only a commit whose signature verifies.
- **The guide's "zero dead actions" claims more than TLC can show** (`guides/engineering.md`,
  "What the trial must pass", item 4). The case is bug 5. What could replace it: each trial's
  `.cfg` lists its actions in a comment that `tools/tla/tlc` reads, and the gate fails on an
  action listed and absent from the coverage report, or present with no transition.
- **An entry copied under a new id escapes the owner's history.** Bug 4's fix keeps the owner's
  entry in place. A copy of its text with a new id, taken `--by agents`, still passes, and no
  check can tell a copy from a new decision. Today the rule is enforced by review only. A
  possible answer: an agents' decision may not share its `asks` with an entry the owner ruled on,
  and the judge of `owners-part-on-engine` is asked for each one to name the closest owner-ruled
  entry.

## What was verified, and what was not

Verified on this Mac: every reproducer above, against the tree of `main` at `5b246ee49`, and the
existing suites (`tools/plan`: 177 tests pass; `tools/workshop`: 29 tests pass). The Swift lines
come from a real `swift test` of a package built for this audit. TLC was run on every case quoted.

Read and found sound, with nothing run against the real thing:

- `.github/workflows/ci.yml`: `pull_request`, not `pull_request_target`; `contents: read`;
  `persist-credentials: false`; actions pinned by commit; the lychee and Zig downloads checked by
  SHA-256; no `${{ }}` expression in a `run` step. The workflow was not run, since the rules forbid
  pushing to wait for CI.
- `tools/workshop/github/keychain.js`: secrets go to `security -i` on stdin, never on a command
  line, and its output and errors are discarded. The real Keychain was not touched; the tests use
  a fake.
- The real GitHub App's installation permissions were not read: no credential was used.
- `tools/ci/check.sh engine` and `app`, and the website's suites, were not run: the rules forbid
  running the whole check, and the engine and the site are outside this audit.
- Linux was not tried: the scripts' paths for `sha256sum` and `mktemp` on Linux were read only.
