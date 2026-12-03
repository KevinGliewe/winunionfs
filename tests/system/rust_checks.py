r"""Checks R1-R6 for the Rust port's own changes (POSIX unlink/rename, the three C++ verifier findings).
Run against a mounted union on a FRESH fixture:

    python -I rust_checks.py <union-root> <lab> [--ntfs-dir <dir>] [--json <out.json>]

<lab> is the work directory that holds branches\ (see make_fixture.py). R5 compares the union
with plain NTFS in --ntfs-dir (default <lab>\ntfs-ref; it must not exist and is removed again).
Prints one line per check and exits 1 if any check failed. --json writes
{"checks": [{"id", "title", "status", "detail", "seconds"}]}.
Changes against the lab copy: the paths come from the command line (the lab version used
%TEMP%\rustlab-ntfs-ref for R5), the --json output (with the name of the check function, for the
StrictDoc test report) and the docstrings with @relation markers. The checks themselves are
unchanged."""
import argparse, ctypes, json, os, sys, threading, time
from ctypes import wintypes

_ap = argparse.ArgumentParser()
_ap.add_argument("union")
_ap.add_argument("lab")
_ap.add_argument("--ntfs-dir", default=None)
_ap.add_argument("--json", default=None)
ARGS = _ap.parse_args()
U, LAB = ARGS.union, ARGS.lab
NTFS_DIR = ARGS.ntfs_dir or os.path.join(LAB, "ntfs-ref")
BR = os.path.join(LAB, "branches")
UP, LA, LB = (os.path.join(BR, x) for x in ("upper", "lowerA", "lowerB"))
META = os.path.join(UP, ".unionfs")
results = []
k32 = ctypes.WinDLL("kernel32", use_last_error=True)
k32.CreateFileW.restype = wintypes.HANDLE
k32.CreateFileW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE]
k32.ReadFile.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD, ctypes.POINTER(wintypes.DWORD), ctypes.c_void_p]
k32.CloseHandle.argtypes = [wintypes.HANDLE]
INVALID = wintypes.HANDLE(-1).value


def check(name, fn):
    t0 = time.perf_counter()
    try:
        results.append((name, "PASS", fn() or "", time.perf_counter() - t0, fn.__name__))
    except Exception as e:  # noqa
        results.append((name, "FAIL", f"{type(e).__name__}: {e}", time.perf_counter() - t0, fn.__name__))


def u(*p):
    return os.path.join(U, *p)


def open_shared(p):
    """GENERIC_READ, share read|write|delete (like most programs that keep a file open)."""
    h = k32.CreateFileW(p, 0x80000000, 7, None, 3, 0, None)
    assert h not in (None, INVALID), f"open failed {ctypes.get_last_error()}"
    return h


def read_handle(h, n=4096):
    buf = ctypes.create_string_buffer(n)
    got = wintypes.DWORD(0)
    assert k32.ReadFile(h, buf, n, ctypes.byref(got), None), ctypes.get_last_error()
    return buf.raw[: got.value]


def posix_delete_upper_open():
    """R1: an open upper file deleted with POSIX semantics.

    @relation(REQ-DEL-06, scope=function)
    """
    p = u("bt_r_posix.txt")
    with open(p, "wb") as f:
        f.write(b"keep me")
    h = open_shared(p)
    try:
        os.remove(p)
        gone_name = not os.path.exists(p) and "bt_r_posix.txt" not in os.listdir(U)
        data = read_handle(h)
        # the name is free again at once: a new file with the same name can be created
        with open(p, "wb") as f:
            f.write(b"new")
        new = open(p, "rb").read()
    finally:
        k32.CloseHandle(h)
    assert gone_name, "name still visible while another handle is open (classic delete-pending)"
    assert data == b"keep me", data
    assert new == b"new", new
    os.remove(p)
    return "name gone at once, open handle still reads the data, name reusable"


