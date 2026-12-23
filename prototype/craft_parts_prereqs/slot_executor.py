"""Slot executor prototype: the dispatch scheduler, ordered output, and pool.

This is the Python counterpart of the executor in
``starcraft-notes/lifecycle/model/SlotCore.tla``: a plan is a list of actions
with a prerequisite set per action, and up to ``slots`` actions run at once.
The scheduler never decides *what* an action does; it only decides which one
may start next.

Slots are operating-system processes, forked from the parent so that they
inherit the craft-parts execution context.  Only the action index crosses the
process boundary on the way in, and only the :class:`Outcome` on the way out.
The shared data is the project work tree on disk, as in the serial executor.
See ``starcraft-notes/lifecycle/parallelization.md`` §8.5.1 for the contract.
"""

from __future__ import annotations

import multiprocessing
import os
import sys
import traceback
from collections.abc import Callable, Collection, Sequence
from concurrent.futures import FIRST_COMPLETED, Future, ProcessPoolExecutor, wait
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .footprints import PlanContext, Tier, action_footprint

__all__ = ["OrderedEmitter", "Outcome", "RunResult", "Scheduler", "SlotExecutor"]


@dataclass(frozen=True)
class Outcome:
    """The result of one action.

    :param index: The 0-based plan index of the action.
    :param ok: Whether the action completed successfully.
    :param error_type: The exception class name on failure.
    :param error_message: The exception message on failure.
    :param out_path: File holding the action's captured standard output.
    :param err_path: File holding the action's captured standard error.
    """

    index: int
    ok: bool
    error_type: str | None = None
    error_message: str | None = None
    out_path: Path | None = None
    err_path: Path | None = None


class Scheduler:
    """Dispatch plan actions against a prerequisite DAG.

    An action may start when every prerequisite has completed and a slot is
    free.  After the first failure, actions with an index greater than the
    lowest failing index are no longer dispatched; actions already running
    are allowed to finish, and lower-indexed ready actions keep running.
    That is the drain policy checked as ``SameFailure`` in ``SlotCore.tla``.

    :param prerequisites: For each action, the 0-based indices of the actions
        that must complete before it starts.  Every index must be smaller than
        the action's own index.
    :param slots: The number of actions that may run at once, at least 1.
    :param policy: ``"lowest"`` dispatches the lowest ready index (with one
        slot this reproduces the plan order); ``"any"`` dispatches the highest
        ready index, as a deterministic way to explore another schedule.
    """

    def __init__(
        self,
        prerequisites: Sequence[Collection[int]],
        slots: int,
        policy: str = "lowest",
    ) -> None:
        if slots < 1:
            raise ValueError("slots must be at least 1")
        if policy not in {"lowest", "any"}:
            raise ValueError(f"unknown policy {policy!r}")
        for index, prereq in enumerate(prerequisites):
            forward = sorted(j for j in prereq if j >= index)
            if forward:
                raise ValueError(
                    f"forward prerequisite for action {index}: {forward}"
                )
        self._prerequisites = [frozenset(p) for p in prerequisites]
        self._slots = slots
        self._policy = policy

    @property
    def count(self) -> int:
        """The number of actions in the plan."""
        return len(self._prerequisites)

    def run(
        self,
        launch: Callable[[int], Future[Outcome]],
        on_done: Callable[[Outcome], None] | None = None,
    ) -> list[Outcome | None]:
        """Run the plan.

        :param launch: Start an action and return its future.  Called only for
            actions whose prerequisites have completed and while a slot is free.
        :param on_done: Called as each action completes, in completion order.
        :return: The outcome of each action by plan index.  Entries stay
            ``None`` only for actions that were never dispatched because of a
            failure.
        """
        prerequisites = self._prerequisites
        n = len(prerequisites)
        pending = set(range(n))
        running: dict[Future[Outcome], int] = {}
        done: set[int] = set()
        limit = n
        outcomes: list[Outcome | None] = [None] * n

        while pending or running:
            ready = sorted(
                i for i in pending if i < limit and prerequisites[i] <= done
            )
            while ready and len(running) < self._slots:
                index = ready.pop(0) if self._policy == "lowest" else ready.pop()
                pending.remove(index)
                running[launch(index)] = index

            if not running:
                # Everything left is blocked by the failure limit or by a
                # failed prerequisite.
                break

            finished, _ = wait(list(running), return_when=FIRST_COMPLETED)
            for future in finished:
                index = running.pop(future)
                try:
                    outcome = future.result()
                except BaseException as exc:  # noqa: BLE001 - reported, not raised
                    # A worker crash (for example a broken pool) fails the action.
                    outcome = Outcome(
                        index,
                        ok=False,
                        error_type=type(exc).__name__,
                        error_message=str(exc),
                    )
                outcomes[index] = outcome
                if outcome.ok:
                    done.add(index)
                else:
                    limit = min(limit, index)
                if on_done is not None:
                    on_done(outcome)

        return outcomes


