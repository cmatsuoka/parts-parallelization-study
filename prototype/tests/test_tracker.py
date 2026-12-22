import pytest
from craft_parts_prereqs import Footprint, PrerequisiteTracker


def fp(reads=(), writes=()):
    return Footprint(frozenset(reads), frozenset(writes))


def test_read_after_write():
    t = PrerequisiteTracker()
    t.add(fp(writes={"r"}))
    assert t.add(fp(reads={"r"})) == {0}


def test_write_after_read():
    t = PrerequisiteTracker()
    t.add(fp(writes={"r"}))
    t.add(fp(reads={"r"}))
    t.add(fp(reads={"r"}))
    assert t.add(fp(writes={"r"})) == {0, 1, 2}


def test_write_after_write():
    t = PrerequisiteTracker()
    t.add(fp(writes={"r"}))
    assert t.add(fp(writes={"r"})) == {0}


def test_readers_reset_after_write():
    t = PrerequisiteTracker()
    t.add(fp(reads={"r"}))
    t.add(fp(writes={"r"}))
    # The first reader is ordered before the writer already.
    assert t.add(fp(writes={"r"})) == {1}


def test_independent_actions():
    t = PrerequisiteTracker()
    t.add(fp(reads={"a"}, writes={"x"}))
    assert t.add(fp(reads={"a"}, writes={"y"})) == frozenset()


def test_extra_edges():
    t = PrerequisiteTracker()
    t.add(fp(writes={"x"}))
    assert t.add(fp(writes={"y"}), extra=frozenset({0})) == {0}


def test_forward_extra_edge_rejected():
    t = PrerequisiteTracker()
    with pytest.raises(ValueError, match="forward"):
        t.add(fp(), extra=frozenset({0}))