def posix_delete_lower_open():
    """R2: an open lower file deleted with POSIX semantics; the whiteout is .unionfs\\b.txt_HIDDEN~.

    @relation(REQ-DEL-06, REQ-FMT-01, REQ-FMT-02, scope=function)
    """
    p = u("b.txt")  # from lowerA
    h = open_shared(p)
    try:
        os.remove(p)
        gone = not os.path.exists(p)
        data = read_handle(h)
    finally:
        k32.CloseHandle(h)
    assert gone, "lower file still visible while open"
    lower = os.path.join(LA, "b.txt") if os.path.exists(os.path.join(LA, "b.txt")) else os.path.join(LB, "b.txt")
    assert data == open(lower, "rb").read()
    assert os.path.exists(os.path.join(META, "b.txt_HIDDEN~")), "no whiteout marker"
    return "whiteout at once, the open handle keeps reading the lower data"


def rename_keeps_dir_case():
    """R3: a rename in a lower-only folder creates the upper folder in the lower case.

    @relation(REQ-COW-04, scope=function)
    """
    # (c): renaming a file inside a lower-only directory must create the upper dir with the lower case
    assert not os.path.exists(os.path.join(UP, "many"))
    os.rename(u("many", "f0001.txt"), u("many", "bt_r_ren.txt"))
    names = [n for n in os.listdir(UP) if n.lower() == "many"]
    assert names == ["many"], f"upper dir created as {names}"
    listed = [n for n in os.listdir(U) if n.lower() == "many"]
    assert listed == ["many"], listed
    return "upper\\many created with the lower case"


def delete_failure_rolls_back_whiteout():
    """R4: a failed upper delete leaves no whiteout; a later delete writes .unionfs\\common.txt_HIDDEN~.

    @relation(REQ-DEL-05, REQ-FMT-02, scope=function)
    """
    # (b): the whiteout is written first; if the upper delete then fails, it must be rolled back
    p = u("common.txt")
    with open(p, "ab") as f:  # copy-up to upper
        f.write(b"+upper")
    up = os.path.join(UP, "common.txt")
    assert os.path.exists(up)
    # a handle on the upper file WITHOUT FILE_SHARE_DELETE: the upper delete in Cleanup must fail.
    # Cleanup cannot return an error to the caller (WinFsp design, same in C++), so os.remove may
    # report success; what counts is the state afterwards.
    blocker = k32.CreateFileW(up, 0x80000000, 1 | 2, None, 3, 0, None)
    assert blocker not in (None, INVALID), ctypes.get_last_error()
    try:
        try:
            os.remove(p)
        except OSError:
            pass
        time.sleep(0.2)
        still = open(p, "rb").read()
        marker = os.path.exists(os.path.join(META, "common.txt_HIDDEN~"))
    finally:
        k32.CloseHandle(blocker)
    assert still.endswith(b"+upper"), still
    assert not marker, "whiteout marker left behind after a failed delete"
    os.remove(p)
    assert not os.path.exists(p)
    assert os.path.exists(os.path.join(META, "common.txt_HIDDEN~"))
    assert os.path.exists(os.path.join(LA, "common.txt"))
    return "failed delete leaves no marker; a later delete writes it and hides the lower file"


class FILE_RENAME_INFO_EX(ctypes.Structure):
    _fields_ = [("Flags", wintypes.DWORD), ("RootDirectory", wintypes.HANDLE), ("FileNameLength", wintypes.DWORD), ("FileName", wintypes.WCHAR * 512)]


def posix_rename(src, dst):
    """SetFileInformationByHandle(FileRenameInfoEx, REPLACE_IF_EXISTS | POSIX_SEMANTICS)."""
    h = k32.CreateFileW(src, 0x00010000 | 0x00100000, 7, None, 3, 0, None)  # DELETE|SYNCHRONIZE
    assert h not in (None, INVALID), ctypes.get_last_error()
    try:
        info = FILE_RENAME_INFO_EX(Flags=1 | 2, RootDirectory=None, FileNameLength=len(dst) * 2, FileName=dst)
        ok = k32.SetFileInformationByHandle(h, 22, ctypes.byref(info), ctypes.sizeof(info))
        return ok, ctypes.get_last_error()
    finally:
        k32.CloseHandle(h)


def rename_over_open_target(d):
    src, dst = os.path.join(d, "bt_r_src.txt"), os.path.join(d, "bt_r_dst.txt")
    out = {}
    for mode in ("os.replace", "posix"):
        with open(src, "wb") as f:
            f.write(b"src")
        with open(dst, "wb") as f:
            f.write(b"dst")
        h = open_shared(dst)
        try:
            if mode == "os.replace":
                try:
                    os.replace(src, dst)
                    ok = True
                except OSError:
                    ok = False
            else:
                ok, _ = posix_rename(src, dst)
            now = open(dst, "rb").read()
            old = read_handle(h)
        finally:
            k32.CloseHandle(h)
        out[mode] = (bool(ok), now, old)
        for x in (src, dst):
            if os.path.exists(x):
                os.remove(x)
    return out


