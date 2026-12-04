r"""Format cross-check FX1-FX3 between this program and the earlier C++ program (WinUnionFsNative).

    python -I format_crosscheck.py --rust-exe <winunionfs.exe> --cpp-exe <C++ winunionfs.exe> --drive T: --work <dir> [--json <out.json>]

The C++ program is not part of this repository; give the path of its exe. Both programs are
mounted on the same branches, one after the other, never at the same time.

  FX1  this program writes (deletes, a deleted folder created again, copy-ups, renames of a lower
       file and of a merged folder), the C++ program checks and writes its own changes, this
       program checks both.
  FX2  the same with the roles swapped.
  FX3  the delete-intent journal: this program is ended at the crash point
       cleanup.before-delete, so a reported delete is open in the journal. The C++ program
       mounts the same branches: it must work normally (it does not know the journal; it removes
       the copy-up temp folder with the journal at its mount, and it shows the file again,
       because it has no journal). The C++ program then changes the file. This program mounts
       again: the stale intent must not delete the file that the C++ program changed.

Standard library only. Exit code 1 when a check failed.
"""
import argparse
import json
import os
import shutil
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mountctl import Mount  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("--rust-exe", required=True)
ap.add_argument("--cpp-exe", required=True)
ap.add_argument("--drive", default="T:")
ap.add_argument("--work", required=True)
ap.add_argument("--json", default=None)
ARGS = ap.parse_args()
WORK = os.path.abspath(ARGS.work)
EXES = {"rust": ARGS.rust_exe, "cpp": ARGS.cpp_exe}


def put(root, rel, text):
    p = os.path.join(root, rel)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8") as f:
        f.write(text)


def read(p):
    with open(p, "rb") as f:
        return f.read()


def branches(name):
    base = os.path.join(WORK, name)
    if os.path.exists(base):
        shutil.rmtree(base)
    up, lo = os.path.join(base, "upper"), os.path.join(base, "lower")
    os.makedirs(up)
    for rel in ("a.txt", "b.txt", "common.txt", "ren_me.txt", "del_me.txt", "j.txt", "del_dir\\f1.txt", "del_dir\\f2.txt",
                "sub\\x.txt", "docs\\readme.md", "docs\\keep.md", "onlyL\\1.txt", "onlyL\\2.txt", "redo\\old.txt",
                "mdir\\lo.txt", "mdir\\gone.txt"):
        put(lo, rel, f"lower {rel}\n")
    put(up, "mdir\\up.txt", "upper mdir\\up.txt\n")
    return base, up, lo


class Phase:
    def __init__(self, which, base, up, lo, extra=()):
        self.m = Mount(EXES[which], ARGS.drive, up, [lo], os.path.join(base, "logs"), extra=extra, name=which)
        self.which = which

    def __enter__(self):
        self.m.start()
        return self.m.root

    def __exit__(self, *exc):
        self.m.stop()
        return False


bad = []


def expect(cond, what):
    if not cond:
        bad.append(what)
    return cond


def u(root, *p):
    return os.path.join(root, *p)


def write_a(U):
    os.remove(u(U, "a.txt"))
    shutil.rmtree(u(U, "del_dir"))
    with open(u(U, "common.txt"), "ab") as f:
        f.write(b"+A")
    with open(u(U, "sub", "x.txt"), "ab") as f:
        f.write(b"+A")
    os.rename(u(U, "ren_me.txt"), u(U, "bt_ren.txt"))
    with open(u(U, "bt_new.txt"), "wb") as f:
        f.write(b"new by A")
    shutil.rmtree(u(U, "redo"))
    os.makedirs(u(U, "redo"))
    with open(u(U, "redo", "only.txt"), "w") as f:
        f.write("1")
    os.remove(u(U, "mdir", "gone.txt"))
    os.rename(u(U, "mdir"), u(U, "mdir2"))


def verify_a(U, who):
    names = os.listdir(U)
    expect("a.txt" not in names and not os.path.exists(u(U, "a.txt")), f"{who}: deleted lower file a.txt stays hidden")
    expect("del_dir" not in names, f"{who}: deleted folder del_dir stays hidden")
    expect(read(u(U, "common.txt")).endswith(b"+A"), f"{who}: copy-up of common.txt keeps the data")
    expect(read(u(U, "sub", "x.txt")).endswith(b"+A"), f"{who}: copy-up in a lower folder keeps the data")
    expect("ren_me.txt" not in names and read(u(U, "bt_ren.txt")).startswith(b"lower ren_me"), f"{who}: renamed lower file only under the new name")
    expect(read(u(U, "bt_new.txt")) == b"new by A", f"{who}: new file")
    expect(sorted(os.listdir(u(U, "redo"))) == ["only.txt"], f"{who}: a deleted folder created again lists only its new child")
    expect("mdir" not in names and sorted(os.listdir(u(U, "mdir2"))) == ["lo.txt", "up.txt"],
           f"{who}: renamed merged folder only under the new name, the deleted child stays hidden")
    expect(".unionfs" not in names and ".copyup_TMP~" not in names, f"{who}: no metadata in the view")


def write_b(U):
    os.remove(u(U, "docs", "readme.md"))
    os.remove(u(U, "b.txt"))
    os.rename(u(U, "onlyL"), u(U, "bt_onlyL"))
    os.remove(u(U, "del_me.txt"))
    with open(u(U, "del_me.txt"), "wb") as f:
        f.write(b"re-created by B")


