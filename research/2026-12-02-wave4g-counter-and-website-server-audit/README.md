# The merged tools, CI, TLC and Workshop fixes attacked a third time, and the Workshop's server audited

Run on 2 December 2026, on polarzero's Mac (macOS 26.5, bash 3.2, Node v26.10.0, git 2.50.1, TLC
2.19 from tla2tools 1.7.4, Vitest 5.1.1).

The branch `audit/wave6e-counter-wave4g-website-server` starts at `chore/unified-hardening-audit`
(`9c9fc890c`), the branch that merged three audits' fixes
([`2026-12-01-tools-ci-workshop-unified-hardening/`](../2026-12-01-tools-ci-workshop-unified-hardening/)).
This audit did two things:

1. It attacked that branch's fixes again: `tools/plan`'s rule 11, the dead-action gate of
   `tools/tla/tlc`, the test verdicts of `tools/ci/check.sh`, and `Markdown.tsx` and `RichText.tsx`.
2. It read every file of the Workshop's server (`website/server/`, `website/api/workshop.cjs`) line
   by line, and `.github/workflows/ci.yml`. The first Workshop audit
   (`audit/workshop-web-security`, findings W1 to W3) is not repeated here.

Nothing was sent to GitHub or to the deployed site. Every server attack ran against the fake GitHub
of `website/scripts/fake-github.mjs`.

## Findings

| Severity | Id | Where | What | Status |
|---|---|---|---|---|
| Medium | T1 | `tools/tla/tlc` | A trial whose invariant is violated passes when TLC runs with `-continue` | Fixed |
| Low | C1 | `tools/ci/check.sh` | A Node test marked `expectFailure` that fails counts as passed | Fixed |
| Low | C2 | `tools/ci/check.sh` | A Vitest test marked `it.fails` that fails counts as passed | Fixed |
| Low | C3 | `tools/ci/check.sh` | A committed `.npmrc` can filter tests out of a suite without a trace | Not fixed: plan challenge 1 |
| Low | S1 | `website/server/snapshot.mjs` | Comments on pull requests and other issues push older Workshop comments off the page | Not fixed: plan challenge 2 |

### T1: a violated invariant passes under `-continue`

`-continue` tells TLC to go on after a violated invariant. TLC then prints the violation and its
trace, and exits 0. `tools/tla/tlc` takes TLC's exit code as the run's result. When every action is
named in the `.cfg` and fires, the dead-action gate passes too, so the wrapper exits 0.

```
$ tools/tla/tlc -continue Bad.tla      # Inc == x < 3 /\ x' = x + 1, TypeOK == x \in 0..2
Error: Invariant TypeOK is violated.
Error: The behavior up to this point is:
...
<Inc line 5, col 1 to line 5, col 3 of module Bad>: 3:6
<Reset line 6, col 1 to line 6, col 5 of module Bad>: 0:1
$ echo $?
0
```

The guide (`guides/engineering.md`, "What the trial must pass") counts a trial only when its safety
invariant passes TLC. It forbids `-deadlock` and `--allow-dead-actions` on the final run, not
`-continue`. A liveness violation or a deadlock under `-continue` still exits 13 or 11.

Reproducer: case 6b of `tools/tla/tlc --selfcheck`. On the audited tree it fails:

```
tlc: selfcheck: Continued was not refused
```

Fix: after TLC exits 0, the wrapper fails the run when TLC's output has a line that starts with
`Error: `. TLC starts every error it reports so. A spec cannot print such a line itself: `Print` and
`PrintT` quote every string they print. The check runs before the dead-action gate, so
`--allow-dead-actions` does not skip it. The same run now ends:

```
tlc: TLC reported an error and still exited 0, as it does under -continue after a violated invariant; the run does not pass
```

### C1 and C2: an expected failure counts as a pass

Node 26's `test(name, { expectFailure: true }, fn)` and Vitest's `it.fails(name, fn)` pass when the
test throws. The runners print it, but `check.sh` reads only the counts:

```
✔ critical (0.09025ms) # EXPECTED FAILURE          node --test; the summary says "ℹ pass 2"
      Tests  1 passed | 1 expected fail (2)         vitest run
```

