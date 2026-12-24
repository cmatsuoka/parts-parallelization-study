"""Unit tests for the pure slot scheduler and the ordered output emitter."""

from __future__ import annotations

import random
from concurrent.futures import Future
from pathlib import Path
from types import SimpleNamespace

import pytest

from craft_parts_prereqs import slot_executor
from craft_parts_prereqs import ExecutablePlan
from craft_parts_prereqs.footprints import Footprint, PlanContext, Tier, action_footprint
from craft_parts_prereqs.slot_executor import (
    OrderedEmitter,
    Outcome,
    Scheduler,
    SlotExecutor,
)
from craft_parts_prereqs.tracker import PrerequisiteTracker


def _plan(actions, prerequisites, context: PlanContext) -> ExecutablePlan:
    return ExecutablePlan(
        actions=tuple(actions),
        prerequisites=tuple(frozenset(value) for value in prerequisites),
        footprints=tuple(action_footprint(action, context) for action in actions),
        context=context,
        tier=Tier.COARSE,
    )


class ScriptedPool:
    """A launch function whose completion order is scripted by the test.

    ``wait`` replaces ``concurrent.futures.wait`` (monkeypatched), so the
    scheduler runs single-threaded and deterministically.  The script lists
    ``(index, ok)`` completions in order; when it is exhausted, every
    outstanding action completes successfully.
    """

    def __init__(self, script: list[tuple[int, bool]] | None = None) -> None:
        self._script = list(script or [])
        self._outstanding: dict[int, Future[Outcome]] = {}
        self._index: dict[Future[Outcome], int] = {}
        self.launched: list[int] = []
        self.max_outstanding = 0
        self.launched_at_failure: int | None = None

    def launch(self, index: int) -> Future[Outcome]:
        future: Future[Outcome] = Future()
        self.launched.append(index)
        self._outstanding[index] = future
        self._index[future] = index
        self.max_outstanding = max(self.max_outstanding, len(self._outstanding))
        return future

    def wait(self, futures, return_when=None):  # noqa: ANN001, ANN201
        assert return_when is None or return_when is slot_executor.FIRST_COMPLETED
        if self._script:
            index, ok = self._script.pop(0)
            assert index in self._outstanding, (
                f"scripted action {index} is not running; running: "
                f"{sorted(self._outstanding)}"
            )
            future = self._outstanding.pop(index)
            if not ok:
                self.launched_at_failure = len(self.launched)
            future.set_result(Outcome(index, ok))
            return {future}, set()

        done = set(self._outstanding.values())
        for future in done:
            future.set_result(Outcome(self._index[future], ok=True))
        self._outstanding.clear()
        return done, set()


@pytest.fixture
def pool(monkeypatch):  # noqa: ANN001, ANN201
    """Return a factory that installs a ScriptedPool as the scheduler's wait."""

    def make(script: list[tuple[int, bool]] | None = None) -> ScriptedPool:
        scripted = ScriptedPool(script)
        monkeypatch.setattr(slot_executor, "wait", scripted.wait)
        return scripted

    return make


def test_serial_lowest_runs_plan_order(pool) -> None:  # noqa: ANN001
    """With one slot and the lowest policy, dispatch is the plan order."""
    rng = random.Random(42)
    for _ in range(50):
        count = rng.randint(1, 12)
        prerequisites = [set() for _ in range(count)]
        for index in range(count):
            for earlier in range(index):
                if rng.random() < 0.25:
                    prerequisites[index].add(earlier)

        scripted = pool()
        outcomes = Scheduler(prerequisites, slots=1).run(scripted.launch)

        assert scripted.launched == list(range(count))
        assert all(outcome is not None and outcome.ok for outcome in outcomes)


def test_slots_bound(pool) -> None:  # noqa: ANN001
    """Never more than ``slots`` actions run at once."""
    scripted = pool()
    outcomes = Scheduler([set() for _ in range(10)], slots=3).run(scripted.launch)

    assert scripted.max_outstanding == 3
    assert all(outcome is not None and outcome.ok for outcome in outcomes)


def test_every_action_runs_once_without_failure(pool) -> None:  # noqa: ANN001
    """Every action is dispatched exactly once when nothing fails."""
    scripted = pool()
    outcomes = Scheduler([set() for _ in range(8)], slots=3).run(scripted.launch)

    assert sorted(scripted.launched) == list(range(8))
    assert len(outcomes) == 8
    assert all(outcome is not None and outcome.ok for outcome in outcomes)


def test_drain_after_failure(pool) -> None:  # noqa: ANN001
    """After a failure, only lower-indexed ready actions are still dispatched."""
    prerequisites = [set() for _ in range(6)]
    prerequisites[3] = {2}  # action 3 can only run after 2 completes
    scripted = pool([(0, True), (1, True), (4, False), (2, True), (3, True), (5, True)])

    outcomes = Scheduler(prerequisites, slots=3).run(scripted.launch)

    assert scripted.launched_at_failure is not None
    # Action 5 was already in flight when 4 failed; action 3 was launched after
    # the failure because it has a lower index and became ready in the drain.
    assert scripted.launched[: scripted.launched_at_failure] == [0, 1, 2, 4, 5]
    assert scripted.launched[scripted.launched_at_failure :] == [3]
    assert outcomes[4] is not None and not outcomes[4].ok
    assert outcomes[3] is not None and outcomes[3].ok
    assert outcomes[5] is not None and outcomes[5].ok


