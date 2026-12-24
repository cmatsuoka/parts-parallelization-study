from craft_parts_prereqs.footprints import (
    OVERLAY,
    PRIME,
    PROJECT_VARS,
    STAGE,
    PlanContext,
    Tier,
    footprint,
    inst,
    prime_of,
    src,
    stage_of,
)

CTX = PlanContext(
    part_names=("a", "b", "c"),
    dependencies={"a": frozenset(), "b": frozenset({"a"}), "c": frozenset()},
)


def test_skip_touches_nothing():
    f = footprint("a", "BUILD", "SKIP", CTX)
    assert not f.reads
    assert not f.writes


def test_skip_restoring_project_vars_writes_them():
    f = footprint("a", "BUILD", "SKIP", CTX, has_project_vars=True)
    assert f.writes == {PROJECT_VARS}


def test_coarse_build_reads_shared_stage():
    f = footprint("c", "BUILD", "RUN", CTX)
    assert f.reads == {src("c"), STAGE, inst("c")}
    assert f.writes == {inst("c")}


def test_coarse_stage_reads_every_install_dir():
    f = footprint("a", "STAGE", "RUN", CTX)
    assert {inst("a"), inst("b"), inst("c")} <= f.reads
    assert f.writes == {STAGE}


def test_overlay_stage_and_prime_use_shared_overlay_state():
    ctx = PlanContext(
        part_names=("a",),
        dependencies={"a": frozenset()},
        has_overlay=frozenset({"a"}),
    )
    stage = footprint("a", "STAGE", "RUN", ctx)
    prime = footprint("a", "PRIME", "RUN", ctx)
    assert OVERLAY in stage.reads | stage.writes
    assert OVERLAY in prime.reads | prime.writes
    assert OVERLAY in stage.writes
    assert OVERLAY in prime.writes


def test_coarse_prime():
    f = footprint("a", "PRIME", "RUN", CTX)
    assert f.reads == {STAGE, PRIME, inst("a")}
    assert f.writes == {PRIME}


def test_overlay_is_exclusive():
    f = footprint("a", "OVERLAY", "REAPPLY", CTX)
    assert OVERLAY in f.writes


def test_viewer_build_uses_overlay():
    ctx = PlanContext(
        part_names=("a",), dependencies={"a": frozenset()}, viewers=frozenset({"a"})
    )
    f = footprint("a", "BUILD", "RUN", ctx)
    assert OVERLAY in f.reads
    assert OVERLAY in f.writes


def test_strict_build_sees_only_dependencies():
    f = footprint("b", "BUILD", "RUN", CTX, Tier.STRICT_DEPS)
    assert f.reads == {src("b"), stage_of("a"), inst("b")}
    f = footprint("c", "BUILD", "RUN", CTX, Tier.STRICT_DEPS)
    assert f.reads == {src("c"), inst("c")}


def test_strict_stage_writes_own_tree():
    f = footprint("a", "STAGE", "RUN", CTX, Tier.STRICT_DEPS)
    assert f.writes == {stage_of("a")}
    assert inst("b") not in f.reads


def test_per_part_prime():
    f = footprint("a", "PRIME", "RUN", CTX, Tier.PER_PART_PRIME)
    assert f.writes == {prime_of("a")}
    assert PRIME not in f.reads


def test_project_var_owner_reads_and_writes_vars():
    ctx = PlanContext(
        part_names=("a",),
        dependencies={"a": frozenset()},
        project_var_parts=frozenset({"a"}),
    )
    f = footprint("a", "PULL", "RUN", ctx)
    assert PROJECT_VARS in f.reads
    assert PROJECT_VARS in f.writes


def test_scriptlet_reads_vars():
    ctx = PlanContext(
        part_names=("a",),
        dependencies={"a": frozenset()},
        scriptlets={"a": frozenset({"BUILD"})},
    )
    assert PROJECT_VARS in footprint("a", "BUILD", "RUN", ctx).reads
    assert PROJECT_VARS not in footprint("a", "PULL", "RUN", ctx).reads


def test_conflicts():
    a = footprint("a", "STAGE", "RUN", CTX)
    c = footprint("c", "BUILD", "RUN", CTX)
    p = footprint("a", "PULL", "RUN", CTX)
    assert a.conflicts_with(c)
    assert not p.conflicts_with(c)


def test_every_step_environment_reads_stage_bin_dirs():
    # environment.py:101-111 lists the stage bin dirs that exist.
    assert STAGE in footprint("a", "PULL", "RUN", CTX).reads
    assert stage_of("a") in footprint("b", "PULL", "RUN", CTX, Tier.STRICT_DEPS).reads


def test_rerun_cleans_shared_trees():
    f = footprint("b", "BUILD", "RERUN", CTX)
    assert {STAGE, PRIME} <= f.writes
    assert OVERLAY in f.reads
    f = footprint("b", "PRIME", "RERUN", CTX)
    assert PRIME in f.writes
    assert STAGE not in f.writes


def test_rerun_strict_cleans_own_trees():
    f = footprint("b", "PULL", "RERUN", CTX, Tier.PER_PART_PRIME)
    assert {stage_of("b"), prime_of("b")} <= f.writes
    assert STAGE not in f.writes


def test_run_doesnt_clean():
    assert STAGE not in footprint("b", "BUILD", "RUN", CTX).writes
