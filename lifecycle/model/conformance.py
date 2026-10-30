#!/usr/bin/env python3
"""Conformance harness for the TLA+ model of the craft-parts planner.

Runs the *real* ``craft_parts`` sequencer and the TLA+ model over the same
scenarios and compares the resulting plans.

The two implementations disagree about the *order* of the plan: the Python
expands a part's dependencies by iterating a ``set``, and ``Part`` uses
identity hashing, so the expansion order varies between processes.  The
comparison is therefore made on the *set* of actions, not on the sequence.

Usage::

    python3 conformance.py [--tla-tools /path/to/tla2tools.jar] [-v]

The harness needs ``craft-parts`` importable.  Set ``CRAFT_PARTS`` to point at
a checkout if it is not on the path.
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent

CRAFT_PARTS = os.environ.get("CRAFT_PARTS", "/home/claudio/starcraft/craft-parts")
TLA_TOOLS = os.environ.get("TLA_TOOLS", "/tmp/opencode/tla2tools.jar")

if CRAFT_PARTS not in sys.path:
    sys.path.insert(0, CRAFT_PARTS)

from craft_parts import Action, LifecycleManager, Step  # noqa: E402
from craft_parts.infos import ProjectOptions  # noqa: E402
from craft_parts.state_manager import StateManager, states  # noqa: E402
from craft_parts.state_manager.state_manager import get_part_properties  # noqa: E402

STEPS = ("PULL", "BUILD", "STAGE", "PRIME")


class Scenario:
    """A planner scenario.

    :param name: identifier used in reports.
    :param parts: part names, in declaration order.
    :param after: mapping of part name -> parts it depends on.
    :param ran: mapping of part name -> steps that have already run.
    :param perturbed: mapping of part name -> steps whose recorded properties
        differ from the current ones.
    :param target: the target step to plan for.
    """

    def __init__(
        self,
        name: str,
        parts: list[str],
        after: dict[str, list[str]] | None = None,
        ran: dict[str, list[str]] | None = None,
        perturbed: dict[str, list[str]] | None = None,
        target: str = "PRIME",
        rerun: bool = False,
    ) -> None:
        self.name = name
        self.parts = parts
        self.after = after or {}
        self.ran = ran or {}
        self.perturbed = perturbed or {}
        self.target = target
        self.rerun = rerun


EXECUTOR_FIXTURES = {
    "clean-two-parts": {"a": {"usr/bin/a": "a"}, "b": {"usr/bin/b": "b"}},
    "clean-three-parts": {
        "a": {"usr/bin/a": "a"},
        "b": {"usr/bin/b": "b"},
        "c": {"usr/bin/c": "c"},
    },
}


SCENARIOS = [
    Scenario("clean-two-parts", ["a", "b"]),
    Scenario("clean-three-parts", ["a", "b", "c"]),
    Scenario("dependency-chain", ["a", "b", "c"], after={"b": ["a"], "c": ["b"]}),
    Scenario("dependency-fanout", ["a", "b", "c", "d"], after={"a": ["c", "d"]}),
    Scenario("dependency-fanin", ["a", "b", "c"], after={"c": ["a", "b"]}),
    Scenario(
        "pull-and-build-ran",
        ["a", "b"],
        after={"b": ["a"]},
        ran={"a": ["PULL", "BUILD"], "b": ["PULL"]},
    ),
    Scenario(
        "everything-ran",
        ["a", "b"],
        after={"b": ["a"]},
        ran={"a": list(STEPS), "b": list(STEPS)},
    ),
    Scenario(
        "properties-changed",
        ["a", "b"],
        ran={"a": ["PULL", "BUILD"], "b": ["PULL"]},
        perturbed={"a": ["BUILD"]},
    ),
    Scenario(
        "dependency-rerun",
        ["a", "b"],
        after={"b": ["a"]},
        ran={"a": ["PULL", "BUILD", "STAGE"], "b": ["PULL"]},
    ),
    Scenario("target-stage", ["a", "b"], after={"b": ["a"]}, target="STAGE"),
    Scenario("target-build", ["a", "b"], target="BUILD"),
    Scenario(
        "rerun-target",
        ["a", "b"],
        after={"b": ["a"]},
        ran={"a": list(STEPS), "b": list(STEPS)},
        rerun=True,
    ),
]


# --------------------------------------------------------------------------
# Running the real sequencer
# --------------------------------------------------------------------------


def _parts_spec(scn: Scenario) -> dict:
    spec: dict = {"parts": {}}
    for name in scn.parts:
        entry: dict = {"plugin": "nil"}
        deps = scn.after.get(name)
        if deps:
            entry["after"] = deps
        spec["parts"][name] = entry
    return spec


def _perturbed_properties(part, part_list, step_name: str) -> dict:
    """Return the part's properties with the relevant key changed."""
    props = dict(get_part_properties(part, part_list=part_list))
    key = {
        "PULL": "stage-packages",
        "BUILD": "build-packages",
        "STAGE": "stage",
        "PRIME": "prime",
    }[step_name]
    value = props.get(key)
    if isinstance(value, list):
        props[key] = [*value, "perturbed-package"]
    else:
        props[key] = "perturbed"
    return props


