"""Read/write footprints of lifecycle actions.

A footprint is the set of resources an action reads and the set it writes.
Two actions conflict if one writes a resource the other reads or writes.  The
prerequisites of an action are the earlier actions it conflicts with, so the
footprints must over-approximate what the action really touches (assumption
A1 in starcraft-notes/lifecycle/parallelization.md §8.5).

The footprints come in tiers.  ``COARSE`` describes craft-parts as it is.  The
other tiers describe opt-in execution modes that change what an action may
see, and are only valid if the executor implements them (§8.9).
"""

from __future__ import annotations

import enum
from collections.abc import Iterable, Mapping
from dataclasses import dataclass, field

PROJECT_VARS = "project-vars"
OVERLAY = "overlay"
STAGE = "stage"
PRIME = "prime"

# The scriptlet that runs in place of each step's built-in handler.  A
# scriptlet may call `craftctl get`, so it reads the project variables.
_SCRIPTLET_KEYS = {
    "PULL": ("override_pull",),
    "OVERLAY": ("override_overlay", "overlay_script"),
    "BUILD": ("override_build",),
    "STAGE": ("override_stage",),
    "PRIME": ("override_prime",),
}


class Tier(enum.Enum):
    """How finely the shared trees are split into resources."""

    COARSE = "coarse"
    """craft-parts as implemented: one shared stage tree and one prime tree."""

    STRICT_DEPS = "strict-deps"
    """Per-part stage trees.  A build sees only the stage trees of the parts it
    depends on (transitively), and the collision check compares a part with
    the parts already staged rather than with every install dir."""

    PER_PART_PRIME = "per-part-prime"
    """STRICT_DEPS, plus per-part prime trees merged at the end."""


@dataclass(frozen=True)
class Footprint:
    """The resources an action reads and writes."""

    reads: frozenset[str]
    writes: frozenset[str]

    def conflicts_with(self, other: Footprint) -> bool:
        """Whether the two actions must keep their plan order."""
        return bool(
            self.writes & (other.reads | other.writes) or self.reads & other.writes
        )


@dataclass(frozen=True)
class PlanContext:
    """Facts about the parts that the footprints depend on."""

    part_names: tuple[str, ...]
    dependencies: Mapping[str, frozenset[str]]
    """Transitive `after` dependencies of each part."""
    has_overlay: frozenset[str] = frozenset()
    viewers: frozenset[str] = frozenset()
    """Parts with overlay visibility (parts.has_overlay_visibility)."""
    organizes_to_overlay: frozenset[str] = frozenset()
    project_var_parts: frozenset[str] = frozenset()
    """Parts that adopt (may set) a project variable."""
    scriptlets: Mapping[str, frozenset[str]] = field(default_factory=dict)
    """Steps for which each part has a user scriptlet."""

    @classmethod
    def from_parts(
        cls,
        part_list: Iterable,
        *,
        viewers: Iterable,
        project_vars=None,  # noqa: ANN001
    ) -> PlanContext:
        """Build the context from craft-parts `Part` objects."""
        from craft_parts import parts as cp_parts  # noqa: PLC0415

        part_list = list(part_list)
        deps = {
            p.name: frozenset(
                d.name
                for d in cp_parts.part_dependencies(
                    p, part_list=part_list, recursive=True
                )
            )
            for p in part_list
        }
        scriptlets = {
            p.name: frozenset(
                step
                for step, keys in _SCRIPTLET_KEYS.items()
                if any(getattr(p.spec, key, None) is not None for key in keys)
            )
            for p in part_list
        }
        return cls(
            part_names=tuple(p.name for p in part_list),
            dependencies=deps,
            has_overlay=frozenset(p.name for p in part_list if p.has_overlay),
            viewers=frozenset(p.name for p in viewers),
            organizes_to_overlay=frozenset(
                p.name for p in part_list if p.organizes_to_overlay
            ),
            project_var_parts=frozenset(_project_var_parts(project_vars)),
            scriptlets=scriptlets,
        )


def _project_var_parts(project_vars) -> set[str]:  # noqa: ANN001
    """Collect the part names that adopt a project variable."""
    if project_vars is None:
        return set()
    found: set[str] = set()
    for value in project_vars.root.values():
        if hasattr(value, "root"):
            found |= _project_var_parts(value)
        elif getattr(value, "part_name", None):
            found.add(value.part_name)
    return found


def src(part: str) -> str:
    return f"src:{part}"


def inst(part: str) -> str:
    return f"install:{part}"


def stage_of(part: str) -> str:
    return f"stage:{part}"


def prime_of(part: str) -> str:
    return f"prime:{part}"


def resources(ctx: PlanContext, tier: Tier = Tier.COARSE) -> frozenset[str]:
    """All resources a plan over these parts can touch."""
    res = {OVERLAY, PROJECT_VARS, STAGE, PRIME}
    for p in ctx.part_names:
        res |= {src(p), inst(p), stage_of(p), prime_of(p)}
    return frozenset(res)


