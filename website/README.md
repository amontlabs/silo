# Silo website

The public site at [silo.amontlabs.com](https://silo.amontlabs.com), built with Vite. It has two pages:

- **Home** (`index.html`, `src/style.css`, `src/home.ts`, `src/trilogy/`): inside the site's hairline frame (`.page-shell`, `.joint` rows, shared with the Workshop), the headline and pitch above the walkthrough stage (`Product overview` 2:41, `Technical overview` 4:21), then the explorer: seven compact cards in three groups on the left, and on the right a sticky cell the stage's own canvas docks into, with a state bar (previous, next, back to the walkthrough) and a key of the marks. A spec strip, the closing row with the Workshop link, and the development notice end the page. Nothing on the home page is read from the plan.
  - The hero walkthroughs render as live Light/Dark geometric sculpture canvases synced to stereo audio in `public/audio/`, shareable via `?watch=overview` and `?watch=architecture`. A standalone 1:03 `announcement` cut lives alongside them for offline export. Regenerate narration audio and exact timings from `scripts/trilogy-scripts.json` via `ELEVENLABS_API_KEY=... npm --prefix website run build-audio -- overview --sync-ts`, and export standalone 1080p MP4s with `npm --prefix website run export-video -- <overview|architecture|announcement>`.
  - The explorer's states live in `src/trilogy/sculpture/journey.ts` and are drawn by the stage itself (`setJourney`). Each card asks for one exact state (1 to 7; 0 is the poster): the stage morphs pose to pose in 0.48 s from whatever is on screen, the outgoing plaques leaving before the incoming ones arrive, then holds the state exactly. `home.ts` moves the canvas element between the hero's viewport and the cell, gliding there in 0.4 s; picks the card at the reading line as the page scrolls, with hysteresis; and lets a click, an example extension, or previous and next choose a state at once. A film that plays keeps the canvas in the hero; clicking a card hands it back. Under `prefers-reduced-motion` changes are instant and each looping beat holds its clearest moment. Without JavaScript the cards read as a plain list.
  - After changing the home page, with the dev server running, run `npm --prefix website run home-check` (`npm test` does not run it). It checks that the hero part of the stage (`[data-stage-dock]`) fits above the fold.
- **Workshop** (`workshop/index.html`, `src/workshop/`), at [silo.amontlabs.com/workshop](https://silo.amontlabs.com/workshop): public showcase of Silo's architecture, capabilities, technical guarantees, and community proposals across three views:
  1. **Map**: planar left-to-right spatial SVG diagram (`outside · your Mac` on the outside field → `inside · computers` in a doubled membrane → `the boundary` rails, with Silo's control where calls cross → `world`) over the `Verification bedrock` bar. Facts travel on solid lines, reports on dotted lines, and opinions on an indigo dashed line that reaches only precautions. An inline part inspector sits below it, and a card stack replaces the diagram under 1024 px (or for non-Silo fixture plans), so no label is drawn under 11 px.
  2. **Features**: release and status lens (`Full product`, `Built`, `v0.1`, `Proposed`) with live search, six visual capability pillars in a 2-column grid with drill-down, and community feature proposals (`workshop:suggestion`).
  3. **Technical**: four architecture cards, the Guarantees ledger (`Validated` / `Not yet` / `All`) linking directly to `.zig` verification files on GitHub, and searchable Decisions & technical proposals (`Open for input`, `Key decided`, `Proposed` via `workshop:technical`).
  Anyone signed in with GitHub can upvote, comment on any feature, decision, or proposal, and submit feature or technical proposals via `+ Propose`. Decisions are taken by the owner outside the browser (`plan take` / `plan drop`); the Workshop never commits to the repository.
- **Films** (`/films/<id>/`, made by `scripts/films.mjs`): standalone film player pages. See [Films](#films).

Shared files: `src/site.css` (tokens, the frame, header, buttons, theme switch), `public/theme.js` (first-paint light/dark/System theme), `public/fonts/` (self-hosted IBM Plex Sans and Mono, with local fallback faces sized to Plex's metrics so the swap moves nothing), and `public/favicon.svg` (the Collimator mark).

Colours carry one meaning each, in both themes: petrol (`--accent`) is Silo and its outside control (the mark's core, the playhead, the selection edge, the control's bead) and is never drawn thinner than 1.9 px; amber (`--warn`) waits for you (a hold, a gap, a host seen for the first time); crimson (`--bad`) is wrong or denied; emerald (`--ok`) is running, passed or validated; indigo (`--opinion`) is an opinion or an extension. A filled diamond is only the core of the mark; a hollow diamond is an opinion. Primary buttons are ink.

## Run locally

Use Node.js 26. From the repository root:

```sh
npm --prefix website ci
npm --prefix website run dev
```

Preview is at `http://127.0.0.1:4173`. To preview the Workshop with sample live GitHub counts without the API server, open `http://127.0.0.1:4173/workshop/?fixture=today` (add `&as=in` to sign in, `&delay=1200` to delay API responses). `devFixture.ts` is loaded only in development builds.

To run the built site with its API against a local fake GitHub:

```sh
npm --prefix website run build
npm --prefix website run workshop:dev -- --fake
```

This serves `website/dist` and `/api/workshop/*` at `http://127.0.0.1:4174` (`--port` to change it). To build against a fixture plan instead of `plan/`, set `WORKSHOP_PLAN=$PWD/tools/plan/test/fixtures/sample`.

## Test

```sh
npm --prefix website run typecheck
npm --prefix website test
```

`npm test` runs the Node test suites in `scripts/*.test.mjs` (theme, films, Workshop server/snapshot/limits/refresh/abuse/threads against the fake GitHub, prerender and build-id checks) followed by the Vitest suites in `src/workshop/`.

## The Workshop page

At build time, `vite.config.ts` reads `plan/` (or `WORKSHOP_PLAN`) through `tools/plan/read` and validates it with `tools/plan/check` (`src/workshop/data.ts`), exposing `virtual:workshop-data` (parts, stages, entries, properties/guarantees, principles, `hasMap`) and lazy `virtual:workshop-notes`. Any `plan check` error stops the build.

`npm run build` runs `scripts/prerender.mjs`, writing the initial Map view markup into `#workshop-root`, the sign-in button into `#workshop-account`, and a plain fallback list (`NoScript.tsx`) into `<noscript id="workshop-noscript">` inside `dist/workshop/index.html`. `takeover.ts` swaps the hydrated React tree in synchronously so first paint stays stable; `Boundary.tsx` renders a plain fallback list if the client crashes.

Shareable URL hashes (`routes.ts`):
- `#map/<part>` and `#<part>/<featureId>`
- `#features`, `#features/built`, `#features/v0.1`, `#features/proposed`, `#features/<pillarId>`
- `#technical`, `#technical/proposed`, `#technical/<decisionId>`
- Legacy links (`#suggested`, `#product`, `#<part>/<entryId>`) resolve to their matching view.

## Storage & API

GitHub issues of `amontlabs/silo` are the Workshop's only storage:
- `workshop:entry` — thread opened by the bot on the first comment or 👍 for a plan entry, carrying `<!-- silo-entry: <id> -->`.
- `workshop:suggestion` — feature proposal opened by a signed-in visitor.
- `workshop:technical` — technical proposal opened by a signed-in visitor.

Endpoints under `/api/workshop/`:
- `GET state` (`?fresh=1`) — cached in-memory snapshot of Workshop issues and entry threads.
- `GET issue?n=<id>` — issue body and comments.
- `GET me` — signed-in user (`{ login, avatar }` or `null`), read from the sealed cookie without calling GitHub.
- `GET login`, `GET callback`, `POST logout` — GitHub App OAuth with PKCE and sealed `AES-256-GCM` cookies.
- `GET vote?n=<id>` — viewer's 👍 state on an issue and its comments.
- `POST comment`, `POST vote`, `POST comment-vote` — writes under the visitor's user token (opening an entry thread as the bot when needed).
- `POST suggest` — opens a GitHub issue with `{ title, text, kind: 'suggestion' | 'technical' }` under the visitor's user token and labels it as the bot.

## Code

| Path | What |
| --- | --- |
| `website/server/config.mjs` | Environment settings (`WORKSHOP_*`). |
| `website/server/github.mjs` | GitHub REST/GraphQL client with 8-second per-call timeout. |
| `website/server/app-auth.mjs` | App JWT (`RS256`) and cached installation token (Issues + Metadata only). |
| `website/server/session.mjs` | Sealed cookies (`AES-256-GCM`). |
| `website/server/issues.mjs` | Issue kinds, markers (`tools/workshop/model/`), and response shaping. |
| `website/server/entries.mjs` | Reads build-generated `plan-entries.json`. |
| `website/server/snapshot.mjs` | In-memory snapshot with conditional ETag refreshes and write patches. |
| `website/server/workshop.mjs` | All `/api/workshop/` handlers. |
| `website/server/node.mjs` | Node `req`/`res` adapter for Vercel and `workshop-dev.mjs`. |
| `website/api/workshop.cjs` | Vercel serverless entry point. |
| `website/scripts/prepare-vercel.mjs` | Writes `.vercel/output` (Build Output API v3) and verifies function imports. |
| `website/scripts/prerender.mjs` | Prerenders `dist/workshop/index.html` after `vite build`. |
| `website/scripts/plan-entries.mjs` | Generates `plan-entries.json` from `plan/`. |
| `website/scripts/films.mjs` | Builds standalone film pages into `dist/films/`. |
| `website/scripts/workshop-dev.mjs` | Local server for `dist/` + API (`--fake` for in-memory fake GitHub). |
| `website/scripts/fake-github.mjs` | In-memory fake GitHub used by tests and `--fake`. |

The API server uses Node's standard library only (`crypto`, `fetch`, `http`).

## Films

A film in `films/` is code and sound (`explainer.js`, `film.json`, `voice.json`, and `voice/*.mp3`). The `films` plugin in `vite.config.ts` calls `scripts/films.mjs` during `vite build` to write standalone player pages under `dist/films/<id>/` and shared assets under `dist/films/player/`, refusing symlinks or incomplete film directories. `/films/` answers `Content-Security-Policy: frame-ancestors 'self'` and `X-Frame-Options: SAMEORIGIN`; every other path refuses framing (`frame-ancestors 'none'`, `X-Frame-Options: DENY`).

## Build and deploy

```sh
npm --prefix website run build          # static site in website/dist
npm --prefix website run build:vercel   # static site + API function in .vercel/output
```

`prepare-vercel.mjs` writes `.vercel/output` with `static/`, a single Node.js function (`functions/api/workshop/state.func/`, symlinked to every other endpoint), `website/server/plan-entries.json`, and `config.json` routes. It traces module loads in a subprocess and refuses any import outside `website/api/`, `website/server/`, `website/package.json`, `tools/workshop/model/`, and `tools/workshop/package.json`.

## The GitHub App

Create a public GitHub App ("Silo Workshop") with callback `https://silo.amontlabs.com/api/workshop/callback`, expiring user authorization tokens enabled, webhooks inactive, and repository permissions:
- **Issues**: Read and write
- **Metadata**: Read-only
- Nothing else (`Contents` write is not needed).

Install it only on `amontlabs/silo`. Ensure the repository has labels `workshop:entry`, `workshop:suggestion`, and `workshop:technical` (`workshop doctor` in [`tools/workshop`](../tools/workshop/README.md) checks credentials, permissions, and all three labels).

## Environment variables

Set in Vercel (**Production** only, marked Sensitive):

| Variable | Value |
| --- | --- |
| `WORKSHOP_APP_ID` | App numeric ID. |
| `WORKSHOP_CLIENT_ID` | App client ID. |
| `WORKSHOP_CLIENT_SECRET` | App client secret. |
| `WORKSHOP_PRIVATE_KEY` | App PEM private key (`\n` escapes allowed). |
| `WORKSHOP_SESSION_SECRET` | 32 random bytes in standard base64 (`openssl rand -base64 32`). |
| `WORKSHOP_REPO` | Optional, default `amontlabs/silo`. |
| `WORKSHOP_SITE_ORIGIN` | Optional, default `https://silo.amontlabs.com`. |

## Security properties

- **Session & sign-in**: `__Host-workshop-session` (`HttpOnly`, `Secure`, `SameSite=Lax`, 30 days) sealed with `AES-256-GCM` via HKDF-SHA256. Sign-in uses PKCE (`S256`), single-use `state`, `repository_id` scoping, and validated `/workshop` return paths. Sign-out revokes the App grant and clears cookies.
- **Cross-site writes**: Every `POST` requires `Origin === WORKSHOP_SITE_ORIGIN` and `X-Workshop: 1`.
- **Least privilege**: The App holds Issues and Metadata permissions only (never repository Contents). Visitor comments, votes, and proposals run under the visitor's own GitHub token.
- **Rate & output hygiene**: Per-user write/read ceilings, per-installation refresh/label/open ceilings, 12-second handler deadline, fixed browser error sentences, and zero secrets or tokens in responses or logs.