def _write_state(
    part,
    step_name: str,
    part_list,
    project_info,
    *,
    perturbed: bool,
    mtime: int,
) -> None:
    """Write a state file for the given part and step, as the executor would."""
    step = Step[step_name]
    state_dir = part.part_state_dir
    state_dir.mkdir(parents=True, exist_ok=True)

    properties = get_part_properties(part, part_list=part_list)
    if perturbed:
        properties = _perturbed_properties(part, part_list, step_name)

    options = ProjectOptions.from_project_info(project_info)

    if step == Step.PULL:
        state = states.PullState(part_properties=properties, project_options=options)
    elif step == Step.BUILD:
        state = states.BuildState(
            part_properties=properties, project_options=options, overlay_hash=""
        )
    elif step == Step.STAGE:
        state = states.StageState(
            part_properties=properties, project_options=options, overlay_hash=""
        )
    elif step == Step.PRIME:
        state = states.PrimeState(
            part_properties=properties, project_options=options
        )
    else:  # pragma: no cover - the harness never uses OVERLAY
        raise ValueError(step)

    path = state_dir / step.name.lower()
    state.write(path)
    os.utime(path, (mtime, mtime))


def run_real(scn: Scenario, work_dir: Path) -> tuple[set, dict, list[Action]]:
    """Run the real sequencer and return the plan and the model inputs."""
    spec = _parts_spec(scn)
    lcm = LifecycleManager(
        spec,
        application_name="conformance",
        cache_dir=str(work_dir / "cache"),
        work_dir=str(work_dir),
    )
    part_list = lcm._sequencer._part_list  # noqa: SLF001
    project_info = lcm.project_info

    # Write the state files for the steps that have already run.  Their
    # modification times define the order in which the sequencer loads them,
    # and hence the serial numbers it assigns.
    mtime = 1_600_000_000
    for name in scn.parts:
        part = next(p for p in part_list if p.name == name)
        for step_name in scn.ran.get(name, []):
            mtime += 1
            _write_state(
                part,
                step_name,
                part_list,
                project_info,
                perturbed=step_name in scn.perturbed.get(name, []),
                mtime=mtime,
            )

    lcm.reload_state()

    # Introspect with a *separate* state manager, so that priming its
    # dirty-report cache cannot influence the sequencer's own planning.
    probe = StateManager(project_info=project_info, part_list=part_list)

    serials: dict[tuple[str, str], int] = {}
    props_changed: dict[str, dict[str, bool]] = {}
    for name in scn.parts:
        part = next(p for p in part_list if p.name == name)
        for step_name in STEPS:
            step = Step[step_name]
            stw = probe._state_db.get(part_name=name, step=step)  # noqa: SLF001
            serials[(name, step_name)] = stw.serial if stw else 0
            report = probe.check_if_dirty(part, step)
            dirty = bool(report and getattr(report, "dirty_properties", None))
            props_changed.setdefault(name, {})[step_name] = dirty

    plan = lcm.plan(Step[scn.target], rerun=scn.rerun)
    actions = {(a.part_name, a.step.name, a.action_type.name) for a in plan}

    inputs = {
        "parts": list(scn.parts),
        "part_order": [p.name for p in part_list],
        "deps": {p.name: list(p.spec.after) for p in part_list},
        "serials": serials,
        "props_changed": props_changed,
        "next_serial": max(serials.values(), default=0) + 1,
    }
    return actions, inputs, plan


