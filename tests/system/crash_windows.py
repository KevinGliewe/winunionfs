r"""Crash-window checks CW1-CW11: the process is killed in the middle of a change, then the union
is mounted again and the merged view must be sound.

    python -I crash_windows.py --exe <winunionfs.exe> --drive T: --work <dir> [--json <out.json>] [--only CW3,CW7]

Each check builds fresh branches in <work>\<ID>-<n>, starts winunionfs.exe itself (mountctl.py)
with the test option --test-crash-at NAME, runs one operation through the union, and checks
that the process ended at that crash point (exit code 99). Then it mounts the same branches
without the option and reads the merged view: every visible name with its type and content,
plus a lookup of names that must stay hidden ("probes"). The view must be the view before the
operation or the view after it. Each check also checks that the lower branch did not change.

A kill is simulated by the process ending itself at the named point (std::process::exit, which
ends all threads at once). CW10 kills the process from outside (TerminateProcess by PID).

The checks and the windows (see the crash-state table in docs\02_requirements.sdoc):
  CW1   a deleted folder is created again (OPEN-01)
  CW2   a folder is renamed onto a deleted folder name (OPEN-01)
  CW3   a lower-only file is renamed (OPEN-02)
  CW4   a file that is in upper and lower is renamed (new window)
  CW5   a merged folder is renamed (OPEN-03)
  CW6   a merged folder is renamed to another case only (new window)
  CW7   a delete that DeleteFile/RemoveDirectory reported as done (OPEN-04)
  CW8   a delete through FILE_FLAG_DELETE_ON_CLOSE (OPEN-04)
  CW9   a kill inside SetDelete, after the intent is recorded (OPEN-04)
  CW10  a delete request that was taken back, and one that was not, then a hard kill (OPEN-04)
  CW11  a copy-up (the copy is complete in the temp folder, not moved yet); the temp folder is
        empty after the new mount
  CW12  a FILE_FLAG_DELETE_ON_CLOSE handle closed while a second handle stays open, then a hard
        kill (OPEN-21 case 1)
  CW13  a FILE_FLAG_DELETE_ON_CLOSE open that WinFsp refuses (sharing violation); the process
        dies in the Close of that open (OPEN-21 case 3)

Exit code 1 when a check failed. --json writes {"checks": [{"id", "title", "status", "detail",
"seconds", "function"}]} like the other suites.
"""
import argparse
import ctypes
import json
import os
import shutil
import sys
import time
from ctypes import wintypes

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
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

    @relation(OPEN-01, REQ-CRASH-02, scope=function)
    """
    return windows("CW1", ["create.after-entry", "newentry.after-opaque", "newentry.after-unhide"],
                   lower_dir_with_old_file, delete_d, lambda lab: os.mkdir(lab.u("d")),
                   lambda v: {**v, "d\\": "<dir>"}, probes=["d\\old.txt"])


def cw2_folder_renamed_onto_deleted_name():
    """CW2: kill while a folder is renamed onto the name of a deleted lower folder.

    @relation(OPEN-01, REQ-CRASH-01, REQ-CRASH-02, scope=function)
    """
    def setup(lab):
        lower_dir_with_old_file(lab)
        lab.put("up", "s\\new.txt", "NEW")
    return windows("CW2", ["rename.after-move", "newentry.after-opaque", "newentry.after-unhide"],
                   setup, delete_d, lambda lab: os.rename(lab.u("s"), lab.u("d")),
                   lambda v: moved(v, "s", "d"), probes=["d\\old.txt"])


def cw3_lower_file_renamed():
    """CW3: kill while a lower-only file is renamed; it is never visible under both names.

    @relation(OPEN-02, REQ-CRASH-01, REQ-CRASH-03, scope=function)
    """
    return windows("CW3", ["copyup.after-temp", "rename.after-copyup", "rename.after-whiteout", "rename.after-move"],
                   lambda lab: lab.put("lo", "a.txt", "A"), None, lambda lab: os.rename(lab.u("a.txt"), lab.u("b.txt")),
                   lambda v: moved(v, "a.txt", "b.txt"))


def cw4_file_in_both_branches_renamed():
    """CW4: kill while a file that is in upper and lower is renamed; the old lower text never
    shows under the old name.

    @relation(OPEN-02, REQ-CRASH-01, scope=function)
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

    @relation(OPEN-03, REQ-CRASH-01, scope=function)
    """
    return windows("CW5", ["rename.after-whiteout", "rename.after-move", "rename.after-old-markers"], merged_dir,
                   lambda lab: os.remove(lab.u("m\\gone.txt")), lambda lab: os.rename(lab.u("m"), lab.u("n")),
                   lambda v: moved(v, "m", "n"), probes=["m\\gone.txt", "n\\gone.txt"])


def cw6_merged_folder_case_rename():
    """CW6: kill while a merged folder is renamed to another case only; deleted children never
    come back. (The folder is "md" -> "Md": WinFsp keeps the open name in upper case and does
    not pass a rename to the all-upper-case name to the file system at all.)

    @relation(OPEN-03, REQ-CRASH-02, scope=function)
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

    @relation(OPEN-04, REQ-CRASH-04, REQ-CRASH-06, scope=function)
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


