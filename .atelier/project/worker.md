## Silo
- The plan's lists, every taken decision that is not replaced and the entries your task names bind you. `plan show <id>` prints them for one entry. Build by them. One you think should change goes in your report under 6, with your reason.
- Never change `plan/` unless your task says so.
- Use Node.js 26. Disk is tight: send long output to a log file and read the summary.
- When changing `engine/`, follow the checking loop in `guides/engineering.md` (`zig build check-source`, `zig build test` in both `prod` and `-Dlimits_profile=tiny`, and `sim` / `sim-tiny` / `loop-sim` when touching core, protocol, loop or storage).
- Never commit `.tla` or `.cfg` files to `engine/` or any merged branch; TLA+ models live only on throwaway `trial/<id>` branches and run with `tools/tla/tlc`.