class OrderedEmitter:
    """Release per-action output in plan order.

    Workers write their output to files, and completions arrive out of order.
    This class holds each outcome until every earlier action has been released.
    After a failure at index ``f`` only actions ``0..f`` are released: the serial
    run never shows the output of actions after its first failure.

    :param count: The number of actions in the plan.
    :param write: Called as ``write(index, out_text, err_text)`` in plan order.
    """

    def __init__(self, count: int, write: Callable[[int, str, str], None]) -> None:
        self._count = count
        self._write = write
        self._stop_after = count - 1
        self._ready: dict[int, Outcome] = {}
        self._next = 0

    @property
    def emitted(self) -> int:
        """How many actions have been released."""
        return self._next

    def add(self, outcome: Outcome) -> None:
        """Buffer one completed action and release what can be released."""
        if not outcome.ok:
            self._stop_after = min(self._stop_after, outcome.index)
        self._ready[outcome.index] = outcome
        self._flush()

    def _flush(self) -> None:
        while self._next <= self._stop_after and self._next in self._ready:
            outcome = self._ready.pop(self._next)
            out_text = _read(outcome.out_path)
            err_text = _read(outcome.err_path)
            self._write(self._next, out_text, err_text)
            self._next += 1

    def close(self) -> None:
        """Finish; every action that should be released must have been.

        :raises AssertionError: If a runnable action's output is missing, which
            would mean the scheduler broke the drain policy.
        """
        self._flush()
        if self._next <= self._stop_after:
            raise AssertionError(
                f"output for action {self._next} was never emitted "
                f"(stop_after={self._stop_after}, count={self._count})"
            )


def _read(path: Path | None) -> str:
    if path is None:
        return ""
    return path.read_text(errors="replace")


# --------------------------------------------------------------------------
# Worker processes
# --------------------------------------------------------------------------

# Inherited by the forked workers.  They are set before the pool is created, so
# nothing here is pickled: the executor, the actions and the log directory stay
# in the worker's copied memory.
_WORKER_EXECUTOR: Any = None
_WORKER_ACTIONS: list[Any] | None = None
_WORKER_LOG_DIR: Path | None = None


@contextmanager
def _capture_fds(out_path: Path, err_path: Path):  # noqa: ANN202
    """Redirect the OS file descriptors 1 and 2 to files.

    Redirecting the descriptors, not just ``sys.stdout``, captures the output
    of subprocesses (scriptlets, plugins) as well.
    """
    sys.stdout.flush()
    sys.stderr.flush()
    saved_out, saved_err = os.dup(1), os.dup(2)
    try:
        with open(out_path, "wb") as out, open(err_path, "wb") as err:
            os.dup2(out.fileno(), 1)
            os.dup2(err.fileno(), 2)
            try:
                yield
            finally:
                sys.stdout.flush()
                sys.stderr.flush()
    finally:
        os.dup2(saved_out, 1)
        os.dup2(saved_err, 2)
        os.close(saved_out)
        os.close(saved_err)


def _worker_run(index: int) -> Outcome:
    """Execute one action in a worker process.

    This is the only thing pickled to a worker (with the index), so it must stay
    a module-level function.
    """
    assert _WORKER_EXECUTOR is not None
    assert _WORKER_ACTIONS is not None
    assert _WORKER_LOG_DIR is not None
    out_path = _WORKER_LOG_DIR / f"{index:04d}.out"
    err_path = _WORKER_LOG_DIR / f"{index:04d}.err"
    try:
        with _capture_fds(out_path, err_path):
            _WORKER_EXECUTOR.execute(_WORKER_ACTIONS[index])
    except BaseException as exc:  # noqa: BLE001 - reported to the controller
        (_WORKER_LOG_DIR / f"{index:04d}.traceback").write_text(
            traceback.format_exc()
        )
        return Outcome(
            index,
            ok=False,
            error_type=type(exc).__name__,
            error_message=str(exc),
            out_path=out_path,
            err_path=err_path,
        )
    return Outcome(index, ok=True, out_path=out_path, err_path=err_path)


@dataclass
class RunResult:
    """The result of a :class:`SlotExecutor` run.

    :param outcomes: The outcome of each action by plan index, or ``None`` for
        actions never dispatched because of a failure.
    :param events: ``("start", index)`` and ``("finish", index)`` in order.
    """

    outcomes: list[Outcome | None]
    events: list[tuple[str, int]]

    @property
    def failure_index(self) -> int | None:
        """The lowest failing plan index, or ``None``."""
        failed = sorted(
            o.index for o in self.outcomes if o is not None and not o.ok
        )
        return failed[0] if failed else None

    @property
    def max_concurrent(self) -> int:
        """The largest number of actions that ran at the same time."""
        current = peak = 0
        for kind, _ in self.events:
            current += 1 if kind == "start" else -1
            peak = max(peak, current)
        return peak


