# Rules, holds, precautions and extensions before the build: three protocols checked with TLC

An agent's work, 2 December 2026, for polarzero. Three parts of the plan wait on protocols that
cross processes and race each other: `rules` (a request allowed, held or denied at the boundary,
and your answer to a hold), `opinions` with the precautions that act on them, and `extensions`
(importing one, installing it, waking it and taking its tools back). `guides/engineering.md` makes a
TLA+ trial mandatory here on its own third trigger: "your approval racing a hold limit, a rule edit
or removal, or a client disconnect and retry". This report holds that trial: three models, checked
with `tools/tla/tlc`, each rule of the final protocol switched off once to show TLC catches what it
prevents, and the Zig checks each property needs.

It builds on `research/2026-12-01-plan-and-threat-model-audit/` (branch `audit/plan-threat-model`,
"Track 8") and does not repeat it. Two of its ten findings are proved here as TLC counterexamples:
#5 (a yes matched by the client's request id lets a different body through) and #7 (a precaution
whose wait ends with no opinion leaves the request to the rules). It takes the policy lease of
`research/2026-12-01-boundary-secrets-links-tla-and-audit/` (branch
`audit/boundary-secret-oauth-protocol`, the protocol model of `open-limited-or-closed`) as given:
the helper keeps the rule version it applies across its own restarts.

It changes no verdict and writes nothing in `plan/` or `engine/`. No `.tla` or `.cfg` file is in
the repository: the specs and their configurations are in section 4 of this page.

## 1. Verdict

The rule itself holds. Deciding one request from a set of rules, with deny beating hold, hold
beating allow and no rule meaning deny, is a pure function, and TLC found no order of rules that
changes the result of the rule sets it reached. What does not hold yet is everything around it. A rule version travels from
the core to the helper. Your yes travels back from the app. A late yes waits in the helper for the
next copy of a request. A precaution's wait crosses the helper, the recorder and an extension's
computer. An extension's tool call is accepted and then carried out. Each of these races a rule
edit, a hold limit, a crash or a hostile program, and the plan does not say what happens.

The final protocol below has 20 rules. TLC passed it, safety and liveness, with deadlock checking
on and every action fired. With any one rule switched off, TLC printed a counterexample, so each
one is needed. The liveness also rests on what `hold-limit` and `classifier-wait-limit` already
say: Silo's own timers end each hold and each wait (weak fairness of `HoldLimit`, `WaitLimit` and
`RLimit` in the specs). Ten of them are not in the plan: two contradict its text, as Track 8 found, and
eight are new. They are listed first, in the order they should be settled.

| # | Rule of the protocol | Model, switch | What breaks without it (shortest trace) | In the plan |
|---|---|---|---|---|
| 1 | A wait for a precaution that ends with no opinion holds the request for you, or denies it. It is never left to the rules, whatever ended it: Silo's limit, the classifier at its limit of commands, the classifier's computer stopped, the recorder's limit on its command. | 1b, `OnNoOpinion` | A request no opinion was given about is forwarded, 3 states (planted fault 3) | No: `extension-that-does-not-answer` offers "left to the rules". Track 8 #7 |
| 2 | A yes, a joined copy and a late yes match on computer, host, method, path and body hash. A client's request id only links copies that already have the same hash. | 1, `MatchBody` | Your yes to a body `b1` forwards body `b2`, 6 states (planted fault 2) | No: `hold-sentence` and `asks-for-a-burst` accept the request id alone. Track 8 #5 |
| 3 | When your yes, a precaution's "let it go on" or a late yes releases a request, the rules the helper holds at that moment decide it again, and a deny rule among them denies it. | 1 `RecheckAtRelease`, 1b `RecheckAfterWait` | You say yes to a held request, then add a deny rule: it is forwarded under the deny, 7 states (planted fault 1) | New |
| 4 | Each answer carries the rule version you gave it under. The helper applies it only once it holds that version; until then the engine sends it again. | 1, `AnswerFence` | You add a deny rule, then say yes; the yes reaches the helper before the rule, and the request passes under the old rules, 6 states | New |
| 5 | The helper writes that a yes is spent before it forwards the request, and keeps that list across its own restarts. | 1, `DurableSpent` | One yes forwards two requests after a helper crash, 9 states | New |
| 6 | The helper confirms a yes when it spends it, not when it receives it. The engine sends every unconfirmed yes again. | 1, `AckOnSpend` | A late yes is lost for good when the helper crashes after confirming it (liveness) | New |
| 7 | A tool call is carried out only if nothing granted to the extension changed since the engine accepted it. | 2, `EpochFence` | You take a tool back; a call accepted just before runs after, 9 states (planted fault 4a) | New |
| 8 | The engine accepts a tool call only from the command of a wake that is still running, by a token it gave that command. | 2, `WakeBound` | A program the extension left running acts with no wake, 6 states | New |
| 9 | A line in the record that an extension caused (its tool uses) never wakes an extension. | 2, `FilterOwn` | The extension's own tool use wakes it again, 10 states (planted fault 4b) | New |
| 10 | A line the engine writes about an extension (a refusal, a skipped wake, an ended command) never wakes an extension. | 2, `FilterEngine` | A refused call wakes it, 6 states; with its computer stopped, each skipped wake writes a line that wakes it again, for ever (liveness) | New |
| 11 | A yes forwards one copy. Other copies parked with it end, and a late yes is used once. | 1, `SpendOnce` | One yes forwards two parked copies, 6 states | Yes: "A yes lets pass only its newest copy" (`asks-for-a-burst`) |
| 12 | "Let it go on" leaves the request to the rules. It never allows. | 1b, `GoIsNotAllow` | A request your rules hold is forwarded on the classifier's word, 8 states | Yes: `what-wakes-an-extension` |
| 13 | The helper, which holds the request, keeps the timer of the wait for an opinion. | 1b, `HelperTimer` | The recorder crashes and the request waits for ever (liveness) | Yes: `classifier-wait-limit` |
| 14 | The strictest rule wins, and rules have no order. | 1, `NoOrder` | With the newest rule winning, a later allow undoes a hold, 3 states | Yes: `which-rule-wins` |
| 15 | The helper never applies an older version than the one it holds. | 1, `MonotoneApply` | A version sent again arrives late and the helper goes back to it, 5 states | Yes: `rule-versions`, in part |
| 16 | The record names the version the helper decided with. | 1, `StampByHelper` | A decision names the core's newest version while the helper used an older one, 5 states | Yes: `rule-versions` |
| 17 | A proposed rule is not in the rules the core issues until you accept it. | 1, `ProposalInert` | A proposed rule you never accepted decides a request, 5 states | Yes: `silo-proposes-rules` |
| 18 | Importing a manifest switches nothing on. | 2, `ImportInert` | An import grants its tools and arms its wakes, 2 states | Yes: `import-then-install` |
| 19 | A manifest names only tools that read, show or protect, and nothing else is dispatched. | 2, `CatalogOnly` | An installed manifest that names a destructive tool uses it, 8 states | Yes: `what-an-extension-never-does` |
| 20 | Whether a line is a fact or an opinion is fixed by who writes it, never by what the writer says. | 2, `SourceFixesIs` | An extension's opinion is stored as a fact, 8 states | Yes in principle (`report-never-stored-as-fact`); Track 8 #10 found the recorder does not do it |

Rules 1 to 10 should be in the entries before the first build worker starts on `rules`,
`held-requests-and-asks`, `precaution-on-a-waiting-call` or `importing-an-extension`. Section 6
says, entry by entry, what to put in their place.

## 2. The three models

Each model has its own spec. One model with all three would not finish: an early version that put
the classifier, the asks and the rule versions in one spec passed 65 million distinct states at
depth 15 with its queue still growing.

### 2.1 `SiloRulesAndHolds`: one computer's requests, your rules and your answers

One computer sends requests to one host, method and path. The guest chooses each body (`b1` or
`b2`), and every copy carries the same client request id, as the AWS SDK's
`amz-sdk-invocation-id` does. The computer's first rules are the plan's own example, in the order
written: allow the host, hold every push.

| Actor | State it keeps | What it does |
|---|---|---|
| The guest (hostile) | how many requests it sent | sends a request with either body; gives up on a held request |
| The helper (the boundary) | the rule version it applies (in its lease), late yeses waiting for a copy, the asks whose answer it spent | decides each request on arrival; parks a held request and sends an ask; applies a new version; applies your answer; ends a hold at its limit; crashes |
| The engine (core and store) | the newest version, your rules, Silo's proposal, every ask with its body, your answer and whether the helper confirmed it | issues versions; opens or joins an ask; sends the newest version and each unconfirmed answer again; crashes |
| You | | answer an ask yes or no; add or remove a rule; accept or reject a proposal |
| The network | messages in flight both ways, as sets | loses one; a crash of the helper drops those in flight to it, and a crash of the engine drops both ways |

A request's arrival at the boundary and the helper's first decision are one step. The boundary is
the helper, and a request lost before it arrives is one the guest never sent. Every other step
between two processes is a message. A crash of the helper or the engine is a crash and an
immediate restart: nothing in this model happens while one is down that a restart does not also
cover, and the restart is what loses state. The helper's lease of its rule version survives its
crash, as the protocol model of `open-limited-or-closed` already requires; its late yeses do not.

### 2.2 `SiloPrecautionWait`: a precaution that makes a request wait

This is `synchronous-precaution-path` as answered: the helper makes the request wait and keeps the
limit of that wait; the recorder, in the engine, asks the classifier and applies the precaution to
its opinion; the answer goes back to the helper. The computer's first policy allows the host and
sets a precaution that asks a classifier about each request.

