# Computers

Peer macOS and Linux virtual machines where your agents work, created from base images, recipes or
checkpoints of another computer.

## For

To give agents isolated computers of their own with full access inside, while keeping what they do
away from your host machine.

## Why it is so

- **All computers are peers** (`computers-are-peers`). You create any computer you want, name it
  whatever you like, and fork any computer from a checkpoint into another computer.
- **Nothing of your device goes in** (`nothing-shared-from-your-device`). What a computer can
  reach is the work of `boundary`.
- **The same thing on both systems** (`macos-and-linux-consistent`, `agents-drive-the-screen`,
  `one-kind-of-computer`).
- **A Mac holds a few, not fifty** (`computers-per-mac`, `idle-computer-gives-memory-back`,
  `many-forks-elsewhere`).
- **Low memory or disk** (`low-memory-or-disk`).

## One example

Three agents work in a daily computer across two repositories, and a risky try runs in a fork taken
from one of its checkpoints. The Mac runs low on memory: the meter is a fact, so what Silo does is
a rule.
