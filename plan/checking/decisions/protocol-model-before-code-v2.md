# In which language the engine's checks are written, when a TLA+ protocol model comes before code, and where its files go

## The choice

An agent's part, 3 December 2026. Replaces `protocol-model-before-code`, which polarzero took on
29 November 2026.

The case: on 2 December 2026 a TLA+ trial modeled the source-to-recorder line count protocol
(`SiloRecordCounts`, in [`record-of-a-computer`](../../record/features/record-of-a-computer.md)):
30 actions, 5 invariants, 5 temporal liveness properties, 372,614 distinct states, and 6 min 55 s
in `tools/tla/tlc`. It caught two protocol bugs before the code was written, and its `.tla` and
`.cfg` files were deleted when the trial ended, as `protocol-model-before-code` requires. Two
things break under that rule:

- When December's counter-audits tightened `tools/tla/tlc` and
  [`guides/engineering.md`](../../../guides/engineering.md) (requiring explicit action lists for
  uninstantiated actions and no-fault progress witnesses that weak fairness on a clock cannot
  satisfy vacuously), deleted specs like `SiloRecordCounts` could not be re-run against the
  stricter gate without rewriting them from prose.
- When a later decision changes that protocol (for instance, interacting with off-Mac record heads
  or adding batching), the next agent has to rebuild a 30-action model from notes instead of
  editing the earlier `.tla` file. Meanwhile, several December research reports pasted raw `.tla`
  modules inside 60–80 KB Markdown files anyway (such as `SiloCheckpoints` in
  [`research/2026-12-01-checkpoints-durability-tla-and-audit/README.md`](../../../research/2026-12-01-checkpoints-durability-tla-and-audit/README.md)
  and `SiloSplit` in
  [`research/2026-12-01-linux-vm-tla-counter-audit/README.md`](../../../research/2026-12-01-linux-vm-tla-counter-audit/README.md)),
  giving the storage cost without runnable files.

`protocol-model-before-code` rejected keeping `.tla` files because a permanent second model beside
the Zig core drifts from the code. Keeping the passing `.tla` and `.cfg` files as dated, frozen
evidence under `research/` is a different thing: [`research/README.md`](../../../research/README.md)
already holds dated prototypes under the rule that they are evidence, not product, never edited
after their date, and never authority over the plan or the code.

The options:

- Keep all permanent checks in Zig and CI Zig-only, and commit each upfront trial's passing `.tla`
  and `.cfg` files in a dated folder under `research/` (recommended). The folder holds only the
  passing spec and configuration (no TLC state dumps or scratch drafts), never lives under
  `engine/`, is never run in `tools/ci/check.sh`, and is never edited after its date to track later
  code. The entry's `## Protocol model` notes link the folder alongside the state table,
  counterexamples, planted faults and Zig check mapping. A later protocol change writes a new dated
  folder under `research/` and re-checks any assumptions copied from an earlier model against the
  current plan and code. It costs small dated files under `research/` and the discipline not to
  inherit stale assumptions from an earlier model without checking them.
- Keep `protocol-model-before-code` as written and delete `.tla` and `.cfg` files at the end of
  every trial. It keeps the repository completely free of `.tla` files and removes any chance that
  an agent mistakes a dated spec for live documentation or copies stale assumptions forward. It
  costs losing reproducibility when `tools/tla/tlc` tightens its gate, making counter-audits
  harder, and rebuilding multi-actor specs from prose whenever a protocol evolves.
- Maintain permanent `.tla` specifications in sync with `engine/` and check them in CI. Already
  rejected in `model-tool`, `model-of-access-first` and `protocol-model-before-code`. It costs
  silent drift unless trace-validation glue is maintained on every engine change, plus Java/TLC
  and multi-minute state explorations in CI.

Recommended: keep permanent checks in Zig and CI Zig-only, and commit each upfront trial's passing
`.tla` and `.cfg` files in a dated folder under `research/` as dated evidence.

## Notes

An agent's part, 3 December 2026.

- `protocol-model-before-code` added no words, principles or properties, so replacing it leaves the
  lists unchanged.
- `model-tool` and `model-of-access-first` stay in force: there is still no maintained second model
  beside `engine/`, and no CI check runs TLC.
- If polarzero takes this decision, follow-up doc updates will align
  [`guides/engineering.md`](../../../guides/engineering.md), `.atelier/project/orchestrator.md`,
  `.atelier/project/worker.md` (and regenerated `.atelier/rules/`), `tools/tla/tlc`,
  [`plan/checking/README.md`](../README.md), and `AGENTS.md` so they point upfront TLA+ trials to
  dated folders under `research/` instead of deleting the passing `.tla` and `.cfg` files.
