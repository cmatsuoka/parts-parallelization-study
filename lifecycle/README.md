# craft-parts lifecycle: formalization and parallelizability

Investigation notes for expressing the `canonical/craft-parts` parts lifecycle in a
formal definition language, and for using that definition to justify a parallel
implementation of the lifecycle.

| | |
|---|---|
| Status | Initial investigation. No implementation yet. |
| Date | 2026-10-30 |
| Subject | `canonical/craft-parts` @ `9eab0954` (branch `work/CRAFT-5309-fail-to-organize-directory`) |
| Goal | Prove that a parallel execution of the lifecycle yields the same result as the serial one. |

---

## Headline conclusions

**The lifecycle.** `craft-parts` is a two-phase system. A *planner*
(`craft_parts/sequencer.py`) turns the parts specification plus on-disk state into a
**total order** of `Action` objects; an *executor* (`craft_parts/executor/executor.py`)
runs that list one action at a time.

**The obstacle is shared state, not the step structure.** Parts interact through a small
number of *project-wide* resources: the shared stage tree, the shared prime tree, the
shared backstage tree, the overlay layer stack, project variables, the host package
manager, and shared caches. Most of the part-to-part interference flows through exactly
one of them: the **shared stage tree**, which every part's `BUILD` step *reads* (it is
on the compiler/linker/`pkg-config` search path,
`craft_parts/executor/environment.py:101`) and every part's `STAGE` step *writes*.

**The right theory is linearizability + confluence**, and the goal decomposes into two
theorems:

- **T1 (Serializability).** Every parallel schedule is *conflict-serializable*: the
  precedence graph over the executed actions is acyclic, so the schedule can be
  linearized into a legal serial lifecycle run. A graph property — cheap and static.
- **T2 (Order-insensitivity).** The lifecycle's result is invariant under reordering
  actions that are pairwise independent. Equivalently: the lifecycle is *confluent* on
  independent actions.

T1 ∧ T2 gives the goal. **T2 is where the current implementation fails**, and it fails
instructively: `STAGE` and `PRIME` are not order-insensitive today, because
`migrate_files()` does `dst.unlink()` then `link_or_copy()` into a shared tree
(`craft_parts/executor/migration.py:110-128`). Running STAGE *concurrently* requires
*per-part staging trees plus a pure-union merge*. PRIME must select from a stable
shared-stage snapshot, rather than simply merging per-part staged outputs. A parallel
executor that keeps conflicting actions in plan order doesn't need T2 for them, and
so doesn't need this redesign (see below). The redesign only buys extra parallelism.

**The right tool is TLA+** (with PlusCal for the algorithm-level description), because
the question is a *refinement* question and TLA+ makes such properties mechanizable.
The mechanism is not the obvious one — TLC's refinement-checking mode compares whole
behaviours, and the parallel execution genuinely visits states the serial one never
does — so the property is expressed as a **convergence invariant**: compute the serial
result as a *pure fold over the plan*, and check that every parallel execution ends
there. This is validated end to end on a worked example in [model/](model/README.md).
See [tla-plus.md](tla-plus.md) for an introduction and
[formalization.md](formalization.md) for the evaluation of the alternatives.

**The overlay is a negative result.** The overlay layer stack is an *ordered stack* with
an *exclusive* mount point. It cannot be parallelised across parts without changing
what an overlay is.

