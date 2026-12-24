"""Integration tests for the slot executor against real craft-parts runs.

These are slow: each case plans a real project and executes the plan both
serially and through the process pool.  Set ``SKIP_SLOW=1`` to skip them.
"""

from __future__ import annotations

import os
import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "verify"))

import parallel  # noqa: E402

pytestmark = pytest.mark.skipif(
    os.environ.get("SKIP_SLOW") == "1", reason="slow integration test"
)


@pytest.mark.parametrize(
    "name", ["two-parts", "chain", "organized", "fail-build", "rerun-prime"]
)
def test_pool_one_matches_serial(name: str, tmp_path: Path) -> None:
    """One pool slot is exactly the serial loop."""
    problems = parallel.check_scenario(
        name, tmp_path, modes=("serial", "pool-1"), slots=1
    )
    assert problems == []


@pytest.mark.parametrize("name", list(parallel.SCENARIOS))
def test_pool_three_matches_serial(name: str, tmp_path: Path) -> None:
    """Three pool slots give the serial result, with real concurrency."""
    problems = parallel.check_scenario(
        name, tmp_path, modes=("serial", "pool-1", "pool-3"), slots=3
    )
    assert problems == []


@pytest.mark.parametrize("name", ["two-parts", "chain", "fan", "organized"])
def test_any_policy_matches_serial(name: str, tmp_path: Path) -> None:
    """The other dispatch policy gives the same observation."""
    problems = parallel.check_scenario(
        name, tmp_path, modes=("pool-1", "pool-3"), slots=3, policy="any"
    )
    assert problems == []


@pytest.mark.parametrize(
    "name", ["two-parts", "chain", "fan", "organized", "partitions"]
)
def test_pool_three_is_deterministic(name: str, tmp_path: Path) -> None:
    """Two runs of the same plan and policy produce the same observation."""
    first, _ = parallel.run_scenario(name, tmp_path / "first", modes=("pool-3",))
    second, _ = parallel.run_scenario(name, tmp_path / "second", modes=("pool-3",))
    assert first == second


@pytest.mark.parametrize(
    "name", ["two-parts", "chain", "fan", "organized", "partitions"]
)
def test_pool_three_replans_to_same_action_set(name: str, tmp_path: Path) -> None:
    """A completed pool run must not change the actions selected next time."""
    problems = parallel.check_scenario(
        name, tmp_path, modes=("serial", "pool-3"), slots=3
    )
    assert problems == []
