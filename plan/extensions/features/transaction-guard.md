# The transaction guard

polarzero, 27 November 2026:

> App I'm building makes it super easy to write extensions that sit at the network boundary it
> would be super cool to do some builtin crypto extensions. E.g. simulate crypto transactions with
> guillotine/tevm and hold outbound request for your review if you're getting rekt
>
> Or let your agents do anything without approvals inside the vm but it has to declare a set of
> transactions and hold/block them if your balance decreases
>
> [...] you can record a simulation from outside by catching it at the boundary, and yes maybe
> compare what actually comes back

## The choice

An agent's part, 27 November 2026. An agent manages a position for you. It asks to sign a
transaction that calls `approve` on a token for an address you have never used, with no limit.
Your balance does not move. A week later the address takes everything.

The options:

- A guard on the request for a signature (recommended). The key lives in a wallet computer
  (`blockchain-keys`), so every transaction and every signed message passes one request, and the
  guard is asked about it. It costs a wallet computer and the entries listed below, none of which
  exists yet.
- A guard on the node's host. The extension reads `eth_sendRawTransaction` on the hosts its
  manifest names. It needs no wallet computer. It costs every signature that never reaches a
  node, such as a permit, and it sees every transaction only on a computer limited to those hosts.
- A rule only. A rule holds every request for a signature, with no simulation. It executes
  nothing. It costs an ask for each one, with nothing to tell you what the transaction does.

Recommended: a guard on the request for a signature.

## Why it fits

An agent's part. A simulation can be wrong: the chain's state moves between the simulation and
the block, and a contract can behave differently when simulated. So its result is an opinion, and
an opinion may hold or deny and never allow (`less-sure-less-power`). The guard only holds. What
allows a transaction is the rule you set on the channel to the wallet computer, and your yes to a
declaration.

## What it needs that does not exist yet

- The body of a request to a channel its manifest names (`request-content-to-an-extension`).
- The response of the node, afterwards (`response-to-an-extension`).
- An explanation you can read in the ask (`explanation-in-an-ask`).
- A declaration you approve once (`declaration-is-a-report`).
- The key outside main (`blockchain-keys`).

## Two things it must get right

- "The balance decreases" is not the test. Fees lower it on every transaction, a swap lowers one
  token and raises another, and an approval changes no balance. The guard reports what leaves,
  what arrives and who is given the right to spend.
- A hold has a limit (`hold-limit`), and a person needs time to read a transaction. The limit for
  a hold by this extension is to find out.

## What it would look like

An agent's sketch. It was never run. The names of the interface are invented, since none is
written yet (`extension-tools`), and the call to tevm is from memory. It shows the length: if the
real one is much longer, the interface is wrong. It leaves out the comparison with the receipt.

```json
{ "name": "transaction-guard", "version": "0.1.0", "recipe": "recipe.silo",
  "rules": [{ "read": { "channel": "wallet" }, "as": "json-rpc" }],
  "tools": [
    { "reads": "requests", "to": "rules" },
    { "reads": "record", "kinds": ["declaration"] },
    { "protects": "requests", "to": "rules", "may": ["hold"] }],
  "wakes": [{ "on": "request", "operation": ["eth_sendTransaction", "eth_signTypedData_v4"],
              "run": "node guard.js", "limit_ms": 5000, "no_answer": "deny" }] }
```

```ts
import { wake, answer, read } from "@silo/extension";
import { createMemoryClient, http } from "tevm";
import { keccak256, toHex } from "viem";

const TRANSFER = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef";
const APPROVAL = "0x8c5be1e5ebec7d5bd14f71427d1e84f3dd0314c0f7b2291e5b200ac8c7c3b925";
const w = await wake(), call = w.body, text: string[] = [], lines = [w.id];

if (call.method === "eth_signTypedData_v4") text.push("A signed message can move tokens with no transaction. Read it.");
else {
  const tx = call.params[0], key = keccak256(toHex(JSON.stringify([tx.to, tx.data ?? "0x", tx.value ?? "0x0"])));
  const fork = createMemoryClient({ fork: { transport: http(process.env.FORK_RPC_URL!) } });
  const sim = await fork.tevmCall({ from: tx.from, to: tx.to, data: tx.data, value: BigInt(tx.value ?? 0), throwOnFail: false });
  const mine = (topic: string) => (sim.logs ?? []).filter(l => l.topics[0] === topic && BigInt(l.topics[1]) === BigInt(tx.from)).length;
  const got = { ok: !sim.errors?.length, wei: String(BigInt(tx.value ?? 0)), transfers: mine(TRANSFER), approvals: mine(APPROVAL) };
  const [approved] = await read({ kinds: ["declaration"], where: { name: "eth-tx", key, answer: "yes" } });
  if (approved) lines.push(approved.id);
  const asDeclared = approved && got.ok && JSON.stringify(approved.body.expects) === JSON.stringify(got);
  if (!asDeclared) text.push(approved ? `You approved ${JSON.stringify(approved.body.expects)}; the simulation gives ${JSON.stringify(got)}.`
    : `Not approved by you. ${got.wei} wei, ${got.transfers} transfer(s) and ${got.approvals} approval(s) leave ${tx.from} for ${tx.to}.`);
}
answer(text.length ? { answer: "hold", explanation: { text: text.join(" "), lines } } : { answer: "go" });
```

