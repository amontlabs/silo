# Responses coming back across the boundary

## The choice

An agent's part, 3 December 2026. Two real cases need responses coming back across the boundary, one
after the response has passed and one before it enters the computer.

First, an agent in main fetches a GitHub issue, a web page, an API reply, an MCP reply
(`mcp-channel`) or a package from a registry, and the reply carries prompt-injection instructions or
a policy violation. The outbound GET request looked ordinary before it left, so holding the outbound
request could not tell what was in the reply. Once those bytes enter main, the agent has already
read them and can be steered. You installed an extension to inspect inbound replies on that host or
channel before they reach main and deny or hold suspicious ones.

Second, polarzero's case of 27 November 2026: "you can record a simulation from outside by catching
it at the boundary, and yes maybe compare what actually comes back". The transaction guard
(`transaction-guard`) simulated a transaction and let it go on. Later the program asks the node for
the receipt, and the extension wants that receipt after it passed so it can compare it with its
simulation without delaying every node call.

Today only a model's reply can wait at the boundary for an extension
(`classifier-asked-synchronously`), registry package age is checked on facts at the boundary
(`registry-traffic-read`), and of other traffic the record keeps metadata or sizes
(`content-kept-of-what-was-sent`). The earlier proposal here dismissed waiting on responses because
a hold on the outbound request was enough for `transaction-guard`. That misses any case where the
problem is in the inbound reply itself.

The options:

- Two modes, asynchronous by default and synchronous when a precaution asks for it (recommended). On
  hosts or channels a rule of its manifest asks to read, an extension receives the response's
  status, headers and body as the computer would receive them, with placeholders in place of
  secrets. By default nothing waits, and the connection line wakes the extension from a queue with a
  limit (`what-wakes-an-extension`). When you accept a precaution on a computer resting on an
  extension with a protective tool for inbound responses on those hosts or channels, the helper
  holds matching responses at the boundary before delivering them, bounded by Silo's own wait limit
  (`classifier-wait-limit`). Its precaution takes only protective actions
  (`precaution-grants-nothing`, `no-tool-grants-or-destroys`, `what-a-precaution-may-do`). On the
  waiting response the extension answers let it go on, deny it, or hold it for you, and the
  precaution may also take a checkpoint, pause the computer or alert you. "Let it go on" leaves the
  response unchanged to any boundary rules that act on facts of the response, which run at the
  boundary without waking an extension. Denying drops the response at the boundary and returns a
  refusal that says so, and holding keeps only that response in an ask up to `hold-limit` while the
  computer keeps running (`what-an-ask-holds`). It costs two delivery paths at the boundary, plus
  buffering and added delay on every response from the hosts or channels a synchronous precaution
  covers. Streaming responses also need a way to be bounded and held. Asynchronous wakes still drop
  bodies past the queue limit, and neither mode stores response bodies in the record for
  `extension-trial-on-the-past`. A classifier scanning inbound replies for prompt injection can
  still be fooled, so it is caution rather than a promise. Boundary rules stay the promise.
- Asynchronous only, after the response has passed (the earlier proposal). No new wake is added and
  no response ever waits. It costs every inbound check: an extension cannot deny or hold a
  prompt-injected page, API reply, MCP reply or registry package before the agent inside reads it,
  leaving only downstream checks (`whose-instruction-a-call-follows`) or pausing main after
  exposure. It also still loses bodies when the queue fills and gives `extension-trial-on-the-past`
  no body to replay.
- Every read response waits synchronously for the extension. One path at the boundary, and every
  extension sees replies before the computer does. It costs every program added delay and buffering
  on every answer from that host, even for read-only extensions like `transaction-guard`, and breaks
  `request-waits-only-by-precaution`.
- Kept in the record for the hosts a rule reads, asynchronous only. A failed wake loses nothing and
  `extension-trial-on-the-past` can replay response bodies. It costs disk, puts arbitrary API and
  web replies into the record (which `content-kept-of-what-was-sent` chose against), and still
  cannot deny or hold an inbound reply before it enters the computer.

Recommended: two modes, asynchronous by default and synchronous when a precaution you accepted asks
for it. To find out: how a streaming response is bounded and held under a synchronous precaution,
and whether `extension-trial-on-the-past` is worth keeping response bodies for the hosts an
installed extension reads.

## Bad paths to design before building

An agent's part, 3 December 2026.

- **Secrets in replies.** Silo replaces configured secrets and exchanged tokens with their
  placeholders before handing the response to an extension in either mode
  (`secret-value-never-inside`, `what-silo-changes-in-traffic`). The extension never sees a real
  secret value.
- **Timeouts, oversized bodies and unreadable framing.** Under a synchronous precaution, a hostile
  server or a program inside can try to bypass inspection by stalling the extension past Silo's wait
  limit, returning a body larger than Silo's buffer limit or sending ambiguous framing. None of
  those lets the response pass silently unchecked. Silo ends the wait at its own limit
  (`classifier-wait-limit`) and holds the response for you or denies it as the precaution says
  (matching `forwarded-byte-for-byte` and the December 2026 audit notes on `classifier-wait-limit`
  and `extension-that-does-not-answer`).
- **Host scope and encryption.** The boundary ends encryption only for hosts or channels a rule of
  the manifest asks to read (`ending-the-encrypted-connection-v2`). A synchronous response
  precaution on one host does not end encryption on or delay traffic from other hosts. As in
  `request-content-to-an-extension`, a program that pins its own certificate fails on read hosts.
- **No silent edits and no over-powering an opinion.** An extension checking a waiting response
  cannot rewrite its body (`what-silo-changes-in-traffic`), cannot allow a response that a boundary
  rule on facts denies (`deny-beats-hold-beats-allow`), and cannot grant access, destroy anything or
  stop the computer (`precaution-grants-nothing`, `no-tool-grants-or-destroys`). When it denies a
  response, the program inside gets a refusal that says so (`refusal-says-so`,
  `what-comes-back-to-an-agent`).

## Audit notes (December 2026)

An agent's part, 2 December 2026, from
`research/2026-12-02-wave4e-counter-and-recipes-security-audit`. main signs in by OAuth, and the
token endpoint's reply holds a token, which the computer gets as a placeholder. An extension that
reads that host is handed the reply, and nothing says which one. Proposed: "The extension gets the
reply as the computer got it, with placeholders in place of secrets." (Folded into the proposed
answer above for both asynchronous and synchronous modes.)