def posix_rename_over_open_target():
    """R5: os.replace and a POSIX rename onto an open file behave as on NTFS.

    @relation(REQ-COW-07, scope=function)
    """
    ntfs_dir = NTFS_DIR
    os.makedirs(ntfs_dir, exist_ok=True)
    try:
        ref = rename_over_open_target(ntfs_dir)
    finally:
        os.rmdir(ntfs_dir)
    got = rename_over_open_target(U)
    assert got == ref, f"union {got} != NTFS {ref}"
    return f"same as NTFS: os.replace ok={got['os.replace'][0]}, POSIX rename ok={got['posix'][0]} (open handle keeps {got['posix'][2]!r})"


def concurrent_rename_and_stat():
    """R6: folder renames while 4 threads list and stat below them.

    @relation(REQ-APP-07, scope=function)
    """
    # (a) is a compile-time property in Rust; this only exercises the code path (rename while
    # other threads stat/open names below the renamed directory)
    os.makedirs(u("bt_r_dir", "in"), exist_ok=True)
    for i in range(20):
        with open(u("bt_r_dir", "in", f"f{i}.txt"), "w") as f:
            f.write(str(i))
    stop = threading.Event()
    errors = []

    stats = [0]

    def worker():
        while not stop.is_set():
            for base in ("bt_r_dir", "bt_r_dir2"):
                try:
                    for n in os.listdir(u(base, "in")):
                        os.stat(u(base, "in", n))
                        stats[0] += 1
                except FileNotFoundError:
                    pass
                except OSError as e:
                    errors.append(e)
            # a pause between passes, so the renamer gets windows with no handle open below the
            # folder (a rename is refused while one is, as on NTFS). Measured on 2026-12-03: with
            # 1 to 5 ms nearly every rename was refused (0 of about 190 in 3 s), with 20 ms
            # about half went through.
            time.sleep(0.02)

    ts = [threading.Thread(target=worker, daemon=True) for _ in range(4)]
    for t in ts:
        t.start()
    # renames until WANT went through or the time is up: a count of tries made the check pass
    # with 1 to 6 renames, and fail now and then with 0 on a busy machine
    want, limit = 20, 20.0
    cur, done, refused = "bt_r_dir", 0, 0
    t0 = time.perf_counter()
    try:
        while done < want and time.perf_counter() - t0 < limit:
            nxt = "bt_r_dir2" if cur == "bt_r_dir" else "bt_r_dir"
            try:
                os.rename(u(cur), u(nxt))
                cur = nxt
                done += 1
            except PermissionError:
                refused += 1  # a worker has a file in it open (NTFS refuses this too): try again later
            time.sleep(0.002)
    finally:
        stop.set()
        for t in ts:
            t.join()
    secs = time.perf_counter() - t0
    assert os.path.isdir(u(cur)) and not os.path.exists(u("bt_r_dir2" if cur == "bt_r_dir" else "bt_r_dir")), "directory not where the last rename put it"
    assert sorted(os.listdir(u(cur, "in"))) == sorted(f"f{i}.txt" for i in range(20))
    assert not errors, errors[:3]
    assert stats[0] > 0, "the workers did not stat anything"
    assert done >= want, f"only {done} of {want} renames went through in {secs:.1f} s ({refused} refused)"
    return f"{done} renames done in {secs:.1f} s ({refused} refused while a file inside was open), {stats[0]} stats by 4 threads, tree intact"


for name, fn in [
    ("R1 POSIX delete of an open upper file", posix_delete_upper_open),
    ("R2 POSIX delete of an open lower file", posix_delete_lower_open),
    ("R3 rename keeps the lower directory name case (verifier fix c)", rename_keeps_dir_case),
    ("R4 whiteout first, rolled back on a failed delete (verifier fix b)", delete_failure_rolls_back_whiteout),
    ("R5 POSIX rename over an open target", posix_rename_over_open_target),
    ("R6 renames under concurrent stat (verifier finding a)", concurrent_rename_and_stat),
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
