"""Tests of the prerequisite sequencer against the real craft-parts planner."""

import pytest
from craft_parts import LifecycleManager, Step
from craft_parts.features import Features
from craft_parts.sequencer import Sequencer
from craft_parts_prereqs import Tier, attach


@pytest.fixture(autouse=True)
def _plan_only(monkeypatch):
    """Planning needs neither apt nor root; the executor is never run."""
    import craft_parts.lifecycle_manager as lm  # noqa: PLC0415
    import craft_parts.packages  # noqa: PLC0415

    monkeypatch.setattr(
        craft_parts.packages.Repository, "configure", lambda *_a, **_k: None
    )
    monkeypatch.setattr(lm, "_ensure_overlay_supported", lambda: None)


@pytest.fixture
def overlay_feature():
    Features.reset()
    Features(enable_overlay=True)
    yield
    Features.reset()


def _lcm(tmp_path, parts, **kwargs):
    spec = {"parts": {n: {"plugin": "nil", **v} for n, v in parts.items()}}
    return LifecycleManager(
        spec,
        application_name="test",
        cache_dir=tmp_path / "cache",
        work_dir=tmp_path / "work",
        **kwargs,
    )


def _ancestors(prereqs):
    anc = []
    for pre in prereqs:
        a = set(pre)
        for j in pre:
            a |= anc[j]
        anc.append(a)
    return anc


def _check(seq, actions):
    prereqs = seq.prerequisites
    fps = seq.footprints
    assert len(prereqs) == len(actions) == len(fps)
    anc = _ancestors(prereqs)
    for i in range(len(actions)):
        assert all(j < i for j in prereqs[i]), "prerequisites must point backwards"
        assert seq.sequencer_edges[i] <= anc[i]
        for j in range(i):
            if fps[j].conflicts_with(fps[i]):
                assert j in anc[i], f"conflict {j} -> {i} not ordered"
    return anc


def _index(actions, part, step, kind="RUN"):
    return next(
        i
        for i, a in enumerate(actions)
        if (a.part_name, a.step.name, a.action_type.name) == (part, step, kind)
    )


PROJECTS = [
    {"a": {}, "b": {}},
    {"a": {}, "b": {"after": ["a"]}, "c": {}},
    {"a": {}, "b": {"after": ["a"]}, "c": {"after": ["b"]}},
    {"a": {"after": ["c", "d"]}, "b": {}, "c": {}, "d": {}},
]


@pytest.mark.parametrize("parts", PROJECTS)
def test_plan_is_unchanged(tmp_path, parts):
    lcm = _lcm(tmp_path, parts)
    reference = lcm.plan(Step.PRIME)
    seq = attach(lcm)
    assert isinstance(lcm._sequencer, Sequencer)
    actions = lcm.plan(Step.PRIME)
    # Dependency expansion iterates a set of identity-hashed parts, so only
    # the action multiset is stable between sequencer instances.
    assert sorted(map(repr, actions)) == sorted(map(repr, reference))
    _check(seq, actions)
    assert seq.executable_plan.actions == tuple(actions)
    assert seq.executable_plan.prerequisites == tuple(seq.prerequisites)
    assert seq.executable_plan.footprints == tuple(seq.footprints)


@pytest.mark.parametrize("tier", list(Tier))
@pytest.mark.parametrize("parts", PROJECTS)
def test_prerequisites_are_sufficient(tmp_path, parts, tier):
    lcm = _lcm(tmp_path, parts)
    seq = attach(lcm, tier)
    _check(seq, lcm.plan(Step.PRIME))


def test_coarse_build_waits_for_unrelated_stage(tmp_path):
    lcm = _lcm(tmp_path, {"a": {}, "b": {"after": ["a"]}, "c": {}})
    seq = attach(lcm)
    actions = lcm.plan(Step.PRIME)
    anc = _check(seq, actions)
    # c doesn't depend on a, but sees a's staged files in the serial order.
    assert _index(actions, "a", "STAGE") in anc[_index(actions, "c", "BUILD")]


def test_strict_build_does_not_wait_for_unrelated_stage(tmp_path):
    lcm = _lcm(tmp_path, {"a": {}, "b": {"after": ["a"]}, "c": {}})
    seq = attach(lcm, Tier.STRICT_DEPS)
    actions = lcm.plan(Step.PRIME)
    anc = _check(seq, actions)
    stage_a = _index(actions, "a", "STAGE")
    assert stage_a not in anc[_index(actions, "c", "BUILD")]
    assert stage_a in anc[_index(actions, "b", "BUILD")]


def test_overlay_steps_are_chained(tmp_path, overlay_feature):  # noqa: ARG001
    base = tmp_path / "base"
    base.mkdir()
    lcm = _lcm(
        tmp_path,
        {"a": {"overlay-packages": ["hello"]}, "b": {}, "c": {"after": ["a"]}},
        base_layer_dir=base,
        base_layer_hash=b"base",
    )
    seq = attach(lcm)
    actions = lcm.plan(Step.PRIME)
    anc = _check(seq, actions)
    overlays = [
        i
        for i, a in enumerate(actions)
        if a.step == Step.OVERLAY and a.action_type.name != "SKIP"
    ]
    for earlier, later in zip(overlays, overlays[1:]):
        assert earlier in anc[later]
    # A build without overlay visibility doesn't wait for the overlay chain.
    assert overlays[-1] not in anc[_index(actions, "b", "BUILD")]


def test_overlay_plan_with_partitions_records_overlay_resources(
    tmp_path, overlay_feature
):  # noqa: ANN001, ARG001
    base = tmp_path / "base"
    base.mkdir()
    lcm = _lcm(
        tmp_path,
        {
            "a": {"overlay-packages": ["hello"]},
            "b": {"after": ["a"]},
        },
        base_layer_dir=base,
        base_layer_hash=b"base",
        partitions=["default", "extra"],
    )
    seq = attach(lcm)
    actions = lcm.plan(Step.PRIME)
    _check(seq, actions)

    overlay_parts = {"a"}
    for index, action in enumerate(actions):
        if (
            action.part_name in overlay_parts
            and action.action_type.name != "SKIP"
            and action.step.name in {"STAGE", "PRIME"}
        ):
            assert "overlay" in (
                seq.footprints[index].reads | seq.footprints[index].writes
            )


def test_project_var_owner(tmp_path):
    lcm = _lcm(
        tmp_path,
        {"a": {}, "b": {"override-build": "craftctl get version"}, "c": {}},
        project_vars_part_name="a",
        project_vars={"version": ""},
    )
    seq = attach(lcm)
    actions = lcm.plan(Step.PRIME)
    anc = _check(seq, actions)
    # b's scriptlet may read the variable a sets, so it waits for a's build.
    assert _index(actions, "a", "BUILD") in anc[_index(actions, "b", "BUILD")]
    # c has no scriptlet and isn't ordered after a's build by project vars.
    assert seq.context.project_var_parts == {"a"}
