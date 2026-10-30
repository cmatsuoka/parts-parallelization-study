# The DSL: design

The declarative description of the craft-parts lifecycle: what it expresses, how it is
written, how it is compiled, and how the runtime executes it.

Related: [validation.md](validation.md) for how the result is checked, and
[plan.md](plan.md) for the implementation order.

---

## 1. Scope

The DSL describes the **shape** of the lifecycle:

- the steps and their order;
- the dependency rules that lift a part-level dependency into a step-level edge;
- the guard vocabulary and the cascade that turns the state into a decision;
- the resource read/write sets, from which the conflict relation is derived;
- the parallel-safety classification of each resource.

It does **not** describe the effects of a step. Those remain Python: plugins,
scriptlets, `organize_files`, `migrate_files`, apt.

---

## 2. The vocabulary

### 2.1 Resources

Every shared thing the lifecycle touches is a resource with a scope and a mode.

```yaml
resources:
  - {name: part_tree,     scope: part,    mode: private}
  - {name: stage_tree,    scope: project, mode: shared-commutative}
  - {name: prime_tree,    scope: project, mode: shared-commutative}
  - {name: overlay_stack, scope: project, mode: exclusive-ordered}
  - {name: project_vars,  scope: project, mode: write-once}
  - {name: apt_cache,     scope: project, mode: exclusive}
```

