# Which process holds a computer's boundary

The answer is what `processes` assumes. The same question asks which process holds the real values
of secrets: the answer gives them to the helper too.

## The alternatives, and the check (27 November 2026)

An agent's part. A second agent, as judge, read this entry on its own and found it is about how
Silo is built, so agents may take it once the entries it needs are taken (`owners-part-on-engine`).

- The engine holds it. It costs the core touching the network, and one crash cuts every computer.
- One boundary process for all computers. It costs every computer's secrets in one process.
- Check: a secret is planted, and its value is searched for in the saved files of the engine and the recorder, plus traces, logs and events (and engine RAM is wiped on delete and shutdown). None is found.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-boundary-secrets-links-tla-and-audit`. Its check reads "a secret is planted, and its value is
searched for in the memory and the saved files of the engine and the recorder. None is found." The
built engine holds every value in its memory, for redaction and for handing to the driver, so the
check fails by design. This is polarzero's to rule: either the check changes to "in the saved files
of the engine and the recorder", or redaction moves out of the engine, which would then hold keyed
digests of each value's 16-byte windows in each form, enough to find and replace a value without
holding it. Recommended: change the check; the second design weakens the search for values under 16
bytes.
