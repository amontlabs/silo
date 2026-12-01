# tools/workshop

The Workshop's GitHub side: the GitHub App that signs people in and holds the conversation as
issues of `amontlabs/silo`, its credentials, and the model of the labels and markers on those
issues. Node 26, no dependency. `npm test` runs the tests, which use a fake
GitHub (`test/fake-github.js`) and a fake Keychain, never the real GitHub or the real Keychain.

The plan tool ([`tools/plan`](../plan/README.md)) reads and writes no GitHub. Verdicts live in
the plan's files only and are written via `plan take` and `plan drop`.

## Commands

`bin/workshop`. Every command takes `--json`, before or after the command name. Exit codes: 0
done, 1 refused or a problem found, 2 wrong use, 3 GitHub or the credentials to reach it could not
be used.

| Command | What |
|---|---|
| `workshop` | The commands, one line each. |
| `workshop setup [--org <org>] [--site <url>] [--replace]` | Creates the App (below). |
| `workshop store [--replace]` | Finishes a setup whose Keychain step failed, from `vercel.env`. |
| `workshop doctor` | Where each credential comes from (never a value), whether the App is public and installed, its permissions (Issues write, and nothing beyond Metadata read: Contents write or any other is a problem), whether the three labels the site sets exist, and any entries that several issues name. Exit 1 on a problem. |
| `workshop decline <issue> --why "…"` | Declines an open proposal (`workshop:suggestion` or `workshop:technical`): closes it with GitHub's own reason for closing, "not planned", and the reason as the bot's comment. Refuses an issue that is not an open proposal. A run stopped after the comment and run again posts no second comment. |

`doctor` checks all three labels: `workshop:suggestion` (feature proposals), `workshop:technical`
(technical proposals), and `workshop:entry` (entry discussion threads opened by the bot). When the
site opens a thread or labels a proposal and GitHub drops a missing label, the App creates it.

`doctor` also reads every issue labelled `workshop:entry` and reports each entry that several of
them name, with their numbers. The lowest number is the entry's thread and the site ignores the
others.

## The App

`workshop setup` opens a page on `127.0.0.1` (it answers no other Host) that posts the manifest to
GitHub: "Silo Workshop", public, Issues write and Metadata read, no webhook, sign-in callback
`<site>/api/workshop/callback`. The owner clicks "Create GitHub App", then "Install" on
`amontlabs/silo` only. The command writes the environment variables Vercel needs to
`~/.local/state/silo-workshop/vercel.env` (0600) first, then the App id, client id, client secret
and private key to the Keychain (service `silo-workshop`, through `security -i` on stdin). It never
registers a second App by accident; `--replace` registers a new one. The App never requests
`Contents: write` and never commits to the repository.

Credentials are looked up in the environment, then the Keychain (a locked one stops the command),
then `~/.config/silo-workshop/credentials.json` (0600 or refused). `WORKSHOP_GITHUB_API` and
`WORKSHOP_REPO` override the API and the repository. No credential, token or key is ever printed
or logged.

## The issues already on GitHub

Three labels: `workshop:suggestion` on a person's feature proposal, `workshop:technical` on a
person's technical proposal, and `workshop:entry` on an entry's thread, the issue the bot opens at
the first comment or 👍 on one entry of the plan. Label names read from GitHub are compared
ignoring capitalisation. An entry's issue ends with `<!-- silo-entry: <id> -->`. When several
issues name one entry, the lowest number is its thread (`issuesByEntry` in `model/markers.js`).

## Modules

- `model/`: the names and labels, the entry marker with its reader, and the issues of each entry. Plain ESM; it imports nothing outside its folder and no `node:`
  module (a test enforces it). The site's server imports it, and the site's function ships this
  folder with `package.json` and nothing else of `tools/`.
- `github/`: the REST client, the App's JWT and installation token, credentials, the Keychain,
  `setup` and `store`, `doctor`, `decline`.
- `cli/`: the commands.

## What the site does with GitHub

No push acts on GitHub. The site reads issues, comments, votes and proposals. As the person
signed in, it writes comments, votes, votes on comments, feature proposals and technical proposals.
As the bot, it applies `workshop:suggestion` or `workshop:technical` on a new proposal, and it
opens an entry's thread labelled `workshop:entry` at the first comment or 👍 on that entry. See
[`website/README.md`](../../website/README.md).
