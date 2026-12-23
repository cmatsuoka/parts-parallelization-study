#!/usr/bin/env python3
"""Footprint audit (assumption A1) by system-call tracing.

Runs real craft-parts projects serially under ``strace -f``, attributes every
file-system system call to the lifecycle action that was executing, maps each
path to a footprint resource, and reports every access that the declared
footprint (``craft_parts_prereqs.footprints``) doesn't cover.

The driver executes the plan one action at a time and, before each action,
probes a marker path (``/__cp_action__/<n>``).  The probe appears in the trace
as a failed ``newfstatat``/``stat`` and splits each process's trace into
per-action segments.  Relative paths are resolved by tracking each process's
working directory through ``chdir``/``fchdir`` and ``clone``/``fork``.

With ``--pool N`` the plan runs through the slot executor with ``N`` worker
processes instead of the serial loop.  Markers are probed by the workers and
segments are tracked per process, so concurrent actions keep their own
attribution.

Usage::

    python3 audit.py [-v] [--keep] [--pool N]

Needs ``strace``.  Package installation is replaced by craft-parts' own
``DummyRepository``, so only projects without build or stage packages run.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import types
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
PREREQS = HERE.parent
CRAFT_PARTS = os.environ.get("CRAFT_PARTS", "/home/claudio/starcraft/craft-parts")
PYTHON = os.environ.get("CRAFT_PARTS_PYTHON", f"{CRAFT_PARTS}/.venv/bin/python")
WORK_ROOT = Path(os.environ.get("AUDIT_TMP", "/tmp/opencode"))
MARK = "/__cp_action__/"

# Each scenario: parts (spec without `plugin` defaults to nil), and a list of
# runs.  A run is a target step plus an optional mutation applied before it.
SCENARIOS = [
    {
        "name": "dump-chain",
        "sources": {"a": {"fa": "a"}, "c": {"fc": "c"}},
        "parts": {
            "a": {"plugin": "dump", "source": "@a"},
            "b": {
                "after": ["a"],
                # A scriptlet that reads the stage tree, as compilers do.
                "override-build": "ls $CRAFT_STAGE > $CRAFT_PART_INSTALL/seen-b",
            },
            "c": {"plugin": "dump", "source": "@c"},
        },
        "runs": [
            {"target": "PRIME"},
            {"target": "PRIME"},  # everything SKIP
            {"target": "PRIME", "touch": "a/fa"},  # outdated PULL -> UPDATE
        ],
    },
    {
        "name": "filters-organize",
        "sources": {"a": {"bin/x": "x", "doc/y": "y"}},
        "parts": {
            "a": {
                "plugin": "dump",
                "source": "@a",
                "organize": {"bin/x": "usr/bin/x"},
                "stage": ["usr"],
                "prime": ["usr/bin"],
            },
            "b": {"override-prime": "craftctl default; ls $CRAFT_PRIME > /dev/null"},
        },
        "runs": [{"target": "PRIME"}],
    },
    {
        # Deliberately breaks the footprint: b's build reads a's install dir
        # without declaring a dependency.  The audit must flag it.
        "name": "violator",
        "sources": {"a": {"fa": "a"}},
        "parts": {
            "a": {"plugin": "dump", "source": "@a"},
            "b": {"override-build": "cat $CRAFT_PART_INSTALL/../../a/install/fa || true"},
        },
        "runs": [{"target": "PRIME"}],
        "expect_violations": True,
    },
]


# --------------------------------------------------------------------------
# Driver (runs under strace)
# --------------------------------------------------------------------------


class _MarkerExecutor:
    """Mark each action in the trace and save its footprint record.

    The wrapper is inherited by the forked workers.  Each action probes a
    unique marker path, so the trace attributes that worker's calls to the
    action, and writes the action's record for the parent to collect.
    """

    def __init__(self, executor, meta, records_dir) -> None:  # noqa: ANN001
        self._executor = executor
        self._meta = meta
        self._records_dir = records_dir

    def execute(self, action) -> None:  # noqa: ANN001
        number, record = self._meta[id(action)]
        Path(f"{MARK}{number}").exists()
        (self._records_dir / f"{number}.json").write_text(json.dumps(record))
        self._executor.execute(action)


def _record(number: int, action, fp) -> dict:  # noqa: ANN001
    return {
        "n": number,
        "part": action.part_name,
        "step": action.step.name,
        "type": action.action_type.name,
        "reads": sorted(fp.reads),
        "writes": sorted(fp.writes),
    }


def _run_pool(
    lcm,  # noqa: ANN001
    plan: list,
    seq,  # noqa: ANN001
    pool: int,
    counter: int,
    records_dir: Path,
) -> tuple[str, int]:
    """Execute one planned run through the slot executor.

    Returns a summary line and the next marker counter.
    """
    from craft_parts_prereqs.slot_executor import SlotExecutor  # noqa: PLC0415

    if any(
        action.step.name == "OVERLAY" or "overlay" in (fp.reads | fp.writes)
        for action, fp in zip(plan, seq.footprints)
    ):
        # The slot executor refuses overlay work; the serial run still covers
        # it.  RERUN cleaning is what usually reaches overlay.
        return "skipped: touches overlay", counter + len(plan)
    meta = {}
    for offset, (action, fp) in enumerate(zip(plan, seq.footprints)):
        number = counter + offset + 1
        meta[id(action)] = (number, _record(number, action, fp))
    with lcm.action_executor() as ex:
        context = types.SimpleNamespace(
            _executor=_MarkerExecutor(ex._executor, meta, records_dir)  # noqa: SLF001
        )
        result = SlotExecutor(
            context,
            plan,
            seq.prerequisites,
            slots=pool,
            log_dir=records_dir.parent / f"logs-{counter}",
            footprints=seq.footprints,
        ).run()
    return f"max concurrent {result.max_concurrent}", counter + len(plan)


def _run_serial(
    lcm,  # noqa: ANN001
    plan: list,
    footprints: list,
    counter: int,
    records: list,
) -> int:
    """Execute one planned run serially; return the next marker counter."""
    with lcm.action_executor() as ex:
        for action, fp in zip(plan, footprints):
            counter += 1
            os.path.exists(f"{MARK}{counter}")
            records.append(_record(counter, action, fp))
            ex.execute(action)
        counter += 1
        os.path.exists(f"{MARK}{counter}")  # epilogue boundary
    return counter


def drive(config_path: str) -> None:
    config = json.loads(Path(config_path).read_text())
    for path in (CRAFT_PARTS, str(PREREQS)):
        sys.path.insert(0, path)
    import craft_parts.packages  # noqa: PLC0415
    from craft_parts.packages.base import DummyRepository  # noqa: PLC0415

    craft_parts.packages._get_repository_for_platform = lambda: DummyRepository  # noqa: SLF001

    from craft_parts import LifecycleManager, Step  # noqa: PLC0415
    from craft_parts_prereqs import attach  # noqa: PLC0415

    work = Path(config["work"])
    pool = config.get("pool", 0)
    records_dir = work / "records"
    records_dir.mkdir(exist_ok=True)
    counter = 0
    records = []
    concurrent = []
    for run in config["runs"]:
        if "touch" in run:
            target = work / "sources" / run["touch"]
            target.write_text(target.read_text() + "+")
        lcm = LifecycleManager(
            config["spec"],
            application_name="audit",
            cache_dir=work / "cache",
            work_dir=work / "w",
        )
        seq = attach(lcm)
        plan = lcm.plan(Step[run["target"]])
        if pool:
            summary, counter = _run_pool(
                lcm, plan, seq, pool, counter, records_dir
            )
            concurrent.append(summary)
            continue
        counter = _run_serial(lcm, plan, seq.footprints, counter, records)
    _finish(Path(config["records"]), records_dir, records, concurrent)


def _finish(
    records_path: Path,
    records_dir: Path,
    records: list,
    concurrent: list,
) -> None:
    """Collect the worker records and write the driver results."""
    records.extend(
        json.loads(path.read_text()) for path in sorted(records_dir.glob("*.json"))
    )
    records_path.write_text(json.dumps(records))
    if concurrent:
        (records_path.parent / "concurrency.json").write_text(json.dumps(concurrent))


# --------------------------------------------------------------------------
# Trace parsing
# --------------------------------------------------------------------------

LINE_RE = re.compile(r"^(\d+)\s+(\w+)\((.*)\)\s+=\s+(-?\d+|\?)")
# `clone(...) = 123` and the resumed form `<... vfork resumed>) = 123`.
CLONE_RE = re.compile(
    r"^(\d+)\s+(?:<\.\.\. )?(clone3?|fork|vfork)(?: resumed>\)|\(.*\))\s+=\s+(-?\d+)"
)
STR_RE = re.compile(r'"((?:[^"\\]|\\.)*)"')
WRITE_CALLS = {
    "mkdir", "mkdirat", "unlink", "unlinkat", "rmdir", "rename", "renameat",
    "renameat2", "link", "linkat", "symlink", "symlinkat", "chmod", "fchmodat",
    "fchmodat2", "chown", "fchownat", "lchown", "truncate", "utimensat",
    "utime", "utimes", "setxattr", "lsetxattr", "removexattr", "lremovexattr",
    "mknod", "mknodat",
}  # fmt: skip
# Calls whose *second* path (the destination) is written; the first is read
# (link) or removed (rename: written).
TWO_PATH = {"link", "linkat", "rename", "renameat", "renameat2", "symlink", "symlinkat"}
WRITE_FLAGS = ("O_WRONLY", "O_RDWR", "O_CREAT", "O_TRUNC")


def _resolve(path: str, cwd: str) -> str:
    return os.path.normpath(path if path.startswith("/") else os.path.join(cwd, path))


UNFINISHED_RE = re.compile(r"^(\d+)\s+(\w+)\((.*)<unfinished \.\.\.>$")
RESUMED_RE = re.compile(r"^(\d+)\s+<\.\.\. (\w+) resumed>(.*)$")


def _logical_lines(lines: list[str]) -> list[str]:
    """Join strace's `<unfinished ...>` / `<... resumed>` pairs per process."""
    pending: dict[str, tuple[str, str]] = {}
    logical: list[str] = []
    for raw in lines:
        m = UNFINISHED_RE.match(raw)
        if m:
            pid, call, args = m.groups()
            pending[pid] = (call, args)
            continue
        m = RESUMED_RE.match(raw)
        if m:
            pid, call, rest = m.groups()
            started = pending.pop(pid, None)
            if started is None or started[0] != call:
                continue  # the beginning was not traced
            logical.append(f"{pid} {call}({started[1]}{rest}")
            continue
        logical.append(raw)
    return logical