def test_failure_reported_is_lowest(pool) -> None:  # noqa: ANN001
    """The reported failure is the lowest failing index, not the first one."""
    scripted = pool([(5, False), (2, False)])

    outcomes = Scheduler([set() for _ in range(6)], slots=6).run(scripted.launch)

    failed = [i for i, outcome in enumerate(outcomes) if outcome and not outcome.ok]
    assert failed == [2, 5]
    assert min(failed) == 2


def test_scheduler_any_policy(pool) -> None:  # noqa: ANN001
    """The "any" policy explores another schedule but runs every action once."""
    scripted = pool()
    outcomes = Scheduler([set() for _ in range(8)], slots=2, policy="any").run(
        scripted.launch
    )

    assert sorted(scripted.launched) == list(range(8))
    assert scripted.launched[:2] == [7, 6]
    assert all(outcome is not None and outcome.ok for outcome in outcomes)


def _run_overlay_simulation(
    prerequisites: list[frozenset[int]],
    overlay: set[int],
    slots: int,
    monkeypatch,  # noqa: ANN001
    completions: list[int] | None = None,
) -> tuple[list[tuple[list[int], int]], int]:
    """Run the scheduler and report overlay actions that ran at the same time.

    :return: The clashes as ``(running overlay actions, launched action)`` and
        the maximum number of actions running at once.
    """
    running: dict[int, Future[Outcome]] = {}
    queue = list(completions or [])
    clashes: list[tuple[list[int], int]] = []
    peak = 0

    def launch(index: int) -> Future[Outcome]:
        nonlocal peak
        busy = sorted(overlay & running.keys())
        if index in overlay and busy:
            clashes.append((busy, index))
        future: Future[Outcome] = Future()
        running[index] = future
        peak = max(peak, len(running))
        return future

    def fake_wait(futures, return_when=None):  # noqa: ANN001, ANN201
        index = None
        while queue:
            candidate = queue.pop(0)
            if candidate in running:
                index = candidate
                break
        if index is None:
            index = next(iter(running))
        future = running.pop(index)
        future.set_result(Outcome(index, ok=True))
        return {future}, set()

    monkeypatch.setattr(slot_executor, "wait", fake_wait)
    Scheduler(prerequisites, slots=slots).run(launch)
    return clashes, peak


def test_overlay_actions_are_serialized(monkeypatch) -> None:  # noqa: ANN001
    """Overlay-touching actions never run together when prerequisites are kept."""
    footprints = [
        Footprint(reads=frozenset({"stage"}), writes=frozenset({"install:a"})),
        Footprint(reads=frozenset({"stage"}), writes=frozenset({"overlay"})),
        Footprint(reads=frozenset({"overlay"}), writes=frozenset({"install:b"})),
        Footprint(reads=frozenset({"overlay"}), writes=frozenset({"overlay"})),
        Footprint(reads=frozenset({"install:a"}), writes=frozenset({"stage"})),
        Footprint(reads=frozenset({"overlay"}), writes=frozenset({"overlay"})),
    ]
    tracker = PrerequisiteTracker()
    prerequisites = [tracker.add(fp) for fp in footprints]
    overlay = {
        index
        for index, fp in enumerate(footprints)
        if "overlay" in (fp.reads | fp.writes)
    }

    # Complete the first writer and its reader while the first overlay action
    # is still running; a second overlay action would then be dispatchable.
    clashes, peak = _run_overlay_simulation(
        prerequisites, overlay, 2, monkeypatch, completions=[0, 2]
    )

    assert clashes == []
    assert peak == 2  # non-overlay actions really did run together


def test_overlay_serialization_negative_control(monkeypatch) -> None:  # noqa: ANN001
    """Without the overlay edges, overlay actions do overlap: the check can fail."""
    clashes, _ = _run_overlay_simulation(
        [frozenset() for _ in range(6)], {1, 3, 5}, 2, monkeypatch, completions=[0, 2]
    )

    assert clashes


def test_overlay_action_uses_parent_context(tmp_path: Path) -> None:
    """Overlay steps are accepted but execute serially in the parent."""
    action = SimpleNamespace(
        part_name="a",
        step=SimpleNamespace(name="OVERLAY"),
        action_type=SimpleNamespace(name="RUN"),
        project_vars=None,
    )
    executed = []

    class Executor:
        def execute(self, value):
            executed.append(value)

    context = SimpleNamespace(_executor=Executor())
    plan_context = PlanContext(
        part_names=("a",), dependencies={"a": frozenset()}
    )
    result = SlotExecutor(
        context,
        _plan([action], [frozenset()], plan_context),
        slots=2,
        log_dir=tmp_path,
    ).run()

    assert executed == [action]
    assert result.max_concurrent == 1
    assert result.outcomes[0] is not None and result.outcomes[0].ok


