#!/usr/bin/env python3
"""Conformance harness for the slot executor model (SlotCore.tla).

For every scenario and footprint tier, this harness:

1. Plans with the *real* ``craft_parts`` sequencer, wrapped by
   ``craft_parts_prereqs.PrerequisiteSequencer`` (the prototype in
   ``../../../prerequisites``), which records each action's footprint and
   prerequisites while the sequencer plans.  The overlay feature is disabled
   or enabled; ``Features`` is a process-wide singleton, so each feature group
   is collected in its own subprocess.
2. Checks the prerequisites statically: every edge points backwards, every
   earlier conflicting action is an ancestor, and every edge the sequencer
   knows today (step lattice, ``after``) is an ancestor.  An independent
   re-implementation of the algorithm, run over the recorded footprints, must
   produce the same ancestor sets.
3. Generates a TLA+ module that instantiates ``SlotCore`` with the plan, the
   footprints and the prerequisites, and runs TLC with one slot, with several
   slots, and with failures.
4. As a negative control (coarse tier), runs TLC with only the sequencer's
   edges and reports whether that plan races.
5. Reports the parallelism the prerequisites allow: the weighted critical
   path against the total work, and how many pairs of actions of *different*
   steps may run concurrently.

For the two plans hand-transcribed in ``SlotExecutor.tla`` it also checks,
with TLC, that the hand plan and footprints equal the real ones.

Usage::

    python3 slot_conformance.py [--tier coarse|strict-deps|per-part-prime|all]
                                [--mutate no-war|no-raw|no-waw] [-v]

``CRAFT_PARTS`` points at a craft-parts checkout and ``TLA_TOOLS`` at
``tla2tools.jar``.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import tempfile
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
PREREQS = HERE.parents[2] / "prerequisites"
CRAFT_PARTS = os.environ.get("CRAFT_PARTS", "/home/claudio/starcraft/craft-parts")
TLA_TOOLS = os.environ.get("TLA_TOOLS", "/tmp/opencode/tla2tools.jar")

for _path in (CRAFT_PARTS, str(PREREQS), str(HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

TIERS = ("coarse", "strict-deps", "per-part-prime")

# Relative cost of each step, used only for the parallelism estimate.  These
# are assumptions, not measurements: builds dominate, staging is cheap.
WEIGHTS = {"PULL": 2, "OVERLAY": 3, "BUILD": 10, "STAGE": 1, "PRIME": 1}

# Overlay-enabled scenarios.  Every part uses the nil plugin; `spec` adds keys.
# Organize-to-overlay needs the partitions feature too and is not covered.
OVERLAY_SCENARIOS = [
    {
        # The plan hand-transcribed as PlanOverlay in SlotExecutor.tla.
        "name": "ov-hand",
        "parts": {"a": {"overlay-packages": ["hello"]}, "b": {}, "c": {"after": ["a"]}},
    },
    {
        "name": "ov-two-layers",
        "parts": {
            "a": {"overlay-script": "true"},
            "b": {"overlay-packages": ["hello"]},
            "c": {"after": ["b"]},
            "d": {},
        },
    },
    {
        "name": "ov-viewer-chain",
        "parts": {
            "a": {"overlay-script": "true"},
            "b": {"after": ["a"]},
            "c": {"after": ["b"]},
            "d": {},
        },
    },
    {
        "name": "ov-no-overlay-parts",
        "parts": {"a": {}, "b": {"after": ["a"]}, "c": {}},
    },
    {
        "name": "ov-overlay-after-plain",
        "parts": {"a": {}, "b": {"overlay-script": "true", "after": ["a"]}, "c": {}},
    },
    {
        "name": "ov-target-build",
        "parts": {"a": {"overlay-packages": ["hello"]}, "b": {}, "c": {"after": ["a"]}},
        "target": "BUILD",
    },
]

# Extra overlay-disabled scenarios.
EXTRA_SCENARIOS = [
    # The plan hand-transcribed as PlanNoOverlay in SlotExecutor.tla.
    {"name": "hand", "parts": {"a": {}, "b": {"after": ["a"]}, "c": {}}},
    # Independent parts: everything but the shared trees is parallel.
    {"name": "four-independent", "parts": {"a": {}, "b": {}, "c": {}, "d": {}}},
    # Three independent dependency pairs.  The coarse tier fences the builds
    # into waves at every spliced STAGE; strict-deps doesn't.
    {
        "name": "waves",
        "parts": {
            "a": {},
            "b": {"after": ["a"]},
            "c": {},
            "d": {"after": ["c"]},
            "e": {},
            "f": {"after": ["e"]},
        },
    },
    # Project variables adopted by one part, read by another's scriptlet.
    {
        "name": "project-vars",
        "parts": {
            "a": {},
            "b": {"override-build": "craftctl get version"},
            "c": {},
        },
        "project_vars": {"version": ""},
        "project_vars_part_name": "a",
    },
]

# Mutations of the prerequisite algorithm, used to check that the harness can
# fail: "no-war" drops write-after-read edges, "no-raw" drops read-after-write
# edges, "no-waw" drops write-after-write edges.
MUTATION: str | None = None


# --------------------------------------------------------------------------
# Collecting real plans (runs in a subprocess per feature group and tier)
# --------------------------------------------------------------------------


def _patch_environment() -> None:
    """Allow planning without apt and without root.

    Planning does not install packages or mount anything; these checks guard
    the executor, which this harness does not run.
    """
    import craft_parts.lifecycle_manager as lm  # noqa: PLC0415
    import craft_parts.packages  # noqa: PLC0415

    craft_parts.packages.Repository.configure = lambda *_a, **_k: None
    lm._ensure_overlay_supported = lambda: None  # noqa: SLF001


def _record(name: str, plan, seq) -> dict:  # noqa: ANN001
    from craft_parts_prereqs import resources  # noqa: PLC0415

    return {
        "name": name,
        "plan": [[a.part_name, a.step.name, a.action_type.name] for a in plan],
        "reads": [sorted(f.reads) for f in seq.footprints],
        "writes": [sorted(f.writes) for f in seq.footprints],
        "prereqs": [sorted(j + 1 for j in p) for p in seq.prerequisites],
        "sequencer": [sorted(j + 1 for j in p) for p in seq.sequencer_edges],
        "resources": sorted(resources(seq.context)),
    }


def _spec(parts: dict) -> dict:
    return {"parts": {n: {"plugin": "nil", **v} for n, v in parts.items()}}


def collect(group: str, tier_name: str) -> list[dict]:
    from craft_parts.features import Features  # noqa: PLC0415

    if group == "overlay":
        Features(enable_overlay=True)
    _patch_environment()

    import conformance  # noqa: PLC0415
    from craft_parts import LifecycleManager, Step  # noqa: PLC0415
    from craft_parts_prereqs import Tier, attach  # noqa: PLC0415

    tier = Tier(tier_name)
    attached = []

    class _Manager(LifecycleManager):
        def __init__(self, *args, **kwargs) -> None:  # noqa: ANN002, ANN003
            super().__init__(*args, **kwargs)
            attached.append(attach(self, tier))

    out = []
    if group == "plain":
        conformance.LifecycleManager = _Manager
        for scn in conformance.SCENARIOS:
            with tempfile.TemporaryDirectory() as tmp:
                _, _, plan = conformance.run_real(scn, Path(tmp))
                out.append(_record(scn.name, plan, attached[-1]))
        for scn in EXTRA_SCENARIOS:
            with tempfile.TemporaryDirectory() as tmp:
                lcm = _Manager(
                    _spec(scn["parts"]),
                    application_name="conformance",
                    cache_dir=tmp,
                    work_dir=tmp,
                    **{
                        k: scn[k]
                        for k in ("project_vars", "project_vars_part_name")
                        if k in scn
                    },
                )
                plan = lcm.plan(Step.PRIME)
                out.append(_record(scn["name"], plan, attached[-1]))
    else:
        for scn in OVERLAY_SCENARIOS:
            with tempfile.TemporaryDirectory() as tmp:
                base = Path(tmp) / "base"
                base.mkdir()
                lcm = _Manager(
                    _spec(scn["parts"]),
                    application_name="conformance",
                    cache_dir=tmp,
                    work_dir=tmp,
                    base_layer_dir=base,
                    base_layer_hash=b"base",
                )
                plan = lcm.plan(Step[scn.get("target", "PRIME")])
                out.append(_record(scn["name"], plan, attached[-1]))
    return out


# --------------------------------------------------------------------------
# Independent checks over the recorded data (1-based indices)
# --------------------------------------------------------------------------


def _fps(scn: dict) -> list[tuple[set[str], set[str]]]:
    return [(set(r), set(w)) for r, w in zip(scn["reads"], scn["writes"])]


def _conflict(a: tuple[set, set], b: tuple[set, set]) -> bool:
    return bool(a[1] & (b[0] | b[1]) or a[0] & b[1])


def recompute(scn: dict, mutation: str | None = None) -> list[set[int]]:
    """A second implementation of the algorithm, over the recorded footprints."""
    last_writer: dict[str, int] = {}
    readers: dict[str, set[int]] = defaultdict(set)
    result = []
    for i, (reads, writes) in enumerate(_fps(scn), start=1):
        pre = set(scn["sequencer"][i - 1])
        for r in reads | writes:
            if r in last_writer:
                if mutation == "no-raw" and r not in writes:
                    continue
                if mutation == "no-waw" and r in writes:
                    continue
                pre.add(last_writer[r])
        if mutation != "no-war":
            for r in writes:
                pre |= readers[r]
        for r in writes:
            last_writer[r] = i
            readers[r] = set()
        for r in reads - writes:
            readers[r].add(i)
        result.append(pre)
    return result


def ancestors(prereqs: list) -> list[set[int]]:
    anc: list[set[int]] = []
    for i, pre in enumerate(prereqs, start=1):
        a = set(pre)
        for j in pre:
            if j < i:
                a |= anc[j - 1]
        anc.append(a)
    return anc


def static_checks(scn: dict, prereqs: list) -> list[str]:
    errors = []
    anc = ancestors(prereqs)
    fps = _fps(scn)
    for i in range(1, len(fps) + 1):
        if any(j >= i for j in prereqs[i - 1]):
            errors.append(f"action {i} has a forward prerequisite")
        for j in range(1, i):
            if _conflict(fps[j - 1], fps[i - 1]) and j not in anc[i - 1]:
                errors.append(f"conflict {j} -> {i} not ordered")
        if not set(scn["sequencer"][i - 1]) <= anc[i - 1]:
            errors.append(f"sequencer edge into {i} missing")
    return errors


def parallelism(scn: dict, prereqs: list) -> tuple[int, int, int]:
    """Return (total work, weighted critical path, cross-step concurrent pairs)."""
    plan = scn["plan"]
    weight = [0 if a[2] == "SKIP" else WEIGHTS[a[1]] for a in plan]
    finish: list[int] = []
    for i, pre in enumerate(prereqs, start=1):
        start = max((finish[j - 1] for j in pre), default=0)
        finish.append(start + weight[i - 1])
    anc = ancestors(prereqs)
    real = [i for i, a in enumerate(plan, start=1) if a[2] != "SKIP"]
    cross = sum(
        1
        for x in real
        for y in real
        if x < y and plan[x - 1][1] != plan[y - 1][1] and x not in anc[y - 1]
    )
    return sum(weight), max(finish, default=0), cross


# --------------------------------------------------------------------------
# TLA+ generation and TLC
# --------------------------------------------------------------------------


def _set(values) -> str:  # noqa: ANN001
    return "{" + ", ".join(str(v) for v in sorted(values)) + "}"


def _strset(values) -> str:  # noqa: ANN001
    return "{" + ", ".join(f'"{v}"' for v in sorted(values)) + "}"


def render_module(name: str, scn: dict, prereqs: list) -> str:
    plan = scn["plan"]
    lines = [
        f"---- MODULE {name} ----",
        "\\* Generated by slot_conformance.py from the real craft-parts plan",
        f"\\* for scenario {scn['name']!r}.  Do not edit.",
        "EXTENDS SlotCore",
        "GenPlan == <<"
        + ", ".join(f'<<"{p}", "{s}", "{t}">>' for p, s, t in plan)
        + ">>",
        f"GenN == {len(plan)}",
        f"GenRes == {_strset(scn['resources'])}",
        "GenRD == <<" + ", ".join(_strset(r) for r in scn["reads"]) + ">>",
        "GenWR == <<" + ", ".join(_strset(w) for w in scn["writes"]) + ">>",
        "GenPR == <<" + ", ".join(_set(p) for p in prereqs) + ">>",
        "GenSQ == <<" + ", ".join(_set(p) for p in scn["sequencer"]) + ">>",
        "GenReads(i) == GenRD[i]",
        "GenWrites(i) == GenWR[i]",
        "GenPrereq(i) == GenPR[i]",
        "GenSequencerPrereq(i) == GenSQ[i]",
        "====",
    ]
    return "\n".join(lines) + "\n"


CFG = """SPECIFICATION Spec
CONSTANTS
  N <- GenN
  Res <- GenRes
  Reads <- GenReads
  Writes <- GenWrites
  Prereq <- {prereq}
  Slots = {slots}
  Policy = "{policy}"
  Fails = {fails}
