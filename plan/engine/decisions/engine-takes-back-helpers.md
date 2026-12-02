# Can a restarted engine take back its helpers

## The choice

An agent's part, 22 November 2026. Silo's engine crashes while main and two forks are running, then
starts again. The three computers kept running while it was away.

The options:

- Take them back (recommended). The engine finds each running computer again, and you can fork,
  restore and change rules as before, with nothing stopped. A computer it cannot reach counts as not
  observed, never as stopped. One it has no trace of keeps running under its rules, and you get an
  alert. It costs a trial nobody has run yet: whether a computer started by the engine can outlive
  it, on a Mac and on Linux. If it cannot for one kind of computer, those computers stop with the
  engine, and the question comes back to you.
- Stop them and start them again. The engine stops each computer it finds and starts it again from
  its disk. It costs every running program at each crash: the agent's job ends midway, which is what
  keeping computers running through a crash was for.
- Leave them as they are. They keep running under their old rules, and the engine does not touch
  them. It costs control after every crash: you can neither fork nor restore them nor change their
  rules, and stopping one means ending it by hand.

Recommended: take them back. Keeping computers running through a crash is worth it only if the
engine finds them again, and it never stops a computer it is unsure of.

## Notes

To find out, for Apple's framework and for the virtual machine monitor of Linux computers
(`linux-vm-engine`).

- A virtual machine lives in the process that created it.
- libkrun runs a virtual machine in the process that calls it. Fact as of 19 November 2026, from
  [the research in the notes of `linux-vm-engine`](linux-vm-engine.md).

## The first build's spec

Agent, 24 November 2026, from [the build specs of the first
build](../../../research/2026-11-24-first-build-specs/README.md). The specs make each helper a
launchd job of its own, so launchd ending the engine never ends a computer. A started engine
connects to `run/helpers/<id>.sock`, and both sides prove they hold the computer's key with HMAC
over a nonce. A helper that answers with the boot the engine last saw is taken back with nothing
done. If the Mac kit shows this cannot work, the engine stops each computer at its own start
instead, and the first build promises only that main runs while the engine is down.

## Measured on this Mac (30 November 2026)

An agent's part, 30 November 2026, from
[`research/2026-11-30-apfs-checkpoints-durability/`](../../../research/2026-11-30-apfs-checkpoints-durability/README.md)
on polarzero's M4 Max (live Ubuntu 26.04 VM on libkrun behind gvproxy):

- **6 of 6 survival modes passed:** Both detaching strategies (double-fork + `setsid` and per-helper
  `launchd` user agent) survived engine `SIGKILL` and `launchctl bootout` of the engine's own
  launchd job with 0% guest ping loss (~274/274 pings per trial) and no SSH heartbeat gap beyond
  normal Mac scheduler noise (18–28 ms).
- **Authenticated reconnect:** 10 of 10 reconnects per mode verified peer UID (`getpeereid`) and
  bidirectional HMAC-SHA256 over fresh nonces in **0.53–4.93 ms** median, while rejecting
  unauthenticated peers and wrong-key engines. Linux host survival remains to verify before
  `linux-server-host`.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-linux-vm-hostile-design-and-tla` and
`research/2026-12-01-linux-vm-tla-counter-audit` (on their audit branches, not yet on `main`). A
socket path proves nothing: in a soak run, a second helper removed the path of a helper still
running and took it. Proposed in place of the socket as the proof: "Each helper holds a lock on its
computer for as long as it lives. A computer whose lock is free has no helper. The engine ends a
helper by its launchd job, never by its pid."

The answer's "a helper the engine cannot reach counts as not observed, never as stopped" is right,
and should stay against any rule that ends a helper at a passed deadline: a Mac short of memory
answers late once, and you would lose a running computer. The engine ends a helper only when the
computer is wanted gone. The whole protocol, with a case for each rule, is in the notes of
`computers-linux-main-on-a-mac`.
