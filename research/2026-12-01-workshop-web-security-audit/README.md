# Workshop web security audit, 1 December 2026

## Executive verdict

The Workshop's API holds up well against an outsider. Sign-in, sessions, cross-site writes, the
App's token, the GitHub calls and the CDN caching showed no hole: no forged session, no open
redirect, no cross-site write, no write as the bot carrying a visitor's text, and no token in any
answer or log. The page puts nothing from GitHub into the document as HTML, and every link it
makes from GitHub text is `http:` or `https:`.

The audit confirmed 3 bugs, each with a reproducer that fails on the audited tree. Two are in the
page, where it reads what any GitHub account can write. The third is in sign-in.

| Severity | Count | Bugs |
|---|---|---|
| Critical | 0 | |
| High | 0 | |
| Medium | 2 | W1 (a visitor marks their own proposal Built), W3 (anyone can stop sign-ins on an instance) |
| Low | 1 | W2 (hostile comments freeze the page) |

- **Audited commit:** `2ecac432cab0934278533b3fdc571d7f24c8987e`, on the branch
  `audit/workshop-web-security`.
- **Scope:** `website/server/`, `website/api/`, `website/src/workshop/`, `website/src/home.ts`,
  `website/index.html`, `website/workshop/index.html`, `website/scripts/prepare-vercel.mjs`,
  `website/scripts/workshop-dev.mjs`, `website/vite.config.ts`, `vercel.json` and
  `tools/workshop/model/`. Every file of the server and every component that shows GitHub text was
  read in full.
- **Machine:** Apple M4 Max, 16 cores, Darwin 25.5.0, Node.js 26.10.0.
- **Method:** every reproducer runs against the fake GitHub of `website/scripts/fake-github.mjs`
  or on the page's own functions. Nothing was sent to the real GitHub or to the deployed site.

## Confirmed bugs

### W1 (Medium): a visitor can mark their own proposal Built on the official site

**Where:** `website/src/workshop/plan.ts:341-345`, `proposalStatus`.

```ts
function proposalStatus(live: LiveIssue): Status {
  if (live.state === 'closed' && live.reason === 'completed') return 'built';
  ...
```

**Root cause.** The page shows a proposal as Built when its GitHub issue is closed as "completed".
GitHub lets the author of an issue close it with either reason, without any access to the
repository. The Workshop's visitors are the authors of their proposals: the site opens each
proposal with the visitor's own token. So the reason is the visitor's to set, and the page shows it
as the project's own status.

No legitimate path needs this. The owner declines a proposal with `workshop decline` (closed as
"not planned", shown Declined). A proposal the plan takes becomes an entry with `suggested_in`, and
the page then shows it as that entry, with the plan's status, not as a proposal. "Built" is a word
of the plan for features (`workshop-state-words`).

**Exploit.** Any GitHub account:

1. Sign in to the Workshop and propose "Silo uploads your SSH keys to us".
2. On github.com, close that issue and pick "Close as completed".
3. At the next refresh (30 seconds at most), the Workshop lists the proposal with a green Built
   tag, in Features or in Technical, under the visitor's name.

**Reproducers.**

- `website/scripts/workshop-security.test.mjs`, "the author of a proposal, with read access only,
  can close it on GitHub as completed, and state reports it so": a visitor with read permission
  proposes through the site, closes the issue with their own token, and `GET state` reports
  `{ kind: 'suggestion', state: 'closed', reason: 'completed', author: 'mallory' }`. It passes: it
  shows that the API carries the author's reason. The fake GitHub now follows GitHub's rule for
  authors: they may close their own issue, and their label changes are dropped.
- `website/src/workshop/plan.test.ts`, "a proposal closed as completed on GitHub is not shown as
  built: its author can close it so". It fails on the audited tree:

```
AssertionError: expected [ [ 41, 'built', true ], …(2) ] to deeply equal ArrayContaining{…}
-     "undecided",
+     "built",
```

### W2 (Low): a run of `[` in a comment freezes the page

**Where:** `website/src/workshop/RichText.tsx:6`, the `TOKEN` regular expression of `inline`.