`check.sh` already refuses the same thing in Swift: a known issue (`withKnownIssue`) and an XCTest
failure `XCTExpectFailure` expected. A Node or Vitest test that is red can be marked this way and
the merge gate takes it, while a skipped test at least shows in the count.

Reproducers: two cases added to `node_tests_selfcheck`. On the audited tree they fail:

```
check.sh: a suite with a failure its test expected was taken
check.sh: a vitest run with a failure its test expected was taken
```

Fix: `node_tests_runs` gives each run a sixth number, its expected failures: the lines node marks
`# EXPECTED FAILURE` after a test's time, and the `N expected fail` of vitest's summary.
`node_tests_verdict` refuses a run with any, as the Swift verdict refuses a known issue. The
repository has no test marked either way today.

### C3: a committed `.npmrc` filters tests out

npm reads `.npmrc` in the directory `npm --prefix DIR test` runs in. Its `node-options` setting
becomes `NODE_OPTIONS` for the test script. With `node-options=--test-name-pattern=keep` in
`tools/plan/.npmrc`, `node --test` runs only the tests whose name matches. The others are not
counted as skipped: they are left out.

```
✔ keep (0.417667ms)
ℹ tests 1
ℹ pass 1
ℹ fail 0
```

The test named `critical`, which throws, never ran. The repository has no `.npmrc` today. The same
effect can be had by editing the `"test"` script in `package.json`, which a reviewer reads. A
`.npmrc` is a hidden file a reviewer may not open. It can also set `script-shell` to a script that
prints a passing summary.

### S1: comments elsewhere in the repository push Workshop comments off the page

A full refresh reads the repository's newest comments, 15 pages of 100
(`SNAPSHOT.fullCommentPages`), and keeps those on Workshop issues. GitHub's list of a repository's
comments also holds the comments on pull requests and on issues the Workshop does not show. Once
1,500 newer comments exist anywhere in `amontlabs/silo`, an older Workshop comment leaves the
snapshot at the next full refresh, every 10 minutes. `GET issue` then answers `more: true`, and the
page does not read `more`: the thread shows fewer comments, or "No comments yet".

Run against the fake GitHub with one page (`fullCommentPages: 1`): a comment on issue #1, then 100
comments on a pull request. `GET issue?n=1` answered `comments: []` and `more: true`.

This follows the snapshot's documented bounds, so it is a plan challenge and not a bug.

## The counter-audit of the merged fixes

### `tools/plan`: rule 11 held

Each attack is a test in `tools/plan/test/governance-counter.test.js`. All of them are refused on
the audited tree.

| Attack | Result |
|---|---|
| `git mv` of a taken entry to another part, with its answer changed, in one commit | Refused on `answer` |
| A taken entry deleted, then written again under the same id in another part with the verdict `drop` | Refused on `verdict` |
| `git revert` of the owner's take since the base, then an agents' verdict on the entry | Refused on `by` |
| An answer changed under the owner's verdict, in a commit named `Agents: take the-design` | Refused on `answer`: the commit's file has no `"by": "agents"` |
| A word changed on one branch of an octopus merge, beside an owner's take on another | Refused on the word |
| `"verdict": "take"`, and `"by": "agents"` followed by a second `"by": null` | Refused: not in canonical form (rule 2) |

The one way past rule 11 is still a commit whose subject is typed as the owner's, already a plan
challenge of the first tooling audit. `ownerTakesSince` widens it a little: any commit named
`Owner: take <id>` since the base makes every change it brings to the lists the owner's, whether
or not the commit changed that entry. It is the same trust in a subject.

### `tools/tla/tlc`: the gate held, except T1

| Attack | Result |
|---|---|
| `LOCAL INSTANCE Sub` whose `Back` never fires | Refused: `Back` is not in the report |
| `P(y) == INSTANCE ParSub WITH z <- y`, `P(x)!Back` never fires | Refused as dead: TLC reports `<P!Back … of module Par (7 22 7 30)>: 0:0` |
| A `.tla` with a UTF-8 BOM and CRLF line ends, and its `.cfg` in CRLF | Read as usual: the dead `Never` is refused |
| A fake coverage block printed by `PrintT` from a `POSTCONDITION` | No effect: `PrintT` quotes every string, so no line it prints starts with `The coverage statistics` |
| `-continue` on a spec whose invariant is violated | Passed: T1 |
| `-continue` on a liveness violation or a deadlock | Refused: TLC exits 13 and 11 |