def footprint(  # noqa: PLR0912
    part: str,
    step: str,
    action_type: str,
    ctx: PlanContext,
    tier: Tier = Tier.COARSE,
    *,
    has_project_vars: bool = False,
) -> Footprint:
    """Return the footprint of an action.

    :param part: The part name.
    :param step: The step name, e.g. ``"BUILD"``.
    :param action_type: The action type name, e.g. ``"RUN"`` or ``"SKIP"``.
    :param has_project_vars: Whether a SKIP action carries project variables
        to restore (``executor.py:248-255``).
    """
    reads: set[str] = set()
    writes: set[str] = set()

    if action_type == "SKIP":
        # A skipped action touches no tree; it may restore project variables.
        if has_project_vars:
            writes.add(PROJECT_VARS)
        return Footprint(frozenset(reads), frozenset(writes))

    viewer = part in ctx.viewers
    strict = tier in (Tier.STRICT_DEPS, Tier.PER_PART_PRIME)

    if step == "PULL":
        writes.add(src(part))
    elif step == "OVERLAY":  # RUN, RERUN, UPDATE and REAPPLY alike
        # The layer stack has one exclusive mount point, so even a read is a
        # write for ordering purposes.
        reads |= {src(part), OVERLAY}
        writes.add(OVERLAY)
    elif step == "BUILD":
        reads.add(src(part))
        if strict:
            reads |= {stage_of(d) for d in ctx.dependencies.get(part, ())}
        else:
            # The stage dir is on the build search paths (environment.py:102).
            reads.add(STAGE)
        writes.add(inst(part))
        if viewer or part in ctx.organizes_to_overlay:
            reads.add(OVERLAY)
            writes.add(OVERLAY)
    elif step == "STAGE":
        reads.add(inst(part))
        if strict:
            # Collision check against the parts already staged.
            reads |= {stage_of(p) for p in ctx.part_names}
            writes.add(stage_of(part))
        else:
            # The collision check reads every install dir
            # (executor.py:257-260, collisions.py:80-101).
            reads |= {inst(p) for p in ctx.part_names} | {STAGE}
            writes.add(STAGE)
        if part in ctx.has_overlay or part in ctx.organizes_to_overlay:
            reads.add(OVERLAY)
            writes.add(OVERLAY)
    elif step == "PRIME":
        if strict:
            reads |= {stage_of(p) for p in ctx.part_names}
        else:
            reads.add(STAGE)
        if tier == Tier.PER_PART_PRIME:
            writes.add(prime_of(part))
        else:
            reads.add(PRIME)
            writes.add(PRIME)
        if part in ctx.has_overlay or part in ctx.organizes_to_overlay:
            reads.add(OVERLAY)
            writes.add(OVERLAY)
    else:
        raise ValueError(f"unknown step {step!r}")

    # Every step computes its environment, and the PATH lists the bin dirs of
    # the part's install dir and of the stage dir that exist at that moment
    # (environment.py:101-111, os_utils.get_bin_paths(existing_only=True)).
    # Found by the footprint audit (verify/audit.py).
    reads.add(inst(part))
    if strict:
        reads |= {stage_of(d) for d in ctx.dependencies.get(part, ())}
    else:
        reads.add(STAGE)

    # RERUN first cleans this step and every later one (part_handler.py:
    # 293-295).  Cleaning STAGE and PRIME removes this part's files from the
    # shared trees, consulting every part's step state and the overlay
    # migration state to keep shared files (part_handler.py:1195-1225).
    # Found by the footprint audit.
    if action_type == "RERUN":
        order = ["PULL", "OVERLAY", "BUILD", "STAGE", "PRIME"]
        cleaned = set(order[order.index(step) :])
        reads.add(OVERLAY)
        if "STAGE" in cleaned:
            reads.add(inst(part))
            if strict:
                reads.add(stage_of(part))
                writes.add(stage_of(part))
            else:
                reads.add(STAGE)
                writes.add(STAGE)
        if tier == Tier.PER_PART_PRIME:
            writes.add(prime_of(part))
        else:
            reads.add(PRIME)
            writes.add(PRIME)

    # Every recorded step state includes the project variables, but only the
    # owning part's record is ever read back (infos.py:353-378).  Scriptlets
    # may `craftctl get` a variable; owning parts may set one.
    if part in ctx.project_var_parts:
        reads.add(PROJECT_VARS)
        writes.add(PROJECT_VARS)
    elif step in ctx.scriptlets.get(part, ()):
        reads.add(PROJECT_VARS)

    return Footprint(frozenset(reads), frozenset(writes))


def action_footprint(action, ctx: PlanContext, tier: Tier = Tier.COARSE) -> Footprint:  # noqa: ANN001
    """Derive an action's footprint from the action and plan context."""
    project_vars = getattr(action, "project_vars", None)
    return footprint(
        action.part_name,
        action.step.name,
        action.action_type.name,
        ctx,
        tier,
        has_project_vars=restores_project_vars(project_vars, action.part_name),
    )


def restores_project_vars(project_vars, part_name: str) -> bool:  # noqa: ANN001
    """Whether a skipped action restores variables owned by its part.

    The executor calls ``update_from`` for every skipped action
    (``executor.py:248-255``), but it only copies variables that are marked
    updated and owned by the action's part (``infos.py:353-378``).
    """
    if project_vars is None:
        return False
    for value in project_vars.root.values():
        if hasattr(value, "root"):
            if restores_project_vars(value, part_name):
                return True
        elif value.updated and value.part_name == part_name:
            return True
    return False
