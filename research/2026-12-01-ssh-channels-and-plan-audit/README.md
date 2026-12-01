# SSH's links back to your Mac, and the plan against the Mac runs of 30 November

An agent's work, 1 December 2026, for polarzero. Two questions before `computers-linux-main-on-a-mac` and `agent-programs-reach-every-computer` are built. First, `computer-reached-over-ssh` ends with "What each tool lets a computer reach on your Mac is to find out": this report finds it out for the tools installed on polarzero's Mac. Second, it reads `plan/` against the five reports of 30 November and names what lags. It changes no verdict and writes nothing in `plan/`. Nothing in the repository was created or changed.

## Executive summary

- **The SSH entry as the spec writes it stops the tools the decision names.** T3 Code reaches its server with `ssh -L`. Against an entry with `ClearAllForwardings yes`, T3 Code's exact arguments opened no port and `ssh` stayed up, in a live test here. MVP's own `ports` API refuses a lasting `forward`. So T3 Code cannot connect in MVP, by either way.
- **"Silo's entries come first" covers less than the decision says.** It holds for options that take their first value, against your settings files only. `ssh -A main` forwarded the agent in a live session against `ForwardAgent no`. The spec's entry leaves X11, connection sharing, extra keys and sent variables to your general settings.
- **A terminal over SSH has links back too.** They are the terminal's own: Ghostty writes your Mac's clipboard for any program in the computer by default, and iTerm2 is set to allow it on this Mac. Silo cannot see them.
- **VS Code's link is the window itself.** The installed bundle maps a scheme to your Mac's files, holds the commands that open and type into a terminal on your Mac, and opens a loopback port on your Mac for each port the computer listens on. Nothing in an SSH entry reaches any of it.
- **Claude desktop forces every forwarding off on its own command line.** Read in its bundle here, which matches its vendor page.
- **Silo can check each connection instead of relying on position.** A proxy command's parent is the `ssh` that started it, and its full arguments are readable. Checked here.
- **The plan's MVP decisions were refreshed on 30 November, and five things still lag.** `linux-vm-engine` lists as verified two things its reports say were not tried, and the pieces never ran together. `mvp-api` and the built export still carry the agent's summary that polarzero dropped. The built core still has a `main` role. No speed budget is written. `idle-computer-gives-memory-back` does not hold after a build without a step inside the computer.
- **None of the 341 decisions after MVP has a verdict, and MVP's features lean on about thirty of them.** No `needs` points at them, so `plan` shows the features as ready. The words computer, fork, checkpoint, restore, drop, pause, stop and secret are not in `plan/words.json`.

## What ran, and what was only read

**Run on polarzero's Mac (macOS 26.5), 1 December 2026:**

- `ssh -G` on scratch settings files, with `/usr/bin/ssh` (OpenSSH_10.2p1, LibreSSL 3.3.6).
- A throwaway `sshd` on `127.0.0.1:22722`, as the logged-in user, with keys made for the test, and 12 logins to it. It was stopped and its keys deleted.
- A stand-in proxy command that printed what it could learn of its parent.
- `ghostty +show-config --default`, `defaults read` for iTerm2, `codex --help`, `claude --help`.

**Read in installed code on this Mac, not exercised:**

- VS Code 1.141.0 (`workbench.desktop.main.js`, `product.json`) and Remote-SSH 0.128.0 (`package.json`, `out/extension.js`).
- Claude desktop 6.28899.6, T3 Code (Beta) 0.1.7 and OpenCode desktop 1.19.6 (`app.asar`).
- The Zed 1.30.2 and `ssh` binaries (strings only).
- Silo's engine under `engine/src/`.

**Read, not run:** the five reports of 30 November, the reports of 24 and 25 November named below, and `plan/` (744 entries, by script and by hand).

**Not installed here, so not inspected:** Cursor's Remote-SSH extension (Cursor 2.6.22 has 27 extensions, none for remotes), the Codex app, and an `opencode` command.

Your `~/.ssh/config` was read for option names only, never values.

## Part 1: what a computer reaches on your Mac through each tool

The decision calls what an editor keeps "a link back to your Mac". This part uses that term for anything a tool lets the computer reach on the Mac. A link back runs inside the SSH way in, so it is not one of the boundary's channels today.

### The entry, as the spec writes it

`research/2026-11-24-first-build-specs/2-main-runs.md` gives each computer this entry, in a file your `~/.ssh/config` includes on its first line:

```
Host main
  User polarzero
  IdentityFile ".../computers/c1/ssh/id_ed25519"
  IdentitiesOnly yes
  UserKnownHostsFile ".../computers/c1/ssh/known_hosts"
  StrictHostKeyChecking yes
  ProxyCommand "/usr/local/bin/silo" proxy c1
  ProxyUseFdpass yes
  ForwardAgent no
  ClearAllForwardings yes
  ServerAliveInterval 30
  ServerAliveCountMax 6
```

