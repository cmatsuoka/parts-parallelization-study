# Model: a checked minimal example, a model of the current implementation, and a slot executor

Three TLA+ models, all checkable with TLC.

| Model | Purpose |
|---|---|
| [`LifecycleMini.tla`](LifecycleMini.tla) | A *minimal* model of the lifecycle's essential shape — two parts, a shared stage tree — used to validate the modelling approach before the real work started. |
| [`SlotCore.tla`](SlotCore.tla) | The proposed slot executor, for any plan, footprint table and prerequisite relation. Checks that any number of slots gives the serial result. |
| [`SlotExecutor.tla`](SlotExecutor.tla) | Two real plans and the footprint table, hand-transcribed, instantiating `SlotCore`, with and without overlay. |
| [`slot_conformance.py`](slot_conformance.py) | Generates `SlotCore` instances from the real sequencer's plans and the prototype prerequisite algorithm, and runs TLC over them. |
| [`CurrentLifecycle.tla`](CurrentLifecycle.tla) | A *faithful* model of the craft-parts **planner as implemented today**, conformance-tested against the real `craft_parts` sequencer. This is the discovery artefact the lifecycle DSL's vocabulary is derived from. |
| [`apalache/`](apalache/) | An inductive invariant for the general theorem's shape, checked with Apalache for one plan, with a negative control and a TLC cross-check of the transcription. |
| [`tlaps/`](tlaps/SlotCoreProof.tla) | Parametric executor safety and drain failure proofs, equation-level transcription bridges, sparse prerequisite conditions, and progress lemmas. Eventual termination and implementation refinement remain open. |
| [`TemporalBridge.tla`](TemporalBridge.tla) | A finite TLC check of the concrete temporal consequence for the hand-written overlay plan, complementary to the parametric TLAPS proof. |

---

## 1. `LifecycleMini` — the minimal example

A small model of two parts, `P1` and `P2`, each with a `BUILD` and a `STAGE` step,
and a **shared stage tree** — a set of `<<path, content>>` pairs.

Three pieces carry the argument:

| Piece | Purpose |
|---|---|
| `StageEffect(tree, e)` | The effect of one part staging into the shared tree. It *replaces* any entry at the same path — the same destructive last-writer-wins semantics as `migrate_files()`'s `unlink` + `link` (`craft_parts/executor/migration.py:110-128`). |
| `ApplyPlan(plan, tree)` | A **pure fold** over the serial plan. It computes the canonical result — the tree the serial implementation produces — without running the lifecycle. |
| `Converges` | The invariant: `done => tree = Canonical`. Every interleaving must end in the same tree the serial plan produces. |

`Plan` is the serial order `P1.build, P1.stage, P2.build, P2.stage`, so `Canonical` is
the serial result. The parallel execution is `Spec`, which lets *any* enabled action
fire.

The constant `Shared` controls whether the two parts stage to the same path:

- `Shared = FALSE` — the parts stage to **disjoint** paths.
- `Shared = TRUE` — both parts stage distinct contents to the **same** path. This is the
  destructive last-writer-wins case represented by the model.

`LifecycleMini` intentionally abstracts away `check_for_stage_collisions()`. In the
current serial executor, that check runs before every `STAGE` action and rejects distinct
content at the same path before migration. The shared-path case is therefore not a
reachable successful current-lifecycle trace; it demonstrates why a concurrent merge
cannot rely on a pre-flight collision check as its synchronization mechanism. A faithful
parallel model must represent the collision-check failure path separately and only admit
concurrent migrations that can pass its precondition.

### Running it

Requires `tla2tools.jar` and a JDK.

```bash
java -cp /path/to/tla2tools.jar tlc2.TLC -config LifecycleMini.cfg LifecycleMini.tla
```

**Case 1 — disjoint paths (`LifecycleMini.cfg`):**

```
Model checking completed. No error has been found.
15 states generated, 9 distinct states found, 0 states left on queue.
```

Every interleaving of the parallel execution converges to the canonical tree.

**Case 2 — shared path (`LifecycleMiniShared.cfg`):**