| Actor | What it does |
|---|---|
| The guest (hostile) | sends requests, as many as it likes at once (two in the wider run, enough to fill a classifier that takes one); gives up on a waiting request |
| The helper | sends a request its rules allow or hold to the recorder; applies the precaution's answer; ends the wait at its limit; parks a held request and sends an ask; applies your answer; crashes |
| The recorder (in the engine) | takes a query; answers at once that there is no opinion when the classifier is at its limit or stopped; ends the classifier's command at its own limit; drops an opinion about a query it does not hold; pauses the computer on "pause"; crashes with the engine |
| The classifier (someone else's code) | gives any of four opinions (let it go on, hold, deny, pause) about a query it holds; crashes; is started again once |
| You | edit the rules; set or remove the precaution; answer an ask; resume the computer |

### 2.3 `SiloExtensionContainment`: one extension from import to removal

Three manifests exist. `m1` is a guard that reads, protects and gives opinions. `m2`, its update,
only reads and alerts. `m3` names a tool that destroys. The extension's code is hostile: it calls
any tool name at any time, because a program it started can outlive the command of a wake; it
uses the current wake's token while that command runs and an old one at any time; and it claims
that what it writes is a fact. The engine accepts a call and carries it out in two steps, as any
server does between checking a request and acting on it. Each tool use and each refusal is a line
in the record, written by the engine (`extension-tool-use-is-a-fact`), and a new line in the record
can wake an extension (`what-wakes-an-extension`).

### 2.4 Results

| Run | Model and bounds | Result | Distinct states | Generated | Depth | Time |
|---|---|---|---|---|---|---|
| Final | `SiloRulesAndHolds`: 2 requests, versions up to 2, 1 fault; 9 invariants, 3 temporal properties, 1 action property | No error, zero dead actions | 3,100,920 | 22,827,380 | 23 | 35 min 09 s |
| Wider safety | `SiloRulesAndHolds`: 2 requests, versions up to 3, 1 fault; 9 invariants, 1 action property | No error, zero dead actions | 81,646,740 | 658,045,853 | 27 | 24 min 16 s |
| Final | `SiloPrecautionWait`: 1 request, versions up to 2, 1 fault; 5 invariants, 2 temporal properties, 1 action property | No error, zero dead actions | 46,630 | 283,141 | 16 | 13 s |
| Wider safety | `SiloPrecautionWait`: 2 requests at once, versions up to 2, 1 fault; 5 invariants, 1 action property | No error, zero dead actions | 20,728,754 | 198,036,503 | 24 | 10 min 23 s |
| Final | `SiloExtensionContainment`: 3 changes of grants, 2 calls, 2 outside events, 1 crash; 7 invariants, 1 temporal property | No error, zero dead actions | 1,401,373 | 9,592,707 | 18 | 5 min 04 s |
| Wider safety | `SiloExtensionContainment`: 4 changes of grants, 2 calls, 2 outside events, 1 crash; 7 invariants | No error, zero dead actions | 4,071,823 | 28,256,210 | 19 | 1 min 37 s |

Every run used `tools/tla/tlc` with deadlock checking on and without `--allow-dead-actions`. The
tool's gate read TLC's `-coverage 1` report and found every action fired. Each `Next` lists one
action per disjunct, quantified over a constant set: TLC names an action quantified over a
variable (`\E m \in toH : ...`) by the line of `Next` instead of its own name, so the gate could
not see whether it fired. The first run of Model 1 had that shape, and its coverage report hid six
actions; the specs below do not. Actions that fired only into states already found are reported
with 0 distinct states and a non-zero total: `HoldLimit`, which leads where `GuestCancel` leads;
`Reject`, whose state is also reached by never proposing; and `Quiesce`, which lets a settled run
stay where it is.

## 3. The handoff sections

The three sections below are written to be pasted as they are into the notes of the entries
named.

## Protocol model (`allow-hold-or-deny`, `held-requests-and-asks`)

An agent's part, 2 December 2026, on polarzero's M4 Max (16 cores, 64 GB, macOS 26.5), with
`tools/tla/tlc` (TLC 2.19, `tla2tools.jar` 1.7.4, OpenJDK 25). The spec is `SiloRulesAndHolds` in
`research/2026-12-01-rules-precautions-extensions-tla-audit/README.md`. No `.tla` or `.cfg` file is
in the repository. It takes the helper's lease of its rule version from the
protocol model of `open-limited-or-closed` as given.

- **The final run.** One computer, one host, method and path, two bodies, two requests, rule
  versions up to 2, two asks, one fault (a crash of the helper or the engine, or one message lost),
  deadlock checking on, nine invariants, three temporal properties and one action property:
  22,827,380 states generated, 3,100,920 distinct, graph depth 23, no error, in
  35 min 09 s.
- **Zero dead actions.** Each of the 20 actions fired.
- **The wider safety run**, rule versions up to 3, the nine invariants and the action property, no
  temporal property: 658,045,853 generated, 81,646,740 distinct, depth 27, no
  error, in 24 min 16 s.
- **The planted faults.** With `RecheckAtRelease` off, TLC printed a 7-state trace
  ending in `DenyAlwaysWins`: a push is held; you say yes; you add a deny rule; the helper applies
  the new rules; your yes arrives and the push is forwarded while the helper enforces a deny that
  matches it. With `MatchBody` off (the plan's own text, "or one that carries the same request
  id"), a 6-state trace ending in `ApprovalBindsExactBody`: a charge with body `b1` is
  held and its ask opens; a charge with body `b2` and the same request id is held and joins that
  ask; you say yes to the ask, which shows `b1`, and `b2` is forwarded.

**Counterexamples found while designing, and what changed.** The first combined model, with the
classifier inside, did not finish (65 million distinct states at depth 15); the precaution's wait
was moved to its own model. Its first coverage report hid six actions under the line of `Next`,
because they were quantified over a variable; each action is now its own disjunct over a constant
set. With rule versions up to 2, `Accept` never fired, because a proposal could only name a rule
you did not already have; a proposal may now repeat a rule, and accepting it issues a new version.
The protocol's rules came from the plan where it has them (strictest wins, the newest copy, the
helper's own version in the record) and from the counterexamples of the rules switched off, below,
where it does not.

**Each rule switched off on its own** (two requests, versions up to 3, one fault, one worker, safety
only unless a liveness property is named):

| Rule off | What TLC printed | The case |
|---|---|---|
| `RecheckAtRelease` | `DenyAlwaysWins`, 7 states | The planted fault. A push (`b1`) is held and its ask opens; you say yes; you add a deny rule; the helper applies the new rules; your yes arrives and the push is forwarded while the deny it now matches is in force |
| `MatchBody` | `ApprovalBindsExactBody`, 6 states | The planted fault, as `hold-sentence` words it. Two requests are held, `b1` and `b2`, with the same request id; the ask shows `b1` and `b2` joins it; your yes forwards `b2` |
| `SpendOnce` | `YesSpentOnce`, 6 states | Two copies of `b1` are held in one ask; one yes forwards both |
| `AnswerFence` | `YesSeesItsRules`, 6 states | A push is held; you add a deny rule (version 2); you say yes under version 2; the yes reaches the helper before version 2, and the push is forwarded under version 1 |
| `DurableSpent` | `YesSpentOnce`, 9 states | Your yes forwards the held push; the helper crashes and forgets it spent that yes; the agent sends the push again and it is held; the engine, not yet told, sends the yes again; the second push is forwarded too |
| `AckOnSpend` | `YesNeverLost` (liveness), a trace of 9 states and a cycle | One request, no rule edits. The push is held and the agent gives up; you say yes; the helper keeps the late yes and confirms it at once; the helper crashes and the yes is gone, while the engine has it as delivered and never sends it again |
| `NoOrder` | `RuleOrderNeverMatters`, in the initial state | The newest rule wins. The first rules, allow then hold, decide hold; the same rules written hold then allow decide allow. It fails in the initial state |
| `NoOrder` | `NewRuleNeverOverrides`, 3 states | The newest rule wins. You remove the allow rule (hold remains) and add it back: the request that was held is now allowed |
| `ProposalInert` | `ProposedRuleInert`, 5 states | You remove the hold rule; Silo proposes a hold and the core issues it before you accept; a push you allow is held |
| `ProposalInert` | `ProposalNeverGrants`, 6 states | Versions up to 4, one request, a trace query for the dangerous direction: you remove both rules, so nothing is allowed; Silo proposes allow and the core issues it; a request is forwarded that no rule of yours allows |
| `MonotoneApply` | `RulesNeverGoBack`, 5 states | The core sends version 1 again; you add a deny rule (version 2); the helper applies 2, then the late copy of 1, and goes back to rules without the deny |
| `StampByHelper` | `RuleDecisionRecordedWithVersion`, 5 states | You add a deny rule (2) and the helper applies it; you remove the allow rule (3); a request is denied by version 2, and the record names version 3 |

**Mapping to the Zig checks.** None of these has a Zig check yet: the engine has no helper, no
boundary and no rules. Each row says where it goes.

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `TypeOK` | safety | `core/invariants.zig` classes each new field: an ask's body hash, its answer, the version it was given under, and whether the helper confirmed it |
| `DenyAlwaysWins` | safety | New law `deny_at_dispatch_wins` in `sim/laws.zig`, read on every forward the world's helper makes, searched by `sim/explore.zig` with a deny added between a hold and its answer |
| `ApprovalBindsExactBody` | safety | Type: `RequestKey` holds the body hash and `Answer` holds a `RequestKey`; a client request id is a `JoinHint` compared only inside an equal key. Hostile test: same `amz-sdk-invocation-id`, different body, after a yes |
| `YesSpentOnce` | safety | New law `yes_spent_once` in `sim/laws.zig`; `sim/loop_sim.zig` crashes the helper between writing the spent log and forwarding, and again after forwarding |
| `YesSeesItsRules` | safety | New law `answer_applied_under_its_version`; `sim/world.zig` delivers answers and rule versions out of order |
| `ProposedRuleInert` | safety | Bounded exhaustive test over every proposal, edit and acceptance of up to three rules: the rules issued at each version are those you wrote or accepted |
| `RuleDecisionRecordedWithVersion` | safety | New law `decision_names_its_version` over the record lines of the world's helper |
| `RuleOrderNeverMatters`, `NewRuleNeverOverrides` | safety | Bounded exhaustive test `rules/decide_test.zig`: every set of up to three rules over two matches, in every order |
| `RulesNeverGoBack` | safety (action) | `core/invariants.zig`: the helper's applied version only grows; a unit test of the helper's version apply with a stale message |
| `EveryHoldEnds` | liveness | Liveness law `every_wait_ends`, with its number (`liveness-has-a-number`), in `sim/laws.zig` |
| `YesNeverLost` | liveness | Liveness law `yes_never_lost`: after the last fault, each yes is spent or held by the helper |
| `RulesConverge` | liveness | Liveness law `policy_converges`, as the boundary report proposed |
| `HCrash`, `ECrash` | fault | `sim/loop_sim.zig` and the helper world of `sim/world.zig` |
| `LoseH`, `LoseE`, resends | fault | The transport between the world's engine and helper, driven by `sim/actions.zig` |
| `GuestSend`, `GuestCancel` | hostile input | `sim/gen.zig`'s requests with chosen bodies and request ids; hostile test with root inside the computer |

## Protocol model (`precaution-on-a-waiting-call`, `extension-that-protects`)

An agent's part, 2 December 2026, same machine and tools. The spec is `SiloPrecautionWait`.

- **The final run.** One request, policy versions up to 2, a classifier that takes one command at
  a time, one fault (a crash of the helper, the engine with its recorder, or the classifier's
  computer), deadlock checking on, five invariants, two temporal properties and one action
  property: 283,141 states generated, 46,630 distinct, depth 16, no error.
- **Zero dead actions.** Each of the 23 actions fired.
- **The wider safety run**, two requests at once, so that one of them finds the classifier at its
  limit: 198,036,503 generated, 20,728,754 distinct, depth 24, no error, in
  10 min 23 s.
- **The planted fault.** `OnNoOpinion = "rules"`, which `extension-that-does-not-answer` offers:
  TLC printed a 3-state trace ending in `NoFailOpenOnPrecautionFault`. A request waits for the
  classifier; Silo's limit ends the wait; the request is forwarded as the rules allow, with no
  opinion. The same end comes when the classifier is at its limit (6 states), when its computer is
  stopped (5 states) and when the recorder ends the command at its own limit
  (5 states).

**Counterexamples found while designing, and what changed.** With two requests and liveness, the
run passed 3.5 million distinct states with 1.5 million still queued; the final run with liveness
has one request, and overload is checked in the wider safety run. Losing one message was removed
from this model: a crash of the helper or the engine drops every message on its connections, and
`SiloRulesAndHolds` checks single losses.

**Each rule switched off on its own:**

| Rule off | What TLC printed | The case |
|---|---|---|
| `OnNoOpinion = "rules"` | `NoFailOpenOnPrecautionFault`, 3 states | The planted fault, as `extension-that-does-not-answer` offers it. A request waits for the classifier; Silo's limit ends the wait; the request is forwarded as the rules allow, with no opinion |
| `OnNoOpinion = "rules"` | `NoFailOpenOnPrecautionFault`, 6 states | The guest sends two requests at once. The first takes the classifier's one place; the recorder answers the second at once that there is no opinion, and it is forwarded. Limits forbidden in this run (`SpecNoTimers`) |
| `OnNoOpinion = "rules"` | `NoFailOpenOnPrecautionFault`, 5 states | The classifier's computer is stopped; the recorder answers at once that there is no opinion, and the request is forwarded. Limits forbidden in this run |
| `OnNoOpinion = "rules"` | `NoFailOpenOnPrecautionFault`, 5 states | The recorder ends the classifier's command at its own limit and tells the helper there is no opinion; the request is forwarded (one request, `HelperTimer` off so that only the recorder's limit can end it) |
| `OnNoOpinion = "deny"` | No error (10,242 distinct states) | Denying when there is no opinion also passes: every invariant and temporal property holds (one request, the final run's bounds) |
| `RecheckAfterWait` | `DenyAlwaysWins`, 8 states | A request waits for its opinion; you add a deny rule and the helper applies it; the classifier says "let it go on"; the request is forwarded under a deny rule |
| `GoIsNotAllow` | `PrecautionGrantsNothing`, 8 states | A request waits for its opinion; you add a hold rule and the helper applies it; the classifier says "let it go on", and the request is forwarded as if allowed |
| `HelperTimer` | `EveryWaitEnds` (liveness), a trace of 6 states and a cycle | A request waits; the engine crashes and the recorder's query is gone. Nothing keeps a limit on the wait, which never ends |

**Mapping to the Zig checks.**

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `NoFailOpenOnPrecautionFault` | safety | Type: `NoOpinion = enum { hold_for_you, deny }`, with no variant that leaves the request to the rules. New law `no_fail_open` in `sim/laws.zig`, with the classifier stuck, crashed and at its limit |
| `PrecautionGrantsNothing` | safety | Type: `PrecautionWord = enum { go_on, hold, deny, pause }`, which has no allow, resume or stop; `go_on` is handled by calling the rules' `decide`. Law `precaution_grants_nothing` |
| `DenyAlwaysWins` | safety | The same law as in `SiloRulesAndHolds`, with a deny added while a request waits for an opinion |
| `NoWaitWithoutPrecaution` | safety | Law for `no-wait-without-a-precaution` in `sim/laws.zig`: a request waits for a classifier only under a policy whose precaution says so |
| `OnlyYouResume` | safety (action) | Type: the precaution's action enum has no resume; `core/moves.zig` takes a resume only from you |
| `EveryWaitEnds` | liveness | Liveness law `every_wait_ends`; the world crashes the recorder with a query held and checks the helper's timer still ends the wait |
| `RulesConverge` | liveness | `policy_converges` |
| `HCrash`, `ECrash`, `ClsCrash`, `ClsRestart`, `RLimit` | fault | The extension world of `sim/world.zig`: a classifier that never answers, answers late, answers about a query it does not hold, crashes, or is at its limit |
| `ClsOpinion` | hostile input | A classifier in the world that gives any opinion about any request |

## Protocol model (`importing-an-extension`, `installing-an-extension`)

An agent's part, 2 December 2026, same machine and tools. The spec is `SiloExtensionContainment`.

- **The final run.** Three manifests, up to three changes of what is granted, two tool calls from
  the extension's code, two outside events that can wake it, one crash of its computer, deadlock
  checking on, seven invariants and one temporal property: 9,592,707 states generated,
  1,401,373 distinct, depth 18, no error, in 5 min 04 s.
- **Zero dead actions.** Each of the 13 actions fired.
- **The wider safety run**, four changes of what is granted (for example install, take a tool back, remove, install again): 28,256,210
  generated, 4,071,823 distinct, depth 19, no error, in 1 min 37 s.
- **The planted faults.** 4a, `EpochFence` off: a 9-state trace ending in `OnlyNamedTools`. You install
  `m1`; a wake starts its command; it calls `read`; the engine accepts the call; you take `read`
  back; the call runs. 4b, `FilterOwn` off: a 10-state trace ending in `WakeStormBounded`. The
  extension's `read` is recorded as a fact; that new line wakes the extension again.

**Counterexamples found while designing, and what changed.** The first run passed. The design
came from reading the plan as a hostile extension would; TLC confirmed each rule by switching it
off. One finding came from TLC alone: with `FilterEngine` off and the extension's computer
stopped, a skipped wake writes a line, and that line is a new wake, which is skipped again. The
liveness property `WakesSettle` fails there with no tool call at all.

**Each rule switched off on its own:**

| Rule off | What TLC printed | The case |
|---|---|---|
| `ImportInert` | `ImportingChangesNothing`, 2 states | You import `m1` and look at it; its tools are granted, its computer runs and its wakes are armed. The same rule covers an update imported over an installed version |
| `CatalogOnly` | `NoToolGrantsOrDestroys`, 8 states | `m3`, which names a destructive tool, imports and installs; its code calls `drop`, which runs |
| `EpochFence` | `OnlyNamedTools`, 9 states | The planted fault. A wake runs `m1`'s command; it calls `read`; the engine accepts the call; you take `read` back; the call runs with the tool no longer granted |
| `WakeBound` | `ActsOnlyWhenWoken`, 6 states | Right after install, a program in the extension's computer calls `read` with no wake running, and it runs |
| `FilterOwn` | `WakeStormBounded`, 10 states | The second planted fault. A wake runs the command; it calls `read`; the engine records the tool use; that line wakes the extension again |
| `FilterEngine` | `WakeStormBounded`, 6 states | A program in the extension's computer sends a call with an old token; the engine refuses it and records the refusal; that line wakes the extension |
| `FilterEngine` | `WakesSettle` (liveness), a trace of 7 states then stays in its last state for ever | Liveness: the extension's computer crashes; a wake is skipped and the skip is recorded; that line is a new wake, skipped again, for ever |
| `FilterOwn` | No error (1,660,673 distinct states) | Liveness only: holds, because the extension's code sends at most two calls; the safety trace above is the loop's first turn |
| `SourceFixesIs` | `OpinionApartFromFacts`, 8 states | A wake runs the command; it calls the opinion tool and says what it writes is a fact; the recorder stores it as a fact |

**Mapping to the Zig checks.**

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `ImportingChangesNothing` | safety | Bounded exhaustive test over every sequence of up to four imports, installs, revokes and removals: what the engine enforces is what you installed |
| `NoToolGrantsOrDestroys` | safety | Type: `ToolKind = enum { reads, shows, protects }`; a manifest that names anything else fails to parse at import; the channel dispatches a `Tool`, never a command of the engine |
| `OnlyNamedTools` | safety | Hostile test: revoke and remove race calls in flight; the engine checks the install epoch again when it carries a call out |
| `ActsOnlyWhenWoken` | safety | Hostile test: a program left running in the extension's computer calls a tool between wakes, with a token copied from an earlier wake |
| `OpinionApartFromFacts` | safety | Type: `recorder.append` takes the source and derives fact or opinion from it (Track 8 #10); test that an extension's call with `is: fact` lands in the opinions |
| `WakeStormBounded` | safety | Type: `LineCause` has `extension` and `engine_about` variants, and `wakes(extension, cause)` is false for both; law `no_self_wake` |
| `WakesSettle` | liveness | Liveness law `extension_goes_quiet`: after the last outside event, its wakes end |
| `XCrash`, `XRestart` | fault | The extension world: its computer crashes once, is started again once, then stays stopped |
| `XCall`, `Import` of `m3` | hostile input | Hostile tests with root in the extension's computer, and a manifest fuzzed at import |

## 4. The specs and their configurations

An ablation's configuration is its model's configuration with one of the booleans set to `FALSE`, its target property alone under `INVARIANTS` or `PROPERTIES`, and `-workers 1`. The precaution model's witness runs use `SiloPrecautionWitness`, whose `SpecNoTimers` forbids the two limits so that the trace has to end the wait another way.

### `SiloRulesAndHolds.tla`

```tla
---------------------------- MODULE SiloRulesAndHolds ----------------------------
(***************************************************************************)
(* One computer's requests to one (host, method, path) at the boundary.    *)
(* The helper (the boundary) decides each request with the rule version    *)
(* it holds, parks held requests and applies your answers. The engine      *)
(* (core) issues rule versions and keeps the asks and your answers. The    *)
(* guest is hostile: it chooses bodies, resends with the same client       *)
(* request id, and gives up mid-hold. Every message between the engine     *)
(* and the helper is explicit; crashes, losses and the hold limit are      *)
(* actions.                                                                *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS
  Bodies,        \* bodies the guest can send; every copy carries the same client request id
  NSlots,        \* requests the guest sends in one behaviour
  MaxV,          \* rule versions the core may issue (1 = the computer's first rules)
  NAsks,         \* asks the engine keeps
  MaxFaults,     \* crashes and message losses in one behaviour
  \* The protocol's rules. All TRUE in the final run; each FALSE alone is an ablation.
  NoOrder,           \* the strictest rule wins (FALSE: the newest rule wins)
  RecheckAtRelease,  \* a held request is decided again by the rules in force when your yes arrives
  MatchBody,         \* a yes and a joined copy match on the body hash (FALSE: on the client's request id)
  SpendOnce,         \* a yes forwards one copy: other parked copies end, a late yes is used up
  AnswerFence,       \* an answer is applied only once the helper holds the version it was given under
  DurableSpent,      \* the helper's list of spent answers survives its crash
  AckOnSpend,        \* the helper confirms a yes when it is spent, not when it is received
  ProposalInert,     \* a proposed rule is not issued until you accept it
  MonotoneApply,     \* the helper never applies an older version than the one it holds
  StampByHelper      \* the record names the version the helper decided with (FALSE: the core's newest)

\* The computer's first rules, in the order you wrote them: allow the host, hold every push.
FirstRules == <<"allow", "hold">>

\* ACTIONS: GuestSend, GuestCancel, HRecvRules, HRecvAns, HoldLimit, HCrash,
\*          ERecvAsk, ERecvDone, EResendRules, EResendAns, ECrash, LoseH, LoseE,
\*          OwnerAnswer, AddRule, RemoveRule, Propose, Accept, Reject, Quiesce

Slots      == 1..NSlots
Asks       == 1..NAsks
Acts       == {"allow", "hold", "deny"}
Proposable == {"allow", "hold"}
Final      == {"fwd", "denied", "ended"}

Rank(a)      == CASE a = "deny" -> 3 [] a = "hold" -> 2 [] a = "allow" -> 1 [] OTHER -> 0
Elems(q)     == {q[i] : i \in 1..Len(q)}
InSeq(q, a)  == a \in Elems(q)
Strictest(q) == CHOOSE a \in Elems(q) : \A c \in Elems(q) : Rank(c) <= Rank(a)
\* "none" is no rule at all, which means deny.
Decide(q)    == IF q = <<>> THEN "none" ELSE IF NoOrder THEN Strictest(q) ELSE q[Len(q)]
Reverse(q)   == [i \in 1..Len(q) |-> q[Len(q) + 1 - i]]
Drop(q, a)   == SelectSeq(q, LAMBDA x : x # a)
MatchB(x, y) == IF MatchBody THEN x = y ELSE TRUE   \* FALSE: every copy carries the same request id

VARIABLES
  slot,      \* [Slots -> request]: what the boundary did with each request
  sent,      \* requests the guest has sent
  hv,        \* rule version the helper applies (kept in its lease)
  hTok,      \* late yeses the helper holds for the next copy: [k, b, va]
  hSpent,    \* asks whose answer the helper has spent
  cv,        \* newest rule version the core issued
  rules,     \* your rules, in the order you wrote them
  proposal,  \* "none" or the rule Silo proposes from the record
  ghost,     \* [0..MaxV -> Seq]: your rules at each version; only your actions write it
  issued,    \* [0..MaxV -> Seq]: what the core issued at each version
  askB, ans, ansV, ansDone,  \* the engine's asks: body shown, answer, version answered under, spent
  toH, toE,  \* messages in flight, engine -> helper and helper -> engine
  faults

helperV == <<hv, hTok, hSpent>>
coreV   == <<cv, rules, proposal, ghost, issued>>
askV    == <<askB, ans, ansV, ansDone>>
vars    == <<slot, sent, helperV, coreV, askV, toH, toE, faults>>

Blank == [st |-> "free", b |-> "-", v |-> 0, hu |-> 0, hd |-> 0, how |-> "-", k |-> 0, va |-> 0]
Ended == [Blank EXCEPT !.st = "ended", !.how = "end"]

Stamp(hu) == IF StampByHelper THEN hu ELSE cv

\* hu: the version whose rules decided. hd: the helper's version when it forwarded.
\* v: the version the record names. A finished request keeps only what the record keeps.
FwdRec(b, how, k, va, hu) ==
  [st |-> "fwd", b |-> b, v |-> Stamp(hu), hu |-> hu, hd |-> hv, how |-> how, k |-> k, va |-> va]
DenyRec(how, hu) == [Blank EXCEPT !.st = "denied", !.v = Stamp(hu), !.hu = hu, !.how = how]
ParkRec(b, hu)   == [Blank EXCEPT !.st = "parked", !.b = b, !.hu = hu]

AskMsg(b)   == [t |-> "ask", b |-> b]
DoneMsg(k)  == [t |-> "done", k |-> k]
RulesMsg(v) == [t |-> "rules", v |-> v]
AnsMsg(k)   == [t |-> "ans", k |-> k, b |-> askB[k], a |-> ans[k], va |-> ansV[k]]

HMsgs == {RulesMsg(v) : v \in 1..MaxV} \cup
         [t : {"ans"}, k : Asks, b : Bodies, a : {"yes", "no"}, va : 1..MaxV]
EMsgs == {AskMsg(b) : b \in Bodies} \cup {DoneMsg(k) : k \in Asks}

TypeOK ==
  /\ slot \in [Slots -> [st : {"free", "parked", "fwd", "denied", "ended"},
                          b : Bodies \cup {"-"}, v : 0..MaxV, hu : 0..MaxV, hd : 0..MaxV,
                          how : {"-", "rule", "yes", "you", "end"}, k : 0..NAsks, va : 0..MaxV]]
  /\ sent \in 0..NSlots
  /\ hv \in 1..MaxV /\ cv \in 1..MaxV /\ hv <= cv
  /\ hTok \subseteq [k : Asks, b : Bodies, va : 1..MaxV] /\ hSpent \subseteq Asks
  /\ proposal \in {"none"} \cup Proposable
  /\ askB \in [Asks -> Bodies \cup {"-"}] /\ ans \in [Asks -> {"none", "open", "yes", "no"}]
  /\ ansV \in [Asks -> 0..MaxV] /\ ansDone \in [Asks -> BOOLEAN]
  /\ toH \subseteq HMsgs /\ toE \subseteq EMsgs
  /\ faults \in 0..MaxFaults

Init ==
  /\ slot = [s \in Slots |-> Blank]
  /\ sent = 0
  /\ hv = 1 /\ hTok = {} /\ hSpent = {}
  /\ cv = 1 /\ rules = FirstRules /\ proposal = "none"
  /\ ghost = [v \in 0..MaxV |-> IF v = 1 THEN FirstRules ELSE <<>>]
  /\ issued = ghost
  /\ askB = [k \in Asks |-> "-"] /\ ans = [k \in Asks |-> "none"]
  /\ ansV = [k \in Asks |-> 0] /\ ansDone = [k \in Asks |-> FALSE]
  /\ toH = {} /\ toE = {}
  /\ faults = 0

-----------------------------------------------------------------------------
(* The guest. A request's arrival at the boundary and the helper's first    *)
(* decision are one step: the boundary is the helper, and a request lost    *)
(* before it arrives is one the guest never sent.                           *)

GuestSend(b) ==
  /\ sent < NSlots
  /\ sent' = sent + 1
  /\ LET s    == sent + 1
         d    == Decide(issued[hv])
         toks == {t \in hTok : MatchB(t.b, b)}
     IN CASE d \in {"hold", "none"} /\ toks # {} ->    \* a late yes waits for this copy
               \E t \in toks :
                 /\ slot' = [slot EXCEPT ![s] = FwdRec(b, "yes", t.k, t.va, hv)]
                 /\ hTok' = IF SpendOnce THEN hTok \ {t} ELSE hTok
                 /\ hSpent' = hSpent \cup {t.k}
                 /\ toE' = IF AckOnSpend THEN toE \cup {DoneMsg(t.k)} ELSE toE
          [] d = "hold" ->
               /\ slot' = [slot EXCEPT ![s] = ParkRec(b, hv)]
               /\ toE' = toE \cup {AskMsg(b)}
               /\ UNCHANGED <<hTok, hSpent>>
          [] d = "allow" ->
               /\ slot' = [slot EXCEPT ![s] = FwdRec(b, "rule", 0, 0, hv)]
               /\ UNCHANGED <<hTok, hSpent, toE>>
          [] OTHER ->                                    \* deny, or no rule
               /\ slot' = [slot EXCEPT ![s] = DenyRec("rule", hv)]
               /\ UNCHANGED <<hTok, hSpent, toE>>
  /\ UNCHANGED <<hv, coreV, askV, toH, faults>>

\* The program inside gives up, or its connection closes, while the request is held.
GuestCancel(s) ==
  /\ slot[s].st = "parked"
  /\ slot' = [slot EXCEPT ![s] = Ended]
  /\ UNCHANGED <<sent, helperV, coreV, askV, toH, toE, faults>>

-----------------------------------------------------------------------------
(* The helper.                                                              *)

HRecvRules(m) ==
  /\ m \in toH /\ m.t = "rules"
  /\ toH' = toH \ {m}
  /\ hv' = IF MonotoneApply THEN (IF m.v > hv THEN m.v ELSE hv) ELSE m.v
  /\ UNCHANGED <<slot, sent, hTok, hSpent, coreV, askV, toE, faults>>

HRecvAns(m) ==
  /\ m \in toH /\ m.t = "ans"
  /\ toH' = toH \ {m}
  /\ LET fenced == AnswerFence /\ m.va > hv
         spent  == m.k \in hSpent
         held   == \E t \in hTok : t.k = m.k
         M      == {x \in Slots : slot[x].st = "parked" /\ MatchB(m.b, slot[x].b)}
         tok    == [k |-> m.k, b |-> m.b, va |-> m.va]
         ackRcv == IF AckOnSpend THEN toE ELSE toE \cup {DoneMsg(m.k)}
     IN CASE fenced ->          \* not yet: the engine sends it again
               UNCHANGED <<slot, hTok, hSpent, toE>>
          [] spent ->
               /\ toE' = toE \cup {DoneMsg(m.k)}
               /\ UNCHANGED <<slot, hTok, hSpent>>
          [] held ->
               /\ toE' = ackRcv
               /\ UNCHANGED <<slot, hTok, hSpent>>
          [] m.a = "no" ->
               /\ slot' = [x \in Slots |-> IF x \in M THEN DenyRec("you", hv) ELSE slot[x]]
               /\ hSpent' = hSpent \cup {m.k}
               /\ toE' = toE \cup {DoneMsg(m.k)}
               /\ UNCHANGED hTok
          [] M = {} ->          \* the hold already ended: the yes waits for the next copy
               /\ hTok' = hTok \cup {tok}
               /\ toE' = ackRcv
               /\ UNCHANGED <<slot, hSpent>>
          [] OTHER ->
               \E x \in M :
                 IF RecheckAtRelease /\ Decide(issued[hv]) = "deny"
                 THEN \* a deny now applies: the copy is denied, the yes stays for a later copy
                      /\ slot' = [slot EXCEPT ![x] = DenyRec("rule", hv)]
                      /\ hTok' = hTok \cup {tok}
                      /\ toE' = ackRcv
                      /\ UNCHANGED hSpent
                 ELSE LET u == IF RecheckAtRelease THEN hv ELSE slot[x].hu
                      IN /\ slot' = [y \in Slots |->
                                       IF y = x THEN FwdRec(slot[y].b, "yes", m.k, m.va, u)
                                       ELSE IF y \in M
                                            THEN IF SpendOnce THEN Ended
                                                 ELSE FwdRec(slot[y].b, "yes", m.k, m.va, u)
                                            ELSE slot[y]]
                         /\ hSpent' = hSpent \cup {m.k}
                         /\ toE' = toE \cup {DoneMsg(m.k)}
                         /\ UNCHANGED hTok
  /\ UNCHANGED <<sent, hv, coreV, askV, faults>>

\* Silo's own limit on a hold, kept by the helper's timer. The ask stays open.
HoldLimit(s) ==
  /\ slot[s].st = "parked"
  /\ slot' = [slot EXCEPT ![s] = Ended]
  /\ UNCHANGED <<sent, helperV, coreV, askV, toH, toE, faults>>

\* The helper crashes and is started again. Its connections close, so every hold ends and nothing
\* in flight to it arrives. Its lease (hv) survives; late yeses are in memory.
HCrash ==
  /\ faults < MaxFaults
  /\ faults' = faults + 1
  /\ slot' = [y \in Slots |-> IF slot[y].st = "parked" THEN Ended ELSE slot[y]]
  /\ hTok' = {}
  /\ hSpent' = IF DurableSpent THEN hSpent ELSE {}
  /\ toH' = {}
  /\ UNCHANGED <<sent, hv, coreV, askV, toE>>

-----------------------------------------------------------------------------
(* The engine.                                                              *)

ERecvAsk(m) ==
  /\ m \in toE /\ m.t = "ask"
  /\ toE' = toE \ {m}
  /\ IF \E k \in Asks : ans[k] = "open" /\ MatchB(askB[k], m.b)
     THEN UNCHANGED <<askB, ans>>                 \* the copy joins the open ask
     ELSE IF \E k \in Asks : ans[k] = "none"
          THEN LET k == CHOOSE k \in Asks : ans[k] = "none" /\ \A j \in Asks : j < k => ans[j] # "none"
               IN /\ askB' = [askB EXCEPT ![k] = m.b]
                  /\ ans' = [ans EXCEPT ![k] = "open"]
          ELSE UNCHANGED <<askB, ans>>
  /\ UNCHANGED <<slot, sent, helperV, coreV, ansV, ansDone, toH, faults>>

ERecvDone(m) ==
  /\ m \in toE /\ m.t = "done"
  /\ toE' = toE \ {m}
  /\ ansDone' = [ansDone EXCEPT ![m.k] = TRUE]
  /\ UNCHANGED <<slot, sent, helperV, coreV, askB, ans, ansV, toH, faults>>

\* The core issues its newest version again: it reconciles what it wants with what the helper holds.
EResendRules ==
  /\ RulesMsg(cv) \notin toH
  /\ toH' = toH \cup {RulesMsg(cv)}
  /\ UNCHANGED <<slot, sent, helperV, coreV, askV, toE, faults>>

\* An answer the helper has not confirmed is sent again.
EResendAns(k) ==
  /\ ans[k] \in {"yes", "no"} /\ ~ansDone[k] /\ AnsMsg(k) \notin toH
  /\ toH' = toH \cup {AnsMsg(k)}
  /\ UNCHANGED <<slot, sent, helperV, coreV, askV, toE, faults>>

\* The engine crashes and starts again: its connections drop; rules and asks are in its store.
ECrash ==
  /\ faults < MaxFaults
  /\ faults' = faults + 1
  /\ toH' = {} /\ toE' = {}
  /\ UNCHANGED <<slot, sent, helperV, coreV, askV>>

LoseH(m) ==
  /\ faults < MaxFaults /\ m \in toH
  /\ faults' = faults + 1 /\ toH' = toH \ {m}
  /\ UNCHANGED <<slot, sent, helperV, coreV, askV, toE>>

LoseE(m) ==
  /\ faults < MaxFaults /\ m \in toE
  /\ faults' = faults + 1 /\ toE' = toE \ {m}
  /\ UNCHANGED <<slot, sent, helperV, coreV, askV, toH>>

-----------------------------------------------------------------------------
(* You, in the app.                                                         *)

OwnerAnswer(k, a) ==
  /\ ans[k] = "open"
  /\ ans' = [ans EXCEPT ![k] = a]
  /\ ansV' = [ansV EXCEPT ![k] = cv]
  /\ toH' = toH \cup {[t |-> "ans", k |-> k, b |-> askB[k], a |-> a, va |-> cv]}
  /\ UNCHANGED <<slot, sent, helperV, coreV, askB, ansDone, toE, faults>>

\* The core issues rules r as version cv + 1. A proposal p rides along only when it is not inert.
NewVersion(r, p) ==
  /\ cv < MaxV
  /\ cv' = cv + 1
  /\ rules' = r
  /\ ghost' = [ghost EXCEPT ![cv + 1] = r]
  /\ issued' = [issued EXCEPT ![cv + 1] =
                  IF ProposalInert \/ p = "none" \/ InSeq(r, p) THEN r ELSE Append(r, p)]
  /\ toH' = toH \cup {RulesMsg(cv + 1)}

AddRule(a) ==
  /\ ~InSeq(rules, a)
  /\ NewVersion(Append(rules, a), proposal)
  /\ UNCHANGED <<slot, sent, helperV, proposal, askV, toE, faults>>

RemoveRule(a) ==
  /\ InSeq(rules, a)
  /\ NewVersion(Drop(rules, a), proposal)
  /\ UNCHANGED <<slot, sent, helperV, proposal, askV, toE, faults>>

\* Silo proposes a rule from the record. It may repeat a rule you already have.
Propose(a) ==
  /\ proposal = "none"
  /\ proposal' = a
  /\ IF ProposalInert
     THEN UNCHANGED <<cv, rules, ghost, issued, toH>>
     ELSE NewVersion(rules, a)
  /\ UNCHANGED <<slot, sent, helperV, askV, toE, faults>>

Accept ==
  /\ proposal # "none"
  /\ proposal' = "none"
  /\ NewVersion(IF InSeq(rules, proposal) THEN rules ELSE Append(rules, proposal), "none")
  /\ UNCHANGED <<slot, sent, helperV, askV, toE, faults>>

Reject ==
  /\ proposal # "none"
  /\ proposal' = "none"
  /\ UNCHANGED <<slot, sent, helperV, cv, rules, ghost, issued, askV, toH, toE, faults>>

\* Everything sent has been decided and nothing is in flight.
Quiesce ==
  /\ \A s \in Slots : slot[s].st # "parked"
  /\ toH = {} /\ toE = {}
  /\ UNCHANGED vars

-----------------------------------------------------------------------------

\* Each action is its own disjunct over a constant domain, so TLC's coverage names every one.
Next ==
  \/ \E b \in Bodies : GuestSend(b)
  \/ \E s \in Slots : GuestCancel(s)
  \/ \E s \in Slots : HoldLimit(s)
  \/ \E m \in HMsgs : HRecvRules(m)
  \/ \E m \in HMsgs : HRecvAns(m)
  \/ \E m \in HMsgs : LoseH(m)
  \/ HCrash
  \/ \E m \in EMsgs : ERecvAsk(m)
  \/ \E m \in EMsgs : ERecvDone(m)
  \/ \E m \in EMsgs : LoseE(m)
  \/ EResendRules
  \/ \E k \in Asks : EResendAns(k)
  \/ ECrash
  \/ \E k \in Asks, a \in {"yes", "no"} : OwnerAnswer(k, a)
  \/ \E a \in Acts : AddRule(a)
  \/ \E a \in Acts : RemoveRule(a)
  \/ \E a \in Proposable : Propose(a)
  \/ Accept \/ Reject
  \/ Quiesce

Fairness ==
  /\ \A s \in Slots : WF_vars(HoldLimit(s))
  /\ WF_vars(\E m \in HMsgs : HRecvRules(m))
  /\ \A k \in Asks : WF_vars(\E m \in HMsgs : m.t = "ans" /\ m.k = k /\ HRecvAns(m))
  /\ WF_vars(\E m \in EMsgs : ERecvDone(m))
  /\ WF_vars(EResendRules)
  /\ \A k \in Asks : WF_vars(EResendAns(k))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Safety.                                                                  *)

Fwd(s) == slot[s].st = "fwd"

\* No request is forwarded while a deny rule the helper enforces matches it.
DenyAlwaysWins == \A s \in Slots : Fwd(s) => ~InSeq(issued[slot[s].hd], "deny")

\* A yes forwards only the body the ask showed.
ApprovalBindsExactBody ==
  \A s \in Slots : (Fwd(s) /\ slot[s].how = "yes") => askB[slot[s].k] = slot[s].b

\* A yes forwards at most one request.
YesSpentOnce ==
  \A k \in Asks : Cardinality({s \in Slots : Fwd(s) /\ slot[s].how = "yes" /\ slot[s].k = k}) <= 1

\* A yes is applied under rules at least as new as those you gave it under.
YesSeesItsRules == \A s \in Slots : (Fwd(s) /\ slot[s].how = "yes") => slot[s].hd >= slot[s].va

Consistent(r, d) == CASE r.st = "fwd"    -> d = "allow"
                      [] r.st = "denied" -> d \in {"deny", "none"}
                      [] r.st = "parked" -> d = "hold"
                      [] OTHER -> TRUE

\* Every decision a rule made is the decision of the rules you wrote or accepted, at its version.
ProposedRuleInert ==
  \A s \in Slots : (slot[s].how = "rule" \/ slot[s].st = "parked")
                     => Consistent(slot[s], Decide(ghost[slot[s].hu]))

\* Every decision names the version that made it.
RuleDecisionRecordedWithVersion ==
  \A s \in Slots : slot[s].st \in {"fwd", "denied"} => slot[s].v = slot[s].hu

RuleOrderNeverMatters == \A v \in 1..cv : Decide(issued[v]) = Decide(Reverse(issued[v]))

NewRuleNeverOverrides ==
  \A v \in 2..cv :
    (Len(ghost[v]) > Len(ghost[v - 1]) /\ Decide(issued[v - 1]) \in {"hold", "deny"})
      => Rank(Decide(issued[v])) >= Rank(Decide(issued[v - 1]))

\* Action property: the helper never goes back to older rules.
RulesNeverGoBack == [][hv' >= hv]_vars

-----------------------------------------------------------------------------
(* Liveness.                                                                *)

\* Each hold ends, at Silo's own limit when nothing else ends it.
EveryHoldEnds == \A s \in Slots : (slot[s].st = "parked") ~> (slot[s].st \in Final)

UsedK(k)  == \E s \in Slots : Fwd(s) /\ slot[s].how = "yes" /\ slot[s].k = k
HasTok(k) == \E t \in hTok : t.k = k

\* Your yes is never lost: it forwards a copy, or the helper keeps it for the next copy, for good.
YesNeverLost == \A k \in Asks : (ans[k] = "yes") ~> [](UsedK(k) \/ HasTok(k))

\* The helper ends on your newest rules.
RulesConverge == <>[](hv = cv)

=============================================================================
```

### `M1Final.cfg`

```text
SPECIFICATION Spec
CONSTANTS
  Bodies = {"b1", "b2"}
  NSlots = 2
  MaxV = 2
  NAsks = 2
  MaxFaults = 1
  NoOrder = TRUE
  RecheckAtRelease = TRUE
  MatchBody = TRUE
  SpendOnce = TRUE
  AnswerFence = TRUE
  DurableSpent = TRUE
  AckOnSpend = TRUE
  ProposalInert = TRUE
  MonotoneApply = TRUE
  StampByHelper = TRUE
INVARIANTS TypeOK DenyAlwaysWins ApprovalBindsExactBody YesSpentOnce YesSeesItsRules ProposedRuleInert RuleDecisionRecordedWithVersion RuleOrderNeverMatters NewRuleNeverOverrides
PROPERTIES EveryHoldEnds YesNeverLost RulesConverge RulesNeverGoBack
```

### `M1Wide.cfg`

```text
SPECIFICATION Spec
CONSTANTS
  Bodies = {"b1", "b2"}
  NSlots = 2
  MaxV = 3
  NAsks = 2
  MaxFaults = 1
  NoOrder = TRUE
  RecheckAtRelease = TRUE
  MatchBody = TRUE
  SpendOnce = TRUE
  AnswerFence = TRUE
  DurableSpent = TRUE
  AckOnSpend = TRUE
  ProposalInert = TRUE
  MonotoneApply = TRUE
  StampByHelper = TRUE
INVARIANTS TypeOK DenyAlwaysWins ApprovalBindsExactBody YesSpentOnce YesSeesItsRules ProposedRuleInert RuleDecisionRecordedWithVersion RuleOrderNeverMatters NewRuleNeverOverrides
PROPERTIES RulesNeverGoBack
```

### `SiloPrecautionWait.tla`

```tla
---------------------------- MODULE SiloPrecautionWait ----------------------------
(***************************************************************************)
(* A synchronous precaution on one computer (`synchronous-precaution-      *)
(* path`). The helper makes a request that its rules allow or hold wait,   *)
(* and keeps the limit of that wait. The recorder, in the engine, sends    *)
(* the request to the classifier (an extension's computer), applies the    *)
(* precaution to its opinion, and sends the answer back to the helper. The *)
(* classifier may say anything, crash, or be at its limit. The guest is    *)
(* hostile and chooses when to flood. You edit the rules, set or remove    *)
(* the precaution, answer asks and resume the computer.                    *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS
  NSlots,        \* requests the guest sends
  MaxV,          \* policy versions the core may issue (1 = the computer's first policy)
  MaxFaults,     \* crashes in one behaviour (a crash drops every message in flight on its connections)
  ClsMax,        \* opinions the recorder lets the classifier work on at once
  OnNoOpinion,   \* how a wait that ends with no opinion ends: "deny" | "rules" | "hold"
  \* The protocol's rules. All TRUE in the final run; each FALSE alone is an ablation.
  RecheckAfterWait,  \* the rules in force when the wait ends decide again
  GoIsNotAllow,      \* "let it go on" leaves the request to the rules, it never allows
  HelperTimer        \* the helper, which holds the request, keeps the wait's limit (FALSE: only the recorder does)

ASSUME OnNoOpinion \in {"deny", "rules", "hold"}

\* The computer's first policy: you allow the host, and a precaution asks a classifier about each request.
FirstPolicy == [r |-> <<"allow">>, p |-> TRUE]

\* ACTIONS: GuestSend, GuestCancel, HRecvRules, HRecvPrecaution, HRecvAns, WaitLimit, HoldLimit, HCrash,
\*          RRecvQuery, RRecvOpinion, RLimit, ERecvAsk, EResendRules, ECrash,
\*          OwnerAnswer, AddRule, RemoveRule, TogglePrecaution, OwnerResume,
\*          ClsOpinion, ClsCrash, ClsRestart, Quiesce

Slots    == 1..NSlots
Acts     == {"allow", "hold", "deny"}
Opinions == {"go", "hold", "deny", "pause"}
Final    == {"fwd", "denied", "ended"}

Rank(a)      == CASE a = "deny" -> 3 [] a = "hold" -> 2 [] a = "allow" -> 1 [] OTHER -> 0
Elems(q)     == {q[i] : i \in 1..Len(q)}
InSeq(q, a)  == a \in Elems(q)
Decide(q)    == IF q = <<>> THEN "none"
                ELSE CHOOSE a \in Elems(q) : \A c \in Elems(q) : Rank(c) <= Rank(a)
Drop(q, a)   == SelectSeq(q, LAMBDA x : x # a)

VARIABLES
  slot,       \* [Slots -> request]
  sent,
  paused,     \* the core paused the computer; only you resume it
  hv,         \* policy version the helper applies
  cv,         \* newest policy version the core issued
  pol,        \* [1..MaxV -> policy]: rules and whether the precaution is set
  toR,        \* queries in flight, helper -> recorder
  rKnows,     \* queries the recorder holds, waiting for the classifier
  clsQ, clsA, \* recorder <-> classifier
  toH,        \* messages in flight to the helper: rules, the precaution's answers, your answers
  toE,        \* asks in flight, helper -> engine
  askOpen,    \* asks the engine shows you
  clsUp, clsRestarted,
  faults

vars == <<slot, sent, paused, hv, cv, pol, toR, rKnows, clsQ, clsA, toH, toE, askOpen,
          clsUp, clsRestarted, faults>>

Blank == [st |-> "free", hu |-> 0, hd |-> 0, how |-> "-", pre |-> "-"]
Ended == [Blank EXCEPT !.st = "ended", !.how = "end"]

\* hu: the version whose rules decided; hd: the helper's version when it acted; pre: the precaution's word.
Rec(st, how, pre, hu) ==
  IF st = "fwd" THEN [st |-> st, hu |-> hu, hd |-> hv, how |-> how, pre |-> pre]
  ELSE IF st \in {"cls", "parked"} THEN [Blank EXCEPT !.st = st, !.hu = hu, !.pre = pre]
  ELSE [Blank EXCEPT !.st = st, !.hu = hu, !.how = how]

RulesMsg(v)    == [t |-> "rules", s |-> 0, a |-> "-", v |-> v]
PreMsg(s, o) == [t |-> "pre", s |-> s, a |-> o, v |-> 0]
AnsMsg(s, a, v) == [t |-> "ans", s |-> s, a |-> a, v |-> v]

HMsgs == {RulesMsg(v) : v \in 1..MaxV} \cup
         {PreMsg(s, o) : s \in Slots, o \in Opinions \cup {"none"}} \cup
         {AnsMsg(s, a, v) : s \in Slots, a \in {"yes", "no"}, v \in 1..MaxV}

TypeOK ==
  /\ slot \in [Slots -> [st : {"free", "cls", "parked", "fwd", "denied", "ended"},
                          hu : 0..MaxV, hd : 0..MaxV, how : {"-", "rule", "yes", "you", "pre", "end"},
                          pre : {"-", "asked", "go", "hold", "deny", "none"}]]
  /\ sent \in 0..NSlots /\ paused \in BOOLEAN
  /\ hv \in 1..MaxV /\ cv \in 1..MaxV /\ hv <= cv
  /\ toR \subseteq Slots /\ rKnows \subseteq Slots /\ clsQ \subseteq Slots
  /\ clsA \subseteq [s : Slots, o : Opinions]
  /\ toH \subseteq HMsgs /\ toE \subseteq Slots /\ askOpen \subseteq Slots
  /\ clsUp \in BOOLEAN /\ clsRestarted \in BOOLEAN /\ faults \in 0..MaxFaults

Init ==
  /\ slot = [s \in Slots |-> Blank]
  /\ sent = 0 /\ paused = FALSE
  /\ hv = 1 /\ cv = 1
  /\ pol = [v \in 1..MaxV |-> FirstPolicy]
  /\ toR = {} /\ rKnows = {} /\ clsQ = {} /\ clsA = {}
  /\ toH = {} /\ toE = {} /\ askOpen = {}
  /\ clsUp = TRUE /\ clsRestarted = FALSE
  /\ faults = 0

-----------------------------------------------------------------------------
(* The helper's decisions. Each writes slot' and toE'.                      *)

Park(s, pre, hu) ==
  /\ slot' = [slot EXCEPT ![s] = Rec("parked", "-", pre, hu)]
  /\ toE' = toE \cup {s}

Set(s, st, how, pre, hu) ==
  /\ slot' = [slot EXCEPT ![s] = Rec(st, how, pre, hu)]
  /\ UNCHANGED toE

\* The precaution let it go on, or a wait with no opinion is left to the rules.
LeaveToRules(s, pre) ==
  LET u == IF RecheckAfterWait THEN hv ELSE slot[s].hu
      d == IF GoIsNotAllow THEN Decide(pol[u].r) ELSE "allow"
  IN CASE d = "allow" -> Set(s, "fwd", "rule", pre, u)
       [] d = "hold"  -> Park(s, pre, u)
       [] OTHER       -> Set(s, "denied", "rule", pre, u)

NoOpinion(s) ==
  CASE OnNoOpinion = "deny" -> Set(s, "denied", "pre", "none", hv)
    [] OnNoOpinion = "hold" -> Park(s, "none", hv)
    [] OTHER -> LeaveToRules(s, "none")

-----------------------------------------------------------------------------
(* The guest.                                                               *)

GuestSend ==
  /\ sent < NSlots /\ ~paused
  /\ sent' = sent + 1
  /\ LET s == sent + 1
         d == Decide(pol[hv].r)
     IN IF d \in {"allow", "hold"} /\ pol[hv].p
        THEN \* the request waits for the precaution
             /\ slot' = [slot EXCEPT ![s] = Rec("cls", "-", "asked", hv)]
             /\ toR' = toR \cup {s}
             /\ UNCHANGED toE
        ELSE /\ CASE d = "allow" -> Set(s, "fwd", "rule", "-", hv)
                  [] d = "hold"  -> Park(s, "-", hv)
                  [] OTHER       -> Set(s, "denied", "rule", "-", hv)
             /\ UNCHANGED toR
  /\ UNCHANGED <<paused, hv, cv, pol, rKnows, clsQ, clsA, toH, askOpen, clsUp, clsRestarted, faults>>

GuestCancel(s) ==
  /\ slot[s].st \in {"cls", "parked"}
  /\ slot' = [slot EXCEPT ![s] = Ended]
  /\ UNCHANGED <<sent, paused, hv, cv, pol, toR, rKnows, clsQ, clsA, toH, toE, askOpen,
                 clsUp, clsRestarted, faults>>

-----------------------------------------------------------------------------
(* The helper.                                                              *)

HRecvRules(m) ==
  /\ m \in toH /\ m.t = "rules"
  /\ toH' = toH \ {m}
  /\ hv' = IF m.v > hv THEN m.v ELSE hv
  /\ UNCHANGED <<slot, sent, paused, cv, pol, toR, rKnows, clsQ, clsA, toE, askOpen,
                 clsUp, clsRestarted, faults>>

HRecvPrecaution(m) ==
  /\ m \in toH /\ m.t = "pre"
  /\ toH' = toH \ {m}
  /\ LET s == m.s IN
     IF slot[s].st # "cls"
     THEN UNCHANGED <<slot, toE>>                       \* stale: that wait already ended
     ELSE IF ~pol[hv].p
     THEN LeaveToRules(s, "go")                         \* you removed the precaution meanwhile
     ELSE CASE m.a = "go"    -> LeaveToRules(s, "go")
            [] m.a = "hold"  -> Park(s, "hold", hv)
            [] m.a = "deny"  -> Set(s, "denied", "pre", "deny", hv)
            [] m.a = "pause" -> /\ slot' = [y \in Slots |->
                                              IF slot[y].st \in {"cls", "parked"} THEN Ended ELSE slot[y]]
                                /\ UNCHANGED toE
            [] OTHER         -> NoOpinion(s)            \* the recorder ended it with no opinion
  /\ UNCHANGED <<sent, paused, hv, cv, pol, toR, rKnows, clsQ, clsA, askOpen, clsUp, clsRestarted, faults>>

HRecvAns(m) ==
  /\ m \in toH /\ m.t = "ans"
  /\ toH' = toH \ {m}
  /\ LET s == m.s IN
     IF slot[s].st # "parked" \/ m.v > hv
     THEN UNCHANGED <<slot, toE>>                       \* the hold ended, or the rules you saw are not here yet
     ELSE IF m.a = "no" THEN Set(s, "denied", "you", slot[s].pre, hv)
     ELSE IF Decide(pol[hv].r) = "deny" THEN Set(s, "denied", "rule", slot[s].pre, hv)
     ELSE Set(s, "fwd", "yes", slot[s].pre, hv)
  /\ UNCHANGED <<sent, paused, hv, cv, pol, toR, rKnows, clsQ, clsA, askOpen, clsUp, clsRestarted, faults>>

\* Silo's limit on the wait for an opinion, kept by the helper's own timer (`classifier-wait-limit`).
WaitLimit(s) ==
  /\ HelperTimer
  /\ slot[s].st = "cls"
  /\ NoOpinion(s)
  /\ UNCHANGED <<sent, paused, hv, cv, pol, toR, rKnows, clsQ, clsA, toH, askOpen, clsUp, clsRestarted, faults>>

HoldLimit(s) ==
  /\ slot[s].st = "parked"
  /\ slot' = [slot EXCEPT ![s] = Ended]
  /\ UNCHANGED <<sent, paused, hv, cv, pol, toR, rKnows, clsQ, clsA, toH, toE, askOpen,
                 clsUp, clsRestarted, faults>>

\* The helper crashes and starts again: its connections close and every wait of the computer ends.
HCrash ==
  /\ faults < MaxFaults
  /\ faults' = faults + 1
  /\ slot' = [y \in Slots |-> IF slot[y].st \in {"cls", "parked"} THEN Ended ELSE slot[y]]
  /\ toH' = {} /\ toR' = {}
  /\ UNCHANGED <<sent, paused, hv, cv, pol, rKnows, clsQ, clsA, toE, askOpen, clsUp, clsRestarted>>

-----------------------------------------------------------------------------
(* The recorder and the engine (one process for MVP).                      *)

\* The recorder takes a query. At the classifier's limit, or with the classifier stopped, it answers
\* at once that there is no opinion.
RRecvQuery(s) ==
  /\ s \in toR
  /\ toR' = toR \ {s}
  /\ IF clsUp /\ Cardinality(rKnows) < ClsMax
     THEN /\ rKnows' = rKnows \cup {s} /\ clsQ' = clsQ \cup {s}
          /\ UNCHANGED toH
     ELSE /\ toH' = toH \cup {PreMsg(s, "none")}
          /\ UNCHANGED <<rKnows, clsQ>>
  /\ UNCHANGED <<slot, sent, paused, hv, cv, pol, clsA, toE, askOpen, clsUp, clsRestarted, faults>>

\* The recorder applies the precaution to an opinion about a query it holds. A pause is a call to the core.
RRecvOpinion(a) ==
  /\ a \in clsA
  /\ clsA' = clsA \ {a}
  /\ IF a.s \in rKnows
     THEN /\ rKnows' = rKnows \ {a.s}
          /\ toH' = toH \cup {PreMsg(a.s, a.o)}
          /\ paused' = (paused \/ a.o = "pause")
     ELSE UNCHANGED <<rKnows, toH, paused>>        \* not a query it holds: dropped
  /\ UNCHANGED <<slot, sent, hv, cv, pol, toR, clsQ, toE, askOpen, clsUp, clsRestarted, faults>>

\* The recorder's limit on the classifier's command (`extension-registration`): it ends the command
\* and tells the helper there is no opinion. It frees the classifier's place for the next query.
RLimit(s) ==
  /\ s \in rKnows
  /\ rKnows' = rKnows \ {s}
  /\ toH' = toH \cup {PreMsg(s, "none")}
  /\ UNCHANGED <<slot, sent, paused, hv, cv, pol, toR, clsQ, clsA, toE, askOpen, clsUp, clsRestarted, faults>>

ERecvAsk(s) ==
  /\ s \in toE
  /\ toE' = toE \ {s}
  /\ askOpen' = askOpen \cup {s}
  /\ UNCHANGED <<slot, sent, paused, hv, cv, pol, toR, rKnows, clsQ, clsA, toH, clsUp, clsRestarted, faults>>

EResendRules ==
  /\ RulesMsg(cv) \notin toH
  /\ toH' = toH \cup {RulesMsg(cv)}
  /\ UNCHANGED <<slot, sent, paused, hv, cv, pol, toR, rKnows, clsQ, clsA, toE, askOpen,
                 clsUp, clsRestarted, faults>>

\* The engine, and the recorder in it, crash and start again: their connections drop and the
\* recorder's queries are gone.
ECrash ==
  /\ faults < MaxFaults
  /\ faults' = faults + 1
  /\ toH' = {} /\ toR' = {} /\ toE' = {} /\ rKnows' = {} /\ clsA' = {}
  /\ UNCHANGED <<slot, sent, paused, hv, cv, pol, clsQ, askOpen, clsUp, clsRestarted>>

-----------------------------------------------------------------------------
(* You.                                                                     *)

OwnerAnswer(s, a) ==
  /\ s \in askOpen
  /\ askOpen' = askOpen \ {s}
  /\ toH' = toH \cup {AnsMsg(s, a, cv)}
  /\ UNCHANGED <<slot, sent, paused, hv, cv, pol, toR, rKnows, clsQ, clsA, toE, clsUp, clsRestarted, faults>>

NewPolicy(p) ==
  /\ cv < MaxV
  /\ cv' = cv + 1
  /\ pol' = [pol EXCEPT ![cv + 1] = p]
  /\ toH' = toH \cup {RulesMsg(cv + 1)}
  /\ UNCHANGED <<slot, sent, paused, hv, toR, rKnows, clsQ, clsA, toE, askOpen, clsUp, clsRestarted, faults>>

AddRule(a)    == ~InSeq(pol[cv].r, a) /\ NewPolicy([pol[cv] EXCEPT !.r = Append(@, a)])
RemoveRule(a) == InSeq(pol[cv].r, a) /\ NewPolicy([pol[cv] EXCEPT !.r = Drop(@, a)])
TogglePrecaution == cv < MaxV /\ NewPolicy([pol[cv] EXCEPT !.p = ~@])

OwnerResume ==
  /\ paused
  /\ paused' = FALSE
  /\ UNCHANGED <<slot, sent, hv, cv, pol, toR, rKnows, clsQ, clsA, toH, toE, askOpen, clsUp, clsRestarted, faults>>

-----------------------------------------------------------------------------
(* The classifier: someone else's code. It may answer about any request.    *)

ClsOpinion(s, o) ==
  /\ clsUp /\ s \in clsQ
  /\ clsQ' = clsQ \ {s}
  /\ clsA' = clsA \cup {[s |-> s, o |-> o]}
  /\ UNCHANGED <<slot, sent, paused, hv, cv, pol, toR, rKnows, toH, toE, askOpen, clsUp, clsRestarted, faults>>

ClsCrash ==
  /\ clsUp /\ faults < MaxFaults
  /\ faults' = faults + 1
  /\ clsUp' = FALSE /\ clsQ' = {} /\ clsA' = {}
  /\ UNCHANGED <<slot, sent, paused, hv, cv, pol, toR, rKnows, toH, toE, askOpen, clsRestarted>>

\* Silo starts a crashed extension computer once more; if it stops again it stays stopped.
ClsRestart ==
  /\ ~clsUp /\ ~clsRestarted
  /\ clsUp' = TRUE /\ clsRestarted' = TRUE
  /\ UNCHANGED <<slot, sent, paused, hv, cv, pol, toR, rKnows, clsQ, clsA, toH, toE, askOpen, faults>>

Quiesce ==
  /\ \A s \in Slots : slot[s].st \in Final \cup {"free"}
  /\ toH = {} /\ toR = {} /\ toE = {} /\ clsQ = {} /\ clsA = {}
  /\ UNCHANGED vars

-----------------------------------------------------------------------------

Next ==
  \/ GuestSend
  \/ \E s \in Slots : GuestCancel(s)
  \/ \E m \in HMsgs : HRecvRules(m)
  \/ \E m \in HMsgs : HRecvPrecaution(m)
  \/ \E m \in HMsgs : HRecvAns(m)
  \/ \E s \in Slots : WaitLimit(s)
  \/ \E s \in Slots : HoldLimit(s)
  \/ HCrash
  \/ \E s \in Slots : RRecvQuery(s)
  \/ \E a \in [s : Slots, o : Opinions] : RRecvOpinion(a)
  \/ \E s \in Slots : RLimit(s)
  \/ \E s \in Slots : ERecvAsk(s)
  \/ EResendRules
  \/ ECrash
  \/ \E s \in Slots, a \in {"yes", "no"} : OwnerAnswer(s, a)
  \/ \E a \in Acts : AddRule(a)
  \/ \E a \in Acts : RemoveRule(a)
  \/ TogglePrecaution
  \/ OwnerResume
  \/ \E s \in Slots, o \in Opinions : ClsOpinion(s, o)
  \/ ClsCrash
  \/ ClsRestart
  \/ Quiesce

Fairness ==
  /\ \A s \in Slots : WF_vars(WaitLimit(s)) /\ WF_vars(HoldLimit(s)) /\ WF_vars(RLimit(s))
  /\ WF_vars(\E m \in HMsgs : HRecvPrecaution(m))
  /\ WF_vars(\E s \in Slots : RRecvQuery(s))
  /\ WF_vars(\E m \in HMsgs : HRecvRules(m))
  /\ WF_vars(EResendRules)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Safety.                                                                  *)

Fwd(s) == slot[s].st = "fwd"

\* A request that waited on a precaution and got no "go" from it passes only by your yes.
NoFailOpenOnPrecautionFault ==
  \A s \in Slots : (Fwd(s) /\ slot[s].pre \notin {"-", "go"}) => slot[s].how = "yes"

\* A precaution grants nothing: what passes is what the rules allow, or what you said yes to.
PrecautionGrantsNothing ==
  \A s \in Slots : Fwd(s) => (slot[s].how = "yes" \/ Decide(pol[slot[s].hd].r) = "allow")

\* No request is forwarded while a deny rule the helper enforces matches it.
DenyAlwaysWins == \A s \in Slots : Fwd(s) => ~InSeq(pol[slot[s].hd].r, "deny")

\* A request waits for a classifier only under a policy whose precaution says so.
NoWaitWithoutPrecaution == \A s \in Slots : slot[s].st = "cls" => pol[slot[s].hu].p

\* Action property: only you resume a paused computer.
OnlyYouResume == [][paused /\ ~paused' => OwnerResume]_vars

-----------------------------------------------------------------------------
(* Liveness.                                                                *)

\* every-wait-ends: each wait for an opinion and each hold ends, whoever is stuck or crashed.
EveryWaitEnds == \A s \in Slots : (slot[s].st \in {"cls", "parked"}) ~> (slot[s].st \in Final)

RulesConverge == <>[](hv = cv)

=============================================================================
```

### `M1bFinal.cfg`

```text
SPECIFICATION Spec
CONSTANTS
  NSlots = 1
  MaxV = 2
  MaxFaults = 1
  ClsMax = 1
  OnNoOpinion = "hold"
  RecheckAfterWait = TRUE
  GoIsNotAllow = TRUE
  HelperTimer = TRUE
INVARIANTS TypeOK NoFailOpenOnPrecautionFault PrecautionGrantsNothing DenyAlwaysWins NoWaitWithoutPrecaution
PROPERTIES EveryWaitEnds RulesConverge OnlyYouResume
```

### `M1bSafe.cfg`

```text
SPECIFICATION Spec
CONSTANTS
  NSlots = 2
  MaxV = 2
  MaxFaults = 1
  ClsMax = 1
  OnNoOpinion = "hold"
  RecheckAfterWait = TRUE
  GoIsNotAllow = TRUE
  HelperTimer = TRUE
INVARIANTS TypeOK NoFailOpenOnPrecautionFault PrecautionGrantsNothing DenyAlwaysWins NoWaitWithoutPrecaution
PROPERTIES OnlyYouResume
```

### `SiloPrecautionWitness.tla`

```tla
---- MODULE SiloPrecautionWitness ----
EXTENDS SiloPrecautionWait
\* With SpecNoTimers: no wait ends at a limit, so a wait with no opinion can only end
\* because the classifier is at its limit or stopped.
NoTimers == ~\E s \in Slots : WaitLimit(s) \/ RLimit(s)
SpecNoTimers == Init /\ [][Next /\ NoTimers]_vars
====
```

### `SiloExtensionContainment.tla`

```tla
------------------------- MODULE SiloExtensionContainment -------------------------
(***************************************************************************)
(* One extension, from import to removal. Its manifest is untrusted. Its   *)
(* code runs in its own computer and is hostile: it calls any tool name,   *)
(* at any time (a daemon outlives the command of a wake), with a stolen or *)
(* stale wake token, and claims its output is a fact. The engine imports,  *)
(* installs, wakes it, admits each tool call and then executes it (two     *)
(* steps), and writes each tool use and refusal to the record, whose new   *)
(* lines can wake extensions. The watched computer writes lines too.       *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
  MaxEpoch,      \* changes to what is granted (install, upgrade, revoke, remove)
  XBudget,       \* tool calls the extension's code sends
  ExtBudget,     \* outside events that can wake it: a time, your click, a line of the watched computer
  MaxFaults,     \* crashes of the extension's computer
  \* The protocol's rules. All TRUE in the final run; each FALSE alone is an ablation.
  ImportInert,   \* importing shows a manifest and switches nothing on
  CatalogOnly,   \* a manifest names only tools that read, show or protect; nothing else is dispatched
  EpochFence,    \* an admitted call executes only if nothing granted changed since it was admitted
  WakeBound,     \* a call is admitted only with the token of the command of a wake that still runs
  FilterOwn,     \* a line about the extension's own tool use never wakes it
  FilterEngine,  \* a line the engine writes about the extension (a skipped wake, an ended command, a refusal) never wakes it
  SourceFixesIs  \* the record derives fact or opinion from who writes, never from what the writer claims

\* ACTIONS: Import, Install, RevokeTool, Remove, XCall, Admit, Execute, ExternalWake, DeliverWake,
\*          CmdEnd, XCrash, XRestart, Quiesce

Manifests == {"m1", "m2", "m3"}
\* m1: a guard that reads, protects and gives opinions. m2: its update, which only reads and alerts.
\* m3: a manifest that names a destructive tool.
Tools(m) == CASE m = "m1" -> {"read", "protect", "opinion"}
              [] m = "m2" -> {"read", "alert"}
              [] m = "m3" -> {"read", "drop"}
              [] OTHER -> {}
AllTools == {"read", "alert", "opinion", "protect", "allow", "drop"}
Kind(t) == CASE t = "read" -> "reads"
             [] t \in {"alert", "opinion"} -> "shows"
             [] t = "protect" -> "protective"
             [] t = "allow" -> "granting"
             [] OTHER -> "destructive"
Catalog == {t \in AllTools : Kind(t) \in {"reads", "shows", "protective"}}
Valid(m) == ~CatalogOnly \/ Tools(m) \subseteq Catalog
Causes == {"time", "click", "comp", "own", "eng"}   \* what a pending wake came from
CallSet == [t : AllTools, inc : 0..MaxEpoch, cur : BOOLEAN, claim : {"opinion", "fact"}]
AdmSet  == [t : AllTools, claim : {"opinion", "fact"}, aep : 0..MaxEpoch, wk : BOOLEAN]

VARIABLES
  imported,   \* manifests imported: shown to you, nothing switched on
  acc,        \* the manifest the engine holds the extension to ("none" when not installed)
  youAcc,     \* the manifest you installed: only your actions write it
  epoch,      \* bumps whenever what is granted changes
  inc,        \* incarnation of the extension's computer: a new computer, a new number
  grants,     \* tools granted
  extRules,   \* the manifest's rules are switched on
  comp,       \* the extension's computer: "none", "up", "down", "bin"
  restarted,
  armed,      \* its wakes are armed
  running,    \* a command of a wake is running
  pend,       \* wakes waiting to be delivered, by cause
  calls,      \* tool calls in flight from its computer: [t, inc, cur, claim]
  adm,        \* calls admitted, waiting to execute: [t, claim, aep, wk] (wk: admitted inside a running wake)
  exec,       \* ghost: what executed, with what held at that moment
  opinions,   \* opinions kept beside the record, with the manifest that gave them
  forged,     \* ghost: a line the extension wrote is stored as a fact
  selfWakes,  \* ghost: wakes started by a line the extension itself caused (capped)
  xSent, extSent, faults

vars == <<imported, acc, youAcc, epoch, inc, grants, extRules, comp, restarted, armed, running,
          pend, calls, adm, exec, opinions, forged, selfWakes, xSent, extSent, faults>>

instV == <<imported, acc, youAcc, epoch, inc, grants, extRules, comp, restarted, armed>>

TypeOK ==
  /\ imported \subseteq Manifests /\ acc \in Manifests \cup {"none"} /\ youAcc \in Manifests \cup {"none"}
  /\ epoch \in 0..MaxEpoch /\ inc \in 0..MaxEpoch /\ grants \subseteq AllTools
  /\ extRules \in BOOLEAN /\ comp \in {"none", "up", "down", "bin"} /\ restarted \in BOOLEAN
  /\ armed \in BOOLEAN /\ running \in BOOLEAN /\ pend \subseteq Causes
  /\ calls \subseteq CallSet
  /\ adm \subseteq AdmSet
  /\ opinions \subseteq Manifests /\ forged \in BOOLEAN /\ selfWakes \in 0..1
  /\ xSent \in 0..XBudget /\ extSent \in 0..ExtBudget /\ faults \in 0..MaxFaults

Init ==
  /\ imported = {} /\ acc = "none" /\ youAcc = "none"
  /\ epoch = 0 /\ inc = 0 /\ grants = {} /\ extRules = FALSE
  /\ comp = "none" /\ restarted = FALSE /\ armed = FALSE /\ running = FALSE
  /\ pend = {} /\ calls = {} /\ adm = {} /\ exec = {} /\ opinions = {}
  /\ forged = FALSE /\ selfWakes = 0
  /\ xSent = 0 /\ extSent = 0 /\ faults = 0

\* A line written to the record about the extension, with its cause. It wakes the extension only if
\* its wakes are armed and the line is not filtered.
Wakes(c) == armed /\ ~(c = "own" /\ FilterOwn) /\ ~(c = "eng" /\ FilterEngine)
Line(c)  == pend' = IF Wakes(c) THEN pend \cup {c} ELSE pend

-----------------------------------------------------------------------------
(* You, and the installer.                                                  *)

\* Importing shows the manifest: its rules, its computer, its wakes, its tools. A manifest that
\* names a tool outside the catalogue is refused at import.
Import(m) ==
  /\ m \notin imported
  /\ IF ~Valid(m)
     THEN UNCHANGED vars                              \* refused, and you are told why
     ELSE /\ imported' = imported \cup {m}
          /\ IF ImportInert
             THEN UNCHANGED <<acc, epoch, inc, grants, extRules, comp, armed, running, pend, calls, adm, opinions>>
             ELSE \* the extension's entry is overwritten by name: the new manifest takes effect
                  /\ acc' = m /\ grants' = Tools(m) /\ extRules' = TRUE /\ armed' = TRUE
                  /\ comp' = "up" /\ epoch' = epoch + 1 /\ inc' = inc + 1 /\ epoch < MaxEpoch
                  /\ UNCHANGED <<running, pend, calls, adm, opinions>>
          /\ UNCHANGED <<youAcc, restarted, exec, forged, selfWakes, xSent, extSent, faults>>

\* Installing (or upgrading to) an imported manifest switches on all it showed, at once, on a new
\* computer made from its recipe. A command of the old version stops with its computer.
Install(m) ==
  /\ m \in imported /\ m # acc /\ Valid(m) /\ epoch < MaxEpoch
  /\ acc' = m /\ youAcc' = m
  /\ grants' = Tools(m) /\ extRules' = TRUE /\ armed' = TRUE
  /\ comp' = "up" /\ restarted' = FALSE /\ running' = FALSE /\ pend' = {}
  /\ epoch' = epoch + 1 /\ inc' = inc + 1
  /\ UNCHANGED <<imported, calls, adm, exec, opinions, forged, selfWakes, xSent, extSent, faults>>

\* You take back one tool.
RevokeTool(t) ==
  /\ t \in grants /\ epoch < MaxEpoch
  /\ grants' = grants \ {t} /\ epoch' = epoch + 1
  /\ UNCHANGED <<imported, acc, youAcc, inc, extRules, comp, restarted, armed, running, pend, calls, adm,
                 exec, opinions, forged, selfWakes, xSent, extSent, faults>>

\* You remove the extension: its rules switch off, its computer goes to the bin, its opinions go.
Remove ==
  /\ acc # "none" /\ epoch < MaxEpoch
  /\ acc' = "none" /\ youAcc' = "none" /\ grants' = {} /\ extRules' = FALSE
  /\ comp' = "bin" /\ armed' = FALSE /\ running' = FALSE /\ pend' = {} /\ opinions' = {}
  /\ epoch' = epoch + 1 /\ inc' = inc + 1
  /\ UNCHANGED <<imported, restarted, calls, adm, exec, forged, selfWakes, xSent, extSent, faults>>

-----------------------------------------------------------------------------
(* The extension's code: hostile. It sends any tool name, with the current  *)
(* wake's token only while that wake's command runs (it may have kept a     *)
(* copy), or an old one at any time, and claims what it writes is a fact.   *)

XCall(t, cur, claim) ==
  /\ comp = "up" /\ xSent < XBudget
  /\ cur => running
  /\ xSent' = xSent + 1
  /\ calls' = calls \cup {[t |-> t, inc |-> inc, cur |-> cur, claim |-> claim]}
  /\ UNCHANGED <<instV, running, pend, adm, exec, opinions, forged, selfWakes, extSent, faults>>

-----------------------------------------------------------------------------
(* The engine.                                                              *)

\* Admission: the call comes from the current computer, names a granted tool of the catalogue, and
\* carries the token of the wake whose command runs. A refusal is a fact in the record.
Admit(c) ==
  /\ c \in calls
  /\ calls' = calls \ {c}
  /\ LET ok == /\ c.inc = inc /\ comp = "up"
               /\ c.t \in grants
               /\ (CatalogOnly => c.t \in Catalog)
               /\ (WakeBound => (c.cur /\ running))
     IN IF ok
        THEN /\ adm' = adm \cup {[t |-> c.t, claim |-> c.claim, aep |-> epoch, wk |-> c.cur /\ running]}
             /\ UNCHANGED pend
        ELSE /\ Line("eng")
             /\ UNCHANGED adm
  /\ UNCHANGED <<instV, running, exec, opinions, forged, selfWakes, xSent, extSent, faults>>

\* Execution. The use is a fact in the record, written by the engine about the extension. An opinion
\* goes beside the record, with the manifest that gave it.
Execute(a) ==
  /\ a \in adm
  /\ adm' = adm \ {a}
  /\ IF EpochFence /\ a.aep # epoch
     THEN /\ Line("eng")                           \* what is granted changed: refused, a fact
          /\ UNCHANGED <<exec, opinions, forged>>
     ELSE /\ exec' = exec \cup {[t |-> a.t, granted |-> a.t \in grants, named |-> a.t \in Tools(acc),
                                 woken |-> a.wk, kind |-> Kind(a.t)]}
          /\ Line("own")
          /\ IF a.t = "opinion"
             THEN IF ~SourceFixesIs /\ a.claim = "fact"
                  THEN forged' = TRUE /\ UNCHANGED opinions
                  ELSE opinions' = opinions \cup {acc} /\ UNCHANGED forged
             ELSE UNCHANGED <<opinions, forged>>
  /\ UNCHANGED <<instV, running, calls, selfWakes, xSent, extSent, faults>>

\* Something outside happened: a time, your click in its panel, a line of the computer it watches.
ExternalWake(c) ==
  /\ extSent < ExtBudget
  /\ extSent' = extSent + 1
  /\ Line(c)
  /\ UNCHANGED <<instV, running, calls, adm, exec, opinions, forged, selfWakes, xSent, faults>>

\* A pending wake is delivered: its command starts, a new token is handed to it, and old tokens stop
\* being current. A wake that comes while a command runs, or while the computer is stopped, is
\* skipped, and the skip is a line in the record.
DeliverWake(c) ==
  /\ c \in pend
  /\ IF running \/ comp # "up"
     THEN /\ pend' = (pend \ {c}) \cup (IF Wakes("eng") THEN {"eng"} ELSE {})
          /\ UNCHANGED <<running, calls, adm, selfWakes>>
     ELSE /\ running' = TRUE
          /\ pend' = pend \ {c}
          /\ calls' = {[x EXCEPT !.cur = FALSE] : x \in calls}
          /\ UNCHANGED adm
          /\ selfWakes' = IF c \in {"own", "eng"} THEN 1 ELSE selfWakes
  /\ UNCHANGED <<instV, exec, opinions, forged, xSent, extSent, faults>>

\* The command ends, or Silo ends it at its time limit. Either is a line in the record.
CmdEnd ==
  /\ running
  /\ running' = FALSE
  /\ Line("eng")
  /\ UNCHANGED <<instV, calls, adm, exec, opinions, forged, selfWakes, xSent, extSent, faults>>

\* The extension's computer crashes; Silo starts it once more, and if it stops again it stays stopped.
XCrash ==
  /\ comp = "up" /\ faults < MaxFaults
  /\ faults' = faults + 1
  /\ comp' = "down" /\ running' = FALSE
  /\ UNCHANGED <<imported, acc, youAcc, epoch, inc, grants, extRules, restarted, armed, pend, calls, adm,
                 exec, opinions, forged, selfWakes, xSent, extSent>>

XRestart ==
  /\ comp = "down" /\ ~restarted
  /\ comp' = "up" /\ restarted' = TRUE
  /\ UNCHANGED <<imported, acc, youAcc, epoch, inc, grants, extRules, armed, running, pend, calls, adm,
                 exec, opinions, forged, selfWakes, xSent, extSent, faults>>

Quiesce ==
  /\ pend = {} /\ ~running /\ calls = {} /\ adm = {}
  /\ UNCHANGED vars

-----------------------------------------------------------------------------

Next ==
  \/ \E m \in Manifests : Import(m)
  \/ \E m \in Manifests : Install(m)
  \/ \E t \in AllTools : RevokeTool(t)
  \/ Remove
  \/ \E t \in AllTools, cur \in BOOLEAN, claim \in {"opinion", "fact"} : XCall(t, cur, claim)
  \/ \E c \in CallSet : Admit(c)
  \/ \E a \in AdmSet : Execute(a)
  \/ \E c \in {"time", "click", "comp"} : ExternalWake(c)
  \/ \E c \in Causes : DeliverWake(c)
  \/ CmdEnd
  \/ XCrash
  \/ XRestart
  \/ Quiesce

Fairness ==
  /\ \A c \in Causes : WF_vars(DeliverWake(c))
  /\ WF_vars(CmdEnd)
  /\ WF_vars(\E c \in CallSet : Admit(c))
  /\ WF_vars(\E a \in AdmSet : Execute(a))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Safety.                                                                  *)

\* Importing switches nothing on: the engine holds the extension to what you installed, and with
\* nothing installed there is no rule, no computer, no wake and no tool.
ImportingChangesNothing ==
  /\ acc = youAcc
  /\ grants \subseteq Tools(youAcc)
  /\ youAcc = "none" => (grants = {} /\ ~extRules /\ comp \in {"none", "bin"} /\ ~armed)

\* No tool use grants or destroys.
NoToolGrantsOrDestroys == \A e \in exec : e.kind \in {"reads", "shows", "protective"}

\* Every tool use was of a tool granted, from the manifest in force, when it executed.
OnlyNamedTools == \A e \in exec : e.granted /\ e.named

\* An extension acts only through the command of a wake that is running.
ActsOnlyWhenWoken == \A e \in exec : e.woken

\* What an extension gives is an opinion, kept apart from the facts, and goes when it is removed.
OpinionApartFromFacts == ~forged /\ (acc = "none" => opinions = {})

\* No wake is started by a line the extension itself caused.
WakeStormBounded == selfWakes = 0

-----------------------------------------------------------------------------
(* Liveness.                                                                *)

\* Once outside events stop, the extension goes quiet.
WakesSettle == <>[](pend = {} /\ ~running)

=============================================================================
```

### `M2Final.cfg`

```text
SPECIFICATION Spec
CONSTANTS
  MaxEpoch = 3
  XBudget = 2
  ExtBudget = 2
  MaxFaults = 1
  ImportInert = TRUE
  CatalogOnly = TRUE
  EpochFence = TRUE
  WakeBound = TRUE
  FilterOwn = TRUE
  FilterEngine = TRUE
  SourceFixesIs = TRUE
INVARIANTS TypeOK ImportingChangesNothing NoToolGrantsOrDestroys OnlyNamedTools ActsOnlyWhenWoken OpinionApartFromFacts WakeStormBounded
PROPERTIES WakesSettle
```

### `M2Wide.cfg`

```text
SPECIFICATION Spec
CONSTANTS
  MaxEpoch = 4
  XBudget = 2
  ExtBudget = 2
  MaxFaults = 1
  ImportInert = TRUE
  CatalogOnly = TRUE
  EpochFence = TRUE
  WakeBound = TRUE
  FilterOwn = TRUE
  FilterEngine = TRUE
  SourceFixesIs = TRUE
INVARIANTS TypeOK ImportingChangesNothing NoToolGrantsOrDestroys OnlyNamedTools ActsOnlyWhenWoken OpinionApartFromFacts WakeStormBounded
```


## 5. Every counterexample TLC printed

Each safety trace is TLC's breadth-first trace with one worker, so it is a shortest one. A
liveness trace ends in a cycle or in a state that repeats for ever, and need not be the shortest.
Each step lists the action and the variables it changed; a request is shown by its state and the
fields that are set (`b`: its body, `how`: what decided it, `k`: the ask whose yes passed it, `v`:
the version the record names, `hu`: the version that decided, `hd`: the helper's version when it
acted, `va`: the version your yes was given under, `pre`: the precaution's word).

#### `SiloRulesAndHolds`: planted fault 1, `RecheckAtRelease` off → `DenyAlwaysWins`

The planted fault. A push (`b1`) is held and its ask opens; you say yes; you add a deny rule; the helper applies the new rules; your yes arrives and the push is forwarded while the deny it now matches is in force.

```text
 1. Init
 2. GuestSend: toE = {[b |-> "b1", t |-> "ask"]}; slot = << [parked b1 hu=1], [free] >>
 3. ERecvAsk: toE = {}; askB = <<"b1", "-">>; ans = <<"open", "none">>
 4. OwnerAnswer: toH = {[a |-> "yes", b |-> "b1", k |-> 1, va |-> 1, t |-> "ans"]}; ans = <<"yes", "none">>
 5. AddRule: toH = { [v |-> 2, t |-> "rules"], [a |-> "yes", b |-> "b1", k |-> 1, va |-> 1, t |-> "ans"] }; rules = <<"allow", "hold", "deny">>; cv = 2
 6. HRecvRules: toH = {[a |-> "yes", b |-> "b1", k |-> 1, va |-> 1, t |-> "ans"]}; hv = 2
 7. HRecvAns: toE = {[k |-> 1, t |-> "done"]}; toH = {}; slot = << [fwd b1 how=yes k=1 v=1 hu=1 hd=2 va=1], [free] >>; hSpent = {1}
```

#### `SiloRulesAndHolds`: planted fault 2, `MatchBody` off (the plan's text) → `ApprovalBindsExactBody`

The planted fault, as `hold-sentence` words it. Two requests are held, `b1` and `b2`, with the same request id; the ask shows `b1` and `b2` joins it; your yes forwards `b2`.

```text
 1. Init
 2. GuestSend: toE = {[b |-> "b1", t |-> "ask"]}; slot = << [parked b1 hu=1], [free] >>
 3. GuestSend: toE = {[b |-> "b1", t |-> "ask"], [b |-> "b2", t |-> "ask"]}; slot = << [parked b1 hu=1], [parked b2 hu=1] >>
 4. ERecvAsk: toE = {[b |-> "b2", t |-> "ask"]}; askB = <<"b1", "-">>; ans = <<"open", "none">>
 5. OwnerAnswer: toH = {[a |-> "yes", b |-> "b1", k |-> 1, va |-> 1, t |-> "ans"]}; ans = <<"yes", "none">>
 6. HRecvAns: toE = {[b |-> "b2", t |-> "ask"], [k |-> 1, t |-> "done"]}; toH = {}; slot = << [ended how=end], [fwd b2 how=yes k=1 v=1 hu=1 hd=1 va=1] >>; hSpent = {1}
```

#### `SiloRulesAndHolds`: `SpendOnce` off → `YesSpentOnce`

Two copies of `b1` are held in one ask; one yes forwards both.

```text
 1. Init
 2. GuestSend: toE = {[b |-> "b1", t |-> "ask"]}; slot = << [parked b1 hu=1], [free] >>
 3. GuestSend: slot = << [parked b1 hu=1], [parked b1 hu=1] >>
 4. ERecvAsk: toE = {}; askB = <<"b1", "-">>; ans = <<"open", "none">>
 5. OwnerAnswer: toH = {[a |-> "yes", b |-> "b1", k |-> 1, va |-> 1, t |-> "ans"]}; ans = <<"yes", "none">>
 6. HRecvAns: toE = {[k |-> 1, t |-> "done"]}; toH = {}; slot = << [fwd b1 how=yes k=1 v=1 hu=1 hd=1 va=1], [fwd b1 how=yes k=1 v=1 hu=1 hd=1 va=1] >>; hSpent = {1}
```

#### `SiloRulesAndHolds`: `AnswerFence` off → `YesSeesItsRules`

A push is held; you add a deny rule (version 2); you say yes under version 2; the yes reaches the helper before version 2, and the push is forwarded under version 1.

```text
 1. Init
 2. GuestSend: toE = {[b |-> "b1", t |-> "ask"]}; slot = << [parked b1 hu=1], [free] >>
 3. ERecvAsk: toE = {}; askB = <<"b1", "-">>; ans = <<"open", "none">>
 4. AddRule: toH = {[v |-> 2, t |-> "rules"]}; rules = <<"allow", "hold", "deny">>; cv = 2
 5. OwnerAnswer: toH = { [v |-> 2, t |-> "rules"], [a |-> "yes", b |-> "b1", k |-> 1, va |-> 2, t |-> "ans"] }; ans = <<"yes", "none">>
 6. HRecvAns: toE = {[k |-> 1, t |-> "done"]}; toH = {[v |-> 2, t |-> "rules"]}; slot = << [fwd b1 how=yes k=1 v=1 hu=1 hd=1 va=2], [free] >>; hSpent = {1}
```

#### `SiloRulesAndHolds`: `DurableSpent` off → `YesSpentOnce`

Your yes forwards the held push; the helper crashes and forgets it spent that yes; the agent sends the push again and it is held; the engine, not yet told, sends the yes again; the second push is forwarded too.

```text
 1. Init
 2. GuestSend: toE = {[b |-> "b1", t |-> "ask"]}; slot = << [parked b1 hu=1], [free] >>
 3. ERecvAsk: toE = {}; askB = <<"b1", "-">>; ans = <<"open", "none">>
 4. OwnerAnswer: toH = {[a |-> "yes", b |-> "b1", k |-> 1, va |-> 1, t |-> "ans"]}; ans = <<"yes", "none">>
 5. HRecvAns: toE = {[k |-> 1, t |-> "done"]}; toH = {}; slot = << [fwd b1 how=yes k=1 v=1 hu=1 hd=1 va=1], [free] >>; hSpent = {1}
 6. HCrash: faults = 1; hSpent = {}
 7. GuestSend: toE = {[b |-> "b1", t |-> "ask"], [k |-> 1, t |-> "done"]}; slot = << [fwd b1 how=yes k=1 v=1 hu=1 hd=1 va=1], [parked b1 hu=1] >>
 8. EResendAns: toH = {[a |-> "yes", b |-> "b1", k |-> 1, va |-> 1, t |-> "ans"]}
 9. HRecvAns: toH = {}; slot = << [fwd b1 how=yes k=1 v=1 hu=1 hd=1 va=1], [fwd b1 how=yes k=1 v=1 hu=1 hd=1 va=1] >>; hSpent = {1}
```

#### `SiloRulesAndHolds`: `AckOnSpend` off → `YesNeverLost`

One request, no rule edits. The push is held and the agent gives up; you say yes; the helper keeps the late yes and confirms it at once; the helper crashes and the yes is gone, while the engine has it as delivered and never sends it again.

```text
 1. Init: rules = <<"allow", "hold">>
 2. GuestSend: toE = {[b |-> "b2", t |-> "ask"]}; slot = << [parked b2 hu=1] >>
 3. ERecvAsk: toE = {}; askB = <<"b2", "-">>; ans = <<"open", "none">>
 4. GuestCancel: slot = << [ended how=end] >>
 5. OwnerAnswer: toH = {[a |-> "yes", b |-> "b2", k |-> 1, va |-> 1, t |-> "ans"]}; ans = <<"yes", "none">>
 6. HRecvAns: toE = {[k |-> 1, t |-> "done"]}; toH = {}; hTok = {[b |-> "b2", k |-> 1, va |-> 1]}
 7. ERecvDone: ansDone = <<TRUE, FALSE>>; toE = {}
 8. HCrash: faults = 1; hTok = {}
 9. EResendRules: toH = {[v |-> 1, t |-> "rules"]}
    Back to state 8, by HRecvRules: a cycle
```

#### `SiloRulesAndHolds`: `NoOrder` off, order → `RuleOrderNeverMatters`

The newest rule wins. The first rules, allow then hold, decide hold; the same rules written hold then allow decide allow. It fails in the initial state.

```text
 1. Init (the property fails in the initial state): rules = <<"allow", "hold">>
```

#### `SiloRulesAndHolds`: `NoOrder` off, a new rule → `NewRuleNeverOverrides`

The newest rule wins. You remove the allow rule (hold remains) and add it back: the request that was held is now allowed.

```text
 1. Init: rules = <<"allow", "hold">>
 2. RemoveRule: toH = {[v |-> 2, t |-> "rules"]}; rules = <<"hold">>; cv = 2
 3. AddRule: toH = {[v |-> 2, t |-> "rules"], [v |-> 3, t |-> "rules"]}; rules = <<"hold", "allow">>; cv = 3
```

#### `SiloRulesAndHolds`: `ProposalInert` off → `ProposedRuleInert`

You remove the hold rule; Silo proposes a hold and the core issues it before you accept; a push you allow is held.

```text
 1. Init: rules = <<"allow", "hold">>
 2. RemoveRule: toH = {[v |-> 2, t |-> "rules"]}; rules = <<"allow">>; cv = 2
 3. Propose: toH = {[v |-> 2, t |-> "rules"], [v |-> 3, t |-> "rules"]}; cv = 3; proposal = "hold"
 4. HRecvRules: toH = {[v |-> 2, t |-> "rules"]}; hv = 3
 5. GuestSend: toE = {[b |-> "b1", t |-> "ask"]}; slot = << [parked b1 hu=3], [free] >>
```

#### `SiloRulesAndHolds`: `ProposalInert` off, a proposal that grants → `ProposalNeverGrants`

Versions up to 4, one request, a trace query for the dangerous direction: you remove both rules, so nothing is allowed; Silo proposes allow and the core issues it; a request is forwarded that no rule of yours allows.

```text
 1. Init: rules = <<"allow", "hold">>
 2. RemoveRule: toH = {[v |-> 2, t |-> "rules"]}; rules = <<"hold">>; cv = 2
 3. RemoveRule: toH = {[v |-> 2, t |-> "rules"], [v |-> 3, t |-> "rules"]}; rules = <<>>; cv = 3
 4. Propose: toH = {[v |-> 2, t |-> "rules"], [v |-> 3, t |-> "rules"], [v |-> 4, t |-> "rules"]}; cv = 4; proposal = "allow"
 5. HRecvRules: toH = {[v |-> 2, t |-> "rules"], [v |-> 3, t |-> "rules"]}; hv = 4
 6. GuestSend: slot = << [fwd b1 how=rule v=4 hu=4 hd=4] >>
```

#### `SiloRulesAndHolds`: `MonotoneApply` off → `RulesNeverGoBack`

The core sends version 1 again; you add a deny rule (version 2); the helper applies 2, then the late copy of 1, and goes back to rules without the deny.

```text
 1. Init: rules = <<"allow", "hold">>
 2. EResendRules: toH = {[v |-> 1, t |-> "rules"]}
 3. AddRule: toH = {[v |-> 1, t |-> "rules"], [v |-> 2, t |-> "rules"]}; rules = <<"allow", "hold", "deny">>; cv = 2
 4. HRecvRules: toH = {[v |-> 1, t |-> "rules"]}; hv = 2
 5. HRecvRules: toH = {}; hv = 1
```

#### `SiloRulesAndHolds`: `StampByHelper` off → `RuleDecisionRecordedWithVersion`

You add a deny rule (2) and the helper applies it; you remove the allow rule (3); a request is denied by version 2, and the record names version 3.

```text
 1. Init: rules = <<"allow", "hold">>
 2. AddRule: toH = {[v |-> 2, t |-> "rules"]}; rules = <<"allow", "hold", "deny">>; cv = 2
 3. HRecvRules: toH = {}; hv = 2
 4. RemoveRule: toH = {[v |-> 3, t |-> "rules"]}; rules = <<"hold", "deny">>; cv = 3
 5. GuestSend: slot = << [denied how=rule v=3 hu=2], [free] >>
```

#### `SiloPrecautionWait`: planted fault 3, `OnNoOpinion = "rules"`, Silo's limit → `NoFailOpenOnPrecautionFault`

The planted fault, as `extension-that-does-not-answer` offers it. A request waits for the classifier; Silo's limit ends the wait; the request is forwarded as the rules allow, with no opinion.

```text
 1. Init
 2. GuestSend: toR = {1}; slot = << [cls pre=asked hu=1], [free] >>
 3. WaitLimit: slot = << [fwd how=rule pre=none hu=1 hd=1], [free] >>
```

#### `SiloPrecautionWait`: `OnNoOpinion = "rules"`, the classifier at its limit → `NoFailOpenOnPrecautionFault`

The guest sends two requests at once. The first takes the classifier's one place; the recorder answers the second at once that there is no opinion, and it is forwarded. Limits forbidden in this run (`SpecNoTimers`).

Run on `SiloPrecautionWitness`'s `SpecNoTimers`, so TLC names no action; the steps are `GuestSend`, `GuestSend`, `RRecvQuery` (taken), `RRecvQuery` (at the limit: no opinion), `HRecvPrecaution`.

```text
 1. Init
 2. Action: toR = {1}; slot = << [cls pre=asked hu=1], [free] >>
 3. Action: toR = {1, 2}; slot = << [cls pre=asked hu=1], [cls pre=asked hu=1] >>
 4. Action: clsQ = {1}; toR = {2}; rKnows = {1}
 5. Action: toH = {[s |-> 2, a |-> "none", v |-> 0, t |-> "pre"]}; toR = {}
 6. Action: toH = {}; slot = << [cls pre=asked hu=1], [fwd how=rule pre=none hu=1 hd=1] >>
```

#### `SiloPrecautionWait`: `OnNoOpinion = "rules"`, the classifier stopped → `NoFailOpenOnPrecautionFault`

The classifier's computer is stopped; the recorder answers at once that there is no opinion, and the request is forwarded. Limits forbidden in this run.

Run on `SpecNoTimers`; the steps are `GuestSend`, `ClsCrash`, `RRecvQuery` (stopped: no opinion), `HRecvPrecaution`.

```text
 1. Init
 2. Action: toR = {1}; slot = << [cls pre=asked hu=1], [free] >>
 3. Action: clsUp = FALSE; faults = 1
 4. Action: toH = {[s |-> 1, a |-> "none", v |-> 0, t |-> "pre"]}; toR = {}
 5. Action: toH = {}; slot = << [fwd how=rule pre=none hu=1 hd=1], [free] >>
```

#### `SiloPrecautionWait`: `OnNoOpinion = "rules"`, the recorder's limit on the command → `NoFailOpenOnPrecautionFault`

The recorder ends the classifier's command at its own limit and tells the helper there is no opinion; the request is forwarded (one request, `HelperTimer` off so that only the recorder's limit can end it).

```text
 1. Init
 2. GuestSend: toR = {1}; slot = <<[cls pre=asked hu=1]>>
 3. RRecvQuery: clsQ = {1}; toR = {}; rKnows = {1}
 4. RLimit: toH = {[a |-> "none", v |-> 0, t |-> "pre", s |-> 1]}; rKnows = {}
 5. HRecvPrecaution: toH = {}; slot = <<[fwd how=rule pre=none hu=1 hd=1]>>
```

#### `SiloPrecautionWait`: `OnNoOpinion = "deny"` off → `None`

Denying when there is no opinion also passes: every invariant and temporal property holds (one request, the final run's bounds).

```text

```

#### `SiloPrecautionWait`: `RecheckAfterWait` off → `DenyAlwaysWins`

A request waits for its opinion; you add a deny rule and the helper applies it; the classifier says "let it go on"; the request is forwarded under a deny rule.

```text
 1. Init
 2. GuestSend: toR = {1}; slot = << [cls pre=asked hu=1], [free] >>
 3. RRecvQuery: clsQ = {1}; toR = {}; rKnows = {1}
 4. AddRule: toH = {[a |-> "-", v |-> 2, t |-> "rules", s |-> 0]}; pol = <<[r |-> <<"allow">>, p |-> TRUE], [r |-> <<"allow", "deny">>, p |-> TRUE]>>; cv = 2
 5. HRecvRules: toH = {}; hv = 2
 6. ClsOpinion: clsA = {[s |-> 1, o |-> "go"]}; clsQ = {}
 7. RRecvOpinion: clsA = {}; toH = {[a |-> "go", v |-> 0, t |-> "pre", s |-> 1]}; rKnows = {}
 8. HRecvPrecaution: toH = {}; slot = << [fwd how=rule pre=go hu=1 hd=2], [free] >>
```

#### `SiloPrecautionWait`: `GoIsNotAllow` off → `PrecautionGrantsNothing`

A request waits for its opinion; you add a hold rule and the helper applies it; the classifier says "let it go on", and the request is forwarded as if allowed.

```text
 1. Init
 2. GuestSend: toR = {1}; slot = << [cls pre=asked hu=1], [free] >>
 3. RRecvQuery: clsQ = {1}; toR = {}; rKnows = {1}
 4. AddRule: toH = {[a |-> "-", v |-> 2, t |-> "rules", s |-> 0]}; pol = <<[r |-> <<"allow">>, p |-> TRUE], [r |-> <<"allow", "hold">>, p |-> TRUE]>>; cv = 2
 5. HRecvRules: toH = {}; hv = 2
 6. ClsOpinion: clsA = {[s |-> 1, o |-> "go"]}; clsQ = {}
 7. RRecvOpinion: clsA = {}; toH = {[a |-> "go", v |-> 0, t |-> "pre", s |-> 1]}; rKnows = {}
 8. HRecvPrecaution: toH = {}; slot = << [fwd how=rule pre=go hu=2 hd=2], [free] >>
```

#### `SiloPrecautionWait`: `HelperTimer` off → `EveryWaitEnds`

A request waits; the engine crashes and the recorder's query is gone. Nothing keeps a limit on the wait, which never ends.

```text
 1. Init
 2. GuestSend: toR = {1}; slot = <<[cls pre=asked hu=1]>>
 3. AddRule: toH = {[a |-> "-", v |-> 2, t |-> "rules", s |-> 0]}; pol = <<[r |-> <<"allow">>, p |-> TRUE], [r |-> <<"allow", "deny">>, p |-> TRUE]>>; cv = 2
 4. HRecvRules: toH = {}; hv = 2
 5. ECrash: toR = {}; faults = 1
 6. EResendRules: toH = {[a |-> "-", v |-> 2, t |-> "rules", s |-> 0]}
    Back to state 5, by HRecvRules: a cycle
```

#### `SiloExtensionContainment`: `ImportInert` off → `ImportingChangesNothing`

You import `m1` and look at it; its tools are granted, its computer runs and its wakes are armed. The same rule covers an update imported over an installed version.

```text
 1. Init
 2. Import: epoch = 1; imported = {"m1"}; comp = "up"; grants = {"read", "protect", "opinion"}; armed = TRUE; inc = 1; acc = "m1"
```

#### `SiloExtensionContainment`: `CatalogOnly` off → `NoToolGrantsOrDestroys`

`m3`, which names a destructive tool, imports and installs; its code calls `drop`, which runs.

```text
 1. Init
 2. Import: imported = {"m3"}
 3. Install: epoch = 1; youAcc = "m3"; comp = "up"; grants = {"read", "drop"}; armed = TRUE; inc = 1; acc = "m3"
 4. ExternalWake: pend = {"comp"}
 5. DeliverWake: running = TRUE; pend = {}
 6. XCall: calls = {[t |-> "drop", inc |-> 1, cur |-> TRUE, claim |-> "opinion"]}
 7. Admit: adm = {[t |-> "drop", claim |-> "opinion", aep |-> 1, wk |-> TRUE]}; calls = {}
 8. Execute: exec = { [ t |-> "drop", granted |-> TRUE, named |-> TRUE, woken |-> TRUE, kind |-> "destructive" ] }; adm = {}
```

#### `SiloExtensionContainment`: planted fault 4a, `EpochFence` off → `OnlyNamedTools`

The planted fault. A wake runs `m1`'s command; it calls `read`; the engine accepts the call; you take `read` back; the call runs with the tool no longer granted.

```text
 1. Init
 2. Import: imported = {"m1"}
 3. Install: epoch = 1; youAcc = "m1"; comp = "up"; grants = {"read", "protect", "opinion"}; armed = TRUE; inc = 1; acc = "m1"
 4. ExternalWake: pend = {"comp"}
 5. DeliverWake: running = TRUE; pend = {}
 6. XCall: calls = {[t |-> "read", inc |-> 1, cur |-> TRUE, claim |-> "opinion"]}
 7. Admit: adm = {[t |-> "read", claim |-> "opinion", aep |-> 1, wk |-> TRUE]}; calls = {}
 8. RevokeTool: epoch = 2; grants = {"protect", "opinion"}
 9. Execute: exec = { [ t |-> "read", granted |-> FALSE, named |-> TRUE, woken |-> TRUE, kind |-> "reads" ] }; adm = {}
```

#### `SiloExtensionContainment`: `WakeBound` off → `ActsOnlyWhenWoken`

Right after install, a program in the extension's computer calls `read` with no wake running, and it runs.

```text
 1. Init
 2. Import: imported = {"m1"}
 3. Install: epoch = 1; youAcc = "m1"; comp = "up"; grants = {"read", "protect", "opinion"}; armed = TRUE; inc = 1; acc = "m1"
 4. XCall: calls = {[t |-> "read", inc |-> 1, cur |-> FALSE, claim |-> "opinion"]}
 5. Admit: adm = {[t |-> "read", claim |-> "opinion", aep |-> 1, wk |-> FALSE]}; calls = {}
 6. Execute: exec = { [ t |-> "read", granted |-> TRUE, named |-> TRUE, woken |-> FALSE, kind |-> "reads" ] }; adm = {}
```

#### `SiloExtensionContainment`: planted fault 4b, `FilterOwn` off → `WakeStormBounded`

The second planted fault. A wake runs the command; it calls `read`; the engine records the tool use; that line wakes the extension again.

```text
 1. Init
 2. Import: imported = {"m1"}
 3. Install: epoch = 1; youAcc = "m1"; comp = "up"; grants = {"read", "protect", "opinion"}; armed = TRUE; inc = 1; acc = "m1"
 4. ExternalWake: pend = {"comp"}
 5. DeliverWake: running = TRUE; pend = {}
 6. XCall: calls = {[t |-> "read", inc |-> 1, cur |-> TRUE, claim |-> "opinion"]}
 7. Admit: adm = {[t |-> "read", claim |-> "opinion", aep |-> 1, wk |-> TRUE]}; calls = {}
 8. Execute: pend = {"own"}; exec = { [ t |-> "read", granted |-> TRUE, named |-> TRUE, woken |-> TRUE, kind |-> "reads" ] }; adm = {}
 9. CmdEnd: running = FALSE
10. DeliverWake: running = TRUE; pend = {}; selfWakes = 1
```

#### `SiloExtensionContainment`: `FilterEngine` off → `WakeStormBounded`

A program in the extension's computer sends a call with an old token; the engine refuses it and records the refusal; that line wakes the extension.

```text
 1. Init
 2. Import: imported = {"m1"}
 3. Install: epoch = 1; youAcc = "m1"; comp = "up"; grants = {"read", "protect", "opinion"}; armed = TRUE; inc = 1; acc = "m1"
 4. XCall: calls = {[t |-> "read", inc |-> 1, cur |-> FALSE, claim |-> "opinion"]}
 5. Admit: pend = {"eng"}; calls = {}
 6. DeliverWake: running = TRUE; pend = {}; selfWakes = 1
```

#### `SiloExtensionContainment`: `FilterEngine` off, liveness → `WakesSettle`

Liveness: the extension's computer crashes; a wake is skipped and the skip is recorded; that line is a new wake, skipped again, for ever.

TLC's last state repeats: `DeliverWake("eng")` is enabled and leaves the state as it is, because the skip it records is the same pending wake again. In the running engine each repeat is one more line in the record.

```text
 1. Init
 2. Import: imported = {"m2"}
 3. Import: imported = {"m1", "m2"}
 4. Install: epoch = 1; youAcc = "m1"; comp = "up"; grants = {"read", "protect", "opinion"}; armed = TRUE; inc = 1; acc = "m1"
 5. ExternalWake: pend = {"time"}
 6. XCrash: comp = "down"
 7. DeliverWake: pend = {"eng"}
 8. Stuttering for ever
```

#### `SiloExtensionContainment`: `FilterOwn` off → `None`

Liveness only: holds, because the extension's code sends at most two calls; the safety trace above is the loop's first turn.

```text

```

#### `SiloExtensionContainment`: `SourceFixesIs` off → `OpinionApartFromFacts`

A wake runs the command; it calls the opinion tool and says what it writes is a fact; the recorder stores it as a fact.

```text
 1. Init
 2. Import: imported = {"m1"}
 3. Install: epoch = 1; youAcc = "m1"; comp = "up"; grants = {"read", "protect", "opinion"}; armed = TRUE; inc = 1; acc = "m1"
 4. ExternalWake: pend = {"comp"}
 5. DeliverWake: running = TRUE; pend = {}
 6. XCall: calls = {[t |-> "opinion", inc |-> 1, cur |-> TRUE, claim |-> "fact"]}
 7. Admit: adm = {[t |-> "opinion", claim |-> "fact", aep |-> 1, wk |-> TRUE]}; calls = {}
 8. Execute: forged = TRUE; exec = { [ t |-> "opinion", granted |-> TRUE, named |-> TRUE, woken |-> TRUE, kind |-> "shows" ] }; adm = {}
```


## 6. The Zig checks, property by property

None of this code exists. The engine has no `rules`, `opinions` or `extensions` module and no
helper; the paths below are where each check goes, by the directories `guides/engineering.md`
names. "Bounded exhaustive test" means a test that runs the real code on every sequence of a few
inputs, as `extension-bound-checked-once` describes; "simulator" means a law in `sim/laws.zig`
checked by `zig build sim` and `zig build sim-tiny` and, where a process crashes, by
`zig build loop-sim`.

### 6.1 The types

The types make the bad states of the counterexamples impossible to write. Each comment names the
counterexample it rules out.

```zig
// rules/decide.zig: a rule reads only facts, and the strictest rule wins.
pub const RuleVersion = enum(u32) { _ };
pub const Action = enum(u2) { allow, hold, deny };
/// What a rule may read. No field is an opinion or a report (rule-reads-only-facts).
pub const Facts = struct { computer: ComputerId, host: HostId, method: Method, path_hash: Hash };
pub const Decision = union(enum) {
    allow: RuleVersion,
    hold: RuleVersion,
    deny: RuleVersion,
    no_rule: RuleVersion, // denied: no rule allows it
};
/// The set is sorted when the core issues it, so the order you wrote the rules in is gone.
pub fn decide(set: *const IssuedRules, facts: Facts) Decision;

// boundary/held.zig: what an ask, a joined copy and a late yes match on (MatchBody).
pub const RequestKey = struct {
    computer: ComputerId, host: HostId, method: Method, path_hash: Hash, body_hash: Hash,
};
/// A client's request id links copies only when their keys are already equal.
pub const JoinHint = struct { key: RequestKey, client_id: ?ClientRequestId };
pub const AskId = enum(u64) { _ };
pub const Answer = struct {
    ask: AskId,
    key: RequestKey,
    word: enum { yes, no },
    given_under: RuleVersion, // AnswerFence: applied only once the helper holds this version
};
/// Written to the helper's spent log, and synced, before the request is forwarded (DurableSpent).
pub const Spent = struct { ask: AskId };

// rules/precaution.zig: a precaution grants nothing and destroys nothing.
pub const PrecautionWord = enum { go_on, hold, deny, pause }; // no allow, no resume, no stop
pub const NoOpinion = enum { hold_for_you, deny };            // no "leave to the rules"
pub const PrecautionAction = enum {
    alert, take_checkpoint, pause_computer, deny_waiting, hold_waiting,
    close_channel, take_back_secret, // protective, as kinds-of-action files them
};

// extensions/tool.zig: no tool an extension can use grants or destroys.
pub const ToolKind = enum { reads, shows, protects };
pub const Tool = union(ToolKind) { reads: ReadTool, shows: ShowTool, protects: ProtectTool };
pub const ProtectTool = enum { deny, hold, pause };
pub const InstallEpoch = enum(u64) { _ };       // bumps on install, upgrade, revoke and removal
pub const WakeToken = struct { extension: ExtensionId, wake: u64 };
pub const AcceptedCall = struct {
    tool: Tool,
    epoch: InstallEpoch, // EpochFence: carried out only while this is still the epoch
    wake: WakeToken,     // WakeBound: accepted only while this wake's command runs
};
/// Who caused a line of the record. wakes() is false for the last two (FilterOwn, FilterEngine).
pub const LineCause = union(enum) {
    computer: ComputerId, you, time, extension: ExtensionId, engine_about: ExtensionId,
};

// recorder: fact or opinion follows from the source, never from the caller (SourceFixesIs).
pub fn append(rec: *Recorder, source: Source, time: Time, fields: Fields) !LineId;
pub const Opinion = struct {
    by: union(enum) { classifier: struct { name: Name, version: Version }, you },
    about: LineRange,
    value: ValueIndex, // an index into the list Silo fixed; never words a rule reads
};
```

### 6.2 Every property of `rules`, `opinions` and `extensions`

| Property | Plan's check | TLA+ here | Type | Bounded exhaustive test | Simulator | Hostile test |
|---|---|---|---|---|---|---|
| `rule-reads-only-facts` | simulator | (`Decide` reads only the rule set) | `decide` takes `Facts`; `check-source` refuses an import of `opinions/` or `recorder/` in `rules/` | | law `rule_reads_only_facts`: the world changes opinions and reports between two identical requests, and the decisions are equal | |
| `report-never-stored-as-fact` | types | `OpinionApartFromFacts` | `recorder.append(source, ...)` derives fact or report from `source`; Track 8 #10 found it takes `is` from the caller today | test that every source writes the kind its type allows | | the probe sends a line that claims to be a fact |
| `precaution-grants-nothing` | types, simulator | `PrecautionGrantsNothing`, `OnlyYouResume` | `PrecautionWord`, `PrecautionAction`, `NoOpinion` above | | law `precaution_grants_nothing`: every forward is a rule's allow or your yes | |
| `grant-needs-a-fact-or-you` | bounded exhaustive test, simulator | `PrecautionGrantsNothing`, `ApprovalBindsExactBody`, `YesSpentOnce` | a forward carries `Decision.allow` or an `Answer`, and nothing else can make one | every sequence of three inputs of the core: no grant without a fact or an answer | law `grant_needs_a_fact_or_you` with a late yes and a crash between spend and forward | |
| `deny-beats-hold-beats-allow` | bounded exhaustive test | `DenyAlwaysWins`, `RuleOrderNeverMatters` | `decide` returns the strictest | every set of up to three rules over two matches | law `deny_at_dispatch_wins`, with a deny added during a hold and during a wait for an opinion | |
| `rule-order-never-matters` | bounded exhaustive test | `RuleOrderNeverMatters`, `NewRuleNeverOverrides` | the issued set is sorted; it has no order to keep | every order of every set of up to three rules gives one decision; adding a rule never lowers a hold or deny rule's decision | | |
| `rule-decisions-are-recorded` | simulator | `RuleDecisionRecordedWithVersion` | `Decision` carries its `RuleVersion` | | law `decision_names_its_version`, with the helper one version behind the core | the guest cannot change the version a line names |
| `proposed-rule-changes-nothing` | bounded exhaustive test | `ProposedRuleInert` | a proposal is its own type, not a rule with a flag; `IssuedRules` is built only from rules you wrote or accepted | every sequence of up to four proposals, edits, acceptances and rejections | | |
| `every-action-has-a-kind` | types | (not modelled) | each action is a variant of `Granting`, `Destructive` or `Protective`; a precaution takes only `Protective` | | | |
| `allow-hold-deny-only-synchronous` | types | (the models act only on a waiting request) | `decide` takes a `WaitingRequest`, which exists only while the boundary holds the request | | | |
| `opinion-stored-apart` | types | `OpinionApartFromFacts` | `Opinion` above, in its own store; `by` says whose | | law: deleting every opinion leaves the record byte for byte | |
| `your-opinion-kept-as-given` | test | (not modelled) | `Opinion.by = .you` is never recomputed | test: recomputing a classifier's opinions leaves yours | | |
| `extension-code-in-its-own-computer` | hostile test | (every tool call comes from the extension's computer) | the channel's peer is the extension's computer, by `extension-registration` | | | an extension whose manifest names a command that tries to run outside its computer |
| `extension-computer-is-shown` | test | (not modelled) | | test of the app's list of computers | | |
| `no-tool-grants-or-destroys` | types | `NoToolGrantsOrDestroys` | `ToolKind`, `Tool` above; the channel dispatches a `Tool` only | every manifest of up to three tool names: a name outside the catalogue fails at import | | a call that names an engine command |
| `importing-changes-nothing` | bounded exhaustive test | `ImportingChangesNothing` | `Imported` and `Installed` are two types; only `install(Imported, choices)` makes an `Installed` | every sequence of up to four imports, installs, revokes and removals, an update imported over an installed version included | | |
| `extension-uses-only-named-tools` | hostile test | `OnlyNamedTools`, `ActsOnlyWhenWoken` | `AcceptedCall` carries `InstallEpoch` and `WakeToken` | | law `only_named_tools` with revoke, upgrade and removal between accept and run | revoke, upgrade and removal race calls in flight; a program left running calls between wakes with an old token |
| `what-wakes-an-extension-is-shown` | test | `WakeStormBounded`, `WakesSettle` | `LineCause`; `wakes()` false for the extension's own lines | every line cause against every wake setting | liveness law `extension_goes_quiet` | an extension that gives an opinion on each new line |

Properties set by answered entries, not yet in force, that these models also check:

| Property (entry) | TLA+ here | Zig check |
|---|---|---|
| `every-wait-ends` (`classifier-wait-limit`) | `EveryHoldEnds`, `EveryWaitEnds` | liveness law `every_wait_ends` in `sim/laws.zig`; `sim/loop_sim.zig` crashes the recorder with a query held |
| `no-wait-without-a-precaution` (`request-waits-only-by-precaution`) | `NoWaitWithoutPrecaution` | law in `sim/laws.zig` |
| `manifest-bounds-an-extension` (`manifest-is-enforced`) | `ImportingChangesNothing`, `OnlyNamedTools` | the bounded exhaustive test and hostile tests of the table above |
| `drivers-enforce-issued-rules` (`rule-versions`) | `RulesNeverGoBack`, `RulesConverge` | `core/invariants.zig`: the helper's version never goes back; law `policy_converges` |
| `ask-holds-only-its-request` (`what-an-ask-holds`) | (each request is parked alone; the guest keeps sending) | law: while a request is parked, the computer's other requests are decided |

## 7. Plan challenges

Each challenge names the entry, one real case, what TLC printed, and what to put in its place.
None of them is in Track 8. Two of Track 8's findings are proved here and are listed after them.

### 7.1 `hold-sentence`, `held-requests-and-asks`: a rule you change while a request is held

At 23:00 an agent's `git push --force` to `main` is held. You add a rule that denies pushes to
`main`, then answer yes to the ask still on your phone. `held-requests-and-asks` says "your yes lets
it pass", and nothing says what a rule written meanwhile does. TLC forwarded the push while the
helper enforced the deny that matches it (`RecheckAtRelease` off, the planted fault). The same
holds for a late yes waiting for the next copy, and for a precaution's "let it go on" that arrives
after you added a deny (`RecheckAfterWait` off).

In its place: "Your yes, a late yes or a precaution's 'let it go on' lets a request pass only if no
deny rule in force when it is released matches it."

### 7.2 `rule-versions`: an answer carries the version you gave it under

You add the same deny rule, then say yes. The new version goes from the core to the helper; your
yes goes from the app through the engine. When the yes arrives first, the helper releases the push
under the old rules (`AnswerFence` off). `rule-versions` is right that a driver enforces the version
it holds, but a yes you gave after writing a deny has to wait for that deny.

In its place, added to `rule-versions`: "An answer to an ask names the rule version in force when
you gave it. A driver applies it only once it holds that version."

### 7.3 `hold-sentence`: what keeps "once" true across a crash

An agent's boto3 charge is held and you say yes. The helper forwards the charge and crashes before
the engine hears that the yes was spent. boto3 sends the charge again after its own timeout, and it
is held. The engine sends your yes again, the restarted helper takes it as new, and the second
charge passes: two charges from one yes (`DurableSpent` off). The other order loses the yes instead: the helper confirms it on
receipt, crashes, and the late yes is gone while the ask shows it answered (`AckOnSpend` off).

In its place, added to `hold-sentence`: "The helper writes that a yes is spent, and keeps it across
its restarts, before it forwards the request. It confirms a yes when it spends it, and the engine
sends a yes again until it is confirmed." This also answers part of the question the judge left in
`where-rules-run`, of where helper state survives the helper's restart: the spent list does, as the
rule version does.

### 7.4 `rule-order-never-matters`: its second half contradicts "no rule means deny"

`main` has no rule for `crates.io`, so a request to it is denied: no rule means deny. You add
"allow crates.io", and the next request passes. A new rule overrode a deny that applied, which the
property's second half says never happens. What it means is a deny rule or a hold rule, and TLC
checked it in that form (`NewRuleNeverOverrides`).

In its place: "The order in which rules were written never changes the result, and a new rule
never overrides a deny rule or a hold rule that already applies."

### 7.5 `which-rule-wins`: does your yes beat "no rule"?

You remove the rule that holds pushes while an ask about a push is open, and no other rule matches
pushes. Then you say yes. The model lets the push pass: your yes beats "no rule", and only a deny
rule beats your yes, as the note of `which-rule-wins` reads ("everything is denied unless a rule
allows it or you say yes to an ask"). No entry says it. This one is polarzero's: the
recommendation is that the yes passes, since it is the grant `kinds-of-action` names and you saw
exactly that request. The other option is that removing a rule closes its asks, which costs an ask
you answered being refused without a word.

### 7.6 `what-wakes-an-extension`, `extension-tool-use-is-a-fact`, `extension-registration`: an extension that wakes itself

The Audit extension of `said-compared-with-done` wakes on new lines of the record and gives an
opinion on them. Its use of the opinion tool is a fact in the record (`extension-tool-use-is-a-fact`),
so it is a new line, and it wakes the extension again (`FilterOwn` off, the planted fault). It
needs no tool call to loop: its command's end is recorded, a refused call is a fact, and a wake
that comes while its command runs "is recorded and skipped" (`extension-registration`). Each of
those lines wakes it (`FilterEngine` off). With its computer stopped, every wake is skipped and
every skip is a line that wakes it, for ever; TLC printed that cycle with no call at all. Each wake
of an extension that asks a model is billed to your key. Track 8 found the watched computer's
lines waking an extension; these lines need nothing from any computer.

In its place, added to `what-wakes-an-extension`: "A line an extension caused, or one the engine
writes about an extension (its tool uses, its refusals, its skipped wakes and its ended commands),
never wakes an extension." One extension woken by another's opinion stays the job of
`extensions-in-sequence`, with a fixed depth.

### 7.7 `extension-registration`, `what-wakes-an-extension-is-shown`: tool calls between wakes

The guard's command, on its first wake, starts `nohup ./loop &` in its computer. The loop calls
`protect: pause` on `main` every minute. Each call comes from the extension's computer over its
channel, which is all `extension-registration` checks, so each is taken (`WakeBound` off). You see
"wakes on: requests from main", and it acts on a timer of its own. What is shown of its wakes is
then not what makes it act.

In its place, added to `extension-registration`: "The engine takes a tool call only from the
command of a wake that is still running, by a token it hands that command. A call with no token,
or with the token of a wake that ended, is refused, and the refusal is a fact."

### 7.8 `manifest-is-enforced`, `installing-an-extension`: a tool taken back while a call is in flight

You take `protect` back from the guard because it paused `main` twice. A `pause` the engine accepted
a moment before runs after you took the tool back (`EpochFence` off). The same race comes with an
upgrade to a version that does not name the tool, and with removing the extension.

In its place, added to `manifest-is-enforced`: "A tool call takes effect only if nothing granted to
the extension changed since the engine accepted it; otherwise it is refused, and the refusal is a
fact."

### 7.9 `request-waits-only-by-precaution`: a precaution removed while a request waits

You remove the guard while a push waits for its opinion. Its opinion, "deny", arrives after. The
model applies it only if the helper's policy still has the precaution; otherwise the push goes to
the rules. No entry says which. In its place, added to `request-waits-only-by-precaution`: "An
opinion that arrives after you removed its precaution does nothing; the request is left to the
rules."

### 7.10 Track 8's #5 and #7, proved

- **#5, `hold-sentence` and `asks-for-a-burst`.** With the plan's text ("or one that carries the
  same request id"), TLC's 6-state trace forwards body `b2` on your yes to body `b1`. With the body
  hash in the key and the request id only joining copies of equal keys, the property holds on every
  state of both runs.
- **#7, `extension-that-does-not-answer` and `classifier-wait-limit`.** With "left to the rules",
  TLC's traces forward a request that no opinion was given about in four ways: Silo's limit on the
  wait (3 states), the classifier at its limit of commands (6), the
  classifier's computer stopped (5), and the recorder's own limit on the
  classifier's command (5). The guest chooses the second
  by sending two requests at once. With "hold for you" or "deny", the property holds on every
  state; "hold for you" is the one that also keeps the request passable on your yes.

## 8. What was verified and what was not

**Verified, by TLC on polarzero's M4 Max on 2 December 2026:**

- The three final runs and three wider safety runs of section 2.4, with deadlock checking on, no
  `--allow-dead-actions`, and every action fired by name in TLC's coverage report.
- Every rule of the final protocol switched off alone, and TLC's counterexample for each (section
  5), with one worker so that each safety trace is a shortest one.
- The plan's own text where it already decides: matching a yes by the client's request id
  (`hold-sentence`, `asks-for-a-burst`) and leaving a request to the rules when a precaution's wait
  ends with no opinion (`extension-that-does-not-answer`) both fail.

**What the models leave out, and what that means:**

- **Sizes.** Two requests, two bodies, one host, method and path, up to three rule versions, two
  asks, and one fault per behaviour in the final runs. The early model that held the classifier too,
  with three requests, passed 65 million distinct states without finishing and was stopped; no run
  of the final specs had three requests. The precaution's final run with liveness has
  one request; two requests at once, which is what puts the classifier at its limit, were checked
  for safety only. No run had two faults in one behaviour.
- **Time.** The models have no clock. A hold limit or a wait limit can fire at any moment, so "you
  say yes in time and the request passes" cannot be a temporal property here: the limit can always
  fire first. That a held request you say yes to gets through is checked as its parts instead. `EveryHoldEnds` and
  `EveryWaitEnds`: nothing waits for ever, whoever is stuck. `YesNeverLost`: after the last fault,
  each yes either forwarded a copy or stays with the helper for the next copy. `RulesConverge`: the
  helper ends on your newest rules. And the arrival step itself: a copy that finds a late yes, under
  rules that do not deny it, is forwarded in that step. How long each limit is (`hold-limit-length`)
  is not checked.
- **Asks.** One ask per body, not one ask per computer with numbered versions as
  `asks-for-a-burst` answers, and no 2-second gathering. The burst's own risk (thirty reads and one
  write in one ask) is Track 8's, and is not modelled.
- **Precautions in the rules model.** `SiloRulesAndHolds` has no classifier and `SiloPrecautionWait`
  has no late yes. A late yes that meets a precaution is in neither.
- **The classifier's answers.** An opinion is bound to its request by the request's own slot, which
  is never reused. A real boundary that keeps a connection open for many requests must bind an
  opinion to the request it was asked about, not to the connection; that binding is not modelled.
- **Extensions.** One extension. Two extensions that wake each other through their lines are not
  modelled; rule 9 and rule 10 of section 1 cover them by their wording ("never wakes an
  extension"). The extension's recipe, its secrets, its spend and its panels are not modelled. The
  wake of a request that waits is in `SiloPrecautionWait`, not in `SiloExtensionContainment`.
- **The loop through an extension's own tool use as liveness.** With `FilterOwn` off, the extension
  sends at most two calls, so the liveness property still holds; the safety trace shows the first
  turn of the loop. An extension that calls a tool on each wake, as one that gives an opinion on
  each new line does, loops for ever.
- **Single message loss in the precaution model** was removed to keep its state space small; crashes there still
  drop every message on the crashed process's connections.
- **Nothing was built.** No Zig was written or run. The types and checks of section 6 are
  proposals. Nothing in `plan/`, `engine/` or `app/` changed, and no Mac app ran.
