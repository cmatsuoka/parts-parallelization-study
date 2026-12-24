# Implementation plan: slot executor prototype

A step-by-step plan for building the process-pool slot executor described in
[parallelization.md §8](parallelization.md#8-evaluation-planner-recorded-prerequisites-and-execution-slots).
It is written so that the implementor needs no further design work: every
decision that the notes leave open is made here, and every phase states what
"done" looks like.

Read [parallelization.md §8.1–§8.6](parallelization.md#81-the-proposal) first if
anything below is unclear. The TLA+ model in
[model/SlotCore.tla](model/SlotCore.tla) is the reference semantics for the
scheduler; where this plan and the model disagree, the model wins and the
disagreement should be reported rather than papered over.

## Progress

| Phase | Status |
|---|---|
| 1. Pure scheduler and emitter | **Done** (2026-12-22) — 11 unit tests in `prototype/tests/test_slot_executor.py` |
| 2. One slot through the process pool | **Done** (2026-12-22) — `serial == pool-1` on all 5 scenarios; 4 integration tests |
| 3. Multiple slots | **Done** (2026-12-22) — `serial == pool-1 == pool-3` on all 5 scenarios, with 2–3 actions really running at once; the `any` policy also agrees |
| 4/5. Failure drain, determinism, record | **Done** (2026-12-22) — failure records and serial-prefix observations are checked across pool modes; all successful scenarios have repeated `pool-3` determinism and fresh re-plan action-set checks |
| Contingency: per-part affinity | Not needed so far |
| 6. Record and update the notes | **Done** (2026-12-22) — verification report §7 and assumptions A2/M5/M1 updated |

---

## 0. Context the implementor must have

### 0.1 Where things are

| Thing | Path |
|---|---|
| These notes (this repo) | `starcraft-notes/` |
| Prototype and where the new code goes | `prototype/` in this repo |
| craft-parts checkout | `$CRAFT_PARTS`, default `/home/claudio/starcraft/craft-parts` |
| craft-parts virtualenv | `$CRAFT_PARTS/.venv/bin/python` (Python 3.14.4) |
| TLA+ tools, if re-running the model | already documented in [model/README.md](model/README.md) |

The `prototype/` tree today:

```
prototype/
  conftest.py                 # puts $CRAFT_PARTS and this package on sys.path
  craft_parts_prereqs/
    __init__.py               # attach(lifecycle_manager, tier)
    footprints.py             # footprint vocabulary and tiers
    sequencer.py              # PrerequisiteSequencer (hooks _record_action)
    tracker.py                # PrerequisiteTracker
  tests/                      # 44 tests, all passing at the start
  verify/
    audit.py                  # strace footprint audit (A1)
    replan.py                 # state-file ordering check (S1)
```

Everything in this plan is added under `prototype/`. **Do not modify
craft-parts.** If a craft-parts limitation blocks a phase, record it and use
the contingency in that phase.

### 0.2 The API the prototype builds on

**Planning side** (`craft_parts_prereqs`):

- `attach(lcm, tier=Tier.COARSE) -> PrerequisiteSequencer` swaps the
  sequencer of an existing `LifecycleManager`. `Tier.COARSE` is the only tier
  valid here, because the finer tiers need an executor that implements them.
- `lcm.plan(Step.PRIME)` returns the usual `list[Action]`.
- `seq.prerequisites` is a `list[frozenset[int]]`, one entry per action,
  **0-based**, every member `< i`, and the list is aligned with the plan.
- `seq.footprints` is the parallel list of `Footprint(reads, writes)`.
  Resources named `overlay` mean the action touches the overlay; a plan
  containing one runs serially in the parent execution context.

**Execution side** (craft-parts):

- `lcm.action_executor()` is a context manager. On `__enter__` it runs the
  prologue (build packages, overlay base setup, callbacks); on `__exit__` the
  epilogue.
- The object it returns has `execute(actions, stdout=None, stderr=None)` and a
  private `_executor` attribute of type `craft_parts.executor.executor.Executor`.
  The prototype accesses `ctx._executor` (`# noqa: SLF001`) because there is no
  public accessor. That is acceptable for a prototype and must be commented.
- `Executor.execute(action)` handles one `Action`: `SKIP` returns early,
  `STAGE` runs the collision check, and everything else is dispatched to a
  cached per-part `PartHandler`. The handler writes the step state file after
  the step returns.
- `Action` is a frozen dataclass with `part_name`, `step`, `action_type`,
  `reason`, `project_vars`, `properties`. It is picklable in practice; the
  prototype does not rely on that, because workers receive only an index.
- State files are YAML, extensionless, at
  `work/parts/<part>/state/<step-name>` (`pull`, `overlay`, `build`, `stage`,
  `prime`). Shared trees are `work/stage` and `work/prime`; per-part trees are
  `work/parts/<part>/{src,build,install}`.
- The serial loop in `craft_parts/main.py` (`_do_step`) is the baseline:
  `with lcm.action_executor() as ctx: for action in actions: ctx.execute(action)`.

### 0.3 Hard constraints

- **Processes, not threads.** `os.chdir` and process-global state rule out
  threads (A2). Use `multiprocessing.get_context("fork")` explicitly: Python
  3.14 defaults to `forkserver`, which does **not** inherit the parent's
  executor.
- **Overlay barriers.** An action whose footprint touches `overlay` executes
  synchronously in the parent execution context. It depends on every earlier
  action and is a prerequisite of every later action, so it forms a barrier
  between process-pool segments. The overlay manager's mount, layer hashes,
  and teardown state remain parent-owned. Independent non-overlay actions
  between barriers still use the process pool; per-overlay worker affinity is
  rejected because it would stale the parent's overlay state.
- **No apt, no root.** Scenarios use the `nil` plugin only, with no stage or
  build packages. Run planning/execution as the normal user.
- **Plan once.** The plan order is not deterministic across processes
  (A6), so the harness plans once and executes that saved list in every mode.
  Never compare two separately planned runs.
- **One feature group per process.** `Features` is a singleton; the scenarios
  here never enable overlay, so this only matters if someone later adds one.
- **The design is language-agnostic; the prototype is Python.** Slots are OS
  processes, dispatch carries only a plan index, results come back as plain
  records, and the work tree on disk is the only shared data. The prototype uses
  `fork` and `ProcessPoolExecutor`; a later rewrite (for example in Rust) keeps
  the same contract - process per slot, channels for dispatch and results, the
  work tree on disk - and only the transport changes. The rationale and the IPC
  contract are in
  [parallelization.md §8.5.1](parallelization.md#851-slot-isolation-and-inter-process-communication).
- **Do not touch the TLA+ models.** A mismatch is a finding, not a licence to
  edit `SlotCore.tla`.

### 0.4 Environment setup

```bash
export CRAFT_PARTS=/home/claudio/starcraft/craft-parts
export NOTES=/home/claudio/starcraft/craft-parts-parallel-notes/starcraft-notes
export PREREQS="$NOTES/prototype"
cd "$PREREQS"
"$CRAFT_PARTS/.venv/bin/python" -m pytest -q          # expect: 44 passed
```

If the venv is missing something, stop and report it. PyYAML 6.0.3 is present, so
state files can be compared with `yaml.safe_load`.

---

## 1. Architecture

Three new files, one new test file:

```
prototype/
  craft_parts_prereqs/
    slot_executor.py          # Scheduler, OrderedEmitter, SlotExecutor, worker
  verify/
    parallel.py               # differential harness, CLI
  tests/
    test_slot_executor.py     # unit tests (no real execution)
    test_parallel_executor.py # integration tests (real craft-parts runs)
```

`slot_executor.py` has three layers, each testable on its own:

1. **`Scheduler`** — pure dispatch over plan indices. No craft-parts import.
2. **`OrderedEmitter`** — buffers per-action output and releases it in plan
   order, with the failure cutoff. No craft-parts import.
3. **`SlotExecutor`** and the forked worker entry point — glues a
   `LifecycleManager`'s `ExecutionContext` to the scheduler through a process
   pool.

### 1.1 `Scheduler` (exact semantics)

```python
class Scheduler:
    def __init__(self, prerequisites, slots, policy="lowest"): ...
    def run(self, launch, on_done):
        """launch(i) -> concurrent.futures.Future[Outcome]; on_done(Outcome)."""
```

Algorithm, literally:

```
n      = len(prerequisites)
pending = {0, ..., n-1}
running = {}                # Future -> index
done    = set()
failed  = set()
limit   = n                 # exclusive upper bound on dispatchable indices
out     = [None] * n
while pending or running:
    ready = [i for i in pending if i < limit and prerequisites[i] <= done]
    while ready and len(running) < slots:
        i = min(ready) if policy == "lowest" else max(ready)
        ready.remove(i); pending.remove(i)
        running[launch(i)] = i
    if not running:
        break               # blocked by limit or by a failed prerequisite
    finished = wait(list(running), return_when=FIRST_COMPLETED).done
    for fut in finished:
        i = running.pop(fut)
        try:
            result = fut.result()
        except BaseException as exc:       # worker crash, broken pool
            result = Outcome(i, ok=False,
                             error_type=type(exc).__name__,
                             error_message=str(exc))
        out[i] = result
        if result.ok:
            done.add(i)
        else:
            failed.add(i)
            limit = min(limit, i)
        on_done(result)
return out
```

Notes:

- `prerequisites[i]` is a set of 0-based earlier indices. Reject forward
  edges with `ValueError` in `__init__` (the tracker already guarantees none).
- `limit = min(failed)` is the model's `Limit`; `i < limit` is its `Ready`
  guard after a failure. Actions already in flight are allowed to finish.
- Outcomes for indices that never ran stay `None`. That happens only after a
  failure.
- `policy="any"` is implemented deterministically as `max(ready)` so the
  harness can explore a different schedule than the plan order. It is one
  arbitrary choice, not all of them; document that.
- With `slots == 1` and `policy="lowest"`, the dispatch order is
  `0, 1, ..., n-1` for any backward-edge DAG. This is the model's
  `SerialTrace`; it gets its own unit test.

`Outcome` is a frozen dataclass:

```python
@dataclass(frozen=True)
class Outcome:
    index: int
    ok: bool
    error_type: str | None = None
    error_message: str | None = None
    out_path: Path | None = None
    err_path: Path | None = None
```

### 1.2 `OrderedEmitter` (exact semantics)

```python
class OrderedEmitter:
    def __init__(self, count, write):   # write(index, out_text, err_text)
    def add(self, outcome): ...
    def close(self): ...
```

- Keeps `stop_after = count - 1`, lowered to `min(stop_after, outcome.index)`
  on every failed outcome.
- Buffers outcomes until the next index to emit (starting at 0) is available
  and `next <= stop_after`; then emits consecutively and advances `next`.
- Reads `out_path`/`err_path` as text (`errors="replace"`) only when emitting.
- `close()` discards everything past `stop_after` and asserts that every
  index `0..stop_after` was emitted. After a failure, the drain policy
  guarantees the failing index and every earlier action have outcomes; if the
  assertion fails, that is a bug to report, not to hide.
- On a successful run `stop_after` stays `count - 1`, so every action is
  emitted in plan order regardless of completion order.

### 1.3 `SlotExecutor` and the worker

Public shape:

```python
class SlotExecutor:
    def __init__(self, execution_context, plan: ExecutablePlan, *,
                 slots, log_dir, policy="lowest", emit=None): ...
    def run(self) -> RunResult: ...

@dataclass
class RunResult:
    outcomes: list[Outcome | None]
    events: list[tuple[str, int]]

    @property
    def failure_index(self) -> int | None: ...
    @property
    def max_concurrent(self) -> int: ...
```

`ExecutablePlan` bundles the actions, prerequisites, derived footprints,
`PlanContext` and `Tier` from one planning pass. The executor accepts this
object rather than separate metadata, so the inputs used to schedule and
execute a plan cannot disagree.

`run()` in the parent:

1. Compute effective prerequisites. For every overlay-touching action at index
   `b`, add all indices less than `b` to its prerequisites and add `b` to the
   prerequisites of every later action. This makes each such action a parent
   barrier while preserving independent segments.
2. Set the module globals used by the worker:
   `_WORKER_EXECUTOR = execution_context._executor`,
   `_WORKER_ACTIONS = list(plan.actions)`, `_WORKER_LOG_DIR = log_dir`.
3. Create `ProcessPoolExecutor(max_workers=slots,
   mp_context=multiprocessing.get_context("fork"))`.
4. Launch an overlay barrier through the parent executor and submit every
   other ready action to the pool. The scheduler's completion callback records
   the outcome and releases the next ready segment.
5. `emitter.close()`; return `RunResult(out, min(failed) if failed else None)`.

The worker must be a module-level function (it is pickled by name):

```python
def _worker_run(index: int) -> Outcome:
    out_path = _WORKER_LOG_DIR / f"{index:04d}.out"
    err_path = _WORKER_LOG_DIR / f"{index:04d}.err"
    try:
        with _capture_fds(out_path, err_path):
            _WORKER_EXECUTOR.execute(_WORKER_ACTIONS[index])
    except BaseException as exc:          # noqa: BLE001 - reported, not raised
        (_WORKER_LOG_DIR / f"{index:04d}.traceback").write_text(
            traceback.format_exc())
        return Outcome(index, False, type(exc).__name__, str(exc),
                       out_path, err_path)
    return Outcome(index, True, out_path=out_path, err_path=err_path)
```

`_capture_fds` is a context manager that redirects the **OS** file descriptors
1 and 2, so that subprocesses (scriptlets, plugins) are captured too:

```python
@contextmanager
def _capture_fds(out_path, err_path):
    sys.stdout.flush(); sys.stderr.flush()
    saved = os.dup(1), os.dup(2)
    try:
        with open(out_path, "wb") as out, open(err_path, "wb") as err:
            os.dup2(out.fileno(), 1); os.dup2(err.fileno(), 2)
            try:
                yield
            finally:
                sys.stdout.flush(); sys.stderr.flush()
    finally:
        os.dup2(saved[0], 1); os.dup2(saved[1], 2)
        os.close(saved[0]); os.close(saved[1])
```

Because `sys.stdout` still wraps fd 1, Python writes follow the redirect.
Logging handlers that hold `sys.stderr` follow fd 2 for the same reason.

---

## 2. Phase 1 — the pure scheduler and emitter

**Status: done (2026-12-22).**

**Goal:** `Scheduler` and `OrderedEmitter` behave exactly like `SlotCore`,
with no craft-parts execution involved.

**Files:** `craft_parts_prereqs/slot_executor.py` (only the pure parts; no
craft-parts imports at module level), `tests/test_slot_executor.py`.

**Tasks**

1. Implement `Outcome`, `Scheduler`, `OrderedEmitter` as specified in §1.
2. Write a `FakePool` test helper:
   - `launch(i)` returns a real `concurrent.futures.Future`;
   - the test controls completion order: `pool.complete(i, ok=True)` sets the
     result;
   - with a background thread that completes a scripted order, or by
     completing futures from inside `on_done`. Keep it deterministic and
     single-threaded if possible: a `ScriptedPool` that completes the lowest
     outstanding future whenever the scheduler calls `wait` is simplest.
3. Tests (names are the acceptance list):
   - `test_serial_lowest_runs_plan_order`: for 50 random backward-edge DAGs
     over 1–12 actions, `slots=1, policy="lowest"` dispatches exactly
     `0..n-1`. Use a fixed `random.Random(seed)`.
   - `test_slots_bound`: with `slots=3`, never more than 3 futures are
     outstanding.
   - `test_every_action_runs_once_without_failure`: each index appears
     exactly once in the dispatch order.
   - `test_drain_after_failure`: plan of 8, failure at 4, action 6 already
     running; assert no index `>= 4` is launched after the failure, 6 is
     allowed to finish, and every still-ready index `< 4` is launched.
   - `test_failure_reported_is_lowest`: failures at 5 and 2 (2 later) ->
     `failure_index == 2`.
   - `test_forward_prerequisite_rejected`: `ValueError`.
   - `test_emitter_orders_output`: outcomes arrive as 2, 0, 1, 3; the written
     sequence is 0, 1, 2, 3.
   - `test_emitter_stops_at_failure`: failure at 2, completion 4 arrives;
     only 0, 1, 2 are emitted.
   - `test_scheduler_any_policy`: `policy="any"` still runs everything exactly
     once.

**Commands**

```bash
cd "$PREREQS"
"$CRAFT_PARTS/.venv/bin/python" -m pytest -q tests/test_slot_executor.py
```

**Expected outcome:** all new tests pass, the existing 44 still pass.
`slot_executor.py` can be imported without executing craft-parts.

**If it fails:** the scheduler is the foundation; fix it, don't weaken the
tests. If a test's expectation disagrees with `SlotCore.tla`, re-read the
model's `Ready`/`Limit`/`Start` definitions and match them.

---

## 3. Phase 2 — one slot through the process pool

**Status: done (2026-12-22).**

**Goal:** execute a real saved plan through the forked pool with `slots=1`,
and show that the result is identical to the in-process serial loop. This
isolates A2 (process isolation) and the worker plumbing from parallelism.

**Files:** `SlotExecutor` and `_worker_run` in `slot_executor.py`,
`verify/parallel.py`, `tests/test_parallel_executor.py`.

### 3.1 The harness

`verify/parallel.py` is a CLI:

```bash
python verify/parallel.py [-v] [--slots 3] [--policy lowest|any] \
    [--scenarios all|name,...] [--modes serial,pool-1,pool-3] [--keep]
```

For each scenario (definitions in §5.1) it does:

1. Create `tmp = Path(tempfile.mkdtemp(dir=os.environ.get("PARALLEL_TMP", "/tmp")))/scenario`.
2. **Plan once** in a template project:
   ```python
   lcm = LifecycleManager(spec, application_name="parallel",
                          cache_dir=str(tmp/"template"/"cache"),
                          work_dir=str(tmp/"template"/"work"))
   seq = attach(lcm, Tier.COARSE)
   actions = lcm.plan(Step.PRIME)
   prereqs = seq.prerequisites
   ```
   Save the `ExecutablePlan` in memory. It contains the actions, prerequisites,
   footprints, project context and tier from the same planning pass.
3. For each mode, build a **fresh** project in its own directory
   (`tmp/<mode>/work`, `tmp/<mode>/cache`), write the scenario's install-dir
   fixtures, and execute the **saved** `actions` (never `lcm.plan` again):
   - `serial`: open `lcm.action_executor()` and run the loop, capturing output
     per action with `_capture_fds` and recording a failure as
     `(index, type_name, message)` then stopping.
    - `pool-1` / `pool-3`: open `lcm.action_executor()`, construct
      `SlotExecutor(ctx, plan, slots=1|3, policy=...,
      log_dir=tmp/<mode>/logs)`, call `run()`, and close
      the context.
4. Collect and compare observations (§5.2).

Integration tests in `tests/test_parallel_executor.py` reuse the harness
functions (`run_mode`, `observe`, `compare`) with `tmp_path`, one test per
scenario and mode pair, marked
`@pytest.mark.skipif(os.environ.get("SKIP_SLOW") == "1", reason="slow integration test")`.
They must use the `nil` plugin and the overlay-disabled feature set.

### 3.2 Acceptance

```bash
cd "$PREREQS"
"$CRAFT_PARTS/.venv/bin/python" verify/parallel.py --modes serial,pool-1 --scenarios all -v
```

Every scenario prints `ok <name>: serial == pool-1` and the exit code is 0.
This must hold for trees, state files, output sequence and failure records.

**If it fails:** the likely causes, in order:

1. **Worker state is not inherited.** Check the pool context is `"fork"` and
   that the globals are set before the pool is created.
2. **Output capture misses subprocess output.** Check `_capture_fds` is in
   effect during `execute`, and that `sys.stdout` is flushed before `dup2`.
3. **Handler state diverges across workers.** Compare with `slots=1`: if
   `pool-1` matches but `pool-3` does not (Phase 3), this is the cause.
   Contingency: give each part a fixed worker (see §6).
4. **A state file differs only in a volatile field.** Print the first
   differing YAML path and add it to `VOLATILE_STATE_KEYS` in the harness with
   a comment explaining why it is not semantic. Do not add semantic fields.

---

## 4. Phase 3 — multiple slots

**Status: done (2026-12-22).**

**Goal:** `pool-3` gives the same result as `pool-1` for every scenario, and
the schedule really uses more than one slot.

**Tasks**

1. Add a schedule trace: the harness records the dispatch order and the
   number of concurrently running actions (the scheduler can expose a
   `history: list[tuple[str, int]]` of start/finish events, or the harness
   wraps `launch`/`on_done`). Assert `max_concurrent > 1` for at least the
   `two-parts` and `fanout` scenarios; otherwise the test proves nothing.
2. Run the full matrix: `--modes serial,pool-1,pool-3 --scenarios all`.
3. Run the `any` policy too: `--policy any --modes pool-1,pool-3`. It must
   still match the serial observation (a different schedule, same result).

**Acceptance**

- Every scenario: `serial == pool-1 == pool-3`.
- `max_concurrent >= 2` for the independent-part scenarios.
- `--policy any` also matches.

**If it fails** (a real race in the executor, or worker-local state): first
check whether `slots=1` passes. If it does, apply the per-part affinity
contingency in §6 and re-run. Record the finding either way.

---

## 5. Phase 4/5 — failure drain, determinism, and the record

**Status: done (2026-12-22).**

### 5.1 Scenario set (exact)

Define in `verify/parallel.py`:

```python
SCENARIOS = {
    # Two independent parts: the maximal parallelism case.
    "two-parts": {
        "parts": {"a": {"plugin": "nil"}, "b": {"plugin": "nil"}},
        "files": {"a": {"usr/bin/a": "a"}, "b": {"usr/bin/b": "b"}},
    },
    # A dependency chain: after edges splice STAGEs into the BUILD phase.
    "chain": {
        "parts": {"a": {"plugin": "nil"},
                  "b": {"plugin": "nil", "after": ["a"]},
                  "c": {"plugin": "nil"}},
        "files": {"a": {"usr/lib/liba.so": "a"},
                  "b": {"usr/lib/libb.so": "b"},
                  "c": {"usr/bin/c": "c"}},
    },
    # Fan-out and fan-in in one project.
    "fan": {
        "parts": {"a": {"plugin": "nil"},
                  "b": {"plugin": "nil", "after": ["a"]},
                  "c": {"plugin": "nil", "after": ["a"]},
                  "d": {"plugin": "nil", "after": ["b", "c"]}},
        "files": {"a": {"usr/include/a.h": "a"},
                  "b": {"usr/lib/b.so": "b"},
                  "c": {"usr/lib/c.so": "c"},
                  "d": {"usr/bin/d": "d"}},
    },
    # organize/stage/prime filters: exercises migration.
    "organized": {
        "parts": {"a": {"plugin": "nil",
                        "organize": {"usr/bin/a": "bin/a"},
                        "stage": ["bin/*"],
                        "prime": ["bin/*"]},
                  "b": {"plugin": "nil"}},
        "files": {"a": {"usr/bin/a": "a", "usr/share/a.txt": "a-data"},
                  "b": {"usr/bin/b": "b"}},
    },
    # A failing BUILD: drain policy and failure reporting.
    "fail-build": {
        "parts": {"a": {"plugin": "nil"},
                  "b": {"plugin": "nil", "after": ["a"],
                        "override-build": "exit 1"},
                  "c": {"plugin": "nil"}},
        "files": {"a": {"usr/bin/a": "a"},
                  "b": {"usr/bin/b": "b"},
                  "c": {"usr/bin/c": "c"}},
    },
}
```

`files` are written into each part's `part_install_dir` before execution,
exactly as `conformance.run_real_executor` does
(`starcraft-notes/lifecycle/model/conformance.py:276-322`). Distinct file names
per part keep the STAGE collision check quiet. `spec = {"parts": {name:
{"plugin": "nil", **rest}}}`.

### 5.2 Observations (exact)

`observe(project_dir, work_dir) -> dict`:

1. **Trees.** For `stage`, `prime` and every `parts/<p>/install`, walk all
   entries sorted by relative posix path and record
   `(path, kind, payload)`:
   - `kind="dir"`, `payload=None`;
   - `kind="file"`, `payload=(sha256(bytes), stat.S_IMODE(st_mode))`;
   - `kind="symlink"`, `payload=os.readlink(path)`.
   Do not record inode numbers or mtimes: they differ between runs.
2. **State.** For every file `parts/<p>/state/<step>`, load it with
   `yaml.safe_load` and compare the loaded objects. If a field differs, first
   print its path; add it to `VOLATILE_STATE_KEYS` only if it is genuinely
   non-semantic (there are none known: the probe found no timestamps in the
   state YAML).
3. **Output.** For each emitted index, read `out` and `err`. Normalize:
   - replace the absolute work/cache/parts root with `<WORK>`;
   - strip ANSI escapes;
   - drop lines matching `^\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d`;
   - collapse the temp-dir suffix `tmp[a-z0-9]+` in paths to `<TMP>`.
   The observation is the ordered list `[(index, out, err)]`.
4. **Outcome.** `(completed_indices, failure)` where `failure` is
   `None` or `(index, type_name, normalized_message)`.

`compare(observations) -> list[str]` returns human-readable differences; the
harness prints one line per scenario:
`ok <name>: serial == pool-1 == pool-3` or `FAIL <name>: <first difference>`.

### 5.3 Tasks

1. Add the failure scenario and the drain checks:
   - `failure.index` is the same in serial, pool-1 and pool-3;
   - `failure.type_name` and the normalized message are the same;
   - tree and state equal on the serial prefix: compare observations restricted
     to paths that the serial run produced, and to state files of actions with
     index `< failure.index`;
   - record (but do not fail on) state or tree entries created by actions after
     the failure: they are the documented "in-flight" difference of §8.6.
2. Determinism: run each successful scenario twice with `pool-3` and compare
   the observations. They must be equal.
3. Re-plan check (S1): after a successful `pool-3` run, build a fresh
   `LifecycleManager` over the same work dir and compare `set(lcm.plan(...))`
   (actions compared as `(part_name, step, action_type)`) with the same set
   planned after the serial run. The plan *order* may differ (A6); the set
   must not.
4. Full run:

   ```bash
   cd "$PREREQS"
   "$CRAFT_PARTS/.venv/bin/python" verify/parallel.py -v --modes serial,pool-1,pool-3
   "$CRAFT_PARTS/.venv/bin/python" verify/parallel.py -v --policy any --modes pool-1,pool-3
   "$CRAFT_PARTS/.venv/bin/python" -m pytest -q
   ```

5. Record the results in the notes (see §7).

**Acceptance:** all scenarios agree in all modes; the failure scenario agrees
on the failure record and the serial prefix; two repeated `pool-3` runs are
identical; the re-plan action sets are equal; `pytest` is green.

---

## 6. Contingency: per-part affinity

Apply this only if Phase 3 finds a `pool-3` mismatch that `pool-1` does not,
and the first differing observation is a tree or state entry that depends on
in-memory `PartHandler`/plugin state (not on output noise).

Design:

- Create `slots` independent `ProcessPoolExecutor`s, one per slot.
- Assign parts to slots greedily: sort parts by descending count of
  non-`SKIP` actions, assign each to the least-loaded slot.
- `launch(i)` submits to the pool of `slot_of[actions[i].part_name]`; keep a
  per-slot busy flag so a slot never gets two actions at once. If the action's
  slot is busy, the scheduler must not consider it ready: pass a
  `can_launch(i) -> bool` predicate to `Scheduler` (add it as an optional
  parameter, defaulting to always true) and include it in `ready`.
- With this policy the explored schedules are a subset of the model's, so the
  model's convergence result still applies.
- Add a unit test for the affinity assignment and re-run Phase 3.

Document the reason and the result in the notes.

---

## 7. Phase 6 — record and update the notes

**Status: done (2026-12-22).**

At the end, update the notes (leave the changes uncommitted):

1. Append a section to `starcraft-notes/lifecycle/verification-report.md`:

   ```markdown
   ## 8. Slot executor prototype

   | Scenario | serial == pool-1 | serial == pool-3 | max concurrent | failure match |
   |---|---|---|---|---|
   | ... | ... | ... | ... | n/a or yes |

   Commands: ...
   What it establishes: ...
   What it does not: ...
   ```

2. Update `starcraft-notes/lifecycle/assumptions.md`:
   - A2: from "Assumed" to "Partly verified" once `pool-1`/`pool-3` pass on
     the scenarios, with the exact scope (nil plugin, no overlay, no
     packages) and the link to the new report section.
   - M5: from "No slot executor exists" to "Prototype exists" with the same
     scope note.
   - M1: if the failure scenario was checked, note what was compared (prefix
     only) and what was not (partial writes after the failure).
3. Do not touch the TLA+ models. If a finding contradicts them, add an open
   question to `assumptions.md` §6 instead.

**Definition of done (whole plan):**

- `pytest -q` in `prototype/` is green, with the new unit tests and the
  integration tests.
- `verify/parallel.py` reports agreement for every scenario and mode, with
  the schedule trace showing real concurrency.
- The failure scenario agrees on the failure record and the serial prefix.
- The two notes files above are updated with the measured results and the
  remaining limits.
