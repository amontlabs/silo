# How the boundary decodes model traffic into facts

## The choice

An agent's part, 30 November 2026 (updating the 25 November entry from #367 and #369). Calling these
"adapters" blurred the line between Silo's boundary and extensions. Meanwhile, #367 and #369 showed
that one host (`api.openai.com`) serves both Chat Completions (Aider) and Responses (Codex, Cline,
OpenCode, Goose), so picking a parser by host picks the wrong one.

The options:

- Deterministic, fuzzed format parsers inside the boundary, chosen by host and request path
  (recommended). Four wire formats cover nearly all model traffic (`/v1/messages`, `/v1/responses`,
  `/v1/chat/completions`, `generateContent`) and emit raw **facts** (model, tokens, limits, tool
  calls) in MVP with no extension runtime needed. Domain uses (pricing, budgets, audits) and
  custom-API interpreters stay in extensions, which run in their own computers and emit opinions or
  panels. It costs maintaining a small, fuzzed parser for each standard wire format inside Silo.
- Move model-call parsing to an extension. It costs delaying structured model calls behind the
  post-MVP extension runtime, and extensions cannot emit inline boundary **facts** that hard rules
  and budgets trigger on.
- Keep one reader per provider host, as `adapters-follow-providers` says. It breaks on hosts that
  serve multiple API formats (`api.openai.com`).

Recommended: built-in boundary format parsers chosen by host and request path, keeping the line
sharp between deterministic wire **facts** (boundary parsers) and domain logic or **opinions**
(extensions).

## polarzero's direction (30 November 2026)

polarzero flagged that calling these "adapters" sounded like an extension and asked to frame the
boundary mechanism clearly. polarzero approved the two-layer framing: fuzzed format parsers inside
the boundary emit **facts** for standard wire formats; extensions sit on top for pricing, budgets,
audits, and custom APIs.

## Earlier notes (25 November 2026)

From #367 and #369, which ran eleven agent programs through a prototype of the boundary. Aider sent
Chat Completions to `api.openai.com`, while Codex, Cline, OpenCode and Goose sent OpenAI's
Responses to the same host. Choosing by path (`/chat/completions`, `/responses`, `/messages`,
`generateContent`) read every program that ran. Ollama's own lines, for a model served from your
Mac, would be a fifth format; `program-that-cannot-be-read` and `vendor-runs-the-model-calls` cover
what is not read.