**Planner-recorded prerequisites with execution slots work, if the prerequisites
include conflict edges.** In this design, the planner stays unchanged, annotates each
action with its prerequisites, and an executor with `N` slots dispatches against them.
`N = 1` reproduces today's run exactly, and `N > 1` reaches the same result, with or
without overlay. This holds only if the prerequisites include every earlier action the
action *conflicts* with through a shared resource. The `after` and step-lattice edges
that the sequencer knows today aren't enough: TLC finds a race in each of the overlay
and no-overlay cases. With conflict edges, no stage/prime redesign is needed for
correctness. `STAGE`, `PRIME` and `OVERLAY` simply stay in plan order. Without
the conflict edges, three of the five races found would produce a *successful* run with
a different result: an incomplete prime tree, binaries built against a different stage
tree, or a wrong overlay stack. Two of those would be persisted in step state
([§8.7.3](parallelization.md#873-what-the-races-would-do)).

**The model is only as good as its footprint table, and the first table was wrong.** A
system-call audit of real runs found two kinds of access the table missed. Every step's
environment reads the stage dir, and a `RERUN` cleans the shared stage and prime trees.
TLC had passed every scenario with the wrong table. Both are fixed and the checks re-run.
A second check confirmed that a parallel run's state-file order doesn't change the next
plan. The remaining unverified assumptions are listed in
[assumptions.md](assumptions.md).

**More overlap between steps needs an opt-in mode.** The fence that matters is that
every build reads the whole shared stage tree. Under today's semantics that's a real
data dependency. An opt-in `strict-deps` mode removes it: each build sees only its
dependencies' stage trees, enforced through a private view. That lets `STAGE` overlap
unrelated `BUILD`s, and it's model-checked on the same real plans. In the `waves`
scenario, the critical path drops from 54 to 32, or to 28 with per-part prime trees
([parallelization.md §8.9](parallelization.md#89-tightening-the-footprints-so-that-different-steps-overlap)). See
[parallelization.md §8](parallelization.md#8-evaluation-planner-recorded-prerequisites-and-execution-slots)
and [model/SlotExecutor.tla](model/SlotExecutor.tla).

---

## Scope decision

**Planning stays fully serial. Execution is what gets parallelised.**

Planning is cheap — it is decision-making over in-memory state, not I/O — so there is no
benefit to parallelising it, and parallelising it would add a proof obligation (the
planner is order-sensitive, see [lifecycle.md §5](lifecycle.md#5-the-planner)) for no
gain.

The scope therefore is:

| Phase | Treatment |
|---|---|
| **Planning** | Remains a serial, single-threaded algorithm. It *may* change its **output** — from a total order of actions to a partial order (a DAG) plus a per-action readiness predicate — but its *computation* stays serial. |
| **Execution** | Parallelised. This is where the time goes, and this is where the proof obligations live. |

Consequences for the proof obligations:

- The obligation "the parallel version produces the same *plan*" (formerly O9) largely
  evaporates: the planner is unchanged and single-threaded, so it trivially produces the
  same plan.
- What remains is the obligation that the planner emits an **acyclic** precedence graph
  (T1), and that the executor's concurrent realization of it is confluent (T2).
- The *plan* becomes an **input** to the parallel model rather than something the model
  produces. The model must therefore take the plan — or the dependency relation it
  encodes — as a parameter.

---

## Documents

| Document | Contents |
|---|---|
| [lifecycle.md](lifecycle.md) | The lifecycle as implemented: the two phases, the step lattice, the part order, the dependency relation, why it is serial, and the shared-resource inventory. Ends with an index of code references. |
| [formalization.md](formalization.md) | Defining "the same result", the T1/T2 theory, the evaluation of candidate formalisms, the layered model, and the concrete proof obligations. |
| [tla-plus.md](tla-plus.md) | A brief introduction to TLA+: what it is, how a specification is structured, what TLC does, and how the constructs map onto the craft-parts lifecycle. |
| [model/](model/README.md) | A checked minimal TLA+ model of the lifecycle's essential shape, with instructions for running it and what it validates. |
| [assumptions.md](assumptions.md) | Known problems and the assumptions the parallel-execution result relies on, with the verification status of each: the footprint audit by system-call tracing, and the state-ordering check. |
| [verification-report.md](verification-report.md) | What has been checked, with which tool, and the result: every TLC result re-run from the current tree, the Apalache inductive-invariant check, what each check establishes, and what remains. |
| [parallelization.md](parallelization.md) | What can be parallelised and what cannot, the execution roadmap, the redesign the proof forces, and the open questions. |
| [../validation/dsl/](../validation/dsl/README.md) | The declarative lifecycle DSL: design, validation strategy, and implementation plan. |

Read in order: `lifecycle.md` (the subject) → `tla-plus.md` (the tool) →
`formalization.md` (the model) → `parallelization.md` (the plan) → `assumptions.md` (what it rests on).

---

## Tooling

| Tool | Purpose | Notes |
|---|---|---|
| **TLA+** (`tla2tools.jar`) | Specification language | Needs a JDK — Java 25 is present in this environment |
| **TLC** | Model checker: interleaving exploration, invariant and liveness checking, refinement checking | Ships inside `tla2tools.jar`; verified working here against the minimal model |
| **Apalache** | SMT-based model checker; symbolic execution, inductive invariants | Needs Z3; covers cases TLC cannot reach |
| **TLAPS** | Deductive proof assistant for TLA+ | Needs eprover/veriT/Z3; heavy setup |
| **Alloy Analyzer** | Static precedence/conflict relation, exhaustive over the parts schema | Standalone JAR |
| **Hypothesis** | Differential testing of serial vs parallel execution | Already a craft-parts test dependency (`pyproject.toml:42`) |

Network access to the TLA+ and Alloy release pages works from this environment, so the
tooling can be fetched and pinned.

---

## Status and next steps

| Step | Status |
|---|---|
| Investigation of the implemented lifecycle | Done — [lifecycle.md](lifecycle.md) |
| Representation strategy and formalism selection | Done — [formalization.md](formalization.md) |
| TLA+ primer | Done — [tla-plus.md](tla-plus.md) |
| Validated minimal model of the interference | **Done** — [model/](model/README.md) |
| TLA+ model of the **current** implementation, conformance-tested against the real sequencer | **Done** — [model/](model/README.md) |
| Evaluation of planner-recorded prerequisites with execution slots, with a TLA+ model over real plans | **Done** — [parallelization.md §8](parallelization.md#8-evaluation-planner-recorded-prerequisites-and-execution-slots), [model/SlotExecutor.tla](model/SlotExecutor.tla) |
| Prototype prerequisite algorithm over real sequencer plans, model-checked per plan (22 scenarios, overlay on and off) | **Done** — [model/slot_conformance.py](model/slot_conformance.py), [parallelization.md §8.7.1](parallelization.md#871-conformance-against-the-real-sequencer) |
| Prerequisites computed inside the real sequencer (`PrerequisiteSequencer` prototype in `../prototype/`, 55 tests), checked by the harness on 22 scenarios × 3 tiers | **Done** — [parallelization.md §8.4](parallelization.md#84-how-the-planner-computes-the-prerequisites), [§8.7.1](parallelization.md#871-conformance-against-the-real-sequencer) |
| Opt-in footprint tiers for cross-step overlap (`strict-deps`, `per-part-prime`) | **Modelled and checked** — [parallelization.md §8.9](parallelization.md#89-tightening-the-footprints-so-that-different-steps-overlap); not implemented in an executor |
| Footprint audit by system-call tracing (A1), state-file ordering check (S1) | **Partly done** — [assumptions.md](assumptions.md); two footprint errors found and fixed |
| Upstreaming into `craft_parts.Sequencer`; a slot executor prototype | Not started |
| Layer-0 vocabulary, transcribed from the source | Not started |
| Layer-1 precedence/conflict graph, computed statically | Partly done — from the §8.4 footprint table, for real plans (`slot_conformance.py`); footprints not yet extracted from the source |
| Layer-2/3 serial and parallel TLA+ specifications | Partly done — `SlotCore.tla` at the abstraction of resources and reads-from; the tree-level semantics of `CurrentLifecycle.tla` are not yet joined to it |
| Layer-4 canonical-result fold and convergence invariant | Done at the reads-from abstraction — `Fold`, `QuiescentConverges`, `Converges` in `SlotCore.tla` |
| Layer-5 conformance against the Python implementation | Not started |
| Every TLC result re-run from the current tree | **Done** (2026-12-22) — [verification-report.md §3](verification-report.md#3-checks-re-run-on-2026-12-22) |
| Apalache inductive-invariant check of the general theorem's shape | **Done** for base, overlay and failing-action instances, with failing negative controls and a failure-reachability witness — [verification-report.md §5](verification-report.md#5-apalache-an-inductive-invariant-check) |
| TLAPS proof of the general theorem and drain failure contract | **Safety proved for a `SlotCore` transcription** — 1004 obligations under `Sufficient`, `PlanRes`, `Fails \subseteq 1..N` and `PrereqBackward`. Companion modules prove equation-level transcription bridges, sparse-edge sufficiency and progress lemmas; eventual termination, tracker correspondence and transition-system refinement remain open — [verification-report.md §5.1](verification-report.md#51-tlaps-the-parametric-proof-module) |

Before any of the modelling work starts, the open questions in
[parallelization.md §7](parallelization.md#7-open-questions) should be settled — in
particular what "the same result" is measured against, because the answer changes the
observation model and therefore the whole proof. §8 proposes answers to questions 1–3:
R1 against the same plan object, the drain failure policy, and serial `STAGE`/`PRIME`.
