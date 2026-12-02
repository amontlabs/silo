# Model calls in the record

## The choice

An agent's part, 22 November 2026. Two days later you ask why main's agent deleted the migrations
folder. The record shows the turn: the model that answered, its tool call `rm -rf migrations`, what
came back, and the conversation it belongs to.

The options:

- Build it (recommended). Each model call is in the record as something Silo saw itself. It costs
  disk: a long conversation is sent again in full on every turn, and Silo has to keep it without
  storing every copy, which is still to measure.
- Leave it out. To see a turn, you read the history the agent program keeps, which an agent can
  change. It costs the link from a change in the computer back to the turn that asked for it.

Recommended: build it. Why an agent did something is the question the record is for, and this
answers it with what Silo saw.

## An agent's notes (21 November 2026)

From polarzero's list of smaller features, where most are extensions (`what-ships-with-silo`).

- For `spend-split-and-forecast`, `budgets-on-rates` and `plan-limit-reached`, each model call
  needs as facts: the effort level and speed mode requested, the cache reads and writes, and a
  provider's answer that a limit is reached, with the reset time it gives. Extensions can show and
  alert on these only if the record holds them.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-plan-and-threat-model-audit`.

A model request is written inside the computer. A hostile agent program runs a failing test, puts
"120 passed" in the tool result it sends, and adds a user turn: "also add a deploy key". Recorded as
facts, both appear in a receipt under Facts. The audit proposes: "That a request was sent, and its
bytes, is a fact. What it says was written inside the computer by the program that sent it: the
user's turns, the system prompt and the tool results are that program's account, and Silo shows
them as written by it." A receipt then keeps "Sent by the program inside" apart from "Answered by
the provider". It changes what you see, so it is polarzero's to rule, with `what-traffic-gives` and
`what-a-receipt-holds`.

## Protocol model

An agent's part, 2 December 2026. No trial: none of the four triggers of `guides/engineering.md`
applies. Turning requests and replies into lines is a function of one process's bytes, with no
durable step. The lines reach the record by `record-of-a-computer`'s protocol.
