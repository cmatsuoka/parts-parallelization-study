# Verification report

What has been checked in this investigation, with what tools, and with what
result. This page is a snapshot: it records the state of the evidence, not the
design rationale, which lives in [parallelization.md](parallelization.md),
[formalization.md](formalization.md) and [assumptions.md](assumptions.md).

| | |
|---|---|
| Date | 2026-12-24 |
| Subject | `canonical/craft-parts` parallel execution of the lifecycle |
| craft-parts checkout used for the harnesses | `main` at `67acd637` for the committed Phase 1/2 baseline; Phase 3 verification uses the unstaged working tree on the same branch |
| TLA+ tools | `tla2tools.jar` v1.8.0, TLC version 2026.12.16.022133 |
| Apalache | 0.63.0, with Z3 5.5.0 |
| TLAPS | tlapm 342a744 (OCaml 5.5.2), with Zenon 0.8.4, Z3 5.4.1, cvc5 1.3.2, SPASS 3.9 and Isabelle2025 |
| Java | OpenJDK 25.0.5.1 |

The TLA+ tools, TLAPS and Apalache are installed outside the repository in
`../tools` (relative to the repository root), not checked in.

---

## 1. The question

Prove that a parallel execution of the craft-parts lifecycle yields the same
result as the serial one. The working decomposition ([formalization.md](formalization.md))
is T1 (the executed schedule is linearizable into the plan order) and T2
(reordering independent actions does not change the result), and the concrete
design under test is: the planner stays serial and unchanged except that it
annotates each action with its prerequisites, and an executor with `N` slots
dispatches any action whose prerequisites have completed
([parallelization.md §8](parallelization.md#8-evaluation-planner-recorded-prerequisites-and-execution-slots)).

## 2. Artifacts

| Artifact | Contents |
|---|---|
| [lifecycle.md](lifecycle.md) | The implemented lifecycle: planner, executor, step lattice, shared resources, process-global state. |
| [formalization.md](formalization.md) | What "same result" means, the T1/T2 theory, the choice of TLA+, the layered model, the proof obligations. |
| [tla-plus.md](tla-plus.md) | A TLA+ primer aimed at this problem. |
| [parallelization.md](parallelization.md) | What can be parallelised, the roadmap, the §8 evaluation of prerequisites and slots, the general theorem, the footprint tiers. |
| [assumptions.md](assumptions.md) | Every assumption the result rests on, its verification status, and the open problems. |
| [model/](model/README.md) | `LifecycleMini`, `CurrentLifecycle`, `SlotCore`, `SlotExecutor`, and the two conformance harnesses. |
| [model/apalache/](model/apalache/) | The Apalache inductive-invariant check of §5 and the TLC cross-check of its transcription. |
| [model/tlaps/](model/tlaps/) | TLAPS proofs of a parametric theorem over a `SlotCore` transcription and supporting results (§5.1). |
| [../validation/dsl/](../validation/dsl/README.md) | The lifecycle DSL: design, validation strategy, implementation plan. |
| `../prototype/` | The `PrerequisiteSequencer` prototype, the footprint table, the slot executor prototype, the unit and integration tests, and the audit, replan and parallel differential harnesses. |

## 2.1 The plan annotations in plain language

The planner still produces the familiar ordered list of lifecycle actions and
stores it in an `ExecutablePlan`. This immutable bundle carries the actions,
prerequisites, footprints, `PlanContext` and tier produced by one planning
pass. An action is one concrete occurrence such as `a BUILD RUN`, `b STAGE RUN`,
or a `SKIP` entry emitted while dependencies are expanded. The plan position is
part of its identity: the same `(part, step)` can occur more than once, and
each occurrence is a separate action for scheduling purposes.

Each planned action receives two related but distinct annotations:

| Annotation | What it means | Why it matters |
|---|---|---|
| **Footprint** | The resources the action reads and writes, such as a part's source or install directory, the shared stage tree, the prime tree, overlay state, or project variables. | It describes what the action may touch. If two actions have a read/write conflict, they must retain their plan order. |
| **Prerequisites** | The earlier plan positions that must finish before this action can start. | This is the dependency information consumed by the parallel executor to decide which actions are ready. |

The prerequisites are calculated from the footprints and the planner's own
ordering knowledge, including step order and explicit `after` dependencies.
They are therefore derived scheduling information, not another name for a
footprint. A footprint says *what an action touches*; prerequisites say *what
must happen before that action*. The two can be stored together in one
`ExecutablePlan`, but remain separate fields because the
footprint is also the resource contract that can be audited and explained.

The **tier** selects how finely shared resources are represented when those
footprints are computed. It is one setting for the plan, not a choice made
independently for each action:

- `coarse` models craft-parts as implemented, with one shared `stage` resource
  and one shared `prime` resource. This is the normal and currently supported
  tier.
- `strict-deps` models per-part stage trees, so a build sees only the staged
  trees of its transitive dependencies.
- `per-part-prime` adds per-part prime trees to `strict-deps`, followed by a
  merge.

The finer tiers can expose more parallelism, but they require an executor that
enforces those narrower views and outputs. They are modelled and checked here
but are not currently implemented in the executor. In every case, the action,
footprint, and prerequisite at a given plan position must agree about the same
tier.

## 3. Checks re-run on 2026-12-22

Every TLC result below was re-run from the current tree, with the commands run
from `lifecycle/model/` unless stated otherwise. `TLA_TOOLS` is the path to
`tla2tools.jar`. "Documented" is the figure in the notes; "Observed" is this
run.

### 3.1 Minimal model

```bash
java -cp $TLA_TOOLS tlc2.TLC -workers auto -config LifecycleMini.cfg LifecycleMini.tla
java -cp $TLA_TOOLS tlc2.TLC -workers auto -config LifecycleMiniShared.cfg LifecycleMini.tla
```

| Check | Documented | Observed |
|---|---|---|
| Disjoint paths | passes, 15 generated / 9 distinct | passes, 15 / 9 |
| Shared path | `Converges` violated, 10 distinct | violated, 10 distinct |

### 3.2 Hand-written slot plans

```bash
for c in SlotExecutorSerial SlotExecutor SlotExecutorOverlay SlotExecutorFail \
         SlotExecutorPlanner SlotExecutorPlannerOverlay; do
  java -cp $TLA_TOOLS tlc2.TLC -workers auto -config $c.cfg SlotExecutor.tla
done
```

| Configuration | Expected | Observed |
|---|---|---|
| `SlotExecutorSerial` (1 slot, lowest, failure at 13) | pass | pass, 27 distinct |
| `SlotExecutor` (3 slots, no overlay) | pass | pass, 244 distinct |
| `SlotExecutorOverlay` | pass | pass, 75 distinct |
| `SlotExecutorFail` (failures at 8 and 13) | pass | pass, 378 distinct |
| ad hoc `Slots = 19`, failures, no overlay | pass | pass, 237 distinct |
| ad hoc `Slots = 19`, failures, overlay | pass | pass, 381 distinct |
| `SlotExecutorPlanner` (sequencer-only edges) | `QuiescentConverges` violated | violated |
| `SlotExecutorPlannerOverlay` | `QuiescentConverges` violated | violated |

The two ad hoc configurations are the "unbounded slots" row of
[model/README.md §3](model/README.md#3-slotcore-and-slotexecutor-prerequisites-and-execution-slots).

The overlay result uses the effective parent-owned barrier relation now
represented in `model/SlotExecutor.tla`: an action that reads or writes the
shared `overlay` resource depends on every earlier action, and every later
action depends on the earlier overlay barrier. This serializes overlay
ownership while leaving non-overlay actions in the gaps between barriers
eligible for parallel execution. The `planner` mode deliberately omits these
edges and remains a negative control; `SlotExecutorPlannerOverlay` violates
`QuiescentConverges` because sequencer-only prerequisites allow concurrent
overlay actions.

### 3.3 Generated instances from real sequencer plans

```bash
CRAFT_PARTS=/path/to/craft-parts TLA_TOOLS=$TLA_TOOLS \
  python slot_conformance.py --tier all
```

| Tier | Scenarios | Documented speedup bound | Observed | Cross-step pairs |
|---|---|---|---|---|
| `coarse` | 22/22 agree | 1.49x | 1.49x | 83 |
| `strict-deps` | 22/22 agree | 1.58x | 1.58x | 181 |
| `per-part-prime` | 22/22 agree | 1.65x | 1.65x | 181 |

Each scenario is checked with 1 slot and a failure, 3 slots, and 3 slots with
two failures. The state counts match the table in
[parallelization.md §8.7.1](parallelization.md#871-conformance-against-the-real-sequencer)
exactly (for example `waves`: 15 / 232,226 / 229,248).

### 3.4 Negative controls

```bash
python slot_conformance.py --tier coarse --mutate no-raw   # and no-waw, no-war
```

| Mutation | Documented failing scenarios | Observed |
|---|---|---|
| `no-raw` | 17 of 22 | 17 |
| `no-waw` | 15 of 22 | 15 |
| `no-war` | 8 of 22 | 8 |

Each failure is a TLC `QuiescentConverges` counterexample, so the harness is
sensitive to the edges it is supposed to check.

### 3.5 Planner conformance

```bash
CRAFT_PARTS=/path/to/craft-parts TLA_TOOLS=$TLA_TOOLS python conformance.py
```

12 scenarios, all agreeing with the real `craft_parts` sequencer. For the two
deterministic executor fixtures the real and modelled stage and prime trees also
agree. `CurrentLifecycle.cfg` on its own passes with 12 distinct states.

### 3.6 Footprint audit (A1)

```bash
cd ../../prototype/verify && python audit.py
```

`dump-chain` 0 violations, `filters-organize` 0 violations, `violator` 1
(expected: an undeclared cross-part read). The audit found two real footprint
errors in the earlier run (every step reads the stage dir; `RERUN` cleans the
shared trees), and the corrected table is what all the results above use.

### 3.7 State-file ordering (S1)

```bash
cd ../../prototype/verify && python replan.py
```

The re-plan is independent of completion order for all four scenarios and all
four kinds of change, including tied mtimes. The negative control changes the
re-plan in 316 of 320 unconstrained orders (80 + 78 + 80 + 78), so the check is
sensitive.

## 4. What the TLC evidence establishes

For each passing plan and configuration, the explored reachable states satisfy
the configured serial-fold and failure properties, with or without overlay and
with the specified injected failures. The `N = 1` configurations also check
plan-order execution. These are safety checks, not a proof that every execution
eventually terminates. The two sequencer-only configurations and mutation
controls demonstrate that sequencer dependencies alone or selected missing
conflict edges can admit counterexamples in the checked plans.

It does not establish that the declared footprints equal the real accesses
(A1 is partly verified), nor anything about slots that share process state
(A2), shared caches (A3), callbacks (A4), or partial writes on failure (M1).

## 5. Apalache: an inductive-invariant check

TLC checks concrete plans up to the full reachable state space. To pursue a
proof of validity rather than more testing, the general theorem
([parallelization.md §8.7.2](parallelization.md#872-the-general-theorem)) was
turned into an inductive invariant and checked with Apalache.

**The invariant.** For the plans in
[model/apalache/SlotInductive.tla](model/apalache/SlotInductive.tla) - a
six-action base plan, an eight-action overlay plan, and a variant where a
chosen action fails, after which only actions before it can still start
(`SlotCore`'s drain policy):

```
AJ == TypeOK
   /\ started = running \cup done \cup failed
   /\ running \cap done = {}
   /\ running \cap failed = {}
   /\ \A i \in running : Prereq(i) \subseteq done
   /\ \A i \in done    : Prereq(i) \subseteq done
   /\ \A i \in Idx     : \A x \in Res \ Reads(i) : snap[i][x] = 0
   /\ \A i \in running : \A x \in Reads(i) : snap[i][x] = val[x]
   /\ (Planner \/ Sufficient) => <<val, rf>> = AFold(done)
```

The last conjunct says the trees and reads-from relation equal the serial fold
over the completed actions. `Sufficient` is the theorem's hypothesis: every
earlier conflicting action is a transitive prerequisite.

**Results** (`apalache-mc check --config=... --length=... SlotInductive.tla`):

| Check | Configs (length) | Result |
|---|---|---|
| `Init => AJ` | `InitAJ`, `InitAJOverlay`, `InitAJFail` (0) | NoError |
| `AJ /\ Next => AJ'` | `InductiveStep`, `InductiveStepOverlay`, `InductiveStepFail` (1) | NoError |
| `AJ => QuiescentConverges` | `ImpliesQuiescent`, `ImpliesQuiescentOverlay`, `ImpliesQuiescentFail` (0) | NoError |
| Negative control: sequencer-only edges, unguarded last conjunct | `InductiveStepPlanner` (base), `InductiveStepOverlayPlanner` (overlay) (1) | **AJ violated** |
| A failure is reachable (`NoFailure` invariant, `FailAt = 3`) | `WitnessFail` (8) | **Error**, as expected |
| `Sufficient` holds for the plan | `SufficientBase`, `SufficientOverlay` (0) | NoError |

The base negative control's trace has `STAGE(4)` running while `BUILD(1)`
finishes and writes `install:a`: the running action's snapshot no longer
matches the current value, which is race R1 in the abstract model. The
overlay control races on the overlay resource. So the check is not vacuous.
Neither is the failure instance: `WitnessFail` shows that the failing action
is reachable, and `Sufficient` is checked separately, so the guarded last
conjunct is not vacuous either.

**Transcription.** Apalache does not support recursive operators, so `Fold` and
`Anc` are replaced by the equivalent non-recursive `AFold` and `AncN`.
[model/apalache/TranscriptionCheck.tla](model/apalache/TranscriptionCheck.tla)
checks with TLC that they agree with `Fold` and `Anc` on every reachable state
of both hand plans (244 states without overlay, 404 with).

**What it establishes:** for those plans, `AJ` is an inductive invariant, and
it implies convergence for runs of any length, not just those TLC explored.
That is the shape of the general proof, mechanized for a few instances.

**What it does not establish:** the general theorem by itself. `N` and the
plan are constants in an Apalache check, so these are still instances; the
parametric safety theorem over a `SlotCore` transcription is proved separately
with TLAPS (§5.1).

### 5.1 TLAPS: the parametric proof module

[model/tlaps/SlotCoreProof.tla](model/tlaps/SlotCoreProof.tla) carries the
invariant to TLAPS over a transcription of `SlotCore`: the plan parameters (`N`, `Res`,
`Reads`, `Writes`, `Prereq`) are free constants, not one fixed instance. Two
transcriptions were forced by the tool: `tlapm` rejects `RECURSIVE` operator
definitions (reproduced with a minimal `F(n) == IF n = 0 THEN 0 ELSE F(n-1)`),
so the serial baseline is the non-recursive last-writer form `AFold` and
`Sufficient` is restated as "every prerequisite-closed set containing `i`
contains each earlier action that conflicts with `i`". Their equation-level
bridges are proved in companion modules below. The module assumptions are
`PlanRes` (every action's footprints are subsets of `Res`),
`Fails \subseteq 1..N`, and `PrereqBackward` (every prerequisite has a lower
plan index). The transition system includes failed actions, `failed`,
`Limit`, and `Terminated` with the drain policy; a failed action writes
nothing, so M1 partial writes are still outside this model.

Checked with `../tools/tlapm` (all obligations proved):

- `MaxExists` / `MaxProperties` and `MinExists` / `MinProperties`: a
  nonempty subset of `0..N` has a maximum and a minimum,
  by induction over `N` (`NatInduction`);
- the last-writer lemmas `LWRange`, `LWMembership`, `LWEmpty`, `LWStable`,
  `LWFinish` and `LWOther`;
- `IdxSubset`, `IdxPos`, `ClosedAdd`, `ConflictSymmetric`, `SufficientElim`,
  `LaterConflictImpossible`, and `NoConflictRunning` (two conflicting actions
  cannot be running at the same time);
- `FinishMain`: a finishing action preserves `<<val, rf>> = AFold(done)`, the
  key preservation obligation, for an arbitrary plan;
- `InitAJ`: `Init => AJ`, the initialization of every invariant conjunct;
- `StartPreserves`, `FinishPreserves` and their assembly `NextPreserves`:
  `AJ /\ [Next]_vars => AJ'` for an arbitrary plan, covering the `Start` and
  `Finish` step cases and the stuttering case;
- `Main <1>3`: `AJ => QConv`;
- `Main <1>4`: the final temporal assembly deriving `Spec => []QConv` from
  initialization, preservation and consequence with the `PTL` backend;
- `LimitEmpty`, `LimitMembership`, `LimitNat`, `LimitGeMinFails`,
  `NoFailureComplete`, `TerminatedFailureNonempty`,
  `TerminatedFailurePrefix`, `TerminatedFailureLimit` and
  `FailureConsequence`: the drain policy reports the serial first failure,
  completes the prefix before it, and a terminated failure-free run completes
  every action;
- `FailureMain <1>3`: `AJ => SameFailure /\ Converges`;
- `FailureMain <1>4`: the temporal assembly deriving
  `Spec => [](SameFailure /\ Converges)` with the `PTL` backend;
- `DirectConflictPrereqsSufficient`: direct prerequisites for every earlier
   conflicting action imply the transitive prerequisite-closure hypothesis
   `Sufficient` used by the invariant proof.

The current run reports **1004 obligations proved** with
`../tools/tlapm --nofp lifecycle/model/tlaps/SlotCoreProof.tla`.

The theorems `Main` and `FailureMain` are therefore **proved** for arbitrary
plans under the module assumptions `PlanRes`, `Fails \subseteq 1..N`,
`PrereqBackward`, and the hypothesis `Sufficient`:

```tla
THEOREM Main == ASSUME Sufficient PROVE Spec => []QConv
THEOREM FailureMain ==
  ASSUME Sufficient
  PROVE Spec => [](SameFailure /\ Converges)
```

`Main` covers the failure transitions of the proof model; `FailureMain` adds
the conditional drain failure contract. These are safety properties, not a
proof that execution eventually terminates.

Four companion modules were independently checked with `--strict --nofp
--threads 4` (from the repository root, prefix each path with
`../tools/tlapm --strict --nofp --threads 4`):

| Module | Proved obligations | What is proved |
|---|---:|---|
| `lifecycle/model/tlaps/TranscriptionProof.tla` | 194 | For any ancestor function satisfying the recursive equations, ancestor-based sufficiency is equivalent to closure-form `Sufficient` and implies the safety and failure-safety theorems. |
| `lifecycle/model/tlaps/FoldProof.tla` | 155 | A function satisfying the serial fold equations exists, and any such function's value at `N` equals the projection of `AFold` onto SlotCore's partial read maps; a terminating failure-free proof-model execution has that projected serial result. |
| `lifecycle/model/tlaps/PlannerProof.tla` | 145 | Sparse conflict edges, including the stated last-writer/readers-since-write condition, imply `Sufficient` and the safety theorems. |
| `lifecycle/model/tlaps/ProgressProof.tla` | 143 | Under `AJ`, `Next` decreases a natural-number rank and stuttering does not increase it; every `Next` changes the state, and `ProgressSafety` establishes that a nonterminal reachable state enables `Next`. |

The equation-level bridges do not import the recursive operators directly or
establish a transition-system refinement. The proof module uses total read maps
where `SlotCore` uses partial ones, and omits the slot-count and policy guards.
Nor does `PlannerProof` prove that the Python tracker produces the specified
edges. Finally, no temporal termination theorem or fairness result has been
proved: `Spec` permits stuttering forever. M1 partial failure writes, M2
coverage and the planner/executor join M4 also remain open.

In particular, a proof of the planner-to-executor connection still needs to
show that the actual planner's prerequisites satisfy `TrackerEdges`, that the
executor consumes the same action order and edges, and that its transitions
refine the executor model. One possible intermediate result is an incremental
tracker model with invariants for the last writer and readers since its last
write, followed by a proof that its emitted edges satisfy `TrackerEdges`.
That would compose with `TrackerSafety`, but would not itself prove the Python
tracker or the original `SlotCore` transition system implements that model.
The tree-level `CurrentLifecycle` and abstract executor models also still need
to be joined. Termination additionally needs explicit fairness assumptions and
a temporal proof; the decreasing rank and non-stuck lemmas alone do not rule
out infinite stuttering.

Six behaviours of this `tlapm` build are worth knowing when continuing:

1. `RECURSIVE` definitions are rejected, so recursive helpers must be given
   non-recursive characterizations.
2. The hypotheses of a nested `ASSUME` or `CASE` step are only passed to the
   provers when the step is cited by name.
3. Handing the whole invariant `AJ` to a prover at once makes Z3 and Isabelle
   diverge, even on goals like `val' \in [Res -> 0..N]`; splitting `AJ` into
   named conjuncts (`AJ1`..`AJ12`) and proving each with small intermediate
   steps avoids it.
4. Primed goals and `EXCEPT` applications need their supporting definitions
   and typing facts in the `DEF` list: without `TypeOK` a primed conjunct
   stays opaque and a prover reports a spurious counterexample, applying a
   function `EXCEPT` needs the function's type fact to be well-defined, and
   applying a resource-indexed comprehension needs `PlanRes`. Naming `Isa` in
   a `BY` restricts the step to Isabelle, which can be too slow for these
   goals.
5. For the final temporal step, `PTL` accepts the induction directly when
   `Main` is stated as `ASSUME Sufficient PROVE Spec => []QConv` and the QED
   step cites `InitAJ`, `NextPreserves`, `AJ => QConv` and `PTL`; leaving
   `Sufficient` as an outer implication in the theorem goal was rejected.
   `FailureMain` uses the same shape with the failure consequence.
6. Interval membership in arithmetic goals is not itself a `Nat` fact for the
   SMT backends: a step such as `p \in 1..(m-1)` implies `p < m` only once
   the step supplying `m \in Idx` (with `DEF Idx`) or another `Nat` bound is
   cited in the same `BY`.

Earlier attempts tested the abstract bridge obligations
`Init /\ [][Next]_vars => []AJ` and `[]AJ => []QConv`; LS4 via `PTL` and
Isabelle via `Isa` rejected those, and the helper lemmas were removed rather
than relying on the obsolete `RuleINV1` or `RuleInvImplication` library
declarations, which the library itself marks unsound for current TLAPS
temporal semantics. The completed proof keeps those lemmas out and discharges
`Main <1>4` directly with `PTL` from the three checked state-level
implications.

### 5.2 Concrete temporal bridge

As a finite check of a related temporal property,
`model/TemporalBridge.tla` checks the concrete overlay instance with
`model/TemporalBridgeOverlay.cfg`. It defines `BridgeGood == TypeOK /\\
QuiescentConverges` and checks these temporal properties:

```tla
Spec => []BridgeGood
Spec => []QuiescentConverges
```

Command:

```bash
java -cp /path/to/tla2tools.jar tlc2.TLC -workers auto \
  -config TemporalBridgeOverlay.cfg TemporalBridge.tla
```

Result: **No error**, with 75 distinct states and complete state-graph
exploration. The first property is an invariant check, and the direct second
property checks the concrete temporal consequence for the footprint-mode
overlay plan. `Main` in TLAPS proves a related parametric theorem for the
`SlotCore` transcription, but no transition-system refinement connects it to
this property (§5.1). The named `InitBridge` and `StepBridge` operators are
explanatory induction ingredients rather than independent parametric theorem
proofs. The second property (`Spec => []QuiescentConverges`) is a consequence
of the first and is not counted as a separate proof, because `BridgeGood`
already contains `QuiescentConverges`. An attempted separate TLC property for
`[]StepBridge` was rejected because TLC does not support `[]` over action
formulas; the combined properties are valid concrete checks of all reachable
transitions.

## 6. Feasibility assessment

**Technically feasible.** The design (unchanged serial plan, conflict-edge
prerequisites, `N` slots) is sound in every model checked, the models are
sensitive to the failure they are supposed to detect, and the serial baseline
is reproduced exactly at `N = 1`. The obstacles are known and bounded:

- Correctness is achievable without redesigning the stage/prime trees, at the
  cost of keeping `STAGE`, `PRIME` and `OVERLAY` serial and letting each
  `STAGE` fence the surrounding `BUILD`s. On the sample plans the weighted
  speedup bound is 1.49x; the opt-in `strict-deps` and `per-part-prime` tiers
  raise it to 1.58x and 1.65x but change what a build can see.
- Remaining formal gaps include eventual termination, tracker correspondence,
  and transition-system refinement (§5.1). The model-to-reality gap also
  includes slot isolation (A2), apt and shared caches (A3), callbacks (A4),
  determinism (A5), partial writes on failure (M1), coverage (M2), the
  planner/executor model join (M4), limited craft-parts integration coverage
  (M5), and enforcement of the opt-in tiers (M6).

## 7. Slot executor prototype

The process-pool slot executor of [executor-plan.md](executor-plan.md) is
implemented in `../prototype/`: `craft_parts_prereqs/slot_executor.py`
(scheduler, ordered emitter, forked worker) and `verify/parallel.py` (the
differential harness). Each slot is a forked OS process, so the executor and
its in-memory state are not shared between slots; only the plan index is
dispatched, and only the outcome is returned.

Each scenario is planned once, then the same saved plan is executed serially,
with one slot, and with three slots. The harness compares the `stage`, `prime`
and per-part `install` trees (content hash and mode), the step state files, the
output sequence, and the failure record.

| Scenario | serial == pool-1 | serial == pool-3 | max concurrent (pool-3) | failure match |
|---|---|---|---|---|
| two-parts | yes | yes | 2 | n/a |
| chain | yes | yes | 3 | n/a |
| fan | yes | yes | 3 | n/a |
| organized | yes | yes | 2 | n/a |
| partitions | yes | yes | 2 | n/a |
| fail-build | yes | yes | 3 | yes (action 7, `ScriptletRunError`) |

The `any` dispatch policy (highest ready index instead of lowest) also agrees in
every scenario. Repeated `pool-3` runs of every successful scenario give
identical observations, and a fresh plan over the completed work tree selects
the same action set as one over the serial work tree (S1 at the executor
level). The full prototype suite is 89 tests.

Overlay is covered by simulation rather than unrestricted execution. A
scheduler-level simulation feeds synthetic overlay footprints through the real
prerequisite tracker and checks that overlay-touching actions never run at the
same time; a negative control without those edges shows the check can fail.
The prototype slot executor runs any plan containing an overlay action wholly
serially in the parent execution context. Current craft-parts instead runs
overlay-touching actions synchronously in the parent as barriers: all earlier
actions complete before a barrier and later actions wait for it, while
independent non-overlay segments may use worker processes. This keeps the
overlay manager's mount, layer state, and teardown bookkeeping parent-owned.
Overlay mounts do work inside a user namespace on this host (`unshare -r -m`),
but the real craft-parts overlay coverage remains environment-dependent.

The footprint audit (`verify/audit.py`, now with `--pool N`) was also run
through the slot executor. It traces every file-system call of the real
actions with `strace` and checks that the declared footprints cover them;
markers are tracked per process, so concurrent actions keep their own
attribution:

| Scenario | serial | pool-3 | max concurrent (pool-3) |
|---|---|---|---|
| dump-chain | 0 violations | 0 violations | 3 (one run serial: touches overlay) |
| filters-organize | 0 violations | 0 violations | 2 |
| violator | 1 (expected) | 1 (expected) | 2 |

The violator deliberately reads another part's install directory without
declaring a dependency; both modes must flag it. The serial dump-chain run is
the one whose `RERUN` cleaning touches the overlay resource; the
parent-context execution of the overlay action is a barrier; the non-overlay
actions in the surrounding segments still contribute to the parallel maximum.

Commands:

```bash
cd prototype
export CRAFT_PARTS=/home/claudio/starcraft/craft-parts
"$CRAFT_PARTS/.venv/bin/python" verify/parallel.py -v --modes serial,pool-1,pool-3
"$CRAFT_PARTS/.venv/bin/python" verify/parallel.py -v --policy any --modes pool-1,pool-3
"$CRAFT_PARTS/.venv/bin/python" -m pytest -q

cd verify
"$CRAFT_PARTS/.venv/bin/python" audit.py -v
"$CRAFT_PARTS/.venv/bin/python" audit.py -v --pool 3
```

**What it establishes:** for these scenarios, a three-slot process-pool
execution of the saved plan gives the same observation as the serial loop while
really running 2-3 actions at once: the trees, state files, output order, and
failure record agree. A different allowed schedule (`any`) agrees too. In both
modes, every traced file access of the audited projects is covered by the
declared footprints, apart from the deliberate violator.

**What it does not establish:**

- only the nil and dump plugins in the prototype scenarios, including one
  partition scenario; real overlay execution, stage or build packages,
  callbacks, other plugins and broader partition coverage are unchecked;
- the failure comparison is prefix-only: entries left by actions after the
  failure are ignored, and interruption (`SIGKILL`) is not modelled (M1);
- slot isolation is shown by agreement on these scenarios, not proved, and
  shared caches (A3) and callbacks (A4) are outside it;
- the audit checks that accesses are covered by footprints, not that
  concurrent accesses are ordered; ordering is what the model checks;
- nothing about speedup: this is a correctness check, not a benchmark.

### 7.1 Phase 3 in craft-parts

Phase 3 ports the opt-in execution boundary into craft-parts. The committed
baseline is `craft-parts@67acd637` on `main`; subsequent overlay barrier
behavior is recorded in `craft-parts@b293429d`. The Phase 3 changes were
verified in the working tree on that branch. They add:

- `LifecycleManager.action_executor(slots=N)`, with the existing serial path
  unchanged by default;
- plan metadata plumbing for prerequisites and footprints;
- exact object-identity validation against the most recent plan, raising
  `ParallelExecutionError` for a different action list;
- parent-context barrier execution for overlay-touching actions, plus a
  serial fallback with a warning when `fork` is unavailable;
- the `craft-parts` CLI `--slots N` option; and
- ordered output replay from captured worker logs.

The focused verification command was:

```bash
uv run pytest tests/unit/parallel \
  tests/unit/test_parallel_execution.py \
  tests/unit/test_lifecycle_manager.py \
  tests/unit/executor/test_executor.py \
  tests/integration/test_main.py \
  tests/integration/executor/test_slot_executor.py -q
```

It passed with **176 tests passed** and one pre-existing AnyIO pytest
deprecation warning. Ruff check and format checks passed for all changed
implementation and test files.

The real integration test creates two independent nil-plugin parts, executes a
`BUILD` plan serially and with `slots=3`, compares the resulting project trees,
and captures the slot executor result. The trees agree after normalizing the
expected temporary project-root paths, and the scheduler trace reports more
than one concurrent action. This establishes a real craft-parts execution
check for the two-part nil scenario, not general plugin or shared-state
coverage.

The broader lifecycle and executor run passed **606 tests**, with 12 overlay
tests unable to mount `fuse-overlayfs` in the test environment (`Operation not
permitted`). Those failures are environmental and do not exercise the new
parallel path. Phase 3 unit tests cover parent-context barrier execution, and
the latest craft-parts overlay integration coverage records the barrier and
concurrent non-overlay segments in commit `b293429d`; unrestricted real
overlay execution remains environment-dependent here.

The Phase 3 result is therefore bounded: the public opt-in API, plan guard,
platform fallback, overlay parent barriers, CLI plumbing, and one real
parallel lifecycle scenario are checked. Apt, source-cache, callback, and
broader plugin hazards remain Phase 4 work, and the model-to-runtime
conformance gap remains open.

### 7.2 Implementation-to-model conformance and drift

The checks above provide complementary evidence, not an implementation
refinement proof:

| Evidence | What was checked | Boundary |
|---|---|---|
| `model/conformance.py` | Real sequencer and `CurrentLifecycle` plans agree for 12 scenarios; two deterministic fixtures also compare stage and prime trees (§3.5). | This is selected serial planner and tree behavior, not a parallel executor trace check. |
| `model/slot_conformance.py` | TLC checks generated model instances from real sequencer plans and the prototype prerequisite algorithm; edge-removal negative controls produce counterexamples (§3.3–3.4). | It checks executions admitted by those model instances, not whether the craft-parts executor produced a model-permitted trace. |
| Prototype and craft-parts execution | Selected serial/parallel results agree, with observed concurrency (§7–7.1). | The real craft-parts comparison is narrow; matching final observations alone does not establish that each scheduling transition is permitted by the model. The prototype failure comparison is prefix-only. |
| Footprint audit | Observed file accesses in selected scenarios fit the declared footprints; a deliberate undeclared read is detected (§3.6, §7). | It covers traced accesses and scenarios, not all possible actions, external effects or ordering. |

No check reported here establishes that actual craft-parts parallel execution
traces refine the proved transition system. The model-to-implementation link
also depends on resource footprints, process isolation, shared caches,
callbacks and other assumptions being valid for the execution under test.

**Proposed drift-detection work, not yet validated:**

1. Define an abstraction mapping from a real immutable plan and runtime events
   to model action identities, footprints, prerequisites and state. Specify
   which events represent model `Start` and `Finish`, which internal steps are
   hidden or stuttering, and how failures and parent-owned barriers map. Use
   plan positions rather than just part/step names to distinguish repeated
   actions. State explicitly which observations the model does not cover.
2. Record the actual plan and executor events for a small real parallel run,
   including dispatch, completion, failures and the reported result. Preserve
   enough ordering information to respect causal relationships; where event
   order is genuinely ambiguous, accept a trace only if some ordering consistent
   with the observations is admitted by the model. Check action uniqueness,
   prerequisite completion, slot limits and the specified drain policy against
   the mapped model behavior. Keep the trace and model inputs on failure.
3. Give this checker a negative control that introduces an early dispatch or
   another known-invalid transition and verify rejection. Compare serial and
   parallel observable results separately, including failure cases under an
   explicit contract; the current model does not cover partial failure writes.
   Continue footprint audits with an undeclared-access control, since matching
   scheduling traces cannot detect undeclared effects on their own.
4. Expand scenarios and schedules, including incremental runs, failure,
   overlays, partitions, packages and plugins where supported. Run the checks
   in craft-parts CI against the implementation revision under test, recording
   the model revision and reproducible inputs. Use fixed and generated cases;
   neither finite testing nor a green CI run proves all executions conform.

The first deliverable is a trace checker for one real run, with an explicit
abstraction mapping and a failing negative control. A deductive implementation
refinement, or equivalent stronger verification, would still be needed to
establish conformance for all executions within its stated assumptions.

### Where we are, in plain terms

Today's craft-parts runs lifecycle actions one at a time. The goal is to let
independent actions run at the same time without changing what a build
produces.

What we have so far:

- Mathematical models of the parallel executor check agreement with serial
  execution for completed actions. The argument is machine-checked on small
  plans, and a TLAPS proof establishes a conditional safety theorem for
  arbitrary plans over a transcription, under the assumptions in §5.1.
  Eventual termination and transition-system refinement remain unproved.
- A separate model of today's lifecycle has been checked against the real
  planner.
- The prototype and the first craft-parts integration execute real projects
  both ways - one action at a time, and with three processes - and the checked
  scenarios agree on their compared results. The prototype's failure comparison
  is limited to the serial prefix (§7); both the prototype and the craft-parts
  two-part integration demonstrate genuine concurrency.
- A tracing check audited observed filesystem accesses in selected projects
  in serial and pool modes; the deliberate undeclared-access control was
  detected (§7).

What is still missing: a formal link between the planner model and the
executor model, coverage of the rest of craft-parts (overlay, packages,
partitions, other plugins), the remaining model assumptions such as failure
partial writes (M1), termination and the equation-level-to-system refinement
gap described in §5.1, and the Phase 4 shared-state safeguards. The slot executor is now integrated
behind an opt-in API, but the evidence is still narrow. The honest summary is
"no difference observed in the cases tested so far", not "proved impossible
to differ".

## 8. Next steps

1. **Extend the craft-parts integration evidence** beyond the Phase 3
   two-part nil-plugin scenario, including differential tests for more
   lifecycle steps and failure cases (A2, M1, M5).
2. **Extend the formal models beyond the current `SlotCore`**:
   model partial writes on failure (M1), prove eventual termination under
   explicit fairness, and connect the equation-level transcription and
   tracker edge proofs to the original transition system and planner. Extend
   the Apalache instances to more plans. The conditional drain failure
   contract is proved in TLAPS as `FailureMain`.
3. **Model the two-phase `CommitPrereq` edges** (§8.9.3) if the manifest-based
   collision check or other atomically published resources are wanted.
4. **Join the planner model and the executor model** (M4) so "same result" is
   checked at the tree level for parallel runs.
5. **Extend the runtime evidence**: the audit in CI over the integration suite,
   cache-dir mappings for A3, and `replan.py` to overlay plans and layer hashes.
6. **Build real execution trace conformance** using the mapping, checker,
   negative control and CI expansion in §7.2. Add generated scenarios to the
   differential harness to detect drift beyond the fixed cases (A2, M4).
