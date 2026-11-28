# Which processes make up Silo

## The choice

An agent's part, 28 November 2026 (revised from 22 November 2026). Main and two forks are running.
The part of Silo that runs one of the forks hits a bug and crashes.

The options:

- Engine (with the recorder module inside it) plus one helper per computer (recommended). The
  engine is one program holding the core, client server and an isolated recorder module/writer with
  the append-only segment and hash-chain format. Each computer has its own helper process holding
  the virtual machine, its boundary and its secrets. Only that fork stops on a helper crash; main,
  the other fork and the engine carry on, and a computer's secrets sit only in its own helper. If
  the engine restarts, helpers keep running. It avoids a second daemon, second socket protocol and
  cross-process acknowledgement handshake in MVP while keeping the recorder's module boundary clean
  enough to split later (`recorder-process`) if classifiers and precautions need it.
- Separate engine, separate recorder daemon, and one helper per computer. Adds crash isolation
  between the engine and the recorder from day one. It costs a second `launchd` job, a second Unix
  socket protocol (`recorder.sock`), cross-process startup checks and ring backpressure in MVP
  before classifiers or precautions exist.
- One program for everything. Less memory and fewer processes. It costs every computer at once on
  any crash and puts every computer's secrets in one process.

Recommended: engine (with in-process recorder module) plus one helper per computer. An agent is
treated as hostile, so the process facing a computer holds only that one computer and its secrets,
while keeping MVP free of unnecessary daemon-to-daemon plumbing.

## Notes

| Process | What it holds | If it stops |
|---|---|---|
| **Engine** (core, server, and recorder module in MVP) | State, decisions and the append-only record writer | Running computers keep running in their helpers under their current network mode and secrets. Changes wait until `launchd` restarts the engine. |
| **Helper**, one per computer | The virtual machine and its boundary: the network stack, plain secret placeholders, TLS termination, disk and one-shot callbacks | That computer stops. Nothing else does. |
| **App**, command | Views and CLI over the shared client API | Nothing stops. |
| **Extension's computer** (after MVP) | Its own work | Its answers and alerts stop. |
| **Probe**, inside each computer (after MVP) | Nothing Silo relies on | Reports stop, and the recorder writes that the probe fell silent. Facts are not affected. |

- Whether the recorder is split into its own process later is left to `recorder-process` in
  `after-mvp`, and that the boundary lives in the helper is in `which-process-holds-the-boundary`.

## The network stack as a process (25 November 2026)

An agent's part, from `research/2026-11-25-network-link-restart/`. With gvproxy as the stack, it is
a child process of the helper, one per computer. Measured on Linux: when it stops, the helper starts
it again and its computer keeps running with its network paused for about 0.1 s beyond the restart,
as long as the helper, not the stack, holds the computer's end of the link. Connections open at that
moment are lost, and nothing else stops.

## polarzero's words, 28 November 2026

polarzero agreed to keep the recorder as an isolated module inside the engine for MVP instead of
running a separate recorder daemon.