def _tree_contents(directory: Path) -> set[tuple[str, str]]:
    """Return the regular-file observation used by the executor model."""
    if not directory.exists():
        return set()
    return {
        (path.relative_to(directory).as_posix(), path.read_text())
        for path in directory.rglob("*")
        if path.is_file() and not path.is_symlink()
    }


def run_real_executor(
    scn: Scenario, work_dir: Path, actions: list[Action]
) -> tuple[set[tuple[str, str]], set[tuple[str, str]]] | None:
    """Run built-in stage/prime migration over deterministic build fixtures."""
    fixtures = EXECUTOR_FIXTURES.get(scn.name)
    if fixtures is None:
        return None

    spec = {"parts": {name: {"plugin": "nil"} for name in scn.parts}}
    lcm = LifecycleManager(
        spec,
        application_name="conformance_executor",
        cache_dir=str(work_dir / "cache"),
        work_dir=str(work_dir),
    )
    part_list = lcm._sequencer._part_list  # noqa: SLF001
    parts_by_name = {part.name: part for part in part_list}

    # Stage collision checking scans all install directories before the first stage.
    for name, files in fixtures.items():
        install = parts_by_name[name].part_install_dir
        for relative, content in files.items():
            path = install / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content)

    execution = [
        Action(action.part_name, action.step, action.action_type)
        for action in actions
        if action.step in {Step.STAGE, Step.PRIME}
    ]
    with lcm.action_executor() as ctx:
        ctx.execute(execution)

    return _tree_contents(lcm.project_info.stage_dir), _tree_contents(
        lcm.project_info.prime_dir
    )


# --------------------------------------------------------------------------
# Rendering the scenario as TLA+
# --------------------------------------------------------------------------

TLA_HEADER = "\\* ==== BEGIN SCENARIO (harness-generated) ===="
TLA_FOOTER = "\\* ==== END SCENARIO (harness-generated) ===="


def _tla_str(value: str) -> str:
    return '"' + value + '"'


def _tla_set(values) -> str:
    if not values:
        return "{}"
    return "{" + ", ".join(_tla_str(v) for v in sorted(values)) + "}"


def _tla_seq(values) -> str:
    return "<<" + ", ".join(_tla_str(v) for v in values) + ">>"


def _render_contents(contents: dict[str, dict[str, str]], parts: list[str]) -> list[str]:
    lines = ["BuildOutputValue ==", "  [p \\in PartsValue |->"]
    values = []
    for part in parts:
        entries = contents.get(part, {})
        pairs = ", ".join(
            f'<<"/{path}", "{content}">>' for path, content in sorted(entries.items())
        )
        values.append(f'IF p = "{part}" THEN {{{pairs}}}')
    lines.append("    " + " ELSE ".join(values) + " ELSE {}]")
    return lines


