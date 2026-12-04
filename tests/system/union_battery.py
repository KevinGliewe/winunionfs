#!/usr/bin/env python3
r"""Shared, approach-neutral test battery for the Windows union file system lab.

    python union_battery.py --union <merged dir or drive root> --lab <lab dir> --label <text> --out <json>
        [--upper <dir> | --upper-is-union] [--remount-cmd "<cmd>"]
        [--settle-seconds 2] [--live-timeout 30] [--timeout 120]
        [--only ID,ID] [--skip ID,ID] [--no-perf] [--list]

Branch priority: upper > lowerA > lowerB.  Fixture: make_fixture.py (read <lab>/branches/MANIFEST.json).
Each test runs in its own child process with a timeout.  Standard library only.  See README.md.
"""
import argparse
import ctypes
import hashlib
import json
import mmap
import msvcrt
import os
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import time
import traceback
from ctypes import wintypes
from datetime import datetime

BATTERY_VERSION = "1.0"


class Fail(Exception):
    pass


class Skip(Exception):
    pass


TESTS = []  # list of (id, group, title, func)


def test(tid, group, title):
    def deco(f):
        TESTS.append((tid, group, title, f))
        return f
    return deco


# --------------------------------------------------------------------------- context / state

class Ctx:
    def __init__(self, d):
        self.d = d
        self.union = d["union"]
        self.lab = d["lab"]
        self.upper = d["upper"]
        self.upper_is_union = d["upper_is_union"]
        self.branches = os.path.join(self.lab, "branches")
        self.lowerA = os.path.join(self.branches, "lowerA")
        self.lowerB = os.path.join(self.branches, "lowerB")
        self.settle = float(d["settle"])
        self.live_timeout = float(d["live_timeout"])
        self.remount_cmd = d.get("remount_cmd")
        self.work = d["work"]
        self.baseline = os.path.join(self.lab, "baseline-perf")
        with open(os.path.join(self.branches, "MANIFEST.json"), encoding="utf-8") as f:
            self.manifest = json.load(f)
        self.notes = []
        self.perf = {}

    @staticmethod
    def _j(root, rel):
        return os.path.join(root, *rel.split("/")) if rel else root

    def U(self, rel=""):
        return self._j(self.union, rel)

    def A(self, rel=""):
        return self._j(self.lowerA, rel)

    def B(self, rel=""):
        return self._j(self.lowerB, rel)

    def UP(self, rel=""):
        return self._j(self.upper, rel)

    def br(self, name, rel=""):
        return {"lowerA": self.A, "lowerB": self.B, "upper": self.UP}[name](rel)

    def note(self, s):
        self.notes.append(s)

    # state shared between tests (sequential, so a simple read-modify-write is fine)
    def _state_path(self):
        return os.path.join(self.work, "state.json")

    def state(self):
        try:
            with open(self._state_path(), encoding="utf-8") as f:
                return json.load(f)
        except (OSError, ValueError):
            return {"ledits": [], "expect": {}, "snapshot": None}

    def save_state(self, st):
        tmp = self._state_path() + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(st, f, ensure_ascii=False, indent=1)
        os.replace(tmp, self._state_path())

    def record_ledit(self, branch, rel, action):
        st = self.state()
        st["ledits"].append({"branch": branch, "path": rel, "action": action})
        self.save_state(st)

    def expect(self, rel, data=None, absent=False):
        """Remember the union state a later remount (D5) must preserve."""
        st = self.state()
        if absent:
            st["expect"][rel] = {"absent": True}
        else:
            st["expect"][rel] = {"sha256": hashlib.sha256(data).hexdigest(), "size": len(data)}
        self.save_state(st)


# --------------------------------------------------------------------------- helpers

def rb(p):
    with open(p, "rb") as f:
        return f.read()


def wb(p, data):
    with open(p, "wb") as f:
        f.write(data)


def sha_file(p, bufsize=1 << 20):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        while True:
            c = f.read(bufsize)
            if not c:
                break
            h.update(c)
    return h.hexdigest()


def short(b, n=60):
    if isinstance(b, bytes) and len(b) > n:
        return repr(b[:n]) + f"...({len(b)} bytes)"
    return repr(b)


def eventually(fn, timeout, interval=0.1):
    """Call fn() -> (ok, seen) until ok or timeout.  OSError counts as not ok."""
    t0 = time.perf_counter()
    while True:
        try:
            ok, seen = fn()
        except OSError as e:
            ok, seen = False, f"{type(e).__name__}: {e}"
        el = time.perf_counter() - t0
        if ok or el >= timeout:
            return ok, seen, el
        time.sleep(interval)


def _cmp_file(p, data):
    try:
        b = rb(p)
    except FileNotFoundError:
        return False, "missing"
    return b == data, short(b)


def _listdir_ci(d):
    return {n.lower() for n in os.listdir(d)}


def winner(ctx, rel):
    for b in ("upper", "lowerA", "lowerB"):
        if rel in ctx.manifest[b]:
            return b
    return None


def check_union_bytes(ctx, rel, data, timeout=None):
    ok, seen, _ = eventually(lambda: _cmp_file(ctx.U(rel), data), ctx.settle if timeout is None else timeout)
    if not ok:
        raise Fail(f"union {rel}: expected {short(data)}, saw {seen}")


def check_union_branch_content(ctx, rel, branch):
    exp = ctx.manifest[branch][rel]["sha256"]
    p = ctx.U(rel)
    if not os.path.exists(p):
        raise Fail(f"union {rel}: missing (expected the {branch} version)")
    got = sha_file(p)
    if got != exp:
        seen = rb(p)[:60]
        want = rb(ctx.br(branch, rel))[:60]
        raise Fail(f"union {rel}: expected {branch} content {want!r}, saw {seen!r}")


def check_upper_bytes(ctx, rel, data):
    if ctx.upper_is_union:
        return
    ok, seen, _ = eventually(lambda: _cmp_file(ctx.UP(rel), data), ctx.settle)
    if not ok:
        raise Fail(f"upper {rel}: expected {short(data)}, saw {seen}")


def check_upper_exists(ctx, rel, isdir=False):
    if ctx.upper_is_union:
        return
    f = os.path.isdir if isdir else os.path.isfile
    ok, seen, _ = eventually(lambda: (f(ctx.UP(rel)), "missing"), ctx.settle)
    if not ok:
        raise Fail(f"upper {rel}: expected {'directory' if isdir else 'file'}, missing")


def check_not_in_lowers(ctx, rel):
    for name in ("lowerA", "lowerB"):
        if os.path.lexists(ctx.br(name, rel)):
            raise Fail(f"{rel} appeared in read-only branch {name}")


def check_lower_intact(ctx, branch, rel):
    p = ctx.br(branch, rel)
    if not os.path.isfile(p):
        raise Fail(f"{branch}/{rel} is gone from the read-only branch")
    if sha_file(p) != ctx.manifest[branch][rel]["sha256"]:
        raise Fail(f"{branch}/{rel} content changed in the read-only branch")


def check_union_absent(ctx, rel, timeout=None):
    parent, name = os.path.split(ctx.U(rel))

    def probe():
        ex = os.path.lexists(ctx.U(rel))
        listed = name.lower() in _listdir_ci(parent) if os.path.isdir(parent) else False
        return (not ex and not listed), f"exists={ex} listed={listed}"
    ok, seen, _ = eventually(probe, ctx.settle if timeout is None else timeout)
    if not ok:
        raise Fail(f"union {rel}: expected gone, saw {seen}")


def ext_path(p):
    p = os.path.abspath(p)
    if p.startswith("\\\\?\\"):
        return p
    if p.startswith("\\\\"):
        return "\\\\?\\UNC\\" + p[2:]
    return "\\\\?\\" + p


# --------------------------------------------------------------------------- Win32 via ctypes

class OVERLAPPED(ctypes.Structure):
    _fields_ = [("Internal", ctypes.c_size_t), ("InternalHigh", ctypes.c_size_t),
                ("Offset", wintypes.DWORD), ("OffsetHigh", wintypes.DWORD), ("hEvent", wintypes.HANDLE)]


_K32 = None
INVALID_HANDLE = ctypes.c_void_p(-1).value


def k32():
    global _K32
    if _K32 is None:
        k = ctypes.WinDLL("kernel32", use_last_error=True)
        k.CreateFileW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p,
                                  wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE]
        k.CreateFileW.restype = wintypes.HANDLE
        k.CloseHandle.argtypes = [wintypes.HANDLE]
        k.CloseHandle.restype = wintypes.BOOL
        k.CreateEventW.argtypes = [ctypes.c_void_p, wintypes.BOOL, wintypes.BOOL, wintypes.LPCWSTR]
        k.CreateEventW.restype = wintypes.HANDLE
        k.ResetEvent.argtypes = [wintypes.HANDLE]
        k.ResetEvent.restype = wintypes.BOOL
        k.ReadDirectoryChangesW.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD, wintypes.BOOL,
                                            wintypes.DWORD, ctypes.POINTER(wintypes.DWORD),
                                            ctypes.POINTER(OVERLAPPED), ctypes.c_void_p]
        k.ReadDirectoryChangesW.restype = wintypes.BOOL
        k.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
        k.WaitForSingleObject.restype = wintypes.DWORD
        k.GetOverlappedResult.argtypes = [wintypes.HANDLE, ctypes.POINTER(OVERLAPPED),
                                          ctypes.POINTER(wintypes.DWORD), wintypes.BOOL]
        k.GetOverlappedResult.restype = wintypes.BOOL
        k.CancelIoEx.argtypes = [wintypes.HANDLE, ctypes.POINTER(OVERLAPPED)]
        k.CancelIoEx.restype = wintypes.BOOL
        _K32 = k
    return _K32


