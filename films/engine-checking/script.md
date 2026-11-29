# Chapter script: how Silo checks its engine

## Who watches

The owner of Silo, and anyone curious how the engine is checked before features ship. Plain words,
one idea per scene, real cases from the engine rather than abstract slogans.

## What the viewer should understand at the end

How Silo avoids trusting unit tests alone: making bad states hard to write down, checking every
invariant after every step, hammering the core with random histories and bounded state-space search,
crashing a fake machine on every disk write, comparing runs with two different secrets, and locking
every check into the build with planted faults.

## Title and answer line

- Title: How Silo checks its engine
- Answer: Silo shrinks what bad states can exist, checks every rule on every step, and crashes a fake machine thousands of times.

## Words introduced

- invariant: a rule about the engine's tables that must hold after every single step, such as every port pointing at a live computer.
- coverage gate: a list of behaviors the simulator must actually hit; if even one hits zero, the check fails.
- shrinker: the step that strips noise from a failing history until only the two or three steps that caused the bug remain.
- fake machine: an in-memory disk and clock (`SimSys`) with a cache and a durable layer, so tests can cut power on any write.
- planted fault: a bug put in on purpose that a check must catch, proving the check itself works.

## Scenes

Six scenes.

### Scene 1. Caption: "Most bugs hide between two steps."
1. "An ordinary unit test checks one action at a time."
2. "The test for setting up a computer passes, and the test for opening a port passes."
3. "Real bugs hide between them."
4. "Start setting up computer one, then open a port on it before setup finishes."
5. "Setup fails and computer one disappears, yet the port answer still comes back done for a computer that is gone."

### Scene 2. Caption: "First, make bad states impossible to write."
1. "Before testing more, we shrink what the code can even write down."
2. "Each kind of text gets its own type, so a secret name, a host, and an environment variable cannot be mixed up."
3. "Each operation and its driver request now live in one row, so one can never outlive the other."
4. "After every step, one checker walks every table and checks every link between them."
5. "Add a new field without teaching the checker, and the engine will not compile."

### Scene 3. Caption: "Hammer the core with made-up histories."
1. "Because the core touches no disk and no network, a simulator feeds it hundreds of thousands of random calls, failed drivers, and clock jumps."
2. "We also run it with tiny tables of only four rows, so every limit fills up constantly instead of sitting untested."
3. "A coverage gate counts two hundred and ninety behaviors, and fails if even one hits zero."
4. "A search also walks over nine hundred thousand reachable moves from the start, checking twenty-eight rules on every single step."
5. "When a rule breaks, a shrinker strips out the noise until only the two or three steps that caused it remain."

### Scene 4. Caption: "Crash a fake disk on every single write."
1. "Around the core sits the runtime: it saves state to disk, writes the record, and holds secrets in memory."
2. "Now the runtime and the recorder reach the disk and the clock through one narrow interface."
3. "In tests, we swap in a fake machine with a memory cache in front of a disk, so unflushed writes vanish in a power cut."
4. "We crash that fake machine on every single disk call, across thirteen thousand crashes, including torn writes, trailing zeros, and failed flushes."
5. "After every crash, the engine restarts and checks that nothing it acknowledged was lost."

### Scene 5. Caption: "Check that secrets never reach the disk."
1. "To check that a secret never leaks, we run the exact same history twice: once with secret Alpha, and once with secret Omega."
2. "We use tricky characters, escaped quotes, and base sixty-four, and try putting the secret into names, hosts, and labels."
3. "The fake machine scans every byte as it is written, over one and a half gigabytes in all, checking that neither secret appears anywhere."
4. "Then it compares the two records byte for byte, and they match identically."
5. "That exact check caught an unpadded base sixty-four leak before we merged."

### Scene 6. Caption: "Lock every check into the build."
1. "Rules written only in a prompt get forgotten, so a source check reads every file of the engine before anything merges."
2. "It refuses swallowed errors, direct disk calls that bypass the fake machine, and any test file that nothing runs."
3. "Every check also carries a planted fault: a bug put in on purpose that the check must catch, proving the check works."
4. "One command now runs all of this on every future feature, so the engine cannot quietly drift."

## Kind of chapter: teaches

## Was it clear?
Yes (`clear: true`).

## Test the picture
Question: You add a new table to the engine's core state and forget to wire it into the checks. What stops you before the code can merge?
Answer: First, the core will not compile until `core/invariants.zig` classifies the new table and its IDs. Second, the simulator and source check require every new call, error, and test file to be wired, reached, and hit at least once.

## Seen this go wrong?
Have you seen a test suite stay green while a real crash, leak, or untested edge case slipped through? Note it here so we turn it into a fault or a planted check.