```
Error: Invariant Converges is violated.
Error: The behavior up to this point is:
State 4: <Stage ...>
/\ tree = {<<"shared", P2>>}
/\ staged = {P2}
State 5: <Stage ...>
/\ tree = {<<"shared", P1>>}
/\ staged = {P1, P2}
```

TLC produces the race as a concrete trace: `P2` staged first, then `P1` staged over
it, and the final tree is `{<<"shared", P1>>}` — the *other* order would have produced
`{<<"shared", P2>>}`. The result depends on the interleaving.

This is the destructive failure mode of a shared stage tree when collision checking is
absent or bypassed, reproduced in ten distinct states. It is not a successful trace of the
current serial executor.

### What this validated

1. **The observation model works.** The stage tree as a set of `<<path, content>>`
   pairs is enough to express the interference.
2. **The canonical-result fold works.** `ApplyPlan` computes the serial result
   purely, so the property "every parallel execution ends in the serial result" is a
   single TLC-checkable invariant.
3. **The counterexample is the artefact we want.** A failing invariant yields a
   concrete, readable race trace.

### What this also showed — a caveat about TLC refinement checking

TLC's *refinement checking* mode (`SPECIFICATION` + `PROPERTY`, optionally with a
`VIEW`) was tried first and does **not** express "same final result" cleanly here:

- **Without a `VIEW`**, the naive `Spec_Parallel => Spec_Serial` fails
  immediately: the parallel execution genuinely visits intermediate states the serial
  one never visits (`built = {P2}` after `Build(P2)` when the plan says `Build(P1)`
  first). That is not a defect in the model — it is the truth about the two
  behaviours.
- **With a `VIEW`**, the projection collapses TLC's state exploration: the same
  configuration reported a spurious `Deadlock reached`, and a deliberately wrong
  `Canonical` still produced `No error has been found` — a *vacuous* pass.

