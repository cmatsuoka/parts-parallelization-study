"""Prototype: record the prerequisites of craft-parts lifecycle actions.

See starcraft-notes/lifecycle/parallelization.md §8 for the design and the
correctness argument, and starcraft-notes/lifecycle/model/ for the TLA+ model
these prerequisites are checked against.
"""

from __future__ import annotations

from .footprints import Footprint, PlanContext, Tier, action_footprint, footprint, resources
from .plan import ExecutablePlan
from .tracker import PrerequisiteTracker

__all__ = [
    "Footprint",
    "ExecutablePlan",
    "PlanContext",
    "PrerequisiteTracker",
    "Tier",
    "action_footprint",
    "attach",
    "footprint",
    "resources",
]


def attach(lifecycle_manager, tier: Tier = Tier.COARSE):  # noqa: ANN001, ANN201
    """Replace a LifecycleManager's sequencer with a PrerequisiteSequencer.

    The new sequencer is built with the same arguments the LifecycleManager
    used, so it plans identically.  Returns the new sequencer; its
    ``prerequisites`` describe the last plan made through the manager.
    """
    from .sequencer import PrerequisiteSequencer  # noqa: PLC0415

    old = lifecycle_manager._sequencer  # noqa: SLF001
    new = PrerequisiteSequencer(
        tier=tier,
        part_list=lifecycle_manager._part_list,  # noqa: SLF001
        project_info=lifecycle_manager.project_info,
        ignore_outdated=old._sm._ignore_outdated,  # noqa: SLF001
        base_layer_hash=old._layer_state._base_layer_hash,  # noqa: SLF001
    )
    lifecycle_manager._sequencer = new  # noqa: SLF001
    return new
