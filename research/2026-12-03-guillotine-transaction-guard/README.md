# Guillotine (`v0.1.1` Beta) for the transaction guard

An agent's technical review, 3 December 2026. This report checks `evmts/guillotine` (`v0.1.1` Beta, `main` on 3 December 2026) against Silo's `transaction-guard` extension and `blockchain-keys` design, and records the two off-chain payment edge cases taken from reviewing Agent OS Protocol's x402 design the same day.

## What was found

### Release state and toolchain match

- **Version and test coverage.** Guillotine is tagged `v0.1.1` (Beta, 27 November 2026; `main` updated 3 December 2026) under the MIT license. Its README reports `66,652 / 66,652` official Ethereum Execution Spec Tests passing across Frontier through Osaka (with opcode fusions both on and off), plus `5,324 / 5,324` core Zig tests and formal verification suites (Zean/Lean 4, SMT bitvector proofs and LLVM IR checks).
- **Same Zig toolchain as Silo.** Guillotine targets stock Zig `0.17.1` with native `preserve_none` tailcalls and no compiler fork, matching `minimum_zig_version = "0.17.1"` in `engine/build.zig.zon`.
- **Hardfork and L2 support.** Covers Frontier through Prague/Pectra and Osaka/Fusaka (including EIP-7702 authorization lists) and ships a public `layer2` module (`src/layer2/mod.zig`) covering Base and OP Stack execution (Bedrock through Jovian, with L1 data fees, operator fees, deposit transactions and EIP-7702 on Isthmus/Jovian) alongside Arbitrum configuration types.

### Surfaces compared for `transaction-guard`

`transaction-guard` runs as an isolated Silo extension in its own Linux computer (`extension-ships-a-computer`) and wakes on signature requests crossing `main`'s boundary to the wallet computer (`blockchain-keys`). Guillotine exposes three integration surfaces that fit this job differently:

| Surface | External RPC state (`CallbackHostDb`) | Internal call tree (`CallTracer`) | L2 fee & vault rules (`layer2`) | Fit for `transaction-guard` |
| --- | --- | --- | --- | --- |
| **Native Zig modules** (`dep.module("evm")`, `"voltaire"`, `"layer2"`) | Yes: `EvmConfig.DatabaseType = evm.CallbackHostDb` | Yes: `EvmConfig.InspectorType = evm.CallTracer` | Yes: `layer2.executor.execute` / `executeBase` take any polymorphic host | **Recommended.** Composes all three at comptime into one small binary with no JS runtime startup inside the extension computer. |
| **C ABI** (`libguillotine_ffi`, `sdks/c/include/guillotine.h`) | Yes: `guillotine_evm_create_with_host` (`GuillotineHostVTable`) | Separate constructor (`guillotine_evm_create_call_tracer`); not combined with `create_with_host` | Not exposed in `guillotine.h` | Works for mainnet-only callers in another language, but drops `CallTracer` and L2 support when using an external host DB. |
| **TypeScript SDK** (`@tevm/guillotine`, Node-API & Bun FFI) | Not exposed in `sdks/typescript/README.md` (local `setBalance` / `setCode` / `setStorage` only) | Yes (`{ callTracer: true }`) | Not exposed in SDK README | Wrong fit right now: lacks external host-state callbacks and reintroduces Node/Bun startup latency under a 5-second hold limit. |

### Mechanisms verified in Guillotine's source

1. **Read-through external state with fail-closed I/O (`src/callback_host_db.zig`).**
   `CallbackHostDb` wraps `GuillotineHostVTable` (`get_account`, `get_storage`, `get_code`) and caches loaded accounts, bytecode and storage slots in an in-memory `Database` overlay. It tracks lazy loads across `create_snapshot`, `revert_to_snapshot` and `begin_ephemeral_view` so reverted nested calls do not poison cached state. Returning `false` from `get_account` or `get_storage` records `error.DatabaseCorrupted` in `db.failure` and aborts execution rather than silently treating an RPC failure as zero balance or zero storage.
2. **Comptime composition (`src/evm_config.zig`, `src/evm.zig`).**
   `Evm(config)` accepts both `.DatabaseType = evm.CallbackHostDb` and `.InspectorType = evm.CallTracer` (with `.track_state_dump = true`) in one `EvmConfig`. Enabling an inspector turns off Tier 0 cold start and Tier 2 JIT (`evm.zig`), running the Tier 1 `preserve_none` fused dispatch interpreter directly — still in microseconds for DeFi calls.
3. **Structured call trees and state dumps (`src/tracer/inspectors.zig`, `sdks/c/include/guillotine.h`).**
   `CallTracer` records every nested `CALL`, `CALLCODE`, `DELEGATECALL`, `STATICCALL`, `CREATE` and `CREATE2` frame (`depth`, `parent_index`, `from`, `to`, `value`, `gas`, `gas_used`, `input`, `output`, `success`, `created_address`, `log_count`) without per-opcode `structLogs` overhead. One detail from reading `inspectors.zig`: `CallRecord` keeps `.value: u256` on the Zig struct, whereas `CallTracer.toJson()` does not emit `"value"`. Reading `CallTracer.calls.items` directly in Zig preserves internal ETH transfer values alongside `EvmResult` logs, selfdestructs, accessed addresses and `dumpState` for before-and-after balance and storage diffs.
