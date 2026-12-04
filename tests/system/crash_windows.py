r"""Crash-window checks CW1-CW13 and CW15-CW17: the process is killed in the middle of a change,
then the union is mounted again and the merged view must be sound. CW14 checks the journal
without a kill. CW18 checks the test option NAME#N itself.

    python -I crash_windows.py --exe <winunionfs.exe> --drive T: --work <dir> [--json <out.json>] [--only CW3,CW7]

Each check builds fresh branches in <work>\<ID>-<n>, starts winunionfs.exe itself (mountctl.py)
with the test option --test-crash-at NAME, runs one operation through the union, and checks
that the process ended at that crash point (exit code 99). Then it mounts the same branches
without the option and reads the merged view: every visible name with its type and content,
plus a lookup of names that must stay hidden ("probes"). The view must be the view before the
operation or the view after it. Each check also checks that the lower branch did not change.

A kill is simulated by the process ending itself at the named point (std::process::exit, which
ends all threads at once). CW10, CW12 and CW16 kill the process from outside (TerminateProcess
by PID).

The checks and the windows (see the crash-state table in docs\02_requirements.sdoc):
  CW1   a deleted folder is created again (ISSUE-01)
  CW2   a folder is renamed onto a deleted folder name (ISSUE-01)
  CW3   a lower-only file is renamed (ISSUE-02)
  CW4   a file that is in upper and lower is renamed (new window)
  CW5   a merged folder is renamed (ISSUE-03)
  CW6   a merged folder is renamed to another case only (new window)
  CW7   a delete that DeleteFile/RemoveDirectory reported as done (ISSUE-04)
  CW8   a delete through FILE_FLAG_DELETE_ON_CLOSE, kill in the Cleanup: old view before the
        delete starts (files and folders in one or both branches; ISSUE-21)
  CW9   a kill inside SetDelete, after the intent is recorded (ISSUE-04)
  CW10  a delete request that was taken back, and one that was not, then a hard kill (ISSUE-04)
  CW11  a copy-up (the copy is complete in the temp folder, not moved yet); the temp folder is
        empty after the new mount
  CW12  a FILE_FLAG_DELETE_ON_CLOSE handle closed while a second handle stays open, then a hard
        kill: the old view (also after a write through the second handle); without a kill the
        file is gone when the second handle closes
  CW13  a FILE_FLAG_DELETE_ON_CLOSE open that WinFsp refuses (sharing violation); the process
        dies in the Close of that open: nothing is deleted
  CW14  no FILE_FLAG_DELETE_ON_CLOSE sequence writes a line to the delete-intent journal
  CW15  a delete is pending (SetDelete, the handle stays open) while the entry is copied up (a
        write to a lower file, an attribute change of a lower folder); the next mount finishes
        it, and deletes nothing when it was taken back or the entry was replaced (ISSUE-23)
  CW16  the same while a write to a named stream copies the lower file up (ISSUE-23)
  CW17  the same while the entry is renamed through its handle (ISSUE-23)
  CW18  --test-crash-at NAME#N (N = 2 and 3): the first N-1 hits of the point pass, the N-th
        ends the process with exit code 99 (REQ-CRASH-05)

Exit code 1 when a check failed. --json writes {"checks": [{"id", "title", "status", "detail",
"seconds", "function"}]} like the other suites.
"""
import argparse
import ctypes
import json
import os
import re
import shutil
import sys
import time
from ctypes import wintypes

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from hints import OPERATION_REFUSED  # noqa: E402
from mountctl import Mount  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("--exe", required=True)
ap.add_argument("--drive", default="T:")
ap.add_argument("--work", required=True)
ap.add_argument("--json", default=None)
ap.add_argument("--only", default="")
ARGS = ap.parse_args()
WORK = os.path.abspath(ARGS.work)
ONLY = {x.strip().upper() for x in ARGS.only.split(",") if x.strip()}

k32 = ctypes.WinDLL("kernel32", use_last_error=True)
k32.CreateFileW.restype = wintypes.HANDLE
k32.CreateFileW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE]
k32.CloseHandle.argtypes = [wintypes.HANDLE]
k32.SetFileInformationByHandle.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD]
INVALID = wintypes.HANDLE(-1).value
GENERIC_READ, DELETE = 0x80000000, 0x00010000
SHARE_ALL = 7
OPEN_EXISTING = 3
FILE_FLAG_DELETE_ON_CLOSE = 0x04000000
FILE_FLAG_BACKUP_SEMANTICS = 0x02000000
FILE_DISPOSITION_INFO = 4


