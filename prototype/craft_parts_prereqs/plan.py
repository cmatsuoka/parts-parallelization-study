"""The saved metadata needed to execute one lifecycle plan."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any

from .footprints import Footprint, PlanContext, Tier


@dataclass(frozen=True)
class ExecutablePlan:
    """A plan and the metadata derived from the same planning pass."""

    actions: tuple[Any, ...]
    prerequisites: tuple[frozenset[int], ...]
    footprints: tuple[Footprint, ...]
    context: PlanContext
    tier: Tier

    def __post_init__(self) -> None:
        """Reject metadata lists that are not aligned with the actions."""
        size = len(self.actions)
        if len(self.prerequisites) != size or len(self.footprints) != size:
            raise ValueError("plan metadata must align with actions")
