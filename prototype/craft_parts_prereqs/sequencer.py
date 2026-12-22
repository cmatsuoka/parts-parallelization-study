"""A sequencer that records the prerequisites of every planned action.

This is a prototype of the change proposed for ``craft_parts.Sequencer`` in
starcraft-notes/lifecycle/parallelization.md §8.4.  It subclasses the real
sequencer and hooks ``_add_action``, the single point every planned action
passes through, so the planning decisions and the plan itself are unchanged.
"""

from __future__ import annotations

from collections.abc import Sequence

from craft_parts import steps
from craft_parts.actions import Action, ActionProperties, ActionType
from craft_parts.infos import ProjectVarInfo
from craft_parts.parts import Part
from craft_parts.sequencer import Sequencer
from craft_parts.steps import Step

from .footprints import Footprint, PlanContext, Tier, footprint
from .tracker import PrerequisiteTracker


def restores_project_vars(project_vars: ProjectVarInfo | None, part_name: str) -> bool:
    """Whether a SKIP action changes the project variables when executed.

    The executor calls ``update_from`` for every skipped action
    (``executor.py:248-255``), but it only copies variables that are marked
    updated and owned by the action's part (``infos.py:353-378``).
    """
    if project_vars is None:
        return False
    for value in project_vars.root.values():
        if isinstance(value, ProjectVarInfo):
            if restores_project_vars(value, part_name):
                return True
        elif value.updated and value.part_name == part_name:
            return True
    return False


class PrerequisiteSequencer(Sequencer):
    """A ``Sequencer`` that also records each action's prerequisites.

    :param tier: The footprint tier.  ``Tier.COARSE`` describes craft-parts as
        implemented; the other tiers are only valid for an executor that
        implements them.
    """

    def __init__(self, *, tier: Tier = Tier.COARSE, **kwargs) -> None:  # noqa: ANN003
        super().__init__(**kwargs)
        self._tier = tier
        self._context = PlanContext.from_parts(
            self._part_list,
            viewers=self._overlay_viewers,
            project_vars=self._project_info.project_vars,
        )
        self._reset_prerequisites()

    def _reset_prerequisites(self) -> None:
        self._tracker = PrerequisiteTracker()
        self._footprints: list[Footprint] = []
        self._sequencer_edges: list[frozenset[int]] = []
        # Last plan index of each (part, step), for the sequencer's own edges.
        self._last_index: dict[tuple[str, Step], int] = {}

    def plan(
        self,
        target_step: Step,
        part_names: Sequence[str] | None = None,
        *,
        rerun: bool = False,
    ) -> list[Action]:
        """Plan as the base sequencer does, recording prerequisites."""
        self._reset_prerequisites()
        return super().plan(target_step, part_names, rerun=rerun)

    @property
    def context(self) -> PlanContext:
        """The part facts the footprints are computed from."""
        return self._context

    @property
    def prerequisites(self) -> list[frozenset[int]]:
        """The 0-based prerequisites of each action of the last plan."""
        return self._tracker.prerequisites

    @property
    def footprints(self) -> list[Footprint]:
        """The footprint of each action of the last plan."""
        return list(self._footprints)

    @property
    def sequencer_edges(self) -> list[frozenset[int]]:
        """The prerequisites the sequencer knows without footprints."""
        return list(self._sequencer_edges)

    def _known_edges(self, part: Part, step: Step) -> frozenset[int]:
        """Step-lattice and `after` edges, from the latest occurrences."""
        edges: set[int] = set()
        for earlier in step.previous_steps():
            index = self._last_index.get((part.name, earlier))
            if index is not None:
                edges.add(index)
        for dep in self._part_list:
            if dep.name not in part.dependencies:
                continue
            dep_step = steps.dependency_prerequisite_step(
                step, part=part, dependency=dep
            )
            if dep_step is None:
                continue
            index = self._last_index.get((dep.name, dep_step))
            if index is not None:
                edges.add(index)
        return frozenset(edges)

    def _add_action(
        self,
        part: Part,
        step: Step,
        *,
        action_type: ActionType = ActionType.RUN,
        reason: str | None = None,
        project_vars: ProjectVarInfo | None = None,
        properties: ActionProperties | None = None,
    ) -> None:
        super()._add_action(
            part,
            step,
            action_type=action_type,
            reason=reason,
            project_vars=project_vars,
            properties=properties,
        )
        action = self._actions[-1]
        fp = footprint(
            part.name,
            step.name,
            action_type.name,
            self._context,
            self._tier,
            has_project_vars=restores_project_vars(action.project_vars, part.name),
        )
        known = self._known_edges(part, step)
        self._footprints.append(fp)
        self._sequencer_edges.append(known)
        self._tracker.add(fp, extra=known)
        self._last_index[(part.name, step)] = len(self._actions) - 1