def _inherited(table, pid, parent, default):  # noqa: ANN001, ANN202
    """Look up a process attribute, following fork parents until known."""
    while pid not in table and pid in parent:
        pid = parent[pid]
    return table.get(pid, default)


def parse_trace(trace: Path, start_cwd: str) -> dict[int, list[tuple[str, str, str]]]:
    """Return {action number: [(kind, path, syscall)]} with kind read/write."""
    lines = _logical_lines(trace.read_text(errors="replace").splitlines())
    # The parent of each process.  strace can print a child's first calls
    # before the parent's clone line, so collect parentage in a first pass.
    parent: dict[str, str] = {}
    for raw in lines:
        m = CLONE_RE.match(raw)
        if m:
            pid, _, ret = m.groups()
            if ret not in ("?", "-1"):
                parent[ret] = pid

    cwd: dict[str, str] = {}
    segment: dict[str, int] = {}

    out: dict[int, list] = defaultdict(list)
    for raw in lines:
        m = LINE_RE.match(raw)
        if not m:
            continue
        pid, call, args, ret = m.groups()
        strings = STR_RE.findall(args)
        if call in ("clone", "clone3", "fork", "vfork") and ret not in ("?", "-1"):
            cwd[ret] = _inherited(cwd, pid, parent, start_cwd)
            segment[ret] = _inherited(segment, pid, parent, 0)
            continue
        if strings and strings[0].startswith(MARK):
            segment[pid] = int(strings[0][len(MARK):])
            continue
        if call == "chdir" and ret == "0" and strings:
            cwd[pid] = _resolve(strings[0], _inherited(cwd, pid, parent, start_cwd))
            continue
        if call == "fchdir" and ret == "0":
            fd_path = re.search(r"<([^>]*)>", args)
            if fd_path:
                cwd[pid] = fd_path.group(1)
            continue
        if not strings:
            continue
        # Directory fds are printed as N</path> with strace -y.
        dirfd = re.match(r"(\d+)<([^>]*)>", args)
        base = dirfd.group(2) if dirfd else _inherited(cwd, pid, parent, start_cwd)
        paths = [_resolve(s, base) for s in strings if s]
        seg = _inherited(segment, pid, parent, 0)
        if call in TWO_PATH and len(paths) >= 2 and ret != "-1":
            first_kind = "write" if call.startswith("rename") else "read"
            out[seg].append((first_kind, paths[0], call))
            out[seg].append(("write", paths[-1], call))
            continue
        kind = "read"
        if ret == "-1":
            pass  # a failed call changes nothing, but observes existence
        elif call in WRITE_CALLS or (
            call in ("open", "openat", "openat2", "creat")
            and (call == "creat" or any(f in args for f in WRITE_FLAGS))
        ):
            kind = "write"
        for path in paths[:1]:
            out[seg].append((kind, path, call))
    return out