4. **Polymorphic OP Stack / Base executor (`src/layer2/executor.zig`).**
   `layer2.executor.execute` and `executeBase` take `host: anytype` (`checkpoint`, `rollback`, `commit`, `caller`, `setCaller`, `credit`, `configure`, `executeFrame`), enforce nonce and balance checks including L1 data fees and operator fees, and settle vaults cleanly across reverts and halts. A Zig `transaction-guard` host backed by `CallbackHostDb` and `CallTracer` can drive both Ethereum mainnet and Base/OP Stack transactions through the same binary.

### What `transaction-guard` still builds itself

- **Block-pinned JSON-RPC state reader.** `src/provider/` is a small internal helper for examples and tests (no retries, batching or pooling in `src/provider/README.md`) and is not exported as a public Zig module in `src/modules.build.zig`. The extension provides its own JSON-RPC client behind `CallbackHostDb` (`eth_getBlockByNumber`, `eth_getBalance`, `eth_getTransactionCount`, `eth_getCode`, `eth_getStorageAt`), pinned to one block number/hash per simulation so chain state does not drift across lazy reads, and fails closed (holds the signature request) on any RPC error or timeout.
- **Asset and allowance diffing.** Guillotine gives pre/post account balances, storage slots, `CallTracer` frames, `logs` and `selfdestructs`. The guard turns those into a human-readable summary of what leaves, what arrives, and which spenders gain allowances (ETH, ERC-20, ERC-721, ERC-1155, EIP-7702 delegations), compares that against approved declarations, and later compares the mined receipt against the simulation.
- **Build dependency on Rust stable.** Guillotine's `build.zig` currently requires Rust stable to build its BN254 and BLS12-381 static crypto wrappers (`README.md`). The extension's recipe either includes Rust to build from source or installs a prebuilt Linux binary of the extension.

### Off-chain payment signatures (x402) and uncertain settlements

From reviewing Agent OS Protocol's payment docs (`docs/http-proofs-and-payments.md`, `docs/agent-wallets-and-payments-plan.md`) the same day, two concrete edge cases apply to `transaction-guard` and `blockchain-keys`:

- **x402 typed-data signatures.** Earlier research (`research/2026-11-24-record-and-spend/details/keys-and-routes.md`) treated x402 as out of reach because it assumed the wallet key lived inside `main`. With `blockchain-keys` placing the key in a wallet computer, x402 payment authorizations (typically `eth_signTypedData_v4`, such as EIP-3009 `transferWithAuthorization`, sent in an HTTP `PAYMENT-SIGNATURE` header) still cross `main`'s boundary as signature requests. The guard can parse the typed-data fields (asset, recipient, amount, network, expiry) and match them against a `402 PAYMENT-REQUIRED` quote instead of issuing one generic warning.
- **Pre-sign cap reservations and uncertain settlements.** If an HTTP response or chain receipt is lost after signing, counting spend only on confirmed receipts undercounts and letting an agent sign a new nonce on retry can double-spend. Any spend cap in the guard should reserve before signing, hold the reservation while settlement is uncertain, replay the same signed payload on retry, and release only after reconciling nonce and expiry against finalized chain state.

## What this changes in the plan

| Entry id | Change |
| --- | --- |
| `transaction-guard` | Record Guillotine `v0.1.1` Beta as the native Zig simulator choice (over the earlier Node/Tevm sketch), noting `CallbackHostDb`, `CallTracer`, `layer2`, the block-pinned JSON-RPC reader, and the x402 typed-data and pre-sign reservation edge cases. |
| `first-extensions-that-ship` | Note that Guillotine `v0.1.1` Beta makes `transaction-guard` a concrete native Zig extension to build first as a test and showcase of the full extension interface. |
| `blockchain-keys` | Note that keeping the signing key in a wallet computer also brings off-chain HTTP payment signatures (such as x402 `eth_signTypedData_v4`) under boundary rules and `transaction-guard`, updating the earlier assumption in `research/2026-11-24-record-and-spend/details/keys-and-routes.md`. |

## What was not verified

- Every Guillotine claim in this report comes from reading `evmts/guillotine` directly on GitHub (`v0.1.0` and `v0.1.1` release metadata, `README.md`, `src/root.zig`, `src/modules.build.zig`, `src/evm_config.zig`, `src/evm.zig` lines 1–180, `src/callback_host_db.zig`, `src/tracer/inspectors.zig`, `src/layer2/mod.zig`, `src/layer2/executor.zig` lines 1–300, `src/provider/README.md`, `sdks/c/include/guillotine.h`, and `sdks/typescript/{README.md,package.json}`) on 3 December 2026.
- `evmts/guillotine` was not cloned or compiled locally, its binary size and startup time were not measured inside a Silo Linux extension computer, and no live RPC-backed `CallbackHostDb` simulation was executed against Ethereum mainnet or Base.
- `src/layer2/optimism/` and `src/layer2/base/` fee/precompile wiring and `src/evm.zig`'s exact `setInspector` / `dumpState` call signatures were not read in full; check them directly when building the first `transaction-guard` prototype.
