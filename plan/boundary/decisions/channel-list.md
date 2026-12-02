# Which channels does a computer have

## The choice

An agent's part, 22 November 2026. A program in a fork has to sign you in to a service, so it needs
a link opened in the browser on your Mac. The list of channels has seven entries and that is not one
of them.

The options:

- A list that grows with the features (recommended). Seven channels today. Each says what it lets
  through, in which direction and what is at the other end. A feature that makes something new cross
  the edge of a computer adds its channel, and you see it in the list. It costs a longer list to
  read as Silo grows.
- Seven channels, fixed. The list is the one written today. It costs every later feature that fits
  none of them: it is either not built, or it crosses the edge of a computer without showing in the
  list.

Recommended: a list that grows with the features. What matters is that nothing crosses without being
in the list, not that the list stays short.

## Notes

- The first sentence comes from the record's section 2, on the word "channel". Section 4.2 gives the
  same list, with repository access and without the way in from your Mac. That change is put to
  polarzero in `reaching-a-computer`. The second sentence is 4.2, marked Notes.
- That every channel is listed, has a rule, and none exists by default is the principle put
  forward by the root decision `channel-question`.

## Raised on 21 November 2026, by an agent

- Ports from a computer to your Mac now have a feature: `ports-reached-from-your-mac`.
- Opening a link in the browser on your Mac is not in the list. `sign-in-from-a-computer` needs it.
- The list says each channel has a direction and does not say what is at the other end.
  `files-between-computers` and `macos-screen-from-a-linux-computer` put another computer there.

## Two channels found on 25 November 2026, by an agent

- **The clipboard, from a preview.** In `research/2026-11-25-port-previews`, a page shown in a
  preview replaced what you copied from it with a command of its own, in every set-up tried. The
  clipboard is already a channel; a preview is a second way onto it.
- **A model on your Mac.** `research/2026-11-25-local-models` designs a channel from a computer to
  one model server on your Mac, through the boundary, that lets through only calls that run or list
  a model. It is a question for `program-that-cannot-be-read`, and it touches
  `nothing-shared-from-your-device`.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-plan-and-threat-model-audit` and
`research/2026-12-02-traffic-denial-login-ssh-tla-audit`. Two ways out are missing from the list:

- **Links.** A closed computer asks to open `http://192.168.1.1/apply.cgi?…`, or a URL carrying 1 KB
  of a private file in its query; with your yes, your browser makes the request. The built check
  accepts any `http` or `https` URL, loopback and private addresses included. Proposed: a link is
  the eighth channel, with its own rule: only `https` to a public host; the ask shows the host and
  the decoded query, with its length; a closed computer opens no link; a callback port is opened
  only for a `redirect_uri` to loopback in the link itself.
- **The `silo` command inside a computer**, by which an agent makes forks and fresh computers, is a
  way between computers (notes of `agents-making-computers`).
- **Outside MCP servers (`mcp-channel`).** Added on 2 December 2026 from
  `research/2026-12-02-docker-sandboxes-comparison` (inspired by Docker Sandboxes' `sbx mcp`
  gateway): if taken, a boundary MCP channel becomes the ninth channel so local and credentialed
  MCP servers stay outside the computer with per-tool recording and rules.