class Lab:
    """Fresh branches for one run: <work>\\<name>\\{upper,lower,logs}."""

    n = 0

    def __init__(self, cid):
        Lab.n += 1
        self.dir = os.path.join(WORK, f"{cid}-{Lab.n}")
        if os.path.exists(self.dir):
            shutil.rmtree(self.dir)
        self.upper = os.path.join(self.dir, "upper")
        self.lower = os.path.join(self.dir, "lower")
        os.makedirs(self.upper)
        os.makedirs(self.lower)
        self.mount = Mount(ARGS.exe, ARGS.drive, self.upper, [self.lower], os.path.join(self.dir, "logs"), name=cid)

    def put(self, branch, rel, data):
        p = os.path.join(self.upper if branch == "up" else self.lower, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w", encoding="utf-8") as f:
            f.write(data)

    def u(self, rel=""):
        return os.path.join(self.mount.root, rel)


def tree(root):
    """{relative path: content or '<dir>'} of a folder tree (files read as text)."""
    out = {}
    for dirpath, dirnames, filenames in os.walk(root):
        rel = os.path.relpath(dirpath, root)
        for d in dirnames:
            out[os.path.normpath(os.path.join(rel, d)) + "\\"] = "<dir>"
        for f in filenames:
            p = os.path.join(dirpath, f)
            try:
                with open(p, "rb") as fh:
                    out[os.path.normpath(os.path.join(rel, f))] = fh.read().decode("utf-8", "replace")
            except OSError as e:
                out[os.path.normpath(os.path.join(rel, f))] = f"<unreadable {e.winerror}>"
    return out


def view(lab, probes):
    v = tree(lab.u())
    for p in probes:
        v["probe " + p] = "visible" if os.path.exists(lab.u(p)) else "hidden"
    return v


def run_window(cid, point, setup, pre, op, expect_after, probes=()):
    """One kill at `point`. Returns (state, detail): state is 'before' or 'after'."""
    lab = Lab(cid)
    setup(lab)
    lower_before = tree(lab.lower)
    m = lab.mount
    m.start(extra=["--test-crash-at", point])
    try:
        if pre:
            pre(lab)
        before = view(lab, probes)
        after = expect_after(dict(before))
        try:
            op(lab)
            op_result = "returned"
        except OSError as e:
            op_result = f"raised {type(e).__name__} {e.winerror}"
            if e.winerror == 5:
                op_result += f"; {OPERATION_REFUSED}"
        code = m.wait_exit(10)
    finally:
        if m.running():
            m.stop()
        else:
            m.kill()
    assert code == 99, f"{point}: the process did not end at the crash point (exit code {code}; op {op_result})"
    m.start(extra=[])
    try:
        crash = view(lab, probes)
    finally:
        m.stop()
    assert tree(lab.lower) == lower_before, f"{point}: the lower branch changed"
    if crash == before:
        state = "before"
    elif crash == after:
        state = "after"
    else:
        raise AssertionError(f"{point}: after the kill the view is neither the old nor the new one: "
                             f"crash={crash} before={before} after={after}")
    return state, f"{point}: {state} (op {op_result})"


def windows(cid, points, setup, pre, op, expect_after, probes=()):
    details = []
    for p in points:
        details.append(run_window(cid, p, setup, pre, op, expect_after, probes)[1])
    return "; ".join(details)


def moved(view_, old, new):
    """The view with entry `old` (and everything below it) renamed to `new`."""
    out = {}
    for k, v in view_.items():
        if k.startswith("probe "):
            out[k] = v
        elif k == old or k == old + "\\" or k.startswith(old + "\\"):
            out[new + k[len(old):]] = v
        else:
            out[k] = v
    return out


# ---------------------------------------------------------------------------------------- checks

def lower_dir_with_old_file(lab):
    lab.put("lo", "d\\old.txt", "OLD")


def delete_d(lab):
    os.remove(lab.u("d\\old.txt"))
    os.rmdir(lab.u("d"))


def cw1_folder_created_again():
    """CW1: kill while a deleted folder is created again; its old lower content never shows.

    @relation(ISSUE-01, REQ-CRASH-02, REQ-CRASH-05, scope=function)
    """
    return windows("CW1", ["create.after-entry", "newentry.after-opaque", "newentry.after-unhide"],
                   lower_dir_with_old_file, delete_d, lambda lab: os.mkdir(lab.u("d")),
                   lambda v: {**v, "d\\": "<dir>"}, probes=["d\\old.txt"])


def cw2_folder_renamed_onto_deleted_name():
    """CW2: kill while a folder is renamed onto the name of a deleted lower folder.

    @relation(ISSUE-01, REQ-CRASH-01, REQ-CRASH-02, REQ-CRASH-05, scope=function)
    """
    def setup(lab):
        lower_dir_with_old_file(lab)
        lab.put("up", "s\\new.txt", "NEW")
    return windows("CW2", ["rename.after-move", "newentry.after-opaque", "newentry.after-unhide"],
                   setup, delete_d, lambda lab: os.rename(lab.u("s"), lab.u("d")),
                   lambda v: moved(v, "s", "d"), probes=["d\\old.txt"])


def cw3_lower_file_renamed():
    """CW3: kill while a lower-only file is renamed; it is never visible under both names.

    @relation(ISSUE-02, REQ-CRASH-01, REQ-CRASH-03, REQ-CRASH-05, scope=function)
    """
    return windows("CW3", ["copyup.after-temp", "rename.after-copyup", "rename.after-whiteout", "rename.after-move"],
                   lambda lab: lab.put("lo", "a.txt", "A"), None, lambda lab: os.rename(lab.u("a.txt"), lab.u("b.txt")),
                   lambda v: moved(v, "a.txt", "b.txt"))


def cw4_file_in_both_branches_renamed():
    """CW4: kill while a file that is in upper and lower is renamed; the old lower text never
    shows under the old name.

    @relation(ISSUE-02, REQ-CRASH-01, REQ-CRASH-05, scope=function)
    """
    def setup(lab):
        lab.put("lo", "a.txt", "LOWER")
        lab.put("up", "a.txt", "UPPER")
    return windows("CW4", ["rename.after-whiteout", "rename.after-move"], setup, None,
                   lambda lab: os.rename(lab.u("a.txt"), lab.u("b.txt")), lambda v: moved(v, "a.txt", "b.txt"))


def merged_dir(lab):
    lab.put("lo", "m\\x.txt", "X")
    lab.put("lo", "m\\gone.txt", "G")
    lab.put("lo", "m\\sub\\y.txt", "Y")
    lab.put("up", "m\\u.txt", "U")


def cw5_merged_folder_renamed():
    """CW5: kill while a merged folder is renamed; deleted children never come back and the
    folder is never visible under both names.

    @relation(ISSUE-03, REQ-CRASH-01, REQ-CRASH-05, scope=function)
    """
    return windows("CW5", ["rename.after-whiteout", "rename.after-move", "rename.after-old-markers"], merged_dir,
                   lambda lab: os.remove(lab.u("m\\gone.txt")), lambda lab: os.rename(lab.u("m"), lab.u("n")),
                   lambda v: moved(v, "m", "n"), probes=["m\\gone.txt", "n\\gone.txt"])


def cw6_merged_folder_case_rename():
    """CW6: kill while a merged folder is renamed to another case only; deleted children never
    come back. (The folder is "md" -> "Md": WinFsp keeps the open name in upper case and does
    not pass a rename to the all-upper-case name to the file system at all.)

    @relation(ISSUE-03, REQ-CRASH-02, REQ-CRASH-05, scope=function)
    """
    def setup(lab):
        lab.put("lo", "md\\x.txt", "X")
        lab.put("lo", "md\\gone.txt", "G")
        lab.put("up", "md\\u.txt", "U")
    return windows("CW6", ["rename.case.after-opaque", "rename.after-move"], setup,
                   lambda lab: os.remove(lab.u("md\\gone.txt")), lambda lab: os.rename(lab.u("md"), lab.u("Md")),
                   lambda v: moved(v, "md", "Md"), probes=["Md\\gone.txt"])


def without(v, *names):
    return {k: val for k, val in v.items() if not any(k == n or k == n + "\\" or k.startswith(n + "\\") for n in names)}


def cw7_reported_delete_survives_a_kill():
    """CW7: the process dies in Cleanup before it deleted anything, so WinFsp reports the delete
    as done. After the next mount the name is gone: upper-only, lower-only and both-sides files,
    and a lower-only folder.

    @relation(ISSUE-04, REQ-CRASH-04, REQ-CRASH-06, REQ-CRASH-05, scope=function)
    """
    def setup(lab):
        lab.put("up", "u.txt", "U")
        lab.put("lo", "l.txt", "L")
        lab.put("lo", "b.txt", "LOWER")
        lab.put("up", "b.txt", "UPPER")
        os.makedirs(os.path.join(lab.lower, "dl"))
        lab.put("lo", "keep.txt", "K")
    out = []
    for name, fn in (("u.txt", os.remove), ("l.txt", os.remove), ("b.txt", os.remove), ("dl", os.rmdir)):
        state, detail = run_window("CW7", "cleanup.before-delete", setup, None, lambda lab, n=name, f=fn: f(lab.u(n)),
                                   lambda v, n=name: without(v, n))
        assert "returned" in detail, f"{name}: the delete did not report success ({detail}); the check proves nothing"
        assert state == "after", f"{name}: a delete that was reported as done came back ({detail})"
        out.append(f"{name}: {detail}")
    return "; ".join(out)


def open_handle(path, access, flags=0):
    h = k32.CreateFileW(path, access, SHARE_ALL, None, OPEN_EXISTING, flags | FILE_FLAG_BACKUP_SEMANTICS, None)
    if h in (None, INVALID):
        raise OSError(ctypes.get_last_error(), "CreateFileW failed", path)
    return h


def set_disposition(h, delete):
    b = ctypes.c_ubyte(1 if delete else 0)
    if not k32.SetFileInformationByHandle(h, FILE_DISPOSITION_INFO, ctypes.byref(b), 1):
        raise OSError(ctypes.get_last_error(), "SetFileInformationByHandle failed")


def cw8_delete_on_close_kill_before_the_delete():
    """CW8: an entry opened with FILE_FLAG_DELETE_ON_CLOSE as its only handle and closed; the
    process dies in the Cleanup that deletes it. A delete-on-close handle records no delete
    intent (REQ-CRASH-04): its delete is done only when that Cleanup has run.

    - kill at cleanup.before-delete (before the delete starts): after the next mount the OLD
      view shows exactly, for a file only in upper, a file only in lower, a file in both
      branches, and an empty folder only in upper, only in lower and in both branches. The
      CloseHandle of the program returned success (checked): this is the accepted gap of
      ISSUE-21, and the check proves that it leaves the old view and no half state.
    - kill at delete.after-whiteout (the whiteout is written, the upper entry not yet removed):
      OLD for a file and a folder in both branches (the upper entry wins); NEW for a file and a
      folder only in lower (the whiteout is the whole delete). No intent makes the next mount
      finish anything.

    @relation(ISSUE-21, REQ-CRASH-04, REQ-CRASH-06, REQ-CRASH-05, scope=function)
    """
    def setup(lab):
        lab.put("up", "u.tmp", "U")
        lab.put("lo", "l.tmp", "L")
        lab.put("lo", "b.tmp", "LOWER")
        lab.put("up", "b.tmp", "UPPER")
        for root, names in ((lab.upper, ("du", "db")), (lab.lower, ("dl", "db"))):
            for d in names:
                os.makedirs(os.path.join(root, d))

    def doc(path):
        h = open_handle(path, GENERIC_READ | DELETE, FILE_FLAG_DELETE_ON_CLOSE)
        if not k32.CloseHandle(h):
            raise OSError(ctypes.get_last_error(), "CloseHandle failed")
    cases = [(n, "cleanup.before-delete", "before") for n in ("u.tmp", "l.tmp", "b.tmp", "du", "dl", "db")]
    cases += [("b.tmp", "delete.after-whiteout", "before"), ("db", "delete.after-whiteout", "before"),
              ("l.tmp", "delete.after-whiteout", "after"), ("dl", "delete.after-whiteout", "after")]
    out = []
    for name, point, want in cases:
        state, detail = run_window("CW8", point, setup, None, lambda lab, n=name: doc(lab.u(n)),
                                   lambda v, n=name: without(v, n))
        assert "returned" in detail, f"{name}: CloseHandle did not return success ({detail}); the check proves nothing"
        assert state == want, f"{name} at {point}: expected the {'old' if want == 'before' else 'new'} view ({detail})"
        out.append(f"{name}: {detail}")
    return "; ".join(out)


def cw9_kill_inside_set_delete():
    """CW9: the process dies inside SetDelete, right after the intent was recorded. The delete
    was not reported as done, so the view may be the old or the new one; the recorded intent
    makes it the new one.

    @relation(ISSUE-04, REQ-CRASH-04, REQ-CRASH-05, scope=function)
    """
    def setup(lab):
        lab.put("lo", "b.txt", "LOWER")
        lab.put("up", "b.txt", "UPPER")
    state, detail = run_window("CW9", "setdelete.after-intent", setup, None, lambda lab: os.remove(lab.u("b.txt")),
                               lambda v: without(v, "b.txt"))
    return detail


def cw10_withdrawn_request_and_hard_kill():
    """CW10: two handles stay open while the process is killed from outside (TerminateProcess by
    PID): on one file the delete request was taken back (SetDelete true, then false), on the
    other it was not. After the next mount the first file is there with its content, the second
    one is gone.

    @relation(ISSUE-04, REQ-CRASH-04, REQ-CRASH-06, scope=function)
    """
    lab = Lab("CW10")
    lab.put("up", "stay.txt", "STAY")
    lab.put("lo", "pending.txt", "PENDING")
    lower_before = tree(lab.lower)
    m = lab.mount
    m.start()
    hs = []
    try:
        h1 = open_handle(lab.u("stay.txt"), GENERIC_READ | DELETE)
        hs.append(h1)
        set_disposition(h1, True)
        set_disposition(h1, False)
        h2 = open_handle(lab.u("pending.txt"), GENERIC_READ | DELETE)
        hs.append(h2)
        set_disposition(h2, True)
        m.kill()
    finally:
        for h in hs:
            k32.CloseHandle(h)
        m.kill()
    m.start()
    try:
        v = view(lab, [])
    finally:
        m.stop()
    assert tree(lab.lower) == lower_before, "the lower branch changed"
    assert v == {"stay.txt": "STAY"}, f"view after the kill: {v}"
    return "taken-back request: file kept; open request: finished at the next mount"


def cw11_copy_up():
    """CW11: kill during a copy-up (the copy is complete in the temp folder, not moved yet); the
    file shows its old content and the temp folder is empty after the new mount.

    @relation(REQ-COW-01, REQ-CRASH-06, REQ-CRASH-05, scope=function)
    """
    def append(lab):
        with open(lab.u("a.txt"), "ab") as f:
            f.write(b"+Z")
    detail = windows("CW11", ["copyup.after-temp"], lambda lab: lab.put("lo", "a.txt", "A"), None, append,
                     lambda v: {**v, "a.txt": "A+Z"})
    tmp = os.path.join(WORK, f"CW11-{Lab.n}", "upper", ".unionfs", ".copyup_TMP~")
    left = sorted(os.listdir(tmp)) if os.path.isdir(tmp) else []
    # the temp copy is gone; the journal is made only at the first delete request
    assert left == [], f"temp folder after the remount: {left}"
    return detail


ERROR_ACCESS_DENIED, ERROR_SHARING_VIOLATION, ERROR_OPERATION_ABORTED = 5, 32, 995
FILE_SHARE_READ_WRITE = 3


def open_shared(path, access, share, flags=0):
    """CreateFileW with an explicit share mode. Returns (handle, None) or (None, Windows error)."""
    h = k32.CreateFileW(path, access, share, None, OPEN_EXISTING, flags | FILE_FLAG_BACKUP_SEMANTICS, None)
    if h in (None, INVALID):
        return None, ctypes.get_last_error()
    return h, None


GENERIC_WRITE = 0x40000000
FILE_END = 2
k32.WriteFile.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD, ctypes.POINTER(wintypes.DWORD), ctypes.c_void_p]
k32.SetFilePointerEx.argtypes = [wintypes.HANDLE, ctypes.c_longlong, ctypes.c_void_p, wintypes.DWORD]
k32.FlushFileBuffers.argtypes = [wintypes.HANDLE]