The `Send`/`SendReply` prefix case, `\* ACTIONS:` inside `(* *)`, and an action under `\E` over an
empty set were attacked by the previous audit and still hold.

### `tools/ci/check.sh`: C1, C2 and C3

| Attack | Result |
|---|---|
| A test that prints a summary of its own (`ℹ tests 5` …, or `Tests  5 passed (5)`) | Refused: one more run than expected |
| ANSI colors around the summary | Taken as without colors |
| `NODE_OPTIONS=--test-name-pattern=…` in the environment | Taken, with the other tests left out. The merge gate's environment is the orchestrator's |
| The same through a committed `.npmrc` | Taken: C3 |
| Node `expectFailure`, Vitest `it.fails` | Taken: C1, C2 |
| A `node.config.json` beside the suite | No effect: Node 26 reads it only with `--experimental-default-config-file` |

### `Markdown.tsx` and `RichText.tsx`: no new finding

`website/src/workshop/hostile-text.test.tsx` holds each attack, and passes on the audited tree.

- One line of 80,000 characters (four times `CUTS.body`) of each of these shapes goes through
  `inline` in under 500 ms: `> ` repeated, `*_~` repeated, `|` repeated, 40,000 `[` then 40,000
  `(`, `[a](https://x.test/(` repeated, `` `a `` repeated, `https://.` repeated, and
  `[https://x.test/[` repeated. Neither file parses blockquotes, emphasis or tables, so those are
  plain text.
- Blockquotes nested 5,000 deep, one level per line, render without running out of stack.
- No link is made with an address that is not `http:` or `https:`, for `javascript:` in mixed case,
  with a tab, a newline, a leading space or NUL inside, as `&#x6a;avascript:`, `vbscript:`,
  `data:text/html`, `//evil.test`, `\\evil.test`, `/\evil.test` or `file:`. Raw HTML in a comment
  stays text. Neither file uses `dangerouslySetInnerHTML`. The only `innerHTML` in `website/src/` is
  in `home.ts` and the films, and holds only the films' own data.

A line of `` `a `` repeated makes one `<code>` element for every two characters. That is linear, and
GitHub renders the same text the same way.

## The Workshop's server

Every file of `website/server/`, `website/api/workshop.cjs` and `.github/workflows/ci.yml` was read
in full. Apart from S1, no attack found anything. The ones that could be run are tests in
`website/scripts/workshop-counter.test.mjs`, and pass on the audited tree.

| Area | What was looked for | Result |
|---|---|---|
| Sessions (`session.mjs`) | Forged, reused or cross-purpose cookies | AES-256-GCM with a fresh 12-byte IV per seal, a key per purpose through HKDF-SHA256 and the purpose as AAD. `__Host-`, `HttpOnly`, `Secure`, `SameSite=Lax`, `Path=/`. Input over 8,192 characters or not base64url is refused before decryption |
| Sign-in (`workshop.mjs`) | `state` replay, login CSRF, open redirect | `state` is 32 random bytes, sealed in a sign-in cookie, compared in constant time and used once per instance. PKCE `S256` and `repository_id`. 14 return addresses (`//evil.test`, `/\evil.test`, `/workshop/%2e%2e/%2e%2e/evil`, `/workshop%2f%2fevil.test`, CRLF, ` `, `javascript:` …) end at `/workshop?signin=failed` or stay under `/workshop` |
| App token (`app-auth.mjs`) | Key or token in logs, clock skew, concurrent fetches | `iat` is 60 s in the past and `exp` 8 minutes ahead. One fetch at a time (`pending`). Errors and logs carry statuses only |
| Cross-site writes | `text/plain` POST, `Origin: null`, look-alike origins | Every POST needs `Origin` equal to the site and `X-Workshop: 1`. 8 variants refused with 403, and nothing reached GitHub |
| Caller address | `X-Forwarded-For`, `X-Real-IP`, `X-Vercel-Forwarded-For`, `Forwarded` | The server reads none: ceilings are per person (GitHub id) or per instance. 20 writes with 20 spoofed addresses, then the 21st is 429 |
| Bot attribution | Mentions, `Fixes #1`, `/close`, a hidden marker or an image in a visitor's text | Posted with the visitor's token. The issue the bot opens holds only the plan's title, the site's link and the marker |
| Input | `__proto__`, `constructor`, 20,000-deep JSON, numbers as text | 400 for each. Entries are a `Map`; no input is spread into an object |
| GitHub paths (`github.mjs`) | Injection into REST paths, `Link` header redirects | Paths are built from the configured repository and integers checked as such. GraphQL takes variables. `Link` is followed only under `https://api.github.com/`, and redirects are refused |
| Caches (`snapshot.mjs`) | A user's answer cached publicly | `state` and `issue` read no cookie and set none: the same answer with and without a session, `public` only when it is 200 |
| Memory | Maps that grow with requests | Every map is bounded: 10,000 keys, 100 unlabelled proposals, 500 patches, one opening per plan entry |
| CI (`ci.yml`) | Fork pull requests, unpinned actions, cache poisoning | `pull_request` only (no secrets), `contents: read`, actions pinned to commit hashes, `persist-credentials: false`, lychee and Zig checked against SHA-256, npm's cache is per branch |

