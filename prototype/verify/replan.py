#!/usr/bin/env python3
"""Does a parallel run leave state that the next plan reads differently?

The sequencer orders the step states it loads by the modification time of
their state files (``state_manager.py:541-558``) and derives serials from that
order; the outdated and dirty checks compare those serials
(``state_manager.py:350-366, 425-445``).  A serial run writes state files in
plan order.  A parallel run writes them in completion order, which can be any
linear extension of the prerequisite DAG.

For each scenario this script:

1. executes the plan serially with real craft-parts (nil and dump plugins);
2. for several completion orders allowed by the prerequisites, rewrites the
   state-file mtimes as a parallel run could have left them, applies a change
   (or none), plans again with a fresh LifecycleManager, and compares the
   plan with the one planned after the serial order;
3. repeats with *tied* mtimes for actions that could finish together, to
   cover coarse timestamp resolution;
4. statically checks that every pair of states the state manager compares
   is ordered by the prerequisites.

Usage::

    python3 replan.py [-v] [--orders N]
"""

from __future__ import annotations

import argparse
import json
import os
import random
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
PREREQS = HERE.parent
CRAFT_PARTS = os.environ.get("CRAFT_PARTS", "/home/claudio/starcraft/craft-parts")
PYTHON = os.environ.get("CRAFT_PARTS_PYTHON", f"{CRAFT_PARTS}/.venv/bin/python")
WORK_ROOT = Path(os.environ.get("AUDIT_TMP", "/tmp/opencode"))
STEPS = ["PULL", "OVERLAY", "BUILD", "STAGE", "PRIME"]

SCENARIOS = [
    {"name": "independent", "parts": {"a": {}, "b": {}, "c": {}}},
    {"name": "after", "parts": {"a": {}, "b": {"after": ["a"]}, "c": {}}},
    {
        "name": "chain",
        "parts": {"a": {}, "b": {"after": ["a"]}, "c": {"after": ["b"]}, "d": {}},
    },
    {"name": "fanin", "parts": {"a": {}, "b": {}, "c": {"after": ["a", "b"]}}},
]

# Changes applied between the first run and the re-plan.
CHANGES = [
    {"name": "none"},
    {"name": "touch-source-a", "touch": "a"},
    {"name": "change-stage-of-a", "spec": {"a": {"stage": ["fa"]}}},
    {"name": "change-build-of-b", "spec": {"b": {"build-environment": [{"X": "1"}]}}},
]


def _setup() -> None:
    for path in (CRAFT_PARTS, str(PREREQS)):
        if path not in sys.path:
            sys.path.insert(0, path)
    import craft_parts.packages  # noqa: PLC0415
    from craft_parts.packages.base import DummyRepository  # noqa: PLC0415

    craft_parts.packages._get_repository_for_platform = lambda: DummyRepository  # noqa: SLF001


def _spec(parts: dict, work: Path, change: dict | None = None) -> dict:
    spec = {"parts": {}}
    for name, body in parts.items():
        src = work / "sources" / name
        src.mkdir(parents=True, exist_ok=True)
        if not (src / f"f{name}").exists():
            # Create only: touching would make every source look changed.
            (src / f"f{name}").write_text(name)
        entry = {"plugin": "dump", "source": str(src), **body}
        if change and name in change.get("spec", {}):
            entry.update(change["spec"][name])
        spec["parts"][name] = entry
    return spec


def _lcm(spec: dict, work: Path):  # noqa: ANN202
    from craft_parts import LifecycleManager  # noqa: PLC0415

    return LifecycleManager(
        spec, application_name="replan", cache_dir=work / "cache", work_dir=work / "w"
    )


def _ancestors(prereqs: list[frozenset[int]]) -> list[set[int]]:
    anc: list[set[int]] = []
    for pre in prereqs:
        a = set(pre)
        for j in pre:
            a |= anc[j]
        anc.append(a)
    return anc


def random_extension(prereqs, rng: random.Random) -> list[int]:  # noqa: ANN001
    """A random linear extension of the prerequisite DAG (0-based indices)."""
    remaining = set(range(len(prereqs)))
    done: set[int] = set()
    order = []
    while remaining:
        ready = [i for i in remaining if prereqs[i] <= done]
        pick = rng.choice(ready)
        order.append(pick)
        done.add(pick)
        remaining.remove(pick)
    return order


def levels(prereqs) -> list[int]:  # noqa: ANN001
    """Longest-path depth: actions at the same depth may finish together."""
    depth: list[int] = []
    for pre in prereqs:
        depth.append(1 + max((depth[j] for j in pre), default=0))
    return depth


def _set_mtimes(work: Path, plan, finish_rank: dict[int, int]) -> None:  # noqa: ANN001
    # After the sources were written, or every local source looks newer
    # than its pull state and everything is outdated.
    base = time.time_ns() + 86_400_000_000_000
    for i, action in enumerate(plan):
        if action.action_type.name == "SKIP":
            continue
        path = work / "w" / "parts" / action.part_name / "state" / action.step.name.lower()
        if path.exists():
            t = base + finish_rank[i] * 1_000_000_000
            os.utime(path, ns=(t, t))