INVARIANTS {invariants}
CHECK_DEADLOCK FALSE
"""

ALL_INVARIANTS = (
    "Sufficient TypeOK PrereqBackward QuiescentConverges Converges "
    "SameFailure SerialTrace NoStuckState"
)


def run_tlc(work: Path, module: str, cfg_text: str, tools: str) -> tuple[bool, str]:
    cfg = work / f"{module}.cfg"
    cfg.write_text(cfg_text)
    result = subprocess.run(
        [
            "java",
            "-XX:+UseParallelGC",
            "-cp",
            tools,
            "tlc2.TLC",
            "-workers",
            "auto",
            "-metadir",
            tempfile.mkdtemp(dir=work, prefix="states-"),
            "-config",
            str(cfg),
            str(work / f"{module}.tla"),
        ],
        capture_output=True,
        text=True,
        check=False,
        cwd=work,
    )
    out = result.stdout + result.stderr
    if "No error has been found" in out:
        return True, out
    if "is violated" in out or "is equal to FALSE" in out:
        return False, out
    # Anything else is a TLC/Java failure (parse error, missing jar, ...), not a
    # property violation. Raising keeps it from being reported as a detected race
    # or as a successful mutation.
    raise RuntimeError(f"TLC did not produce a result:\n{out}")


def _states(out: str) -> str:
    # The final summary line; progress lines have a different shape.
    for line in reversed(out.splitlines()):
        if " states generated, " in line and line[:1].isdigit():
            return line.split(" states generated, ")[1].split(" distinct")[0]
    return "?"


def _violation(out: str) -> str:
    for line in out.splitlines():
        if "is violated" in line or "is equal to FALSE" in line:
            return line.replace("Error: ", "").strip()
    return "unexpected TLC output"


def failure_points(plan: list) -> set[int]:
    """The first BUILD that runs and the last STAGE that runs, if any."""
    builds = [i for i, a in enumerate(plan, 1) if a[1] == "BUILD" and a[2] != "SKIP"]
    stages = [i for i, a in enumerate(plan, 1) if a[1] == "STAGE" and a[2] != "SKIP"]
    return set(builds[:1] + stages[-1:])


def check_hand(work: Path, scn: dict, overlay: bool, tools: str) -> tuple[bool, str]:
    """Check that SlotExecutor.tla's hand plan and footprints match the real ones."""
    name = "HandCheck"
    module = "\n".join(
        [
            f"---- MODULE {name} ----",
            "EXTENDS SlotExecutor",
            "RealPlan == <<"
            + ", ".join(
                f'[part |-> "{p}", step |-> "{s}", type |-> "{t}"]'
                for p, s, t in scn["plan"]
            )
            + ">>",
            "RealRD == <<" + ", ".join(_strset(r) for r in scn["reads"]) + ">>",
            "RealWR == <<" + ", ".join(_strset(w) for w in scn["writes"]) + ">>",
            "ASSUME Plan = RealPlan",
            "ASSUME HandRes = " + _strset(scn["resources"]),
            "ASSUME \\A i \\in 1..HandN : "
            "HandReads(i) = RealRD[i] /\\ HandWrites(i) = RealWR[i]",
            "====",
        ]
    )
    (work / f"{name}.tla").write_text(module + "\n")
    cfg = f"""SPECIFICATION Spec
CONSTANTS
  N <- HandN
  Res <- HandRes
  Reads <- HandReads
  Writes <- HandWrites
  Prereq <- HandPrereq
  Slots = 1
  Overlay = {"TRUE" if overlay else "FALSE"}
  Mode = "footprint"
  Policy = "lowest"
  Fails = {{}}
INVARIANTS TypeOK
CHECK_DEADLOCK FALSE
"""
    return run_tlc(work, name, cfg, tools)