def cw8_delete_on_close_survives_a_kill():
    """CW8: a file opened with FILE_FLAG_DELETE_ON_CLOSE and closed; the process dies in Cleanup.
    After the next mount the name is gone (upper-only and lower-only file).

    @relation(OPEN-04, REQ-CRASH-04, REQ-CRASH-06, scope=function)
    """
    def setup(lab):
        lab.put("up", "u.tmp", "U")
        lab.put("lo", "l.tmp", "L")

    def doc(path):
        h = open_handle(path, GENERIC_READ | DELETE, FILE_FLAG_DELETE_ON_CLOSE)
        k32.CloseHandle(h)
    out = []
    for name in ("u.tmp", "l.tmp"):
        state, detail = run_window("CW8", "cleanup.before-delete", setup, None, lambda lab, n=name: doc(lab.u(n)),
                                   lambda v, n=name: without(v, n))
        assert state == "after", f"{name}: the delete-on-close came back ({detail})"
        out.append(f"{name}: {detail}")
    return "; ".join(out)


def cw9_kill_inside_set_delete():
    """CW9: the process dies inside SetDelete, right after the intent was recorded. The delete
    was not reported as done, so the view may be the old or the new one; the recorded intent
    makes it the new one.

    @relation(OPEN-04, REQ-CRASH-04, scope=function)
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

    @relation(OPEN-04, REQ-CRASH-04, REQ-CRASH-06, scope=function)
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

    @relation(REQ-COW-01, REQ-CRASH-06, scope=function)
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


def cw12_delete_on_close_with_a_second_handle():
    """CW12: a file is opened twice; the handle opened with FILE_FLAG_DELETE_ON_CLOSE is closed
    while the other handle stays open, so WinFsp has the delete pending (a new open fails with
    error 5). Then the process is killed from outside (TerminateProcess by PID). After the next
    mount the name is gone (upper-only and lower-only file).

    @relation(OPEN-04, OPEN-21, REQ-CRASH-04, REQ-CRASH-06, scope=function)
    """
    lab = Lab("CW12")
    lab.put("up", "u.tmp", "U")
    lab.put("lo", "l.tmp", "L")
    lab.put("lo", "keep.txt", "K")
    lower_before = tree(lab.lower)
    m = lab.mount
    m.start()
    hs = []
    try:
        for name in ("u.tmp", "l.tmp"):
            hs.append(open_handle(lab.u(name), GENERIC_READ))
            k32.CloseHandle(open_handle(lab.u(name), GENERIC_READ | DELETE, FILE_FLAG_DELETE_ON_CLOSE))
            h, err = open_shared(lab.u(name), GENERIC_READ, SHARE_ALL)
            if h is not None:
                k32.CloseHandle(h)
            assert err == ERROR_ACCESS_DENIED, f"{name}: WinFsp does not have the delete pending (open gave {err}); the check proves nothing"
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
    assert v == {"keep.txt": "K"}, f"view after the kill: {v}"
    return "delete pending in WinFsp at the kill: both files gone after the next mount"


def cw13_refused_delete_on_close_open():
    """CW13: another handle holds the file without FILE_SHARE_DELETE, so WinFsp refuses an open
    with FILE_FLAG_DELETE_ON_CLOSE (sharing violation) after the Open callback. The process dies
    in the Close that WinFsp sends for the refused open. After the next mount the file must still
    be there with its content (upper-only and lower-only file): a refused open requested nothing.

    @relation(OPEN-21, REQ-CRASH-04, REQ-CRASH-06, scope=function)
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


CHECKS = [
    ("CW1", "a deleted folder created again: no old lower content at any kill", cw1_folder_created_again),
    ("CW2", "a folder renamed onto a deleted folder name: no old lower content at any kill", cw2_folder_renamed_onto_deleted_name),
    ("CW3", "a lower-only file renamed: never visible under both names", cw3_lower_file_renamed),
    ("CW4", "a file in upper and lower renamed: the old lower text never shows", cw4_file_in_both_branches_renamed),
    ("CW5", "a merged folder renamed: no deleted child back, never under both names", cw5_merged_folder_renamed),
    ("CW6", "a merged folder renamed to another case: no deleted child back", cw6_merged_folder_case_rename),
    ("CW7", "a delete reported as done before the kill does not come back", cw7_reported_delete_survives_a_kill),
    ("CW8", "a delete-on-close reported as done before the kill does not come back", cw8_delete_on_close_survives_a_kill),
    ("CW9", "a kill inside SetDelete leaves the old or the new view", cw9_kill_inside_set_delete),
    ("CW10", "a delete request taken back is not finished after a hard kill; an open one is", cw10_withdrawn_request_and_hard_kill),
    ("CW11", "a kill during a copy-up leaves the old content and no temp copy", cw11_copy_up),
    ("CW12", "a delete-on-close pending behind a second handle is finished after a hard kill", cw12_delete_on_close_with_a_second_handle),
    ("CW13", "a delete-on-close open that WinFsp refused deletes nothing after a kill", cw13_refused_delete_on_close_open),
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