def _plan_key(plan) -> list[str]:  # noqa: ANN001
    return sorted(f"{a.part_name}:{a.step.name}:{a.action_type.name}" for a in plan)


def static_pairs(plan, prereqs, part_deps: dict[str, set[str]]) -> list[str]:  # noqa: ANN001
    """Pairs of states the state manager compares must be DAG-ordered.

    Same part: every earlier step against a later one (outdated check).
    Dependencies (transitive): the dependency's prerequisite step against the
    dependent's step (dirty check), via dependency_prerequisite_step.
    """
    from craft_parts import Step, steps  # noqa: PLC0415

    anc = _ancestors(prereqs)
    last: dict[tuple[str, str], int] = {}
    for i, a in enumerate(plan):
        if a.action_type.name != "SKIP":
            last[(a.part_name, a.step.name)] = i
    problems = []
    for (part, step), i in last.items():
        others = [(part, s) for s in STEPS[: STEPS.index(step)]]
        dep_step = steps.dependency_prerequisite_step(Step[step])
        if dep_step is not None:
            others += [(d, dep_step.name) for d in part_deps.get(part, ())]
        for key in others:
            j = last.get(key)
            if j is None:
                continue
            if not (j in anc[i] or i in anc[j]):
                problems.append(f"{key} vs {(part, step)} unordered")
    return problems


def run_scenario(scn: dict, orders: int, rng: random.Random, verbose: bool) -> list[str]:
    from craft_parts import Step, parts  # noqa: PLC0415
    from craft_parts_prereqs import attach  # noqa: PLC0415

    failures = []
    for change in CHANGES:
        work = Path(tempfile.mkdtemp(dir=WORK_ROOT, prefix=f"replan-{scn['name']}-"))
        try:
            lcm = _lcm(_spec(scn["parts"], work), work)
            seq = attach(lcm)
            plan = lcm.plan(Step.PRIME)
            prereqs = seq.prerequisites
            with lcm.action_executor() as ex:
                ex.execute(plan)

            part_list = lcm._part_list  # noqa: SLF001
            deps = {
                p.name: {
                    d.name for d in parts.part_dependencies(p, part_list=part_list, recursive=True)
                }
                for p in part_list
            }
            if change["name"] == "none":
                failures += [f"static: {m}" for m in static_pairs(plan, prereqs, deps)]

            if "touch" in change:
                f = work / "sources" / change["touch"] / f"f{change['touch']}"
                f.write_text("changed")
            spec2 = _spec(scn["parts"], work, change)

            def replan(rank: dict[int, int]) -> list[str]:
                _set_mtimes(work, plan, rank)
                if "touch" in change:
                    # Keep the source newer than every state file.
                    f = work / "sources" / change["touch"] / f"f{change['touch']}"
                    os.utime(f, ns=(2_000_000_000_000_000_000,) * 2)
                return _plan_key(_lcm(spec2, work).plan(Step.PRIME))

            serial = replan({i: i for i in range(len(plan))})
            variants = [
                ("random", {i: r for r, i in enumerate(random_extension(prereqs, rng))})
                for _ in range(orders)
            ]
            variants.append(("tied", dict(enumerate(levels(prereqs)))))
            for kind, rank in variants:
                got = replan(rank)
                if got != serial:
                    diff = sorted(set(got) ^ set(serial))
                    failures.append(f"{change['name']} {kind}: plan differs {diff}")
            # Negative control: completion orders that ignore the
            # prerequisites.  Some of them should change the re-plan, or the
            # check above can't detect anything.
            sensitive = 0
            for _ in range(orders):
                perm = list(range(len(plan)))
                rng.shuffle(perm)
                if replan({i: r for r, i in enumerate(perm)}) != serial:
                    sensitive += 1
            CONTROL[scn["name"]] = CONTROL.get(scn["name"], 0) + sensitive
            work_items = sum(1 for a in serial if not a.endswith(":SKIP"))
            if verbose:
                print(f"     {scn['name']}/{change['name']}: {len(variants)} orders, "
                      f"{work_items} non-SKIP actions in re-plan; "
                      f"{sensitive}/{orders} unconstrained orders change it")
        finally:
            shutil.rmtree(work, ignore_errors=True)
    return failures


CONTROL: dict[str, int] = {}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--orders", type=int, default=20)
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--inner", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args()
    if not args.inner:
        return subprocess.call([PYTHON, __file__, "--inner", *sys.argv[1:]])

    _setup()
    rng = random.Random(args.seed)
    ok = True
    for scn in SCENARIOS:
        failures = run_scenario(scn, args.orders, rng, args.verbose)
        ok &= not failures
        print(f"{'ok  ' if not failures else 'FAIL'} {scn['name']}: "
              f"{len(CHANGES)} changes x {args.orders + 1} completion orders; "
              f"control: {CONTROL.get(scn['name'], 0)} unconstrained orders "
              "changed the re-plan")
        for f in failures:
            print(f"     {f}")
    print("\nre-plans are independent of completion order" if ok else "\nORDER-DEPENDENT RE-PLANS")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
