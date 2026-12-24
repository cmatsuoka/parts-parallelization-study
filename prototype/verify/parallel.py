#!/usr/bin/env python3
"""Differential harness for the slot executor prototype.

For every scenario the harness plans **once** with the real sequencer wrapped by
``PrerequisiteSequencer``, then executes the same saved plan in three modes:

- ``serial``: the existing in-process loop, one action at a time;
- ``pool-N``: the slot executor with ``N`` worker processes.

It compares the stage/prime/install trees, the step state files, the output
sequence and the failure record.  ``pool-1`` must equal ``serial`` (the pool
machinery is faithful); ``pool-N`` must equal ``pool-1`` (parallelism is
faithful).

Usage::

    python verify/parallel.py [-v] [--modes serial,pool-1,pool-3] \\
        [--scenarios all|name,...] [--slots 3] [--policy lowest|any] [--keep]

Needs ``CRAFT_PARTS`` (default: ``$HOME/starcraft/craft-parts``) with its
virtualenv, because real lifecycle actions are executed.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import re
import shutil
import stat
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

import yaml

HERE = Path(__file__).resolve().parent
PROTOTYPE = HERE.parent
CRAFT_PARTS = os.environ.get(
    "CRAFT_PARTS", str(Path.home() / "starcraft" / "craft-parts")
)
for _path in (str(PROTOTYPE), CRAFT_PARTS):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from craft_parts import LifecycleManager, Step  # noqa: E402
from craft_parts.features import Features  # noqa: E402
from craft_parts_prereqs import ExecutablePlan, Tier, attach  # noqa: E402
from craft_parts_prereqs.slot_executor import (  # noqa: E402
    SlotExecutor,
    _capture_fds,
)

# --------------------------------------------------------------------------
# Scenarios
# --------------------------------------------------------------------------

SCENARIOS = {
    # Two independent parts: the maximal parallelism case.
    "two-parts": {
        "parts": {"a": {"plugin": "nil"}, "b": {"plugin": "nil"}},
        "files": {"a": {"usr/bin/a": "a"}, "b": {"usr/bin/b": "b"}},
    },
    # A dependency chain: after edges splice STAGEs into the BUILD phase.
    "chain": {
        "parts": {
            "a": {"plugin": "nil"},
            "b": {"plugin": "nil", "after": ["a"]},
            "c": {"plugin": "nil"},
        },
        "files": {
            "a": {"usr/lib/liba.so": "a"},
            "b": {"usr/lib/libb.so": "b"},
            "c": {"usr/bin/c": "c"},
        },
    },
    # Fan-out and fan-in in one project.
    "fan": {
        "parts": {
            "a": {"plugin": "nil"},
            "b": {"plugin": "nil", "after": ["a"]},
            "c": {"plugin": "nil", "after": ["a"]},
            "d": {"plugin": "nil", "after": ["b", "c"]},
        },
        "files": {
            "a": {"usr/include/a.h": "a"},
            "b": {"usr/lib/b.so": "b"},
            "c": {"usr/lib/c.so": "c"},
            "d": {"usr/bin/d": "d"},
        },
    },
    # organize/stage/prime filters: exercises migration.
    "organized": {
        "parts": {
            "a": {
                "plugin": "nil",
                "organize": {"usr/bin/a": "bin/a"},
                "stage": ["bin/*"],
                "prime": ["bin/*"],
            },
            "b": {"plugin": "nil"},
        },
        "files": {
            "a": {"usr/bin/a": "a", "usr/share/a.txt": "a-data"},
            "b": {"usr/bin/b": "b"},
        },
    },
    # More than one partition: stage and prime trees live per partition.
    "partitions": {
        "parts": {
            "a": {
                "plugin": "nil",
                "organize": {"usr/bin/a": "mypart/usr/bin/a"},
            },
            "b": {"plugin": "nil"},
        },
        "files": {"a": {"usr/bin/a": "a"}, "b": {"usr/bin/b": "b"}},
        "partitions": ["default", "mypart"],
    },
    # A failing BUILD: drain policy and failure reporting.
    "fail-build": {
        "parts": {
            "a": {"plugin": "nil"},
            "b": {
                "plugin": "nil",
                "after": ["a"],
                "override-build": "exit 1",
            },
            "c": {"plugin": "nil"},
        },
        "files": {
            "a": {"usr/bin/a": "a"},
            "b": {"usr/bin/b": "b"},
            "c": {"usr/bin/c": "c"},
        },
    },
    # Re-execute an already completed plan to exercise RERUN cleanup.
    "rerun-prime": {
        "parts": {
            "a": {"plugin": "nil"},
            "b": {"plugin": "nil"},
        },
        "files": {"a": {"usr/bin/a": "a"}, "b": {"usr/bin/b": "b"}},
        "rerun": True,
    },
}


def _spec(parts: dict) -> dict:
    return {"parts": {name: {"plugin": "nil", **rest} for name, rest in parts.items()}}


# ---------------------------------------------------------------------------
# Running
# ---------------------------------------------------------------------------


@dataclass
class RunRecord:
    """Raw output of one execution mode."""

    outputs: list[tuple[int, str, str]]
    failure: tuple[int, str, str] | None
    work_dir: Path
    part_names: list[str]
    action_keys: list[tuple[str, str, str]]
    max_concurrent: int | None = None


@dataclass
class Observation:
    """Comparable observation of one execution mode."""

    trees: dict[str, dict] = field(default_factory=dict)
    states: dict[str, object] = field(default_factory=dict)
    output: list[tuple[int, str, str]] = field(default_factory=list)
    failure: tuple[int, str, str] | None = None


def make_manager(
    base: Path, spec: dict, partitions: list[str] | None = None
) -> LifecycleManager:
    """Create a lifecycle manager rooted at ``base``."""
    return LifecycleManager(
        spec,
        application_name="parallel",
        cache_dir=str(base / "cache"),
        work_dir=str(base / "work"),
        partitions=partitions,
    )


def write_fixtures(lcm: LifecycleManager, files: dict[str, dict[str, str]]) -> None:
    """Put files in each part's install dir, as a build would have produced them."""
    parts = {part.name: part for part in lcm._sequencer._part_list}  # noqa: SLF001
    for name, entries in files.items():
        install = parts[name].part_install_dir
        for relative, content in entries.items():
            path = install / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content)


