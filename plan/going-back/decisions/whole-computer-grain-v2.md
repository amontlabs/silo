# What going back to a whole computer at one moment promises

## The choice

An agent's part, 3 December 2026. Replaces `whole-computer-grain`, which polarzero took earlier.

The case: you run an agent program inside a computer whose conversations are synced to a vendor's
cloud service or tied to server-side state under a remote `session_id`. At 14:10 you fork the
computer from a 14:05 checkpoint, or restore the computer to 14:05 after a bad edit, and resume
work. The virtual disk returns to 14:05, while the restored or forked virtual machine still holds
the original `session_id` on disk. In a fork, both computers send turns under that same remote
`session_id` and collide on one server-side conversation. After a restore, the restored computer
reconnects to that remote `session_id` and meets turns sent after 14:05 that the server never
rewound. Even in the earlier stand-in-provider check (`conversation-resumes-in-a-copy`,
`recognising-a-conversation`), Claude Code kept sending the same `x-claude-code-session-id` and
`session_id` in `metadata.user_id` from both computers, and Codex kept sending the same `session-id`,
`thread-id` and `prompt_cache_key`.

`whole-computer-grain` promised that a restore or a fork "returns the disk and the conversations to
the same moment." From Silo's position outside the virtual machine (`one-position`), Silo's core
controls the virtual disk and knows nothing about individual agent programs (`mechanism-or-use`), so
it cannot enforce conversation rewind when state lives off-disk or depends on vendor-side session
identifiers.

The options:

- Promise whole-disk consistency only, and later memory, strictly agnostic to agent programs
  (recommended). Silo's core guarantees a consistent disk at one moment across restores and forks,
  and will extend that machine-level guarantee to memory once `checkpoints-with-memory` is built.
  Conversation files kept purely on that disk rewind naturally as part of the disk. Remote or synced
  conversation state and agent-program-specific session-id rewriting or conversation forking belong
  in optional adapters or extensions rather than in Silo's core. It costs a narrower promise. An
  agent program that syncs sessions remotely does not rewind or branch cleanly from Silo's core
  alone, so it needs an optional adapter or extension, or a fresh conversation after a restore or
  fork.
- Keep `whole-computer-grain` and make Silo's core rewrite agent-program session state on restore
  and fork. Silo's core would inspect each agent program's on-disk session files or traffic to mint
  new session ids, truncate synced history or call vendor APIs to fork remote conversations. It
  costs coupling Silo's core to undocumented internal formats and vendor protocols that break across
  agent-program updates, working against `mechanism-or-use` and `documented-surfaces`. It also fails
  for any vendor without a server-side rewind or fork API, and for any agent program Silo does not
  know.
- Keep `whole-computer-grain` as written without building core session rewriting. Silo continues to
  promise that restores and forks return both the disk and the conversations to the same moment,
  while rewinding only the disk. It costs a promise that breaks mid-task whenever an agent program
  syncs sessions remotely or keys server-side state on the copied `session_id`.

Recommended: promise whole-disk consistency only, and later memory, strictly agnostic to agent
programs. Silo's core should promise only what its position outside the virtual machine can
actually enforce, and leave agent-program-specific conversation handling to optional adapters or
extensions.

## Notes

An agent's part, 3 December 2026.

- `whole-computer-grain` added no words, principles or properties, so replacing it leaves the lists
  unchanged.
- `conversation-resumes-in-a-copy` and `conversation-taken-up-again` stay open to track per-version
  live checks of which agent programs resume cleanly from local disk files after a restore or fork,
  including checking real-account remote session sync and duplicate `session_id` reuse.
- `restore-to-a-checkpoint`, `checkpoints-taken-on-their-own`, `forking-a-computer` and
  `what-a-restore-leaves` currently reference `whole-computer-grain`. If polarzero takes this
  decision, follow-up wording updates can narrow their conversation phrasing to match local disk
  files.