def resource_of(path: str, work: Path) -> tuple[str, str | None] | None:
    """Map a path to (resource, owning part).  None means outside the model.

    The root directory of a resource is "structure": every step creates all
    of them with ``mkdir(parents=True, exist_ok=True)``
    (``part_handler.py:1306-1321``), which is idempotent and commutes with any
    other such call.  Only cleaning removes them, and cleaning is not part of
    a plan.
    """
    w = str(work / "w")
    rel_all = path[len(w) + 1 :].split("/") if path.startswith(w + "/") else []
    if path in (w, f"{w}/parts") or (
        len(rel_all) == 1 and rel_all[0] in ("stage", "backstage", "prime", "overlay")
    ) or (len(rel_all) in (2, 3) and rel_all[0] == "parts"):
        return ("structure", None)
    if not path.startswith(w + "/"):
        if path.startswith(str(work / "sources") + "/"):
            part = path[len(str(work / "sources")) + 1 :].split("/")[0]
            return (f"external-source:{part}", part)
        return None
    rel = path[len(w) + 1 :].split("/")
    if rel[0] == "parts" and len(rel) >= 2:
        part = rel[1]
        sub = rel[2] if len(rel) >= 3 else ""
        if sub == "src":
            return (f"src:{part}", part)
        if sub == "install":
            return (f"install:{part}", part)
        # Another part's STAGE/PRIME state is read when cleaning the shared
        # trees.  Every action that writes or removes it (STAGE/PRIME of that
        # part, a RERUN cleaning them) also writes the shared tree, so the
        # state file is part of that resource.
        if sub == "state" and len(rel) >= 4 and rel[3] in ("stage", "prime"):
            return ("stage" if rel[3] == "stage" else "prime", None)
        return (f"private:{part}", part)  # build, run, state, layer, export
    if rel[0] in ("stage", "backstage"):
        return ("stage", None)
    if rel[0] == "prime":
        return ("prime", None)
    if rel[0] == "overlay":
        return ("overlay", None)
    return (f"other:{rel[0]}", None)