## Results after the fixes

| Command | Result |
|---|---|
| `tools/tla/tlc --selfcheck` | ok: clean passed; unnamed actions, dead action, action never instantiated, dead action through `INSTANCE`, safety violation, safety violation under `-continue` and livelock caught |
| `tools/ci/check.sh tests` | all checks passed. website: node 173 tests, 169 passed, 3 skipped (no films in `films/`), 1 todo (W3's sign-in test); vitest 74 tests, 74 passed. `tools/plan`: 198 passed. `tools/workshop`: 31 passed |
| `npm --prefix website run typecheck`, `npm --prefix website run build` | exit 0, exit 0 |
| `tools/plan/bin/plan check` | exit 1, with the one known error on `no-hook-for-a-denial`, which waits for polarzero's ruling |

`check.sh tests` runs `node_tests_selfcheck` first, then the three suites. The suites hold the tests
this audit added: 6 in `website/scripts/workshop-counter.test.mjs`, 11 in
`website/src/workshop/hostile-text.test.tsx` and 6 in `tools/plan/test/governance-counter.test.js`.

## What was not verified

- The shell changes on Linux. The `awk` added to `node_tests_runs` uses only what the existing
  lines use, but it ran on the Mac only.
- The whole of `tools/ci/check.sh`: its `engine`, `app` and `links` parts did not run.
- A Vitest test with a `retry` option. It may count a test that fails and then passes as passed,
  which the repository's rules call a fix item; whether the summary shows it was not tried.
- Anything on the deployed site or the real GitHub, including which headers Vercel adds.

## Plan challenges

1. **Package manager settings beside a test suite (C3).** `check.sh` trusts that `npm test` runs
   what `package.json` says. A committed `.npmrc` beside a suite changes that without touching
   `package.json`: `node-options=--test-name-pattern=keep` leaves every other test out of the
   counts. I would have `check.sh tests` refuse a `.npmrc` in `website/`, `tools/plan/` and
   `tools/workshop/`, so that a suite's settings live in its `package.json` only. None exists
   today. The cost: a suite that one day needs a registry setting must put it elsewhere.
2. **Which comments the Workshop keeps (S1).** The snapshot reads the newest 1,500 comments of the
   whole repository, pull requests included, so how long a Workshop comment stays on the page
   depends on activity elsewhere in the repository. Case: once agents' pull requests gather 1,500
   comments from bots and reviews, every older comment on a feature's thread disappears from the
   Workshop, and the thread reads "No comments yet". In its place, I would list each Workshop
   issue's own comments for the issues whose comment count changed (the count is in the issue
   list the snapshot already reads), and have the page link to GitHub when `more` is true.