def bad_handle(h):
    return h is None or h == 0 or h == INVALID_HANDLE


def rdcw_watch(dirpath, action, expect_name, wait_s):
    """Watch dirpath (non-recursive) with ReadDirectoryChangesW, run action(), wait for expect_name.
    Returns (seen, names, seconds_after_action)."""
    k = k32()
    h = k.CreateFileW(dirpath, 0x0001, 0x7, None, 3, 0x02000000 | 0x40000000, None)
    if bad_handle(h):
        raise Fail(f"cannot open a directory handle on {dirpath}: winerror {ctypes.get_last_error()}")
    ev = k.CreateEventW(None, True, False, None)
    buf = ctypes.create_string_buffer(65536)
    ov = OVERLAPPED()
    pending = [False]
    names = []

    def issue():
        ctypes.memset(ctypes.byref(ov), 0, ctypes.sizeof(ov))
        ov.hEvent = ev
        k.ResetEvent(ev)
        ok = k.ReadDirectoryChangesW(h, ctypes.addressof(buf), len(buf), False, 0x1 | 0x2 | 0x8 | 0x10,
                                     None, ctypes.byref(ov), None)
        if not ok:
            e = ctypes.get_last_error()
            if e != 997:
                raise Fail(f"ReadDirectoryChangesW refused on the union: winerror {e}")
        pending[0] = True

    try:
        issue()
        action()
        t0 = time.perf_counter()
        while time.perf_counter() - t0 < wait_s:
            r = k.WaitForSingleObject(ev, 200)
            if r != 0:
                continue
            n = wintypes.DWORD()
            pending[0] = False
            if not k.GetOverlappedResult(h, ctypes.byref(ov), ctypes.byref(n), False):
                raise Fail(f"GetOverlappedResult failed: winerror {ctypes.get_last_error()}")
            raw = buf.raw[:n.value]
            if n.value == 0:
                names.append("<overflow>")
            off = 0
            while raw and off < len(raw):
                nxt, act, ln = struct.unpack_from("<III", raw, off)
                names.append(raw[off + 12: off + 12 + ln].decode("utf-16-le", "replace"))
                if nxt == 0:
                    break
                off += nxt
            if any(x.lower() == expect_name.lower() for x in names):
                return True, names, time.perf_counter() - t0
            issue()
        return False, names, time.perf_counter() - t0
    finally:
        if pending[0]:
            k.CancelIoEx(h, ctypes.byref(ov))
            n = wintypes.DWORD()
            k.GetOverlappedResult(h, ctypes.byref(ov), ctypes.byref(n), True)
        k.CloseHandle(h)
        k.CloseHandle(ev)


# =========================================================================== M group (read side)

@test("M1", "M", "merged listing of the root")
def t_m1(ctx):
    """Every name of the root in any branch is listed once; .unionfs is not listed.

    @relation(REQ-MRG-01, REQ-FMT-01, scope=function)
    """
    expected = set()
    for b in ("upper", "lowerA", "lowerB"):
        for rel in ctx.manifest[b]:
            expected.add(rel.split("/")[0])
    seen = os.listdir(ctx.U())
    low = [n.lower() for n in seen]
    dups = sorted({n for n in low if low.count(n) > 1})
    missing = sorted(n for n in expected if n.lower() not in low)
    exp_low = {n.lower() for n in expected}
    sysnames = {"system volume information", "$recycle.bin"}
    sys_seen = [n for n in seen if n.lower() in sysnames]
    if sys_seen:
        ctx.note(f"ignored volume system folders {sys_seen}")
    extra = sorted(n for n in seen if n.lower() not in exp_low and n.lower() not in sysnames)
    extra_bt = [n for n in extra if n.lower().startswith("bt_")]
    extra_other = [n for n in extra if not n.lower().startswith("bt_")]
    case_diff = sorted(n for n in expected if n not in seen and n.lower() in low)
    ctx.note(f"{len(seen)} entries, expected {len(expected)}")
    if case_diff:
        ctx.note(f"name case differs: {case_diff}")
    if extra_bt:
        ctx.note(f"leftover bt_ entries from an earlier run: {extra_bt}")
    errs = []
    if missing:
        errs.append(f"missing {missing}")
    if dups:
        errs.append(f"duplicates {dups}")
    if extra_other:
        errs.append(f"unexpected entries {extra_other[:20]}")
    if errs:
        raise Fail("; ".join(errs))


@test("M2", "M", "first branch wins (common.txt, sub/x.txt = lowerA)")
def t_m2(ctx):
    """The first branch wins: lowerA over lowerB, upper over both.

    @relation(REQ-MRG-02, REQ-CLI-01, scope=function)
    """
    check_union_branch_content(ctx, "common.txt", "lowerA")
    check_union_branch_content(ctx, "sub/x.txt", "lowerA")
    check_union_branch_content(ctx, "u.txt", "upper")


@test("M3", "M", "sub-directory merge (sub = x.txt, y.txt, deep/)")
def t_m3(ctx):
    """sub/ merges lowerA and lowerB, also one level deeper.

    @relation(REQ-MRG-01, REQ-MRG-03, scope=function)
    """
    seen = sorted(os.listdir(ctx.U("sub")), key=str.lower)
    exp = ["deep", "x.txt", "y.txt"]
    if [s.lower() for s in seen] != exp:
        raise Fail(f"sub: expected {exp}, saw {seen}")
    if not os.path.isdir(ctx.U("sub/deep")):
        raise Fail("sub/deep is not a directory")
    deep = os.listdir(ctx.U("sub/deep"))
    if [d.lower() for d in deep] != ["d1.txt"]:
        raise Fail(f"sub/deep: expected ['d1.txt'], saw {deep}")
    check_union_branch_content(ctx, "sub/y.txt", "lowerB")
    check_union_branch_content(ctx, "sub/deep/d1.txt", "lowerA")


@test("M4", "M", "case-insensitive open (casefile.txt)")
def t_m4(ctx):
    """A name opens in any case.

    @relation(REQ-MRG-04, scope=function)
    """
    exp = rb(ctx.A("CaseFile.TXT"))
    for n in ("casefile.txt", "CASEFILE.TXT", "CaseFile.TXT"):
        try:
            got = rb(ctx.U(n))
        except OSError as e:
            raise Fail(f"open {n}: {type(e).__name__}: {e}")
        if got != exp:
            raise Fail(f"{n}: expected {short(exp)}, saw {short(got)}")


@test("M5", "M", "unicode and space names")
def t_m5(ctx):
    """Unicode and space names are listed exactly and read the right bytes.

    @relation(REQ-MRG-05, scope=function)
    """
    names = ["name with spaces.txt", "ünïcödé-名前.txt"]
    listing = os.listdir(ctx.U())
    for n in names:
        if n not in listing:
            raise Fail(f"{n!r} not in the root listing (exact name)")
        check_union_branch_content(ctx, n, "lowerA")


@test("M6", "M", "big.bin read, SHA-256 matches")
def t_m6(ctx):
    """A large file reads with the right SHA-256.

    @relation(REQ-MRG-05, scope=function)
    """
    t0 = time.perf_counter()
    got = sha_file(ctx.U("big.bin"))
    el = time.perf_counter() - t0
    if got != ctx.manifest["lowerA"]["big.bin"]["sha256"]:
        raise Fail("big.bin SHA-256 differs from the manifest")
    mb = ctx.manifest["lowerA"]["big.bin"]["size"] / 1048576
    ctx.note(f"{mb:.0f} MB in {el:.2f}s")


@test("M7", "M", "tool.exe runs from the union")
def t_m7(ctx):
    """A program starts from the union.

    @relation(REQ-APP-04, scope=function)
    """
    r = subprocess.run([ctx.U("tool.exe")], capture_output=True, timeout=60)
    out = r.stdout.decode("cp850", "replace").strip()
    if r.returncode != 0 or not out:
        raise Fail(f"expected exit 0 and output, saw exit {r.returncode}, stdout {out[:80]!r}, "
                   f"stderr {r.stderr[:80]!r}")
    ctx.note(f"output {out[:60]!r}")


@test("M8", "M", "zero-byte file")
def t_m8(ctx):
    """An empty file reads as 0 bytes.

    @relation(REQ-MRG-05, scope=function)
    """
    p = ctx.U("empty.dat")
    if not os.path.isfile(p):
        raise Fail("empty.dat missing")
    if os.stat(p).st_size != 0 or rb(p) != b"":
        raise Fail(f"empty.dat: expected 0 bytes, saw size {os.stat(p).st_size}")


@test("M9", "M", "many/ lists exactly 1000 entries")
def t_m9(ctx):
    """A folder merged from two branches lists exactly its 1000 names.

    @relation(REQ-MRG-01, scope=function)
    """
    exp = {r.split("/")[1] for b in ("lowerA", "lowerB") for r in ctx.manifest[b] if r.startswith("many/")}
    seen = os.listdir(ctx.U("many"))
    if len(seen) != len(exp) or set(seen) != exp:
        miss = sorted(exp - set(seen))[:5]
        extra = sorted(set(seen) - exp)[:5]
        raise Fail(f"expected {len(exp)} entries, saw {len(seen)} (missing e.g. {miss}, extra e.g. {extra})")


