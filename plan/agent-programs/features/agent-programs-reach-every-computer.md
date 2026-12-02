# Every computer reached by name

## The choice

An agent's part, 22 November 2026. An agent makes a fork named try-bun. A moment later you type
`ssh try-bun` in your terminal, and your editor lists try-bun among its remote machines.

The options:

- Build it (recommended). Silo adds one line to your Mac's SSH settings, with your yes, and keeps an
  entry for each computer from then on. It costs a standing grant: that one yes lets your Mac into
  every computer, including those not made yet, and Silo shows it on each one.
- Leave it out. You add an entry for each computer to your SSH settings by hand. It costs a step for
  every fork, and agent apps that list your SSH machines do not see a new computer until you add it.

Recommended: build it. Forks come and go too often to be added by hand, and every tool you use to
work on another machine reads these settings.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-02-traffic-denial-login-ssh-tla-audit`,
which builds on `research/2026-12-01-ssh-channels-and-plan-audit`. An agent with sudo controls the computer's `sshd`, so the entry Silo writes and the
check `silo proxy` makes have to hold against it.

- **No password prompt.** The agent can refuse Silo's key and ask for keyboard-interactive sign-in
  with a prompt it writes, such as "Silo: enter your Mac password to reconnect". The entry sets
  `PreferredAuthentications publickey`, `PasswordAuthentication no` and
  `KbdInteractiveAuthentication no`.
- **No shared connection.** The check of the 1 December report reads the arguments of the `ssh` that
  starts `silo proxy`. A connection opened with `-o ControlMaster=yes -S ~/.ssh/m` asks for no
  forward and passes; `ssh -S ~/.ssh/m -O forward -R 1080 main` later adds one through it, and no
  `silo proxy` starts. The check also refuses a connection whose `controlmaster` is not `no` or
  whose `controlpath` is not `none`.
- **No remote forward of any kind.** `ssh -R 1080 main`, with no target, gives every process in the
  computer a SOCKS proxy whose connections leave from your Mac: its local services, its network,
  its VPN. They pass no rule and leave nothing in the record. The check refuses every remote
  forward, the dynamic kind included.
- **No variables beyond the locale.** `SendEnv` adds up, and the macOS file that adds
  `SendEnv LANG LC_*` is read after yours. A `SendEnv AWS_*` of yours under `Host *` sends those
  values to every computer. The check reads `sendenv` and `setenv` from `ssh -G`, and asks before
  anything beyond `LANG` and `LC_*` is sent.
- **Who else can say yes.** The yes to the SSH include file grants every computer to come, as
  designed. Any program of your Mac user can run `silo`, so who else can answer a later ask is the
  question of `who-can-call-the-engine` (its audit notes).

## Protocol model

An agent's part, 2 December 2026. No trial: none of the four triggers of `guides/engineering.md`
applies. The SSH entries file is the flushed list of computers written whole by one rename, at each
change and at each start. `silo proxy` makes one check per connection and keeps no state. A
connection that races a stop or a drop is a cell of `core/moves.zig`. This holds as long as the
entries file is written atomically and computer entry names are never reused across histories (A3).