def plan_once(
    base: Path,
    spec: dict,
    partitions: list[str] | None = None,
    *,
    files: dict[str, dict[str, str]] | None = None,
    rerun: bool = False,
) -> ExecutablePlan:
    """Plan once; every mode executes this same saved plan (assumption A6)."""
    Features.reset()
    lcm = make_manager(base, spec, partitions)
    sequencer = attach(lcm, Tier.COARSE)
    if rerun:
        write_fixtures(lcm, files or {})
        initial_actions = lcm.plan(Step.PRIME)
        with lcm.action_executor() as context:
            for action in initial_actions:
                context.execute(action)
        lcm.plan(Step.PRIME, rerun=True)
    else:
        lcm.plan(Step.PRIME)
    return sequencer.executable_plan


def prepare_rerun(lcm: LifecycleManager, files: dict[str, dict[str, str]]) -> None:
    """Complete the initial plan so a subsequent plan can contain RERUN actions."""
    write_fixtures(lcm, files)
    initial_actions = lcm.plan(Step.PRIME)
    with lcm.action_executor() as context:
        for action in initial_actions:
            context.execute(action)


def action_key(action) -> tuple[str, str, str]:  # noqa: ANN001
    """Return the stable identity used by the re-plan check."""
    return (action.part_name, action.step.name, action.action_type.name)


def replan_keys(
    base: Path, spec: dict, partitions: list[str] | None = None
) -> set[tuple[str, str, str]]:
    """Plan a fresh manager over an executed work tree."""
    Features.reset()
    lcm = make_manager(base, spec, partitions)
    attach(lcm, Tier.COARSE)
    return {action_key(action) for action in lcm.plan(Step.PRIME)}