def append_and_flush(h, data):
    """Writes `data` at the end of the file through handle `h`, then FlushFileBuffers: the data
    has reached the file system process (and its upper file) when this returns."""
    if not k32.SetFilePointerEx(h, 0, None, FILE_END):
        raise OSError(ctypes.get_last_error(), "SetFilePointerEx failed")
    n = wintypes.DWORD(0)
    buf = ctypes.create_string_buffer(data, len(data))
    if not k32.WriteFile(h, buf, len(data), ctypes.byref(n), None) or n.value != len(data):
        raise OSError(ctypes.get_last_error(), "WriteFile failed")
    if not k32.FlushFileBuffers(h):
        raise OSError(ctypes.get_last_error(), "FlushFileBuffers failed")


def journal_path(lab):
    return os.path.join(lab.upper, ".unionfs", ".copyup_TMP~", "delete-intents.log")


def journal_lines(lab):
    """The lines of the delete-intent journal of the union (none when the file does not exist;
    the journal is made at the first delete request). Readable while mounted: the file system
    opens it with FILE_SHARE_READ."""
    p = journal_path(lab)
    if not os.path.exists(p):
        return []
    with open(p, encoding="utf-8", errors="replace") as f:
        return [ln for ln in f.read().splitlines() if ln.strip()]


