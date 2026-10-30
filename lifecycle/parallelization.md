# Parallelizing the execution of the lifecycle

What can be parallelised, what cannot, and what the proof forces us to change.

The scope decision in [README.md](README.md#scope-decision) is: **planning stays
serial, execution gets parallelised.** This document works within that scope.

---

## 1. What the serial schedule is, and what it over-constrains

The planner emits a **total order** of actions. Its shape is fixed by the step-major
loop (`craft_parts/sequencer.py:114-123`):

```
PULL(a) PULL(b) PULL(c) | OVERLAY(a) OVERLAY(b) | BUILD(a) BUILD(b) | STAGE(a) STAGE(b) | PRIME(a) PRIME(b)
```

with dependency steps spliced in recursively, so that `after: [p]` produces
`BUILD(p) STAGE(p) BUILD(q)`.

Two properties of this schedule are *conventions* rather than requirements:

1. **The barriers.** The rule "all `PULL`s, then all `OVERLAY`s, then all `BUILD`s…"
   is stronger than the dependency relation demands. With `after` edges, `q.BUILD` needs
   only `p.STAGE` — not "all parts staged".
2. **The tie-break order.** The alphabetical part order
   (`craft_parts/parts.py:1351-1399`) is arbitrary and carries no semantics.

What *is* required is the **precedence relation**: the partial order over actions
implied by the step lattice, the `after` dependencies, and the data dependencies through
the shared resources. A parallel executor needs that partial order — nothing more.

So the planner's minimal change is to emit the partial order rather than the total
order, and the executor's job is to realise it concurrently while preserving the
result.

---

## 2. The parallelisable sets

Derived from the resource-interference inventory in
[lifecycle.md §8](lifecycle.md#8-shared-resources-and-interference). "Safe" here means
*provably commuting*, not merely *probably fine*.

| Step phase | Parallel across parts? | Condition | Blocker |
|---|---|---|---|
| `PULL` | **Yes**, with fixes | Parts are independent; the sources are separate | Shared apt stage-cache is destructively rebuilt (`apt_cache.py:153-182`); shared source cache is a TOCTOU (`sources/cache.py:44-52`) |
| `OVERLAY` | **No** | — | Exclusive mount point; ordered layer stack; layer hash chain over the global part order (`overlay_manager.py:100-138`) |
| `BUILD` | **Yes**, with conditions | Neither part sees the overlay; neither organizes to the overlay; neither uses build slices; no `after` edge (direct or transitive) between them | Shared stage dir is read during `BUILD` (`environment.py:101`) — safe only while no `STAGE` is running; `os.chdir` race (`part_handler.py:1457`) |
| `STAGE` | **Not as implemented** | — | Shared tree; destructive `unlink` + `link` (`migration.py:110-128`); collision check is a racy pre-flight, not a lock |
| `PRIME` | **Not as implemented** | — | Shared prime tree; same destructive migration |
| Prologue / epilogue | **No** | — | Host-global: package installation, build-slices cutting, overlay base packages |

Two of these deserve emphasis:

- **`BUILD` is the win.** It is where the time goes, and it is the phase with the most
  parallelism available — most projects have many parts and few `after` edges.
- **`STAGE`/`PRIME` are blocked by the *implementation*, not by the semantics.** The
  semantics (union of per-part content into a shared tree) are commutative. The
  implementation is not, because it writes destructively into a shared tree. Fixing
  that is a redesign, and the proof tells us exactly what the redesign must look like
  ([§6](#6-redesign-requirements-the-proof-forces)).

---

## 3. The roadmap

### Phase 1 — parallelise within the existing barriers

Keep the step-major barriers. Parallelise *within* each phase. Smallest possible
change; preserves the observable ordering semantics almost exactly.

- **Candidates**: `PULL` of independent parts.
- **Requires**: per-part or locked apt stage-cache roots; a lock around the source
  `FileCache` write; processes rather than threads, or removal of the process-global
  mutations listed in [lifecycle.md §8.8](lifecycle.md#88-process-global-python-state).

### Phase 2 — parallelise `BUILD`

The largest practical win.

- **Requires**:
  - the shared stage tree must not be mutated while any `BUILD` is running — under the
    existing barriers this already holds, since all `BUILD`s precede all `STAGE`s;
  - `BUILD` of part *q* that `after`s *p* must wait for `p.STAGE`, so the barrier can
    only be relaxed for pairs with no `after` edge in either direction, including
    transitive ones (`part_dependencies(recursive=True)`);
  - `os.chdir` removed, or processes used instead of threads;
  - the alias-symlink creation race fixed
    (`part_handler.py:1235-1264`).
- **Excludes**: parts with overlay visibility, parts that organize to the overlay, and
  projects using build slices (shared `build-slices` root).

### Phase 3 — relax the barriers to a dependency-driven schedule

`q.BUILD` starts as soon as `p.STAGE` completes for each `after` edge, rather than
after *all* `STAGE`s.

- **Requires** the per-part staging trees of [§6](#6-redesign-requirements-the-proof-forces),
  because `p.STAGE` would otherwise mutate the shared stage tree while `q.BUILD` is
  reading it.
- **Requires** the planner to emit a partial order rather than a total order.

### Phase 4 — `STAGE` and `PRIME`

Requires the merge-phase restructure. The merge is commutative, so it parallelises
trivially once the restructure is in place — but the restructure is the whole cost.

### Never parallelisable without a semantic change

- the **overlay layer stack** — ordered, exclusive mount;
- **host package installation** — already a prologue barrier;
- the **overlay→stage/prime migration** — single-writer by design;
- **project variable writes** — write-once semantics; needs namespacing or a commit
  point.

---

## 4. A note on where the parallelism should be introduced

The executor's serial loop is `craft_parts/executor/executor.py:169-170`:

```python
for act in actions:
    self._run_action(act, stdout=stdout, stderr=stderr)
```

Two implementation shapes are possible:

| Shape | Description | Fit |
|---|---|---|
| **Thread pool + readiness predicate** | Keep the plan; compute a `ready` set of actions whose prerequisites have completed; dispatch from a pool. | Simple; but threads expose the process-global hazards (cwd, `lru_cache`, `apt_pkg.config`) to data races. |
| **Process pool (fork) per part** | Fork per part; each child runs its part's actions against its own private state; results are merged. | Avoids the process-global hazards entirely, at the cost of IPC for the shared-tree merge and for project variables. |

Given [lifecycle.md §8.8](lifecycle.md#88-process-global-python-state), the process
shape is the safer starting point even though it is more work. The model should state
this as an explicit assumption rather than leaving it implicit.

---

## 5. What the executor must guarantee

Whichever shape is chosen, the parallel executor must satisfy these, and the model
must check them:

1. **Faithfulness.** Every action in the plan runs exactly once; no action is skipped,
   duplicated or reordered past its prerequisites.
2. **Readiness.** An action starts only after all its prerequisites in the precedence
   relation have completed — including the *data* edges through the shared stage tree.
3. **Commutativity.** Any two actions that run concurrently must commute. This is the
   property the model proves; the executor's job is to only ever run commuting actions
   concurrently.
4. **Error propagation.** The serial implementation stops at the first failing action.
   A parallel executor must define what happens to the actions already in flight, and
   the model must cover it.

Point 4 is easy to overlook and is a genuine behavioural difference: under the serial
implementation, an error in `BUILD(a)` means `BUILD(b)` never starts. Under a parallel
one, `BUILD(b)` may already be running. The serial *result* (the final tree) may be
identical in the failure case — but the side effects (a partially built `b`, a package
installed in a chroot) are not. This needs to be settled as part of the compatibility
contract.

---

## 6. Redesign requirements the proof forces

These fall out of T2 failing on the shared trees
([formalization.md §3.2](formalization.md#32-t2--order-insensitivity-a-commutativity-property)).

### 6.1 Per-part staging trees, and a merge

Each part's `STAGE` writes to a **private** tree, `parts/<name>/stage-tree`. A
separate **merge** step unions the per-part trees into the shared stage tree.

- A union over disjoint path sets is **commutative and idempotent** — so T2 holds by
  construction, conditional on the collision check passing.
- The collision check must **move to the merge step**, where it becomes a *precondition*
  rather than a race-prone pre-flight check
  (`craft_parts/executor/executor.py:257-260`).
- `migrate_files`'s destructive `unlink` must be replaced by "fail if the destination
  exists with different content", so the merge is a **pure function of its inputs**
  (`craft_parts/executor/migration.py:110-128`).

`PRIME` cannot use the same per-part-content treatment. Its file set is selected using
the current part's `prime-files`, but the source is the **shared** stage tree
(`craft_parts/executor/step_handler.py:304-365`), so one part may prime a path staged by
another. A parallel design must first provide a stable shared-stage snapshot, then allow
per-part selection into private prime trees and merge those selected outputs. Retaining a
serial shared-tree PRIME phase is the compatible alternative.

### 6.2 The hard-link aliasing

The staged file is currently a **hard link** to the part's install-dir file, and the
post-migration fixup rewrites `.pc` files **in place** through that shared inode
(`craft_parts/utils/file_utils.py:149`, `craft_parts/packages/normalize.py:195`).
Under the restructure this becomes benign — the fixup happens on the private tree, and
the merge copies rather than links — but it must be checked explicitly, because it is
the kind of aliasing that a filesystem-level abstraction hides.

### 6.3 Project variables

Either per-part namespaces, or a serialised commit point. The current write-once
semantics (`craft_parts/infos.py:730-774`) has no defined behaviour under concurrent
writers.

### 6.4 Overlay

Stays serial. Encode it as a hard constraint in the model rather than pretending
otherwise.

---

## 7. Open questions

These should be settled before the modelling work starts, because several of them
change the observation model and therefore the whole proof.

1. **Is the serial result canonical?** Does "the same result" mean "the result of the
   current serial implementation" (R1, which includes part-name-dependent artefacts) or
   "the result of a canonical order" (R2, which does not)? R2 is far more useful and
   would let the parallel version ignore the alphabetical tie-break entirely, but it is
   a different and stronger claim. See
   [formalization.md §2.4](formalization.md#24-the-observation-problem).
2. **What is the compatibility contract for `override-stage` / `override-prime`?**
   These run with cwd set to the shared stage/prime tree. A parallel version cannot
   reproduce that observation. Is that acceptable, or must the shared-tree cwd be
   preserved — which would forbid parallel staging entirely?
3. **What happens to in-flight actions when one fails?** See
   [§5](#5-what-the-executor-must-guarantee), point 4.
4. **Threads or processes?** The process-global state inventory
   ([lifecycle.md §8.8](lifecycle.md#88-process-global-python-state)) points at
   processes, but that is a significantly larger change.
5. **Do overlays and partitions need to be modelled at all?** Overlays are inherently
   serial; partitions multiply the shared trees. Modelling them adds complexity without
   adding parallelisable work — but a model that excludes them cannot be used to reason
   about real projects that use them.
6. **How much of craft-parts is in scope?** Only the lifecycle steps, or also the source
   handling, the plugin framework and the `craftctl` control API? The control API
   mutates shared project variables from inside user scripts, which is the most
   user-visible concurrency hazard.
7. **Who consumes the model?** If the answer is "the craft-parts maintainers to justify
   a parallel implementation", the model should be small and executable. If the answer
   is "a formal-methods review", the deductive layer (TLAPS) becomes worth its cost.