def check_scenario(  # noqa: PLR0912, PLR0915
    group: str, tier: str, scn: dict, tools: str, verbose: bool
) -> tuple[bool, dict]:
    plan = scn["plan"]
    label = f"{tier}/{group}:{scn['name']}"

    if MUTATION:
        prereqs = recompute(scn, MUTATION)
    else:
        prereqs = scn["prereqs"]
        # The recorded prerequisites must order exactly what an independent
        # implementation orders.
        if ancestors(prereqs) != ancestors(recompute(scn)):
            print(f"FAIL {label}: sequencer and recomputed prerequisites differ")
            return False, {}

    errors = static_checks(scn, prereqs)
    if errors and MUTATION:
        print(f"     {label}: static check: {len(errors)} unordered conflicts")
    elif errors:
        print(f"FAIL {label}: static: {errors}")
        return False, {}

    ok_all = True
    results = []
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        for f in ("SlotCore.tla", "SlotExecutor.tla"):
            (work / f).write_text((HERE / f).read_text())
        module = "SlotGen"
        (work / f"{module}.tla").write_text(render_module(module, scn, prereqs))

        fails = failure_points(plan)
        slots = min(3, len(plan))
        runs = [
            ("1 slot", 1, "lowest", {min(fails)} if fails else set()),
            (f"{slots} slots", slots, "any", set()),
            (f"{slots} slots + failures", slots, "any", fails),
        ]
        for desc, n, policy, f in runs:
            ok, out = run_tlc(
                work,
                module,
                CFG.format(
                    prereq="GenPrereq",
                    slots=n,
                    policy=policy,
                    fails=_set(f),
                    # Under a mutation, leave the static check out so that
                    # TLC has to find the race by exploration.
                    invariants=ALL_INVARIANTS.replace("Sufficient ", "")
                    if MUTATION
                    else ALL_INVARIANTS,
                ),
                tools,
            )
            results.append(_states(out) if ok else "FAIL")
            if not ok:
                ok_all = False
                print(f"FAIL {label} ({desc}): {_violation(out)}")
                if verbose:
                    print(out)

        control = "-"
        if tier == "coarse":
            ok, _ = run_tlc(
                work,
                module,
                CFG.format(
                    prereq="GenSequencerPrereq",
                    slots=slots,
                    policy="any",
                    fails="{}",
                    invariants="QuiescentConverges",
                ),
                tools,
            )
            control = "no race" if ok else "race"

        hand = ""
        if tier == "coarse" and scn["name"] in ("hand", "ov-hand") and not MUTATION:
            ok_hand, out = check_hand(work, scn, scn["name"] == "ov-hand", tools)
            hand = "; SlotExecutor.tla matches" if ok_hand else "; SlotExecutor.tla DIFFERS"
            if not ok_hand:
                ok_all = False
                if verbose:
                    print(out)

    work_total, critical, cross = parallelism(scn, prereqs)
    status = "ok  " if ok_all else "FAIL"
    print(
        f"{status} {label} ({len(plan)} actions) — states {'/'.join(results)}; "
        f"sequencer-only: {control}; work {work_total}, critical path {critical}, "
        f"cross-step pairs {cross}{hand}"
    )
    return ok_all, {"work": work_total, "critical": critical, "cross": cross}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--tla-tools", default=TLA_TOOLS)
    parser.add_argument("--tier", choices=[*TIERS, "all"], default="all")
    parser.add_argument("--collect", nargs=2, help=argparse.SUPPRESS)
    parser.add_argument("--mutate", choices=["no-war", "no-raw", "no-waw"])
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args()
    global MUTATION  # noqa: PLW0603
    MUTATION = args.mutate

    if args.collect:
        print(json.dumps(collect(*args.collect)))
        return 0

    ok = True
    summary: dict[str, list[dict]] = defaultdict(list)
    tiers = TIERS if args.tier == "all" else (args.tier,)
    for tier in tiers:
        for group in ("plain", "overlay"):
            result = subprocess.run(
                [sys.executable, __file__, "--collect", group, tier],
                capture_output=True,
                text=True,
                check=False,
            )
            if result.returncode != 0:
                print(result.stderr)
                return 1
            for scn in json.loads(result.stdout.strip().splitlines()[-1]):
                scn_ok, metrics = check_scenario(
                    group, tier, scn, args.tla_tools, args.verbose
                )
                ok &= scn_ok
                if metrics:
                    summary[tier].append(metrics)

    print()
    for tier, rows in summary.items():
        work = sum(r["work"] for r in rows)
        critical = sum(r["critical"] for r in rows)
        cross = sum(r["cross"] for r in rows)
        print(
            f"{tier:15} total work {work}, sum of critical paths {critical} "
            f"(bound on speedup {work / critical:.2f}x), cross-step pairs {cross}"
        )
    print("\nall scenarios agree" if ok else "\nSOME SCENARIOS FAILED")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