It has no line for X11, connection sharing, the agent used for signing, or host key updates.

### What your own settings still add

The entry was placed first. After it came a general `Host *` block with every option below turned on. `ssh -G main` printed:

| Option | What `ssh` will use for `main` | Why |
|---|---|---|
| `ForwardAgent` | `no` | The first value wins, and Silo's is first |
| `LocalForward`, `RemoteForward`, `DynamicForward`, `Tunnel` | none | `ClearAllForwardings yes` clears them, yours included |
| `ForwardX11`, `ForwardX11Trusted` | `yes` | The entry does not set them |
| `IdentityFile`, `CertificateFile` | Silo's, and yours after it | These add up; `IdentitiesOnly yes` keeps both |
| `IdentityAgent`, `AddKeysToAgent` | yours | Not set by the entry. `AddKeysToAgent` resolved to true, which puts Silo's key in your agent; the adding itself was not exercised |
| `SendEnv`, `SetEnv` | yours | They add up. macOS also ships `SendEnv LANG LC_*` for every host, in `/etc/ssh/ssh_config.d/100-macos.conf` |
| `ControlMaster`, `ControlPath`, `ControlPersist` | yours | Not set by the entry |
| `HostKeyAlias`, `UpdateHostKeys`, `KnownHostsCommand` | yours | Not set by the entry |
| `GSSAPIDelegateCredentials`, `RemoteCommand`, `RequestTTY`, `LocalCommand` | yours | Not set by the entry |

### What a command line overrides

The same entry alone, with flags on the command line, by `ssh -G`:

| Command line | Result |
|---|---|
| `-A`, or `-o ForwardAgent=yes` | `forwardagent yes` |
| `-X` or `-Y` | `forwardx11 yes` |
| `-R`, `-L`, `-D`, `-w` | cleared by the entry |
| `-o ClearAllForwardings=no` with `-R`, `-L`, `-D` | all three apply |
| `-M -S <path>` | `controlmaster true` |
| `-J <host>` | replaces the proxy command; the name then resolves nowhere, so the connection fails |

### Live, against a loopback `sshd`

Entry `main` had `ForwardAgent no` and `ClearAllForwardings yes`. Entry `main2` had only `ForwardAgent no`.

| Test | Result |
|---|---|
| T3 Code's arguments (`-o ExitOnForwardFailure=yes -o ControlMaster=no … -n -N -L 25555:127.0.0.1:22722`), to `main` | Port 25555 was not opened. `ssh` stayed up: `ExitOnForwardFailure` does not fire for a forward that was cleared |
| The same, to `main2` | Port opened |
| The same, to `main`, with `-o ClearAllForwardings=no` | Port opened |
| `-R 25556:…`, to `main` and to `main2` | No listener; a listener |
| VS Code's main arguments (`-D 25557 … bash`), to `main` and to `main2` | SOCKS port not opened; opened |
| `-A`, to `main` | `SSH_AUTH_SOCK` was set in the session; without `-A` it was not |
| A shared connection on `main`, then `-O forward -L` through it | Not opened |
| The same with `-o ClearAllForwardings=no`, then `-O forward -R` | Both opened. The remote listener appeared with no new connection |
| A second session, and four more uses, through the shared connection | The server logged one login for all of them |
| `-A` on a session through a shared connection made without `-A` | No agent socket: the first connection bounds it |
| A variable named in `SendEnv` | Arrived in the session |

### What a hostile sshd or guest still reaches through plain `ssh`

- **Channels the client did not ask for.** The `ssh` binary carries the refusals: "ssh server tried agent forwarding", "ssh server tried X11 forwarding", "Server requests forwarding for unknown listen_port". A server cannot open what the client did not request. This was read in the binary's strings. No hostile server was run.
- **The terminal.** Every byte the computer prints is read by the terminal on your Mac. Ghostty 1.3.1's defaults are `clipboard-write = allow`, `clipboard-read = ask`, `title-report = false`, `link-url = true` and `desktop-notifications = true`, and this Mac changes none of them. iTerm2 3.7.7 on this Mac has `AllowClipboardAccess` on. So a program in the computer can replace your Mac's clipboard, raise a notification, and print a link that opens with your Mac's handlers when clicked. Silo cannot see this: it travels inside the encrypted session.
- **Your keys' public halves.** A general `IdentityFile` is offered after Silo's. A computer whose sshd refuses Silo's key is then shown yours. The signature that follows is bound to that one session. That last sentence is read from the protocol, not tested.
- **Variables.** Any `LANG` or `LC_*` value in your shell is sent to every host.
- **Files you copy out.** With `scp`, `sftp` or `rsync`, the computer chooses names and contents. `rsync` on this Mac is openrsync (protocol 29). No hostile sender was run.
- **vsock.** libkrun maps guest port 22 to a Unix socket the Mac side connects to. The guest reaches only the sockets the helper maps. The 30 November libkrun report saw 2 of about 230 such SSH connections hang for 60 s.
- **A TCP port in place of the proxy command.** Any process of any user on the Mac could connect to it. The proxy's Unix socket is mode 0600.

