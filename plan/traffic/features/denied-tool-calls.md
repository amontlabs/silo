# Denied tool calls

## The choice

An agent's part, 23 November 2026. This feature lets a rule deny a tool call by a pattern on its
text, such as `git push --force`. A rule cannot deny a tool call (`rule-on-a-tool-calls-text`): a
tool call is made to fail inside the computer, by the probe, and a rule is enforced outside it.

The options:

- Drop this feature (recommended). `precaution-on-a-waiting-call` already lets any extension that
  protects deny a tool call, and a pattern on the text is one such extension. What this feature
  needed now sits with that one. It costs a pattern built into Silo: someone writes it as an
  extension.
- Keep it, as a precaution built into Silo. It costs a second way to do what an extension already
  does.

Recommended: drop it, with `plan drop`. A push to GitHub, the example this feature gave, is denied
by a network rule on GitHub, not at the tool call.

## Audit notes (December 2026)

An agent's part, 2 December 2026. A TLA+ trial of the denial window, the time from a precaution's
denial of a tool call until the request that carries the call's result is forwarded
(`research/2026-12-02-traffic-denial-login-ssh-tla-audit`, on its audit branch, not yet on `main`),
found that the mechanism of `denied-tool-call-mechanism` lets a denied call run, or tears an allowed
one, in each of these cases. With the requirements below, TLC found no error.

1. **What ends a window.** Gemini CLI's call has no id, so its result is matched by tool name. A
   side request (a title, a compaction summary, a sub-agent) whose history holds an earlier
   `run_shell_command` result ends the window, the probe disarms, and the denied call runs (TLC,
   10 states). A window ends only on the request that continues the conversation at that reply, from
   the process that received it, or on a resend at the turn before, which ends every window of that
   reply. Otherwise a reply you interrupt leaves a window no result ends, and later calls fail.
2. **A boundary restart.** It forgot every window, and the disarm it had queued was lost, so the probe
   stayed armed and every later call failed (24 states). Each window is written to disk before its
   arm, and at start the boundary sends the probe the whole list and waits for its answer before it
   passes anything on.
3. **The probe holds a set of windows**, not one bit, and the boundary waits for the answer to every
   disarm before it passes anything on (the spike of 24 November saw this live).
4. **What the probe refuses.** The seccomp filter is inherited by every process the program started,
   so an `npm install` an allowed call started just before another call's denial has its writes
   refused halfway (10 states). The probe refuses the program's own process and what it starts
   after the arm; processes already running, and their children, run on. Every call of a reply is
   held until each is decided and each arm is answered.
5. **Withholding.** A reply cut after an allowed call was passed on makes the program run that call
   again; a cut request sent again is paid for again. The request that resends a withheld reply gets
   a final error the program does not retry, and the reason.
6. **What the probe cannot make fail.** Input to a process that is already running, such as Codex's
   `write_stdin` into an open session, is neither an `exec` nor an open for writing. It is treated as
   "a local MCP server that is already running": the reply is withheld.
7. **The cost.** While a window is open, every allowed call of the same program that starts fails
   too. The plan says so, and the record names the window as the cause.
8. **The hold stays under the program's idle timeout**, written in its data file; past it the
   program drops the reply and sends it again.
9. **A tool the provider ran** before its block reached the boundary is recorded as run at the
   provider, with the denial as the precaution's opinion, never as denied (`tools-the-provider-runs`).

Open for polarzero: `no-hook-for-a-denial`. With only the probe, the model reads
`EPERM: operation not permitted, posix_spawn '/bin/bash'` and not why, and may try the same change
another way, one paid turn at a time. The audit proposes that a hook never decides or enforces;
with your yes, a hook the vendor documents, such as Claude Code's `PreToolUse`, gives the model the
precaution's reason; the probe enforces either way. Each try split over several calls is still
denied on its own (`each-call-on-its-own`); a precaution may read the conversation so far.