def open_intent_lines(lines):
    """The `I` lines whose intent no later `D` line closed (what the next mount would finish)."""
    live = {}
    for ln in lines:
        f = ln.split(" ")
        if f[0] == "I" and len(f) > 1:
            live[f[1]] = ln
        elif f[0] == "D" and len(f) > 1:
            live.pop(f[1], None)
    return list(live.values())


def hidden_marker(lab, name):
    return os.path.exists(os.path.join(lab.upper, ".unionfs", name + "_HIDDEN~"))


def cw12_run(kill, write):
    """One run of CW12 (see there). Returns a short detail text."""
    lab = Lab("CW12")
    lab.put("up", "u.tmp", "U")
    lab.put("lo", "l.tmp", "L")
    lab.put("lo", "keep.txt", "K")
    lower_before = tree(lab.lower)
    m = lab.mount
    m.start()
    hs = []
    expect = {"keep.txt": "K"}
    try:
        for name, old in (("u.tmp", "U"), ("l.tmp", "L")):
            h2 = open_handle(lab.u(name), GENERIC_READ | (GENERIC_WRITE if write else 0))
            hs.append(h2)
            k32.CloseHandle(open_handle(lab.u(name), GENERIC_READ | DELETE, FILE_FLAG_DELETE_ON_CLOSE))
            h, err = open_shared(lab.u(name), GENERIC_READ, SHARE_ALL)
            if h is not None:
                k32.CloseHandle(h)
            assert err == ERROR_ACCESS_DENIED, f"{name}: WinFsp does not have the delete pending (open gave {err}); the check proves nothing"
            if write:
                append_and_flush(h2, b"+W")
            expect[name] = old + ("+W" if write else "")
        lines = journal_lines(lab)
        assert lines == [], f"a delete-on-close handle wrote to the journal: {lines}"
        if kill:
            m.kill()
        else:
            for h in hs:
                k32.CloseHandle(h)
            hs.clear()
            gone = [n for n in ("u.tmp", "l.tmp") if os.path.exists(lab.u(n))]
            assert gone == [], f"the last handle closed, but these names are still there: {gone}"
            expect = {"keep.txt": "K"}
    finally:
        for h in hs:
            k32.CloseHandle(h)
        if m.running():
            if kill:
                m.kill()
            else:
                m.stop()
    if kill:
        left = open_intent_lines(journal_lines(lab))
        assert left == [], f"the killed run left delete intents that the next mount would finish: {left}"
    for rnd in (1, 2):
        m.start()
        try:
            v = view(lab, [])
            lines = journal_lines(lab)
        finally:
            m.stop()
        assert v == expect, f"mount {rnd} after the {'kill' if kill else 'close'}: view {v}, expected {expect}"
        assert lines == [], f"mount {rnd}: journal lines {lines}"
        if kill:
            marks = [n for n in ("u.tmp", "l.tmp") if hidden_marker(lab, n)]
            assert marks == [], f"mount {rnd}: whiteout markers for {marks}"
    assert tree(lab.lower) == lower_before, "the lower branch changed"
    if not kill:
        return "no kill: both files gone when the second handle closed, and after two new mounts"
    return (f"kill{' after a write' if write else ''}: old view after two new mounts "
            f"(u.tmp={expect['u.tmp']!r}, l.tmp={expect['l.tmp']!r}), no whiteout marker, no journal record")