### VS Code Remote-SSH, as installed

Remote-SSH 0.128.0 runs on the Mac (`extensionKind: ["ui"]`). Its main connection is built with port forwarding allowed, and carries `-D <port>` when `remote.SSH.enableDynamicForwarding` is on, which is the default. Every other `ssh` it runs gets `-o ClearAllForwardings=true` from the extension itself. With `remote.SSH.useExecServer` on, which is the default, the window's connection to its server goes through the exec server's own stream, not through the SOCKS port. A second path builds `ssh -L` for a tunnel. `remote.SSH.enableAgentForwarding` and `enableX11Forwarding` default to true, and their own descriptions say they only make your `ForwardAgent` and `ForwardX11` settings take effect.

What the window then lets the server in the computer do, read in VS Code 1.141.0's bundle:

| Link back | Evidence here | What a hostile computer reaches |
|---|---|---|
| Commands run in the window | `workbench.action.terminal.newLocal` and `sendSequence` are in the bundle. The Marketplace page says "A compromised remote could use the VS Code Remote connection to execute code on your local machine" (read 24 November, `research/2026-11-24-first-build-decisions/06-reaching-and-agent-programs.md`) | A terminal on your Mac, typed into |
| Your Mac's files | The bundle maps `vscode-local:` from the remote side to `file:` in the window | Files your user can read. Not exercised |
| Ports | `remote.autoForwardPorts` defaults to true, with source `process`; `remote.restoreForwardedPorts` to true; `remote.localPortHost` to `localhost` | A listener on your Mac's loopback for each port the computer listens on, at a number the computer chose |
| Sign-ins the window holds | `product.json` lists extension ids that get a GitHub or Microsoft session without a prompt (`trustedExtensionAuthAccess`) | Not tested whether a server under the computer's control can use them |

With an entry that clears forwardings, the SOCKS port is not opened (live, above). Whether the window still connects through its exec server was not run.

Cursor 2.6.22 is built on VS Code 1.105.1 and names its server `cursor-server`. Its Remote-SSH extension is not installed here, so nothing about it is verified.

Zed 1.30.2's binary sets `ControlMaster=no` and `ControlPersist=no` beside a `ControlPath` of its own. It sets nothing about forwarding, so your settings and Silo's entry apply.

### Claude Code, Codex, OpenCode and T3 Code

- **Claude desktop 6.28899.6.** All three places that build an `ssh` command add `-o ClearAllForwardings=yes -o ForwardAgent=no -o ForwardX11=no -o Tunnel=no -o PermitLocalCommand=no -o ControlMaster=no`, and `GSSAPIDelegateCredentials=no` where supported. It keeps a shared connection of its own with `-S`. No `-L`, `-R`, `-D`, `-A` or `-X` appears in an `ssh` command. Its vendor page says it installs a helper and Claude Code under `~/.claude/remote/` in the computer and delivers your Claude sign-in and claude.ai connectors to it (read 24 November). So what a hostile computer gains is the use of those accounts while the session lasts, not your Mac.
- **Claude Code 2.1.332 and Codex 0.172.0 in a computer.** They run wholly inside. What crosses is a sign-in: a link out, and one answer in to a loopback port (`sign-in-from-a-computer`, tried on Linux on 24 November). `codex login` here has `--device-auth`, which needs no port. Codex also has `app-server` and `remote-control` commands. Claude Code has `--remote-control`, which goes out to the provider and opens nothing toward the Mac.
- **OpenCode desktop 1.19.6.** It runs no `ssh`: the SSH option names in its bundle are a syntax grammar. It connects to an OpenCode server by address (port 4096, `OPENCODE_SERVER_PASSWORD`). To use one in a computer, a port of the computer must be reachable from the Mac.
- **T3 Code (Beta) 0.1.7.** Its tunnel is `ssh -o BatchMode=… -o ConnectTimeout=10 -o ExitOnForwardFailure=yes -o ControlMaster=no -o ControlPath=none -o ControlPersist=no … -n -N -L <local>:127.0.0.1:<remote> -- <host>`. It has no `-R` and sets nothing about the agent. Its "linked environments" let one environment start work in another. They are off by default, and which way a link runs was not checked.

### The matrix