```ts
const TOKEN = /(`[^`\n]+`)|\[([^\]\n]+)\]\((https?:\/\/...)\)|.../g;
```

**Root cause.** A link's label is `[^\]\n]+`: it may hold `[`. From every `[` of a line, the
engine reads to the end of the line looking for `]`. A line of n `[` therefore costs n²/2 steps.
The server cuts an issue body at 20,000 characters and a comment at 5,000
(`website/server/issues.mjs`, `CUTS`), and keeps 100 comments per issue.

Measured on this machine with Node.js 26, one line of `[`:

| Length | Before | With the label written `[^[\]\n]+` |
|---|---|---|
| 5,000 | 16 ms | 0.2 ms |
| 10,000 | 49 ms | under 0.1 ms |
| 20,000 | 421 ms | under 0.1 ms |
| 40,000 | 2,158 ms | under 0.1 ms |

**Exploit.** Any GitHub account comments 100 times on a Workshop issue on github.com, each comment
5,000 `[`, and edits the body of a proposal of theirs to 20,000 `[`. Every visitor who opens that
thread spends 3.8 seconds in `inline` on this M4 Max, and more on a phone. The page re-renders
every open thread on each keystroke in any comment box (`drafts` lives in `useWorkshop`), so the
thread cannot be used. A link to the thread (`/workshop#technical/<id>` or a proposal's row) opens
it directly.

**Reproducer.** `website/src/workshop/richtext.test.tsx`. Both tests fail on the audited tree:

```
FAIL  reads a body and 100 comments of nothing but "[" in linear time
AssertionError: 3070 ms: expected 3069.9705409999997 to be less than 250

FAIL  a label holds no "[": the link is the innermost bracketed text before its address
-     "b",
+     "a [b",
```

The second test pins the behaviour of the corrected expression, which is also what CommonMark does
with `[a [b](https://x.test/c)`.

### W3 (Medium): anyone can stop sign-ins on an instance

**Where:** `website/server/workshop.mjs:29-49` (`BUDGET.tokenExchangesPerMinute`, the `exchange`
ceiling) and `website/server/workshop.mjs:907-934` (`GET callback`).

**Root cause.** Every callback that reaches GitHub's token endpoint spends one of 30 exchanges a
minute, and the allowance is one for the whole instance. A sign-in cookie and its `state` cost one
anonymous `GET /api/workshop/login`. A callback with that `state` and a made-up `code` spends an
exchange before GitHub refuses the code.

**Exploit.** 30 pairs of plain GETs a minute, from one client and without a GitHub account. Every
real sign-in on that instance then ends at `/workshop?signin=failed` until the minute is over. The
existing test "made-up sign-ins cannot stop existing sessions from refreshing their token" shows
that this was weighed for sessions (refreshes have their own allowance), but not for new sign-ins.

**Reproducer.** `website/scripts/workshop-security.test.mjs`, "made-up sign-ins from an anonymous
client cannot stop another person from signing in". It is marked `todo`, so `npm test` reports it
without failing, until the plan challenge below is ruled:

```
⚠ made-up sign-ins from an anonymous client cannot stop another person from signing in # deferred: …
  AssertionError [ERR_ASSERTION]: Expected values to be strictly equal:
  + '/workshop?signin=failed'
  - '/workshop?open=3'
```

## Fixed in the follow-up commit

| Bug | Fix | Reproducer now |
|---|---|---|
| W1 | `proposalStatus` (`website/src/workshop/plan.ts`) no longer turns "completed" into Built. A proposal closed as "not planned" still shows Declined; any other closed proposal shows Proposed, and its thread says it is closed on GitHub. | `plan.test.ts` passes |
| W2 | A link's label in `TOKEN` (`website/src/workshop/RichText.tsx`) is `[^[\]\n]+`: a search from each `[` stops at the next `[`, so the time is linear in the line's length. The body and 100 comments of the test take 5 ms instead of 3,070 ms. | `richtext.test.tsx` passes, 5 runs between 5 and 45 ms against a limit of 250 ms |
| W3 | Not fixed: it needs a ruling on which caller address the server may trust (plan challenge 1). | `todo`, still fails as described |

Run after the fix, from `website/`:

| Command | Result |
|---|---|
| `npm run typecheck` | exit 0 |
| `npm run build` | exit 0; `dist/` holds no `installFixture` (the dev fixture stays out of the build) |
| `npm test` | exit 0. Node: 167 tests, 163 pass, 3 skipped (the film seam checks, "no films in films/"), 1 todo (W3). Vitest: 12 files, 58 tests, all pass |

## Hardening recommendations

None of these is a bug the audit could show being exploited.

- **A Content-Security-Policy on the pages.** `/` and `/workshop` answer only
  `frame-ancestors 'none'` (`prepare-vercel.mjs`, `FRAME_HEADERS`). A policy such as
  `default-src 'self'; script-src 'self' 'sha256-…'; object-src 'none'; base-uri 'none';
  connect-src 'self'; form-action 'self'` would contain any future XSS. The Workshop page has four
  inline scripts and the home page one, so their hashes would be computed at build time.
- **`X-Content-Type-Options: nosniff` and `Referrer-Policy` on the pages.** The API sends both
  (`website/server/node.mjs`); the static files send neither.
- **Refuse query parameters the API does not read.** `GET state?fresh=1&x=<random>` and
  `GET issue?n=3&x=<random>` each miss the CDN and start a function. The snapshot and its ceilings
  keep GitHub safe, so only Vercel's bill grows. Answering 400 to an unknown parameter keeps the
  CDN's keys to the few real ones.
- **Every ceiling is per instance.** Writes, suggestions, the `open` and `label` ceilings and
  sign-ins are counted in memory of one instance. Under load Vercel runs several, and each has the
  full allowance. Vercel's own firewall rate limits work across instances without a database of
  ours.
- **Labelled links show their own text.** `[https://silo.amontlabs.com/download](https://evil.test)`
  shows a trusted-looking address. GitHub renders it the same way; showing the link's host beside
  its label, or as its `title`, would make the target visible.
- **Proposals can push technical proposals out of the snapshot.** The snapshot keeps 2,000 issues,
  entries first, then feature proposals, then technical proposals (`snapshot.mjs`, `build`). It
  takes 10 proposals an hour per person per instance, so many accounts over many hours, to fill
  it.

## Plan challenges

1. **Sign-in ceilings shared by anonymous callers (W3).** The server trusts no request header but
   `Origin`, so it cannot tell one caller from another before sign-in. Case: 30 made-up callbacks a
   minute from one laptop keep every visitor of that instance from signing in. In its place, I
   would key a small allowance on the client address Vercel sets (`x-real-ip`, which Vercel
   overwrites), keep the instance-wide 30 as a backstop, or put a Vercel firewall rate limit on
   `/api/workshop/callback`. Either one is a decision to trust the platform's address for this
   one purpose.
2. **Who may close a proposal, and what the page shows then (W1).** After the fix, a proposal its
   author closed as "completed" shows Proposed, with the thread marked closed. A proposal its
   author closed as "not planned" still shows Declined, which reads as the owner's decline. Case:
   a visitor withdraws their idea and the Workshop says Silo declined it. The list of issues does
   not say who closed one; reading each closed proposal once (`closed_by`, kept with its ETag)
   would let the page say Declined only for the bot's `workshop decline`, and Withdrawn otherwise.
3. **The thread of an entry written from a suggestion belongs to the visitor (`suggested_in`).**
   The thread of such an entry is the visitor's own issue, and the page treats a closed thread as
   closed for everyone (`plan.ts:382`, `Thread.tsx:48`). Case: the visitor whose suggestion the
   plan took closes their issue, and the entry's comment box and 👍 disappear from the Workshop for
   everyone; they can close it again each time the owner reopens it. In its place, the page could
   keep the entry open for writes whatever its thread's state, or the App could open an entry
   thread of its own once the plan takes a suggestion. This was read from the code and not run.

## What was verified and what was not

Verified by reading, and by the existing tests that cover each point:

- Sessions are sealed with AES-256-GCM under a key per purpose, with the purpose as AAD; a value
  sealed as a sign-in cookie never opens as a session. Cookies are `__Host-`, `HttpOnly`,
  `Secure`, `SameSite=Lax`, so a sibling subdomain cannot plant one.
- Sign-in uses PKCE S256, a single-use `state` compared in constant time, `repository_id`, and a
  return path that must resolve under `/workshop` on this origin (`returnPath`). `//`, `\`,
  whitespace, `..` and encoded dots all stay on the site.
- Every `POST` needs `Origin` equal to the configured origin and `X-Workshop: 1`. No answer carries
  CORS headers, so no other site can read `me` or `vote`.
- The callback URL and every link the server writes use the configured origin, never `Host` or
  `X-Forwarded-*`.
- The installation token asks for `issues: write` and `metadata: read` on the one repository. The
  App only labels proposals, and opens and closes entry threads whose title and body come from the
  plan; no visitor text is ever written as the bot. A visitor's comment, vote and proposal use the
  visitor's own token.
- GitHub paths are built from the configured repository and validated integers; GraphQL takes
  variables. A `Link` header is followed only under `https://api.github.com/`, and `fetch` refuses
  redirects, so no token leaves GitHub's API.
- Errors give fixed sentences; logs carry the endpoint, the status and GitHub's status only.
- `state` and `issue` are the only public answers; they read no cookie and set none, and any answer
  that sets a cookie is `private, no-store`.
- Bodies are capped at 64 KB, texts at 5,000 characters, titles at 120. The server's maps hold at
  most 10,000 keys (counters, used sign-ins, rejected tokens), 100 proposals to label, one opening
  per entry of the plan, or a refresh token's renewal for 30 seconds, which needs a real session.
- Anyone can comment on a Workshop issue on github.com, but only the App and the repository's
  collaborators can label one, so no visitor can make an issue an entry thread or a proposal. The
  bot's comments are recognised by the login `<slug>[bot]`, which no person can register.
- The page inserts no GitHub text as HTML. `RichText` makes links only from `http:` and `https:`
  addresses parsed by `URL`, with `rel="noopener noreferrer nofollow ugc"`. The avatar and the
  issue's `html_url` are never put in the page. The plan's notes go through `Markdown`, but they
  come from the repository. `innerHTML` in `home.ts` and the films holds only the films' own data.
- `devFixture.ts` loads only under `import.meta.env.DEV`.

Not verified:

- Whether GitHub revokes a grant (`DELETE /applications/{client_id}/grant`) when the access token
  sent with it has expired. If it does not, signing out more than 8 hours after the last use leaves
  the refresh token valid at GitHub; the page reports `revoked: false` and nothing else.
- Which headers Vercel adds itself (HSTS in particular), and whether its CDN keys on anything other
  than the URL. Nothing was sent to the deployed site.
- The timings of W2 on a phone.