def cw12_delete_on_close_with_a_second_handle():
    """CW12: a file is opened twice; the handle opened with FILE_FLAG_DELETE_ON_CLOSE is closed
    while the second handle stays open, so WinFsp has the delete pending (a new open fails with
    error 5). Upper-only file and lower-only file.

    Rule (REQ-CRASH-04): a delete-on-close handle records no delete intent; on Windows the delete
    happens when the last handle closes, and until then the name still exists. So:

    - kill (TerminateProcess by PID) while the second handle is open: after the next mount the
      OLD view shows exactly: the file with its full content, no whiteout marker for it, and no
      journal record that a later mount would finish (checked on the killed run's journal and
      again after a second mount).
    - the same with "+W" written through the second handle (and flushed) after the delete-on-close
      handle closed: the expected content is the old content plus "+W" (U+W, L+W; the lower file
      is copied up by the write). Why: the write completed and reached the upper file before the
      kill, a kill undoes no completed write, and the delete never happened, so the old view of
      the delete is the file with this content.
    - control without a kill: when the second handle closes, the last Cleanup deletes the file;
      it is gone and stays gone after two new mounts.

    @relation(ISSUE-21, REQ-CRASH-04, REQ-CRASH-06, scope=function)
    """
    return "; ".join([cw12_run(True, False), cw12_run(True, True), cw12_run(False, False)])


def cw13_refused_delete_on_close_open():
    """CW13: another handle holds the file without FILE_SHARE_DELETE, so WinFsp refuses an open
    with FILE_FLAG_DELETE_ON_CLOSE (sharing violation) after the Open callback. The process dies
    in the Close that WinFsp sends for the refused open. After the next mount the file must still
    be there with its content (upper-only and lower-only file): a refused open requested nothing.

    @relation(ISSUE-21, REQ-CRASH-04, REQ-CRASH-06, REQ-CRASH-05, scope=function)
    """
    out = []
    for name, branch in (("u.txt", "up"), ("l.txt", "lo")):
        lab = Lab("CW13")
        lab.put(branch, name, "DATA")
        lab.put("lo", "keep.txt", "K")
        lower_before = tree(lab.lower)
        m = lab.mount
        m.start(extra=["--test-crash-at", "close.doc-handle"])
        holder = None
        try:
            before = view(lab, [])
            holder, err = open_shared(lab.u(name), GENERIC_READ, FILE_SHARE_READ_WRITE)
            assert holder is not None, f"{name}: the holder handle failed ({err})"
            h, err = open_shared(lab.u(name), GENERIC_READ | DELETE, SHARE_ALL, FILE_FLAG_DELETE_ON_CLOSE)
            if h is not None:
                k32.CloseHandle(h)
            # 32: WinFsp refused the open; 995: the process ended in the Close of the refused open
            # before the driver completed the open (the exit code below proves which Close it was)
            assert h is None and err in (ERROR_SHARING_VIOLATION, ERROR_OPERATION_ABORTED), \
                f"{name}: the delete-on-close open gave {err}, not a refusal"
            code = m.wait_exit(10)
        finally:
            if holder is not None:
                k32.CloseHandle(holder)
            if m.running():
                m.stop()
            else:
                m.kill()
        assert code == 99, f"{name}: the process did not end in the Close of the refused open (exit code {code})"
        m.start()
        try:
            after = view(lab, [])
        finally:
            m.stop()
        assert tree(lab.lower) == lower_before, f"{name}: the lower branch changed"
        assert after == before, f"{name}: the refused delete-on-close open changed the view: {after} (before {before})"
        out.append(f"{name}: kept")
    return "; ".join(out)