| Tool, as checked here | Link back to the Mac | What a hostile computer reaches through it | Silo's entry and boundary: cut, shown, or not seen |
|---|---|---|---|
| `ssh` in a terminal | Agent, X11, remote forward, tunnel, only when the client asks | With `-A`: signatures from every key in your agent while connected. With `-R` or `-o ClearAllForwardings=no`: a listener in the computer that reaches a port of your Mac. With X11: your X display | Cut for settings files: agent and all port forwards. Not cut: X11, and anything on the command line. Not shown today |
| The terminal under it (Ghostty, iTerm2) | The bytes the computer prints | Your clipboard, notifications, links opened on click, and any fault in the terminal's parsing | Not seen |
| `ssh`'s sign-in | Keys and variables your general settings add | The public halves of your keys; `LANG` and `LC_*` | Not cut: both options add up |
| A shared connection | Later sessions and `-O forward` ride the first | A remote forward added with no new connection | Not cut: the entry leaves your `ControlMaster` on. Silo sees one connection for many sessions |
| VS Code Remote-SSH 0.128.0 | The window obeys the server it started in the computer | A terminal on your Mac, your files, loopback ports, perhaps the window's sign-ins | Not cut by any SSH option. Can be shown as "opened by VS Code" from the proxy's parent |
| Cursor | Not installed here | Not verified | |
| Zed 1.30.2 | A shared connection of its own, and a server in the computer | Not inspected beyond its flags | One connection per project |
| Claude desktop | None over SSH | Your Claude sign-in and connectors for the session (vendor page) | The boundary sees the computer's traffic to those hosts |
| Claude Code, Codex, or an MCP server in the computer | A sign-in link, and one answer to a loopback port | A page opened in your browser, and a loopback port number of its choosing | Silo's `links` asks you; the port takes one answer |
| OpenCode desktop | None | Nothing; it needs a port of the computer | MVP offers none |
| T3 Code 0.1.7 | None found | Nothing; it needs `-L` | The entry stops it from connecting |

### Recommendations for `computer-reached-over-ssh`

1. **Split "forwards nothing from your Mac, neither your SSH agent nor ports" by direction.** The case is T3 Code. A local forward opens a port of the computer on your Mac's loopback and carries nothing of the Mac into the computer. An agent, X11, a remote forward and a tunnel do. OpenSSH has no option that clears only the second kind. The sentence as taken forbids both, and the same decision names T3 Code as working.
2. **Replace "Silo's entries come first … does not apply to them" with a check.** The case is `ssh -A main`, or a tool that passes `-A`. A stand-in for `silo proxy` read its parent's arguments here (`ssh -F cfgP -A -R 9999:localhost:22 … main`). `ssh -G` with those arguments printed `forwardagent yes` and the remote forward. So `silo proxy` can refuse to hand over the connection when the result forwards the agent, X11, a remote port or a tunnel. It can write what it allowed, and which program asked, as a fact. With that check, `ClearAllForwardings yes` can leave the entry, and the tools that need `-L` or `-D` work.
3. **Say what "the way in" covers.** The matrix gives three kinds: a terminal, with only the terminal's own links; a tool that turns forwarding off itself, as Claude desktop does; and an editor with a server in the computer, where the link is the whole window. The decision already says the last, for VS Code.
4. **Keep "restoring a checkpoint from before brings it back" to changes on the disk.** The report of 24 November already asks this.

### Recommendations for `agent-programs-reach-every-computer`

1. **Add to the entry:** `ForwardX11 no`, `ForwardX11Trusted no`, `ControlMaster no`, `ControlPath none`, `IdentityAgent none`, `AddKeysToAgent no`, `UpdateHostKeys no`, `GSSAPIDelegateCredentials no`, and a `HostKeyAlias` of Silo's. Each is an option that takes its first value and that the spec's entry leaves to you. A tool that passes its own on the command line, as Zed and Claude desktop do for connection sharing, still wins.
2. **Decide the ports question before the build.** Either the entry keeps `ClearAllForwardings yes` and T3 Code, VS Code's tunnels and an OpenCode server wait for `ports-reached-from-your-mac`, or the proxy's check replaces it. I recommend the check: one `-o ClearAllForwardings=no` undoes the option, and so does a forward asked through a shared connection.
3. **Find how Silo learns that a connection ended.** With `ProxyUseFdpass`, `silo proxy` exits once `ssh` has the socket. "While it is open" in the decision then needs another signal, such as the `ssh` process ending.
4. **Check the include line at every start, with `ssh -G`.** This Mac's settings still start with include lines left by earlier Silo installs, and five of its include lines sit inside a `Host *` block, where an include is conditional.
5. **Settle the alias.** The feature says `ssh try-bun`. The app's test fixtures say `silo-main`.
6. **Add Mac kit tests beside test 08.** A VS Code window, T3 Code and Zed through the entry, with and without `ClearAllForwardings`; a hostile `sshd` that opens agent, X11 and forwarded channels; and OSC 52 through each terminal.
7. **For `sign-in-from-a-computer`:** show the link's host and the callback port on the approval, and give a waiting link an end. A program started in a VS Code terminal may open its link through VS Code instead of Silo's `links`; that was not checked here.