def render_scenario(inputs: dict, scn: Scenario) -> str:
    """Render the TLA+ scenario block for the given inputs."""
    parts = inputs["parts"]
    order = inputs["part_order"]
    deps = inputs["deps"]
    serials = inputs["serials"]
    props = inputs["props_changed"]

    ran_set = ", ".join(
        f'<<"{p}", "{s}">>'
        for p in parts
        for s in STEPS
        if serials.get((p, s), 0) > 0
    )
    serial_chain = []
    for p in parts:
        for s in STEPS:
            value = serials.get((p, s), 0)
            if value > 0:
                serial_chain.append(
                    f'IF <<p, s>> = <<"{p}", "{s}">> THEN {value}'
                )
    if serial_chain:
        serial_chain = " ELSE ".join(serial_chain) + " ELSE 0"
    else:
        serial_chain = "0"
    props_set = ", ".join(
        f'<<"{p}", "{s}">>'
        for p in parts
        for s in STEPS
        if props.get(p, {}).get(s)
    )
    deps_chain = []
    for p in parts:
        deps_chain.append(f'IF x = {_tla_str(p)} THEN {_tla_set(deps.get(p, []))}')
    deps_value = " ELSE ".join(deps_chain) + " ELSE {}"

    lines = [
        TLA_HEADER,
        "",
        f"PartsValue == {_tla_set(parts)}",
        "",
        'StepSeqValue == <<"PULL", "BUILD", "STAGE", "PRIME">>',
        "",
        f"PartOrderValue == {_tla_seq(order)}",
        "",
        "DepsValue == [x \\in PartsValue |-> " + deps_value + "]",
        "",
        f"RanSet == {{{ran_set}}}",
        "",
        "RanValue(p, s) == <<p, s>> \\in RanSet",
        "",
        "SerialValue(p, s) ==",
        "  " + serial_chain,
        "",
        "InitInfoValue ==",
        "  [p \\in PartsValue |->",
        "    [s \\in Steps |->",
        "      [ran |-> RanValue(p, s),",
        "       serial |-> SerialValue(p, s),",
        "       updated |-> FALSE]]]",
        "",
        f"InitNextSerialValue == {inputs['next_serial']}",
        "",
        f"PropsSet == {{{props_set}}}",
        "",
        "PropsValue(p, s) == <<p, s>> \\in PropsSet",
        "",
        "PropsChangedValue ==",
        "  [p \\in PartsValue |->",
        "    [s \\in Steps |-> PropsValue(p, s)]]",
        "",
        "SourceModifiedValue == [p \\in PartsValue |-> FALSE]",
        "",
        "SourceOutputValue ==",
        "  [p \\in PartsValue |-> {}]",
        "",
        "OverlayOutputValue ==",
        "  [p \\in PartsValue |-> {}]",
        "",
        *_render_contents(EXECUTOR_FIXTURES.get(scn.name, {}), parts),
        "",
        "StageSelectionValue ==",
        "  [p \\in PartsValue |-> BuildOutputValue[p]]",
        "",
        "PrimeSelectionValue ==",
        "  [p \\in PartsValue |-> BuildOutputValue[p]]",
        "",
        f'TargetStepValue == "{scn.target}"',
        "",
        f"RerunTargetValue == {'TRUE' if scn.rerun else 'FALSE'}",
        "",
        TLA_FOOTER,
    ]
    return "\n".join(lines)


# --------------------------------------------------------------------------
# Running TLC
# --------------------------------------------------------------------------

ACTION_RE = re.compile(
    r'\[part \|-> "([^"]*)", step \|-> "([^"]*)", atype \|-> "([^"]*)"\]'
)
TREE_ENTRY_RE = re.compile(r'<<"/([^"\n]+)", "([^"\n]*)">>')

CFG = """SPECIFICATION Spec
CONSTANTS
  Parts          <- PartsValue
  StepSeq        <- StepSeqValue
  PartOrder      <- PartOrderValue
  Deps           <- DepsValue
  InitInfo       <- InitInfoValue
  InitNextSerial <- InitNextSerialValue
  PropsChanged   <- PropsChangedValue
  SourceModified <- SourceModifiedValue
  SourceOutput   <- SourceOutputValue
  OverlayOutput  <- OverlayOutputValue
  BuildOutput    <- BuildOutputValue
  StageSelection <- StageSelectionValue
  PrimeSelection <- PrimeSelectionValue
  TargetStep     <- TargetStepValue
  RerunTarget    <- RerunTargetValue
INVARIANTS
  TypeOK
  SerialMonotonic
  EveryPartPrimed
  ExecutorMatchesFold
"""