@test("M10", "M", "stat sizes and types match the winning branch")
def t_m10(ctx):
    """Size and type come from the winning branch (stat and listing).

    @relation(REQ-MRG-02, scope=function)
    """
    errs = []
    for rel in ("a.txt", "b.txt", "common.txt", "u.txt", "sub/x.txt", "sub/y.txt", "empty.dat", "big.bin",
                "onlyB/z.txt", "many/g0499.txt"):
        b = winner(ctx, rel)
        exp = ctx.manifest[b][rel]["size"]
        st = os.stat(ctx.U(rel))
        if st.st_size != exp or not stat.S_ISREG(st.st_mode):
            errs.append(f"{rel}: expected file of {exp} bytes, saw mode {oct(st.st_mode)} size {st.st_size}")
    for d in ("sub", "onlyB", "many", "docs", "sub/deep"):
        if not os.path.isdir(ctx.U(d)):
            errs.append(f"{d} is not a directory")
    # directory enumeration sizes (FindFirstFile data) must agree too
    for e in os.scandir(ctx.U()):
        if e.name in ("a.txt", "common.txt", "b.txt", "big.bin"):
            exp = ctx.manifest[winner(ctx, e.name)][e.name]["size"]
            if e.stat().st_size != exp:
                errs.append(f"scandir {e.name}: size {e.stat().st_size}, expected {exp}")
    if errs:
        raise Fail("; ".join(errs[:6]))


# =========================================================================== W group (writes)

@test("W1", "W", "new file lands in upper only")
def t_w1(ctx):
    """A new file lands in upper only.

    @relation(REQ-BR-02, scope=function)
    """
    data = b"bt new file W1\n"
    wb(ctx.U("bt_new.txt"), data)
    check_union_bytes(ctx, "bt_new.txt", data)
    check_upper_bytes(ctx, "bt_new.txt", data)
    check_not_in_lowers(ctx, "bt_new.txt")
    ctx.expect("bt_new.txt", data)


@test("W2", "W", "append to a.txt (copy-up)")
def t_w2(ctx):
    """An append copies the lower file up first.

    @relation(REQ-COW-01, REQ-MRG-02, scope=function)
    """
    old = rb(ctx.A("a.txt"))
    add = b"appended by bt W2\n"
    with open(ctx.U("a.txt"), "ab") as f:
        f.write(add)
    check_union_bytes(ctx, "a.txt", old + add)
    check_upper_bytes(ctx, "a.txt", old + add)
    check_lower_intact(ctx, "lowerA", "a.txt")
    ctx.expect("a.txt", old + add)


@test("W3", "W", "in-place overwrite in the middle of inplace.dat")
def t_w3(ctx):
    """A write in the middle copies the whole file up first.

    @relation(REQ-COW-01, scope=function)
    """
    old = rb(ctx.A("inplace.dat"))
    with open(ctx.U("inplace.dat"), "r+b") as f:
        f.seek(5000)
        f.write(b"BT_W3")
    exp = old[:5000] + b"BT_W3" + old[5005:]
    check_union_bytes(ctx, "inplace.dat", exp)
    check_upper_bytes(ctx, "inplace.dat", exp)
    check_lower_intact(ctx, "lowerA", "inplace.dat")
    ctx.expect("inplace.dat", exp)


@test("W4", "W", "truncate and rewrite trunc.txt")
def t_w4(ctx):
    """Truncate and rewrite of a lower file.

    @relation(REQ-COW-01, REQ-MRG-02, scope=function)
    """
    new = b"rewritten by bt W4\n"
    with open(ctx.U("trunc.txt"), "r+b") as f:
        f.truncate(0)
        f.write(new)
    check_union_bytes(ctx, "trunc.txt", new)
    if os.stat(ctx.U("trunc.txt")).st_size != len(new):
        raise Fail(f"trunc.txt size {os.stat(ctx.U('trunc.txt')).st_size}, expected {len(new)}")
    check_upper_bytes(ctx, "trunc.txt", new)
    check_lower_intact(ctx, "lowerA", "trunc.txt")
    ctx.expect("trunc.txt", new)


@test("W5", "W", "atomic save of atomic.txt (temp + os.replace)")
def t_w5(ctx):
    """Atomic save (temp file + os.replace) over a lower file.

    @relation(REQ-COW-02, scope=function)
    """
    new = b"atomically saved by bt W5\n"
    tmp = ctx.U("bt_atomic.tmp")
    with open(tmp, "wb") as f:
        f.write(new)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, ctx.U("atomic.txt"))
    check_union_bytes(ctx, "atomic.txt", new)
    check_union_absent(ctx, "bt_atomic.tmp")
    check_upper_bytes(ctx, "atomic.txt", new)
    check_lower_intact(ctx, "lowerA", "atomic.txt")
    check_not_in_lowers(ctx, "bt_atomic.tmp")
    ctx.expect("atomic.txt", new)


@test("W6", "W", "mkdir with nested files")
def t_w6(ctx):
    """New nested folders and files land in upper only.

    @relation(REQ-BR-02, scope=function)
    """
    os.makedirs(ctx.U("bt_newdir/n1/n2"))
    files = {"bt_newdir/f0.txt": b"f0 W6\n", "bt_newdir/n1/f1.txt": b"f1 W6\n", "bt_newdir/n1/n2/f2.txt": b"f2 W6\n"}
    for rel, data in files.items():
        wb(ctx.U(rel), data)
    for rel, data in files.items():
        check_union_bytes(ctx, rel, data)
        check_upper_bytes(ctx, rel, data)
        ctx.expect(rel, data)
    if sorted(os.listdir(ctx.U("bt_newdir"))) != ["f0.txt", "n1"]:
        raise Fail(f"bt_newdir listing {os.listdir(ctx.U('bt_newdir'))}")
    check_not_in_lowers(ctx, "bt_newdir")


@test("W7", "W", "rename ren_me.txt")
def t_w7(ctx):
    """Rename of a lower file.

    @relation(REQ-COW-03, scope=function)
    """
    data = rb(ctx.A("ren_me.txt"))
    os.rename(ctx.U("ren_me.txt"), ctx.U("bt_renamed.txt"))
    check_union_absent(ctx, "ren_me.txt")
    check_union_bytes(ctx, "bt_renamed.txt", data)
    check_upper_bytes(ctx, "bt_renamed.txt", data)
    check_lower_intact(ctx, "lowerA", "ren_me.txt")
    check_not_in_lowers(ctx, "bt_renamed.txt")
    ctx.expect("ren_me.txt", absent=True)
    ctx.expect("bt_renamed.txt", data)


@test("W8", "W", "rename the directory ren_dir (with inner/)")
def t_w8(ctx):
    """Rename of a lower folder with a sub-folder.

    @relation(REQ-COW-03, scope=function)
    """
    r1, r2 = rb(ctx.A("ren_dir/r1.txt")), rb(ctx.A("ren_dir/inner/r2.txt"))
    try:
        os.rename(ctx.U("ren_dir"), ctx.U("bt_ren_dir"))
    except PermissionError as e:
        if getattr(e, "winerror", None) != 5:
            raise
        # ISSUE-29: name the likely cause (an addition of WinUnionFs to the lab battery)
        raise Fail(f"{e} -- likely cause: another program (an editor, an indexer, a virus scanner) had a file "
                   "or folder open below this folder in the upper branch (see ISSUE-29 and ISSUE-30)")
    check_union_absent(ctx, "ren_dir")
    check_union_bytes(ctx, "bt_ren_dir/r1.txt", r1)
    check_union_bytes(ctx, "bt_ren_dir/inner/r2.txt", r2)
    if sorted(os.listdir(ctx.U("bt_ren_dir")), key=str.lower) != ["inner", "r1.txt"]:
        raise Fail(f"bt_ren_dir listing {os.listdir(ctx.U('bt_ren_dir'))}")
    check_upper_bytes(ctx, "bt_ren_dir/inner/r2.txt", r2)
    check_lower_intact(ctx, "lowerA", "ren_dir/r1.txt")
    check_lower_intact(ctx, "lowerA", "ren_dir/inner/r2.txt")
    check_not_in_lowers(ctx, "bt_ren_dir")
    ctx.expect("ren_dir", absent=True)
    ctx.expect("bt_ren_dir/r1.txt", r1)
    ctx.expect("bt_ren_dir/inner/r2.txt", r2)


@test("W9", "W", "change one byte of big.bin (copy-up time)")
def t_w9(ctx):
    """One changed byte copies the whole large file up.

    @relation(REQ-COW-01, scope=function)
    """
    size = ctx.manifest["lowerA"]["big.bin"]["size"]
    off = size // 2
    with open(ctx.A("big.bin"), "rb") as f:
        f.seek(off)
        orig = f.read(1)[0]
    newb = bytes([orig ^ 0xFF])
    t0 = time.perf_counter()
    with open(ctx.U("big.bin"), "r+b") as f:
        f.seek(off)
        f.write(newb)
    el = time.perf_counter() - t0
    ctx.perf["W9_copyup_seconds"] = round(el, 3)
    ctx.note(f"open+write+close took {el:.2f}s")
    # expected hash: lowerA content with that one byte changed
    h = hashlib.sha256()
    with open(ctx.A("big.bin"), "rb") as f:
        h.update(f.read(off))
        f.read(1)
        h.update(newb)
        while True:
            c = f.read(1 << 20)
            if not c:
                break
            h.update(c)
    exp = h.hexdigest()
    ok, seen, _ = eventually(lambda: (sha_file(ctx.U("big.bin")) == exp, "different hash"), ctx.settle)
    if not ok:
        raise Fail("union big.bin: expected the original with one byte changed, saw a different SHA-256")
    if not ctx.upper_is_union:
        ok, seen, _ = eventually(lambda: (sha_file(ctx.UP("big.bin")) == exp, "different hash"), ctx.settle)
        if not ok:
            raise Fail(f"upper big.bin: expected the full modified copy, saw {seen}")
    check_lower_intact(ctx, "lowerA", "big.bin")
    st = ctx.state()
    st["expect"]["big.bin"] = {"sha256": exp, "size": size}
    ctx.save_state(st)