## Part 2A: taken decisions and properties to challenge or update

Git shows the edit of 30 November at 17:31 ("apply 30 November Apple Silicon benchmark findings") and polarzero's takes at 17:37 to 17:39. So the answers below are the text polarzero took.

| Entry | What lags, on one case |
|---|---|
| `linux-vm-engine` | Its sentence "Verified on Apple Silicon (30 November 2026)" lists "routes the console through a pseudo-terminal" and "resets the guest clock after resume". The libkrun report lists the pseudo-terminal under "not tried", and proposes the clock reset without doing it. "Direct-to-guest-RAM kernel loading" is a patch nobody wrote. The reclaim inside the guest was one diagnostic run by hand |
| `linux-vm-engine`, `computers-linux-main-on-a-mac` | "Verified the full Linux computer stack" joins four runs that shared no configuration. The Zig helper booted Ubuntu's kernel and initrd with stock gvproxy 0.8.7. Silo's kernel ran under a Rust launcher with stock gvproxy 0.9.0, no write hook, and a balloon whose launcher never sets `replace`. The network study booted Ubuntu's kernel. The checkpoint study ran sync mode `relaxed`. The first run of them together will be the build |
| `linux-vm-engine` | Two patches are both numbered `0004`: `pause_wait` in the checkpoint study, and the ring in the kernel study. Each sits on `0001` to `0003`. They were never applied together |
| `mvp-scope` | It says "a Linux main computer", "takes APFS copy-on-write disk checkpoints" and "compares file changes between checkpoints". `computers-are-peers` removed the role. `checkpoint-per-system` now clones nothing while a Linux computer runs. `file-changes-from-outside` reads each journal commit, apart from checkpoints |
| `checkpoint-per-system` | "If the copy fails, as on a full disk, no checkpoint is made" is true of a clone. With copy-before-write the copy happens before each write. A copy that fails leaves two choices: fail the computer's write, or lose that block for the open checkpoint and every older one. The answer names neither |
| `checkpoint-per-system` | Its note "Settled in the consolidation (27 November 2026)" says a checkpoint is "a list of written blocks". The answer taken on 30 November copies old bytes before each write. `research/README.md` says that note is where the reading that holds is found |
| `checkpoint-per-system` | Reading any checkpoint needs the live disk and every later checkpoint's file. The 30 November run checked 160 checkpoints while the Mac stayed up. It did not cut power. The delta file is flushed when its checkpoint closes, and libkrun's writes to the disk are cached, so nothing orders an old block's copy before the write that replaces it. Whether an older checkpoint survives a power cut was not measured |
| `checkpoints-taken-on-their-own` | "It never changes once saved". What a checkpoint holds does not change. Its file does: the open one grows with each first write, and removing a checkpoint between two kept ones means copying blocks into the older one |
| `fork-shares-disk-blocks`, `forking-a-computer` | A fork of a running computer is still a clone of its live disk. On this Mac that held the computer's writes for 0.2 to 0.4 s at 10,000 pieces and 1.3 to 5.0 s at 279,000. Each fork adds pieces, and no entry bounds them |
| `network-modes` | "Refuses disallowed connections immediately rather than dropping them silently". In the hand-off measured on 30 November, gvproxy completes every TCP handshake before the boundary decides, so a port scan sees every port open. The program sees a connection that opens and then closes, not one refused |
| `open-limited-or-closed` | "Cannot reach … your VPN". Shown for Tailscale, whose addresses fall in a range the patches cover. Not shown for a VPN that routes a public range. Under `-sealed` alone a name lookup is answered by the Mac's resolver, which on a VPN also answers the VPN's names |
| `idle-memory`, property `idle-computer-gives-memory-back` | After a build and five idle minutes the helper held 3,822 MiB against 1,657 idle, in `replace` mode. It fell to 1,972 MiB only after a reclaim run inside the guest. Apple's framework gave nothing back with a Linux guest. The property is a liveness property with no number, which `liveness-has-a-number` asks for. `guarantees-outside-the-computer` says a property that passes only when the inside cooperates is not kept, and this one needs the guest to free and report its memory |
| `speed-budgets` | "Each have a budget, written before their code". No MVP entry holds a budget for fork, start, checkpoint or idle memory. The numbers to set them from now exist: 2.8 s to SSH on a trimmed disk with Silo's kernel, 5.4 to 5.8 s for a fork with Ubuntu's, 0 to 7 ms for the write in flight at a checkpoint, 1.7 GiB idle |
| `record-speed-cost` | "The numbers go in this entry's notes". The Mac's are not there: the journal tap at −0.0% over five workloads (29 November), and the kernel's reports at −0.55% (30 November) |
| `mvp-api`, `receipts-of-work` | polarzero dropped `agent-summary-beside-receipt` on 30 November at 19:19. `mvp-api`, taken on 28 November, still says exports keep "agent summaries" apart. `receipts-of-work`'s notes say the receipt sits "beside the agent's own summary". The built `engine/src/receipts/export.zig` writes "### Agent summary (unverified)" and an `agent_summary` field |
| `computers-are-peers` | The built core still has roles `main` and `fork` and the refusal `cannot_drop_main` (`engine/src/core/moves.zig`). The entry's notes list this as a follow-up |
| `mvp-api` | "No socket is exposed inside a computer until after MVP", while `links` needs a program inside to hand Silo a link. No entry says how that link reaches Silo in MVP |
| property `nothing-shared-from-your-device` | "Nothing from your device is shared into a computer" names no actor. With a VS Code window open, a server in the computer can name your Mac's files. The property is Silo's to keep only if it reads "Silo shares nothing" |