def run_serial(
    lcm: LifecycleManager, actions: list, capture_dir: Path
) -> RunRecord:
    """Run the plan in this process, exactly as the current executor does."""
    capture_dir.mkdir(parents=True, exist_ok=True)
    outputs: list[tuple[int, str, str]] = []
    failure: tuple[int, str, str] | None = None
    with lcm.action_executor() as context:
        for index, action in enumerate(actions):
            out_path = capture_dir / f"{index:04d}.out"
            err_path = capture_dir / f"{index:04d}.err"
            try:
                with _capture_fds(out_path, err_path):
                    context.execute(action)
            except BaseException as exc:  # noqa: BLE001 - recorded as the result
                failure = (index, type(exc).__name__, str(exc))
            outputs.append(
                (
                    index,
                    out_path.read_text(errors="replace"),
                    err_path.read_text(errors="replace"),
                )
            )
            if failure is not None:
                break
    return RunRecord(
        outputs=outputs,
        failure=failure,
        work_dir=lcm.project_info.dirs.work_dir,
        part_names=[part.name for part in lcm._sequencer._part_list],  # noqa: SLF001
        action_keys=[action_key(action) for action in actions],
    )


def run_pool(
    lcm: LifecycleManager,
    plan: ExecutablePlan,
    capture_dir: Path,
    slots: int,
    policy: str,
) -> RunRecord:
    """Run the plan through the process-pool slot executor."""
    capture_dir.mkdir(parents=True, exist_ok=True)
    emitted: list[tuple[int, str, str]] = []
    with lcm.action_executor() as context:
        result = SlotExecutor(
            context,
            plan,
            slots=slots,
            policy=policy,
            log_dir=capture_dir,
            emit=lambda i, out, err: emitted.append((i, out, err)),
        ).run()
    failure = None
    if result.failure_index is not None:
        outcome = result.outcomes[result.failure_index]
        assert outcome is not None
        failure = (outcome.index, outcome.error_type, outcome.error_message)
    return RunRecord(
        outputs=emitted,
        failure=failure,
        work_dir=lcm.project_info.dirs.work_dir,
        part_names=[part.name for part in lcm._sequencer._part_list],  # noqa: SLF001
        action_keys=[action_key(action) for action in plan.actions],
        max_concurrent=result.max_concurrent,
    )


# ---------------------------------------------------------------------------
# Observing and comparing
# ---------------------------------------------------------------------------

_ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
_TIMESTAMP = re.compile(r"^\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d")


def normalize(text: str | None, roots: list[Path]) -> str:
    """Make output comparable across runs and work directories."""
    if text is None:
        return ""
    text = _ANSI.sub("", text)
    for root in sorted({str(r) for r in roots}, key=len, reverse=True):
        text = text.replace(root, "<ROOT>")
    lines = [line for line in text.splitlines() if not _TIMESTAMP.match(line)]
    return "\n".join(lines)


def tree_signature(root: Path) -> dict[str, tuple]:
    """A content-based description of a tree, independent of inodes and mtimes."""
    result: dict[str, tuple] = {}
    if not root.exists():
        return result
    for path in sorted(root.rglob("*")):
        relative = path.relative_to(root).as_posix()
        if path.is_symlink():
            result[relative] = ("symlink", os.readlink(path))
        elif path.is_dir():
            result[relative] = ("dir",)
        elif path.is_file():
            data = path.read_bytes()
            result[relative] = (
                "file",
                hashlib.sha256(data).hexdigest(),
                stat.S_IMODE(path.stat().st_mode),
            )
    return result


def state_signature(work_dir: Path) -> dict[str, object]:
    """The parsed step state files, keyed by their path in the work dir."""
    result: dict[str, object] = {}
    parts_dir = work_dir / "parts"
    if not parts_dir.exists():
        return result
    for path in sorted(parts_dir.glob("*/state/*")):
        if path.is_file():
            key = path.relative_to(work_dir).as_posix()
            result[key] = yaml.safe_load(path.read_text())
    return result


def observe(record: RunRecord) -> Observation:
    """Collect the comparable observation of one run."""
    work_dir = record.work_dir
    roots = [work_dir, work_dir.parent, work_dir.parent.parent]
    trees = {
        "stage": tree_signature(work_dir / "stage"),
        "prime": tree_signature(work_dir / "prime"),
    }
    # Non-default partitions have their own stage and prime trees.
    for tree in sorted((work_dir / "partitions").glob("*/*")):
        if tree.name in ("stage", "prime") and tree.is_dir():
            trees[f"{tree.name}:{tree.parent.name}"] = tree_signature(tree)
    for part in record.part_names:
        trees[f"install:{part}"] = tree_signature(work_dir / "parts" / part / "install")
    failure = None
    if record.failure is not None:
        index, error_type, message = record.failure
        failure = (index, error_type, normalize(message, roots))
    return Observation(
        trees=trees,
        states=state_signature(work_dir),
        output=[
            (index, normalize(out, roots), normalize(err, roots))
            for index, out, err in record.outputs
        ],
        failure=failure,
    )