@test("W10", "W", "set mtime and read-only attribute on attrs.txt, then clear")
def t_w10(ctx):
    """Set and clear the write time and the read-only attribute of a lower file.

    @relation(REQ-COW-05, scope=function)
    """
    p = ctx.U("attrs.txt")
    la = ctx.A("attrs.txt")
    lst = os.stat(la)
    target = 978350400  # 2001-01-01 12:00 UTC
    os.utime(p, (target, target))
    st = os.stat(p)
    if abs(st.st_mtime - target) > 2:
        raise Fail(f"mtime: expected {target}, saw {st.st_mtime}")
    os.chmod(p, stat.S_IREAD)
    st = os.stat(p)
    if not st.st_file_attributes & stat.FILE_ATTRIBUTE_READONLY:
        raise Fail("read-only attribute not visible after chmod")
    try:
        with open(p, "ab") as f:
            f.write(b"x")
        writable = True
    except PermissionError:
        writable = False
    if writable:
        raise Fail("file with the read-only attribute could still be opened for writing")
    os.chmod(p, stat.S_IREAD | stat.S_IWRITE)
    st = os.stat(p)
    if st.st_file_attributes & stat.FILE_ATTRIBUTE_READONLY:
        raise Fail("read-only attribute still set after clearing it")
    if abs(st.st_mtime - target) > 2:
        raise Fail(f"mtime changed by the attribute change: expected {target}, saw {st.st_mtime}")
    with open(p, "rb") as f:
        if f.read() != rb(la):
            raise Fail("attrs.txt content changed")
    if not ctx.upper_is_union:
        ok, seen, _ = eventually(lambda: (abs(os.stat(ctx.UP("attrs.txt")).st_mtime - target) <= 2, "other mtime"),
                                 ctx.settle)
        if not ok:
            raise Fail(f"upper attrs.txt: expected a copy with mtime {target}, saw {seen}")
    lst2 = os.stat(la)
    if lst2.st_mtime_ns != lst.st_mtime_ns or lst2.st_file_attributes != lst.st_file_attributes:
        raise Fail("lowerA/attrs.txt mtime or attributes changed")
    check_lower_intact(ctx, "lowerA", "attrs.txt")


# =========================================================================== D group (deletes)

@test("D1", "D", "delete del_me.txt (lowerA) and del_me_b.txt (lowerB)")
def t_d1(ctx):
    """Deleted lower files (lowerA and lowerB) disappear; the branches keep them.

    @relation(REQ-DEL-01, scope=function)
    """
    os.remove(ctx.U("del_me.txt"))
    os.remove(ctx.U("del_me_b.txt"))
    check_union_absent(ctx, "del_me.txt")
    check_union_absent(ctx, "del_me_b.txt")
    check_lower_intact(ctx, "lowerA", "del_me.txt")
    check_lower_intact(ctx, "lowerB", "del_me_b.txt")
    ctx.expect("del_me.txt", absent=True)
    ctx.expect("del_me_b.txt", absent=True)


@test("D2", "D", "delete the merged directory del_dir recursively")
def t_d2(ctx):
    """Recursive delete of a folder merged from two branches.

    @relation(REQ-DEL-02, scope=function)
    """
    shutil.rmtree(ctx.U("del_dir"))
    check_union_absent(ctx, "del_dir")
    check_lower_intact(ctx, "lowerA", "del_dir/f1.txt")
    check_lower_intact(ctx, "lowerA", "del_dir/f2.txt")
    check_lower_intact(ctx, "lowerB", "del_dir/f3.txt")
    ctx.expect("del_dir", absent=True)


@test("D3", "D", "re-create del_me.txt: old text must not come back")
def t_d3(ctx):
    """A deleted file created again shows only the new content.

    @relation(REQ-DEL-03, scope=function)
    """
    if os.path.exists(ctx.U("del_me.txt")):
        ctx.note("del_me.txt was still present (D1 failed?); deleting it first")
        os.remove(ctx.U("del_me.txt"))
    new = b"re-created by bt D3\n"
    wb(ctx.U("del_me.txt"), new)
    check_union_bytes(ctx, "del_me.txt", new)
    time.sleep(min(ctx.settle, 1.0))
    check_union_bytes(ctx, "del_me.txt", new)
    names = [n for n in os.listdir(ctx.U()) if n.lower() == "del_me.txt"]
    if len(names) != 1:
        raise Fail(f"del_me.txt listed {len(names)} times")
    check_upper_bytes(ctx, "del_me.txt", new)
    check_lower_intact(ctx, "lowerA", "del_me.txt")
    ctx.expect("del_me.txt", new)


@test("D4", "D", "re-create del_dir: old children must not come back")
def t_d4(ctx):
    """A deleted folder created again shows only new children.

    @relation(REQ-DEL-03, REQ-FMT-03, scope=function)
    """
    if os.path.exists(ctx.U("del_dir")):
        ctx.note("del_dir was still present (D2 failed?); deleting it first")
        shutil.rmtree(ctx.U("del_dir"))
    os.mkdir(ctx.U("del_dir"))
    seen = os.listdir(ctx.U("del_dir"))
    if seen:
        raise Fail(f"re-created del_dir: expected empty, saw {seen}")
    data = b"new child by bt D4\n"
    wb(ctx.U("del_dir/bt_child.txt"), data)
    time.sleep(min(ctx.settle, 1.0))
    seen = os.listdir(ctx.U("del_dir"))
    if seen != ["bt_child.txt"]:
        raise Fail(f"del_dir: expected ['bt_child.txt'], saw {seen}")
    for old in ("f1.txt", "f2.txt", "f3.txt"):
        if os.path.exists(ctx.U("del_dir/" + old)):
            raise Fail(f"old child del_dir/{old} can be opened again")
    check_upper_bytes(ctx, "del_dir/bt_child.txt", data)
    check_lower_intact(ctx, "lowerA", "del_dir/f1.txt")
    check_lower_intact(ctx, "lowerB", "del_dir/f3.txt")
    st = ctx.state()
    st["expect"].pop("del_dir", None)
    for old in ("f1.txt", "f2.txt", "f3.txt"):
        st["expect"]["del_dir/" + old] = {"absent": True}
    st["expect"]["del_dir/bt_child.txt"] = {"sha256": hashlib.sha256(data).hexdigest(), "size": len(data)}
    ctx.save_state(st)


@test("D5", "D", "after remount: deletes stay deleted, copy-ups keep content")
def t_d5(ctx):
    """Deletes and copy-ups survive an unmount and a new mount.

    @relation(REQ-DEL-04, scope=function)
    """
    if not ctx.remount_cmd:
        raise Skip("no --remount-cmd given")
    # own operations just before the remount
    os.remove(ctx.U("docs/readme.md"))
    new = b"changed by bt D5 before the remount\n"
    wb(ctx.U("sub/deep/d1.txt"), new)
    check_union_absent(ctx, "docs/readme.md")
    check_union_bytes(ctx, "sub/deep/d1.txt", new)
    ctx.expect("docs/readme.md", absent=True)
    ctx.expect("sub/deep/d1.txt", new)
    t0 = time.perf_counter()
    # output goes to a file, not a pipe: a mount daemon started by the command may keep the handles open
    rlog = os.path.join(ctx.work, "remount_output.txt")
    with open(rlog, "wb") as lf:
        r = subprocess.run(ctx.remount_cmd, shell=True, stdout=lf, stderr=subprocess.STDOUT,
                           stdin=subprocess.DEVNULL, timeout=600)
    el = time.perf_counter() - t0
    ctx.note(f"remount exit {r.returncode} in {el:.1f}s")
    if r.returncode != 0:
        with open(rlog, "rb") as lf:
            tail = lf.read()[-200:]
        raise Fail(f"--remount-cmd exited {r.returncode}: {tail!r} (see remount_output.txt)")
    ok, seen, w = eventually(lambda: (os.path.isdir(ctx.U()) and len(os.listdir(ctx.U())) > 0, "not reachable"),
                             60, 0.5)
    if not ok:
        raise Fail("union not reachable within 60 s after the remount")
    time.sleep(ctx.settle)
    errs = []
    exp = ctx.state()["expect"]
    for rel, e in sorted(exp.items()):
        p = ctx.U(rel)
        if e.get("absent"):
            if os.path.lexists(p):
                errs.append(f"{rel} came back")
        else:
            if not os.path.isfile(p):
                errs.append(f"{rel} missing")
            elif os.stat(p).st_size != e["size"] or sha_file(p) != e["sha256"]:
                errs.append(f"{rel} content differs")
    ctx.note(f"checked {len(exp)} remembered states")
    if errs:
        raise Fail(f"{len(errs)} of {len(exp)} remembered states lost: " + "; ".join(errs[:8]))


# =========================================================================== L group (direct branch edits)

