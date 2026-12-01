# The formalization: result, theory, and model

How the craft-parts lifecycle is to be expressed formally, and what has to be proved.

The subject of the model is described in [lifecycle.md](lifecycle.md). The tool is
introduced in [tla-plus.md](tla-plus.md). The resulting plan is in
[parallelization.md](parallelization.md).

---

## 1. The goal, and the scope it implies

The goal is to prove that a **parallel execution** of the lifecycle yields **the same
result** as the **serial execution** — ruling out races and other interleavings that
could change the final result.

Three things have to be pinned down before that is a statement rather than a slogan:

1. **What is the result?** ([§2](#2-defining-the-same-result))
2. **What makes two executions equivalent?** ([§3](#3-the-theory))
3. **Which executions are admissible?** The parallel executor's schedule must be
   constrained by the lifecycle's own dependency rules, not merely by "whatever the
   operating system happens to interleave".

The scope decision in [README.md](README.md#scope-decision) keeps the planner serial.
Its consequence for the model:

- The **plan** (or the dependency relation it encodes) is an **input** to the model,
  not something the model produces. The model takes a precedence relation over actions
  and explores the executions that respect it.
- The planner's obligation is narrow but real: the precedence relation it emits must be
  **acyclic** (T1) and must be **sufficient** — it must order every pair of actions
  that would otherwise interfere.

---

## 2. Defining "the same result"

Proving "the parallel version yields the same result" requires first saying what the
*result* is and what *equality* of results means. This is the **observation model**, and
it is the part most likely to be skipped and most likely to cause the proof to be about
the wrong thing.

### 2.1 The observable result

For a completed lifecycle run:

```
Result := ( stageTree, primeTree, perPartStates, projectVars, exitStatus )
```

where `stageTree` and `primeTree` are the shared filesystem trees, `perPartStates` is
the map `(part, step) → StepState` persisted under `parts/<name>/state/`, and
`projectVars` is the final project-variable map.

### 2.2 The abstraction

Filesystem state must be abstracted to something finite and comparable:

```
AbsTree := Path → Entry
Entry   := (kind, mode, contentDigest, symlinkTarget, xattrs)
```

with `kind ∈ {file, dir, symlink}`.

Note what is **excluded**: inode numbers, hardlink grouping, mtimes, and directory
ordering. This is deliberate and necessary — the parallel version may legitimately use a
different link-versus-copy strategy or produce different mtimes, and those must not
count as "different results".

The `contentDigest` must cover the bytes *and* the metadata the lifecycle actually
manipulates, including the `origin_stage_package` xattr
(`craft_parts/packages/base.py:33`).

### 2.3 The equivalence

Two results are equal iff their abstractions are equal as maps. Because the tree is a
map, the comparison is order-insensitive by construction — which is what makes the
parallel result comparable to the serial one regardless of interleaving.

This abstraction is itself a modelling obligation and belongs in the model as an
explicit function `Obs : RealFS → AbsTree`, because every theorem about "same result"
is a theorem about `Obs`-projections.

### 2.4 The observation problem

The serial lifecycle's result is not obviously canonical. Two features of the current
implementation make the serial result depend on incidental choices:

- the alphabetical part order (§3 of `lifecycle.md`) determines the order in which
  destructive writes land in the shared stage tree;
- `override-stage` / `override-prime` run with cwd in the shared tree, so a user script
  can observe a partially staged tree.

So "the same result" has two candidate readings:

| Reading | Meaning | Consequence |
|---|---|---|
| **R1 — same as today's serial run** | The parallel run must reproduce the exact artefacts of the current implementation, including order-dependent ones. | Conservative; keeps the part-name dependence. |
| **R2 — same as a canonical serial order** | The result must be independent of the tie-break order, i.e. genuinely confluent. | Stronger; allows the parallel version to ignore the alphabetical tie-break entirely. |

R2 is the more useful property, but it is a *different* claim from R1 and may require
behaviour changes (for example, making the stage merge order-independent). This must be
decided before the observation model is fixed, because it changes what the proof is
about.

The slot analysis of
[parallelization.md §8](parallelization.md#8-evaluation-planner-recorded-prerequisites-and-execution-slots)
adopts **R1 against the same plan object** (assumption A6). Conflict edges keep every
conflicting pair in plan order, so a parallel schedule is a linear extension of the
same trace. R2 is not proven; it would need the redesign of §6.

---

## 3. The theory

### 3.1 T1 — serializability (a graph property)

Build the **precedence graph** `G = (V, E)`:

- `V` = the actions actually executed.
- `E` = happens-before edges, of three kinds:
  1. **Step edges** — within a part: `p.PULL → p.OVERLAY → p.BUILD → p.STAGE → p.PRIME`.
  2. **Dependency edges** — from `after` via `dependency_prerequisite_step()`:
     `p.STAGE → q.BUILD` (or `p.BUILD → q.BUILD` / `p.OVERLAY → q.BUILD` in the ST-158
     overlay cases).
   3. **Conflict edges** — inferred from the resources an action reads and writes. Every
      conflicting read/write, write/read, or write/write pair needs either a precedence
      edge or a proof that the two operations commute. Non-commuting pairs are oriented
      using the serial baseline.

A parallel schedule is **conflict-serializable** iff `G` is acyclic.

*Proof sketch:* acyclicity gives a topological order; that order is a legal serial
lifecycle order because it respects step edges, dependency edges and conflict edges.

T1 is *cheap and static*: the graph can be computed from the parts specification plus
the planned actions, and acyclicity can be checked without running anything.

### 3.2 T2 — order-insensitivity (a commutativity property)

T1 says the parallel schedule corresponds to *some* serial order. To conclude "the same
result as the serial version", the result must also be *independent of the order in
which independent actions are performed*.

Formally: for any two actions `a`, `b` that are **independent** (they have no read/write,
write/read, or write/write conflict, and they touch disjoint private resources), we need

```
state(a ; b) = state(b ; a)
```

This is the **diamond property** for the step relation. Together with termination (the
lifecycle always terminates — every action is a bounded filesystem operation), it gives
**local confluence ⇒ confluence** (Newman's lemma): every maximal execution from a
given state reaches the same normal form.

**The current implementation does not satisfy T2** for the stage/prime steps, because
`migrate_files()` is destructive (`unlink` then `link`) and the collision check is
advisory. T2 therefore drives *redesign requirements* on the parallel version:

- **STAGE**: give each part its own staging tree; the shared stage tree becomes the
  result of a **merge** step. A merge of disjoint path sets is a pure union and hence
  commutative — T2 then holds by construction, conditional on the collision check
  passing.
- **PRIME**: cannot be a simple merge of per-part stage outputs. A part's `prime-files`
  selects paths from the shared stage tree, including paths staged by another part. It
  must instead select from a stable shared-stage snapshot, followed by a merge of the
  selected outputs, or retain a serial shared-tree phase.
- **Overlay**: T2 cannot hold — the stack is ordered by construction. The honest
  statement is that overlay parts are *not* parallelisable, and the model must encode
  that as a hard constraint rather than pretend otherwise.
- **Project variables**: T2 cannot hold for concurrent writes. Either namespace them per
  part, or route all writes through a single serialised commit point.

> **Scope of T2 under conflict-ordered execution.** T2 is needed only for pairs that
> the executor may reorder. Suppose the precedence relation contains every conflicting
> pair, oriented as in the plan (edge kind 3 of §3.1, with no "proof that they commute"
> exceptions). Then every reorderable pair is non-conflicting by construction, and T2
> for those pairs follows from footprint soundness alone. This is Mazurkiewicz trace
> equivalence. The redesign bullets above are then needed only to make `STAGE` and
> `PRIME` *concurrent*, not to make the executor correct. See
> [parallelization.md §8](parallelization.md#8-evaluation-planner-recorded-prerequisites-and-execution-slots).

### 3.3 The corollary

```
T1 (every parallel schedule is conflict-serializable)
  ∧ T2 (the lifecycle is confluent on independent actions)
  ⟹ every parallel execution yields the same result as the serial execution
```

### 3.4 The TLA+ encoding

The two theorems are not checked separately — they are discharged together by a single
TLC check on a **terminal-state invariant**.

The model has three parts:

- **The parallel specification** — the lifecycle as a transition system, with any
  enabled action allowed to fire. This is the same transition system for the serial and
  the parallel implementation; the serial one is the subset of behaviours that follow
  the plan order.
- **A pure fold over the plan** — `Canonical == ApplyPlan(Plan, initial)`. This computes
  the serial result with no concurrency in it, and is the reference against which the
  parallel execution is compared. Keeping it as a fold rather than as a second
  execution keeps the serial semantics in exactly one place.
- **The invariant** — `done => obs = Canonical`. Every parallel execution must end in
  the serial result.

This is checked in one TLC run. If it fails, TLC produces a counterexample trace: two
actions that did not commute, in an order the serial implementation never produces.
That trace *is* the race, and it is the artefact this whole exercise exists to be able
to produce.

The mechanism is validated end to end on the checked minimal example in
[model/](model/README.md): with the two parts staging to **disjoint** paths the
invariant holds across all nine reachable states; with them staging to the **same**
path — the collision case — TLC reports the violation with a trace showing the last
writer winning.

> **A note on TLC's refinement checking.** It is tempting to express the goal as
> `Spec_Parallel => Spec_Serial` and use TLC's refinement mode. That does not work
> here, and the reason is worth recording. TLC's refinement check is *behaviour
> inclusion*: it compares whole behaviours, step by step. The parallel execution
> genuinely visits intermediate states the serial one never visits — after `Build(P2)`
> the state is `built = {P2}`, which the plan order `Build(P1), Stage(P1), Build(P2),
> Stage(P2)` never produces. Adding a `VIEW` does not rescue it: the projection
> collapses TLC's state exploration, and the same configuration was observed both
> reporting a spurious deadlock and *passing vacuously* against a deliberately wrong
> expected result. Both were tried on the minimal example; see
> [tla-plus.md §3.3](tla-plus.md#33-refinement-checking--and-a-caveat).
>
> The terminal-state invariant avoids the problem entirely, because it asks the right
> question — "do all interleavings agree on the *result*?" — rather than the wrong one
> — "do all interleavings produce the same *sequence of states*?".

The theory of §3.1 and §3.2 is what *justifies* the invariant: T1 says every execution
is serializable, T2 says all serializations agree on the result, therefore every
execution ends in the canonical result. The model checks the conclusion; the theory
explains why the conclusion follows.

---

## 4. Candidate formalisms

| Approach | Models concurrency? | Refinement story? | Tooling | Verdict |
|---|---|---|---|---|
| **TLA+** (+PlusCal) | Yes — first-class | Yes — refinement checking is built in | TLC, TLAPS, Apalache | **Primary choice.** The problem *is* a refinement problem. |
| **Petri nets / workflow nets** | Yes | Weak | Tina, Snoopy, pyeda | Secondary — good diagram of the step lattice and dependency DAG; weak on "same result". |
| **Alloy** | No (bounded traces) | No | Alloy Analyzer | Secondary — ideal for the **static** conflict relation and T1 over all specs. |
| **Promela / SPIN** | Yes | Weak-ish | SPIN | Optional cross-check on the executor. |
| **Event-B / Rodin** | Yes | Yes (refinement calculus) | Rodin | Too heavy for a Python codebase; tooling friction. |
| **K / Opal** | Yes (rewriting) | Equational | Opal | Highest proof power, highest barrier; can't realistically model this Python. |
| **Grammar (EBNF/ANTLR/CFG)** | No | No | ANTLR, Lark | Right tool for the **input language** (the parts schema), not for the lifecycle semantics. Already covered by pydantic. |
| **Type/effect systems** | Partially | No | — | Useful as an *implementation-side* discipline — effect annotations on step handlers marking which resources they touch — but not a proof of equivalence. |

**Grammar deserves a specific note.** A grammar describes a *language* — here, the parts
YAML schema. That is genuinely useful and complementary: a grammar for `parts.yaml`
would let you reason about the space of *specifications* rather than the space of
*executions*. But a grammar cannot express "these two steps commute", so it cannot carry
the concurrency proof on its own. The right split is:

- **Grammar** → the static syntax of the parts specification (what inputs exist).
- **TLA+ state machine** → the dynamic semantics of the lifecycle (what those inputs do).

If a single formalism is wanted, TLA+ is the one that covers the goal.

**Why TLA+ specifically, for this project:**

1. The problem is a *refinement* problem, and TLA+ has a native, mechanizable notion of
   it.
2. The lifecycle is a *concurrent state machine* with a planner/executor split, shared
   resources, and liveness obligations — TLA+'s home ground.
3. TLC explores **all interleavings** of the enabled actions — precisely the thing that
   needs exploring.
4. The model can be conformance-tested against the Python, so it cannot silently drift
   from the implementation.
5. The tooling is scriptable and CI-friendly: `tla2tools.jar` plus a JDK (Java 25 is
   present in this environment) needs no special infrastructure.
6. The static parts can be lifted into Alloy for exhaustive schema-level reasoning, and
   the lifecycle rendered as a Petri net for the documentation.

**Secondary: Alloy** for T1. The precedence graph is a relation over parts and steps;
Alloy's relational logic is a natural fit, and its bounded-model approach can prove
acyclicity for *all* parts specifications up to a chosen size, rather than only for
tested ones. This is a genuinely stronger guarantee than testing concrete
specifications.

**Secondary: a Petri net** of the lifecycle (places = `(part, step)` nodes, transitions =
actions) is the right artefact for the *documentation* — it renders as the lifecycle
diagram — and gives a visual check on the dependency DAG and on deadlock-freedom of the
relaxed schedule.

---

## 5. The layered model

The model should be layered so that each layer is independently checkable, and so that
the layers that are cheapest to verify carry the most weight.

```
Layer 0  Vocabulary        Parts, Steps, Actions, Resources, Dependencies
                          (the "ontology" of the lifecycle)
   │
Layer 1  Static structure  The step lattice, the part order, the dependency graph,
                          the resource-interference relation, the precedence graph
                          ── checked with Alloy / plain graph algorithms
   │
Layer 2  Serial semantics  The executor as a transition system over the shared
                          resources, with the plan order as the scheduler
                          ── checked with TLC (safety + liveness)
   │
Layer 3  Parallel semantics The same variables, with any enabled action allowed
                          ── checked with TLC (interleaving exploration)
   │
Layer 4  Canonical result  The pure fold over the plan that computes the serial
                          result, and the convergence invariant that every parallel
                          execution must satisfy
                          ── checked with a TLC invariant check
   │
Layer 5  Conformance       Executable trace comparison between the TLA+ model and
                          the Python implementation (see §7)
                          ── checked with Hypothesis-based differential testing
```

### 5.1 Layer 0 — the vocabulary

One shared vocabulary, generated from the Python source where possible so the two cannot
drift:

- `Steps = {PULL, OVERLAY, BUILD, STAGE, PRIME}` — mirrors `craft_parts/steps.py:28-47`.
- `stepPrecedes(s, s')` — mirrors `previous_steps()`/`next_steps()`.
- `dependencyPrerequisiteStep(step, part, dependency)` — mirrors
  `craft_parts/steps.py:89-114`. **This function is the single most important thing to
  transcribe faithfully**, because it defines the cross-part edges.
- `Resources` — the inventory from `lifecycle.md §8`, with each resource tagged
  `private | shared-ordered | shared-exclusive | shared-commutable`.
- `actionReads(a)` / `actionWrites(a)` — the read/write sets. This is the pivot of the
  whole model: the conflict relation is *derived* from these sets rather than
  hand-maintained.

A valuable artefact here would be an **extraction script** that reads
`craft_parts/executor/part_handler.py` and produces the read/write sets per step.
Failing that, the sets should be written down explicitly in the model and
conformance-tested (§7).

### 5.2 Layer 1 — the static structure

The layer-1 artefact is a **graph**, and it is the most immediately useful output of the
whole exercise: it tells you, for a given project, *which actions may be parallelised
and which may not*.

Nodes: `(part, step)` pairs, plus special nodes for project-global actions (install
build packages, cut build slices, install overlay packages).

| Edge kind | Source | Meaning |
|---|---|---|
| step | `p.s → p.next(s)` | intra-part order |
| dependency | `p.prereq → q.step` | from `after` via `dependency_prerequisite_step()` |
| data | `w → r` | `w` writes a resource that `r` reads |
| exclusive | `a ↔ b` | `a` and `b` touch an exclusive resource |

The **conflict graph** (an edge where two actions interfere in a non-commuting way) is
what determines the parallelisable sets. The layer-1 deliverable is a report:

```
parallelizable:  PULL(a) ∥ PULL(b)          # disjoint private dirs; shared apt cache
                  BUILD(a) ∥ BUILD(b)        # only if neither sees the overlay and
                                             #   neither organizes to the overlay
not parallelizable:
                  OVERLAY(a) ∥ OVERLAY(b)    # exclusive mount, ordered stack
                  STAGE(a) ∥ STAGE(b)        # shared tree, destructive write
                  PRIME(a) ∥ PRIME(b)        # shared tree
```

### 5.3 Layer 2 — the serial semantics

A TLA+ module with:

**Variables**

```
planState   : [Parts -> [Steps -> PlanStatus]]   -- NotRun | Run | Dirty | Outdated | ...
serials     : [Parts -> [Steps -> Nat]]          -- the logical clock
stageTree   : AbsTree                            -- abstract, not the real FS
primeTree   : AbsTree
vars        : [String -> String]                 -- project variables
```

**Actions** — one per planner outcome (`RUN`, `RERUN`, `UPDATE`, `REAPPLY`, `SKIP`) and
one per executor step, so that the planner/executor split is explicit.

**The serial constraint**: only the next action in the plan order is enabled.

### 5.4 Layer 3 — the parallel semantics

The *same* variables, with the serial constraint replaced by "any action whose
predecessors in the layer-1 graph have completed is enabled".

The interesting part is what the model must *not* abstract away: the shared resources.
The `stageTree` variable is shared, and the `STAGE` action mutates it destructively
(unlink-then-link). TLC will then find the interleavings that break T2 — which is
exactly the point. The model should be written to *demonstrate* the failure first, then
be refined (by the restructuring in [parallelization.md §6](parallelization.md#6-redesign-requirements-the-proof-forces))
until it holds.

### 5.5 Layer 4 — the canonical result and the convergence invariant

The central artefact. Rather than a refinement mapping between two transition systems
(which, as [§3.4](#34-the-tla-encoding) explains, TLC's refinement mode does not
express cleanly for this problem), layer 4 establishes the *canonical result* and the
invariant that every parallel execution must reach it.

**The canonical result** is computed by a **pure fold over the plan**:

```
Canonical == ApplyPlan(Plan, initial)
```

where `ApplyPlan` is a recursive operator that applies each planned action's effect to
the abstract resources, in plan order. It contains no concurrency, no scheduling and no
interleaving — it is the serial semantics, written once.

**The convergence invariant** is then:

```
Converges == done => obs = Canonical
```

where `done` is set when the last planned action completes, and `obs` is the observation
of the abstract resources.

The relationship to T1 and T2 is:

- T1 (serializability) is what makes a *linearisation* of any parallel execution
  exist; it is checked statically on the precedence graph (layer 1) and by Alloy.
- T2 (order-insensitivity) is what makes all linearisations agree; it is what the
  convergence invariant *concludes*, and its failure modes are exactly what TLC's
  counterexample traces exhibit.

In practice the two are entangled: the model states the invariant, TLC searches for a
violation, and a violation is simultaneously a demonstration that T2 fails for that
resource class and a concrete race trace.

### 5.6 Layer 5 — conformance to the code

See [§7](#7-keeping-the-model-tied-to-the-code).

---

## 6. Proof obligations

| # | Obligation | How it is discharged | Layer |
|---|---|---|---|
| O1 | `dependencyPrerequisiteStep` in the model equals the Python function | Conformance test over the step × dependency-kind matrix | 0/5 |
| O2 | The precedence graph of any plan is acyclic | Alloy, bounded over all specs; TLC on concrete specs | 1 |
| O3 | The precedence graph *orders every interfering pair* (sufficiency, not just acyclicity) | Derived from the read/write sets; Alloy | 1 |
| O4 | Independent actions commute (diamond property) | T2; per-resource-class lemmas; TLC counterexample search | 3/4 |
| O5 | The canonical result computed by the plan fold equals the serial implementation's result | Trace conformance: run the serial implementation, compare against `ApplyPlan` | 4/5 |
| O6 | Every parallel execution ends in the canonical result (`done => obs = Canonical`) | TLC invariant check | 4 |
| O7 | Parallel and serial produce equal observations | O5 ∧ O6 | 4 |
| O8 | The lifecycle terminates (no deadlock, no infinite plan) | TLC liveness check | 2/3 |
| O9 | The parallel executor realises exactly the planned schedule — no action runs before its prerequisites, and no action is skipped | Trace conformance between the executor and the model | 5 |
| O10 | No regression for existing projects | The existing craft-parts test suite must pass unchanged (backwards compatibility is a hard requirement) | — |
| O11 | Footprint soundness: every action's declared read and write sets over-approximate what it touches | Extraction from `part_handler.py`; filesystem-access audit of the integration suite; differential `N = 1` versus `N > 1` tests | 0/5 |
| O12 | One slot reproduces the plan order exactly; the drain policy stops at the serial run's first failure (that action has failed; all earlier actions completed) | TLC (`SerialTrace`, `SameFailure` in `SlotExecutor.tla`) | 3 |

Under the slot executor of
[parallelization.md §8](parallelization.md#8-evaluation-planner-recorded-prerequisites-and-execution-slots),
O2 holds by construction, because every prerequisite points backwards in the plan. O3
reduces to O11, and O4 is needed only for non-conflicting pairs, where it also follows
from O11. `SlotExecutor.tla` checks O6 per quiescent state, not only at termination.
It does this over the reads-from relation, so the check is independent of what the
actions compute.

**O5 is new and it is load-bearing.** The convergence invariant O6 is only meaningful
if `Canonical` really is *the serial result*. That is a separate claim, and it is
checked by conformance: run the real serial implementation over the same inputs and
compare its observation with `ApplyPlan`'s. If the two disagree, the model is measuring
against the wrong baseline and O6 would pass vacuously.

**O9 has changed meaning** under the scope decision. It used to be "the parallel version
produces the same *plan* as the serial one" — that obligation disappears, because the
planner is unchanged and single-threaded. It is now "the parallel executor realises the
plan faithfully": every action in the plan runs exactly once, no action runs before its
prerequisites, and none is dropped. That is a property of the *executor*, and it is
checkable by trace conformance rather than by the model.

O2 and O3 are the planner's obligations. Note that O3 is the one most likely to be
missed: an acyclic graph is not enough — the graph must also order every pair of
actions that would otherwise interfere, or the executor will produce a legal but wrong
schedule.

---

## 7. Keeping the model tied to the code

The single largest risk in a formalisation effort of this kind is that the model
describes the *intended* lifecycle rather than the *implemented* one, and the proof then
proves something about a system that does not exist. Mitigations, in order of
importance:

1. **Derive Layer 0 from the source.** The step lattice and the prerequisite-step
   function are small and stable; transcribing them mechanically (or generating them)
   removes a whole class of drift.
2. **Extract the read/write sets.** This is the highest-value extraction: the
   interference relation is the crux of the model, and hand-maintaining it will rot. An
   analysis of `part_handler.py` that records, per step, which trees are read and which
   are written would keep Layer 1 current.
3. **Trace conformance for every CI run.** Cheap, and catches "the code changed and the
   model didn't" immediately.
4. **Differential testing as the workhorse.** This is the empirical counterpart of the
   proof and, in practice, catches more real bugs than the proof does — it should be the
   safety net under the model, not a replacement for it.

---

## 8. What the model cannot cover

Honesty about the limits is part of the deliverable. TLA+ describes the lifecycle
completely *as an algorithm over abstract resources*. The following are covered only as
**contracts**, and are validated by differential testing rather than by the model:

| Not modelled | Represented as | Validated by |
|---|---|---|
| Filesystem contents, file bytes, `pkg-config` fixups | The `Obs` abstraction | Differential testing |
| Overlayfs mount, whiteout and visibility semantics | A contract: exclusive mount, ordered stack | Differential testing |
| `chroot`, apt, dpkg, snapd | A contract: prologue barrier, host-global | Integration tests |
| The contents of user scriptlets (`override-*`) | Opaque actions | Differential testing |
| The real cost of an action (what "slow" means) | Not represented — the model says nothing about performance | — |

Attempting to model overlayfs or apt inside TLA+ would produce a model of a system that
does not exist, and a proof about it would be worthless. The discipline is: model the
control structure and the interference exactly; state the environment's contracts
explicitly; validate the contracts empirically.
