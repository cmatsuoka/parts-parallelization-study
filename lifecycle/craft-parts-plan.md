# Implementation plan: parallel slots in craft-parts

A step-by-step plan for moving the slot executor prototype into `craft-parts`.
The design comes from
[parallelization.md §8](parallelization.md#8-evaluation-planner-recorded-prerequisites-and-execution-slots);
the prototype that this plan ports is described in
[executor-plan.md](executor-plan.md) and its measured results are in
[verification-report.md §7](verification-report.md#7-slot-executor-prototype).

All work happens in the `craft-parts` checkout
(`$CRAFT_PARTS`, default `/home/claudio/starcraft/craft-parts`) on the
**`experimental/parallel-slots`** branch. The branch already exists and is
level with `main`. The prototype stays in `starcraft-notes/prototype/` as the
reference implementation and the source of the ported tests.

## Progress

| Phase | Status |
|---|---|
| 1. Footprints and prerequisites in the sequencer | Complete (`5e3478d4`, `67acd637`) |
| 2. Slot executor package | Complete (`467ece82`, `5b7c38ba`) |
| 3. Opt-in execution API and guards | Complete (uncommitted on craft-parts `main`) |
| 4. Host-shared state: apt, caches, callbacks | Not started |
| 5. Differential integration tests | Not started |
| 6. Docs, changelog, and final verification | Not started |

The Phase 1 and 2 commits are on `main` in the craft-parts checkout. Phase 3
adds the opt-in execution API, plan identity guard, overlay and platform
fallbacks, CLI option, and integration coverage. Focused verification on
2026-12-23 passes (`175 passed` plus the real two-part integration test).
Overlay-heavy integration tests remain environment-dependent where
`fuse-overlayfs` cannot mount (`Operation not permitted`).

---

## 0. Context the implementor must have

### 0.1 Where things are

| Thing | Path |
|---|---|
| craft-parts checkout | `$CRAFT_PARTS`, default `/home/claudio/starcraft/craft-parts` |
| Branch | `experimental/parallel-slots` (from `main`) |
| Prototype source | `starcraft-notes/prototype/craft_parts_prereqs/` |
| Prototype harness | `starcraft-notes/prototype/verify/parallel.py` |
| Prototype tests | `starcraft-notes/prototype/tests/` |
| Model and proof notes | `starcraft-notes/lifecycle/model/`, [verification-report.md](verification-report.md) |

### 0.2 craft-parts conventions (from its `AGENTS.md`)

- **Backward compatibility is a hard requirement.** Every change here is
  opt-in: with default arguments, planning and execution must behave exactly as
  today.
- Commit headers follow Conventional Commits (`feat:`, `fix:`, `test:`, ...).
- Before finishing a phase: `make format`, `make lint`, `make test-fast`
  (or `uv run pytest -m 'not slow'`). The full suite is `make test`.
- New files carry the project's LGPL header. The code is typed (`ty`) and
  linted (`ruff`), and `requires-python` is `>=3.10`.

### 0.3 The craft-parts pieces this plan touches

- `craft_parts/sequencer.py` - `Sequencer.plan()` and `_add_action()`, the
  single point every planned action passes through.
- `craft_parts/actions.py` - the frozen `Action` dataclass.
- `craft_parts/executor/executor.py` - `Executor.execute()` runs one action or
  a list serially; `ExecutionContext` is the context manager returned by
  `LifecycleManager.action_executor()`.
- `craft_parts/lifecycle_manager.py` - owns the sequencer and the executor.
- `craft_parts/features.py` - the `Features` singleton (overlay, partitions,
  build slices).
- `craft_parts/infos.py` - `ProjectVarInfo`, used by the footprint table.

### 0.4 Hard constraints

- **Processes, not threads.** The step executor calls `os.chdir`
  (`part_handler.py`) and uses process-wide state, so every slot must be an OS
  process. Use `multiprocessing.get_context("fork")` explicitly; the workers
  must inherit the execution context, which `spawn`/`forkserver` would not.
- **Platform gate.** `fork` is unavailable on Windows. Where it is missing,
  `slots > 1` logs a warning and executes serially. macOS has `fork` but it is
  documented as unsafe with some libraries; keep the experimental gate and
  document it.
- **Overlay has serial parent barriers.** The overlay manager keeps mount and
  layer state in the parent process. If an action's footprint touches
  `overlay`, that action runs synchronously in the parent, after all earlier
  actions and before any later action. Independent non-overlay actions in the
  segments between overlay barriers may still run in worker processes. The
  serial ownership is a correctness decision, not a whole-plan fallback.
- **Plan once.** The plan order is not deterministic across processes, so the
  executor must use the prerequisites recorded for the exact plan it executes,
  and refuse to run a different action list.
- **One feature group per process.** `Features` is a singleton inherited by
  the workers; do not change it inside a worker.

---

## 1. Design decisions (made here, not left open)

### 1.1 Module layout in craft-parts

```
craft_parts/
  parallel/
    __init__.py          # public names only; no executor import
    footprints.py        # Footprint, PlanContext, Tier, footprint(), resources
    tracker.py           # PrerequisiteTracker
    scheduler.py         # Scheduler, OrderedEmitter, Outcome, RunResult
    messages.py          # SlotMessage and message-channel protocol
    dispatcher.py        # Parent-side message dispatcher and rendering hook
    slot_executor.py     # SlotExecutor, worker entry point
tests/
  unit/parallel/         # ported prototype unit tests
  integration/executor/test_slot_executor.py
```

`craft_parts/parallel/__init__.py` must not import the executor, so that
`sequencer.py` can import `parallel.footprints` and `parallel.tracker` without
a cycle.

### 1.2 Recording in the sequencer

`Sequencer` always records prerequisites. The cost is a dict lookup per
resource per action, and it keeps `plan()` the single place where the plan and
its metadata are produced.

- `_add_action()` computes the footprint after calling `super()` (the action
  must already be in `self._actions`), adds the sequencer's own edges
  (step-lattice, `after`), and feeds the tracker.
- `plan()` resets the tracker and the per-plan maps before calling `super()`.
- Public read-only properties: `prerequisites: list[frozenset[int]]`,
  `footprints: list[Footprint]`, and `sequencer_edges: list[frozenset[int]]`
  (the last one is used by the conformance checks).
- Indices are 0-based positions in the returned plan.

Only `Tier.COARSE` is computed. The finer tiers describe executors that do not
exist yet and stay unreachable from craft-parts.

### 1.3 Opt-in API

The execution policy belongs to the execution context, not to planning:

```python
with lcm.action_executor(slots=3) as ctx:
    ctx.execute(actions)          # list[Action] from lcm.plan()
```

- `LifecycleManager.action_executor(slots: int = 1)` gains one keyword-only
  parameter. `slots=1` returns the current behaviour unchanged.
- `ExecutionContext.execute()` keeps its signature. When it receives a list
  and `slots > 1`, it runs the list through the slot executor using the
  prerequisites and footprints recorded for the last plan.
- The action list must be exactly the last plan (same objects, same order).
  Otherwise raise `ParallelExecutionError`; silently executing a different
  list would pair actions with the wrong prerequisites.
- If `fork` is unavailable, the plan logs a warning and runs serially through
  the existing executor loop. Overlay-touching actions instead use the parent
  barrier schedule from §5; they do not force independent segments to run
  serially.
- The `craft-parts` CLI (`craft_parts/main.py`) gets a `--slots N` option so
  the feature can be exercised by hand; default 1.

### 1.4 Failure semantics

The prototype's semantics are kept: after the first failure at index `f`, no
action with index greater than `f` is dispatched, in-flight actions finish, and
output up to `f` is emitted in plan order. Actions after `f` may leave extra
tree entries or state files; that is documented, not compared.

### 1.5 Live messages and atomic output

Captured action output and live progress are separate interfaces. Captured
stdout/stderr remains per-action data, is written to worker-owned files, and
is replayed by `OrderedEmitter` in plan order. It must not be used as the live
progress channel: waiting for an action to finish would make progress
unavailable until the action completes.

The slot executor adds a parent-owned message channel for complete progress
records. Workers never write directly to the caller's stdout or stderr. A
worker submits a `SlotMessage` to a `multiprocessing` queue created from the
same `fork` context as the worker pool; a dispatcher running in the parent
process is the only component allowed to invoke the caller's message callback
or write to the caller's streams.

The initial protocol is line/message based rather than character based:

```python
@dataclass(frozen=True)
class SlotMessage:
    slot: int
    action_index: int
    sequence: int
    kind: Literal["started", "message", "finished", "failed"]
    stream: Literal["stdout", "stderr", "progress"] | None
    text: str = ""
```

- `slot` is a logical scheduler slot, not a process ID. A slot may execute
  several actions over the lifetime of a run.
- `action_index` identifies the plan position and makes messages attributable
  even when a slot is reused.
- `sequence` is monotonically increasing per `(slot, action_index)` and is
  assigned by the worker before enqueueing. The dispatcher does not reorder
  live messages; queue arrival order is the observed progress order.
- `kind` distinguishes lifecycle events from progress text. `finished` and
  `failed` are emitted by the parent after the corresponding outcome is known;
  workers must not emit a successful completion event that can contradict the
  scheduler result.
- `text` is one complete message. A message is not split across queue records.
  Explicit progress calls must terminate at a line boundary or provide one
  complete status value. A maximum message size is required and oversized
  messages are rejected or split into records with an explicit continuation
  marker.

The scheduler assigns the logical slot when it launches an action and retains
the `(future, action_index, slot)` mapping until completion. The worker entry
point receives both the action index and slot ID. Slot IDs are released when
the future completes and may be assigned to a later action. The public caller
does not depend on process IDs or pool worker reuse.

`MessageDispatcher` owns the queue reader and the output lock. It has two
interfaces:

```python
dispatcher = MessageDispatcher(on_message=callback)
with dispatcher:
    result = slot_executor.run()
```

The callback receives one complete `SlotMessage` at a time. The default
renderer prefixes each record with its slot and action, for example:

```text
[slot 1 action 4] running configure
```

Only the dispatcher writes to a caller-provided stream, and it writes one
fully rendered record followed by a flush. This makes each displayed message
atomic with respect to other slot messages. A stream write is not promised to
be atomic against unrelated writers outside craft-parts; callers that need
that guarantee must route all output through the dispatcher.

The dispatcher has a bounded queue policy. The default is backpressure:
workers block when the caller is not consuming messages, preventing unbounded
memory growth and preserving complete records. A future drop/coalesce policy
may be added only for explicitly marked, non-essential progress messages; it
must never drop `started`, `finished`, `failed`, or stderr records. Queue
shutdown sends a sentinel after all worker records have been drained, and a
worker or dispatcher failure causes the execution to fail rather than silently
losing output.

Live messages are intentionally not promised to be deterministic. They are
ordered by dispatcher receipt and may reflect scheduling timing. Deterministic
diagnostic output continues to use the existing plan-order `OrderedEmitter`.
Callers that need a live status display should consume `SlotMessage` records;
callers that need reproducible logs should consume the final replay stream.

---

## 2. Phase 1 - footprints and prerequisites in the sequencer

**Goal:** planning produces the same plan as today, plus the footprint and
prerequisite metadata.

**Tasks**

1. Move `footprints.py` and `tracker.py` from the prototype into
   `craft_parts/parallel/`, adapting imports to `craft_parts` modules and
   adding the LGPL header.
2. Wire `Sequencer._add_action()` and `Sequencer.plan()` as in §1.2.
3. Port the prototype unit tests to `tests/unit/parallel/` and add a sequencer
   test asserting that the plan is unchanged against a plain `Sequencer`.
4. Run the existing `tests/unit/test_sequencer.py` and
   `tests/integration/sequencer/` untouched.

**Acceptance**

- The plan output is identical to a plain `Sequencer` for every scenario.
- `prerequisites[i]` contains only indices `< i`, every member is an ancestor
  in the recorded graph, and every conflict edge is present.
- `make test-fast` passes.

---

## 3. Phase 2 - slot executor package

**Goal:** the scheduler, ordered emitter and slot executor run in craft-parts
without changing the serial path.

**Tasks**

1. Move `Scheduler`, `OrderedEmitter`, `Outcome`, and `RunResult` into
   `craft_parts/parallel/scheduler.py`; move `SlotExecutor` and the worker
   entry point into `craft_parts/parallel/slot_executor.py`.
2. Keep the index-only worker protocol: the executor, the action list and the
   log directory are inherited globals set before the pool is created.
3. Port the unit tests from `prototype/tests/test_slot_executor.py`, including
   the one-slot serial trace, the `any` policy, failure limit and drain, emitter
   order and cutoff, and overlay barrier scheduling.

**Acceptance**

- `tests/unit/parallel/` passes with no real craft-parts execution.
- No module outside `craft_parts/parallel/` is imported by the scheduler.

---

## 4. Phase 3 - opt-in execution API and guards

**Goal:** `lcm.action_executor(slots=N)` runs a real project in parallel, with
defaults unchanged.

**Tasks**

1. Add the keyword to `LifecycleManager.action_executor()` and plumb the last
   plan's prerequisites/footprints into `ExecutionContext`.
2. Route `ExecutionContext.execute(list, slots > 1)` to `SlotExecutor`;
   validate that the list is the last plan.
3. Implement the guards: `fork` availability, overlay parent barriers, and the
   warning messages. Add a `ParallelExecutionError` in `craft_parts/errors.py`.
4. Add `--slots` to the CLI.
5. Tests:
   - default and `slots=1` behave exactly as before (existing tests unchanged);
   - a mismatched action list raises;
   - overlay-touching actions execute as parent barriers while independent
     non-overlay segments retain parallelism;
   - on a platform without `fork` the fallback is used (monkeypatched).
6. Integration test on a two-part nil project: `slots=3` gives the same work
   tree, state files and output as `slots=1`, and the scheduler trace shows
   more than one concurrent action.
7. Add the message channel and parent dispatcher:
   - assign logical slot IDs in the scheduler and pass them to workers;
   - emit complete `started`, progress, `finished`, and `failed` records;
   - dispatch records only from the parent process through a callback or
     prefixed output renderer; and
   - keep final stdout/stderr replay in plan order through `OrderedEmitter`.
8. Add message tests for queue arrival from multiple slots, slot reuse,
   complete-record boundaries, callback ordering, bounded-queue backpressure,
   sentinel shutdown, and worker/dispatcher failure propagation. Add an
   integration assertion that two concurrent actions produce identifiable,
   non-interleaved slot-labelled records.

**Acceptance**

- All existing executor and lifecycle tests pass unchanged.
- The new integration test agrees serially and with three slots.
- A caller can consume complete live messages with a slot ID and action index;
  no worker writes directly to caller-owned streams.
- Live message order is documented as receipt order, while final captured
  output remains deterministic plan-order replay.

---

## 5. Phase 4 - host-shared state: apt, caches, callbacks

**Goal:** close the known cross-slot hazards, or gate them explicitly.

**Tasks**

1. **apt (A3).** Add a single host-global `apt` resource written by every
   action that can invoke apt (the stage-package `PULL`). That serialises
   those pulls; document that making the caches concurrency-safe is still
   separate work.
2. **Source cache.** The `FileCache` write is check-then-act. Decide and
   document one of: a coarse cache resource for `PULL`s of remote sources, or
   leaving it open with the feature marked unsafe for concurrent remote pulls.
3. **Callbacks (A4).** Application callbacks run in workers. Either treat a
   registered step callback as a global resource (serialising), or fall back to
   serial when callbacks are registered. Pick the conservative option for this
   branch and document it.
4. Extend the unit tests for the added resources.

**Acceptance**

- No action that invokes apt runs concurrently with another such action.
- The chosen callback and cache policies are enforced by tests.
- The limits are listed in the docs.

### Overlay execution

The overlay mount itself is visible to every worker (same mount namespace),
but the overlay manager's layer stack, hashes and teardown bookkeeping are
in-memory and owned by the parent. The chosen design is:

- **Parent-side execution.** Overlay-touching actions run synchronously in
  the parent, which owns the overlay manager, while the pool runs independent
  non-overlay actions in the segments between them. Every overlay action is a
  barrier: all earlier actions complete before it and all later actions wait
  for it. The parent's state stays authoritative, including for epilogue
  teardown.
- **Per-overlay affinity is rejected.** Pinning overlay-touching actions to a
  dedicated worker would leave the parent's overlay state stale and could
  compromise layer hashes, mount bookkeeping, and teardown.

The executor computes effective prerequisites by adding every earlier action
as a prerequisite of each overlay barrier, then adding each barrier as a
prerequisite of every later action. The scheduler launches barrier actions in
the parent and other actions in the process pool. This preserves the model's
exclusive `overlay` resource while allowing independent non-overlay segments
to overlap. Real tests can run in a user namespace (`unshare -r -m`), where
overlay mounts work without root.

---

## 6. Phase 5 - differential integration tests

**Goal:** the notes' differential harness exists as craft-parts integration
tests.

**Tasks**

1. Port the five scenarios from `prototype/verify/parallel.py`
   (`two-parts`, `chain`, `fan`, `organized`, `fail-build`) to
   `tests/integration/executor/test_slot_executor.py`, using `LifecycleManager`
   directly and the `nil` plugin.
2. Compare `stage`, `prime` and per-part `install` trees, state files, output
   sequence and the failure record, exactly as the harness does.
3. Mark the slow cases with the `slow` marker.
4. Add the determinism case (two `slots=3` runs are identical) and the
   re-plan case (a fresh plan over the completed work tree selects the same
   action set).

**Acceptance**

- All five scenarios agree between serial, one slot and three slots.
- `fail-build` matches on the failure record and the serial prefix.
- The independent-part scenarios reach at least two concurrent actions.

---

## 7. Phase 6 - docs, changelog, and final verification

**Goal:** the branch is reviewable and complete.

**Tasks**

1. Documentation:
   - `docs/reference/lifecycle_manager.rst`: the new `slots` parameter.
   - `docs/explanation/implementation.rst`: a short explanation of the slot
     executor, its opt-in nature, and the limits (overlay, packages, callbacks,
     platform).
2. Changelog entry in `docs/reference/changelog.rst` under the next release:
   "New features" - experimental parallel action execution.
3. Run `make format`, `make lint`, `make test-fast`, and the full `make test`.
4. Run the notes' differential and audit harnesses against this checkout
   (`prototype/verify/parallel.py`, `prototype/verify/audit.py --pool 3`) and
   record the results in
   [verification-report.md §7](verification-report.md#7-slot-executor-prototype).
5. Leave the changes uncommitted unless asked; if asked to commit, use
   Conventional Commits on `experimental/parallel-slots`.

**Acceptance**

- `make lint` and the full test suite pass.
- The differential and audit results match the prototype's.
- The docs state the opt-in API and every known limit.

---

## 8. Definition of done (whole plan)

- `experimental/parallel-slots` builds and runs with default behaviour
  unchanged; parallel execution is opt-in through `action_executor(slots=N)`.
- Serial, one-slot and multi-slot executions agree on trees, state, output and
  failure records for the ported scenarios.
- The known limits (overlay, apt/caches, callbacks, non-`fork` platforms) are
  either closed or guarded and documented.
- Lint, types, unit, integration and full tests pass.