def _live_wait(ctx, rel, data=None, absent=False):
    if absent:
        fn = lambda: (not os.path.lexists(ctx.U(rel)), "still present")
    else:
        fn = lambda: _cmp_file(ctx.U(rel), data)
    ok, seen, el = eventually(fn, ctx.live_timeout, 0.05)
    return ok, seen, el


@test("L1", "L", "new file in lowerB appears in the union")
def t_l1(ctx):
    """A file created directly in lowerB shows up.

    @relation(REQ-LIVE-01, scope=function)
    """
    rel, data = "bt_live_b.txt", b"written directly into lowerB by bt L1\n"
    ctx.record_ledit("lowerB", rel, "add")
    wb(ctx.B(rel), data)
    ok, seen, el = _live_wait(ctx, rel, data)
    ctx.perf["L1_latency_seconds"] = round(el, 3) if ok else None
    if not ok:
        raise Fail(f"not visible after {ctx.live_timeout:.0f}s (saw {seen})")
    ctx.note(f"visible after {el:.2f}s")


@test("L2", "L", "live_mod.txt changed in lowerB shows new content")
def t_l2(ctx):
    """A file changed directly in lowerB shows the new content.

    @relation(REQ-LIVE-01, scope=function)
    """
    rel, data = "live_mod.txt", b"modified directly in lowerB by bt L2\n"
    if not os.path.exists(ctx.U(rel)):
        raise Fail("live_mod.txt not visible in the union before the edit")
    rb(ctx.U(rel))  # make sure it is read (and possibly cached) before the change
    ctx.record_ledit("lowerB", rel, "modify")
    wb(ctx.B(rel), data)
    ok, seen, el = _live_wait(ctx, rel, data)
    ctx.perf["L2_latency_seconds"] = round(el, 3) if ok else None
    if not ok:
        raise Fail(f"new content not visible after {ctx.live_timeout:.0f}s (saw {seen})")
    ctx.note(f"visible after {el:.2f}s")


@test("L3", "L", "live_del.txt deleted in lowerB disappears")
def t_l3(ctx):
    """A file deleted directly in lowerB disappears.

    @relation(REQ-LIVE-01, scope=function)
    """
    rel = "live_del.txt"
    if not os.path.exists(ctx.U(rel)):
        raise Fail("live_del.txt not visible in the union before the edit")
    ctx.record_ledit("lowerB", rel, "delete")
    os.remove(ctx.B(rel))
    ok, seen, el = _live_wait(ctx, rel, absent=True)
    ctx.perf["L3_latency_seconds"] = round(el, 3) if ok else None
    if not ok:
        raise Fail(f"still visible after {ctx.live_timeout:.0f}s")
    ctx.note(f"gone after {el:.2f}s")


@test("L4", "L", "new file written directly into upper appears")
def t_l4(ctx):
    """A file written directly into upper shows up.

    @relation(REQ-LIVE-02, scope=function)
    """
    if ctx.upper_is_union:
        raise Skip("--upper-is-union: the upper branch is the union itself")
    rel, data = "bt_live_u.txt", b"written directly into upper by bt L4\n"
    wb(ctx.UP(rel), data)
    ok, seen, el = _live_wait(ctx, rel, data)
    ctx.perf["L4_latency_seconds"] = round(el, 3) if ok else None
    if not ok:
        raise Fail(f"not visible after {ctx.live_timeout:.0f}s (saw {seen})")
    ctx.note(f"visible after {el:.2f}s")


@test("L5", "L", "new file in lowerA/sub appears")
def t_l5(ctx):
    """A file created directly in lowerA/sub shows up and is listed.

    @relation(REQ-LIVE-01, scope=function)
    """
    rel, data = "sub/bt_live_a.txt", b"written directly into lowerA/sub by bt L5\n"
    os.listdir(ctx.U("sub"))  # list first so a cached listing exists
    ctx.record_ledit("lowerA", rel, "add")
    wb(ctx.A(rel), data)
    ok, seen, el = _live_wait(ctx, rel, data)
    if ok:
        ok2, _, el2 = eventually(lambda: ("bt_live_a.txt" in os.listdir(ctx.U("sub")), "not listed"),
                                 ctx.live_timeout, 0.05)
        if not ok2:
            raise Fail("file opens but is not listed in sub/")
    ctx.perf["L5_latency_seconds"] = round(el, 3) if ok else None
    if not ok:
        raise Fail(f"not visible after {ctx.live_timeout:.0f}s (saw {seen})")
    ctx.note(f"visible after {el:.2f}s")


@test("L6", "L", "change notification on the union for a direct lowerB create")
def t_l6(ctx):
    """ReadDirectoryChangesW on the union reports a direct lowerB create.

    @relation(REQ-LIVE-03, scope=function)
    """
    rel, data = "bt_live_notify.txt", b"written directly into lowerB by bt L6\n"

    def act():
        ctx.record_ledit("lowerB", rel, "add")
        wb(ctx.B(rel), data)
    seen, names, el = rdcw_watch(ctx.U(), act, rel, ctx.live_timeout)
    ctx.perf["L6_notify_seconds"] = round(el, 3) if seen else None
    if not seen:
        raise Fail(f"no notification naming {rel} within {ctx.live_timeout:.0f}s (got {names[:5]})")
    ctx.note(f"notified after {el:.2f}s")


# =========================================================================== C group (program compatibility)

@test("C1", "C", "mmap read")
def t_c1(ctx):
    """Memory-mapped read of existing files.

    @relation(REQ-APP-02, scope=function)
    """
    rel = "many/f0007.txt"
    with open(ctx.U(rel), "rb") as f:
        with mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as m:
            got = hashlib.sha256(m[:]).hexdigest()
    if got != ctx.manifest["lowerA"][rel]["sha256"]:
        raise Fail(f"mmap of {rel}: content differs from lowerA")
    with open(ctx.U("big.bin"), "rb") as f:
        with mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as m:
            h = hashlib.sha256()
            for i in range(0, len(m), 1 << 22):
                h.update(m[i:i + (1 << 22)])
    if h.hexdigest() != sha_file(ctx.U("big.bin")):
        raise Fail("mmap of big.bin differs from a normal read of the same file")


@test("C2", "C", "mmap write on a new file")
def t_c2(ctx):
    """Memory-mapped write to a new file.

    @relation(REQ-APP-02, scope=function)
    """
    p = ctx.U("bt_mmap.bin")
    with open(p, "wb") as f:
        f.truncate(65536)
    with open(p, "r+b") as f:
        with mmap.mmap(f.fileno(), 65536) as m:
            m[0:4] = b"BTMM"
            m[40000:40008] = b"MIDDLE!!"
            m.flush()
    exp = bytearray(65536)
    exp[0:4] = b"BTMM"
    exp[40000:40008] = b"MIDDLE!!"
    check_union_bytes(ctx, "bt_mmap.bin", bytes(exp))
    check_upper_bytes(ctx, "bt_mmap.bin", bytes(exp))
    check_not_in_lowers(ctx, "bt_mmap.bin")


@test("C3", "C", "byte-range lock and share-mode denial")
def t_c3(ctx):
    """A byte-range lock and a share mode refuse conflicting access.

    @relation(REQ-APP-03, scope=function)
    """
    p = ctx.U("bt_lock.txt")
    wb(p, b"L" * 1000)
    f1 = open(p, "r+b")
    try:
        f1.seek(0)
        msvcrt.locking(f1.fileno(), msvcrt.LK_NBLCK, 100)
        f2 = open(p, "rb")
        try:
            try:
                f2.read(10)
                raise Fail("read of a locked byte range through a second handle succeeded")
            except PermissionError:
                pass
            f2.seek(500)
            if f2.read(10) != b"L" * 10:
                raise Fail("read outside the locked range failed")
            f1.seek(0)
            msvcrt.locking(f1.fileno(), msvcrt.LK_UNLCK, 100)
            f2.seek(0)
            if f2.read(10) != b"L" * 10:
                raise Fail("read after unlock failed")
        finally:
            f2.close()
    finally:
        f1.close()
    k = k32()
    h1 = k.CreateFileW(p, 0xC0000000, 0, None, 3, 0x80, None)  # GENERIC_READ|WRITE, share none
    if bad_handle(h1):
        raise Fail(f"CreateFileW (deny sharing) failed: winerror {ctypes.get_last_error()}")
    try:
        h2 = k.CreateFileW(p, 0x80000000, 0x7, None, 3, 0x80, None)
        err = ctypes.get_last_error()
        if not bad_handle(h2):
            k.CloseHandle(h2)
            raise Fail("second open succeeded although the first handle denies sharing")
        if err != 32:
            raise Fail(f"second open refused with winerror {err}, expected 32 (sharing violation)")
    finally:
        k.CloseHandle(h1)
    h3 = k.CreateFileW(p, 0x80000000, 0x7, None, 3, 0x80, None)
    if bad_handle(h3):
        raise Fail(f"open after closing the exclusive handle failed: winerror {ctypes.get_last_error()}")
    k.CloseHandle(h3)
    check_not_in_lowers(ctx, "bt_lock.txt")


@test("C4", "C", "ReadDirectoryChangesW sees a create through the union")
def t_c4(ctx):
    """ReadDirectoryChangesW on the union reports a create through the union.

    @relation(REQ-LIVE-03, scope=function)
    """
    rel = "bt_notify.txt"
    seen, names, el = rdcw_watch(ctx.U(), lambda: wb(ctx.U(rel), b"notify C4\n"), rel, max(10.0, ctx.settle))
    if not seen:
        raise Fail(f"no notification naming {rel} within {max(10.0, ctx.settle):.0f}s (got {names[:5]})")
    ctx.note(f"notified after {el:.2f}s")
    check_not_in_lowers(ctx, rel)


