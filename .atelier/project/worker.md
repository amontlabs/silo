## Silo
- The plan's lists, every taken decision that is not replaced and the entries your task names bind you. `plan show <id>` prints them for one entry. Build by them. One you think should change goes in your report under 6, with your reason.
- Never change `plan/` unless your task says so.
- Use Node.js 26. Disk is tight: send long output to a log file and read the summary.
- When changing `engine/`, follow the checking loop in `guides/engineering.md` (`zig build check-source`, `zig build test` in both `prod` and `-Dlimits_profile=tiny`, and `sim` / `sim-tiny` / `loop-sim` when touching core, protocol, loop or storage).
- Never commit `.tla` or `.cfg` files under `engine/` or edit dated `.tla`/`.cfg` files under `research/` to track later code; upfront TLA+ trials run with `tools/tla/tlc` and commit only their passing `.tla` and `.cfg` files in a new dated folder under `research/` (`protocol-model-before-code-v2`).
