r"""Extra checks X1-X9 beyond the shared battery (from the C++ lab version of WinUnionFs), and
X10 (ISSUE-31, new in this repository: the C++ program fails it).
Run against a mounted union on a FRESH fixture:

    python -I extra_checks.py <union-root> <lab> [--mnt <folder mount>] [--json <out.json>]

<lab> is the work directory that holds branches\ (see make_fixture.py). --mnt is a second mount
point of the same union (a folder mount); X8 needs it and reports "skipped" without it.
Prints one line per check and exits 1 if any check failed. --json writes
{"checks": [{"id", "title", "status", "detail", "seconds"}]}.
Changes against the lab copy: the paths come from the command line (the lab version took the
folder mount from <lab>\mnt), the --json output (with the name of the check function, for the
StrictDoc test report) and the docstrings with @relation markers. The checks themselves are
unchanged, except that a refused folder rename in X7 names its likely cause (hints.py)."""
import argparse, ctypes, json, mmap, os, subprocess, sys, time
from ctypes import wintypes

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from hints import rename_folder  # noqa: E402

_ap = argparse.ArgumentParser()
_ap.add_argument("union")
_ap.add_argument("lab")
_ap.add_argument("--mnt", default=None)
_ap.add_argument("--json", default=None)
ARGS = _ap.parse_args()
U, LAB = ARGS.union, ARGS.lab
BR = os.path.join(LAB, "branches")
UP, LA, LB = (os.path.join(BR, x) for x in ("upper", "lowerA", "lowerB"))
results = []


def check(name, fn):
    t0 = time.perf_counter()
    try:
        detail = fn()
        results.append((name, "PASS", detail or "", time.perf_counter() - t0, fn.__name__))
    except Exception as e:  # noqa
        results.append((name, "FAIL", f"{type(e).__name__}: {e}", time.perf_counter() - t0, fn.__name__))


def u(*p):
    return os.path.join(U, *p)


def wait_for(pred, timeout=5.0):
    t0 = time.perf_counter()
    while time.perf_counter() - t0 < timeout:
        if pred():
            return time.perf_counter() - t0
        time.sleep(0.01)
    raise AssertionError("condition not met within %.1fs" % timeout)


def size_after_write_through_union():
    """X1: the size is right at once after a write, with the lookup cache on.

    @relation(REQ-MRG-06, scope=function)
    """
    # lookup cache must not return a stale size after a write through another handle
    p = u("bt_x_size.txt")
    with open(p, "wb") as f:
        f.write(b"a" * 10)
    os.listdir(U)  # fills the lookup cache
    with open(p, "ab") as f:
        f.write(b"b" * 90)
    assert os.stat(p).st_size == 100, os.stat(p).st_size
    return "size 100 right after the append"


def external_size_change_visible():
    """X2: create, grow and delete directly in lowerB show up.

    @relation(REQ-LIVE-01, scope=function)
    """
    # size of a lowerB file changed directly in the branch shows in stat + listing
    os.listdir(u("onlyB")) if os.path.isdir(u("onlyB")) else None
    name = [n for n in os.listdir(LB) if os.path.isfile(os.path.join(LB, n)) and n.startswith("b")][0]
    os.listdir(U)
    with open(os.path.join(LB, "bt_x_ext.txt"), "wb") as f:
        f.write(b"1")
    dt = wait_for(lambda: os.path.exists(u("bt_x_ext.txt")))
    with open(os.path.join(LB, "bt_x_ext.txt"), "ab") as f:
        f.write(b"2345")
    dt2 = wait_for(lambda: os.stat(u("bt_x_ext.txt")).st_size == 5)
    os.remove(os.path.join(LB, "bt_x_ext.txt"))
    dt3 = wait_for(lambda: not os.path.exists(u("bt_x_ext.txt")))
    return f"create {dt:.3f}s, size {dt2:.3f}s, delete {dt3:.3f}s"


def mmap_view_survives_copyup():
    """X3: a mapped view of a lower file stays coherent during copy-up.

    @relation(REQ-COW-06, scope=function)
    """
    # a lower file mapped through the union stays consistent while another handle copies it up
    p = u("many", "f0003.txt")
    orig = open(os.path.join(LA, "many", "f0003.txt"), "rb").read()
    f1 = open(p, "rb")
    m = mmap.mmap(f1.fileno(), 0, access=mmap.ACCESS_READ)
    before = m[:]
    with open(p, "r+b") as f2:
        f2.write(b"Z")
    after = m[:]
    m.close(); f1.close()
    assert before == orig, "mapped view wrong before copy-up"
    assert after[:1] == b"Z" and after[1:] == orig[1:], "mapped view does not show the coherent new data"
    assert open(os.path.join(LA, "many", "f0003.txt"), "rb").read() == orig, "lowerA changed"
    assert open(os.path.join(UP, "many", "f0003.txt"), "rb").read()[:1] == b"Z"
    return "view coherent, lowerA unchanged"