@test("C5", "C", "git init/add/commit inside the union")
def t_c5(ctx):
    """git init, add, commit, fsck inside the union.

    @relation(REQ-APP-04, scope=function)
    """
    git = shutil.which("git")
    if not git:
        raise Skip("git not found")
    d = ctx.U("bt_git")
    os.makedirs(os.path.join(d, "src"))
    wb(os.path.join(d, "README.txt"), b"bt git test\n")
    wb(os.path.join(d, "src", "main.c"), b"int main(void){return 0;}\n")
    gcfg = os.path.join(ctx.work, "empty.gitconfig")
    wb(gcfg, b"")
    env = dict(os.environ, GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=gcfg, GIT_TERMINAL_PROMPT="0")
    base = [git, "-c", "safe.directory=*", "-c", "init.defaultBranch=main", "-c", "user.name=bt",
            "-c", "user.email=bt@example.invalid", "-c", "commit.gpgsign=false", "-c", "core.autocrlf=false"]

    def g(*a):
        r = subprocess.run(base + list(a), cwd=d, env=env, capture_output=True, timeout=60)
        if r.returncode != 0:
            raise Fail(f"git {' '.join(a)} exit {r.returncode}: {r.stderr.decode('utf-8', 'replace')[-200:]}")
        return r.stdout.decode("utf-8", "replace")
    g("init", "-q")
    g("add", "-A")
    g("commit", "-q", "-m", "bt commit")
    wb(os.path.join(d, "README.txt"), b"bt git test, second version\n")
    g("commit", "-q", "-a", "-m", "bt second")
    out = g("log", "--format=%s")
    if out.split() != ["bt", "second", "bt", "commit"]:
        raise Fail(f"git log: expected two commits, saw {out!r}")
    st = g("status", "--porcelain")
    if st.strip():
        raise Fail(f"git status not clean: {st[:120]!r}")
    g("fsck", "--no-progress")
    check_upper_exists(ctx, "bt_git/.git/HEAD")
    check_not_in_lowers(ctx, "bt_git")


@test("C6", "C", "robocopy sub/ out of the union")
def t_c6(ctx):
    """robocopy copies a folder out of the union.

    @relation(REQ-APP-04, scope=function)
    """
    dst = tempfile.mkdtemp(prefix="bt_robocopy_")
    try:
        r = subprocess.run(["robocopy", ctx.U("sub"), dst, "/E", "/R:1", "/W:1", "/NP", "/NFL", "/NDL", "/NJH",
                            "/NJS"], capture_output=True, timeout=120)
        if r.returncode >= 8:
            raise Fail(f"robocopy exit code {r.returncode} (>= 8 means failure)")
        for need in ("x.txt", "y.txt", os.path.join("deep", "d1.txt")):
            if not os.path.isfile(os.path.join(dst, need)):
                raise Fail(f"{need} not copied")
        if rb(os.path.join(dst, "x.txt")) != rb(ctx.A("sub/x.txt")):
            raise Fail("copied x.txt is not the lowerA version")
        n = 0
        for root, dirs, files in os.walk(dst):
            for fn in files:
                rel = os.path.relpath(os.path.join(root, fn), dst).replace("\\", "/")
                if rb(os.path.join(root, fn)) != rb(ctx.U("sub/" + rel)):
                    raise Fail(f"copied {rel} differs from the union")
                n += 1
        ctx.note(f"robocopy exit {r.returncode}, {n} files")
    finally:
        shutil.rmtree(dst, ignore_errors=True)


@test("C7", "C", "path longer than 260 characters")
def t_c7(ctx):
    """A path longer than 260 characters.

    @relation(REQ-APP-05, scope=function)
    """
    seg = "bt_" + "L" * 60
    d = ctx.U("bt_long")
    for i in range(5):
        d = os.path.join(d, f"{seg}{i}")
    p = os.path.join(d, "bt_long_file.txt")
    ctx.note(f"path length {len(p)}")
    data = b"long path C7\n"
    os.makedirs(ext_path(d))
    wb(ext_path(p), data)
    if rb(ext_path(p)) != data:
        raise Fail("long path read-back differs")
    if os.listdir(ext_path(d)) != ["bt_long_file.txt"]:
        raise Fail(f"long dir listing {os.listdir(ext_path(d))}")
    try:
        rb(p)
        ctx.note("plain (non \\\\?\\) path also works")
    except OSError as e:
        ctx.note(f"plain path fails ({type(e).__name__}, depends on LongPathsEnabled), \\\\?\\ path works")
    if not ctx.upper_is_union:
        up = os.path.join(ctx.upper, os.path.relpath(p, ctx.union))
        ok, seen, _ = eventually(lambda: _cmp_file(ext_path(up), data), ctx.settle)
        if not ok:
            raise Fail(f"long-path file not in upper ({seen})")
    check_not_in_lowers(ctx, "bt_long")


@test("C8", "C", "hard link inside the union")
def t_c8(ctx):
    a, b = ctx.U("bt_link_src.txt"), ctx.U("bt_link_dst.txt")
    wb(a, b"hard link source C8\n")
    os.link(a, b)
    if os.stat(a).st_nlink < 2:
        raise Fail(f"st_nlink {os.stat(a).st_nlink} after os.link, expected 2")
    with open(b, "ab") as f:
        f.write(b"appended via the link\n")
    exp = b"hard link source C8\nappended via the link\n"
    if rb(a) != exp:
        raise Fail(f"write through the link not visible through the source: {short(rb(a))}")
    try:
        os.link(ctx.U("common.txt"), ctx.U("bt_link_common.txt"))
        ok = rb(ctx.U("bt_link_common.txt")) == rb(ctx.A("common.txt"))
        ctx.note(f"link to a lowerA file: {'works' if ok else 'wrong content'}")
    except OSError as e:
        ctx.note(f"link to a lowerA file refused ({type(e).__name__} winerror {getattr(e, 'winerror', None)})")
    check_lower_intact(ctx, "lowerA", "common.txt")
    check_upper_bytes(ctx, "bt_link_dst.txt", exp)
    check_not_in_lowers(ctx, "bt_link_src.txt")
    check_not_in_lowers(ctx, "bt_link_dst.txt")


@test("C9", "C", "alternate data stream")
def t_c9(ctx):
    """Write and read an alternate data stream.

    @relation(REQ-APP-06, scope=function)
    """
    p = ctx.U("bt_ads.txt")
    wb(p, b"main stream C9\n")
    wb(p + ":bt_stream", b"alternate stream C9\n")
    if rb(p + ":bt_stream") != b"alternate stream C9\n":
        raise Fail("ADS read-back differs")
    if rb(p) != b"main stream C9\n":
        raise Fail("main stream changed by the ADS write")
    if any(":" in n for n in os.listdir(ctx.U())):
        raise Fail("stream name leaks into the directory listing")
    if not ctx.upper_is_union:
        ok, seen, _ = eventually(lambda: _cmp_file(ctx.UP("bt_ads.txt") + ":bt_stream", b"alternate stream C9\n"),
                                 ctx.settle)
        if not ok:
            raise Fail(f"upper bt_ads.txt:bt_stream: expected the stream, saw {seen}")
    check_not_in_lowers(ctx, "bt_ads.txt")


@test("C10", "C", "visibility from cmd dir and PowerShell Get-ChildItem")
def t_c10(ctx):
    """cmd dir and PowerShell Get-ChildItem list the union.

    @relation(REQ-APP-04, scope=function)
    """
    r = subprocess.run(["cmd", "/d", "/c", "dir", "/b", "/a", ctx.U()], capture_output=True, timeout=60)
    out = r.stdout.decode("cp850", "replace").splitlines()
    names = {x.strip().lower() for x in out}
    if not {"a.txt", "b.txt"} <= names:
        raise Fail(f"cmd dir: a.txt/b.txt not listed (exit {r.returncode}, {len(out)} lines)")
    lit = ctx.U().replace("'", "''")
    ps = shutil.which("powershell") or shutil.which("pwsh")
    if not ps:
        raise Skip("no PowerShell found")
    r = subprocess.run([ps, "-NoProfile", "-NonInteractive", "-Command",
                        f"Get-ChildItem -Force -LiteralPath '{lit}' | ForEach-Object {{ $_.Name }}"],
                       capture_output=True, timeout=120)
    out = r.stdout.decode("cp850", "replace").splitlines()
    names = {x.strip().lower() for x in out}
    if not {"a.txt", "b.txt"} <= names:
        raise Fail(f"PowerShell: a.txt/b.txt not listed (exit {r.returncode}, {len(out)} lines, "
                   f"stderr {r.stderr[:120]!r})")
    ctx.note(f"cmd and {os.path.basename(ps)} both list a.txt and b.txt")


C11_WORKER = r"""
import os, sys
d, k = sys.argv[1], int(sys.argv[2])
for i in range(25):
    with open(os.path.join(d, f"w{k}_{i:02d}.txt"), "wb") as f:
        f.write(f"writer {k} file {i}\n".encode() * 20)
"""