One thing follows from two reports and is in neither. The network study's short and empty frames came from a kernel module that root loaded. Silo's kernel refuses `modprobe`, `insmod` and `init_module`. Whether root can hand the card such a frame another way under Silo's kernel was not tested.

## Part 2B: decisions after MVP that the MVP builds rest on

Every `needs` of an MVP entry points at a taken entry, so the plan's check passes. The dependencies below are in the texts and in the code, not in `needs`.

| MVP entry | Rests on, with no verdict | Why MVP hits it |
|---|---|---|
| `computers-linux-main-on-a-mac` | `when-the-engine-stops`, `engine-takes-back-helpers`, `engine-reconciles`, `multi-step-operations` | `processes`, taken, already says helpers outlive an engine restart. The protocol that finds them again is in these four. `guides/engineering.md` names "engine and helper" as a case that needs a protocol model before the first build worker |
| | `computer-stops-by-itself` | A reboot asked from inside makes libkrun exit in 2 s, so the helper ends. `sudo reboot` is an ordinary thing for an agent to run |
| | `what-stop-ends`, `main-clock-kept`, `mac-kept-awake` | `mac-app` already has stop, pause and resume. A resume leaves the guest's clock late by the pause, and a closed computer has no network time |
| | `memory-given-back`, `own-cost-targets` | The target for idle memory is "written first". The helper held 156.5 MiB of its own for the kernel and initrd it had copied |
| | `libkrun-patches`, `engine-patch-review` | The helper is built on four patches or more. These entries say how a patch is carried and reviewed |
| `engine-program-and-clients` (built) | `engine-saved-state`, `how-effects-work`, `engine-state`, `engine-limits`, `core-state-stays-small` | The code already does what they answer. `engine/src/loop/store.zig` is a log of inputs between two saved states, flushed with `F_FULLFSYNC` once per input, and `runtime.zig` flushes the record lines after it. `engine/src/drivers/driver.zig` hands an effect to its driver again after a restart. The 30 November run measured one such flush at 4 ms, and 0.1 to 4 s while another program writes. The engine does not group them |
| `agent-programs-reach-every-computer` | `reaching-a-computer`, `runs-outlive-the-terminal` | The feature's text is `reaching-a-computer`'s answer. The spec's `.keep` entry is the second |
| `sign-in-from-a-computer` | `channel-list` | It says opening a link "would be the eighth" channel. MVP builds it |
| `open-limited-or-closed` | `name-lookups`, `device-out-of-reach`, `network-before-rules` | Who answers a lookup in each mode, and the property behind "never your Mac" |
| `checkpoints-taken-on-their-own` | `checkpoint-storage`, `thinning-checkpoints`, `space-the-engine-keeps`, `low-disk` | "Never changes once saved" is `checkpoint-storage`'s property. Without thinning, checkpoints only grow. Without the reserve, a full volume stops the engine's own writes |
| `restore-to-a-checkpoint` | `restore-saves-first` | "Silo first saves where you were" is its answer, with the case where the save cannot be taken |
| `forking-a-computer` | `fork-identity`, `fork-per-system`, `what-a-fork-is-given`, `fork-and-sign-in`, `agent-program-data-file` | "A new identity with its scheduled jobs off and no copied logins". On a Mac nothing writes into the fork's ext4 disk from outside, so the only way measured is a unit on the fork's own disk |
| `record-of-a-computer` | `events-until-the-recorder`, `record-damaged-at-start`, `record-size-limit` | The journal tap wrote about 1.1 million lines and 199 MB a boot before compression (29 November). MVP has no limit |
| `receipts-of-work` | `what-silo-cannot-see` | The feature already lists what a receipt cannot show, as this entry words it |
| every MVP entry | `meanings-for-computers`, `meanings-for-the-boundary`, `meanings-for-agent-work` | Computer, fork, checkpoint, restore, drop, pause, stop, secret, agent program and login are set only there. `mvp-api` needs `one-name-per-concept` and uses all of them |