def verify_b(U, who):
    expect(sorted(os.listdir(u(U, "docs"))) == ["keep.md"], f"{who}: deleted docs\\readme.md stays hidden")
    expect(not os.path.exists(u(U, "b.txt")), f"{who}: deleted b.txt stays hidden")
    expect(not os.path.exists(u(U, "onlyL")) and sorted(os.listdir(u(U, "bt_onlyL"))) == ["1.txt", "2.txt"], f"{who}: renamed lower folder complete under the new name")
    expect(read(u(U, "del_me.txt")) == b"re-created by B", f"{who}: a deleted name created again")


def run_order(first, second, name):
    base, up, lo = branches(name)
    before = len(bad)
    with Phase(first, base, up, lo) as U:
        write_a(U)
        verify_a(U, f"{first} wrote")
    with Phase(second, base, up, lo) as U:
        verify_a(U, f"{second} reads {first}")
        write_b(U)
        verify_b(U, f"{second} wrote")
    with Phase(first, base, up, lo) as U:
        verify_a(U, f"{first} reads its own after {second}")
        verify_b(U, f"{first} reads {second}")
    markers = sorted(os.path.relpath(os.path.join(d, f), os.path.join(up, ".unionfs"))
                     for d, _, fs in os.walk(os.path.join(up, ".unionfs")) for f in fs)
    return len(bad) == before, f"markers on disk: {', '.join(markers)}"


def fx1_rust_then_cpp():
    """FX1: this program writes, the C++ program reads and writes, this program reads.

    @relation(REQ-FMT-04, REQ-FMT-02, REQ-FMT-03, scope=function)
    """
    return run_order("rust", "cpp", "fx1")


def fx2_cpp_then_rust():
    """FX2: the C++ program writes, this program reads and writes, the C++ program reads.

    @relation(REQ-FMT-04, REQ-FMT-02, REQ-FMT-03, scope=function)
    """
    return run_order("cpp", "rust", "fx2")


def fx3_journal_is_harmless_for_cpp():
    """FX3: an open delete intent in the journal does not disturb the C++ program, and after the
    C++ program has mounted, the stale intent does not delete anything.

    @relation(REQ-FMT-06, REQ-FMT-04, scope=function)
    """
    base, up, lo = branches("fx3")
    before = len(bad)
    journal = os.path.join(up, ".unionfs", ".copyup_TMP~", "delete-intents.log")
    m = Mount(EXES["rust"], ARGS.drive, up, [lo], os.path.join(base, "logs"), extra=["--test-crash-at", "cleanup.before-delete"], name="rust-crash")
    m.start()
    try:
        os.remove(u(m.root, "j.txt"))
        reported = True
    except OSError:
        reported = False
    code = m.wait_exit(10)
    m.kill()
    expect(code == 99, f"the process did not end at the crash point (exit code {code})")
    expect(reported, "the delete did not report success")
    text = open(journal, encoding="utf-8").read() if os.path.exists(journal) else ""
    expect(" u:\\j.txt" in text, f"no open intent for j.txt in the journal: {text!r}")
    with Phase("cpp", base, up, lo) as U:
        names = os.listdir(U)
        expect(".unionfs" not in names and ".copyup_TMP~" not in names, "C++: no metadata in the view")
        expect(read(u(U, "j.txt")).startswith(b"lower j.txt"), "C++: shows j.txt (it has no journal)")
        expect(sorted(os.listdir(u(U, "docs"))) == ["keep.md", "readme.md"], "C++: a normal listing")
        with open(u(U, "j.txt"), "ab") as f:
            f.write(b"+changed by C++")
    expect(not os.path.exists(journal), "the C++ program left the journal on disk (it removes the temp folder at mount)")
    with Phase("rust", base, up, lo) as U:
        expect(read(u(U, "j.txt")).endswith(b"+changed by C++"), "the stale intent deleted the file that the C++ program changed")
    return len(bad) == before, f"delete reported done: {reported}; journal before the C++ mount: {text.strip()!r}"


CHECKS = [
    ("FX1", "format: this program writes, the C++ program reads and writes, this program reads", fx1_rust_then_cpp),
    ("FX2", "format: the C++ program writes, this program reads and writes, the C++ program reads", fx2_cpp_then_rust),
    ("FX3", "the delete-intent journal is harmless for the C++ program", fx3_journal_is_harmless_for_cpp),
]


def main():
    os.makedirs(WORK, exist_ok=True)
    results = []
    for cid, title, fn in CHECKS:
        t0 = time.perf_counter()
        start = len(bad)
        try:
            ok, detail = fn()
        except Exception as e:  # noqa: BLE001
            ok, detail = False, f"{type(e).__name__}: {e}"
        failed = bad[start:]
        if failed:
            detail = "FAILED: " + "; ".join(failed) + " | " + detail
        status = "PASS" if ok and not failed else "FAIL"
        secs = time.perf_counter() - t0
        print(f"{cid} {status} ({secs:.1f} s) {title}: {detail}", flush=True)
        results.append({"id": cid, "title": title, "status": status, "detail": detail, "seconds": round(secs, 3), "function": fn.__name__})
    if ARGS.json:
        with open(ARGS.json, "w", encoding="utf-8") as f:
            json.dump({"checks": results}, f, ensure_ascii=False, indent=1)
    failed = [r["id"] for r in results if r["status"] != "PASS"]
    print("RESULT", "FAIL " + ", ".join(failed) if failed else "PASS")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
