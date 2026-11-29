# Rules that act on the computer

## The choice

An agent's part, 22 November 2026 (updated 29 November 2026 to include taking a checkpoint). You put
a fake token in main that no honest task uses. One night a request carries it towards a host. A
rule denies the request, stops main and alerts you. On another computer, a rule takes a checkpoint
whenever a request reaches a deploy API or a secret is used.

The options:

- Build it (recommended). A rule on a fact can take a checkpoint, pause or stop the computer, and
  alert you while you are away. Whatever was sending the fake token is ended before it tries
  anything else, and checkpoints land at the exact facts you care about. It costs what a stop ends:
  every program running in main, the honest ones included. A rule is exact, so it also fires when
  the cause was harmless, such as a script of yours that uploads its whole environment.
- Leave it out. A rule only decides on the request. The token is denied, and you stop main or take
  a checkpoint by hand when you see the alert. It costs the hours until you look.

Recommended: build it. A planted secret with an alarm on it is useful only if something acts when
you are not there, and taking a checkpoint on a fact uses the same rule mechanism
(`checkpoint-trigger-rules`).