def test_overlay_action_uses_parent_context_from_derived_footprint(tmp_path: Path) -> None:
    """A derived overlay footprint gets the same parent-context fallback."""
    action = SimpleNamespace(
        part_name="a",
        step=SimpleNamespace(name="BUILD"),
        action_type=SimpleNamespace(name="RUN"),
        project_vars=None,
    )
    executed = []

    class Executor:
        def execute(self, value):
            executed.append(value)

    context = SimpleNamespace(_executor=Executor())
    plan_context = PlanContext(
        part_names=("a",), dependencies={"a": frozenset()}, viewers=frozenset({"a"})
    )
    result = SlotExecutor(
        context,
        _plan([action], [frozenset()], plan_context),
        slots=2,
        log_dir=tmp_path,
    ).run()

    assert executed == [action]
    assert result.max_concurrent == 1


def test_serial_overlay_stops_after_failure(tmp_path: Path) -> None:
    """The parent fallback keeps serial failure-prefix semantics."""
    actions = [
        SimpleNamespace(
            part_name="a",
            step=SimpleNamespace(name="OVERLAY"),
            action_type=SimpleNamespace(name="RUN"),
            project_vars=None,
        ),
        SimpleNamespace(
            part_name="a",
            step=SimpleNamespace(name="BUILD"),
            action_type=SimpleNamespace(name="RUN"),
            project_vars=None,
        ),
    ]
    executed = []

    class Executor:
        def execute(self, value):
            executed.append(value)
            if value is actions[0]:
                raise RuntimeError("mount failed")

    context = SimpleNamespace(_executor=Executor())
    plan_context = PlanContext(
        part_names=("a",), dependencies={"a": frozenset()}, viewers=frozenset({"a"})
    )
    result = SlotExecutor(
        context,
        _plan(actions, [frozenset(), frozenset()], plan_context),
        slots=2,
        log_dir=tmp_path,
    ).run()

    assert executed == [actions[0]]
    assert result.failure_index == 0
    assert result.outcomes[1] is None


def test_serial_overlay_validates_prerequisites(tmp_path: Path) -> None:
    """The overlay fallback applies the same DAG validation as the pool path."""
    action = SimpleNamespace(
        part_name="a",
        step=SimpleNamespace(name="OVERLAY"),
        action_type=SimpleNamespace(name="RUN"),
        project_vars=None,
    )
    context = SimpleNamespace(_executor=SimpleNamespace(execute=lambda _action: None))

    with pytest.raises(ValueError, match="forward prerequisite"):
        SlotExecutor(
            context,
            _plan(
                [action, action],
                [{1}, set()],
                PlanContext(
                    part_names=("a",), dependencies={"a": frozenset()}
                ),
            ),
            slots=2,
            log_dir=tmp_path,
        ).run()


def test_forward_prerequisite_rejected() -> None:
    """A prerequisite must point backwards."""
    with pytest.raises(ValueError, match="forward prerequisite"):
        Scheduler([{1}, set()], slots=2)


def test_unknown_policy_rejected() -> None:
    """Only the two modelled policies exist."""
    with pytest.raises(ValueError, match="unknown policy"):
        Scheduler([set()], slots=1, policy="random")


def _outcome(
    tmp_path: Path,
    index: int,
    *,
    ok: bool = True,
    out: str = "",
    err: str = "",
) -> Outcome:
    out_path = tmp_path / f"{index}.out"
    err_path = tmp_path / f"{index}.err"
    out_path.write_text(out)
    err_path.write_text(err)
    return Outcome(index, ok, out_path=out_path, err_path=err_path)


def test_emitter_orders_output(tmp_path: Path) -> None:
    """Output is written in plan order however completions arrive."""
    written: list[tuple[int, str, str]] = []
    emitter = OrderedEmitter(4, lambda i, out, err: written.append((i, out, err)))
    for index in (2, 0, 1, 3):
        emitter.add(_outcome(tmp_path, index, out=f"o{index}", err=f"e{index}"))

    emitter.close()

    assert written == [(i, f"o{i}", f"e{i}") for i in range(4)]


def test_emitter_stops_at_failure(tmp_path: Path) -> None:
    """Nothing after the lowest failing index is written."""
    written: list[int] = []
    emitter = OrderedEmitter(5, lambda i, out, err: written.append(i))
    emitter.add(_outcome(tmp_path, 2, ok=False))
    emitter.add(_outcome(tmp_path, 4))
    emitter.add(_outcome(tmp_path, 0))
    emitter.add(_outcome(tmp_path, 1))
    emitter.add(_outcome(tmp_path, 3))

    emitter.close()

    assert written == [0, 1, 2]


def test_emitter_close_requires_the_prefix(tmp_path: Path) -> None:
    """Closing with a missing earlier action is a bug, not silently ignored."""
    emitter = OrderedEmitter(2, lambda i, out, err: None)
    emitter.add(_outcome(tmp_path, 1))
    with pytest.raises(AssertionError, match="never emitted"):
        emitter.close()