def cw14_delete_on_close_writes_no_journal_line():
    """CW14: no delete-on-close sequence writes a line to the delete-intent journal. One mount,
    for an upper-only and a lower-only file each, with and without a write:

    - refused: a holder handle without FILE_SHARE_DELETE (the write goes through it), then an
      open with FILE_FLAG_DELETE_ON_CLOSE that WinFsp refuses (error 32); the file stays.
    - sole: the delete-on-close handle is the only handle (the write goes through it); it closes
      and the file is gone.
    - second: a second handle is open, the delete-on-close handle (the write goes through it)
      closes, the delete is pending (error 5), then the second handle closes and the file is gone.
    - an empty upper-only and an empty lower-only folder, deleted through a delete-on-close
      handle that is their only handle.

    After every sequence the journal has no line (the file is not even made). A control with
    SetDelete(true) then shows that the check sees an intent when one is written. The control
    also checks the journal of the running exe (REQ-FMT-05): it is the file delete-intents.log in
    the folder .copyup_TMP~ of the folder .unionfs of the upper branch, the line is
    "I <seq> U <file-id> u:" and the union path of ctl.txt, a delete of the file from outside
    fails with error 32 while the union runs, and
    SetDelete(false) writes "D <seq>". The view after a new mount is the expected one.

    @relation(REQ-CRASH-04, REQ-FMT-05, scope=function)
    """
    lab = Lab("CW14")
    seqs = [(case, write, branch) for case in ("refused", "sole", "second") for write in (False, True)
            for branch in ("up", "lo")]
    names = {s: f"{s[0]}-{'w' if s[1] else 'r'}-{s[2]}.txt" for s in seqs}
    for s, name in names.items():
        lab.put(s[2], name, "DATA")
    lab.put("up", "ctl.txt", "CTL")
    dirs = (("dir-up", lab.upper), ("dir-lo", lab.lower))
    for d, root in dirs:
        os.makedirs(os.path.join(root, d))
    lower_before = tree(lab.lower)
    expect = {"ctl.txt": "CTL"}
    m = lab.mount
    m.start()
    try:
        for (case, write, _branch), name in names.items():
            p = lab.u(name)
            acc = GENERIC_READ | (GENERIC_WRITE if write else 0)
            if case == "refused":
                holder, err = open_shared(p, acc, FILE_SHARE_READ_WRITE)
                assert holder is not None, f"{name}: the holder handle failed ({err})"
                try:
                    if write:
                        append_and_flush(holder, b"+W")
                    h, err = open_shared(p, GENERIC_READ | DELETE, SHARE_ALL, FILE_FLAG_DELETE_ON_CLOSE)
                    if h is not None:
                        k32.CloseHandle(h)
                    assert h is None and err == ERROR_SHARING_VIOLATION, f"{name}: the open gave {err}, not a refusal"
                finally:
                    k32.CloseHandle(holder)
                expect[name] = "DATA" + ("+W" if write else "")
                assert os.path.exists(p), f"{name}: a refused open deleted the file"
            else:
                second = open_handle(p, GENERIC_READ) if case == "second" else None
                try:
                    h = open_handle(p, acc | DELETE, FILE_FLAG_DELETE_ON_CLOSE)
                    if write:
                        append_and_flush(h, b"+W")
                    k32.CloseHandle(h)
                    if second is not None:
                        h, err = open_shared(p, GENERIC_READ, SHARE_ALL)
                        if h is not None:
                            k32.CloseHandle(h)
                        assert err == ERROR_ACCESS_DENIED, f"{name}: the delete is not pending (open gave {err})"
                        lines = journal_lines(lab)
                        assert lines == [], f"{name}: journal lines while the delete is pending: {lines}"
                finally:
                    if second is not None:
                        k32.CloseHandle(second)
                assert not os.path.exists(p), f"{name}: still there after the last handle closed"
            lines = journal_lines(lab)
            assert lines == [], f"after {name}: journal lines {lines}"
        for d, _root in dirs:  # an empty folder, the delete-on-close handle as its only handle
            k32.CloseHandle(open_handle(lab.u(d), GENERIC_READ | DELETE, FILE_FLAG_DELETE_ON_CLOSE))
            assert not os.path.exists(lab.u(d)), f"{d}: still there after its only handle closed"
            lines = journal_lines(lab)
            assert lines == [], f"after {d}: journal lines {lines}"
        assert not os.path.exists(journal_path(lab)), "the journal file was made, although no delete was requested"
        h = open_handle(lab.u("ctl.txt"), GENERIC_READ | DELETE)
        removed = None
        try:
            set_disposition(h, True)
            ctl = open_intent_lines(journal_lines(lab))
            try:   # REQ-FMT-05: the mounted union holds its journal without delete sharing
                os.remove(journal_path(lab))
                removed = "deleted"
            except OSError as e:
                removed = getattr(e, "winerror", None)
            set_disposition(h, False)
            after = journal_lines(lab)
        finally:
            k32.CloseHandle(h)
        assert len(ctl) == 1, f"control: SetDelete(true) did not show as one open intent: {ctl}"
        # REQ-FMT-05: the line form on disk, written by the running exe in the upper branch
        mt = re.fullmatch(r"I (\d+) U [0-9a-f]+ u:\\ctl\.txt", ctl[0])
        assert mt, f"control: the intent line is not 'I <seq> U <file-id> u:' and the union path of ctl.txt: {ctl[0]!r}"
        assert removed == ERROR_SHARING_VIOLATION, f"control: the journal of the mounted union could be removed from outside ({removed})"
        assert after and after[-1] == f"D {mt.group(1)}", f"control: SetDelete(false) wrote no 'D {mt.group(1)}' line: {after[-2:]}"
        v = view(lab, [])
    finally:
        m.stop()
    assert v == expect, f"view: {v}, expected {expect}"
    m.start()
    try:
        v2 = view(lab, [])
    finally:
        m.stop()
    assert v2 == expect, f"view after a new mount: {v2}, expected {expect}"
    assert tree(lab.lower) == lower_before, "the lower branch changed"
    return (f"{len(seqs)} file sequences and {len(dirs)} folder deletes: no journal line; control SetDelete: "
            "1 open intent; view correct after a new mount")


# ------------------------------------------------------- ISSUE-23: a pending delete while the entry moves

FILE_WRITE_ATTRIBUTES = 0x100
FILE_BASIC_INFO, FILE_RENAME_INFO = 0, 3
FILE_ATTRIBUTE_HIDDEN, FILE_ATTRIBUTE_DIRECTORY = 0x2, 0x10


class FileBasicInfo(ctypes.Structure):
    _fields_ = [("creation", ctypes.c_longlong), ("access", ctypes.c_longlong), ("write", ctypes.c_longlong),
                ("change", ctypes.c_longlong), ("attributes", wintypes.DWORD)]


def set_attributes(h, attributes):
    """SetFileInformationByHandle(FileBasicInfo) with only the attributes (times 0 = unchanged)."""
    info = FileBasicInfo(0, 0, 0, 0, attributes)
    if not k32.SetFileInformationByHandle(h, FILE_BASIC_INFO, ctypes.byref(info), ctypes.sizeof(info)):
        raise OSError(ctypes.get_last_error(), "SetFileInformationByHandle(FileBasicInfo) failed")


def rename_by_handle(h, new_path):
    """SetFileInformationByHandle(FileRenameInfo) to the full path `new_path` (no replace). The
    open handle is the only way to rename an entry whose delete is pending: an open by name fails
    then with error 5 (STATUS_DELETE_PENDING)."""
    name = new_path.encode("utf-16-le")
    # FILE_RENAME_INFO on x64: BOOLEAN ReplaceIfExists (8 bytes with padding), HANDLE RootDirectory,
    # DWORD FileNameLength, WCHAR FileName[]
    size = 20 + len(name) + 2
    buf = ctypes.create_string_buffer(size)
    ctypes.memmove(ctypes.addressof(buf) + 16, ctypes.byref(wintypes.DWORD(len(name))), 4)
    ctypes.memmove(ctypes.addressof(buf) + 20, name, len(name))
    if not k32.SetFileInformationByHandle(h, FILE_RENAME_INFO, buf, size):
        raise OSError(ctypes.get_last_error(), "SetFileInformationByHandle(FileRenameInfo) failed")