The four modes come straight out of the interference inventory in
[`lifecycle/lifecycle.md` §8](../../lifecycle/lifecycle.md#8-shared-resources-and-interference),
and they determine what the scheduler may do:

| Mode | Meaning | Scheduler rule |
|---|---|---|
| `private` | touched by one part only | no constraint |
| `shared-commutative` | several parts, operations commute | may run concurrently **iff** the paths are disjoint |
| `exclusive` | one at a time | a mutex |
| `exclusive-ordered` | one at a time, in a fixed order | a mutex plus an ordering constraint |
| `write-once` | single writer, readable afterwards | a mutex on writes, plus a happens-before edge |

### 2.2 Actions

An action is a named effect primitive with a read set and a write set.

```yaml
actions:
  - {name: pull,  effect: pull,  reads: [],                       writes: [part_tree]}
  - {name: build, effect: build, reads: [part_tree, stage_tree],   writes: [part_tree]}
  - {name: stage, effect: stage, reads: [part_tree],               writes: [stage_tree]}
  - {name: prime, effect: prime, reads: [stage_tree],              writes: [prime_tree]}
```

The read/write sets are the pivot of the whole design: **the conflict relation
between actions is derived from them, not declared separately.** Two actions may run
concurrently only if their write sets do not intersect and neither writes a resource
the other reads.

> **The read/write sets must be generated from the source, not written by hand.**
> They are the model's weakest link: if `stage` is annotated as writing `stage_tree`
> but in fact also mutates `backstage`, the model proves nothing about `backstage`.
> See [validation.md §5](validation.md#5-the-annotation-problem).

### 2.3 Guards

A guard is one of a fixed set of predicates over the lifecycle state. The vocabulary
is derived from the planner's decision cascade in
[`lifecycle/lifecycle.md` §5](../../lifecycle/lifecycle.md#5-the-planner):

| Guard | Meaning |
|---|---|
| `never_ran` | the step has no recorded state |
| `properties_changed` | the step's properties of interest differ from the recorded ones |
| `dependencies_changed` | a dependency's prerequisite step ran after this one, or still needs to run |
| `previous_ran_later` | an earlier step in the same part ran after this one |
| `source_modified` | the part's source changed on disk |
| `overlay_changed` | the overlay stack changed |
| `explicitly_requested` | the step was named on the command line |
| `always` | the fallback |

Each guard maps to a runtime primitive. The set is **closed**: adding a guard means
adding a primitive, which means the model can be updated to cover it.

### 2.4 The guard cascade

Each step has an ordered list of `(guard, outcome)` pairs. The first guard that holds
decides the outcome. This mirrors `_add_step_actions`
(`craft_parts/sequencer.py:143-229`) exactly.

```yaml
guards:
  build:
    - {when: never_ran,           then: run}
    - {when: explicitly_requested, then: rerun}
    - {when: properties_changed,  then: rerun}
    - {when: dependencies_changed,then: rerun}
    - {when: overlay_changed,      then: rerun}
    - {when: previous_ran_later,  then: update}
    - {when: always,              then: skip}
```

The outcomes are the five `ActionType`s: `run`, `rerun`, `update`, `reapply`,
`skip`.

**The order is the rule.** It is not decoration: it decides which outcome wins when
several guards hold at once. The compiler checks that the cascade is *total* (every
path yields an outcome) and *deterministic* (no two branches can both fire).

### 2.5 Dependencies

```yaml
dependencies:
  - {action: build, requires: stage}
```

This is the part-level `after` relation already lifted by
`dependency_prerequisite_step()`. The DSL states the *lifted* form directly, because
the lifting rules depend on the overlay feature and on the ST-158 cases, and those
are exactly the rules that should be stated once, in one place, rather than
re-derived at runtime.

The current implementation's rules are:

| Dependent's step | Prerequisite on the dependency |
|---|---|
| `PULL` | none |
| `OVERLAY` | none |
| `BUILD` | `STAGE` |
| `STAGE` | `STAGE` |
| `PRIME` | `PRIME` |

with the ST-158 exceptions (a dependency that organizes into the overlay requires
`BUILD`, or `OVERLAY`, instead).

---

## 3. Source syntax

YAML, validated by a schema in the style of the existing part specification. The
`craft-grammar` library — which is already part of the Starcraft stack — provides
exactly this kind of pydantic-backed conditional schema, so the DSL fits the house
style and needs no new tooling.

```yaml
version: 1

steps: [pull, overlay, build, stage, prime]

resources:
  - {name: part_tree,     scope: part,    mode: private}
  - {name: stage_tree,    scope: project, mode: shared-commutative}

actions:
  - {name: build, effect: build, reads: [part_tree, stage_tree], writes: [part_tree]}

guards:
  build:
    - {when: never_ran, then: run}
    - {when: always,    then: skip}

dependencies:
  - {action: build, requires: stage}
```

The surface syntax is deliberately small. Should more expressiveness turn out to be
needed, the right move is to **add a vocabulary item**, not to add an expression
language.

---

## 4. The bytecode

Two artefacts, because two different things are compiled.

### 4.1 `lifecycle.bc` — the compiled rules

Shipped with the library, or with the project that overrides them.

```
BLC 1                              ; format version
ABI 3                              ; primitive ABI version

RES 0 part_tree     part    private
RES 1 stage_tree    project shared-commutative

ACT 0 build  effect=build  reads=[0,1]  writes=[0]

GUA 1 never_ran           run
GUA 1 properties_changed  rerun
GUA 1 dependencies_changed rerun
GUA 1 always              skip

DEP 1 build requires 2 stage
```

Sections: header (format and ABI version), resource table, action table, guard
cascades, dependency edges.

### 4.2 `plan.bc` — the compiled plan

Produced per project and per run, from the rules plus the current state.

```
PLAN 0
  ACT pull   part=a
  ACT build  part=a   needs=[stage:a]
  ACT stage  part=a
```

### 4.3 Why a bytecode at all

The lifecycle is dominated by I/O — `apt-get`, compilation, chroot, overlayfs mounts.
Dispatch overhead is nanoseconds against minutes, so **the bytecode is not about
speed**. It buys four things that do matter:

1. **A stable ABI.** The bytecode references effects and guards by identifier; the
   runtime's primitive set is versioned independently of the DSL source.
2. **Compile-time validation**, which is where most of the value is (§6).
3. **One hashable, diffable artefact.** It can be checksummed, cached, and diffed
   when the rules change.
4. **A clean trust boundary.** The runtime never parses DSL source.

**Do not build an optimising compiler.** The compiler sits on the trust path; a
simple, obviously-correct lowerer is better because it can be audited.

---

## 5. The runtime

Two interpreters, mirroring the existing plan/execute divide.

### 5.1 The guard evaluator — serial, during planning

Evaluates the guard cascade for each `(part, step)` against the current state and
produces the plan. Pure: no side effects, no concurrency. This is the *same work* the
`Sequencer` does today, expressed by the DSL's vocabulary instead of by Python code.

### 5.2 The scheduler — concurrent, during execution

Takes the plan, computes the ready set from the dependency and conflict relations,
and dispatches under a semaphore.

**Serial execution is the semaphore size 1.** This matters: the serial behaviour is
then the degenerate case of the parallel one, not a separate code path — which is
exactly what the equivalence proof wants.

The maximum-parallelisation level is the semaphore's capacity:

```
--parallel-parts N        # N = 1 is the current behaviour
```

### 5.3 Readiness

An action is *ready* when:

- every action it depends on has completed, and
- it conflicts with nothing currently running.

Conflict is computed from the read/write sets: two actions conflict if their write
sets intersect, or if one writes a resource the other reads, or if either touches an
`exclusive` resource the other touches.

The relation is **conservative**: over-approximating conflict is safe (less
parallelism); under-approximating it is a correctness bug. The compiler checks that
the relation it derives is at least as strong as the one the annotations imply.

---

## 6. What the compiler checks

These are the real payoff of compiling, and most of them are *safety* checks — failing
to catch one is a correctness bug, not a style issue.

| Check | Why it matters |
|---|---|
| Every referenced resource is declared | An undeclared resource is an unmodelled interference |
| Every effect and guard is in the primitive table | A typo must not silently disable a step |
| The dependency relation is acyclic | T1 — serializability |
| The dependency relation orders **every** interfering pair | T1 *sufficiency* — an acyclic graph is not enough |
| The guard cascade is total | No action may fall through with no outcome |
| The guard cascade is deterministic | Otherwise the plan depends on the evaluation order |
| The outcome set is closed | No outcome may reference an unknown effect |
| The derived conflict relation is at least as strong as the annotations imply | Under-approximating conflict is a race |
| Every step has a guard cascade | Or the step can never be planned |

The last four are the ones most likely to be missed, and the ones that make the DSL
safe to let a user edit.

---

## 7. What the DSL does not replace

- **The overlay.** Its layer stack is ordered and its mount is exclusive; the DSL
  states that constraint, but the semantics stay in the code.
- **The plugins and scriptlets.** Arbitrary user programs.
- **The parts schema.** That is `parts.yaml`, validated by pydantic.
- **The state file format.** The DSL reads it; it does not define it.