def audit(scn: dict, keep: bool, verbose: bool, pool: int = 0) -> tuple[bool, list[str]]:
    work = Path(tempfile.mkdtemp(dir=WORK_ROOT, prefix=f"audit-{scn['name']}-"))
    for part, files in scn.get("sources", {}).items():
        for rel, content in files.items():
            f = work / "sources" / part / rel
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_text(content)
    spec = {"parts": {}}
    for name, body in scn["parts"].items():
        body = {"plugin": "nil", **body}
        if body.get("source", "").startswith("@"):
            body["source"] = str(work / "sources" / body["source"][1:])
        spec["parts"][name] = body
    config = {
        "spec": spec,
        "work": str(work),
        "runs": scn["runs"],
        "records": str(work / "records.json"),
        "pool": pool,
    }
    (work / "config.json").write_text(json.dumps(config))
    trace = work / "trace.log"
    result = subprocess.run(
        [
            "strace", "-f", "-y", "-qq", "-s", "4096", "-o", str(trace),
            "-e", "trace=%file,%process,fchdir", "-e", "signal=none",
            PYTHON, __file__, "--drive", str(work / "config.json"),
        ],  # fmt: skip
        capture_output=True,
        text=True,
        check=False,
        cwd=work,
    )
    if result.returncode != 0:
        return False, [f"driver failed:\n{result.stdout}\n{result.stderr}"]
    if pool and verbose:
        concurrent = json.loads((work / "concurrency.json").read_text())
        print(f"   pool {pool}: {'; '.join(concurrent)}")

    records = {r["n"]: r for r in json.loads((work / "records.json").read_text())}
    segments = parse_trace(trace, str(work))
    findings: list[str] = []
    for n, accesses in sorted(segments.items()):
        rec = records.get(n)
        if rec is None:
            continue  # prologue/epilogue, outside any action
        declared_r, declared_w = set(rec["reads"]), set(rec["writes"])
        seen: set[tuple[str, str]] = set()
        for kind, path, call in accesses:
            res = resource_of(path, work)
            if res is None:
                continue
            resource, owner = res
            if resource == "structure":
                continue
            if resource.startswith(("private:", "external-source:")):
                if owner == rec["part"] and not (
                    resource.startswith("external-source:") and kind == "write"
                ):
                    continue
            elif kind == "read" and resource in declared_r | declared_w:
                continue
            elif kind == "write" and resource in declared_w:
                continue
            key = (kind, resource)
            if key in seen:
                continue
            seen.add(key)
            findings.append(
                f"#{n} {rec['part']}:{rec['step']}:{rec['type']} undeclared {kind} "
                f"of {resource} ({call} {path})"
            )
    if not keep:
        shutil.rmtree(work, ignore_errors=True)
    elif verbose:
        print(f"   kept {work}")
    return True, findings


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--drive", help=argparse.SUPPRESS)
    parser.add_argument("--keep", action="store_true", help="keep work dirs")
    parser.add_argument(
        "--pool",
        type=int,
        default=0,
        help="run actions through the slot executor with N slots",
    )
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args()
    if args.drive:
        drive(args.drive)
        return 0

    ok = True
    for scn in SCENARIOS:
        ran, findings = audit(scn, args.keep, args.verbose, args.pool)
        expected = scn.get("expect_violations", False)
        good = ran and (bool(findings) == expected)
        ok &= good
        status = "ok  " if good else "FAIL"
        what = "violations (expected)" if expected else "violations"
        print(f"{status} {scn['name']}: {len(findings)} {what}")
        for f in findings if (args.verbose or not good or expected) else []:
            print(f"     {f}")
    print("\nfootprints cover every traced access" if ok else "\nAUDIT FOUND PROBLEMS")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