def _first_difference(base: object, other: object, path: str = "") -> str | None:
    """Describe the first difference between two nested observations."""
    if type(base) is not type(other):
        return f"{path or '<root>'}: {base!r} != {other!r}"
    if isinstance(base, dict):
        for key in sorted(set(base) | set(other), key=str):
            if key not in base:
                return f"{path}/{key}: only in the other run"
            if key not in other:
                return f"{path}/{key}: only in the serial run"
            difference = _first_difference(base[key], other[key], f"{path}/{key}")
            if difference:
                return difference
        return None
    if isinstance(base, list):
        if len(base) != len(other):
            return f"{path}: length {len(base)} != {len(other)}"
        for index, (left, right) in enumerate(zip(base, other, strict=True)):
            difference = _first_difference(left, right, f"{path}[{index}]")
            if difference:
                return difference
        return None
    if base != other:
        return f"{path or '<root>'}: {base!r} != {other!r}"
    return None


def compare(
    observations: dict[str, Observation],
    *,
    policy: str = "lowest",
    action_keys: list[tuple[str, str, str]] | None = None,
) -> list[str]:
    """Compare every mode against the serial baseline."""
    problems: list[str] = []
    base = observations["serial"]
    for mode, observed in observations.items():
        if mode == "serial":
            continue
        # With the lowest policy, one slot follows the serial order exactly,
        # even after a failure.  The "any" policy can run later actions first.
        strict = base.failure is None or (mode == "pool-1" and policy == "lowest")
        if observed.failure != base.failure:
            problems.append(
                f"{mode}: failure {observed.failure!r} != {base.failure!r}"
            )
        difference = _first_difference(base.output, observed.output, "output")
        if difference:
            problems.append(f"{mode}: {difference}")
        if strict:
            for field_name in ("trees", "states"):
                difference = _first_difference(
                    getattr(base, field_name),
                    getattr(observed, field_name),
                    field_name,
                )
                if difference:
                    problems.append(f"{mode}: {difference}")
        else:
            # After a failure, in-flight actions may have changed the trees and
            # written later state.  Every entry produced by the serial prefix
            # must still match, while entries created only by in-flight actions
            # are allowed to differ.
            for tree_name, base_tree in base.trees.items():
                observed_tree = observed.trees.get(tree_name, {})
                for key, value in base_tree.items():
                    if observed_tree.get(key) != value:
                        problems.append(f"{mode}: tree {tree_name}/{key} differs")
            failure_index = base.failure[0] if base.failure is not None else len(action_keys or [])
            prefix_state_keys = {
                f"parts/{part}/state/{step.lower()}"
                for part, step, _ in (action_keys or [])[:failure_index]
            }
            for key, value in base.states.items():
                if key not in prefix_state_keys:
                    continue
                if observed.states.get(key) != value:
                    problems.append(f"{mode}: state {key} differs")
    return problems


# ---------------------------------------------------------------------------
# Driving one scenario
# ---------------------------------------------------------------------------


def _mode_slots(mode: str, default: int) -> int | None:
    if mode == "serial":
        return None
    if mode == "pool":
        return default
    if mode.startswith("pool-"):
        return int(mode.split("-", 1)[1])
    raise ValueError(f"unknown mode {mode!r}")


# Scenarios where more than one action must actually run at once for the
# multi-slot check to mean anything.
REQUIRED_CONCURRENCY = {"two-parts": 2, "fan": 2}