The terminal-state invariant above avoids both problems and is what
[`../formalization.md` §3](../formalization.md#34-the-tla-encoding) now specifies.

---

## 2. `CurrentLifecycle` — a model of the implementation as it stands

A model of the craft-parts **planner** (`craft_parts/sequencer.py`) and the serial
**executor** (`craft_parts/executor/`), written to mirror the structure of the Python so
that the rules can be read off it and expressed in the lifecycle DSL. External work is
modelled as declared filesystem transformations: TLA+ does not execute arbitrary plugins,
shell scriptlets, package managers, chroots, or callbacks.

### What it models

- The five-outcome decision cascade of `_add_step_actions`, **in order** — the order
  is the rule.
- The recursive dependency expansion of `_process_dependencies`, and the
  `dependency_prerequisite_step()` lifting.
- The **logical clock**: per-step serials, assigned in planning order, and the
  "newer than" comparisons that make "a dependency was re-staged" detectable.
- The step-major iteration order.
- Serial dispatch of `PULL`, `OVERLAY`, `BUILD`, `STAGE`, and `PRIME`, including `SKIP`
  being a no-op on materialized trees and `RUN`/`RERUN` recording a step-state write.
- Per-part source and install trees, a visible overlay tree, and the shared stage and
  prime trees. Declared `SourceOutput`, `OverlayOutput`, and `BuildOutput` values stand
  in for external step implementations; `StageSelection` and `PrimeSelection` represent
  each part's filesets.

### Scope and deviations

Read the header of `CurrentLifecycle.tla` — it is explicit about all of these.

- **The planner excludes overlay.** `StepSeq` omits `OVERLAY` because its dependency
  rules are not yet conformance-tested. The executor accepts an `OVERLAY` action and
  applies its declared output, but does not model overlayfs mounts, whiteouts, layer
  hashes, or overlay-to-stage/prime migration.
- **The dirty-report cache is not modelled.** `check_if_dirty` is treated as pure.
  The cache memoises a function whose inputs can change between calls (a
  dependency's state may be replaced after the report was cached), and the cache is
  invalidated only for the *same* `(part, step)`. In the reachable cases the cached
  value is the same as a fresh computation, because the dirty check itself makes a
  live call to `should_step_run` on the dependency. Modelling the cache faithfully
  is a possible refinement, and is left as an option.
- **The decision *inputs* are abstracted to booleans** (`PropsChanged`,
  `SourceModified`). The *decision structure* — which test runs first, and which
  outcome wins — is exact.
- **Dependency expansion order is fixed** to `PartOrder`, because the Python's is not
  deterministic (see below). Conformance therefore compares action *sets*.
- **External effects are contracts, not implementations.** Source handlers, plugins,
  scriptlets, package/snap operations, callbacks, and chroots are represented by the
  declared output constants. The model establishes lifecycle dispatch and tree movement
  conditional on those outputs; it does not establish that arbitrary external code
  produces them.
- **Failure and incremental cleanup are not yet modelled.** Collision failures, callback
  failures, `UPDATE`, `REAPPLY`, project variables restored by `SKIP`, partitions,
  metadata-sensitive migration, and cleaning prior shared-tree content on `RERUN` need
  separate state and error observations.

### The nondeterminism finding

`part_dependencies()` returns a `set[Part]`, and `Part` defines neither `__eq__` nor
`__hash__` — so it hashes by identity, and the iteration order of the set depends on
memory addresses, which vary between processes.

The consequence is that **the plan's order is not deterministic**. Running the same
project twice gives the same set of actions in a different order:

```
["c","PULL","RUN"], ["d","PULL","RUN"], ... ["d","PULL","SKIP"], ["d","BUILD","SKIP"], ["d","STAGE","RUN"], ...
["c","PULL","RUN"], ["d","PULL","RUN"], ... ["c","PULL","SKIP"], ["c","BUILD","SKIP"], ["c","STAGE","RUN"], ...
```

This is worth keeping for two reasons:

1. It means the current serial implementation **already relies** on the actions it
   performs being order-insensitive — evidence for the confluence property the model
   has to prove.
2. It means any comparison of plans must be on the action *set*, not the sequence.

### The conformance harness

[`conformance.py`](conformance.py) runs the **real** `craft_parts` sequencer and the
TLA+ planner over the same scenarios and compares the plans. For deterministic fixture
cases it also materializes declared ordinary files in each part's install tree, executes
the real built-in `STAGE` and `PRIME` actions, and compares their stage and prime trees
with the model. TLC separately checks that the operational executor transitions equal its
pure lifecycle fold.

```bash
CRAFT_PARTS=/path/to/craft-parts \
TLA_TOOLS=/path/to/tla2tools.jar \
python3 conformance.py -v
```

It works by:

1. Building the project with the real `LifecycleManager`.
2. Writing state files for the steps that have "already run", with controlled
   modification times — which is how the real sequencer orders the states it loads,
   and hence the serials it assigns.
3. Planning with the real sequencer, and capturing the action set.
4. Introspecting a **separate** `StateManager` for the model's inputs — a separate
   instance, so that priming its dirty-report cache cannot influence the sequencer's
   own planning.
5. Rewriting the scenario block of `CurrentLifecycle.tla` with those inputs, running
   TLC, and parsing the printed plan and executor trees.
6. Comparing the two action sets. For `clean-two-parts` and `clean-three-parts`, also
   comparing the real and modelled stage/prime trees for the declared fixture outputs.

Current result:

```
ok   clean-two-parts  (8 actions)
ok   clean-three-parts  (12 actions)
ok   dependency-chain  (18 actions)
ok   dependency-fanout  (22 actions)
ok   dependency-fanin  (18 actions)
ok   pull-and-build-ran  (9 actions)
ok   everything-ran  (8 actions)
ok   properties-changed  (8 actions)
ok   dependency-rerun  (8 actions)
ok   target-stage  (9 actions)
ok   target-build  (4 actions)
ok   rerun-target  (8 actions)

all 12 scenarios agree
```

### Adding a scenario

Add an entry to `SCENARIOS` in `conformance.py`:

```python
Scenario(
    "my-case",
    ["a", "b", "c"],
    after={"c": ["a", "b"]},
    ran={"a": ["PULL", "BUILD"]},
    perturbed={"a": ["BUILD"]},
    target="PRIME",
)
```

`ran` lists the steps that have already run; `perturbed` lists the steps whose
recorded properties differ from the current ones (the harness rewrites the relevant
key — `stage-packages`, `build-packages`, `stage` or `prime` — to force the
difference). The harness derives the model's inputs from the real code, so a new
scenario needs no hand-written model input.

### What this establishes, and what it does not

**Establishes:** for the scenarios above, the model's decisions agree with the real
planner's — the same set of actions, for the same inputs. For the two deterministic
executor fixtures, the model and real executor agree on the materialized shared stage and
prime trees. TLC additionally checks that the operational executor transitions reach the
same source, overlay, install, stage, and prime trees as the model's pure fold.

**Does not establish:** that the model is correct for *all* inputs, nor that its declared
external effects match arbitrary plugins or scripts. It is a set of cases, not a proof.
The gap between "the model" and "the code" is what the specification gap is about
([`../../validation/dsl/validation.md` §1](../../validation/dsl/validation.md#1-the-problem-the-specification-gap)).

This model is the **discovery artefact**. It is what the DSL's vocabulary is derived
from, and it is the thing that the generated model is checked against — in
particular, the generated model must still find the stage-tree collision, or the
generator is broken.

---

## 3. `SlotCore` and `SlotExecutor` — prerequisites and execution slots

The model behind
[`../parallelization.md` §8](../parallelization.md#8-evaluation-planner-recorded-prerequisites-and-execution-slots).
The design rationale, the footprint table, the assumptions and the results are
recorded there. This section covers only how to run the model.

`SlotCore.tla` has these constants:

- `N`, `Res`, `Reads(_)`, `Writes(_)` and `Prereq(_)`, which describe the plan;
- `Slots`;
- `Policy`, either `"lowest"` or `"any"`;
- `Fails`, the set of plan indices whose actions fail.

Each instance binds the plan constants with `<-` in its `.cfg`.

### Hand-written instances

`SlotExecutor.tla` adds `Overlay`, which selects between the two plans, and `Mode`,
either `"footprint"` (conflict edges plus effective parent-owned overlay
barriers) or `"planner"` (only the edges the sequencer knows today). In
footprint mode, every action that reads or writes `overlay` waits for all
earlier actions, and later actions wait for that barrier. This models the
single parent-owned overlay mount and layer state. Planner mode intentionally
omits the barrier as a negative control.

```bash
for c in SlotExecutorSerial SlotExecutor SlotExecutorOverlay SlotExecutorFail \
         SlotExecutorPlanner SlotExecutorPlannerOverlay; do
  java -cp /path/to/tla2tools.jar tlc2.TLC -workers auto -config $c.cfg SlotExecutor.tla
done
```

The four `footprint` configurations must pass. The two `Planner` configurations must
**fail** `QuiescentConverges`; in particular, `SlotExecutorPlannerOverlay`
exposes concurrent overlay actions. The current barrier-enabled overlay
configuration passes TLC with 75 distinct states; the no-overlay footprint
configuration passes with 244 states.

### Generated instances from the real sequencer

```bash
CRAFT_PARTS=/path/to/craft-parts TLA_TOOLS=/path/to/tla2tools.jar \
  /path/to/craft-parts/.venv/bin/python slot_conformance.py [--tier coarse] [-v]
```

The harness imports the prototype from `../../prototype/`
(`craft_parts_prereqs`). It plans every scenario with the real sequencer wrapped by
`PrerequisiteSequencer`, so the prerequisites are computed during planning, as an
upstream implementation would compute them.

`--tier` is one of `coarse`, `strict-deps`, `per-part-prime`, or `all` (the default).

Expected result: one `ok` line per scenario and tier (22 per tier), a per-tier summary
of work, critical path and cross-step overlap, and `all scenarios agree`. `--tier
coarse` takes about 1.5 minutes; `all` takes about 5. Each line reports:

- the distinct states for 1 slot, 3 slots, and 3 slots with failures;
- whether the sequencer-only edges race (coarse only);
- the parallelism figures;
- for the two hand plans, whether `SlotExecutor.tla` still matches.

Planning runs in a subprocess per feature group and tier, because `Features` is a
process-wide singleton. Apt configuration and the overlay root check are patched out,
which is safe because the harness only plans and never executes.

To check that the harness can fail, run with `--mutate no-raw` or `--mutate no-waw`.
Each drops one kind of edge and disables the static `Sufficient` check, so TLC has to
find the race by exploration. In the coarse tier, they fail 17 and 15 of 22 scenarios.
`--mutate no-war` drops write-after-read edges and fails 8 coarse scenarios.

To add a scenario, add an entry to `EXTRA_SCENARIOS` (overlay disabled) or
`OVERLAY_SCENARIOS`. The scenarios of `conformance.SCENARIOS` are included
automatically.

---

## 4. `apalache/` - an inductive invariant, checked with Apalache

Apalache 0.63.0 (with Z3) checks the shape of the general theorem
([../parallelization.md §8.7.2](../parallelization.md#872-the-general-theorem))
for two concrete plans in [`apalache/SlotInductive.tla`](apalache/SlotInductive.tla):
`Plan = "base"` is a six-action plan, `Plan = "overlay"` an eight-action one
with overlay resources and an overlay-viewer `BUILD`. `FailAt` is the plan
index whose action fails (0: none); after it fails only actions before it can
still start, as `SlotCore`'s drain policy does. The invariant `AJ` holds
initially, is preserved by `Next`, and implies `QuiescentConverges`.

Apalache does not support recursive operators, so `Fold` and `Anc` are
replaced by the non-recursive `AFold` and the closure-form `Sufficient`;
[`apalache/TranscriptionCheck.tla`](apalache/TranscriptionCheck.tla) checks
with TLC that `AFold` agrees with `Fold` on every reachable state of the hand
plans.

From this directory (Z3 must be on `PATH`):

```bash
cd apalache
export PATH=/path/to/z3/bin:$PATH
for c in InitAJ InitAJOverlay InitAJFail SufficientBase SufficientOverlay; do
  apalache-mc check --config=$c.cfg --length=0 --no-deadlock SlotInductive.tla
done
for c in InductiveStep InductiveStepOverlay InductiveStepFail \
         InductiveStepPlanner InductiveStepOverlayPlanner; do
  apalache-mc check --config=$c.cfg --length=1 --no-deadlock SlotInductive.tla
done
for c in ImpliesQuiescent ImpliesQuiescentOverlay ImpliesQuiescentFail; do
  apalache-mc check --config=$c.cfg --length=0 --no-deadlock SlotInductive.tla
done
apalache-mc check --config=WitnessFail.cfg --length=8 --no-deadlock SlotInductive.tla
```

| Checks | Expected |
|---|---|
| `InitAJ*`, `InductiveStep*`, `ImpliesQuiescent*` (base, overlay, fail) | NoError |
| `InductiveStepPlanner` (base), `InductiveStepOverlayPlanner` (overlay) | **Error**: the sequencer-only edges violate `AJ` |
| `WitnessFail` (`FailAt = 3`, invariant `NoFailure`) | **Error**: a failure is reachable, so the failure instance is not vacuous |
| `SufficientBase`, `SufficientOverlay` | NoError: `Sufficient` holds, so the `AJ` checks are not vacuous |

Results and caveats:
[../verification-report.md §5](../verification-report.md#5-apalache-an-inductive-invariant-check).

### 4.1 Concrete temporal bridge

`TemporalBridge.tla` names the induction ingredients and checks the concrete
temporal consequence `Spec => []QuiescentConverges` for the footprint-mode
overlay plan with `TemporalBridgeOverlay.cfg`. The auxiliary
`Spec => []BridgeGood` property is an invariant check, where
`BridgeGood == TypeOK /\\ QuiescentConverges`; it is not an independent proof
of the temporal induction rule. TLC checks the complete finite state graph:
75 distinct states, no errors. This is a finite-instance temporal check;
`Main` in `tlaps/SlotCoreProof.tla` proves a related arbitrary-plan theorem
over a transcription, without a proved transition-system refinement (§5).
The action-shaped `StepBridge` is retained as an explicit review formula;
TLC checks its effect through the combined temporal property rather than as a
standalone `[]StepBridge` property.

---

## 5. `tlaps/` - the parametric proof module

[`tlaps/SlotCoreProof.tla`](tlaps/SlotCoreProof.tla) carries the invariant to
TLAPS over a `SlotCore` transcription with the plan parameters as constants,
instead of the one fixed plan of `apalache/`. TLAPS is installed outside the
repository, in `../tools`; from the repository root:

```bash
../tools/tlapm --nofp lifecycle/model/tlaps/SlotCoreProof.tla
```

`tlapm` rejects `RECURSIVE` operator definitions, so the module uses the
non-recursive `AFold` (as `apalache/SlotInductive.tla` does) and a
closure-form `Sufficient`. The proof model includes `Fails`, `failed`,
`Limit` and `Terminated`, so failed actions under the drain policy are a
case of `Finish`, not omitted. The last-writer lemmas, `NoConflictRunning`,
the `Finish` preservation `FinishMain`, the initialization `Init => AJ`, the
inductive step `AJ /\ [Next]_vars => AJ'` (through `StartPreserves`,
`FinishPreserves` and `NextPreserves`), `AJ => QConv`, and the final temporal
assembly `Main <1>4` deriving `Spec => []QConv` are checked — 1004
obligations, all proved, so `Main` is obtained for arbitrary plans under
`Sufficient` and the module assumptions `PlanRes`, `Fails \subseteq 1..N`
and `PrereqBackward`. The `DirectConflictPrereqsSufficient` lemma also
connects direct conflict prerequisites to the closed-set `Sufficient`
hypothesis. The failure lemmas (`LimitEmpty`, `LimitMembership`, `LimitNat`,
`LimitGeMinFails`, `NoFailureComplete`, `TerminatedFailureNonempty`,
`TerminatedFailurePrefix`, `TerminatedFailureLimit`) feed
`FailureConsequence`, and `FailureMain` derives
`Spec => [](SameFailure /\ Converges)` with the `PTL` backend; a failed action
still writes nothing, so M1 partial writes remain outside the model. The
final steps are discharged with `PTL`, stating `Main` as
`ASSUME Sufficient PROVE Spec => []QConv` and `FailureMain` as
`ASSUME Sufficient PROVE Spec => [](SameFailure /\ Converges)`. Status and
the practical notes for continuing:
[../verification-report.md §5.1](../verification-report.md#51-tlaps-the-parametric-proof-module).

Four companion modules add general proofs, independently checked with
`../tools/tlapm --strict --nofp --threads 4` and their paths below:

- [`TranscriptionProof.tla`](tlaps/TranscriptionProof.tla): 194 obligations;
  an ancestor function satisfying the recursive equations gives an
  ancestor-based sufficiency condition equivalent to `Sufficient`, and the
  ancestor condition implies the safety and failure-safety theorems.
- [`FoldProof.tla`](tlaps/FoldProof.tla): 155 obligations; a function satisfying
  the serial fold equations exists, and any such function agrees at `N` with
  the projection of `AFold` to the partial read maps used by `SlotCore`. The proof module uses
  total read maps, so the two representations are not literally identical.
  The projected-state theorem connects the fold equations to the result of a
  terminating failure-free execution in the proof model.
- [`PlannerProof.tla`](tlaps/PlannerProof.tla): 145 obligations; sparse
  last-writer/readers-since-write edge conditions imply `Sufficient` and the
  safety theorems. This does not prove that the Python tracker produces those
  edges.
- [`ProgressProof.tla`](tlaps/ProgressProof.tla): 143 obligations; every
  `Next` transition decreases a natural-number rank under `AJ`, and a
  nonterminal reachable state enables `Next`. Every `Next` changes the state,
  even without `AJ`. This is not a proof of eventual
  termination: fairness and nonstuttering enabledness still need a temporal
  argument.

The first two bridges are stated against equations, not an import of the
recursive operators or a refinement between the two transition systems.
The proof module also omits `SlotCore`'s slot and policy guards; relating the
systems directly remains open.