Eight of these already carry a note that a second agent, as `judge`, read them as entries about how Silo is built: `engine-saved-state`, `engine-state`, `core-state-stays-small`, `core-dependencies`, `core-knows-no-agents`, `engine-source-checks`, `events-until-the-recorder` and `where-rules-run`. Agents may take those once what they need is taken. The others set a property or a word, or change what you see, and are polarzero's.

## Part 2C: the stale notes after MVP, with the update for each

The first five have a section "Measured on this Mac (30 November 2026)" in their notes while their answer still says "to find out". The others have no Mac section.

1. **`memory-given-back`.** The answer and the notes' table say "libkrun returns freed memory on a Mac since 1.19.8". Update: "On libkrun 2.0's `main`, freed memory returns only in free page reporting mode `replace`: 4,058 MiB of 4 GiB within 5 s. The default mode and no balloon returned nothing in 3 minutes. 1.19.8 was not run. After a build and five idle minutes, `replace` alone held 3,822 MiB against 1,657 idle."
2. **`engine-saved-state`.** The answer says "whether it does on a Mac is to find out" and "whether writes have to be grouped, which is measured". Update: "On APFS an overwrite of the log takes new space for every block while a clone or a snapshot shares the file, and none otherwise. One `F_FULLFSYNC` takes 4 ms whatever it carries: 243 inputs a second at one per flush, 15,573 at 64, and 9 a second while another program writes. Writes are grouped. The built engine flushes once per input, and once more for its record lines."
3. **`space-the-engine-keeps`.** The choice says "The size of the reserve and the level are to find out on a Mac", and the notes call the overwrite "a Mac test". Update: "Measured: 256 MiB overwritten took 256 MiB of new space while a clone shared the file. The Mac kit's test 46, a local Time Machine snapshot, is still not run."
4. **`engine-takes-back-helpers`.** The answer says "whether it can be done is to find out by a trial". Update: "Shown on a Mac for libkrun: 6 of 6 trials, a double fork with `setsid` or a launchd job, ended by SIGKILL or `launchctl bootout`, taken back with both proofs in 0.5 to 5 ms. The engine was a Python stand-in. Not run: Linux, Apple's framework, Silo's engine."
5. **`when-the-engine-stops`.** The choice says "is still to find out by a trial". Update with the same result, and that `processes` now states it for MVP.
6. **`idle-memory-by-kind`.** It says "libkrun returns freed memory on a Mac since 1.19.8" and "whether a macOS guest answers it is unknown". Update: "With a Linux guest, Apple's framework gave nothing back, and driving its balloon to 2 GiB made its process hold the whole 8 GiB. A macOS guest was not run."
7. **`what-stop-ends`.** The answer says "How a Linux computer is asked to shut down is to find out". Update: "libkrun's stop request presses a key that systemd maps to power-off (`HandleRebootKey=poweroff`): 34 stops took 1.09 to 2.53 s and none needed a kill, 0.97 to 1.31 s with Silo's kernel."
8. **`fork-identity`.** The answer says "How Silo makes these changes before anything in the fork starts is to find out". The note of 24 November doubts a step run at boot, because "a disk the agent can write does not promise" it. Update: "On a Mac, 35 of 35 forks got a new machine id and hostname from the kernel's command line, a new MAC from the helper, and a new host key from a unit ordered before sshd (8 to 21 ms). That is the step at boot the earlier note doubts. Moving timers aside and zeroing sign-in files were not measured on a Mac. e2fsprogs is not installed here; Homebrew has it for arm64."
9. **`fork-per-system`.** The notes' table says "Under two seconds in earlier measurements". Update: "On this Mac a fork answered its first SSH command 5.4 to 5.5 s after the request with Ubuntu's kernel and initrd, 5.82 s at worst of 21. A cold boot from a fresh clone answered in 2.8 s with Silo's kernel and twelve units masked."
10. **`thinning-checkpoints`.** It says "Each removal made the computer's writes wait 0.08 to 0.19 s on XFS; on APFS that is a test for the Mac". Update: "On APFS, removing a clone took 0.16 s unshared, 0.6 to 1.3 s at 10,000 to 180,000 pieces and 5.4 to 6.0 s at 500,000. A writer that flushes waited up to 1.4 s behind it. Removing a copy-before-write checkpoint between two kept ones is a copy into the older one, which was not measured."
11. **`checkpoint-storage`.** The answer says "on the same drive … since a copy that shares blocks can live only there", and the notes call the full-volume overwrite "a test for the Mac". Update: "A Linux computer's checkpoint is now a file of old blocks that shares nothing. It can live on another drive, and it is read with the live disk and every later checkpoint's file."
12. **`network-before-rules`.** It says the promise "does not hold on stock gvproxy or #363's `-sealed`, which both forward ping", and leaves the Mac to "tests 07, 35 and 41". Update: "On this Mac, #430's patches with `-sealed` reached nothing of the Mac, its networks or Tailscale in 37 cases, ping included. Stock gvproxy and upstream `main` reached all of them. The copy must sit on upstream `main` with #781."
13. **`way-in-before-the-relay`.** It says "Measured on Linux with a Unix socket standing in for vsock". Update: "On this Mac, SSH over libkrun's vsock answered in every boot, and 2 of about 230 fresh connections hung for 60 s. #378's card that leads nowhere carried 8.2 Gbit/s up and 6.9 down. Both with a Linux computer."
14. **`main-clock-kept`.** It covers a sleep of the Mac only. Update: "libkrun hides a pause from the guest: after a 4 s pause the guest's clock was 4 s late. The clock is set after every resume as well as after a wake."
15. **`sizing-target`.** Its notes say "nothing measured on a Mac". Update: "One Linux computer of 8 GiB held 1.66 to 1.85 GiB idle, 4.6 to 4.8 GiB at the end of a build and `npm ci`, and 3.8 GiB five idle minutes later."