class SlotExecutor:
    """Execute a saved plan through a process pool.

    :param execution_context: The object returned by
        ``LifecycleManager.action_executor()``, already entered so that the
        prologue has run.
    :param actions: The plan, in order.  Execute the same list in every run.
    :param prerequisites: ``prerequisites[i]`` is the set of 0-based indices
        that must complete before action ``i`` starts.
    :param slots: The number of worker processes.
    :param policy: ``"lowest"`` or ``"any"``, as in :class:`Scheduler`.
    :param log_dir: Directory for the per-action captured output.
    :param plan_context: Static project facts used to derive action footprints.
    :param tier: The footprint tier selected for this executor.
    :param emit: Called as ``emit(index, out_text, err_text)`` in plan order;
        defaults to writing to this process's standard streams.
    """

    def __init__(  # noqa: PLR0913
        self,
        execution_context,  # noqa: ANN001
        actions: Sequence[Any],
        prerequisites: Sequence[Collection[int]],
        *,
        slots: int,
        log_dir: Path,
        policy: str = "lowest",
        plan_context: PlanContext,
        tier: Tier = Tier.COARSE,
        emit: Callable[[int, str, str], None] | None = None,
    ) -> None:
        if len(actions) != len(prerequisites):
            raise ValueError("actions and prerequisites must have the same length")
        footprints = [action_footprint(action, plan_context, tier) for action in actions]
        overlay_actions = any(action.step.name == "OVERLAY" for action in actions)
        if any("overlay" in (fp.reads | fp.writes) for fp in footprints):
            overlay_actions = True
        self._context = execution_context
        self._actions = list(actions)
        self._prerequisites = list(prerequisites)
        self._slots = slots
        self._policy = policy
        self._log_dir = Path(log_dir)
        self._emit = emit or _default_emit
        self._serial_overlay = overlay_actions

    def run(self) -> RunResult:
        """Execute the plan and return the result.

        The caller owns the ``action_executor()`` context, so the prologue has
        already run in this process and the workers inherit it.
        """
        self._log_dir.mkdir(parents=True, exist_ok=True)
        scheduler = Scheduler(self._prerequisites, self._slots, self._policy)
        if self._serial_overlay:
            return self._run_serial_overlay()

        global _WORKER_EXECUTOR, _WORKER_ACTIONS, _WORKER_LOG_DIR  # noqa: PLW0603
        _WORKER_EXECUTOR = self._context._executor  # noqa: SLF001
        _WORKER_ACTIONS = self._actions
        _WORKER_LOG_DIR = self._log_dir

        events: list[tuple[str, int]] = []
        emitter = OrderedEmitter(len(self._actions), self._emit)

        def launch(index: int) -> Future[Outcome]:
            events.append(("start", index))
            return pool.submit(_worker_run, index)

        def on_done(outcome: Outcome) -> None:
            events.append(("finish", outcome.index))
            emitter.add(outcome)

        # fork: the workers must inherit the executor.  Python 3.14 defaults to
        # forkserver, which would not.
        context = multiprocessing.get_context("fork")
        with ProcessPoolExecutor(
            max_workers=self._slots, mp_context=context
        ) as pool:
            outcomes = scheduler.run(launch, on_done)

        emitter.close()
        return RunResult(outcomes, events)

    def _run_serial_overlay(self) -> RunResult:
        """Run an overlay-touching plan in its owning execution context.

        Overlay mounts and layer state are process-local.  Keeping the complete
        plan in the parent is conservative, but preserves the serial overlay
        semantics until the executor can provide an explicit mount protocol.
        """
        outcomes: list[Outcome | None] = [None] * len(self._actions)
        events: list[tuple[str, int]] = []
        emitter = OrderedEmitter(len(self._actions), self._emit)
        for index, action in enumerate(self._actions):
            events.append(("start", index))
            out_path = self._log_dir / f"{index:04d}.out"
            err_path = self._log_dir / f"{index:04d}.err"
            try:
                with _capture_fds(out_path, err_path):
                    self._context._executor.execute(action)  # noqa: SLF001
            except BaseException as exc:  # noqa: BLE001 - reported like workers
                (self._log_dir / f"{index:04d}.traceback").write_text(
                    traceback.format_exc()
                )
                outcome = Outcome(
                    index,
                    ok=False,
                    error_type=type(exc).__name__,
                    error_message=str(exc),
                    out_path=out_path,
                    err_path=err_path,
                )
            else:
                outcome = Outcome(index, ok=True, out_path=out_path, err_path=err_path)
            outcomes[index] = outcome
            events.append(("finish", index))
            emitter.add(outcome)
            if not outcome.ok:
                break
        emitter.close()
        return RunResult(outcomes, events)


def _default_emit(index: int, out_text: str, err_text: str) -> None:
    if out_text:
        sys.stdout.write(out_text)
        sys.stdout.flush()
    if err_text:
        sys.stderr.write(err_text)
        sys.stderr.flush()
