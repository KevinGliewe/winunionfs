#!/usr/bin/env python3
r"""Create the standard union test fixture in one work directory.

    python make_fixture.py <work-dir> [--force] [--big-mb 64]

Creates <work-dir>\branches\lowerA, <work-dir>\branches\lowerB, <work-dir>\branches\upper and
<work-dir>\branches\MANIFEST.json (sha256 + size of every fixture file). The test scripts call
the work directory "lab"; tools\test.ps1 uses a folder in its test place, outside the repository
(default <temp folder>\winunionfs-tests, see -TestRoot there).

Priority convention of the tests:
    upper (read-write)  >  lowerA (read-only)  >  lowerB (read-only)

Taken from the lab's common\make_fixture.py. The only change: the lab version refused any
folder outside the lab. This version refuses to delete an existing branches folder unless it
holds a MANIFEST.json, that is, unless an earlier run of this script made it.
"""
import argparse
import hashlib
import json
import os
import random
import shutil
import stat
import sys
from pathlib import Path

def put(path: Path, data) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data if isinstance(data, bytes) else data.encode("utf-8"))


def _force_remove(func, path, _exc):
    os.chmod(path, stat.S_IWRITE)
    func(path)


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("lab")
    ap.add_argument("--force", action="store_true", help="delete and recreate <lab>\\branches")
    ap.add_argument("--big-mb", type=int, default=64, help="size of lowerA\\big.bin (default 64 MB)")
    args = ap.parse_args()

    lab = Path(args.lab).resolve()
    branches = lab / "branches"
    if branches.exists():
        if not args.force:
            sys.exit(f"{branches} already exists; pass --force to recreate it")
        if any(branches.iterdir()) and not (branches / "MANIFEST.json").is_file():
            sys.exit(f"refusing: {branches} has no MANIFEST.json, so this script did not make it")
        shutil.rmtree(branches, onerror=_force_remove)

    a, b, u = branches / "lowerA", branches / "lowerB", branches / "upper"
    for d in (a, b, u):
        d.mkdir(parents=True)

    # ---- lowerA (highest-priority read-only branch) ----
    put(a / "a.txt", "alpha from lowerA\n")
    put(a / "common.txt", "common from lowerA\n")
    put(a / "sub" / "x.txt", "x from lowerA\n")
    put(a / "sub" / "deep" / "d1.txt", "deep file from lowerA\n")
    put(a / "docs" / "readme.md", "# readme from lowerA\n")
    put(a / "del_me.txt", "delete me through the union (lowerA)\n")
    put(a / "del_dir" / "f1.txt", "f1 in del_dir (lowerA)\n")
    put(a / "del_dir" / "f2.txt", "f2 in del_dir (lowerA)\n")
    put(a / "ren_me.txt", "rename me through the union (lowerA)\n")
    put(a / "ren_dir" / "r1.txt", "r1 in ren_dir (lowerA)\n")
    put(a / "ren_dir" / "inner" / "r2.txt", "r2 in ren_dir\\inner (lowerA)\n")
    put(a / "CaseFile.TXT", "case test from lowerA\n")
    put(a / "inplace.dat", b"0123456789" * 1000)
    put(a / "trunc.txt", "truncate and rewrite me (lowerA)\n" * 10)
    put(a / "atomic.txt", "replace me with an atomic save (lowerA)\n")
    put(a / "attrs.txt", "change my attributes and mtime (lowerA)\n")
    put(a / "name with spaces.txt", "spaces from lowerA\n")
    put(a / "\u00fcn\u00efc\u00f6d\u00e9-\u540d\u524d.txt", "unicode name from lowerA\n")
    put(a / "empty.dat", b"")
    for i in range(500):
        put(a / "many" / f"f{i:04d}.txt", f"many f{i:04d} from lowerA\n")
    whoami = Path(os.environ.get("SystemRoot", r"C:\Windows")) / "System32" / "whoami.exe"
    shutil.copyfile(whoami, a / "tool.exe")
    put(a / "big.bin", random.Random(20261203).randbytes(args.big_mb * 1024 * 1024))

    # ---- lowerB (lower-priority read-only branch) ----
    put(b / "b.txt", "beta from lowerB\n")
    put(b / "common.txt", "common from lowerB\n")
    put(b / "sub" / "x.txt", "x from lowerB (must be hidden by lowerA)\n")
    put(b / "sub" / "y.txt", "y from lowerB\n")
    put(b / "onlyB" / "z.txt", "z from lowerB\n")
    put(b / "del_me_b.txt", "delete me through the union (lowerB)\n")
    put(b / "del_dir" / "f3.txt", "f3 in del_dir (lowerB)\n")
    put(b / "live_del.txt", "delete me directly in lowerB\n")
    put(b / "live_mod.txt", "modify me directly in lowerB\n")
    for i in range(500):
        put(b / "many" / f"g{i:04d}.txt", f"many g{i:04d} from lowerB\n")

    # ---- upper (read-write branch) ----
    put(u / "u.txt", "upsilon from upper\n")

    manifest = {}
    for name, root in (("lowerA", a), ("lowerB", b), ("upper", u)):
        entries = {}
        for p in sorted(root.rglob("*")):
            if p.is_file():
                entries[p.relative_to(root).as_posix()] = {"sha256": sha256(p), "size": p.stat().st_size}
        manifest[name] = entries
    put(branches / "MANIFEST.json", json.dumps(manifest, ensure_ascii=False, indent=1))
    total = sum(len(v) for v in manifest.values())
    print(f"fixture ready: {branches}  ({total} files, big.bin {args.big_mb} MB)")


if __name__ == "__main__":
    main()