Smaller ones, each a sentence to change:

- `record-overhead-limit`: "Whether it can be kept is to find out".
- `checkpoint-at-each-turn`: "Whether checkpoints that often fit the checkpoint's speed target is to find out".
- `low-memory`: add that libkrun's pause call only queues the pause.
- `recorder-process`: its answer "Yes" against `processes`, which keeps the recorder in the engine for MVP.
- `libkrun-patches`: its inventory, with the two patches numbered `0004`.

## Part 2D: concept and wording smells

- **`ask` names two things.** `mac-app` and `first-screen-branching-timeline` call a sign-in link that waits for you a "blocking ask". The word's pending meaning is "What a hold shows you". `mvp-scope` says held requests come after MVP. `hold-limit`, taken, says every hold ends at a limit. The case: an MCP server opens 40 links overnight. Nothing says whether they end, and approving one in the morning opens a port for a program that gave up hours ago.
- **"The way in" is one channel that runs both ways.** `channel-list` counts "the way in from your Mac (a terminal, an editor)" as one. Part 1 shows a terminal's way in and an editor's link as two things with opposite directions. `guides/engineering.md` says a statement that needs a qualifier hides two concepts.
- **A word under `not` is in taken text.** `fact` lists "outside fact". `processes-from-inside-linux` says "outside disk facts". `processes-in-the-record` and `mvp-api`'s notes say "outside facts".
- **`main` is gone from the words and still a role.** It is in the text of 3 taken MVP entries, 11 taken ground entries and 40 entries after MVP, in two entry ids, in `PRODUCT.md` and in the built core. `meanings-for-computers` still sets `drop` as "Remove a fork or a fresh computer", which keeps an exception for a main that no longer exists.
- **The words MVP is built from are not in force.** `bin` is defined as "Where a dropped computer waits." Computer and drop are not defined.
- **`checkpoint` covers three storage forms.** A clone, a list of written blocks, and old blocks copied before a write. "Never changes once saved" is true of what it holds and false of its file.
- **`pause` promises "nothing is lost".** On libkrun the guest's clock loses the pause's length.
- **`helper` is "the process, one per computer".** Each computer has two processes where the stack uses gvproxy. `own-cost-targets` sets a target per process, and gvproxy's memory was not measured.
- **"Verified" joins separate runs.** See `linux-vm-engine` in Part 2A. `guides/writing.md` asks that each fact be checked against its source.

## What was not verified

- No hostile SSH server was run. That `ssh` refuses channels it did not ask for is read from the binary's strings.
- No tool was driven through a Silo entry: no VS Code window, no T3 Code, no Zed, no Claude desktop session. Their arguments were read in their bundles and replayed against a loopback `sshd`, which is OpenSSH on both ends, not a computer behind vsock.
- VS Code's link was read, not exercised: the file scheme, the local terminal commands and the sign-in list. Its clipboard reach, its `BROWSER` helper in a remote terminal and its `code` command in the computer were not checked.
- Cursor's Remote-SSH, the Codex app and an `opencode` command are not installed here.
- T3 Code's lastdrop build (0.1.13-ld.2) was counted, not read. Its Beta build was read.
- Claude desktop's delivery of your sign-in and connectors is from its vendor page, read on 24 November. No vendor page was fetched for this report.
- `scp`, `sftp` and openrsync were not run against a hostile sender. No terminal's parsing was tested.
- The Mac kit's test 08 (Claude desktop and the Codex app through an included entry with a passed socket) was not run here.
- Part 2 read all 744 entries by script for links, states and listed words. It read by hand the notes of about 60: every MVP decision on the virtual machine, the network, checkpoints, the record and the engine, and the entries after MVP named above. An entry not named here was not judged.
- The power-cut case of `checkpoint-per-system` is a reading of how the run was built, not a measurement.
- Nothing ran on a Linux host, and no macOS computer was run.

The checks ran from scratch files outside the repository, which were removed. The commands are given with each result.