def running_exe_not_swapped():
    """X4: a running program from a lower branch survives a write to its file.

    @relation(REQ-BR-01, scope=function)
    """
    # write to tool.exe while it runs from the union: either refused, or copied up; the lower file never changes
    lower = os.path.join(LA, "tool.exe")
    orig = open(lower, "rb").read()
    proc = subprocess.Popen([u("tool.exe"), "/?"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    note = ""
    try:
        with open(u("tool.exe"), "r+b") as f:
            f.seek(len(orig) - 1)
            f.write(orig[-1:])
        note = "write allowed (copy-up)"
    except OSError as e:
        note = f"write refused (winerror {getattr(e, 'winerror', None)})"
    proc.wait(30)
    assert open(lower, "rb").read() == orig, "lowerA tool.exe changed"
    r = subprocess.run([u("tool.exe")], capture_output=True, timeout=30)
    assert r.returncode == 0
    return note + "; lower unchanged; still runs"


def delete_on_close():
    """X5: FILE_FLAG_DELETE_ON_CLOSE removes a lower file from the union.

    @relation(REQ-DEL-01, scope=function)
    """
    k = ctypes.WinDLL("kernel32", use_last_error=True)
    k.CreateFileW.restype = wintypes.HANDLE
    p = u("b.txt")  # a lower file
    h = k.CreateFileW(p, 0x80000000 | 0x00010000, 7, None, 3, 0x04000000, None)  # GENERIC_READ|DELETE, DELETE_ON_CLOSE
    assert h not in (None, wintypes.HANDLE(-1).value), ctypes.get_last_error()
    assert os.path.exists(p)
    k.CloseHandle(h)
    assert not os.path.exists(p) and "b.txt" not in os.listdir(U)
    assert os.path.exists(os.path.join(LA, "b.txt")) or os.path.exists(os.path.join(LB, "b.txt"))
    return "gone after close, branch file kept"


def case_whiteout():
    """X6: a deleted name created again in another case is listed once, in the new case.

    @relation(REQ-MRG-04, REQ-DEL-03, scope=function)
    """
    os.remove(u("common.txt"))
    assert not os.path.exists(u("COMMON.TXT"))
    with open(u("Common.TXT"), "w") as f:
        f.write("new")
    names = [n for n in os.listdir(U) if n.lower() == "common.txt"]
    assert names == ["Common.TXT"], names
    assert open(u("common.txt")).read() == "new"
    return "listed once with new case"


def rename_lower_dir_nested():
    """X7: rename of a lower folder with a nested tree.

    @relation(REQ-COW-03, scope=function)
    """
    rename_folder(u("sub"), u("bt_sub2"))
    assert not os.path.exists(u("sub"))
    got = sorted(os.listdir(u("bt_sub2")))
    assert got == ["deep", "x.txt", "y.txt"], got
    assert os.listdir(u("bt_sub2", "deep")) == ["d1.txt"]
    assert os.path.isdir(os.path.join(LA, "sub"))
    return "tree complete, lower kept"


def dir_mount_same_state():
    """X8: a drive and a folder mount of one process show the same state.

    @relation(REQ-APP-01, REQ-CLI-02, scope=function)
    """
    mnt = ARGS.mnt
    if not mnt or not os.path.isdir(mnt):
        return "skipped (no dir mount)"
    with open(u("bt_x_shared.txt"), "w") as f:
        f.write("via drive")
    assert open(os.path.join(mnt, "bt_x_shared.txt")).read() == "via drive"
    os.remove(os.path.join(mnt, "bt_x_shared.txt"))
    wait_for(lambda: not os.path.exists(u("bt_x_shared.txt")))
    return "drive and directory mount share one union state"


def write_protected_lower_untouched():
    """X9: no name written through the union appears in a lower branch.

    @relation(REQ-BR-01, scope=function)
    """
    for b in (LA, LB):
        for root, dirs, files in os.walk(b):
            for n in files + dirs:
                assert not n.startswith("bt_x"), os.path.join(root, n)
    return "no bt_x names in the lower branches"


def _fails_with(code, fn, *a):
    """`code` is one Windows error or a tuple of the allowed ones."""
    codes = code if isinstance(code, tuple) else (code,)
    try:
        fn(*a)
    except OSError as e:
        assert e.winerror in codes, f"{a[0] if a else ''}: Windows error {e.winerror}, expected {code}"
        return
    raise AssertionError(f"{a[0] if a else fn.__name__}: no error, expected Windows error {code}")


def _create_file(p, write=False):
    """CreateFileW (OPEN_EXISTING, or CREATE_NEW to write); raises OSError with the Windows error."""
    k = ctypes.WinDLL("kernel32", use_last_error=True)
    k.CreateFileW.restype = wintypes.HANDLE
    k.CreateFileW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD,
                              wintypes.DWORD, wintypes.HANDLE]
    h = k.CreateFileW(p, 0x40000000 if write else 0x80000000, 7, None, 1 if write else 3, 0x80, None)
    if h in (None, wintypes.HANDLE(-1).value):
        e = ctypes.get_last_error()
        raise OSError(0, ctypes.FormatError(e), p, e)
    k.CloseHandle(wintypes.HANDLE(h))


def file_hides_lower_folder():
    """X10: a file in a higher branch hides a lower folder of that name, and all in it.

    @relation(ISSUE-31, REQ-MRG-02, scope=function)
    """
    # made directly in the branches; the watcher makes the lookup cache stale
    os.makedirs(os.path.join(LA, "x10_f", "sub"))
    for rel, text in (("x10_f\\below.txt", "lowerA"), ("x10_f\\sub\\deep.txt", "lowerA")):
        with open(os.path.join(LA, rel), "w") as f:
            f.write(text)
    with open(os.path.join(UP, "x10_f"), "w") as f:
        f.write("upper file")
    os.makedirs(os.path.join(UP, "x10_d"))
    with open(os.path.join(LA, "x10_d"), "w") as f:
        f.write("lowerA file")
    os.makedirs(os.path.join(LB, "x10_d"))
    with open(os.path.join(LB, "x10_d", "in-b.txt"), "w") as f:
        f.write("lowerB")
    wait_for(lambda: os.path.isfile(u("x10_f")) and os.path.isdir(u("x10_d")))
    # below the upper file x10_f: "path not found", as on NTFS for these calls
    for p in (u("x10_f", "below.txt"), u("x10_f", "sub"), u("x10_f", "sub", "deep.txt")):
        _fails_with(3, os.stat, p)
    _fails_with(3, _create_file, u("x10_f", "below.txt"))
    _fails_with(3, os.listdir, u("x10_f", "sub"))
    # x10_d: upper folder, lowerA file, lowerB folder: lowerB does not count
    assert os.listdir(u("x10_d")) == [], os.listdir(u("x10_d"))
    _fails_with(2, os.stat, u("x10_d", "in-b.txt"))
    _fails_with(2, _create_file, u("x10_d", "in-b.txt"))
    # nothing can be changed or copied up through such a path
    _fails_with(2, os.chmod, u("x10_d", "in-b.txt"), 0o444)
    _fails_with(3, os.rename, u("x10_f", "below.txt"), u("bt_x10_moved.txt"))
    _fails_with(3, _create_file, u("x10_f", "sub", "new.txt"), True)
    # directly below the file: a create, a new folder or a rename fails. WinFsp answers these
    # itself, after it asked the union about x10_f only: it gives error 267 (not a folder),
    # where NTFS gives 3. Both mean that nothing is made.
    _fails_with((3, 267), _create_file, u("x10_f", "new.txt"), True)
    _fails_with((3, 267), os.mkdir, u("x10_f", "nd"))
    with open(u("bt_x10_src.txt"), "w") as f:
        f.write("src")
    _fails_with((3, 267), os.rename, u("bt_x10_src.txt"), u("x10_f", "to.txt"))
    assert open(u("bt_x10_src.txt")).read() == "src"
    assert os.listdir(os.path.join(UP, "x10_d")) == [], os.listdir(os.path.join(UP, "x10_d"))
    assert not os.path.exists(os.path.join(UP, "bt_x10_moved.txt"))
    assert open(os.path.join(UP, "x10_f")).read() == "upper file"
    # a new file of the hidden name is an upper file, and it is what the view shows
    with open(u("x10_d", "in-b.txt"), "w") as f:
        f.write("new")
    assert open(u("x10_d", "in-b.txt")).read() == "new"
    assert os.listdir(u("x10_d")) == ["in-b.txt"]
    assert open(os.path.join(LB, "x10_d", "in-b.txt")).read() == "lowerB"
    return "nothing found, listed or changed below a higher file; a new upper file wins"


for name, fn in [
    ("X1 size after append via union (lookup cache)", size_after_write_through_union),
    ("X2 direct lowerB create/grow/delete visible", external_size_change_visible),
    ("X3 mmap view during copy-up", mmap_view_survives_copyup),
    ("X4 running exe from lower", running_exe_not_swapped),
    ("X5 FILE_FLAG_DELETE_ON_CLOSE on a lower file", delete_on_close),
    ("X6 whiteout + re-create with other case", case_whiteout),
    ("X7 rename lower dir with nested tree", rename_lower_dir_nested),
    ("X8 directory mount shares the state", dir_mount_same_state),
    ("X9 lower branches clean", write_protected_lower_untouched),
    ("X10 a higher file hides the lower folder below its name", file_hides_lower_folder),
]:
    check(name, fn)

bad = 0
for n, r, d, _s, _f in results:
    print(f"{r:5} {n}: {d}")
    bad += r != "PASS"
if ARGS.json:
    checks = [{"id": n.split(" ", 1)[0], "title": n.split(" ", 1)[1], "status": r, "detail": d, "seconds": round(s, 3),
               "function": f} for n, r, d, s, f in results]
    with open(ARGS.json, "w", encoding="utf-8") as f:
        json.dump({"checks": checks}, f, ensure_ascii=False, indent=1)
sys.exit(1 if bad else 0)