@test("C11", "C", "100 files from 4 concurrent writer processes")
def t_c11(ctx):
    """4 writer processes create 100 files at the same time.

    @relation(REQ-APP-07, scope=function)
    """
    d = ctx.U("bt_concurrent")
    os.mkdir(d)
    procs = [subprocess.Popen([sys.executable, "-c", C11_WORKER, d, str(k)], stderr=subprocess.PIPE)
             for k in range(4)]
    rcs = []
    for p in procs:
        try:
            _, err = p.communicate(timeout=90)
            rcs.append((p.returncode, err[-150:]))
        except subprocess.TimeoutExpired:
            p.kill()
            rcs.append(("timeout", b""))
    bad = [r for r in rcs if r[0] != 0]
    if bad:
        raise Fail(f"writer processes failed: {bad}")
    names = os.listdir(d)
    if len(names) != 100:
        raise Fail(f"expected 100 files, saw {len(names)}")
    for k in range(4):
        for i in range(25):
            exp = f"writer {k} file {i}\n".encode() * 20
            if rb(os.path.join(d, f"w{k}_{i:02d}.txt")) != exp:
                raise Fail(f"w{k}_{i:02d}.txt content wrong")
    check_upper_exists(ctx, "bt_concurrent/w3_24.txt")
    check_not_in_lowers(ctx, "bt_concurrent")


# =========================================================================== P group (performance)

def _ensure_baseline(ctx):
    os.makedirs(ctx.baseline, exist_ok=True)
    many = os.path.join(ctx.baseline, "many")
    exp = [(b, r) for b in ("lowerA", "lowerB") for r in ctx.manifest[b] if r.startswith("many/")]
    if not os.path.isdir(many) or len(os.listdir(many)) != len(exp):
        shutil.rmtree(many, ignore_errors=True)
        os.makedirs(many)
        for b, r in exp:
            shutil.copyfile(ctx.br(b, r), os.path.join(ctx.baseline, *r.split("/")))
    big = os.path.join(ctx.baseline, "big.bin")
    if not os.path.isfile(big) or os.path.getsize(big) != ctx.manifest["lowerA"]["big.bin"]["size"]:
        shutil.copyfile(ctx.A("big.bin"), big)


def _p_create(d):
    os.makedirs(d)
    t0 = time.perf_counter()
    for i in range(500):
        with open(os.path.join(d, f"p{i:04d}.txt"), "wb") as f:
            f.write(b"small perf file\n")
    return time.perf_counter() - t0


def _p_list(d):
    t0 = time.perf_counter()
    for _ in range(10):
        n = 0
        for e in os.scandir(d):
            e.stat()
            os.stat(e.path)
            n += 1
    return time.perf_counter() - t0, n


def _p_read(p):
    best = None
    size = os.path.getsize(p)
    for _ in range(2):
        t0 = time.perf_counter()
        with open(p, "rb", buffering=0) as f:
            while f.read(1 << 20):
                pass
        el = time.perf_counter() - t0
        best = el if best is None else min(best, el)
    return size / 1048576 / best


def _p_write(p):
    blk = os.urandom(1 << 20)
    t0 = time.perf_counter()
    with open(p, "wb", buffering=0) as f:
        for _ in range(32):
            f.write(blk)
        os.fsync(f.fileno())
    return 32 / (time.perf_counter() - t0)


def _ratio(a, b):
    return round(a / b, 2) if b else None


@test("P1", "P", "create 500 small files (vs NTFS)")
def t_p1(ctx):
    _ensure_baseline(ctx)
    bd = os.path.join(ctx.baseline, "bt_perf_create")
    shutil.rmtree(bd, ignore_errors=True)
    tb = _p_create(bd)
    shutil.rmtree(bd, ignore_errors=True)
    tu = _p_create(ctx.U("bt_perf_create"))
    ctx.perf["P1"] = {"union_s": round(tu, 3), "ntfs_s": round(tb, 3), "ratio": _ratio(tu, tb)}
    ctx.note(f"union {tu:.2f}s, NTFS {tb:.2f}s, ratio union/NTFS {_ratio(tu, tb)}")


@test("P2", "P", "list+stat the 1000-entry many/ ten times (vs NTFS)")
def t_p2(ctx):
    _ensure_baseline(ctx)
    tb, nb = _p_list(os.path.join(ctx.baseline, "many"))
    tu, nu = _p_list(ctx.U("many"))
    ctx.perf["P2"] = {"union_s": round(tu, 3), "ntfs_s": round(tb, 3), "ratio": _ratio(tu, tb), "entries": nu}
    ctx.note(f"union {tu:.2f}s ({nu} entries), NTFS {tb:.2f}s, ratio union/NTFS {_ratio(tu, tb)}")


@test("P3", "P", "sequential read of big.bin in MB/s (vs NTFS)")
def t_p3(ctx):
    _ensure_baseline(ctx)
    mb = _p_read(os.path.join(ctx.baseline, "big.bin"))
    mu = _p_read(ctx.U("big.bin"))
    ctx.perf["P3"] = {"union_MBps": round(mu, 1), "ntfs_MBps": round(mb, 1), "ratio": _ratio(mu, mb)}
    ctx.note(f"union {mu:.0f} MB/s, NTFS {mb:.0f} MB/s (warm cache, best of 2), ratio {_ratio(mu, mb)}")


@test("P4", "P", "sequential write of 32 MB in MB/s (vs NTFS)")
def t_p4(ctx):
    _ensure_baseline(ctx)
    bp = os.path.join(ctx.baseline, "bt_perf_write.bin")
    mb = _p_write(bp)
    os.remove(bp)
    mu = _p_write(ctx.U("bt_perf_write.bin"))
    ctx.perf["P4"] = {"union_MBps": round(mu, 1), "ntfs_MBps": round(mb, 1), "ratio": _ratio(mu, mb)}
    ctx.note(f"union {mu:.0f} MB/s, NTFS {mb:.0f} MB/s (with fsync), ratio {_ratio(mu, mb)}")


# =========================================================================== I group (integrity)

def _scan_branch(root):
    files, dirs = {}, set()
    for dp, dns, fns in os.walk(root):
        for dn in dns:
            dirs.add(os.path.relpath(os.path.join(dp, dn), root).replace("\\", "/"))
        for fn in fns:
            p = os.path.join(dp, fn)
            st = os.stat(p)
            files[os.path.relpath(p, root).replace("\\", "/")] = (st.st_size, st.st_mtime_ns, st.st_file_attributes)
    return files, dirs


@test("I0", "I", "fixture is fresh before the run (branches match MANIFEST)")
def t_i0(ctx):
    errs = []
    snap = {}
    for b in ("lowerA", "lowerB") + (() if ctx.upper_is_union else ("upper",)):
        files, dirs = _scan_branch(ctx.br(b))
        snap[b] = {k: list(v) for k, v in files.items()}
        man = ctx.manifest[b]
        extra = sorted(set(files) - set(man))
        missing = sorted(set(man) - set(files))
        if extra:
            errs.append(f"{b}: extra files {extra[:5]}")
        if missing:
            errs.append(f"{b}: missing files {missing[:5]}")
        changed = [r for r in man if r in files and sha_file(ctx.br(b, r)) != man[r]["sha256"]]
        if changed:
            errs.append(f"{b}: changed files {changed[:5]}")
    st = ctx.state()
    st["snapshot"] = snap
    ctx.save_state(st)
    try:
        bt = [n for n in os.listdir(ctx.U()) if n.lower().startswith("bt_")]
        if bt:
            errs.append(f"union already has bt_ entries {bt[:5]}")
    except OSError as e:
        errs.append(f"cannot list the union: {e}")
    if errs:
        raise Fail("not a fresh fixture, recreate it with make_fixture.py --force: " + "; ".join(errs))


@test("I1", "I", "lowerA/lowerB untouched apart from recorded L edits")
def t_i1(ctx):
    """After the whole battery the lower branches are unchanged (except the recorded L edits).

    @relation(REQ-BR-01, scope=function)
    """
    st = ctx.state()
    edits = {(e["branch"], e["path"]): e["action"] for e in st["ledits"]}
    snap = st.get("snapshot") or {}
    errs = []
    checked = 0
    for b in ("lowerA", "lowerB"):
        files, dirs = _scan_branch(ctx.br(b))
        man = ctx.manifest[b]
        allowed_dirs = set()
        for r in list(man) + [p for (bb, p) in edits if bb == b]:
            parts = r.split("/")[:-1]
            for i in range(1, len(parts) + 1):
                allowed_dirs.add("/".join(parts[:i]))
        for r in sorted(set(files) | set(man)):
            act = edits.get((b, r))
            if r not in man:
                if act != "add":
                    errs.append(f"{b}: unexpected new file {r}")
                continue
            if r not in files:
                if act != "delete":
                    errs.append(f"{b}: {r} is missing")
                continue
            if act in ("modify", "delete"):
                continue
            checked += 1
            if sha_file(ctx.br(b, r)) != man[r]["sha256"]:
                errs.append(f"{b}: {r} content changed")
                continue
            old = (snap.get(b) or {}).get(r)
            if old and (old[1] != files[r][1] or old[2] != files[r][2]):
                errs.append(f"{b}: {r} mtime or attributes changed")
        extra_dirs = sorted(dirs - allowed_dirs)
        if extra_dirs:
            errs.append(f"{b}: unexpected new directories {extra_dirs[:5]}")
    ctx.note(f"{checked} files verified, {len(edits)} recorded L edits allowed"
             + ("" if snap else ", no I0 snapshot so mtimes not compared"))
    if errs:
        raise Fail(f"{len(errs)} problems: " + "; ".join(errs[:8]))


# =========================================================================== runner

