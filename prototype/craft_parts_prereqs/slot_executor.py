"""Slot executor prototype: the dispatch scheduler and ordered output.

This is the Python counterpart of the executor in
``starcraft-notes/lifecycle/model/SlotCore.tla``: a plan is a list of actions
with a prerequisite set per action, and up to ``slots`` actions run at once.
The scheduler never decides *what* an action does; it only decides which one
may start next.

The process pool and the worker entry point are added in phase 2 of
``starcraft-notes/lifecycle/executor-plan.md``.  This module keeps the pure
parts importable without craft-parts.
"""

from __future__ import annotations

from collections.abc import Callable, Collection, Sequence
from concurrent.futures import FIRST_COMPLETED, Future, wait
from dataclasses import dataclass
from pathlib import Path

__all__ = ["OrderedEmitter", "Outcome", "Scheduler"]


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
