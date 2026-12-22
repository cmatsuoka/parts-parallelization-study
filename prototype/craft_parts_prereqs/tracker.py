"""Incremental computation of action prerequisites."""

from __future__ import annotations

from collections import defaultdict

from .footprints import Footprint


class PrerequisiteTracker:
    """Compute prerequisites one action at a time, in plan order.

    For each resource, the tracker keeps the last action that wrote it and the
    actions that read it since.  A new action depends on:

    - the last writer of every resource it reads or writes (read-after-write,
      write-after-write), and
    - the readers since the last write of every resource it writes
      (write-after-read).

    Every prerequisite is an earlier action, so the prerequisite graph is
    acyclic and the plan order is one of its linear extensions.  Every earlier
    conflicting action is a prerequisite or an ancestor of one.  Indices are
    0-based plan positions.
    """

    def __init__(self) -> None:
        self._last_writer: dict[str, int] = {}
        self._readers: dict[str, set[int]] = defaultdict(set)
        self._prerequisites: list[frozenset[int]] = []

    def add(self, fp: Footprint, extra: frozenset[int] = frozenset()) -> frozenset[int]:
        """Record the next action and return its prerequisites.

        :param fp: The action's footprint.
        :param extra: Further prerequisites, e.g. edges the sequencer knows.
        """
        index = len(self._prerequisites)
        pre: set[int] = set(extra)
        for res in fp.reads | fp.writes:
            writer = self._last_writer.get(res)
            if writer is not None:
                pre.add(writer)
        for res in fp.writes:
            pre |= self._readers[res]
        for res in fp.writes:
            self._last_writer[res] = index
            self._readers[res] = set()
        for res in fp.reads - fp.writes:
            self._readers[res].add(index)

        if any(p >= index for p in pre):
            raise ValueError(f"forward prerequisite for action {index}")
        result = frozenset(pre)
        self._prerequisites.append(result)
        return result

    @property
    def prerequisites(self) -> list[frozenset[int]]:
        """The prerequisites of every action added so far."""
        return list(self._prerequisites)