def run_model(
    scn: Scenario, inputs: dict, work_dir: Path, tools: str
) -> tuple[set, tuple[set[tuple[str, str]], set[tuple[str, str]]]]:
    """Run TLC over the model with the given scenario and return the plan."""
    module = work_dir / "CurrentLifecycle.tla"
    text = (HERE / "CurrentLifecycle.tla").read_text()
    start = text.index(TLA_HEADER)
    end = text.index(TLA_FOOTER) + len(TLA_FOOTER) + 1
    module.write_text(text[:start] + render_scenario(inputs, scn) + text[end:])

    cfg = work_dir / "CurrentLifecycle.cfg"
    cfg.write_text(CFG)

    result = subprocess.run(
        [
            "java",
            "-cp",
            str(tools),
            "tlc2.TLC",
            "-config",
            str(cfg),
            str(module),
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    output = result.stdout + result.stderr
    if "No error has been found" not in output:
        raise RuntimeError(f"TLC failed for scenario {scn.name}:\n{output}")

    plan_block = output.split('"PLAN="', 1)
    if len(plan_block) != 2:
        raise RuntimeError(f"no plan in TLC output for {scn.name}:\n{output}")
    body = plan_block[1].split(">> >>", 1)[0]
    stage_block = output.split('"EXEC_STAGE="', 1)
    prime_block = output.split('"EXEC_PRIME="', 1)
    if len(stage_block) != 2 or len(prime_block) != 2:
        raise RuntimeError(f"no executor output for {scn.name}:\n{output}")
    stage = set(TREE_ENTRY_RE.findall(stage_block[1].split('"EXEC_PRIME="', 1)[0]))
    prime = set(TREE_ENTRY_RE.findall(prime_block[1].split("Model checking", 1)[0]))
    return set(ACTION_RE.findall(body)), (stage, prime)


# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------


def check(scn: Scenario, verbose: bool, tools: str) -> bool:
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        real_work = tmp_path / "real"
        real_work.mkdir()
        model_work = tmp_path / "model"
        model_work.mkdir()

        real_actions, inputs, plan = run_real(scn, real_work)
        model_actions, model_trees = run_model(scn, inputs, model_work, tools)
        real_trees = run_real_executor(scn, real_work, plan)

    if real_actions == model_actions and (real_trees is None or real_trees == model_trees):
        if verbose:
            print(f"ok   {scn.name}  ({len(real_actions)} actions)")
        return True

    print(f"FAIL {scn.name}")
    for item in sorted(real_actions - model_actions):
        print(f"     only in craft-parts: {item}")
    for item in sorted(model_actions - real_actions):
        print(f"     only in the model:   {item}")
    if real_trees is not None and real_trees != model_trees:
        print(f"     executor trees differ: craft-parts={real_trees}, model={model_trees}")
    return False


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tla-tools", default=TLA_TOOLS, help="path to tla2tools.jar")
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args()

    tools = args.tla_tools

    if not Path(tools).is_file():
        print(f"tla2tools.jar not found at {tools}", file=sys.stderr)
        return 2

    failures = 0
    for scn in SCENARIOS:
        try:
            if not check(scn, args.verbose, tools):
                failures += 1
        except Exception as exc:  # noqa: BLE001
            print(f"ERROR {scn.name}: {exc}")
            failures += 1

    total = len(SCENARIOS)
    if failures:
        print(f"\n{failures}/{total} scenarios failed")
        return 1
    print(f"\nall {total} scenarios agree")
    return 0


if __name__ == "__main__":
    sys.exit(main())