ORDER = ["I0",
         "M1", "M2", "M3", "M4", "M5", "M6", "M7", "M8", "M9", "M10",
         "W1", "W2", "W3", "W4", "W5", "W6", "W7", "W8", "W9", "W10",
         "D1", "D2", "D3", "D4", "D5",
         "L1", "L2", "L3", "L4", "L5", "L6",
         "C1", "C2", "C3", "C4", "C5", "C6", "C7", "C8", "C9", "C10", "C11",
         "P1", "P2", "P3", "P4",
         "I1"]


def test_by_id():
    d = {t[0]: t for t in TESTS}
    assert sorted(d) == sorted(ORDER), "ORDER and TESTS disagree"
    return d


def run_child(tid, work):
    with open(os.path.join(work, "ctx.json"), encoding="utf-8") as f:
        ctx = Ctx(json.load(f))
    func = test_by_id()[tid][3]
    t0 = time.perf_counter()
    try:
        func(ctx)
        result, detail = "PASS", ""
    except Skip as e:
        result, detail = "SKIP", str(e)
    except Fail as e:
        result, detail = "FAIL", str(e)
    except OSError as e:
        result = "FAIL"
        detail = (f"{type(e).__name__} (winerror {getattr(e, 'winerror', None)}, errno {e.errno}): "
                  f"{e.strerror} [{e.filename}]")
        traceback.print_exc()
    except subprocess.TimeoutExpired as e:
        result, detail = "FAIL", f"a sub-process timed out: {e}"
    except Exception as e:  # battery bug or something unexpected
        result, detail = "ERROR", f"{type(e).__name__}: {e} | " + traceback.format_exc().strip().splitlines()[-2][:200]
        traceback.print_exc()
    notes = "; ".join(ctx.notes)
    if notes:
        detail = f"{detail} [{notes}]" if detail else notes
    res = {"result": result, "detail": detail, "perf": ctx.perf, "child_seconds": round(time.perf_counter() - t0, 3)}
    tmp = os.path.join(work, f"res_{tid}.json.tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(res, f, ensure_ascii=False)
    os.replace(tmp, os.path.join(work, f"res_{tid}.json"))


def test_timeout(tid, args):
    t = args.timeout
    if tid.startswith("L"):
        t = max(t, args.live_timeout + 60)
    if tid in ("D5",):
        t = t + 660
    if tid in ("W9", "I0", "I1", "M6", "C1") or tid.startswith("P"):
        t = max(t, 2 * args.timeout, 300)
    return t


def kill_tree(pid):
    subprocess.run(["taskkill", "/T", "/F", "/PID", str(pid)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        sys.stderr.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass
    if len(sys.argv) >= 4 and sys.argv[1] == "--_child":
        run_child(sys.argv[2], sys.argv[3])
        return 0

    ap = argparse.ArgumentParser(description="union file system test battery")
    ap.add_argument("--union")
    ap.add_argument("--lab")
    ap.add_argument("--label", default="")
    ap.add_argument("--out")
    g = ap.add_mutually_exclusive_group()
    g.add_argument("--upper")
    g.add_argument("--upper-is-union", action="store_true")
    ap.add_argument("--remount-cmd")
    ap.add_argument("--settle-seconds", type=float, default=2.0)
    ap.add_argument("--live-timeout", type=float, default=30.0)
    ap.add_argument("--timeout", type=float, default=120.0)
    ap.add_argument("--only")
    ap.add_argument("--skip")
    ap.add_argument("--no-perf", action="store_true")
    ap.add_argument("--list", action="store_true")
    args = ap.parse_args()

    byid = test_by_id()
    if args.list:
        for tid in ORDER:
            print(f"{tid:5} {byid[tid][1]}  {byid[tid][2]}")
        return 0
    if not (args.union and args.lab and args.out):
        ap.error("--union, --lab and --out are required")

    union = args.union
    if len(union) == 2 and union[1] == ":":
        union += "\\"
    union = os.path.abspath(union)
    lab = os.path.abspath(args.lab)
    upper = union if args.upper_is_union else os.path.abspath(args.upper or os.path.join(lab, "branches", "upper"))
    if not os.path.isfile(os.path.join(lab, "branches", "MANIFEST.json")):
        print(f"error: {os.path.join(lab, 'branches', 'MANIFEST.json')} not found (run make_fixture.py)")
        return 2
    out = os.path.abspath(args.out)
    os.makedirs(os.path.dirname(out), exist_ok=True)
    work = os.path.splitext(out)[0] + ".work"
    if os.path.isdir(work):
        if not os.path.isfile(os.path.join(work, "BT_WORKDIR")):
            print(f"error: {work} exists and is not a battery work directory")
            return 2
        shutil.rmtree(work)
    os.makedirs(work)
    open(os.path.join(work, "BT_WORKDIR"), "w").close()
    ctxd = {"union": union, "lab": lab, "upper": upper, "upper_is_union": bool(args.upper_is_union),
            "settle": args.settle_seconds, "live_timeout": args.live_timeout, "remount_cmd": args.remount_cmd,
            "work": work}
    with open(os.path.join(work, "ctx.json"), "w", encoding="utf-8") as f:
        json.dump(ctxd, f, ensure_ascii=False, indent=1)

    only = {x.strip().upper() for x in args.only.split(",")} if args.only else None
    skip = {x.strip().upper() for x in args.skip.split(",")} if args.skip else set()
    started = datetime.now().isoformat(timespec="seconds")
    print(f"union battery {BATTERY_VERSION}  label={args.label!r}  union={union}  upper={upper}"
          f"{' (upper-is-union)' if args.upper_is_union else ''}")
    results, perf = [], {}
    for tid in ORDER:
        _, group, title, _f = byid[tid]
        if only is not None and tid not in only:
            continue
        rec = {"id": tid, "group": group, "title": title}
        if tid in skip:
            rec.update(result="SKIP", seconds=0.0, detail="skipped by --skip")
        elif group == "P" and args.no_perf:
            rec.update(result="SKIP", seconds=0.0, detail="skipped by --no-perf")
        else:
            resf = os.path.join(work, f"res_{tid}.json")
            logf = os.path.join(work, f"log_{tid}.txt")
            tmo = test_timeout(tid, args)
            env = dict(os.environ, PYTHONIOENCODING="utf-8")
            t0 = time.perf_counter()
            with open(logf, "wb") as lf:
                p = subprocess.Popen([sys.executable, os.path.abspath(__file__), "--_child", tid, work],
                                     stdout=lf, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, cwd=work, env=env)
                try:
                    p.wait(timeout=tmo)
                    timed_out = False
                except subprocess.TimeoutExpired:
                    timed_out = True
                    kill_tree(p.pid)
                    try:
                        p.wait(timeout=15)
                    except subprocess.TimeoutExpired:
                        pass
            el = time.perf_counter() - t0
            if timed_out:
                rec.update(result="TIMEOUT", seconds=round(el, 2),
                           detail=f"no result within {tmo:.1f}s; child process tree killed"
                                  + ("" if p.poll() is not None else " (but it did not exit)"))
            elif os.path.isfile(resf):
                with open(resf, encoding="utf-8") as f:
                    r = json.load(f)
                rec.update(result=r["result"], seconds=round(el, 2), detail=r["detail"])
                for k, v in (r.get("perf") or {}).items():
                    perf[k] = v
            else:
                try:
                    with open(logf, encoding="utf-8", errors="replace") as f:
                        tail = f.read()[-300:].replace("\n", " | ")
                except OSError:
                    tail = ""
                rec.update(result="ERROR", seconds=round(el, 2),
                           detail=f"child exit {p.returncode} without a result: {tail}")
        results.append(rec)
        print(f"  {rec['id']:5} {rec['result']:7} {rec['seconds']:7.2f}s  {rec['detail'][:110]}", flush=True)

    summary = {k: sum(1 for r in results if r["result"] == k) for k in ("PASS", "FAIL", "SKIP", "ERROR", "TIMEOUT")}
    doc = {"label": args.label, "union": union, "lab": lab, "upper": upper,
           "upper_is_union": bool(args.upper_is_union), "remount_cmd": args.remount_cmd,
           "battery_version": BATTERY_VERSION, "started": started,
           "finished": datetime.now().isoformat(timespec="seconds"),
           "settings": {"settle_seconds": args.settle_seconds, "live_timeout": args.live_timeout,
                        "timeout": args.timeout, "no_perf": args.no_perf, "only": args.only, "skip": args.skip},
           "tests": results, "summary": summary, "perf": perf}
    with open(out, "w", encoding="utf-8") as f:
        json.dump(doc, f, ensure_ascii=False, indent=1)
    lines = [f"Union battery {BATTERY_VERSION} | label: {args.label}",
             f"union: {union}", f"upper: {upper}{' (upper-is-union)' if args.upper_is_union else ''}",
             f"lab:   {lab}", f"started {started}  finished {doc['finished']}", "",
             f"{'ID':5} {'GROUP':5} {'RESULT':7} {'SECONDS':>8}  TITLE / DETAIL", "-" * 100]
    for r in results:
        lines.append(f"{r['id']:5} {r['group']:5} {r['result']:7} {r['seconds']:8.2f}  {r['title']}")
        if r["detail"]:
            lines.append(f"{'':29}{r['detail']}")
    lines += ["-" * 100, "summary: " + "  ".join(f"{k} {v}" for k, v in summary.items()),
              "perf: " + json.dumps(perf, ensure_ascii=False)]
    txt = "\n".join(lines) + "\n"
    with open(out + ".txt", "w", encoding="utf-8") as f:
        f.write(txt)
    print()
    print(txt)
    return 0


if __name__ == "__main__":
    sys.exit(main())