Two things this sketch gets wrong on purpose, to stay short. It counts transfer and approval
logs, where a real guard compares balances and allowances before and after. And it starts a
program for each request: starting Node and fetching the chain's state will pass the 5 seconds
given, so a real one keeps a process running, or holds at once and simulates during the hold.

## Off-chain payment signatures (x402) and uncertain settlements (3 December 2026)

An agent's part, 3 December 2026, from reviewing the x402 payment flow in Agent OS Protocol
(`docs/http-proofs-and-payments.md` and `docs/agent-wallets-and-payments-plan.md`).

Two cases go beyond a single `eth_sendTransaction` call to a node:

- **HTTP 402 payment signatures (x402).** Earlier research
  (`research/2026-11-24-record-and-spend/details/keys-and-routes.md`) left x402 out of reach because
  it assumed the wallet key lived inside the computer. With `blockchain-keys`, the signing key lives
  in the wallet computer, so an x402 payment still crosses the boundary as a signature request. On
  EVM chains, an x402 client typically signs a typed-data authorization (such as an EIP-3009
  `transferWithAuthorization` via `eth_signTypedData_v4`) and sends it in a `PAYMENT-SIGNATURE` HTTP
  header instead of submitting an RPC transaction. Rather than showing one generic warning, the
  guard should read the asset, recipient, amount, network and expiry from the typed data. When the
  boundary also saw the `402 PAYMENT-REQUIRED` quote, the guard can match the signature request
  against that quote and hold anything that does not match an approved declaration or cap.
- **Reserving a cap before signing and reconciling uncertain settlements.** If an HTTP response or
  chain receipt is lost after the wallet signs a transaction or payment authorization, the spend may
  still settle on chain. A cap counted only from returned receipts misses that spend, and letting
  the agent sign a fresh nonce on retry can spend twice. Any spend limit in this extension should
  reserve the amount before letting a signing request pass, keep the reservation locked while
  settlement is uncertain, and release it only after checking the recorded nonce and expiry against
  finalized chain state. On retry, the caller replays the original signed payload instead of asking
  for a new signature.

## Simulating with Guillotine (3 December 2026)

polarzero, 3 December 2026, noted that `evmts/guillotine` is ready for beta and would fit
`transaction-guard` as a first-class extension to test and showcase.

An agent's part, 3 December 2026, from
[`research/2026-12-03-guillotine-transaction-guard/README.md`](../../../research/2026-12-03-guillotine-transaction-guard/README.md)
(checked against `evmts/guillotine` `v0.1.1` Beta, `main` on 3 December 2026):

- **Coverage and toolchain.** Guillotine is an Ethereum Virtual Machine in Zig `0.17.1`, the same
  version Silo's engine uses. It passes the official Ethereum Execution Spec Tests through Osaka
  (`66,652 / 66,652`), includes Base and OP Stack L2 execution in its `layer2` module (Bedrock
  through Jovian, with L1 data and operator fees), and handles EIP-7702 authorization lists.
- **Fit for `transaction-guard`.** The Node and Tevm sketch above noted that starting Node per
  request would pass a 5-second hold limit. A compiled Zig binary running inside the extension's
  computer avoids runtime startup overhead and executes mainnet DeFi calls in microseconds.
  `EvmConfig` composes the pieces the sketch had to fake with log counting at compile time:
  - `CallbackHostDb` (`src/callback_host_db.zig`, `GuillotineHostVTable`) lazily loads accounts,
    bytecode and storage slots from an external store into an in-memory overlay with snapshot and
    revert support. A host I/O error aborts execution instead of silently returning zero state.
  - `CallTracer` (`src/tracer/inspectors.zig`) attaches via `EvmConfig.InspectorType` alongside
    `DatabaseType = CallbackHostDb` and `track_state_dump = true`. Reading `CallTracer.calls.items`
    in Zig gives nested internal calls including ETH transfer values (`CallRecord.value`, which
    `toJson()` omits), `DELEGATECALL`, contract creation and reverts, beside `EvmResult`'s logs,
    selfdestructs, accessed addresses and `dumpState` for before-and-after balance and storage
    diffs.
  - `layer2.executor.execute` and `executeBase` (`src/layer2/executor.zig`) take a polymorphic host,
    so the same `CallbackHostDb` and `CallTracer` binary can simulate Base and OP Stack L2
    transactions with L1 data and operator fees.
- **Native Zig module over the C ABI or TypeScript SDK.** In `sdks/c/include/guillotine.h`,
  `guillotine_evm_create_with_host` creates a fixed Osaka mainnet handle without `CallTracer` or
  `layer2` fee rules, and `@tevm/guillotine` does not yet expose external host-state callbacks.
  Using Guillotine as a Zig package (`dep.module("evm")`, `dep.module("voltaire")` and
  `dep.module("layer2")`) inside the extension computer gives `CallbackHostDb`, `CallTracer` and L2
  execution in one binary.
- **What the extension still builds itself.** Guillotine's `src/provider/` is an internal example
  helper and is not exported as a public module in `src/modules.build.zig`. The extension supplies
  its own JSON-RPC state reader behind `CallbackHostDb` (`eth_getBlockByNumber`, `eth_getBalance`,
  `eth_getTransactionCount`, `eth_getCode`, `eth_getStorageAt`), pinned to one block number so chain
  state does not drift mid-simulation. Building Guillotine from source currently requires Rust
  stable for its BN254 and BLS12-381 static crypto wrappers, which the extension's recipe or
  prebuilt binary has to account for.