def pending_window(cid, point, setup, target, then, op, names, is_dir=False, early=None):
    """One ISSUE-23 run. A handle of `target` stays open; SetDelete(true) through it (for `then` ==
    "taken back" followed by SetDelete(false)); then `op(lab, h, early_handles)` copies the entry
    up or renames it. With a crash `point` the process must end there (exit code 99); with point
    None, `op` completes and the process is killed from outside (TerminateProcess by PID) while
    the handle is still open. For `then` == "replaced" the upper entry is replaced by hand after
    the kill (another file or folder of the same name: a new file ID). `early(lab)` opens handles
    before the delete is asked for (a named stream must be open before: WinFsp refuses to open a
    stream of a file whose delete is pending). Returns the view of the next mount without
    keep.txt: a dict {name: content}."""
    lab = Lab(cid)
    setup(lab)
    lab.put("lo", "keep.txt", "K")
    lower_before = tree(lab.lower)
    m = lab.mount
    m.start(extra=["--test-crash-at", point] if point else [])
    hs = []
    op_result = "not run"
    try:
        extra = early(lab) if early else []
        hs.extend(extra)
        acc = GENERIC_READ | DELETE | FILE_WRITE_ATTRIBUTES | (0 if is_dir else GENERIC_WRITE)
        h = open_handle(lab.u(target), acc)
        hs.append(h)
        set_disposition(h, True)
        if then == "taken back":
            set_disposition(h, False)
        try:
            op(lab, h, extra)
            op_result = "returned"
        except OSError as e:
            op_result = f"raised error {e.winerror if e.winerror is not None else e.errno}"
        if point:
            code = m.wait_exit(10)
        else:
            code = None
            m.kill()
    finally:
        if m.running():
            m.kill()
        for x in hs:
            k32.CloseHandle(x)
    at = point or "a hard kill after the operation"
    if point:
        assert code == 99, f"{target} {then}: the process did not end at {point} (exit code {code}; op {op_result})"
    else:
        assert op_result == "returned", f"{target} {then}: the operation failed before the kill ({op_result})"
    if then == "replaced":
        in_upper = [n for n in names if os.path.exists(os.path.join(lab.upper, n))]
        p = os.path.join(lab.upper, in_upper[0] if in_upper else names[0])
        if is_dir:
            if os.path.isdir(p):
                os.rmdir(p)
            os.makedirs(p)
        else:
            if os.path.exists(p):
                os.remove(p)
            with open(p, "w", encoding="utf-8") as f:
                f.write("NEW")
    m.start()
    try:
        v = view(lab, [])
    finally:
        m.stop()
    assert tree(lab.lower) == lower_before, f"{target} at {at}: the lower branch changed"
    assert v.get("keep.txt") == "K", f"{target} at {at}: keep.txt is wrong: {v}"
    v.pop("keep.txt")
    return v, f"{at}, {then}: {v or 'deleted'} (op {op_result})"


def pending_cases(cid, cases):
    """Runs (point, then, target, names, is_dir, content, setup, op, early) cases. "pending": the
    next mount must have finished the delete (no name of the entry is visible). "taken back" and
    "replaced": the entry must stay, under exactly one of its names, with its content (the
    replaced one with "NEW")."""
    out, bad = [], []
    for point, then, target, names, is_dir, content, setup, op, early in cases:
        v, detail = pending_window(cid, point, setup, target, then, op, names, is_dir, early)
        if then == "pending":
            if v != {}:
                bad.append(f"a pending delete was lost: {target}: {detail}")
        else:
            want = "<dir>" if is_dir else ("NEW" if then == "replaced" else content)
            keys = [n + "\\" if is_dir else n for n in names]
            if not (len(v) == 1 and next(iter(v)) in keys and next(iter(v.values())) == want):
                bad.append(f"the entry was deleted or changed, but nobody asked for that delete: {target}: {detail}")
        out.append(f"{target}: {detail}")
    assert not bad, f"{len(bad)} of {len(cases)} runs failed: " + "; ".join(bad)
    return "; ".join(out)


def write_through(lab, h, _early):
    append_and_flush(h, b"+W")


def cw15_pending_delete_and_copy_up():
    """CW15: a delete is pending on a lower-only entry (SetDelete(true), the handle stays open),
    then the entry is copied up: a write to the file, an attribute change of the folder. The
    process ends between the move of the upper copy into place and the new journal record
    (copyup.after-move), and for the file also before the move (copyup.after-temp). After the
    next mount the entry is gone. Negative cases: the delete taken back before the copy-up
    (SetDelete(false)): the entry stays; the upper copy replaced by hand after the kill: it stays.

    @relation(ISSUE-23, REQ-CRASH-04, REQ-CRASH-06, REQ-CRASH-05, scope=function)
    """
    def file_setup(lab):
        lab.put("lo", "a.txt", "L")

    def dir_setup(lab):
        os.makedirs(os.path.join(lab.lower, "d"))

    def attr(lab, h, _early):
        set_attributes(h, FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_DIRECTORY)
    cases = []
    for point in ("copyup.after-temp", "copyup.after-move"):
        for then in ("pending", "taken back", "replaced"):
            cases.append((point, then, "a.txt", ["a.txt"], False, "L", file_setup, write_through, None))
    for then in ("pending", "taken back", "replaced"):
        cases.append(("copyup.after-move", then, "d", ["d"], True, "<dir>", dir_setup, attr, None))
    return pending_cases("CW15", cases)


def cw16_pending_delete_and_stream_copy_up():
    """CW16: a named stream of a lower-only file is open, then a delete is pending on the file
    (SetDelete(true) through a second handle that stays open), then a write to the stream copies
    the file up (with all its streams). The process ends right after the move of the copy
    (copyup.stream.after-move), or it is killed from outside after the write returned. After the
    next mount the file is gone. Negative cases: the delete taken back before the write; the upper
    copy replaced by hand after the kill.

    @relation(ISSUE-23, REQ-CRASH-04, REQ-CRASH-06, REQ-CRASH-05, scope=function)
    """
    def setup(lab):
        lab.put("lo", "a.txt", "L")
        with open(os.path.join(lab.lower, "a.txt:s"), "w", encoding="utf-8") as f:
            f.write("S")

    def early(lab):
        return [open_handle(lab.u("a.txt:s"), GENERIC_READ | GENERIC_WRITE)]

    def write_stream(lab, h, early_handles):
        append_and_flush(early_handles[0], b"+W")
    cases = []
    for point in ("copyup.stream.after-move", None):
        for then in ("pending", "taken back", "replaced"):
            cases.append((point, then, "a.txt", ["a.txt"], False, "L", setup, write_stream, early))
    return pending_cases("CW16", cases)


