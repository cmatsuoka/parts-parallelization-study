# The craft-parts lifecycle as implemented

An investigation of the lifecycle implemented by `canonical/craft-parts` @ `9eab0954`
(branch `work/CRAFT-5309-fail-to-organize-directory`), as the subject for the formal
definition described in [formalization.md](formalization.md).

Every claim here is traceable to a specific location in the code under study; the file
and line references are collected in [§7](#7-index-of-code-references).

| | |
|---|---|
| Scope | The `PULL`, `OVERLAY`, `BUILD`, `STAGE` and `PRIME` steps; the planning/execution split; the part dependency graph; the shared work directories parts interact through. |
| Out of scope | The parts YAML schema (covered by pydantic), the plugin framework's internals, the source handlers' internals. |

---

## 1. The two phases

`LifecycleManager` (`craft_parts/lifecycle_manager.py:41`) owns a `Sequencer` and an
`Executor`. The contract between them is a list of `Action` objects
(`craft_parts/actions.py`).

**Planning** — `LifecycleManager.plan()` → `Sequencer.plan()`
(`craft_parts/sequencer.py:74`). Reads persistent state from disk into an in-memory
`_StateDB`, decides what each `(part, step)` needs, and produces a **list** of actions.
The sequencer never writes to disk (`craft_parts/sequencer.py:40-41`).

**Execution** — `LifecycleManager.action_executor()` → `Executor.execute()`
(`craft_parts/executor/executor.py:152`). The executor is documented as "stateless: no
information is kept from the execution of previous parts"
(`craft_parts/executor/executor.py:50-51`) — but this is only true of the *Python
objects*. The **filesystem** is the real channel between actions, and it is emphatically
not stateless.

The driver in `craft_parts/main.py:154-158` is a plain serial loop:

```python
with lcm.action_executor() as ctx:
    for action in actions:
        ...
        ctx.execute(action, stdout=output_stream, stderr=output_stream)
```

> **Scope decision.** Planning stays fully serial — it is decision-making over
> in-memory state, not I/O, so parallelising it buys nothing and costs a proof
> obligation. The planner *may* change its output (from a total order to a partial
> order), but its computation stays single-threaded. Execution is what gets
> parallelised. See [README.md](README.md#scope-decision).

---

## 2. The step lattice

`Step` is an `IntEnum` (`craft_parts/steps.py:28-47`):

```
PULL(1) < OVERLAY(2) < BUILD(3) < STAGE(4) < PRIME(5)
```

`Step.previous_steps()` (`craft_parts/steps.py:52-68`) yields the chain
`PULL → [OVERLAY] → BUILD → STAGE → PRIME`, where `OVERLAY` is present only when the
overlay feature is enabled. `Step.next_steps()` (`craft_parts/steps.py:70-86`) is its
inverse and drives the "clean this step and everything after it" cascade.

So one part's lifecycle is a **chain** — a total order over five nodes. Across parts,
the step index induces a *partial* order: part *p*'s `BUILD` must precede part *p*'s
`STAGE`; part *p*'s `STAGE` must precede part *q*'s `BUILD` if *q* `after`s *p*.

Note that the `OVERLAY` step's presence depends on `Features().enable_overlay`, a
process-global singleton (`craft_parts/features.py:28-46`). The feature flags are
therefore part of the model's parameters, not constants.

---

## 3. The part order

`sort_parts()` (`craft_parts/parts.py:1351-1399`) produces a **deterministic total
order** over parts:

1. Base order is alphabetical by part name.
2. Parts that `organizes_to_overlay` are moved to the end — their overlay-producing
   build must run last (ST-158).
3. The list is then topologically adjusted so that a part mentioned in some other part's
   `after` list is pushed later.
4. A dependency cycle raises `PartDependencyCycle`
   (`craft_parts/parts.py:1295-1348`, `craft_parts/errors.py:92-107`).

The same pure function is called independently by the sequencer
(`craft_parts/sequencer.py:57`) and the executor
(`craft_parts/executor/executor.py:78`), and the two must agree.

**The alphabetical base order is arbitrary.** It is a deterministic tie-break, not a
semantic requirement. A parallel implementation is free to break ties differently,
*provided* the result is invariant — which is exactly the confluence condition
(T2, [formalization.md §3](formalization.md#3-the-theory)).

---

## 4. Inter-part dependencies

There is exactly **one** inter-part dependency mechanism: the `after` key
(`craft_parts/parts.py:258-280`). `PartSpec` is declared with `extra="forbid"`, so
`dependencies`, `build-dependencies`, `before` and friends are all hard validation
errors. `Part.dependencies` is a thin alias over `spec.after`
(`craft_parts/parts.py:1080-1085`).

`dependency_prerequisite_step()` (`craft_parts/steps.py:89-114`) lifts a dependency edge
to a *step-level* edge:

| Dependent's step | Dependency kind | Prerequisite step on the dependency |
|---|---|---|
| `PULL` | any | none |
| `OVERLAY` | any | none |
| `BUILD` | ordinary dependency | `STAGE` of the dependency |
| `BUILD` | dependency organizes into the overlay | `BUILD` of the dependency (ST-158) |
| `BUILD` | dependency declares overlay content | `OVERLAY` of the dependency (ST-158) |
| `STAGE` | any | `STAGE` of the dependency |
| `PRIME` | any | `PRIME` of the dependency |

This is the **core of the dependency graph** the formal model must capture. It is
*step-indexed*, not just part-indexed: `p.STAGE → q.BUILD` and `p.PRIME → q.PRIME` are
different edges over the same pair of parts. The function is the single most important
thing to transcribe faithfully into the model.

`part_dependencies(part, recursive=True)` (`craft_parts/parts.py:1402-1423`) computes the
transitive closure, which is what the dirty check uses
(`craft_parts/state_manager/state_manager.py:428-458`).

Names in `after` are validated against the parts data at build time
(`craft_parts/lifecycle_manager.py:418-421`).

---

## 5. The planner

`Sequencer._add_all_actions()` (`craft_parts/sequencer.py:102-123`) is the heart of the
plan:

```python
for current_step in [*target_step.previous_steps(), target_step]:
    for part in selected_parts:
        self._add_step_actions(current_step=current_step, target_step=target_step,
                               part=part, reason=reason,
                               rerun_target_step=rerun_target_step)
```

This is a **step-major barrier schedule**: *all* parts' `PULL`s, then *all* parts'
`OVERLAY`s, then *all* `BUILD`s, then *all* `STAGE`s, then *all* `PRIME`s — with parts
inside each step in `sort_parts()` order. The narrative documentation states the same
rule (`docs/common/craft-parts/explanation/lifecycle.rst`).

Dependency ordering is imposed *recursively, during planning*:
`_run_step()` calls `_process_dependencies()` (`craft_parts/sequencer.py:234-249`,
`:259`) before adding the action for the part's own step, which in turn calls
`_add_all_actions()` for the dependency's prerequisite step. That is why the plan for
`A after: [C]` comes out as `Build C → Stage C → Build A`.

For each `(part, step)` the planner picks exactly one of five outcomes
(`craft_parts/sequencer.py:143-229`):

1. **Never ran** → `_run_step()` → `ActionType.RUN`.
2. **Dirty** — properties of interest changed, project options changed, or a dependency
   was re-staged → `_rerun_step()` → `ActionType.RERUN` (clean + run).
3. **Overlay changed** → `ActionType.REAPPLY` (overlay) or rerun (build/stage).
4. **Outdated** — an earlier step ran after this one, or the source changed →
   `ActionType.UPDATE` for `PULL`/`OVERLAY`/`BUILD`, rerun for `STAGE`/`PRIME`.
5. **Otherwise** → `ActionType.SKIP` — but the action is *still emitted*, because it
   carries the project variables that must be restored into `ProjectInfo`
   (`craft_parts/sequencer.py:221-229`, `craft_parts/executor/executor.py:248-255`).

The dirty/outdated decisions use a **logical clock**: `_StateDB` wraps each
`(part, step)` state in a `_StateWrapper` carrying a monotonic `serial`
(`craft_parts/state_manager/state_manager.py:61-79`), assigned in the order states are
set. `is_newer_than()` compares serials, and that comparison is what makes "a
dependency was re-staged" detectable
(`craft_parts/state_manager/state_manager.py:432-445`). On startup the serials are
reconstructed by sorting state files by mtime
(`craft_parts/state_manager/state_manager.py:536-558`).

**Consequence.** The plan is *not* a pure function of (specification, on-disk state); it
is a function of (specification, on-disk state, **iteration order**), because the
serials are allocated during planning in iteration order and `mark_step_updated()`
(`craft_parts/state_manager/state_manager.py:460-466`) mutates them mid-plan. This is
one reason the scope decision to keep planning serial is the right one — and it is also
why the *plan* must be treated as an **input** to the parallel execution model rather
than something the model produces.

---

## 6. The executor

`Executor.execute()` (`craft_parts/executor/executor.py:152-170`):

```python
for act in actions:
    self._run_action(act, stdout=stdout, stderr=stderr)
```

`_run_action()` (`:233-263`) dispatches on `ActionType` and then on `Step` to a
`PartHandler` method. Notable global steps:

- `prologue()` (`:109-142`) — installs build packages and build snaps on the **host**,
  cuts build slices, verifies plugin environments, installs overlay base packages, runs
  the prologue callback, and sets the global
  `packages.Repository.stage_packages_filters`. This is already a **natural barrier**,
  and it is host-global.
- `epilogue()` (`:144-150`) — sets `ProjectInfo.execution_finished = True` and runs
  the epilogue callback.
- Before every `STAGE` action, `check_for_stage_collisions()` is called
  (`:257-260`) — see [§8.7](#87-collision-checking-is-a-pre-flight-check-not-a-lock).

`PartHandler.run_action()` (`craft_parts/executor/part_handler.py:265-318`) is where the
per-step side effects live:

- **PULL** (`:320-355`) — clears the part's source dir, fetches stage packages and
  snaps, runs `override-pull`.
- **OVERLAY** (`:357-450`) — mounts the overlay stack *up to this part*, installs
  overlay packages in a chroot, runs the overlay script, applies filters.
- **BUILD** (`:452-562`) — unpacks stage packages into the part's install dir, copies
  src → build dir, optionally mounts the overlay, runs the build script or plugin, then
  `organize_files()`.
- **STAGE** (`:589-644`) — migrates overlay files to stage, migrates the part's install
  dir into the **shared stage tree**, migrates the export dir into the shared
  backstage.
- **PRIME** (`:646-701`) — migrates overlay files to prime, migrates the **shared stage
  tree** into the **shared prime tree**, runs `override-prime`.

Two facts here matter for the parallel design:

- The `override-stage` and `override-prime` scriptlets run with their **cwd set to the
  shared stage / prime directory**. A user script can therefore observe a partially
  staged tree. Under the current serial schedule that observation is well-defined; under
  a parallel schedule it would not be. This is an *observable semantic difference* that
  the model must surface rather than hide.
- Every step calls `_make_dirs()` (`:1306-1324`), which creates the shared stage, prime
  and overlay directories and the default-partition alias symlinks — a check-then-create
  sequence (`:1235-1264`) that is a race under concurrency.

---

## 7. Why the lifecycle is serial today

Three independent mechanisms:

| # | Mechanism | Location | Nature |
|---|---|---|---|
| S1 | Step-major barrier schedule | `craft_parts/sequencer.py:114-123` | A property of the *plan*, not of the planner's computation |
| S2 | Serial execution loop | `craft_parts/executor/executor.py:169-170` | Execution-level — this is what must change |
| S3 | Total order over parts | `craft_parts/parts.py:1351-1399` | Incidental convention |

S1 and S3 are *conservative choices*, not necessities. The documented rule ("`PULL` all
parts before running further steps") is stronger than the dependency relation requires:
with `after` edges, `q.BUILD` needs only `p.STAGE`, not "all parts staged". Relaxing S1
is where most of the parallelism lives — and it is a change to the planner's *output*,
which the scope decision permits.

S2 is where the work is.

---

## 8. Shared resources and interference

This is the inventory the formal model must represent. Each resource is classified:

- **Private** — touched by exactly one part; no interference possible.
- **Shared-ordered** — shared, and the operations are order-sensitive.
- **Shared-exclusive** — shared and mutually exclusive; needs a lock or a barrier.
- **Shared-commutable** — shared, and the operations commute. *Not true today* for the
  stage tree.

### 8.1 Directory layout

`ProjectDirs` (`craft_parts/dirs.py:43-70`) defines the project-wide trees:

```
work_dir/parts/<name>/{src,build,export,install,state,cache,run,layer,stage_packages,stage_snaps}
work_dir/stage          (+ work_dir/partitions/<p>/stage)   SHARED
work_dir/prime          (+ work_dir/partitions/<p>/prime)   SHARED
work_dir/backstage                                                   SHARED
work_dir/overlay/{overlay,packages,work}                          SHARED, EXCLUSIVE
work_dir/build-slices                                               SHARED
```

`Part.stage_dir` and `Part.prime_dir` resolve to the project-wide directories
(`craft_parts/parts.py:1049-1077`), **not** to per-part directories. With partitions
enabled, each partition has its own tree, but parts within a partition still share it.

### 8.2 The shared stage tree — the central interference

The most important entry in the inventory, because it is the only channel through which
most part-to-part data flow happens, and it is both read and written by different steps.

- **Written** by every part's `STAGE` step, via
  `migrate_files(srcdir=part_install_dir, destdir=stage_dir)`
  (`craft_parts/executor/step_handler.py:240-282`).
- **Read** by every part's `BUILD` step: the shared stage dir is on the part's compiler
  and linker search path (`craft_parts/executor/environment.py:101`,
  `paths = [part.part_install_dir, part.stage_dir]`), feeding `PATH`, `CPPFLAGS`,
  `CFLAGS`, `CXXFLAGS`, `LDFLAGS` and `PKG_CONFIG_PATH`.
- **Read** by every part's `PRIME` step (it is the source of the prime migration).
- Exposed to user scriptlets as `CRAFT_STAGE`
  (`craft_parts/executor/environment.py:186-187`).

Two consequences:

1. **`BUILD` of part *q* may observe the staged output of part *p*.** This is precisely
   what the `after` mechanism is for: `after: [p]` forces `p.STAGE` before `q.BUILD`.
   The `after` edge is *not* decoration — it is the declaration of a real data
   dependency through the shared tree. **Any parallelisation that relaxes the barrier
   must derive the `after` edges from the observed data dependencies, or it will change
   results.**
2. **The write is destructive.** `migrate_files()` does `if dst.exists(): dst.unlink()`
   followed by `link_or_copy()` (`craft_parts/executor/migration.py:110-128`). Two parts
   staging an overlapping path do not commute. The built-in migration of path-disjoint
   file sets does commute, but that is not enough to parallelise whole `STAGE` actions:
   `override-stage` runs in the shared stage directory, and directory, overlay, backstage
   and process-global operations still require separate conflict analysis.

Additionally, the staged file is a **hard link** to the part's install-dir file
(`craft_parts/utils/file_utils.py:149`, `os.link`), and the post-migration fixup
rewrites `.pc` files **in place** through that shared inode
(`craft_parts/packages/normalize.py:195`, `fileinput.input(..., inplace=True)`). Two
parts fixing up the same `.pc` path concurrently would interleave truncate/rewrite on
one inode.

### 8.3 The overlay stack — strictly ordered, exclusive

The overlay is a **single** overlayfs mount at `work_dir/overlay/overlay` with a single
workdir, and the layer stack is a chain over the **global part order**
(`craft_parts/overlays/overlay_manager.py:100-138`):

```python
index = self._part_list.index(part)
lowers = [self._base_layer_dir]
lowers.extend(self._layer_dirs[0:index])
...
self._overlay_fs = OverlayFS(lower_dirs=lowers, upper_dir=upper,
                             work_dir=self._project_info.overlay_work_dir)
self._overlay_fs.mount(self._project_info.overlay_mount_dir)
```

The layer hash is likewise a **hash chain** over the ordered part list
(`craft_parts/overlays/layers.py:42-76`), and every part's `BUILD` and `STAGE` state
embeds the hash of the *whole* stack. Changing part *n*'s overlay content invalidates
the build state of *every* part, including parts earlier in the order.

The overlay→stage migration is a **single-writer** operation guarded by a check-then-act
on a shared file (`craft_parts/executor/part_handler.py:940-998`), and it walks the
layers **top-to-bottom** in reverse.

**Verdict: the overlay is the hardest blocker.** Two overlay mounts cannot coexist; the
stack is inherently ordered; and parts that "organize to overlay" write directly into
the shared overlay mountpoint (`craft_parts/parts.py:972-984`).

### 8.4 Project variables — shared, write-once

`ProjectInfo.project_vars` (`craft_parts/infos.py:612-615`) is a single shared mutable
object. `set_project_var()` (`craft_parts/infos.py:730-774`) enforces **write-once**
semantics and raises `RuntimeError` on a second write. Mutation happens:

- during step execution, via the `craftctl set` control API
  (`craft_parts/executor/step_handler.py:645-667`), whose transport is a per-scriptlet
  `AF_UNIX` socket — so the *transport* is parallel-safe, but the *target* is not;
- on `SKIP` actions, from the persisted per-part state
  (`craft_parts/executor/executor.py:248-255`).

`get_project_var()` (`craft_parts/infos.py:776-795`) refuses non-raw reads during
execution, but `craftctl get` uses `raw_read=True`, so a part *can* read a variable
another part has not yet set.

**Verdict:** concurrent writes have a nondeterministic winner; concurrent reads have no
defined value. Project variables must be either namespaced per part or funnelled through
a serialized commit point.

### 8.5 Host package manager and shared caches

- `packages.Repository.stage_packages_filters` is a **class attribute** on the
  repository (`craft_parts/packages/base.py:36-39`) mutated through a dynamic proxy
  (`craft_parts/packages/__init__.py:63-68`). Set once in the prologue — fine.
- `Ubuntu.refresh_packages_list()` is memoized with
  `@functools.lru_cache(maxsize=1)` (`craft_parts/packages/deb.py:649-668`), and the
  overlay manager deliberately calls `cache_clear()` to force a refresh
  (`craft_parts/overlays/overlay_manager.py:186-194`). The underlying operation mutates
  the **host's** `/var/lib/apt`, under dpkg's own locks.
- `install_packages()` mutates the host system via `apt-get`/`dpkg`
  (`craft_parts/packages/deb.py:744-830`). This happens once in the prologue — a
  natural barrier.
- The apt *stage cache* under `cache_dir/stage-packages` is destructively rebuilt
  (`rmtree` + `copytree`) per fetch
  (`craft_parts/packages/apt_cache.py:153-182`, `craft_parts/packages/deb.py:885-906`).
  It is a **project-wide** cache, not a per-part one.
- The source `FileCache` under the shared XDG cache does `shutil.copyfile` guarded only
  by `if not cached_file_path.is_file()`
  (`craft_parts/sources/cache.py:44-52`) — a TOCTOU race between parts sharing a
  source key.

### 8.6 Shared trees: stage, prime, backstage

- **Stage** — see [§8.2](#82-the-shared-stage-tree--the-central-interference).
- **Prime** — `PRIME` migrates the shared stage tree into the shared prime tree
  (`craft_parts/executor/step_handler.py:341-365`), and `override-prime` runs with cwd
  set to the shared prime dir.
- **Backstage** — the `STAGE` step migrates each part's export dir into the shared
  backstage (`craft_parts/executor/step_handler.py:249`, `:287`).
- `clean_shared_area()` (`craft_parts/executor/migration.py:143-194`) removes files from
  the shared stage/prime trees based on the state of *all* parts — so a `RERUN` action
  for one part can delete files another part staged.

### 8.7 Collision checking is a pre-flight check, not a lock

`check_for_stage_collisions()` (`craft_parts/executor/collisions.py:33-61`) is called
before **every** `STAGE` action (`craft_parts/executor/executor.py:257-260`). It reads the
install-dir contents of **all** parts
(`craft_parts/executor/collisions.py:80-104`) plus the overlay layer contents, and
raises `PartFilesConflict` / `OverlayStageConflict` when two parts would write the same
path with different content.

It is advisory: it has no lock, it is not atomic with respect to the staging it
precedes, and the actual write (`migrate_files`) is a destructive `unlink` + `link`.
Under concurrency, a passing check says nothing about the outcome.

### 8.8 Process-global Python state

Not domain-level hazards, but real blockers for a *thread-based* parallel executor:

| Item | Location | Hazard |
|---|---|---|
| `os.chdir` around build-env generation | `craft_parts/executor/part_handler.py:1457`, `:1462` | **Process-wide cwd mutation.** With threads, part *B*'s relative-path work runs inside part *A*'s build directory. |
| `filesets` resolved-path LRU caches cleared mid-scan | `craft_parts/executor/filesets.py:220-221` | Process-global cache mutated during a scan. |
| `Features` singleton | `craft_parts/features.py:28-46` | Process-global; raises if re-initialised. `Step.previous_steps()` depends on it. |
| `apt_pkg.config` global mutations | `craft_parts/packages/apt_cache.py:97-151` | Process-global apt configuration. |
| `TimedWriter._last_write_time` | `craft_parts/utils/os_utils.py:36-70` | Unsynchronised class attribute; also *serialises* all state writes. |
| `os.environ["PARTS_CTL_SOCKET"]` | `craft_parts/ctl.py:68` | Per-scriptlet env var. |
| `Executor._handler` + `itertools.tee` | `craft_parts/executor/executor.py:84`, `:265-291` | Race on handler creation. |
| Callback registries | `craft_parts/callbacks.py:61-65` | Module-global lists. |
| `chroot` = `fork()` + `os.chroot()` | `craft_parts/overlays/chroot.py:87-98`, `:136-140` | Forking a multi-threaded parent is unsafe; `mount(2)` calls happen in the *parent*. |

**Implication:** a *process*-based parallel executor (fork per part) sidesteps most of
this; a *thread*-based one does not. This is an input to the design of the parallel
version and must be recorded in the model as an assumption.

### 8.9 Parallelism that already exists

`parallel_build_count` (`craft_parts/infos.py:434`, `:573-575`) is **intra-part** only.
It is exported as `CRAFT_PARALLEL_BUILD_COUNT`
(`craft_parts/executor/environment.py:175`) and consumed by build tools inside a single
part's `BUILD` step: `go -p`, `make -j`, `cmake -- -j`, `bazel --jobs`,
`colcon --parallel-workers`, and similar. There is **no inter-part parallelism
machinery anywhere** in `craft_parts/` — no thread pool, no process pool, no work queue.

---

## 9. Representation strategy (summary)

The detailed strategy is in [formalization.md](formalization.md); the short version:

1. **Express the lifecycle as a transition system** over the shared resources, with the
   per-action read/write sets as the pivot. The conflict relation between actions is
   *derived* from those sets, not hand-maintained.
2. **Express the serial and the parallel executions as two specifications over the same
   variables**, and check `Spec_Parallel => Spec_Serial` with TLC's refinement
   checking. That single check discharges T1 and T2 together, and a failing check
   produces exactly the counterexample we want: the race.
3. **Model the filesystem abstractly** — the stage tree as a set of
   `<<path, entry>>` pairs — and state the observation model explicitly, so "same
   result" is a precise predicate rather than an intuition.
4. **Layer the model** so each layer is independently checkable, and conformance-test
   every layer against the Python implementation so it cannot drift.

---

## 10. Index of code references

All paths are relative to `canonical/craft-parts` @ `9eab0954`.

### Lifecycle structure

| Item | Location |
|---|---|
| Lifecycle manager | `craft_parts/lifecycle_manager.py:41` |
| Sequencer / planner | `craft_parts/sequencer.py:35` |
| Step-major plan loop | `craft_parts/sequencer.py:114-123` |
| Planner outcome cascade | `craft_parts/sequencer.py:143-229` |
| Dependency expansion during planning | `craft_parts/sequencer.py:234-249`, `:259` |
| Overlay consistency | `craft_parts/sequencer.py:412-454`, `:456-494` |
| Executor / serial loop | `craft_parts/executor/executor.py:44`, `:152-170` |
| Prologue / epilogue | `craft_parts/executor/executor.py:109-142`, `:144-150` |
| Collision check trigger | `craft_parts/executor/executor.py:257-260` |
| Per-step action execution | `craft_parts/executor/part_handler.py:265-318` |
| CLI driver loop | `craft_parts/main.py:154-158` |

### Steps, order, dependencies

| Item | Location |
|---|---|
| `Step` enum | `craft_parts/steps.py:28-47` |
| `previous_steps()` / `next_steps()` | `craft_parts/steps.py:52-68`, `:70-86` |
| `dependency_prerequisite_step()` | `craft_parts/steps.py:89-114` |
| `after` key | `craft_parts/parts.py:258-280` |
| `Part.dependencies` | `craft_parts/parts.py:1080-1085` |
| `part_dependencies()` | `craft_parts/parts.py:1402-1423` |
| `sort_parts()` | `craft_parts/parts.py:1351-1399` |
| Cycle detection | `craft_parts/parts.py:1295-1348`, `craft_parts/errors.py:92-107` |
| Dependency name validation | `craft_parts/lifecycle_manager.py:418-421` |

### Shared state

| Item | Location |
|---|---|
| Project-wide directories | `craft_parts/dirs.py:43-70` |
| `Part.stage_dir` / `prime_dir` (shared) | `craft_parts/parts.py:1049-1077` |
| `organizes_to_overlay` → shared mountpoint | `craft_parts/parts.py:972-984` |
| Stage dir on the build search path | `craft_parts/executor/environment.py:101` |
| `CRAFT_STAGE` / `CRAFT_PRIME` | `craft_parts/executor/environment.py:186-187` |
| `CRAFT_PARALLEL_BUILD_COUNT` | `craft_parts/executor/environment.py:175` |
| Destructive migration (`unlink` + `link`) | `craft_parts/executor/migration.py:110-128` |
| Hard-link creation | `craft_parts/utils/file_utils.py:149` |
| In-place `.pc` rewrite | `craft_parts/packages/normalize.py:195` |
| Shared stage cleanup | `craft_parts/executor/migration.py:143-194` |
| Overlay mount (exclusive, ordered) | `craft_parts/overlays/overlay_manager.py:100-138` |
| Layer hash chain | `craft_parts/overlays/layers.py:42-76` |
| Overlay→stage single-writer guard | `craft_parts/executor/part_handler.py:940-998` |
| Project variables | `craft_parts/infos.py:612-615`, `:730-774`, `:776-795` |
| `stage_packages_filters` class attribute | `craft_parts/packages/base.py:36-39` |
| `refresh_packages_list` memo | `craft_parts/packages/deb.py:649-668` |
| Host package installation | `craft_parts/packages/deb.py:744-830` |
| Apt stage-cache rebuild | `craft_parts/packages/apt_cache.py:153-182`, `craft_parts/packages/deb.py:885-906` |
| Source cache TOCTOU | `craft_parts/sources/cache.py:44-52` |
| Collision detection | `craft_parts/executor/collisions.py:80-104`, `:33-61` |
| `os.chdir` during build-env setup | `craft_parts/executor/part_handler.py:1457`, `:1462` |
| Alias symlink create-if-absent | `craft_parts/executor/part_handler.py:1235-1264` |
| `filesets` cache clearing | `craft_parts/executor/filesets.py:220-221` |
| `Features` singleton | `craft_parts/features.py:28-46` |
| `TimedWriter` shared attribute | `craft_parts/utils/os_utils.py:36-70` |
| `PARTS_CTL_SOCKET` | `craft_parts/ctl.py:68` |
| Callback registries | `craft_parts/callbacks.py:61-65` |
| `chroot` fork + `os.chroot` | `craft_parts/overlays/chroot.py:87-98`, `:136-140` |

### State and the planner's logical clock

| Item | Location |
|---|---|
| `_StateDB` / `_StateWrapper` serials | `craft_parts/state_manager/state_manager.py:61-178` |
| `has_step_run` / `should_step_run` | `craft_parts/state_manager/state_manager.py:244-286` |
| `check_if_outdated` | `craft_parts/state_manager/state_manager.py:302-367` |
| `check_if_dirty` | `craft_parts/state_manager/state_manager.py:369-458` |
| `mark_step_updated` | `craft_parts/state_manager/state_manager.py:460-466` |
| Serial reconstruction from mtimes | `craft_parts/state_manager/state_manager.py:536-558` |
| Project-wide build-slices union in part properties | `craft_parts/state_manager/state_manager.py:43-58` |

### Existing documentation and prior art

| Item | Location |
|---|---|
| Narrative lifecycle docs | `docs/common/craft-parts/explanation/lifecycle.rst` |
| Informative (non-formal) lifecycle algorithm | `../../../lifecycle-specs/algorithm.rst`, `../../../lifecycle-specs/definitions.rst`, `../../../lifecycle-specs/algo_with_actions.rst` |

> Note: `lifecycle-specs/` already contains a prose algorithm and a definitions list for
> the lifecycle. It is the closest existing artefact to what is being asked for, but it is
> a *prose* specification: it cannot be model-checked, cannot express concurrency, and
> does not mention the shared resources at all. It is a useful starting point for the
> model's vocabulary and a good sanity check that the formal model covers the same
> ground.
