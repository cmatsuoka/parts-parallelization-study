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

The concrete form of that change — the planner keeps its total order and annotates each
action with its prerequisites, and an executor with *N* slots dispatches against them —
is evaluated in [§8](#8-evaluation-planner-recorded-prerequisites-and-execution-slots).
The main finding there is that the precedence relation must include the **conflict
edges** through shared resources. The `after` and step-lattice edges that the sequencer
already knows aren't enough.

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

### Phase 0 — preparatory simplifications

Two craft-parts changes before the executor work. Neither is required for
correctness; both shrink what the rest of this document has to analyse.

#### 0.1 Remove the backstage channel and the `use-*` plugins

The backstage tree is a second shared cross-part channel beside the stage tree,
used only by the package-manager `use-*` plugins and by the plugins that consume
what they export. Removing it before the executor work simplifies the resource
inventory (`STAGE` would write only the stage tree) and decouples the plugins.

- **Remove**: the `use-*` plugins (`cargo-use`, `go-use`, `gradle-use`,
  `maven-use`, `npm-use`) with their registration in `plugins.py`, docs and
  tests; the export→backstage migration in `STAGE`
  (`step_handler.py:221-251`); `clean_backstage` (`migration.py:202-221`,
  called from `part_handler.py:1182-1188`); the project `backstage` directory
  (`dirs.py:59`) and `part_export_dir` if nothing else writes it.
- **Update the consumers in the same change**: `rust_plugin` (cargo registry,
  `rust_plugin.py:365`), `npm_plugin` (npm cache, `:197-199`), `gradle_plugin`
  (maven-use, `:148`), `go_plugin` (go-use, `:144`) and `ruby_plugin` (gem
  cache under `ruby-use-bundler`, `:323-344`). Otherwise the tree is still
  live.
- **Compatibility**: this is not opt-in, so it needs a deprecation or
  major-version decision under craft-parts' backward-compatibility rule; the
  plugins are the public surface here, not the executor.
- **Why it helps the parallel work**: after it, `STAGE` writes only the stage
  tree, the audit mapping loses the `backstage` alias, and the shared staging
  resources are just `stage` and `prime`.
- **Check**: plugin unit and integration tests updated; the footprint audit
  shows no access under `backstage`.

After this, the rest of this document assumes that backstage does not exist.

#### 0.2 Decouple the step environment from the stage tree

The environment of every action is built from
`[part.part_install_dir, part.stage_dir]` (`environment.py:92-155`), and
`CRAFT_STAGE` is exported to every step by `_get_global_environment`
(`environment.py:185`). `PULL` therefore observes the stage tree through
`PATH`, `CPPFLAGS`, `LDFLAGS` and `PKG_CONFIG_PATH`, although the pull step has
no use for it. Make the environment construction step-aware: omit
`part.stage_dir` from `_basic_environment_for_part` and the `CRAFT_STAGE`
export from `_get_global_environment` for `PULL`, and for the `PRIME`
scriptlet.

- **Assumption**: for the rest of this document the `PULL` footprint no longer
  reads `stage`, so `PULL` may overlap `STAGE`.
- **Limit**: `PRIME`'s builtin migration still reads stage
  (`step_handler.py:298-304`), so only PULL's read disappears and the
  PRIME→STAGE edge stays. And this is policy, not enforcement: a scriptlet can
  still open an absolute path unless slots are sandboxed (mount namespace,
  chroot, Landlock).
- **If it is reintroduced**: restore `part.stage_dir` in `paths` and the
  `CRAFT_STAGE` export for the affected steps; re-add the `stage` read to
  `PULL` in `prototype/craft_parts_prereqs/footprints.py` and
  `model/SlotExecutor.tla` (this re-serialises `PULL` against `STAGE`); update
  `step_execution_environment.rst`; and re-run `verify/audit.py`, which flags
  the access if the table is not updated.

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

- **Requires** the planner to emit a partial order rather than a total order, with
  the conflict edges included ([§8](#8-evaluation-planner-recorded-prerequisites-and-execution-slots)).
- **Doesn't require** the per-part staging trees of
  [§6](#6-redesign-requirements-the-proof-forces). *(Revised: an earlier version of
  these notes said it did.)* If every `STAGE` is ordered against every `BUILD` that it
  conflicts with, in plan order, then `p.STAGE` never mutates the stage tree while a
  `BUILD` that conflicts with it is reading the tree. The cost is lost parallelism, not
  correctness. §6 is what buys that parallelism back.

Phases 1–3 collapse into one mechanism under §8: the executor runs any action whose
prerequisites have completed. The phases differ only in how fine-grained the
footprints are.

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

*Revised:* these changes are needed only to run `STAGE` and `PRIME` **concurrently**.
They aren't needed for a correct parallel executor. Under the conflict-edge scheme of
[§8](#8-evaluation-planner-recorded-prerequisites-and-execution-slots), all `STAGE`
and `PRIME` actions stay in plan order, and the parallel result equals the serial one
without any redesign. So this section is an optimisation, and it doesn't block the
first implementation.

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
   *Proposed answer:* §8 targets **R1**, measured against the plan actually produced.
   Every conflicting pair is ordered as in that plan, so part-name-dependent artefacts
   are reproduced. R2 isn't needed.
2. **What is the compatibility contract for `override-stage` / `override-prime`?**
   These run with cwd set to the shared stage/prime tree. A parallel version cannot
   reproduce that observation. Is that acceptable, or must the shared-tree cwd be
   preserved — which would forbid parallel staging entirely?
   *Moot under §8:* `STAGE` and `PRIME` stay serial and in plan order, so the
   shared-tree cwd is preserved.
3. **What happens to in-flight actions when one fails?** See
   [§5](#5-what-the-executor-must-guarantee), point 4. *Proposed answer:* the drain
   policy of [§8.6](#86-failure-semantics), which is model-checked.
4. **Threads or processes?** The process-global state inventory
   ([lifecycle.md §8.8](lifecycle.md#88-process-global-python-state)) points at
   processes, but that is a significantly larger change.
5. **Do overlays and partitions need to be modelled at all?** Overlays are inherently
   serial; partitions multiply the shared trees. Modelling them adds complexity without
   adding parallelisable work — but a model that excludes them cannot be used to reason
   about real projects that use them.
   *Scope decision:* **defer overlays** for the next round and analyse the non-overlay
   flow only, keeping the existing overlay-on/off model and scenarios as evidence.
   Overlays are application-dependent, so both cases must be accounted for later; when
   enabled they add one exclusive global resource (one mount point, ordered layer stack).
   Partitions become **always enabled**, so model only that flow (no dual mode). The
   single `stage`/`prime` resource is the conservative union over the per-partition
   trees (default partition at `work/stage`, others under `partitions/<name>/stage`):
   sound, but it over-serialises across partitions. Splitting them is an optimisation,
   not a correctness requirement.
6. **How much of craft-parts is in scope?** Only the lifecycle steps, or also the source
   handling, the plugin framework and the `craftctl` control API? The control API
   mutates shared project variables from inside user scripts, which is the most
   user-visible concurrency hazard.
7. **Who consumes the model?** If the answer is "the craft-parts maintainers to justify
   a parallel implementation", the model should be small and executable. If the answer
   is "a formal-methods review", the deductive layer (TLAPS) becomes worth its cost.

---

## 8. Evaluation: planner-recorded prerequisites and execution slots

### 8.1 The proposal

1. **Planning is unchanged.** The sequencer produces the same totally ordered action
   list as today. While it builds that list, it also records each action's
   **prerequisites**: the earlier actions that must complete before this one can
   start.
2. **The prerequisites travel with the plan** to the executor.
3. **The executor has `N` execution slots.** With `N = 1` it runs the plan exactly as
   today. With `N > 1` it starts any action whose prerequisites have completed, while
   a slot is free.
4. **Requirement:** the result with `N > 1` must equal the result with `N = 1`, with or
   without the overlay feature.

### 8.2 Verdict

**Feasible, and the right shape, with one correction.** The prerequisites must be
**everything that the action conflicts with earlier in the plan**. Recording only
"the (part, step) needed for this step" isn't enough. Three refinements are also
needed: prerequisites are a *set*, they're keyed by *plan position*, and they include
*conflict edges* through shared resources.

The proposal works because it reduces to a standard result. A total order (the plan)
plus a dependence relation (the conflict relation) defines a Mazurkiewicz trace. Every
linear extension of the dependence order is equivalent to the original order, so every
schedule that respects the prerequisites produces the serial result. The proposal never
needs T2 (commutativity of *conflicting* actions), because no conflicting pair is ever
reordered. The only remaining assumption is that the declared conflicts are complete
(§8.5, A1).

| Property | Holds? | Why |
|---|---|---|
| `N = 1` reproduces today's run exactly | **Yes** | The plan is a linear extension of the prerequisite DAG. Lowest-index dispatch therefore reproduces the plan order (`SerialTrace`, checked). In practice, take the existing loop at `executor.py:169-170` unchanged when `N = 1`. |
| `N > 1` gives the same result as `N = 1` | **Yes, if the prerequisites are sufficient** | Checked by `QuiescentConverges` and `Converges` in [model/SlotExecutor.tla](model/SlotExecutor.tla). |
| The planner's existing dependency knowledge is sufficient | **No** | TLC finds counterexamples, with and without overlay (§8.7). |
| Works with overlay disabled and enabled | **Yes** | The overlay is one more resource. When the feature is disabled, no action touches it (§8.4). |
| Needs the stage/prime redesign of §6 | **No** | Every pair of `STAGE` actions conflicts, so they stay in plan order. The same goes for `PRIME`. |
| Gives useful parallelism | **Partially** | See §8.8. Concurrent `PULL` and concurrent `BUILD` between stage "fences" is the gain. `STAGE`, `PRIME` and `OVERLAY` stay serial. An opt-in mode with per-part stage views removes the fences and lets `STAGE` overlap unrelated `BUILD`s (§8.9). |

### 8.3 Why "the prerequisite (part, step)" must be refined

**It must be a set, not one prerequisite.** A `BUILD` of a part with two `after`
dependencies has at least three prerequisites: its own `PULL` (or `OVERLAY`), plus each
dependency's `STAGE`.

**It must be keyed by plan position, not by `(part, step)`.** The plan can contain the
same `(part, step)` more than once. Dependency splicing re-visits a dependency's earlier
steps, and those emit `SKIP` actions. This is the real plan for
`a; b after [a]; c` at `craft-parts@0f68656c`:

```
 1 a PULL RUN      6 a BUILD SKIP     11 b STAGE RUN
 2 b PULL RUN      7 a STAGE RUN      12 c STAGE RUN
 3 c PULL RUN      8 b BUILD RUN      13 a PRIME RUN
 4 a BUILD RUN     9 c BUILD RUN      14 b PRIME RUN
 5 a PULL SKIP    10 a STAGE SKIP     15 c PRIME RUN
```

`(a, PULL)` and `(a, STAGE)` each appear twice. With overlay enabled, `REAPPLY`
actions for `OVERLAY` are added the same way (`sequencer.py:373-381`). Use the plan
index (or an action id assigned in `_add_action`) as the key.

**It must include conflict edges, not only the edges the sequencer knows.** Today the
sequencer knows two kinds of edge. One is the step lattice, from the step-major loop
(`sequencer.py:114-123`). The other is the `after` edges, from `_process_dependencies`
and `dependency_prerequisite_step` (`sequencer.py:250-264`, `steps.py:89-114`). The
executor also has *data* dependencies that the sequencer never records:

| Hidden dependency | Code | Consequence if not recorded |
|---|---|---|
| `BUILD` of **any** part reads the shared stage tree | `environment.py:102` (stage dir on the search paths) | In the plan above, `9 c BUILD` follows `7 a STAGE`, so the serial run builds `c` against `a`'s staged files even though `c` doesn't depend on `a`. A parallel run may build `c` first and get a different result. |
| `STAGE` of **any** part reads the install dirs of **all** parts | `executor.py:257-260`, `collisions.py:80-101` (the collision check, run before each `STAGE`) | Whether a collision is reported depends on which `BUILD`s have finished. A parallel run can fail where the serial run succeeds, or the reverse. **This is the race TLC finds first.** |
| `STAGE` and `PRIME` write the shared stage, backstage and prime trees destructively | `migration.py:110-128` | Last writer wins (see [model/README.md §1](model/README.md#1-lifecyclemini--the-minimal-example)). |
| `OVERLAY`, `BUILD` of overlay viewers, organize-to-overlay `BUILD`, `STAGE` of overlay parts all use the single overlay mount and layer stack | `part_handler.py:378, 407, 486`, `overlay_manager.py:100-138` | Two concurrent `OVERLAY` actions both see the base layer. **TLC finds this race.** |

So the sequencer's current knowledge is necessary but not sufficient. A conflict edge
is needed whenever two actions touch the same resource and at least one of them writes
it.

### 8.4 How the planner computes the prerequisites

Every action passes through one function, `Sequencer._add_action`
(`sequencer.py:383-410`). That's the natural place to compute prerequisites, without
touching the decision logic. Give every action a declared **footprint**: the resources
it reads (`R`) and writes (`W`). Keep, per resource, the last writer and the readers
since that write. For a new action at index `i`:

```
prereq(i) = { lastWriter[r]      : r ∈ R(i) ∪ W(i) }     -- read-after-write, write-after-write
          ∪ { readersSince[r]    : r ∈ W(i) }            -- write-after-read
          ∪ { same-part lattice and `after` edges }       -- already known; also covered by the above
then: for r ∈ W(i): lastWriter[r] := i; readersSince[r] := {}
      for r ∈ R(i) \ W(i): readersSince[r] += {i}
```

This takes linear time and gives a set that is sufficient up to transitivity. Every edge
points backwards, so the graph is **acyclic by construction**, which discharges
[formalization O2](formalization.md#6-proof-obligations).

The footprint vocabulary, derived from the code:

| Action | Reads | Writes |
|---|---|---|
| `SKIP` | — | project variables, only if the action restores one: a variable that is marked updated and owned by `p` (`executor.py:248-255`, `infos.py:353-378`) |
| every non-`SKIP` action | `inst(p)`; `stage` (environment: the PATH lists the bin dirs that exist, `environment.py:101-111`; found by the audit), except `PULL` once Phase 0.2 removes stage from its environment | — |
| `RERUN` of step `s` | `overlay` (overlay migration state), every part's stage/prime state | `stage` if `s ≤ STAGE`; `prime` (cleans `s` and later steps, removing the part's files from the shared trees, `part_handler.py:293-295, 1195-1225`; found by the audit) |
| `PULL` | — | `src(p)`; when it fetches stage packages, the shared apt caches and host apt state, via a global `pkgcache` resource (§8.5, A3) |
| `OVERLAY` / `REAPPLY` | `src(p)`, `overlay` | `overlay` (an exclusive mount, so it's a write even for "reads") |
| `BUILD` / `UPDATE` | `src(p)`, `stage`; `overlay` if `p` is a viewer | `inst(p)`; `overlay` if `p` is a viewer or organizes to the overlay |
| `STAGE` | `inst(q)` for **every** part `q`; `stage`; `overlay` if `p` has overlay content | `stage` (today including backstage; assumed removed by Phase 0) |
| `PRIME` | `stage`, `prime` | `prime` |
| any non-`SKIP` action of a part that adopts a project variable | project variables | project variables |
| any non-`SKIP` action whose step has a user scriptlet (`override-*`, `overlay-script`) | project variables (`craftctl get`) | — |
| any action with an application pre/post-step callback | unknown; see A4 | unknown; see A4 |

Two details of the project-variable rows come from the code, not from the original
sketch:

- **`if action.project_vars:` is always true.** `ProjectVarInfo` is a pydantic root
  model with no `__bool__` or `__len__`, so even an empty instance is truthy (checked:
  `bool(ProjectVarInfo())` is `True`). The executor therefore calls `update_from` for
  every `SKIP`. That's harmless serially, but taken literally it would make every
  `SKIP` a writer. The footprint uses what `update_from` actually changes instead:
  variables that are marked updated and owned by the skipped part.
- **Recorded variables of other parts are inert.** Every step state records the
  project variables. But the dirty check compares only their owners
  (`build_state.py:95` marshals `part_name`), and `update_from` copies only the skipped
  part's own variables. So a non-owning action's state isn't a reader of the variables
  for any later decision. The observation model leaves those recorded copies out.
  Under R1-strict, where state files are compared byte for byte, every action would
  read the variables, and the owning part's actions would become barriers.

**Prototype.** The algorithm and this table are implemented in
`prototype/` in this repo (package `craft_parts_prereqs`):

- `footprints.py` holds the table, with the tiers of §8.9;
- `tracker.py` holds the incremental algorithm;
- `sequencer.py` holds `PrerequisiteSequencer`, a subclass of the real
  `craft_parts.sequencer.Sequencer` that hooks `_record_action` and leaves the
  decisions untouched;
- `attach(lifecycle_manager, tier)` swaps the sequencer of an existing
  `LifecycleManager`.

It needs no change to craft-parts beyond the `_record_action` hook of the
`experimental/parallel-slots` branch. It has 85 pytest tests:

```bash
cd prototype
/path/to/craft-parts/.venv/bin/python -m pytest -q
```

Upstream, the same code would live inside `Sequencer` itself.

**Overlay on or off.** With overlay disabled, the sequencer emits no `OVERLAY` actions
(`sequencer.py:135-141`) and there are no viewers. No action touches `overlay`, and
the scheme reduces to the no-overlay case. With overlay enabled, every overlay-touching
action writes the same resource, so they form one serial chain in plan order. That's the
negative result of [§2](#2-the-parallelisable-sets), applied automatically, while
non-overlay `PULL` and `BUILD` actions can still run alongside the chain.

**Backward compatibility of the API.** `Action` is a public frozen dataclass, and craft-parts
compares planned `Action`s for equality in its tests (for example
`tests/unit/test_sequencer.py:45`). Downstream applications probably do the same, but
that hasn't been checked. Adding a compared field would
break those tests. Return the prerequisites beside the plan instead, for example as a
new `plan_graph()` that returns `(actions, prerequisites)`. If they must go on
`Action`, use `field(compare=False, repr=False)`. `LifecycleManager.plan()`
(`lifecycle_manager.py:280`) and the existing `execute()` must stay unchanged.

#### 8.4.1 What each step reads and writes after Phase 0

This is the access table the rest of the analysis uses once Phase 0 is assumed done
(backstage removed, stage out of the PULL environment). `p` is the acting part and `q`
runs over all parts. Entries marked *private* cannot conflict across parts. `RUN` and
`UPDATE` share the row unless noted.

| Action | Reads | Writes |
|---|---|---|
| `PULL` | `inst(p)` (environment); the source origin (outside the work dir, not a resource); apt cache and host apt state when fetching stage packages; own pull state on `UPDATE` | `src(p)` (*private*); `parts/<p>/stage_packages` and `stage_snaps` (*private*); apt cache; own pull state |
| `OVERLAY` (`RUN`, `UPDATE`, `REAPPLY`) | `src(p)`; `stage` (environment); `overlay`: the assembled stack up to its layer, the package cache | `overlay`: its own layer as the upperdir (copy-up writes land there), the shared mount and work dirs, the package cache; own overlay state |
| `BUILD` | `src(p)`, `inst(p)` (environment), `parts/<p>/stage_packages` (*private*); `stage`; `overlay` if `p` is a viewer | `parts/<p>/build` (*private*), `inst(p)`; `overlay` if `p` is a viewer or organizes to it; own build state |
| `STAGE` | `inst(p)` (migration), `inst(q)` for **every** `q` (collision check), `stage`, every overlay part's layer, overlay `stage_overlay` state, `inst(p)`+`stage` (environment) | `stage`; overlay `stage_overlay` state; own stage state |
| `PRIME` | `inst(p)` (environment), `inst(p)` (fileset), `stage` (migration source), `prime`, overlay `stage_overlay` state | `prime`; overlay `prime_overlay` state; own prime state |
| `RERUN` of `s` | `overlay`; every part's state for `s` and later steps; then the reads of `RUN s` | cleans `s` and later steps: `p`'s private dirs, `stage` if `s ≤ STAGE`, `prime`, overlay state; then the writes of `RUN s` |
| `SKIP` | — | project variables, only if it restores one (`executor.py:248-255`) |
| any action of a part that adopts a project variable | project variables | project variables |
| any action with a user scriptlet | project variables (`craftctl get`) | — |
| any action with an application callback | unknown (A4) | unknown (A4) |

State is part of the table, not an exception:

- **Per-part step state** (`parts/<p>/state/<step>`, *private*): every `RUN` writes its own
  after the handler; `UPDATE` reads and rewrites/touches its own; `RERUN` removes the
  cleaned steps' files and its cleaning reads **every** part's state for those steps
  (`part_handler.py:1186, 1201-1214, 1603-1615`).
- **Overlay migration state** (`work/overlay` for the default partition,
  `work/partitions/<p>/overlay` otherwise, with `stage_overlay`/`prime_overlay`,
  **shared**): written by `STAGE`/`PRIME`, read by `STAGE`/`PRIME` and by cleaning, and
  unlinked by cleaning (`part_handler.py:1003, 1034, 1072, 1208, 1232-1238`).

This table lists the accesses traced in the code; §8.4 lists what the prototype
footprint models. They differ on the overlay migration state: `STAGE` records only an
`overlay` read (and only for overlay-related parts), `PRIME` records none, and cleaning
unlinks the state although it is modelled as a read. This is harmless in the coarse
tier because those actions also touch the shared stage and prime trees, which already
serialise them; in `per-part-prime`, two `PRIME`s of different parts could otherwise
run together and race on `prime_overlay`. Declaring the state as an `overlay` resource
is a model change that must be made together with the TLA+ hand table.

The resource inventory this implies:

- **Shared**: `stage`, `prime`, `overlay`, `project-vars`, `pkgcache` (assumed for
  A3's apt access, not emitted by any footprint yet; plus `build-slices` when build
  slices are enabled).
- **Per part**: `src:p`, `install:p`; `build:p` and the step state are private and never
  need a resource. The part layer dirs are private but are consumed through `overlay`.
- `install:p` stays cross-part for one reason only: `STAGE`'s collision check reads every
  part's install dir (`executor.py:257-260`). The environment reads only the acting part's
  own install dir.
- `src:p` is only touched by same-part actions. It is a resource only to stay sound
  against scriptlets that ignore the policy and cross part boundaries.

What changes relative to the pre-Phase-0 table: `PULL` no longer reads `stage`, so
`PULL` may overlap `STAGE`; backstage is gone and `stage` denotes only the stage tree.
Everything else is unchanged: `BUILD` still fences `STAGE` through its `stage` read and
the collision check, `PRIME` still waits for `STAGE`, `STAGE`/`PRIME` still serialise on
the shared trees, overlay-touching actions still form one chain, and project-variable
writes still serialise. The measured figures in §8.7.1 and §8.8 predate Phase 0; the
effect of the one new overlap is small and not measured. The prototype
(`prototype/craft_parts_prereqs/footprints.py`) and the TLA+ hand table
(`model/SlotExecutor.tla`) still encode the pre-Phase-0 table; they change with the
code, not with this assumption.

### 8.5 Assumptions the correctness argument rests on

State these explicitly. The model *assumes* them; it doesn't prove them.

- **A1 — Footprint soundness.** The declared `R` and `W` over-approximate what the
  action really touches. This is the load-bearing assumption, and plugins and
  scriptlets are arbitrary code. Mitigations:
  - keep the footprints coarse (whole trees, not paths);
  - derive them from `part_handler.py` rather than transcribing them;
  - audit them with filesystem tracing (fanotify or `strace -f -e trace=%file`) over
    the integration suite, flagging any access outside the declared footprint;
  - run differential tests that compare `N = 1` and `N > 1` on the same plan.
- **A2 — Isolation of the slots.** Each slot has its own cwd, environment and
  Python-global state. The executor calls `os.chdir` (`part_handler.py:1457`) and has
  the other process-global state of [lifecycle.md §8.8](lifecycle.md#88-process-global-python-state),
  so slots must be processes, or that state must be removed first. Under threads, A1
  can't hold, because the cwd itself becomes a shared resource that every action
  writes.
- **A3 — Apt is a host-global exclusive resource.** The apt stage-package cache
  (`apt_cache.py:153-182`) is project-wide and rebuilt destructively, and the source
  `FileCache` (`sources/cache.py:44-52`) is shared by `PULL` actions. More
  fundamentally, apt takes host-global locks: `apt-get update` (`deb.py:651-666`) and
  the download/install calls (`deb.py:710-743`, `796-829`) lock the apt list, archive
  and dpkg state, and `apt_pkg.config` is process-global. Making the caches
  concurrency-safe is therefore not sufficient. Add a single `apt`/`pkgcache` resource,
  written by every action that invokes apt, which serialises the stage-package `PULL`s;
  overlay apt work is already serial under `overlay`. The prologue
  and epilogue (`executor.py:109-150`: base-overlay setup, build-package installation,
  and the `run_prologue` and `run_epilogue` callbacks) stay outside the slot pool. The
  prologue runs before the first action and the epilogue after the last.
- **A4 — Callbacks.** Application callbacks (`callbacks.run_pre_step` and
  `run_post_step`, `part_handler.py:313, 318`) have unknown footprints. The
  conservative default is to treat a registered step callback as reading and writing a
  global resource, which serialises every step that has one. Applications can opt in to
  finer footprints.
- **A5 — Determinism of an action given its inputs.** The same action with the same
  inputs produces the same outputs and the same success or failure. The serial
  implementation already assumes this.
- **A6 — Plan identity.** The plan order isn't deterministic across processes,
  because `part_dependencies` returns a set of `Part`s hashed by identity
  ([model/README.md](model/README.md#the-nondeterminism-finding)). "The same result"
  therefore means the same result as the serial execution of **the same plan object**.
  Differential tests must plan once and execute that plan with `N = 1` and with
  `N > 1`.

Partitions don't change the argument. Each partition's stage and prime trees can be
separate resources, or, as a conservative start, a single `stage` and `prime`.

#### 8.5.1 Slot isolation and inter-process communication

**The requirement is language-agnostic.** A slot must not share mutable runtime
state with another slot. Every runtime has process-wide state - the working
directory, the environment, global registries, caches, logging handlers - and
craft-parts mutates several of them. The portable way to enforce isolation is
**one operating-system process per slot**. Rewriting craft-parts in another
language does not remove the problem: in Rust, for example,
`std::env::set_current_dir` is process-global and global statics are shared the
same way. If craft-parts is rewritten, the contract below still applies; only the
transport changes.

Threads are ruled out in the current Python implementation by
[lifecycle.md §8.8](lifecycle.md#88-process-global-python-state) and, above all,
by `os.chdir` (`part_handler.py:1457-1465`): under threads the cwd becomes a
resource every action writes, so the footprint model is wrong. The GIL also
means threads give no CPU parallelism for Python-heavy plugin code.

**The IPC contract:**

| Channel | What crosses it |
|---|---|
| Dispatch | only the action's plan index (or an equivalent opaque id) |
| Completion | a result record: `ok`, the error type and message, and references to the captured output |
| Shared data | the project work tree on disk - the same stage/prime/install trees and state files the serial executor already coordinates through |
| Ordering | the prerequisites; the controller schedules, and workers never coordinate with each other |
| Output | per-action capture; the controller emits it in plan order, cut off after the lowest failing index |
| Failure | the drain policy of [§8.6](#86-failure-semantics), applied by the controller |

No runtime object (the lifecycle manager, part list, plugin, overlay manager)
crosses the boundary. That keeps the protocol serialisable and avoids
duplicating live state.

**In the Python prototype**, the pool is a `ProcessPoolExecutor` with an explicit
`fork` context (Python 3.14 defaults to `forkserver`, which would not inherit the
parent's executor). The parent sets the executor, the action list and the log
directory as module globals before creating the pool; `fork` copies them, so only
the integer index is pickled to the worker and only the result record is pickled
back. Each worker redirects file descriptors 1 and 2 to per-action log files,
which the controller reads in plan order. A future Rust implementation would keep
the same contract with OS processes and channels (for example `std::process` plus
pipes, or a channel crate), sharing the work tree on disk in the same way.

### 8.6 Failure semantics

Serially, the first failing action stops the run. With slots, other actions may be in
flight. The model checks the **drain** policy:

> On the first failure, stop dispatching actions whose index is greater than the
> lowest failing index seen so far. Keep dispatching ready actions with lower indices,
> and wait for everything in flight. Report the failure with the lowest index.

Checked by TLC and proved in TLAPS (`SameFailure`, `FailureMain`): the drain
stops at the serial run's first failure — that action has itself failed, and every
action the serial run would have completed before it has completed. Reporting the
lowest-index failure in `failed` therefore reports the serial one; the model does
not track the reported message, only that the minimal failure is among those that
failed. The
remaining difference is that actions *after* the failure point may also have completed,
because they were already in flight. By `QuiescentConverges`, their outputs are exactly
what the serial run would produce later, so their step states are valid and a re-run
skips them. That's a difference in side effects, not in results, and it must be written
into the compatibility contract (§5, point 4). A "stop immediately" policy is
**not** equivalent: it can leave a lower-index failing action unrun and report a
different error.

User-visible output (step messages, interleaved plugin stdout and stderr) is also an
observation. With `N > 1`, it must be buffered per action and emitted in plan order, or
it will differ from the serial run.

### 8.7 The formal model

The executor is defined in [`model/SlotCore.tla`](model/SlotCore.tla), which works
for any plan, footprint table and prerequisite relation. It's instantiated two ways:

- [`model/SlotExecutor.tla`](model/SlotExecutor.tla) has two plans and a footprint table
  transcribed by hand in TLA+.
- [`model/slot_conformance.py`](model/slot_conformance.py) generates instances from the
  real sequencer (§8.7.1).

Its key choices:

- **The plans are the real plans.** The hand-written ones are what `craft-parts@0f68656c`
  produces for `a; b after [a]; c` (no overlay, 15 actions) and for
  `a with overlay-packages; b; c after [a]` (overlay enabled, 19 actions). The harness
  checks that they still match.
- **Actions aren't atomic.** `Start(i)` snapshots the inputs and `Finish(i)`
  publishes the outputs. An atomic model would hide every read/write race.
- **Contents are uninterpreted.** The state is the last writer of each resource plus
  the reads-from relation of every completed action. Equality of these implies equality
  of contents under *every* interpretation of the actions, given A1. That's how one
  model covers arbitrary plugins.
- **The serial baseline is a pure fold** over the plan, as in
  [formalization.md §3.4](formalization.md#34-the-tla-encoding), restricted to the
  set of completed actions so that it also covers partial (failed) runs.
- **`Mode`** selects the prerequisites. `"footprint"` uses conflict edges plus the
  sequencer's edges. `"planner"` uses only what the sequencer knows today.

Properties: `Sufficient` (statically, every earlier conflicting action is an ancestor
through `Prereq`), `PrereqBackward` (the DAG is acyclic and the plan is a linear extension),
`QuiescentConverges` (whenever nothing is running, the state equals the serial fold over
what has completed), `Converges`, `SameFailure`, `SerialTrace` (`N = 1` with
lowest-index dispatch runs the plan order exactly) and `NoStuckState` (no deadlock).

| Configuration | Slots | Overlay | Prerequisites | Result |
|---|---|---|---|---|
| `SlotExecutorSerial.cfg` | 1, lowest-index | on | footprint, failure at 13 | all properties hold (27 states) |
| `SlotExecutor.cfg` | 3 | off | footprint | all properties hold (244 distinct states) |
| `SlotExecutorOverlay.cfg` | 3 | on | footprint | all properties hold (75 distinct states with parent-owned overlay barriers) |
| `SlotExecutorFail.cfg` | 3 | on | footprint, failures at 8 and 13 | all properties hold (378 distinct states) |
| ad hoc, `Slots = 19` | unbounded | off / on | footprint, failures at 8 and 13 | all properties hold (237 / 381 distinct states) |
| `SlotExecutorPlanner.cfg` | 3 | off | sequencer-only | **violated**: `12 c STAGE` starts while `4 a BUILD` is still running, so the collision check reads `a`'s install dir before `a` is built. Serially it reads it after. |
| `SlotExecutorPlannerOverlay.cfg` | 3 | on | sequencer-only | **violated**: `4 a OVERLAY` and `5 b OVERLAY` run concurrently, and both see the base layer |

The state spaces are small because `started` is a set, not a start-order history, and
the contents are reads-from indices, not nested values. An earlier draft that kept a
start-order trace and nested Herbrand terms didn't finish the overlay case in 15
minutes.

The two violations are the main result. The prerequisites the sequencer computes
today aren't enough for `N > 1`, with or without overlay. Adding the conflict edges
fixes both, and nothing else is needed.

#### 8.7.1 Conformance against the real sequencer

[`model/slot_conformance.py`](model/slot_conformance.py) checks the prototype's
prerequisites on real plans. For each scenario and each footprint tier (§8.9), it
does the following:

1. **Plans with the real sequencer**, wrapped by `PrerequisiteSequencer` (§8.4), which
   records the footprints and prerequisites *during* planning, exactly where an
   upstream implementation would. The scenarios are:
   - the 12 overlay-disabled scenarios of `conformance.py`, including incremental
     re-runs with prior state, dirty and outdated steps, `--rerun`, and `STAGE`/`BUILD`
     targets;
   - the hand plan;
   - `four-independent`;
   - `waves` (three independent `after` pairs);
   - `project-vars` (one part adopts a variable, another's `override-build` runs
     `craftctl get`);
   - 6 overlay-enabled scenarios.
2. **Checks the prerequisites statically.** Every edge points backwards, every earlier
   conflicting action is an ancestor, and every sequencer edge is an ancestor. A second,
   independent implementation of the algorithm, run over the recorded footprints, must
   order exactly the same pairs.
3. **Runs TLC three times** on a generated `SlotCore` instance: 1 slot with
   lowest-index dispatch and a failure, 3 slots, and 3 slots with two failures. The
   failures are the first `BUILD` and the last `STAGE` that run.
4. **Runs a negative control** (coarse tier): TLC with the sequencer-only edges.
5. **Cross-checks the hand plans.** For the two plans in `SlotExecutor.tla`, TLC checks
   that the hand-written plan and footprints equal the generated ones. These are two
   independent transcriptions of the §8.4 table.
6. **Reports parallelism.** It gives the total work and the critical path through the
   prerequisite DAG with unlimited slots, and the number of action pairs of *different*
   steps that may overlap. The step weights are assumptions, not measurements:
   `PULL` 2, `OVERLAY` 3, `BUILD` 10, `STAGE` 1, `PRIME` 1, `SKIP` 0.

Coarse-tier results at `craft-parts@0f68656c`, with the footprint table as corrected by
the audit of [assumptions.md](assumptions.md#3-a1-the-footprint-audit) (distinct
states for 1 slot / 3 slots / 3 slots with failures):

| Scenario | Actions | Prerequisites (TLC) | Sequencer-only edges |
|---|---|---|---|
| clean-two-parts | 8 | ok (7 / 33 / 25) | **race** |
| clean-three-parts | 12 | ok (9 / 137 / 125) | **race** |
| dependency-chain | 18 | ok (9 / 974 / 886) | **race** |
| dependency-fanout | 22 | ok (11 / 9,391 / 9,212) | **race** |
| dependency-fanin | 18 | ok (9 / 3,449 / 3,345) | **race** |
| pull-and-build-ran | 11 | ok (15 / 253 / 223) | **race** |
| everything-ran | 8 | ok (17 / 53 / 53) | no race (all `SKIP`) |
| properties-changed | 8 | ok (7 / 25 / 15) | **race** |
| dependency-rerun | 8 | ok (9 / 41 / 35) | **race** |
| target-stage | 9 | ok (7 / 119 / 105) | **race** |
| target-build | 4 | ok (7 / 25 / 25) | no race |
| rerun-target | 8 | ok (17 / 53 / 53) | no race (all `SKIP`) |
| hand | 15 | ok (9 / 349 / 309); matches `SlotExecutor.tla` | **race** |
| four-independent | 16 | ok (11 / 625 / 608) | **race** |
| waves | 33 | ok (15 / 232,226 / 229,248) | **race** |
| project-vars | 12 | ok (9 / 97 / 75) | **race** |
| ov-hand | 19 | ok (15 / 639 / 613); matches `SlotExecutor.tla` | **race** |
| ov-two-layers (two overlay parts) | 24 | ok (19 / 1,451 / 1,385) | **race** |
| ov-viewer-chain (`a` overlay, `b after a`, `c after b`) | 28 | ok (19 / 6,527 / 6,381) | **race** |
| ov-no-overlay-parts (feature on, no overlay parts) | 19 | ok (15 / 807 / 767) | **race** |
| ov-overlay-after-plain | 19 | ok (15 / 807 / 767) | **race** |
| ov-target-build | 13 | ok (15 / 481 / 477) | **race** |

All three tiers pass on all 22 scenarios. A full run takes about 5 minutes; `--tier
coarse` takes about 1.5. The state counts are lower than in the first run of the
harness: the corrected footprints add edges, so fewer interleavings are admitted.

Findings:

- **The prototype's prerequisites are correct on every scenario and tier**, with and
  without overlay, including incremental runs and project variables. The edges are
  computed inside the real sequencer, not reconstructed afterwards.
- **The sequencer-only edges are unsafe even without `after`.** In `clean-two-parts`,
  `STAGE(a)` can run while `BUILD(b)` is still running, which races the collision
  check, and the two `STAGE`s can run concurrently.
- **The sequencer-only control depends on how the known edges are taken.** The
  prototype takes the *latest* occurrence of each earlier step and dependency step.
  The first version of the harness took *all* occurrences. With the latest-only edges,
  `target-stage` also races.
- **The TLC results were only as good as the footprint table, and the table was
  wrong.** The audit found two missing footprint entries (`RERUN` cleaning the shared
  trees; every step's environment reading the stage dir). With the old table, TLC still
  passed every scenario, because it checks the prerequisites *against* the table. That
  is the A1 gap in action. See [assumptions.md](assumptions.md).
- **`SKIP`-only plans are trivially safe**, since `SKIP` touches no tree.
- **The harness can fail.** With `--mutate`, one kind of edge is dropped and the static
  check is turned off, so TLC must find the race by exploring. In the coarse tier,
  `no-raw` fails 17 of 22 scenarios, `no-waw` fails 15 and `no-war` fails 8, each with a
  `QuiescentConverges` counterexample.
- **Write-after-read edges are necessary.** With the original table, `--mutate
  no-war` passed every coarse scenario. With the audited table, every step reads the
  stage dir for its environment, so a `STAGE` must wait for earlier readers such as a
  spliced `PULL`. `no-war` now fails 8 coarse scenarios, and 9 in each of the finer
  tiers.
- **Not covered:** organize-to-overlay (it needs the partitions feature as well),
  overlay plans with prior state, `REAPPLY` actions (they don't occur in clean overlay
  plans), and partitions. A1 is now partly verified by tracing; see
  [assumptions.md](assumptions.md).

#### 8.7.2 The general theorem

**The general theorem** (for TLAPS or a paper proof; TLC covers only the concrete
plans): if `Prereq(i)` contains, up to transitivity, every `j < i` that conflicts with
`i`, then each quiescent state agrees with the fold over the completed actions.
Termination requires a separate progress argument. *Sketch, by induction on `Finish` events.*
When `i` starts, every earlier writer of a resource in `R(i)` has finished, because it
is a prerequisite. No later writer of such a resource has started: it would conflict
with `i`, so it would have `i` as a prerequisite. So `i` reads exactly what it reads in
the plan. The writers of each resource are totally ordered by their prerequisites, so
the last writer is the plan's last writer. Each step of this argument is one of the TLC
invariants, which makes it a candidate for an inductive invariant in Apalache. An
inductive invariant `AJ` built from these facts is now machine-checked with Apalache
for a few concrete plans (base, overlay, and a failing action), with
sequencer-only-edges negative controls and a reachability witness for the failure:
[model/apalache/](model/apalache/) and
[verification-report.md §5](verification-report.md#5-apalache-an-inductive-invariant-check).
The parametric safety theorem over a `SlotCore` transcription is proved with TLAPS
([model/tlaps/SlotCoreProof.tla](model/tlaps/SlotCoreProof.tla)): for
arbitrary plans under the closure-form `Sufficient` hypothesis and the module
assumptions `PlanRes`, `Fails \subseteq 1..N` and `PrereqBackward`, `Main`
derives `Spec => []QConv` over the transition system including failed
actions, and `FailureMain` derives `Spec => [](SameFailure /\ Converges)`,
the drain failure contract of [§8.6](#86-failure-semantics); this includes
the supporting lemmas, the invariant assembly and the final temporal steps
([verification-report.md §5.1](verification-report.md#51-tlaps-the-parametric-proof-module)).
A failed action still writes nothing in `SlotCore`, so partial writes on
failure (M1) remain outside the model. Companion proofs establish equation-level
fold and ancestor bridges, sparse-edge sufficiency, and a decreasing progress
rank. They do not prove eventual termination, tracker implementation correctness,
or a refinement between the proof and original transition systems.

#### 8.7.3 What the races would do

The counterexamples are races over abstract resources. This section translates each
one into what a parallel executor without conflict edges would actually do. The
consequences are **inferred from the code paths**, and haven't been observed, because
no parallel executor exists yet. Two things decide how serious each race is: whether
the run *fails* or silently *differs*, and whether the damage outlives the run (stale
step state).

| # | Race | Code | Consequence | Kind |
|---|---|---|---|---|
| R1 | `STAGE(p)` while another part's `BUILD(q)` is in flight | The collision check scans every part's install dir (`executor.py:257-260`, `collisions.py:80-101`) | (a) **Missed or late collision.** Serially, a conflict with `q` is reported before `p` stages anything. In parallel, `p` may stage first and the error comes later at `STAGE(q)`, leaving a partly populated stage tree. If the plan has no `STAGE(q)` (target `BUILD`), the collision isn't reported at all. (b) **Spurious crash.** Files that disappear during the walk (build tools rewriting their outputs) can raise `FileNotFoundError` in the check. | Different failure; partial side effects |
| R2 | Two `STAGE`s, or two `PRIME`s, at once | Destructive `unlink` + `link` into the shared tree (`migration.py:110-128`) | Identical-content paths, which the collision check allows, race on unlink-then-link: `FileExistsError` or `FileNotFoundError`. Directory creation and backstage writes race in the same way. Migration-state bookkeeping can record files the other part removed. | Spurious failure; corrupted shared tree |
| R3 | `PRIME(p)` while a `STAGE` is in flight | `PRIME` selects from the shared stage tree (`step_handler.py:304-365`) | The prime tree **silently misses files**, or holds a half-written file, and the prime state is recorded as complete. A later run won't redo it. | **Silent wrong result, persisted** |
| R4 | `BUILD(c)` before or during `STAGE(a)`, with `c` not depending on `a` | The stage dir is on the build search paths (`environment.py:102`) | Serially, `c` is built with `a`'s staged headers, libraries and `.pc` files visible. In parallel it may build without them, or with half of them. Configure checks then detect different features, and **different binaries are produced without any error**, varying from run to run. | **Silent nondeterminism** |
| R5 | Two `OVERLAY` steps, or an overlay step and a viewer `BUILD`, at once | One mount point, an ordered layer stack (`overlay_manager.py:100-138`, `part_handler.py:378, 407, 486`) | Either the second mount fails, or a layer is built on the wrong lower layers (`b`'s overlay packages installed without `a`'s layer underneath). The layer hashes were computed during planning assuming the serial order, so the step state records a consistent stack that doesn't exist, and a re-run trusts it. | Failure, or **silent wrong result, persisted** |

R3, R4 and R5 are the dangerous ones: they produce a successful run with a different
result, and in R3 and R5 the difference is persisted in step state. That's what makes
the conflict edges a *correctness* requirement rather than a robustness fix.

**Do they invalidate the proposal?** No. They invalidate one reading of it: that the
prerequisites can be the dependencies the sequencer already tracks. The structure
stands: an unchanged serial plan, prerequisites attached to actions, `N` slots, and
`N = 1` behaving as today. With conflict edges computed in the same place
(`_add_action`), every race above is excluded and all 22 scenarios check. The price is
parallelism: `STAGE`, `PRIME` and `OVERLAY` stay serial, and every `STAGE` fences the
`BUILD`s around it (§8.8). §8.9 looks at how to buy that back.

**A latent issue that R4 exposes.** Even serially, a part can depend on an unrelated
part's staged files just because of plan order. Renaming a part can change which parts
it sees. That's a reproducibility problem today, independent of parallelism, and is
worth raising upstream on its own.

### 8.8 How much parallelism remains

The conflict edges are coarse, so it's worth knowing what they leave:

- **`PULL`** conflicts only with its own part's later steps, and with A3's cache
  resource if one is added. All `PULL`s can run concurrently, and they overlap with
  `OVERLAY` and `BUILD` of other parts; after Phase 0.2 also with `STAGE`.
- **`BUILD`** conflicts with every `STAGE` (it reads `stage`, and the collision check
  reads its install dir). A `STAGE` therefore acts as a **fence**: `BUILD`s before it
  in the plan finish first, and `BUILD`s after it wait. Between fences, `BUILD`s run
  concurrently. With no `after` edges, the step-major plan puts every `BUILD` before
  every `STAGE`, so **all `BUILD`s run concurrently**. Each `after` edge splices a
  dependency's `STAGE` into the `BUILD` phase and adds one fence.
- **`OVERLAY`**, **`STAGE`**, **`PRIME`** and overlay-viewer `BUILD`s stay serial.

Two refinements would remove most of the fences, but each one changes behaviour and
must be judged separately:

1. **Narrowing the collision check's footprint** to the install dirs of parts already
   staged. This changes *when* a collision is reported, not *whether* one is, as long
   as a later `STAGE` of the colliding part is in the plan. It isn't R1 for plans that
   stop at `BUILD`.
2. **Narrowing `BUILD`'s read of `stage`** to the parts it depends on (transitively).
   Today a part can silently build against an unrelated part's staged files if the
   plan order happens to put that `STAGE` first. That's arguably a latent
   reproducibility bug, but projects may depend on it, so it's a behaviour change.

Neither refinement is needed for correctness. They trade strict R1 equivalence for
more parallelism, and they belong in a later phase. §8.9 works them out, together with
the model checks that cover them.

### 8.9 Tightening the footprints so that different steps overlap

**Question:** can the checks be tightened so that the races of §8.7.3 stay impossible,
while actions of *different* steps (a `STAGE` and a `BUILD`, a `PRIME` and a `STAGE`)
run concurrently?

**Answer:** yes, but not for free. The executor may overlap two actions exactly when
their footprints don't conflict, and a footprint must over-approximate what the action
really touches (A1). So there are two ways to get more overlap:

1. **Make the footprints more precise where the code already touches less.** This is
   pure precision. It preserves R1 and changes nothing in craft-parts. There's little
   left to gain this way: the coarse table already follows the code, and each coarse
   resource really is read or written as a whole.
2. **Change the implementation so that it touches less, and enforce it.** Smaller
   footprints then become *true by construction*, not assumed. This changes what a step
   can see, so it's a behaviour change and must be opt-in. Within the opt-in mode, the
   requirement "`N > 1` gives the same result as `N = 1`" still holds and is checked the
   same way, because the `N = 1` run uses the same mode. What changes is the reference
   result: it's no longer today's.

#### 8.9.1 Where the fences come from

| Fence | Cause | R1-preserving fix? |
|---|---|---|
| F1: `STAGE(p)` waits for every earlier `BUILD`, and every later `BUILD` waits for `STAGE(p)` | The collision check reads every install dir | **Not on its own.** The check could read *manifests* published atomically when each `BUILD` finishes, rather than live directories. That removes the crash in R1(b). But every `BUILD` also reads the shared stage tree (F2), so the same pairs stay ordered. Removing F1 also needs a two-phase edge (§8.9.3). |
| F2: every `BUILD` after a `STAGE` in the plan waits for it, even without an `after` edge | `BUILD` reads the whole shared stage tree (`environment.py:102`) | **No.** Under R1, a build really can depend on any part staged before it (race R4). This is a true data dependency of today's semantics. |
| F3: `STAGE`s are serial, and so are `PRIME`s | Destructive writes into one shared tree (`migration.py:110-128`) | `PRIME`: yes, via per-part prime trees and a commutative merge, because every primed path comes from the same stage tree (§6.1). `STAGE`: only after the §6.1 redesign. |
| F4: overlay-touching actions are serial | One mount point and an ordered layer stack | No, by design (§2). |
| F5: actions of a part that adopts a project variable fence scriptlets that read it | `craftctl set` / `craftctl get` (`step_handler.py:640-690`) | No. Reading a variable that hasn't been set yet is an error in the serial run. |

F2 is the fence that matters. It's what serialises the `BUILD` waves in `waves`, and it
can only go away by changing what a build sees.

#### 8.9.2 The opt-in tiers

The prototype implements two opt-in tiers next to `coarse`
(`prototype/craft_parts_prereqs/footprints.py`):

| Tier | What changes | Footprint change |
|---|---|---|
| `coarse` | Nothing. craft-parts as implemented. | §8.4 table |
| `strict-deps` | Each part stages into its own tree. A `BUILD` sees only the stage trees of the parts it depends on (transitively), assembled at the usual stage path. The collision check compares a part with the parts **already staged**, not with every install dir. | `BUILD(p)` reads `stage:q` for `q ∈ deps*(p)`, not `stage`. `STAGE(p)` reads `install:p` and every `stage:q`, and writes `stage:p`. `PRIME` reads every `stage:q`. |
| `per-part-prime` | `strict-deps`, plus per-part prime trees merged at the end. | `PRIME(p)` reads every `stage:q` and writes `prime:p`. |

Results on the same 22 real plans, all model-checked:

| Tier | Total work | Sum of critical paths | Bound on speedup | Cross-step pairs that may overlap |
|---|---|---|---|---|
| `coarse` | 872 | 584 | 1.49× | 83 |
| `strict-deps` | 872 | 551 | 1.58× | 181 |
| `per-part-prime` | 872 | 528 | 1.65× | 181 |

Aggregates over small scenarios understate the effect. Most scenarios are dominated by
their own `after` chain, which no tier can shorten. The scenario built to show the fence
does show it:

| `waves` (`a`, `b after a`, `c`, `d after c`, `e`, `f after e`) | Critical path | Cross-step pairs |
|---|---|---|
| `coarse` | 54 | 5 |
| `strict-deps` | 32 | 36 |
| `per-part-prime` | 28 | 36 |

In `coarse`, each spliced `STAGE` fences the builds into a wave: `{a}`, `{b, c}`,
`{d, e}`, `{f}`. In `strict-deps`, `a`, `c` and `e` build together, `b`, `d` and `f`
follow their own dependency, and `STAGE(a)` overlaps `BUILD(c)` and `BUILD(e)`. Those
are steps from different stages running concurrently, and TLC confirms that every
interleaving gives the 1-slot result of the same tier.

#### 8.9.3 What tightening requires of the verification

Each tier keeps the same proof structure: footprints, prerequisites from conflicts, and
the TLC checks of §8.7. A tier is only sound if its footprints are true, and the finer
the tier, the more that rests on the implementation. Three additions make that
checkable rather than assumed:

1. **Enforce the footprint, don't trust it.** In `strict-deps`, a build must *not be
   able* to see an undeclared stage tree. Give each build a private view of the stage
   path that contains only its dependencies' trees. That can be a bind or overlay mount
   in a private mount namespace, or a composed directory of hard links or reflinks.
   Then the `BUILD` row of the footprint holds by construction, and race R4 is
   impossible rather than merely unscheduled. That's stronger than the coarse tier,
   where A1 for scriptlets is still an assumption. Keeping the same path matters,
   because builds embed stage paths (rpaths, `.pc` prefixes).
2. **Two-phase edges for atomically published resources.** The model reads at `Start`
   and writes at `Finish`. For a resource that is read once at start and published
   atomically at finish, such as in-memory manifests or project variables, a
   write-after-read conflict only needs "the writer *finishes* after the reader
   *starts*", not "the writer *starts* after the reader *finishes*". `SlotCore` would
   take a second relation, `CommitPrereq(i)`, with `Finish(i)` enabled only once
   `CommitPrereq(i) ⊆ started`. That's what would make the manifest-based collision
   check (F1) pay off. It's sound only for resources that really are
   snapshot-read and atomically published. It's not modelled yet, and it's not sound for
   directory trees, which builds read throughout their run.
3. **Audit the remaining assumptions at run time.** Anything not enforced by
   construction (scriptlets, plugins, callbacks) can be checked with filesystem access
   tracing (fanotify or `strace -f -e trace=%file`) in CI. An access outside the
   declared footprint is a test failure. This turns A1 from an assumption into a tested
   property for the projects in the test suite.

#### 8.9.4 Compatibility

`strict-deps` changes results for projects where a build silently uses an unrelated
part's staged files. That's exactly the R4 behaviour, and it's arguably a latent bug
(§8.7.3), but it's still a change, so the tier must be opt-in, for example a project or
feature flag. Two practical aids:

- **A migration check.** Run the `coarse` and `strict-deps` serial plans and diff the
  results. Any difference names a missing `after` edge.
- **Run-time detection in `coarse`.** Trace which stage files each build opens, and
  warn when they belong to a part that isn't a dependency. This finds the R4 cases
  without changing behaviour.

The `per-part-prime` tier only changes *how* the prime tree is written, not what it
contains. Every primed path is copied from the same stage tree, so identical paths
carry identical content and the merge is commutative. Unless `override-prime`
scriptlets or callbacks observe the shared prime tree, it could ship without changing
results. Parts that have such scriptlets must keep the coarse `PRIME` footprint.

### 8.10 Recommended next steps

1. Settle A2 (processes or threads) and the failure and output contract of §8.6.
2. ~~Implement the footprint table and the prerequisite computation.~~ **Done as a
   prototype** outside craft-parts (`prototype/`, §8.4), as a `Sequencer` subclass
   hooking `_record_action`. Upstreaming it means moving the same code into `Sequencer`,
   behind a new API, with `plan()` and `Action` equality unchanged.
3. ~~Feed real prerequisite sets to the model.~~ **Done** (§8.7.1). The harness takes the
   prerequisites from the sequencer itself and cross-checks them with an independent
   implementation.
4. Extend the harness to cover organize-to-overlay (with partitions), overlay plans
   with prior state and `REAPPLY`, and application callbacks. The prototype already
   covers partitions and an incremental `RERUN` plan; the remaining overlay cases
   need a root-enabled execution environment.
5. Prototype the slot executor itself, in the same directory: a process pool that
   dispatches against the prerequisites, with the drain policy and ordered output of
   §8.6. Then run the `N = 1` versus `N > 1` differential tests on real projects.
6. Add the footprint audit (A1, §8.9.3 item 3). Run it first in `coarse` mode as an R4
   detector.
7. For more overlap between steps, decide whether `strict-deps` (§8.9) is wanted as an
   opt-in mode. If it is, model the two-phase edges of §8.9.3 in `SlotCore` before
   relying on manifest-based collision checks.
8. Carry the Apalache-checked invariant `AJ` ([model/apalache/](model/apalache/))
   towards a TLAPS proof of the general theorem (§8.7.2). `SlotCoreProof.tla`
   proves a conditional safety theorem for arbitrary plans over a transcription
   under `Sufficient`, `PlanRes`, `Fails \subseteq 1..N` and
   `PrereqBackward`. Transition-system refinement and eventual termination
   remain open. Extend the models to partial writes on failure, two-phase
   edges and more Apalache plans.