def cw17_pending_delete_and_rename():
    """CW17: a delete is pending on an entry (SetDelete(true), the handle stays open), then the
    entry is renamed through that handle (a lower-only file, an upper-only file, a lower-only
    folder). The process ends after the copy-up under the old name (rename.after-copyup), after
    the move (rename.after-move), or after every step on disk (rename.before-rekey). After the
    next mount the entry is gone under both names. Negative cases at rename.after-move: the delete
    taken back before the rename; the moved upper entry replaced by hand after the kill.

    @relation(ISSUE-23, REQ-CRASH-04, REQ-CRASH-06, REQ-CRASH-05, scope=function)
    """
    def setup_lower(lab):
        lab.put("lo", "a.txt", "A")

    def setup_upper(lab):
        lab.put("up", "a.txt", "A")

    def setup_dir(lab):
        os.makedirs(os.path.join(lab.lower, "d"))

    def ren(new):
        return lambda lab, h, _early: rename_by_handle(h, lab.u(new))
    cases = []
    for point in ("rename.after-copyup", "rename.after-move", "rename.before-rekey"):
        cases.append((point, "pending", "a.txt", ["a.txt", "b.txt"], False, "A", setup_lower, ren("b.txt"), None))
    for then in ("taken back", "replaced"):
        cases.append(("rename.after-move", then, "a.txt", ["a.txt", "b.txt"], False, "A", setup_lower, ren("b.txt"), None))
    for point in ("rename.after-move", "rename.before-rekey"):
        cases.append((point, "pending", "a.txt", ["a.txt", "b.txt"], False, "A", setup_upper, ren("b.txt"), None))
    cases.append(("rename.after-move", "replaced", "a.txt", ["a.txt", "b.txt"], False, "A", setup_upper, ren("b.txt"), None))
    for point in ("rename.after-move", "rename.before-rekey"):
        cases.append((point, "pending", "d", ["d", "e"], True, "<dir>", setup_dir, ren("e"), None))
    cases.append(("rename.after-move", "taken back", "d", ["d", "e"], True, "<dir>", setup_dir, ren("e"), None))
    return pending_cases("CW17", cases)


def cw18_crash_point_at_the_nth_hit():
    """CW18: --test-crash-at NAME#N ends the process at the N-th hit of the point, not before.
    The union creates files one at a time (crash point create.after-entry). With #N the first N-1
    creates return, the process still runs after each of them, and the N-th create ends it with
    exit code 99. After the next mount the first N-1 files are there with their content.

    @relation(REQ-CRASH-05, scope=function)
    """
    details = []
    for nth in (2, 3):
        lab = Lab("CW18")
        m = lab.mount
        m.start(extra=["--test-crash-at", f"create.after-entry#{nth}"])
        try:
            for i in range(1, nth):
                try:
                    with open(lab.u(f"f{i}.txt"), "w", encoding="utf-8") as f:
                        f.write(f"F{i}")
                except OSError as e:
                    raise AssertionError(f"#{nth}: create {i} failed ({e}); exit code {m.wait_exit(1)}") from e
                time.sleep(0.3)
                assert m.running(), f"#{nth}: the process ended at hit {i} (exit code {m.wait_exit(1)})"
            try:
                with open(lab.u(f"f{nth}.txt"), "w", encoding="utf-8") as f:
                    f.write("LAST")
                op_result = "returned"
            except OSError as e:
                op_result = f"raised {type(e).__name__} {e.winerror}"
            code = m.wait_exit(10)
        finally:
            if m.running():
                m.stop()
            else:
                m.kill()
        assert code == 99, f"#{nth}: the process did not end at hit {nth} (exit code {code}; op {op_result})"
        m.start(extra=[])
        try:
            got = {f"f{i}.txt": tree(lab.u()).get(f"f{i}.txt") for i in range(1, nth)}
        finally:
            m.stop()
        want = {f"f{i}.txt": f"F{i}" for i in range(1, nth)}
        assert got == want, f"#{nth}: after the new mount the files are {got}, expected {want}"
        details.append(f"#{nth}: {nth - 1} creates returned, exit 99 at create {nth} (op {op_result})")
    return "; ".join(details)


CHECKS = [
    ("CW1", "a deleted folder created again: no old lower content at any kill", cw1_folder_created_again),
    ("CW2", "a folder renamed onto a deleted folder name: no old lower content at any kill", cw2_folder_renamed_onto_deleted_name),
    ("CW3", "a lower-only file renamed: never visible under both names", cw3_lower_file_renamed),
    ("CW4", "a file in upper and lower renamed: the old lower text never shows", cw4_file_in_both_branches_renamed),
    ("CW5", "a merged folder renamed: no deleted child back, never under both names", cw5_merged_folder_renamed),
    ("CW6", "a merged folder renamed to another case: no deleted child back", cw6_merged_folder_case_rename),
    ("CW7", "a delete reported as done before the kill does not come back", cw7_reported_delete_survives_a_kill),
    ("CW8", "a kill in the Cleanup of a delete-on-close leaves the old view (ISSUE-21)", cw8_delete_on_close_kill_before_the_delete),
    ("CW9", "a kill inside SetDelete leaves the old or the new view", cw9_kill_inside_set_delete),
    ("CW10", "a delete request taken back is not finished after a hard kill; an open one is", cw10_withdrawn_request_and_hard_kill),
    ("CW11", "a kill during a copy-up leaves the old content and no temp copy", cw11_copy_up),
    ("CW12", "a delete-on-close pending behind a second handle: old view after a hard kill, gone without one", cw12_delete_on_close_with_a_second_handle),
    ("CW13", "a delete-on-close open that WinFsp refused deletes nothing after a kill", cw13_refused_delete_on_close_open),
    ("CW14", "no delete-on-close sequence writes a line to the delete-intent journal", cw14_delete_on_close_writes_no_journal_line),
    ("CW15", "a pending delete survives a kill during a copy-up of its entry (ISSUE-23)", cw15_pending_delete_and_copy_up),
    ("CW16", "a pending delete survives a kill during a copy-up through a named stream (ISSUE-23)", cw16_pending_delete_and_stream_copy_up),
    ("CW17", "a pending delete survives a kill during a rename of its entry (ISSUE-23)", cw17_pending_delete_and_rename),
    ("CW18", "a crash point armed with NAME#N ends the process at the N-th hit, not before", cw18_crash_point_at_the_nth_hit),
]


def main():
    os.makedirs(WORK, exist_ok=True)
    results = []
    for cid, title, fn in CHECKS:
        if ONLY and cid not in ONLY:
            continue
        t0 = time.perf_counter()
        try:
            detail = fn() or ""
            status = "PASS"
        except Exception as e:  # noqa: BLE001
            detail = f"{type(e).__name__}: {e}"
            status = "FAIL"
        secs = time.perf_counter() - t0
        print(f"{cid:5} {status} ({secs:.1f} s) {title}: {detail}", flush=True)
        results.append({"id": cid, "title": title, "status": status, "detail": detail, "seconds": round(secs, 3),
                        "function": fn.__name__})
    if ARGS.json:
        with open(ARGS.json, "w", encoding="utf-8") as f:
            json.dump({"checks": results}, f, ensure_ascii=False, indent=1)
    bad = [r["id"] for r in results if r["status"] != "PASS"]
    print("RESULT", "FAIL " + ", ".join(bad) if bad else "PASS")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