def run_scenario(  # noqa: PLR0913
    name: str,
    base: Path,
    *,
    modes: tuple[str, ...] = ("serial", "pool-1"),
    slots: int = 3,
    policy: str = "lowest",
    verbose: bool = False,
) -> tuple[dict[str, Observation], dict[str, RunRecord]]:
    """Run one scenario in every mode and return observations and records.

    The serial baseline is always executed, even if it is not in ``modes``,
    because every comparison is against it.
    """
    scenario = SCENARIOS[name]
    spec = _spec(scenario["parts"])
    partitions = scenario.get("partitions")
    base.mkdir(parents=True, exist_ok=True)
    plan = plan_once(
        base / "template",
        spec,
        partitions,
        files=scenario.get("files"),
        rerun=scenario.get("rerun", False),
    )
    actions = list(plan.actions)
    if verbose:
        print(f"{name}: {len(actions)} actions")

    executed = modes if "serial" in modes else ("serial", *modes)
    observations: dict[str, Observation] = {}
    records: dict[str, RunRecord] = {}
    for mode in executed:
        run_dir = base / mode
        lcm = make_manager(run_dir, spec, partitions)
        if scenario.get("rerun", False):
            prepare_rerun(lcm, scenario.get("files", {}))
        else:
            write_fixtures(lcm, scenario.get("files", {}))
        capture = run_dir / "logs"
        slots_for_mode = _mode_slots(mode, slots)
        if slots_for_mode is None:
            record = run_serial(lcm, actions, capture)
        else:
                record = run_pool(
                    lcm,
                    plan,
                    capture,
                slots_for_mode,
                policy,
            )
        observations[mode] = observe(record)
        records[mode] = record
        if verbose:
            detail = (
                f", max concurrent {record.max_concurrent}"
                if record.max_concurrent
                else ""
            )
            print(
                f"{name}/{mode}: failure {record.failure}, "
                f"{len(record.outputs)} outputs{detail}"
            )
    return observations, records


def check_scenario(  # noqa: PLR0913
    name: str,
    base: Path,
    *,
    modes: tuple[str, ...] = ("serial", "pool-1"),
    slots: int = 3,
    policy: str = "lowest",
    verbose: bool = False,
) -> list[str]:
    """Run one scenario in every mode and return the differences."""
    observations, records = run_scenario(
        name,
        base,
        modes=modes,
        slots=slots,
        policy=policy,
        verbose=verbose,
    )
    problems = compare(
        observations,
        policy=policy,
        action_keys=records["serial"].action_keys,
    )
    scenario = SCENARIOS[name]
    spec = _spec(scenario["parts"])
    expected_replan = replan_keys(base / "serial", spec, scenario.get("partitions"))
    for mode, record in records.items():
        if record.failure is None:
            actual_keys = replan_keys(base / mode, spec, scenario.get("partitions"))
            if actual_keys != expected_replan:
                problems.append(f"{mode}: re-plan action set differs")
    required = REQUIRED_CONCURRENCY.get(name, 0)
    for mode, record in records.items():
        slots_for_mode = _mode_slots(mode, slots)
        if (
            required
            and slots_for_mode is not None
            and slots_for_mode > 1
            and record.max_concurrent is not None
            and record.max_concurrent < required
        ):
            problems.append(
                f"{mode}: max concurrent {record.max_concurrent} < {required}"
            )
    return problems


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--modes", default="serial,pool-1,pool-3")
    parser.add_argument("--scenarios", default="all")
    parser.add_argument("--slots", type=int, default=3)
    parser.add_argument("--policy", default="lowest", choices=["lowest", "any"])
    parser.add_argument("--keep", action="store_true")
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args(argv)

    modes = tuple(args.modes.split(","))
    names = (
        list(SCENARIOS)
        if args.scenarios == "all"
        else [name for name in args.scenarios.split(",") if name]
    )
    failed = 0
    for name in names:
        if name not in SCENARIOS:
            parser.error(f"unknown scenario {name!r}")
        base = Path(tempfile.mkdtemp(prefix=f"parallel-{name}-"))
        try:
            problems = check_scenario(
                name,
                base,
                modes=modes,
                slots=args.slots,
                policy=args.policy,
                verbose=args.verbose,
            )
        finally:
            if args.keep:
                print(f"kept {base}")
            else:
                shutil.rmtree(base, ignore_errors=True)
        if problems:
            failed += 1
            print(f"FAIL {name}")
            for problem in problems:
                print(f"     {problem}")
        else:
            print(f"ok   {name}: {' == '.join(modes)}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
