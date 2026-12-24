# Known problems, assumptions, and their verification status

What the parallel-execution analysis of
[parallelization.md §8](parallelization.md#8-evaluation-planner-recorded-prerequisites-and-execution-slots)
relies on, which of those assumptions are verified and how, and which problems are
still open. Update this page whenever an assumption is checked or a gap is closed.

Status at `craft-parts@0f68656c`. The checks were re-run at `craft-parts@f2e0bcf5`
on 2026-12-22 with identical results ([verification-report.md](verification-report.md)).

| Status | Meaning |
|---|---|
| **Verified** | Checked by a tool in this repository, with a negative control showing that the check can fail. |
| **Partly verified** | Checked for some cases; the limits are stated. |
| **Assumed** | Not checked. The result depends on it. |
| **Open** | A known flaw or missing piece. |

---

## 1. Summary

| # | Item | Status | Where |
|---|---|---|---|
| A1 | The footprints cover what each action touches | **Partly verified**; the audit found and fixed two errors | [§3](#3-a1-the-footprint-audit) |
| A2 | Slots are isolated (no shared process-wide state) | **Partly verified**: the process-pool prototype agrees for the nil scenarios | [§5](#5-assumptions-not-yet-fully-checked) |
| A3 | Shared caches are footprinted or safe | Assumed; known to be unsafe | [§5](#5-assumptions-not-yet-fully-checked) |
| A4 | Application callbacks have known footprints | Assumed | [§5](#5-assumptions-not-yet-fully-checked) |
| A5 | An action is deterministic given its inputs | Assumed (the serial implementation assumes it too) | [§5](#5-assumptions-not-yet-fully-checked) |
| A6 | Results are compared on the same plan object | Design rule | [parallelization.md §8.5](parallelization.md#85-assumptions-the-correctness-argument-rests-on) |
| S1 | A parallel run leaves state that the next plan reads the same way | **Verified** for the tested scenarios | [§4](#4-s1-state-file-ordering-and-the-next-plan) |
| M1 | Failed actions leave partial writes | Open; not modelled; the prototype compares only the serial prefix | [§6](#6-open-problems-in-the-model) |
| M2 | Coverage: organize-to-overlay, overlay with prior state, `REAPPLY`, build slices, stage packages, callbacks and non-nil plugins | Open | [§6](#6-open-problems-in-the-model) |
| M3 | Parametric safety is proved for a `SlotCore` transcription; progress, recursive equations and sparse edges have supporting proofs | **Partly verified**: termination and system refinement remain open | [§6](#6-open-problems-in-the-model) |
| M4 | The planner model and the executor model aren't joined | Open | [§6](#6-open-problems-in-the-model) |
| M5 | No slot executor in craft-parts; speedups use assumed weights | Prototype exists; not integrated | [§6](#6-open-problems-in-the-model) |
| M6 | The opt-in tiers rely on an enforcement mechanism that doesn't exist | Open | [§6](#6-open-problems-in-the-model) |

---

## 2. Why the assumptions matter

The TLA+ checks (`SlotCore.tla`, `slot_conformance.py`) prove that the prerequisites
order every pair of actions whose **declared** footprints conflict, and that every
schedule obeying them reaches the serial result. They say nothing about whether the
declared footprints are true. A wrong footprint table gives a passing model and a racy
executor. §3 shows this happened: before the audit, all 22 scenarios passed TLC with a
table that was missing two kinds of access.

---

## 3. A1: the footprint audit

**Tool:** [`prototype/verify/audit.py`](../prototype/verify/audit.py).

It runs real craft-parts projects serially under `strace -f`, one action at a time,
with a marker probe before each action. It attributes every file-system system call to
the action that made it, resolving relative paths by tracking each process's working
directory. Then it maps each path to a footprint resource and reports every access
that the declared footprint (`craft_parts_prereqs.footprints`, coarse tier) doesn't
cover.

Mapping rules:

| Path | Resource |
|---|---|
| `parts/<p>/src` | `src:p` |
| `parts/<p>/install` | `install:p` |
| `parts/<q>/state/stage`, `parts/<q>/state/prime` | `stage`, `prime`. Every action that writes or removes these files (`STAGE`/`PRIME` of `q`, a `RERUN` cleaning them) also writes the shared tree. |
| other `parts/<p>/…` (build, run, layer, export, other state) | private to `p` |
| `stage`, `backstage` | `stage` |
| `prime` | `prime` |
| `overlay` | `overlay` |
| the root directories themselves | ignored: every step creates all of them with `mkdir(parents=True, exist_ok=True)` (`part_handler.py:1306-1321`), which is idempotent and commutes with any other such call |
| failed calls (for example `ENOENT`) | reads: they observe existence |

Scenarios: a dump/nil project with an `after` edge and a scriptlet that lists the stage
dir, run three times (clean, all `SKIP`, and after touching a source, which produces
`UPDATE`/`RERUN` actions); a project with organize, stage and prime filters and an
`override-prime`; and a **deliberate violator**, whose `override-build` reads another
part's install dir without declaring a dependency.

### Findings

The first run reported 134 undeclared accesses. After separating out the idempotent
root-directory creation, two real footprint errors remained:

1. **Every step reads the stage dir and its own install dir.** The step environment
   puts on `PATH` only the bin dirs that exist (`environment.py:101-111`,
   `os_utils.get_bin_paths(existing_only=True)`). So even `PULL` and `PRIME` observe
   whether `stage/usr/bin` and similar exist. A `PULL` scriptlet can see a different
   `PATH` depending on whether a concurrent `STAGE` has created `stage/usr/bin` yet.
   The table had `PULL` reading nothing.
2. **`RERUN` cleans the shared trees.** A `RERUN` of step `s` first cleans `s` and every
   later step (`part_handler.py:293-295`). Cleaning `STAGE` and `PRIME` deletes the
   part's files from the shared stage and prime trees, after reading every part's stage
   or prime state and the overlay migration state to keep shared files
   (`part_handler.py:1195-1225`). The table treated `RERUN BUILD` like `RUN BUILD`,
   writing only `install:p`. A parallel executor would have let it unlink files in
   `stage` and `prime` while another part was staging or priming. That's race R2 of
   [§8.7.3](parallelization.md#873-what-the-races-would-do), reached through a path
   the model didn't know about.

Both are fixed in `footprints.py` and in the hand-written `SlotExecutor.tla`, and are
covered by unit tests (44 tests). The conformance harness and all six hand
configurations were re-run with the corrected table, and all pass. One consequence:
write-after-read edges, previously redundant in the coarse tier, are now necessary
(`--mutate no-war` fails 8 scenarios), and the coarse parallelism estimate dropped
from 1.52× to 1.49×.

Current result:

```
ok   dump-chain: 0 violations
ok   filters-organize: 0 violations
ok   violator: 1 violations (expected)
     #4 b:BUILD:RUN undeclared read of install:a (statx …/w/parts/a/install/fa)
footprints cover every traced access
```

### What the audit does and doesn't establish

- **Establishes:** for these projects, every file-system access made by craft-parts
  itself, the dump and nil plugins, and the scriptlets, during serial execution, is
  covered by the declared footprint. The violator shows the audit detects an undeclared
  cross-part read made by a subprocess.
- **Doesn't establish:**
  - other plugins (make, autotools, python, …), which couldn't be run here because
    package installation is disabled (craft-parts' `DummyRepository` is used);
  - stage packages, stage snaps, build slices, overlay (needs root), partitions;
  - accesses that don't go through the file system: environment variables, sockets,
    and process-wide Python state (A2);
  - accesses outside the work dir, such as the shared caches (A3), which the mapping
    ignores;
  - the accesses of real-world scriptlets, which can do anything. The intended use is
    to run the audit in CI over the integration suite, and over real projects as an
    opt-in check.

Run it with:

```bash
cd prototype/verify
python3 audit.py [-v] [--keep]
```

---

## 4. S1: state-file ordering and the next plan

**Concern:** the sequencer orders loaded step states by state-file mtime and derives
the serials that the outdated and dirty checks compare from that order
(`state_manager.py:541-558`, `350-366`, `425-445`). A parallel run writes state files
in completion order, not plan order, so the next plan might differ.

**Argument:** the state manager compares only two kinds of pair: earlier and later
steps of the same part (outdated check), and a transitive dependency's prerequisite
step against the dependent's step (dirty check). Both pairs are ordered by the
prerequisites (step-lattice edges, and `STAGE` writes the stage dir that every later
step reads), so their relative mtime order is the same in every allowed completion
order.

**Tool:** [`prototype/verify/replan.py`](../prototype/verify/replan.py).
For each scenario (`independent`, `after`, `chain`, `fanin`; dump plugin with local
sources), it:

1. executes the plan serially with real craft-parts;
2. for 20 random completion orders allowed by the prerequisites, plus one order in
   which every action that could finish at the same time gets the **same** mtime (to
   cover coarse timestamp resolution), rewrites the state-file mtimes, applies a change
   (none, touch a source, change `stage` of a part, change `build-environment` of a
   part), plans again with a fresh `LifecycleManager`, and compares the plan with the
   one obtained from the serial order;
3. checks statically that every compared pair of states is ordered by the
   prerequisites;
4. as a **negative control**, does the same with 20 completion orders that ignore
   the prerequisites.

**Result:** all 16 scenario × change combinations give the same re-plan for every
allowed order, including the tied one, and the static check finds no unordered pair.
The negative control changes the re-plan in 316 of 320 unconstrained orders, so the
check is sensitive.

**Limits:** dump and nil plugins only; no overlay (layer hashes are another
state-ordering input that isn't tested); no partitions.

Run it with:

```bash
python3 prototype/verify/replan.py [-v] [--orders N]
```

---

## 5. Assumptions not yet fully checked

### A2: slot isolation

The executor calls `os.chdir` (`part_handler.py:1457`) and uses process-wide state
([lifecycle.md §8.8](lifecycle.md#88-process-global-python-state)): `lru_cache`s,
`apt_pkg` configuration, the `Features` singleton, logging handlers. With threads,
every footprint is wrong, because the working directory becomes a resource every action
writes. The requirement is language-agnostic - every runtime has process-wide state (in
Rust, `set_current_dir` and global statics) - so one OS process per slot is the portable
answer; see
[parallelization.md §8.5.1](parallelization.md#851-slot-isolation-and-inter-process-communication).
**Plan:** slots as processes. Check by running the conformance and audit
scenarios with a process-pool executor and comparing results.

**Status: partly verified.** The process-pool slot executor prototype
(`prototype/craft_parts_prereqs/slot_executor.py`) runs each slot as a separate
forked OS process. On five scenarios (nil plugin; no overlay, stage or build
packages, partitions, or callbacks), executing the same saved plan with one and
three slots gives the same observation as the serial loop: stage/prime/install
trees, step state files, output sequence, and failure record. Three slots
really run 2–3 actions at once, and the `any` policy agrees. Scope and results:
[verification-report.md §7](verification-report.md#7-slot-executor-prototype).
Shared caches (A3), callbacks (A4), and the other unchecked areas remain.

### A3: shared caches and apt

Apt is not only cache-unsafe; it takes **host-global exclusive locks**. `apt-get
update` (`deb.py:651-666`) and the `apt-get download`/`apt-get install` calls
(`deb.py:710-743`, `796-829`) lock `/var/lib/apt/lists/lock`,
`/var/cache/apt/archives/lock` and, for installs, the dpkg frontend lock;
`apt_pkg.config` is process-global too (`apt_cache.py:100-151`). So two slots that use
apt concurrently can block or fail even if the caches were made concurrency-safe. The
stage cache is also project-wide: `step_info.cache_dir` resolves to
`ProjectInfo.cache_dir` (`infos.py:538-540`), so all parts share
`<cache>/stage-packages` and `<cache>/download` (`deb.py:1036-1039`), and
`_populate_stage_cache_dir` deletes and re-copies the apt configuration in place
(`apt_cache.py:153-182`).

The source `FileCache` separately writes with a check-then-act race
(`sources/cache.py:44-52`). Both are shared across parts and outside the work dir, so
the audit ignores them. They're known to be **unsafe** for concurrent `PULL`s.
**Plan:** a single host-global `apt`/`pkgcache` resource, written by every action that
invokes apt. Within the slot pool that is the stage-package `PULL` (`part_handler.py:
1339-1340`), so those `PULL`s serialise; overlay apt work is already serial under
`overlay`, and build-package installation runs in the prologue. Making the caches
per-part or atomic is necessary but not sufficient. Extend the audit mapping to the
cache dir once stage packages can run in the test environment.

### A4: application callbacks

`callbacks.run_pre_step` / `run_post_step` and the prologue/epilogue callbacks run
application code with unknown footprints. **Plan:** treat any registered step callback
as reading and writing a global resource by default (serialising), with an opt-in API
for applications to declare finer footprints.

### A5: determinism

The model's "same inputs, same outputs" also underlies today's incremental builds. It
isn't checked, and builds that embed timestamps already differ between serial runs.
Parallelism doesn't make this worse, as long as the footprints hold.

---

## 6. Open problems in the model

- **M1, partial writes on failure.** In `SlotCore`, a failed action writes nothing.
  In reality, a failed `STAGE` can leave a partly migrated tree. `SameFailure`
  (proved for that no-write failure model as `FailureMain`) checks the reported
  error and what completed before it, not the state left on disk.
  Interrupting the process (SIGKILL) isn't modelled. The prototype's failure
  scenario compares only the serial prefix: the failure record, the serial run's
  tree entries, and the state files of actions before the failing one. Tree or
  state entries left by actions after the failure are ignored, so partial writes
  after the failure are not checked.
- **M2, coverage.** Not exercised in the model: organize-to-overlay, overlay
  plans with prior state and `REAPPLY`, build slices, stage packages, and
  plugins other than nil and dump. The prototype now runs multi-partition and
  incremental `RERUN` differential scenarios and simulates overlay serialization
  at the scheduler level (with a negative control). Current craft-parts runs
  overlay-touching actions as serial barriers in the parent, allowing
  independent non-overlay segments between barriers to use worker processes;
  real overlay coverage remains environment-dependent. All scenarios have at
  most 6 parts.
  *Current scope:*
  overlays remain limited by the parent-barrier implementation and environment
  coverage, while the formal model treats `overlay` as an exclusive resource;
  partitions are assumed always enabled, so a single execution flow is
  modelled; the coarse `stage`/`prime` resource is the union over the per-partition
  trees, which is sound but conservative.
- **M3, generality.** The general theorem
  ([parallelization.md §8.7.2](parallelization.md#872-the-general-theorem)) is
  now proved with TLAPS for arbitrary plans over a `SlotCore` transcription
  ([model/tlaps/](model/tlaps/),
  [verification-report.md §5.1](verification-report.md#51-tlaps-the-parametric-proof-module)):
  under the closure-form `Sufficient` hypothesis and the module assumptions
  `PlanRes` (`Reads(i), Writes(i) \subseteq Res`), `Fails \subseteq 1..N`
  and `PrereqBackward`, `Main` derives `Spec => []QConv` over the transition
  system including failed actions, covering the last-writer and prerequisite
  lemmas, `NoConflictRunning`, the `Finish` preservation of
  `<<val, rf>> = AFold(done)`, `Init => AJ`,
  `AJ /\ [Next]_vars => AJ'`, `AJ => QConv`, and the final temporal assembly.
  `FailureMain` derives `Spec => [](SameFailure /\ Converges)`, the drain
  failure contract of [parallelization.md §8.6](parallelization.md#86-failure-semantics).
  The `DirectConflictPrereqsSufficient` lemma connects direct conflict
  prerequisites to `Sufficient`. TLC still checks concrete plans, and
  Apalache checks an inductive invariant `AJ` for a few concrete plans - a
  base plan, an overlay plan, and a failing action - with
  sequencer-only-edges negative controls, a reachability witness for the
  failure, and a separate check that `Sufficient` holds
  ([model/apalache/](model/apalache/),
  [verification-report.md §5](verification-report.md#5-apalache-an-inductive-invariant-check)).
  Companion TLAPS modules prove equation-level bridges for the serial fold
  (with partial read-map projection) and ancestor sufficiency, and show that
  the stated last-writer/readers-since-write edge condition implies
  `Sufficient`. Another module proves a decreasing rank and that nonterminal
  invariant states enable `Next`. The recursive operators are not imported
  into TLAPS, the transition systems are not connected by a refinement proof,
  and the actual Python tracker's correspondence to the edge condition is
  unproved. No eventual termination or fairness theorem is proved. Failed
  actions still write nothing (M1), and the module assumptions remain.
  Generated instances use 3 slots; only the hand plans were also checked with
  unbounded slots.
- **M4, two models.** `CurrentLifecycle.tla` models the planner and tree contents;
  `SlotCore.tla` models the executor over abstract resources. They aren't joined, so the
  tree-level meaning of "same result" isn't checked for parallel runs.
- **M5, executor.** A process-pool slot executor prototype now exists
  (`prototype/`), with the drain policy and output ordered by plan, and it agrees
  with the serial loop on the nil-plugin scenarios. It is not integrated into
  craft-parts, and the speedup figures still use assumed step weights.
- **M6, opt-in tiers.** `strict-deps` and `per-part-prime` are sound only if a build
  *cannot* see undeclared stage trees. The private stage view that would enforce this
  isn't implemented, and the two-phase edges of
  [§8.9.3](parallelization.md#893-what-tightening-requires-of-the-verification) aren't
  in `SlotCore`.

---

## 7. Next verification steps

1. Extend the audit to more plugins and to stage packages in an environment where
   apt is available (a container), mapping the cache dirs (A3).
2. Extend the formal models beyond the current `SlotCore`: model partial
   writes on failure (M1), prove eventual termination with explicit fairness,
   connect the equation-level bridges and tracker edge condition to the
   original system and planner, and extend the Apalache instances. The
   conditional safety theorem and drain failure contract are proved
   ([model/tlaps/SlotCoreProof.tla](model/tlaps/SlotCoreProof.tla),
   [verification-report.md §5.1](verification-report.md#51-tlaps-the-parametric-proof-module)).
3. Run the audit over the craft-parts integration suite in CI (A1 at scale).
4. Run the audit and conformance scenarios with the slot executor prototype at
   `N > 1`, and integrate the prototype into craft-parts (A2, M5).
5. Extend `replan.py` to overlay plans and layer hashes (S1).
6. Model partial writes on failure in `SlotCore` (M1).
7. Record real executor traces and validate them as behaviors of `SlotCore`, and
   generate randomized scenarios for the differential harness (A2, M4).
