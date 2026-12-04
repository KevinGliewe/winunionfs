r"""Random-kill checks RK1 and RK2: changes through the union by several worker threads while the
file system process dies at random moments (RK1) or at named crash points (RK2); after each new
mount the merged view is compared with a model.

    python -I random_kill.py --exe <winunionfs.exe> --drive T: --work <dir> [--kills N] [--seed S]
        [--threads N] [--point-rounds N] [--point-seed S] [--issue23 violation|expected]
        [--stop-on-violation] [--json <out.json>]

RK1 (--kills N, default 20): each round mounts, compares the view with the model, starts the
worker threads (--threads, default 4), waits a random time (5 to 250 ms) and kills the process
(TerminateProcess on the PID this script started). RK2 (--point-rounds N, default 0; tools\test.ps1
runs 48 with --point-seed 1) is a fixed-seed part. Rounds 1 to 32: each round mounts with
--test-crash-at NAME#N (16 crash points in turn, so each one twice, N from 1 to 3 from the
point seed), the workers' choices come from the point seed (not from --seed), the operations that
reach NAME get 8 times their weight, and the workers run until the process ends itself there (or
is killed after 3 s). Rounds 33 to 48 are directed rounds (SCENARIOS): each starts on fresh
branches, one thread runs fixed changes and the round ends at a fixed NAME#N, so these rounds are
the same in every run. Each has a pending delete (SetDelete(true), the handle stays open): a
lower-only file renamed through its handle (33: killed right after its copy under the old name
moved into place; 34: after the whiteout of the old name), a file in upper and lower renamed with
replace over another file (35: the repair must check the file ID, not only the name), a
lower-only file copied up by a write (36: killed right after the copy moved into place), a file
in upper and lower with no change (37: killed in its Cleanup after the whiteout), a lower-only
file copied up by a write to its named stream (38), a lower-only file renamed to another case
(39), a file in upper and lower renamed (40: killed right after the move to the new name), and
an emptied lower-only folder renamed (41: killed right after the folder moved into place under
its old name; 42: right after the move to the new name). Rounds 33, 36, 38, 39 and 41 end at
copyup.after-place, rounds 40 and 42 at rename.after-move: right after a move before which an A
line of the journal must be written (ISSUE-23), so a missing A line and one written after the
move both lose the delete there. Rounds 43 to 48 kill the same moves just BEFORE the move, after
the A line: a write (43), a write to the named stream (44), a case-only rename (45) and a rename
(46) of a lower-only file, and the emptied lower-only folder renamed (47) at copyup.after-temp
(the copy is complete in the temp folder), and that folder at rename.after-whiteout (48). There the
intent must still name the entry where it is, so an intent that names only the new identity too
early (the final I line before the move) loses the delete. More rounds repeat this
schedule. RK2 fails when a round does
not end at its crash point (in the round or in the mount-time repair before it), and a violation
in a directed round always fails. The random kills alone hit the short windows of the M1 fixes too
rarely (see ISSUE-24); the teeth check of ISSUE-24 lists which round finds which fault build.
An exe without that option (the exe built before M1) gets SKIP for RK2.

Each thread works only in its own zone folder (z0, z1, ...; in upper and lower), so the threads
never change the same names (ISSUE-11) and each zone has its own model. Operations: create, append,
delete (DeleteFile), rename and replace of files, folder create, delete, rename, rename onto a
deleted lower folder and case-only rename, create of a deleted lower folder again, delete of a
folder with all its content (folders that hold whiteout or opaque markers first), truncate, and
attribute and time changes (lower-only files first). Sessions that keep handles open:
  pending   SetDelete(true) on a handle (SetFileInformationByHandle, FileDispositionInfo) that
            stays open; then maybe a write, truncate, attribute or time change or 1 to 3 renames
            through that handle, or a write to a named stream of a lower file (opened before the
            SetDelete); maybe SetDelete(false); a short hold; then the close.
  doc       an open with FILE_FLAG_DELETE_ON_CLOSE as the only handle (files and empty folders),
            maybe with a write; then the close.
  doc2      a second handle, then a FILE_FLAG_DELETE_ON_CLOSE handle that closes first (the delete
            is pending behind the second handle), maybe writes through both, then the second
            handle closes.
  noshare   a handle without FILE_SHARE_DELETE; then an open with FILE_FLAG_DELETE_ON_CLOSE, a
            DeleteFile or a rename must be refused (error 32); or a delete-on-close handle first and
            an open without FILE_SHARE_DELETE is refused.
Before some rounds, when the journal holds open delete intents, the script kills the process
during the mount-time repair (it waits for the log line "loaded ... whiteouts", then 0 to 1.5 ms).

The model follows the lists "guaranteed" and "not guaranteed" of the section "Crash consistency"
(docs\02_requirements.sdoc). The view is every name with its type, the bytes of each file, and for
files the attributes READONLY, HIDDEN and SYSTEM and the last write time (when the model knows it:
it is unknown after a write). Folder attributes and times are not compared ("not guaranteed").
  - A change that returned before the kill is done. The change that was running in each thread
    when the process died may be done or not (for a create also: the empty file).
  - DeleteFile and RemoveDirectory that returned success are done, also when they returned after
    the kill (the delete intent).
  - A SetDelete(true) that returned and was not taken back while its handle stayed open: the next
    mount must show the entry deleted.
  - A FILE_DELETE_ON_CLOSE delete is done only when the CloseHandle of the last handle returned
    before the kill started (RK1: before the script called TerminateProcess; RK2: the process was
    still alive 20 ms after the return). A CloseHandle that returned later, or a kill before it,
    may show the old view (ISSUE-21 (b): this accepted gap is allowed, both outcomes count).
  - Named streams are never deleted (ISSUE-21 (a) is kept out of the operations).
  - The lower branch never changes; no file ID ("L7|") is visible under two names.

Violation classes:
  hidden      lower text is visible where no allowed view has it (hidden lower content back)
  two-names   the same file ID under two names
  lost        a name whose delete is done (see above) is back
  issue23      a name whose pending SetDelete was followed by a copy-up (write, truncate, attribute
              or time change of a lower-only file, write to a named stream of a lower file) or a
              rename is back (ISSUE-23; --issue23 expected: reported, not a failure, except in a
              directed round of RK2)
  missing     an entry that every allowed view has is gone (the mount deleted what nobody deleted)
  attrs       names and content are right, attributes or the last write time are not
  other       any other difference
A round with a violation prints the seed, the kill number and the last operations of each thread.
The run is reproducible from its seed (and the point seed for RK2): the fixture, each thread's
choices in each round (they depend on the seed, the round and the model) and the kill delays;
the timing of the kills relative to the requests is not reproducible, so a rerun with the same
seed reaches other states. Fresh branches every --epoch rounds (default 5): the workers use up the
lower-only files within a few rounds.
"A kill ended a request in flight": RK1 counts a kill when a thread was inside an operation (not
in a pause with open handles) at the kill and that operation then failed, or its close returned
only because the process had died; RK2 counts operations that failed after the process ended.
A part fails on a violation, and also on an error before the kill: a change that failed while the
process was alive (for example a refused rename, or a delete that was not refused). After such an
error the thread stops for the rest of the round. Exit code 1 when a check failed.
--json writes {"checks": [...]} with RK1 (and RK2), like the other suites. Standard library only.
"""
import argparse
import collections
import ctypes
import json
import os
import random
import shutil
import stat
import sys
import threading
import time
from ctypes import wintypes

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mountctl import Mount, MountError  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("--exe", required=True)
ap.add_argument("--drive", default="T:")
ap.add_argument("--work", required=True)
ap.add_argument("--kills", type=int, default=20, help="RK1: rounds that end with a random kill")
ap.add_argument("--seed", type=int, default=None)
ap.add_argument("--threads", type=int, default=4)
ap.add_argument("--point-rounds", type=int, default=0, help="RK2: rounds that end at a named crash point")
ap.add_argument("--point-seed", type=int, default=1)
ap.add_argument("--issue23", choices=("violation", "expected"), default="violation",
                help="is a lost pending delete after a copy-up or rename (ISSUE-23) a violation")
ap.add_argument("--repair-kills", type=float, default=0.5,
                help="probability of a kill during the mount-time repair when the journal holds open intents")
ap.add_argument("--epoch", type=int, default=5, help="rounds per set of fresh branches")
ap.add_argument("--stop-on-violation", action="store_true")
ap.add_argument("--json", default=None)
ap.add_argument("--extra", default="", help="more winunionfs options, separated by commas")
ARGS = ap.parse_args()

DIR = "<dir>"
ATTR_MASK = 0x7          # READONLY, HIDDEN, SYSTEM
RO, HID, SYS = 0x1, 0x2, 0x4
POINTS = ["delete.after-whiteout", "cleanup.before-delete", "setdelete.after-intent", "close.doc-handle",
          "create.after-entry", "newentry.after-opaque", "newentry.after-unhide", "rename.after-copyup",
          "rename.after-whiteout", "rename.after-move", "rename.after-old-markers", "rename.case.after-opaque",
          "copyup.after-temp",
          # ISSUE-23: the entry of a pending delete moves (copy-up of a node, copy-up through a
          # named stream, the end of a rename before the open nodes are re-keyed)
          "copyup.after-move", "copyup.stream.after-move", "rename.before-rekey"]
# RK2: for each crash point the operations (index in Worker.pick_op's table) that reach it
FOCUS = {
    # copyup.after-move: the pending-delete session on a lower-only file, which then always
    # changes it through its handle (see op_pending), and no plain copy-ups (see pick_op): the
    # crash point then ends the copy-up of an entry whose delete is pending (the A line before
    # that copy-up, ISSUE-23).
    "copyup.after-move": [13], "copyup.stream.after-move": [13],
    "rename.before-rekey": [3, 8, 9, 13],
    "delete.after-whiteout": [2, 5], "cleanup.before-delete": [2, 5, 13, 14], "setdelete.after-intent": [2, 13],
    "close.doc-handle": [14, 15, 16], "create.after-entry": [0, 6, 7], "newentry.after-opaque": [6, 8],
    "newentry.after-unhide": [6, 8], "rename.after-copyup": [3], "rename.after-whiteout": [3, 8],
    "rename.after-move": [3, 8], "rename.after-old-markers": [3, 8], "rename.case.after-opaque": [9],
    "copyup.after-temp": [1, 10, 11, 12],
}
# RK2 directed rounds, after the 32 rounds above (2 x 16 points): each starts on fresh branches,
# one thread runs fixed changes in its zone and the round ends at a fixed crash point, so these
# rounds are the same in every run. Each one reaches a short window that random choices hit too
# rarely. A violation in a directed round always fails (also with --issue23 expected).
#   op ("pending", name, force) = op_pending with that change (force "dir": the name is a folder);
#   ("delete", file) = op_delete; ("rmdir", folder) = op_rmdir.
# Each A line of a pending delete (ISSUE-23) is written before a move; a directed round kills
# right after that move (copyup.after-place is inside the move of a copy into place,
# rename.after-move right after the move to the new name), so a missing A line and an A line
# written after the move both lose the delete there.
FOLDER_EMPTIED = [("delete", "dir0\\f0.txt"), ("delete", "dir0\\f1.txt"), ("delete", "dir0\\f2.txt"),
                  ("delete", "dir0\\f3.txt"), ("delete", "dir0\\sub\\s.txt"), ("rmdir", "dir0\\sub")]
SCENARIOS = [
    # A pending delete on a lower-only file that is renamed through its handle: the kill right
    # after its copy under the OLD name moved into place (round 33), and after the whiteout of
    # the old name, before the move (round 34). Only the A line that names the copy keeps the
    # delete (ISSUE-23, REQ-CRASH-04).
    {"point": "copyup.after-place#1", "zone": 0, "ops": [("pending", "l01.txt", {"x": "rename"})]},
    {"point": "rename.after-whiteout#1", "zone": 1, "ops": [("pending", "l04.txt", {"x": "rename"})]},
    # A pending delete on a file in upper and lower that is renamed with replace over another
    # upper file: the kill before the move. The intent then also names the target's name, where
    # another file is: the repair must check the file ID, not only the name (REQ-CRASH-06).
    {"point": "rename.after-whiteout#1", "zone": 2,
     "ops": [("pending", "l00.txt", {"x": "replace", "target": "l03.txt"})]},
    # A pending delete on a lower-only file that a write through its handle copies up: the kill
    # right after the copy moved into place (copyup.after-place is inside the move step). Only an
    # A line written BEFORE the move keeps the delete (ISSUE-23, REQ-CRASH-04).
    {"point": "copyup.after-place#1", "zone": 3, "ops": [("pending", "l01.txt", {"x": "write"})]},
    # A pending delete (no change) on a file in upper and lower; the close runs the delete, and the
    # kill comes after its whiteout, before the upper entry is removed. The SetDelete returned, so
    # the delete must be done: its intent may be closed only after the delete is complete on disk,
    # and the whiteout must come before the upper entry goes (REQ-CRASH-04, REQ-CRASH-01).
    {"point": "delete.after-whiteout#1", "zone": 0, "ops": [("pending", "l00.txt", {"x": "none"})]},
    # A pending delete on a lower-only file; a write to its named stream (opened before the
    # SetDelete) copies the main file up: the kill right after that copy moved into place.
    {"point": "copyup.after-place#1", "zone": 1, "ops": [("pending", "l01.txt", {"x": "stream"})]},
    # A pending delete on a lower-only file, renamed through its handle to another case only
    # (l04.txt -> L04.txt; the copy moves into place under the new case): the kill right after it.
    {"point": "copyup.after-place#1", "zone": 2, "ops": [("pending", "l04.txt", {"x": "caserename"})]},
    # A pending delete on a file in upper and lower, renamed through its handle: the kill right
    # after the move to the new name. Only the A line that names the new name keeps the delete.
    {"point": "rename.after-move#1", "zone": 3, "ops": [("pending", "l03.txt", {"x": "rename"})]},
    # A lower-only folder, emptied first (its lower files and its subfolder deleted), then a
    # pending delete on it, renamed through its handle: the folder is made in the temp folder and
    # moved into place under the old name (kill right after that move), then moved to the new
    # name (kill right after that move).
    {"point": "copyup.after-place#1", "zone": 0,
     "ops": FOLDER_EMPTIED + [("pending", "dir0", {"x": "rename", "dir": True})]},
    {"point": "rename.after-move#1", "zone": 1,
     "ops": FOLDER_EMPTIED + [("pending", "dir0", {"x": "rename", "dir": True})]},
    # The same moves, killed BEFORE the move, after the A line (rounds 43 to 48): the entry is
    # still where it was, so the intent must still name its old identity there. An intent that
    # names only the new identity this early (the final I line written before the move instead of
    # the A line) loses the delete here. copyup.after-temp: the copy is complete in the temp
    # folder; rename.after-whiteout: the whiteout of the old name is written, the move not yet.
    {"point": "copyup.after-temp#1", "zone": 2, "ops": [("pending", "l01.txt", {"x": "write"})]},
    {"point": "copyup.after-temp#1", "zone": 3, "ops": [("pending", "l01.txt", {"x": "stream"})]},
    {"point": "copyup.after-temp#1", "zone": 0, "ops": [("pending", "l04.txt", {"x": "caserename"})]},
    {"point": "copyup.after-temp#1", "zone": 1, "ops": [("pending", "l01.txt", {"x": "rename"})]},
    {"point": "copyup.after-temp#1", "zone": 2,
     "ops": FOLDER_EMPTIED + [("pending", "dir0", {"x": "rename", "dir": True})]},
    {"point": "rename.after-whiteout#1", "zone": 3,
     "ops": FOLDER_EMPTIED + [("pending", "dir0", {"x": "rename", "dir": True})]},
]
SCHEDULE = [(p, None) for p in POINTS] * 2 + [(s["point"], s) for s in SCENARIOS]

# ---------------------------------------------------------------------------------- Win32
k32 = ctypes.WinDLL("kernel32", use_last_error=True)
k32.CreateFileW.restype = wintypes.HANDLE
k32.CreateFileW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD,
                            wintypes.DWORD, wintypes.HANDLE]
k32.CloseHandle.argtypes = [wintypes.HANDLE]
k32.SetFileInformationByHandle.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD]
k32.WriteFile.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD, ctypes.POINTER(wintypes.DWORD), ctypes.c_void_p]
k32.SetFilePointerEx.argtypes = [wintypes.HANDLE, ctypes.c_longlong, ctypes.c_void_p, wintypes.DWORD]
k32.FlushFileBuffers.argtypes = [wintypes.HANDLE]
k32.SetFileAttributesW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD]
INVALID = wintypes.HANDLE(-1).value
GENERIC_READ, GENERIC_WRITE, DELETE = 0x80000000, 0x40000000, 0x00010000
SHARE_ALL, SHARE_RW = 7, 3
OPEN_EXISTING = 3
FLAG_DOC, FLAG_BACKUP = 0x04000000, 0x02000000
ERROR_ACCESS_DENIED, ERROR_SHARING_VIOLATION = 5, 32
FT_EPOCH = 116444736000000000   # 1601 -> 1970 in 100 ns units


def win_err(what):
    e = ctypes.get_last_error()
    return OSError(None, f"{what} failed", None, e)


def open_h(path, access, share=SHARE_ALL, flags=0):
    """CreateFileW, OPEN_EXISTING. Returns (handle, 0) or (None, Windows error)."""
    h = k32.CreateFileW(path, access, share, None, OPEN_EXISTING, flags | FLAG_BACKUP, None)
    if h in (None, INVALID):
        return None, ctypes.get_last_error()
    return h, 0


def must_open(path, access, share=SHARE_ALL, flags=0):
    h, e = open_h(path, access, share, flags)
    if h is None:
        raise OSError(None, "CreateFileW failed", path, e)
    return h


def close_h(h):
    if not k32.CloseHandle(h):
        raise win_err("CloseHandle")


def h_append(h, data):
    """Writes at the end, then FlushFileBuffers: the data reached the file system process."""
    if not k32.SetFilePointerEx(h, 0, None, 2):
        raise win_err("SetFilePointerEx")
    n = wintypes.DWORD(0)
    buf = ctypes.create_string_buffer(data, len(data))
    if not k32.WriteFile(h, buf, len(data), ctypes.byref(n), None) or n.value != len(data):
        raise win_err("WriteFile")
    if not k32.FlushFileBuffers(h):
        raise win_err("FlushFileBuffers")


def h_disposition(h, on):
    b = ctypes.c_ubyte(1 if on else 0)
    if not k32.SetFileInformationByHandle(h, 4, ctypes.byref(b), 1):
        raise win_err("SetFileInformationByHandle(disposition)")


class _Basic(ctypes.Structure):
    _fields_ = [("c", ctypes.c_longlong), ("a", ctypes.c_longlong), ("w", ctypes.c_longlong),
                ("ch", ctypes.c_longlong), ("attr", wintypes.DWORD)]


def h_basic(h, attrs=0, mtime_ns=None):
    """FileBasicInfo: attrs 0 = no change (pass 0x80 for "no attribute"); mtime in ns since 1970."""
    w = 0 if mtime_ns is None else mtime_ns // 100 + FT_EPOCH
    b = _Basic(0, 0, w, 0, attrs)
    if not k32.SetFileInformationByHandle(h, 0, ctypes.byref(b), ctypes.sizeof(b)):
        raise win_err("SetFileInformationByHandle(basic)")


def h_truncate(h, n):
    e = ctypes.c_longlong(n)
    if not k32.SetFileInformationByHandle(h, 6, ctypes.byref(e), 8):
        raise win_err("SetFileInformationByHandle(end of file)")


class _Rename(ctypes.Structure):
    _fields_ = [("replace", wintypes.BOOLEAN), ("root", wintypes.HANDLE), ("length", wintypes.DWORD),
                ("name", ctypes.c_wchar * 300)]


def h_rename(h, new_full_path, replace=False):
    r = _Rename()
    r.replace, r.root, r.length, r.name = replace, None, len(new_full_path) * 2, new_full_path
    if not k32.SetFileInformationByHandle(h, 3, ctypes.byref(r), ctypes.sizeof(r)):
        raise win_err("SetFileInformationByHandle(rename)")


def set_attrs(path, attrs):
    if not k32.SetFileAttributesW(path, attrs or 0x80):
        raise win_err("SetFileAttributesW")


# ---------------------------------------------------------------------------------- views
def entry_of(path, is_dir):
    if is_dir:
        return (DIR, None, None)
    try:
        st = os.stat(path)
        with open(path, "rb") as fh:
            text = fh.read().decode("utf-8", "replace")
        return (text, st.st_file_attributes & ATTR_MASK, st.st_mtime_ns)
    except OSError as e:
        return (f"<unreadable {e.winerror}>", None, None)


def tree(root):
    """{relative path: (content or <dir>, attributes, last write time ns)}; folders end with '\\'."""
    out = {}
    for dirpath, dirnames, filenames in os.walk(root):
        rel = os.path.relpath(dirpath, root)
        for d in dirnames:
            out[os.path.normpath(os.path.join(rel, d)) + "\\"] = (DIR, None, None)
        for f in filenames:
            out[os.path.normpath(os.path.join(rel, f))] = entry_of(os.path.join(dirpath, f), False)
    return out


def cid(text):
    return text.split("|", 1)[0] if text != DIR and "|" in text else None


def same_entry(model, actual, with_attrs=True):
    if model[0] != actual[0]:
        return False
    if model[0] == DIR or not with_attrs:
        return True
    return model[1] == actual[1] and (model[2] is None or model[2] == actual[2])


def same_view(model, actual, with_attrs=True):
    return model.keys() == actual.keys() and all(same_entry(model[k], actual[k], with_attrs) for k in model)


def moved(v, old, new):
    """The view with entry `old` (a file, or a folder key without its trailing '\\') moved to `new`."""
    out = {}
    for k, val in v.items():
        if k == old or k == old + "\\" or k.startswith(old + "\\"):
            out[new + k[len(old):]] = val
        else:
            out[k] = val
    return out


def without(v, name):
    return {k: val for k, val in v.items() if not (k == name or k == name + "\\" or k.startswith(name + "\\"))}


def diff(a, b):
    """{key: (expected, actual)} for the keys that differ (a time the model leaves open is no difference)."""
    keys = sorted(set(a) | set(b))
    return {k: (a.get(k), b.get(k)) for k in keys
            if (k in a) != (k in b) or (k in a and not same_entry(a[k], b[k]))}


def closest_diff(alts, actual):
    return min((diff(a, actual) for a in alts), key=len)


# ---------------------------------------------------------------------------------- fixture
CID = [0]
STREAM_FILES = (1, 4, 8, 10)     # lower files with a named stream ":ads"


def make_branches(base, zones):
    if os.path.exists(base):
        shutil.rmtree(base, onerror=lambda f, p, e: (os.chmod(p, stat.S_IWRITE), f(p)))
    up, lo = os.path.join(base, "upper"), os.path.join(base, "lower")
    os.makedirs(up)
    os.makedirs(lo)

    def put(root, rel, kind, text):
        p = os.path.join(root, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        CID[0] += 1
        with open(p, "w", encoding="utf-8") as f:
            f.write(f"{kind}{CID[0]}|{text}")
        return p
    put(lo, "root.txt", "L", "lower file at the root")
    for z in range(zones):
        zd = f"z{z}"
        for i in range(12):
            p = put(lo, f"{zd}\\l{i:02d}.txt", "L", "lower file")
            if i in STREAM_FILES:
                with open(p + ":ads", "w", encoding="utf-8") as f:
                    f.write("named stream of a lower file")
            if i == 5:
                os.chmod(p, stat.S_IREAD)
            if i in (7, 11):
                set_attrs(p, HID)
        for d in range(4):
            for i in range(4):
                put(lo, f"{zd}\\dir{d}\\f{i}.txt", "L", "lower file in a folder")
            if d % 2 == 0:
                put(lo, f"{zd}\\dir{d}\\sub\\s.txt", "L", "lower file deeper")
        for i in (0, 3, 6):
            put(up, f"{zd}\\l{i:02d}.txt", "U", "upper copy")
        for d in (1, 3):
            put(up, f"{zd}\\dir{d}\\u.txt", "U", "upper file in a merged folder")
    return up, lo


# ---------------------------------------------------------------------------------- model
class Zone:
    """The model of one zone folder (one worker thread): the view below z<N>\\ ."""

    def __init__(self, idx, view, lower_dirs):
        self.idx = idx
        self.prefix = f"z{idx}\\"
        self.v = view
        self.alts = [view]
        self.counter = 0
        self.deleted = set()          # names whose delete is done (certain)
        self.issue23 = set()           # names of pending deletes that met a copy-up or rename (this round)
        self.issue23_kind = {}
        self.lower_dirs = lower_dirs  # z<N>\dir<k> (top level of the zone)
        self.history = collections.deque(maxlen=10)


class Ctx:
    """What the workers share for one round."""

    def __init__(self, root, upper, proc, point_round):
        self.root = root
        self.upper = upper
        self.proc = proc
        self.point_round = point_round
        self.kill_flag = threading.Event()

    def died_around_now(self):
        """True when a request that just returned may have been completed by the driver after the
        process died (only a Cleanup is completed that way)."""
        if self.kill_flag.is_set():
            return True
        if self.point_round:
            time.sleep(0.02)
            return self.proc.poll() is not None
        return False


class Op:
    def __init__(self, desc, run, allowed, after, close_sensitive=(), pending=None, deletes=()):
        self.desc = desc
        self.run = run                # run(step): step[0] = the stage reached
        self.allowed = allowed        # allowed(stage) -> list of zone views
        self.after = after            # zone view when the op returned
        self.close_sensitive = close_sensitive  # stages at which a returned call may be a driver-completed Cleanup
        self.pending = pending        # dict for pending-delete sessions
        self.deletes = list(deletes)  # the keys this op deletes (folders with a trailing '\\')


class Worker(threading.Thread):
    def __init__(self, zone, ctx, rnd, focus=None, script=None):
        super().__init__(daemon=True)
        self.z = zone
        self.ctx = ctx
        self.rnd = rnd
        self.focus = focus
        self.script = list(script) if script is not None else None   # directed RK2 round
        self.v = dict(zone.v)
        self.done = []
        self.inflight = None          # (description, allowed views)
        self.busy = False
        self.busy_at_kill = False
        self.ended_by_kill = False    # the op that was busy at the kill failed or returned late
        self.spontaneous = None       # an error before the kill
        self.deleted = set()          # keys deleted for sure in this round

    # ----- helpers
    def u(self, rel):
        return os.path.join(self.ctx.root, rel.rstrip("\\"))

    def up(self, rel):
        return os.path.join(self.ctx.upper, rel.rstrip("\\"))

    def files(self):
        return [k for k, e in self.v.items() if e[0] != DIR]

    def writable(self):
        return [k for k in self.files() if not (self.v[k][1] or 0) & RO]

    def dirs(self):
        return [k[:-1] for k, e in self.v.items() if e[0] == DIR]

    def deleted_lower_dirs(self):
        have = {k.lower() for k in self.v}
        return [d for d in self.z.lower_dirs if d.lower() + "\\" not in have]

    def children(self, d):
        return [k for k in self.v if k.startswith(d + "\\") and k != d + "\\"]

    def lower_only(self, name):
        return not os.path.exists(self.up(name))

    def has_markers(self, d):
        meta = os.path.join(self.ctx.upper, ".unionfs", d)
        parent, leaf = os.path.split(meta)
        try:
            marks = [n for n in os.listdir(parent) if n.lower().startswith(leaf.lower() + "_")]
        except OSError:
            marks = []
        return os.path.isdir(meta) or bool(marks)

    def new_name(self, prefix, ext="", top=False):
        self.z.counter += 1
        n = f"{prefix}{self.z.idx}x{self.z.counter}{ext}"
        parents = [self.z.prefix] if top else [self.z.prefix] + [d + "\\" for d in self.dirs() if d.count("\\") < 3]
        return self.rnd.choice(parents) + n, f"{self.z.idx}x{self.z.counter}"

    def pick_dir(self, dirs):
        """RK2: folders that a lower branch also has (merged folders) first."""
        if self.focus:
            lower = {d.lower() for d in self.z.lower_dirs}
            merged = [d for d in dirs if d.lower() in lower]
            if merged and self.rnd.random() < 0.8:
                return self.rnd.choice(merged)
        return self.rnd.choice(dirs)

    def prefer_lower_only(self, names, always=False):
        lo = [n for n in names if self.lower_only(n)]
        return self.rnd.choice(lo if lo and (always or self.rnd.random() < 0.8) else names)

    # ----- the choice
    def pick_op(self):
        files, wr, dirs = self.files(), self.writable(), self.dirs()
        deleted_dirs = self.deleted_lower_dirs()
        empty = [d for d in dirs if not self.children(d)]
        table = [
            (9, lambda: self.op_create()),
            (6, lambda: wr and self.op_append(self.rnd.choice(wr))),
            (8, lambda: wr and self.op_delete(self.rnd.choice(wr))),
            (8, lambda: files and self.op_rename_file(self.prefer_lower_only(files) if self.focus else self.rnd.choice(files))),
            (2, lambda: empty and self.op_rmdir(self.rnd.choice(empty))),
            (4, lambda: dirs and self.op_rmtree()),
            (4, lambda: deleted_dirs and self.op_mkdir(self.rnd.choice(deleted_dirs))),
            (3, lambda: self.op_mkdir(None)),
            (5, lambda: dirs and self.op_rename_dir(self.pick_dir(dirs), deleted_dirs)),
            (2, lambda: self.op_case_rename_dir()),
            (4, lambda: wr and self.op_truncate(self.prefer_lower_only(wr))),
            (4, lambda: files and self.op_attr(self.prefer_lower_only(files))),
            (3, lambda: files and self.op_time(self.prefer_lower_only(files))),
            (10, lambda: wr and self.op_pending(self.prefer_lower_only(wr, always=self.focus == "copyup.after-move"))),
            (6, lambda: self.op_doc(wr, empty)),
            (4, lambda: wr and self.op_doc2(self.rnd.choice(wr))),
            (4, lambda: wr and self.op_noshare(self.rnd.choice(wr))),
        ]
        if self.focus:
            # RK2: the operations that reach the armed crash point get 8 times their weight
            table = [(w * 8 if i in FOCUS[self.focus] else w, f) for i, (w, f) in enumerate(table)]
            if self.focus == "copyup.after-move":
                # no plain copy-ups in these rounds: the copy-up that reaches the point is then the
                # one of a pending delete
                table = [(0 if i in (1, 10, 11, 12) else w, f) for i, (w, f) in enumerate(table)]
        while True:
            r = self.rnd.uniform(0, sum(w for w, _ in table))
            for w, f in table:
                r -= w
                if r <= 0:
                    op = f()
                    if op:
                        return op
                    break

    # ----- simple changes
    def op_create(self):
        name, n = self.new_name("n", ".txt")
        text = f"N{n}|new"
        b = dict(self.v)
        empty, full = {**b, name: ("", 0, None)}, {**b, name: (text, 0, None)}

        def run(step):
            with open(self.u(name), "xb") as f:
                step[0] = 1
                f.write(text.encode())
                f.flush()
                os.fsync(f.fileno())
                step[0] = 2
        return Op(f"create {name}", run, lambda s: [b, empty] if s == 0 else ([empty, full] if s == 1 else [full]), full)

    def op_append(self, name):
        b = dict(self.v)
        add = f"+A{self.z.counter}"
        e = b[name]
        after = {**b, name: (e[0] + add, e[1], None)}

        def run(step):
            with open(self.u(name), "ab") as f:
                f.write(add.encode())
                f.flush()
                os.fsync(f.fileno())
                step[0] = 1
        return Op(f"append {name}", run, lambda s: [b, after] if s == 0 else [after], after)

    def op_delete(self, name):
        b = dict(self.v)
        after = without(b, name)
        return Op(f"delete {name}", lambda s: os.remove(self.u(name)), lambda s: [b, after], after, deletes=[name])

    def op_rmdir(self, d):
        b = dict(self.v)
        after = without(b, d)
        return Op(f"rmdir {d}", lambda s: os.rmdir(self.u(d)), lambda s: [b, after], after, deletes=[d + "\\"])

    def op_rmtree(self):
        """Deletes a folder with all its content, bottom up (one DeleteFile or RemoveDirectory per
        entry); folders that hold markers first."""
        cands = [d for d in self.dirs() if all(not (self.v[k][1] or 0) & RO for k in self.children(d) if self.v[k][0] != DIR)]
        if not cands:
            return None
        marked = [d for d in cands if self.has_markers(d)]
        d = self.rnd.choice(marked if marked and self.rnd.random() < 0.7 else cands)
        b = dict(self.v)
        ch = self.children(d)
        order = (sorted((k for k in ch if not k.endswith("\\")), key=lambda k: (-k.count("\\"), k))
                 + sorted((k for k in ch if k.endswith("\\")), key=lambda k: (-k.count("\\"), k)) + [d + "\\"])
        states = [b]
        for k in order:
            states.append({kk: vv for kk, vv in states[-1].items() if kk != k})

        def run(step):
            for i, k in enumerate(order):
                step[0] = i
                if k.endswith("\\"):
                    os.rmdir(self.u(k))
                else:
                    os.remove(self.u(k))
            step[0] = len(order)
        return Op(f"rmtree {d} ({len(order)} entries{', markers' if d in marked else ''})", run,
                  lambda s: states[s:s + 2], states[-1], deletes=order)

    def op_rename_file(self, name):
        b = dict(self.v)
        others = [f for f in self.writable() if f != name]
        if others and self.rnd.random() < 0.25:
            target = self.rnd.choice(others)
            after = without(b, name)
            after[target] = b[name]
            return Op(f"replace {name} -> {target}", lambda s: os.replace(self.u(name), self.u(target)),
                      lambda s: [b, after], after)
        target, _ = self.new_name("r", ".txt")
        after = moved(b, name, target)
        return Op(f"rename {name} -> {target}", lambda s: os.rename(self.u(name), self.u(target)), lambda s: [b, after], after)

    def op_rename_dir(self, d, deleted_dirs):
        b = dict(self.v)
        if deleted_dirs and self.rnd.random() < 0.5 and d.count("\\") == 1:
            target = self.rnd.choice(deleted_dirs)
        else:
            target, _ = self.new_name("rd", top=True)
        after = moved(b, d, target)
        return Op(f"rename dir {d} -> {target}", lambda s: os.rename(self.u(d), self.u(target)), lambda s: [b, after], after)

    def op_case_rename_dir(self):
        """Case-only rename of a folder (dir1 <-> Dir1; never all upper case, see CW6)."""
        cands = [d for d in self.dirs() if d.count("\\") == 1 and d.split("\\")[1].lower().startswith("dir")]
        if not cands:
            return None
        d = self.rnd.choice(cands)
        leaf = d.split("\\")[1]
        new_leaf = leaf.lower() if leaf[0].isupper() else leaf[0].upper() + leaf[1:]
        target = self.z.prefix + new_leaf
        b = dict(self.v)
        after = moved(b, d, target)
        return Op(f"case rename {d} -> {target}", lambda s: os.rename(self.u(d), self.u(target)), lambda s: [b, after], after)

    def op_mkdir(self, name):
        if name is None:
            name, _ = self.new_name("nd")
        b = dict(self.v)
        after = {**b, name + "\\": (DIR, None, None)}
        return Op(f"mkdir {name}", lambda s: os.mkdir(self.u(name)), lambda s: [b, after], after)

    def op_truncate(self, name):
        b = dict(self.v)
        e = b[name]
        keep = len(cid(e[0]) or "") + 1
        if len(e[0].encode()) <= keep + 1:
            return None
        n = self.rnd.randint(keep, len(e[0].encode()) - 1)
        after = {**b, name: (e[0].encode()[:n].decode("utf-8", "replace"), e[1], None)}
        lo = self.lower_only(name)

        def run(step):
            with open(self.u(name), "r+b") as f:
                f.truncate(n)
                f.flush()
                os.fsync(f.fileno())
                step[0] = 1
        return Op(f"truncate {name} to {n}{' (lower only)' if lo else ''}", run, lambda s: [b, after] if s == 0 else [after], after)

    def op_attr(self, name):
        b = dict(self.v)
        e = b[name]
        flip = self.rnd.choice((RO, HID, SYS))
        new = (e[1] or 0) ^ flip
        after = {**b, name: (e[0], new, e[2])}
        lo = self.lower_only(name)
        return Op(f"attributes {name} {e[1]}->{new}{' (lower only)' if lo else ''}", lambda s: set_attrs(self.u(name), new),
                  lambda s: [b, after], after)

    def op_time(self, name):
        b = dict(self.v)
        e = b[name]
        t = (1_500_000_000 + self.rnd.randint(0, 100_000_000)) * 1_000_000_000 + self.rnd.randint(0, 9_999_999) * 100
        after = {**b, name: (e[0], e[1], t)}
        lo = self.lower_only(name)
        return Op(f"time {name}{' (lower only)' if lo else ''}", lambda s: os.utime(self.u(name), ns=(t, t)),
                  lambda s: [b, after], after)

    # ----- sessions with open handles
    def op_pending(self, name, force=None):
        """SetDelete(true) on a handle that stays open, maybe a change through it, maybe
        SetDelete(false), a hold, the close. `force` (directed RK2 rounds): {"x": the change,
        "target": the file that a "replace" (a rename with replace through the handle) replaces,
        "dir": the name is an empty folder}; then no take-back and no hold. The change "caserename"
        renames the entry to another case of its name."""
        b = dict(self.v)
        is_dir = bool(force and force.get("dir"))
        if not force and self.rnd.random() < 0.15:
            empty = [d for d in self.dirs() if not self.children(d)]
            if empty:
                name, is_dir = self.rnd.choice(empty), True
        e = b[name + "\\"] if is_dir else b[name]
        lo = self.lower_only(name)
        has_stream = (not is_dir) and lo and name in [f"{self.z.prefix}l{i:02d}.txt" for i in STREAM_FILES]
        choices = ["none"] if is_dir else ["none", "write", "truncate", "attr", "time", "rename"] + (["stream"] * 3 if has_stream else [])
        if self.focus == "copyup.after-move" and not is_dir and lo:
            choices = ["write", "truncate", "attr", "time"]   # RK2: always a copy-up of this entry
        if force:
            x, takeback, hold = force["x"], False, 0.0
        else:
            x = self.rnd.choice(choices)
            takeback = self.rnd.random() < 0.25
            hold = self.rnd.uniform(0, 0.04)
        D = without(b, name)
        D_end = D
        cur = [name]
        xv = dict(b)
        renames = []
        tag = None
        if x == "write":
            add = f"+P{self.z.counter}"
            xv[name] = (e[0] + add, e[1], None)
            tag = "copy-up by a write" if lo else None
        elif x == "truncate":
            keep = len(cid(e[0]) or "") + 1
            n = max(keep, len(e[0].encode()) - 3)
            xv[name] = (e[0].encode()[:n].decode("utf-8", "replace"), e[1], None)
            tag = "copy-up by a truncate" if lo else None
        elif x == "attr":
            newa = (e[1] or 0) ^ HID
            xv[name] = (e[0], newa, e[2])
            tag = "copy-up by an attribute change" if lo else None
        elif x == "time":
            t = (1_500_000_000 + self.rnd.randint(0, 100_000_000)) * 1_000_000_000
            xv[name] = (e[0], e[1], t)
            tag = "copy-up by a time change" if lo else None
        elif x == "rename":
            for _ in range(self.rnd.randint(1, 3)):
                # a folder gets a new name at the top of the zone (never below itself)
                nn, _ = self.new_name("pr", "" if is_dir else ".txt", top=is_dir)
                renames.append(nn)
                xv = moved(xv, cur[-1], nn)
                cur.append(nn)
            tag = "rename"
        elif x == "caserename":
            head, leaf = name.rsplit("\\", 1)
            nn = head + "\\" + (leaf[0].lower() if leaf[0].isupper() else leaf[0].upper()) + leaf[1:]
            renames.append(nn)
            xv = moved(xv, name, nn)
            cur.append(nn)
            tag = "rename"
        elif x == "replace":
            # a rename onto an existing file with replace: the target's old content goes too
            tgt = force["target"]
            renames.append(tgt)
            xv = moved(without(xv, tgt), name, tgt)
            cur.append(tgt)
            D_end = without(D, tgt)
            tag = "rename"
        elif x == "stream":
            xv[name] = (e[0], e[1], None)
            tag = "copy-up by a write to a named stream"
        names = list(cur)

        def run(step):
            hs = []
            try:
                acc = GENERIC_READ | DELETE | (0 if is_dir else GENERIC_WRITE)
                h = must_open(self.u(name), acc)
                hs.append(h)
                s = None
                if x == "stream":
                    s = must_open(self.u(name) + ":ads", GENERIC_READ | GENERIC_WRITE)
                    hs.append(s)
                step[0] = 1
                h_disposition(h, True)
                step[0] = 2
                if x == "write":
                    h_append(h, xv[name][0][len(e[0]):].encode())
                elif x == "truncate":
                    h_truncate(h, len(xv[name][0].encode()))
                elif x == "attr":
                    h_basic(h, xv[name][1] or 0x80)
                elif x == "time":
                    h_basic(h, 0, xv[name][2])
                elif x in ("rename", "caserename"):
                    for nn in renames:
                        h_rename(h, self.u(nn))
                elif x == "replace":
                    h_rename(h, self.u(renames[0]), replace=True)
                elif x == "stream":
                    h_append(s, b"+S")
                step[0] = 3
                if takeback:
                    h_disposition(h, False)
                    step[0] = 4
                self.hold(hold)
                step[0] = 5
                while hs:
                    close_h(hs.pop())
                step[0] = 6
            finally:
                for hh in hs:
                    k32.CloseHandle(hh)

        def allowed(s):
            # D: the entry is deleted (under any of its names); D_end: also the target that a
            # "replace" replaced is gone (the rename was done). Without "replace" D_end is D.
            if s <= 0:
                return [b]
            if s == 1:
                return [b, D]
            if s == 2:
                return [D] if D_end is D else [D, D_end]
            if s == 3 and takeback:
                return [D_end, xv]
            return [xv] if takeback else [D_end]
        bs = "\\" if is_dir else ""
        keys = [n + bs for n in names]
        desc = (f"pending delete {name}{bs}{' (lower only)' if lo else ''}: x={x}"
                f"{' -> ' + ' -> '.join(renames) if renames else ''}{', taken back' if takeback else ''}")
        # the delete is still requested at the kill: stage 2, or stages 3 to 5 without a take-back
        requested = (lambda s: s == 2 or (not takeback and 3 <= s <= 5))
        # The close of a session with a copy-up or rename can return because the process died
        # (the driver completes the Cleanup); then the delete still hangs on the intent, which
        # ISSUE-23 can have lost. So that close counts as in flight when the process died around it.
        return Op(desc, run, allowed, xv if takeback else D_end,
                  pending={"names": keys, "tag": tag, "requested": requested},
                  deletes=[] if takeback else [keys[-1]], close_sensitive=(6,) if tag and not takeback else ())

    def op_doc(self, wr, empty):
        """FILE_FLAG_DELETE_ON_CLOSE as the only handle: a file (maybe with a write) or an empty folder."""
        is_dir = bool(empty) and self.rnd.random() < 0.25
        if not is_dir and not wr:
            return None
        name = self.rnd.choice(empty) if is_dir else self.prefer_lower_only(wr)
        b = dict(self.v)
        write = not is_dir and self.rnd.random() < 0.4
        W = dict(b)
        add = f"+D{self.z.counter}"
        if write:
            e = b[name]
            W[name] = (e[0] + add, e[1], None)
        D = without(b, name)

        def run(step):
            acc = GENERIC_READ | DELETE | (GENERIC_WRITE if write else 0)
            h = must_open(self.u(name), acc, SHARE_ALL, FLAG_DOC)
            try:
                step[0] = 1
                if write:
                    h_append(h, add.encode())
                step[0] = 2
            finally:
                close_h(h)
            step[0] = 3
        bs = "\\" if is_dir else ""
        return Op(f"delete-on-close {name}{bs}{' with a write' if write else ''}", run,
                  lambda s: [[b], [b, W], [W, D], [D]][s], D, close_sensitive=(3,), deletes=[name + bs])

    def op_doc2(self, name):
        """A second handle, a FILE_FLAG_DELETE_ON_CLOSE handle that closes first (delete pending
        behind the second handle), maybe writes through both, then the second handle closes."""
        b = dict(self.v)
        e = b[name]
        w1, w2 = self.rnd.random() < 0.3, self.rnd.random() < 0.3
        a1, a2 = f"+E{self.z.counter}", f"+F{self.z.counter}"
        W1 = {**b, name: (e[0] + (a1 if w1 else ""), e[1], None if w1 else e[2])}
        W2 = {**b, name: (W1[name][0] + (a2 if w2 else ""), e[1], None if (w1 or w2) else e[2])}
        D = without(b, name)

        def run(step):
            h2 = must_open(self.u(name), GENERIC_READ | (GENERIC_WRITE if w2 else 0))
            try:
                h = must_open(self.u(name), GENERIC_READ | DELETE | (GENERIC_WRITE if w1 else 0), SHARE_ALL, FLAG_DOC)
                try:
                    step[0] = 1
                    if w1:
                        h_append(h, a1.encode())
                    step[0] = 2
                finally:
                    close_h(h)
                step[0] = 3
                p, err = open_h(self.u(name), GENERIC_READ)
                if p is not None:
                    k32.CloseHandle(p)
                step[0] = 4
                if w2:
                    h_append(h2, a2.encode())
                step[0] = 5
                self.hold(self.rnd.uniform(0, 0.03))
                step[0] = 6
            finally:
                close_h(h2)
            step[0] = 7
        table = [[b], [b, W1], [W1], [W1], [W1, W2], [W2], [W2, D], [D]]
        return Op(f"delete-on-close behind a second handle {name}{' w1' if w1 else ''}{' w2' if w2 else ''}", run,
                  lambda s: table[s], D, close_sensitive=(7,), deletes=[name])

    def op_noshare(self, name):
        """A handle without FILE_SHARE_DELETE: a delete-on-close open, a DeleteFile or a rename must
        be refused (error 32). Or the other way: a delete-on-close handle first, then an open
        without FILE_SHARE_DELETE is refused, then the delete-on-close handle closes."""
        b = dict(self.v)
        e = b[name]
        if self.rnd.random() < 0.3:
            D = without(b, name)

            def run_rev(step):
                h = must_open(self.u(name), GENERIC_READ | DELETE, SHARE_ALL, FLAG_DOC)
                try:
                    step[0] = 1
                    p, err = open_h(self.u(name), GENERIC_READ, SHARE_RW)
                    if p is not None:
                        k32.CloseHandle(p)
                        raise RuntimeError(f"an open without FILE_SHARE_DELETE of {name} was not refused")
                    if err != ERROR_SHARING_VIOLATION:
                        raise OSError(None, "open without FILE_SHARE_DELETE", name, err)
                    step[0] = 2
                finally:
                    close_h(h)
                step[0] = 3
            return Op(f"delete-on-close, then a refused open without share-delete {name}", run_rev,
                      lambda s: [[b], [b], [b, D], [D]][s], D, close_sensitive=(3,), deletes=[name])
        how = self.rnd.choice(("doc", "delete", "rename"))
        write = self.rnd.random() < 0.3
        add = f"+H{self.z.counter}"
        W = {**b, name: (e[0] + add, e[1], None)} if write else b

        def run(step):
            h = must_open(self.u(name), GENERIC_READ | (GENERIC_WRITE if write else 0), SHARE_RW)
            try:
                step[0] = 1
                if how == "doc":
                    p, err = open_h(self.u(name), GENERIC_READ | DELETE, SHARE_ALL, FLAG_DOC)
                    if p is not None:
                        k32.CloseHandle(p)
                        raise RuntimeError(f"a delete-on-close open of {name} was not refused")
                elif how == "delete":
                    try:
                        os.remove(self.u(name))
                        raise RuntimeError(f"DeleteFile of {name} was not refused")
                    except OSError as ex:
                        err = ex.winerror
                else:
                    try:
                        os.rename(self.u(name), self.u(name) + ".no")
                        raise RuntimeError(f"a rename of {name} was not refused")
                    except OSError as ex:
                        err = ex.winerror
                if err != ERROR_SHARING_VIOLATION:
                    raise OSError(None, f"refused {how}", name, err)
                step[0] = 2
                if write:
                    h_append(h, add.encode())
                step[0] = 3
            finally:
                close_h(h)
            step[0] = 4
        return Op(f"no share-delete handle on {name}, {how} refused{' + write' if write else ''}", run,
                  lambda s: [[b], [b], [b, W], [W], [W]][s], W)

    # ----- the loop
    def scripted_op(self):
        """The next fixed change of a directed RK2 round, or None when the script is done."""
        if not self.script:
            return None
        kind, leaf, *rest = self.script.pop(0)
        name = self.z.prefix + leaf
        force = dict(rest[0]) if rest else None
        if force and "target" in force:
            force["target"] = self.z.prefix + force["target"]
        folder = kind == "rmdir" or bool(force and force.get("dir"))
        need = [name + ("\\" if folder else "")] + ([force["target"]] if force and "target" in force else [])
        if any(n not in self.v for n in need):
            raise RuntimeError(f"directed round: {need} not in the zone (the round needs fresh branches)")
        if kind == "pending":
            return self.op_pending(name, force=force)
        if kind == "rmdir":
            return self.op_rmdir(name)
        return self.op_delete(name)

    def run(self):
        while not self.ctx.kill_flag.is_set():
            if self.script is not None:
                try:
                    op = self.scripted_op()
                except RuntimeError as ex:
                    self.spontaneous = str(ex)
                    return
                if op is None:
                    # the script is done: no more changes until the round ends
                    self.ctx.kill_flag.wait()
                    return
            else:
                op = self.pick_op()
            self.z.history.append(op.desc)
            step = [0]
            self.busy = True
            try:
                op.run(step)
            except Exception as ex:  # noqa: BLE001
                self.busy = False
                late = self.ctx.kill_flag.is_set() or (self.ctx.point_round and self._dead_soon())
                err = f"{type(ex).__name__} {getattr(ex, 'winerror', '') or ex}"
                if not late:
                    self.spontaneous = f"{op.desc}: {err}"
                # RK2: the process ended by itself before the busy flags were read, so a request
                # that failed after the end counts
                self.ended_by_kill = (self.busy_at_kill or self.ctx.point_round) and late
                self.finish_inflight(op, f"{op.desc} ({err})", step[0])
                return
            self.busy = False
            if step[0] in op.close_sensitive and self.ctx.died_around_now():
                self.ended_by_kill = self.busy_at_kill or self.ctx.point_round
                self.finish_inflight(op, f"{op.desc} (the close returned when the process ended)", step[0] - 1)
                return
            self.v = op.after
            self.deleted |= set(op.deletes)
            self.done.append(op.desc)

    def finish_inflight(self, op, desc, stage):
        alts = op.allowed(stage)
        pend = None
        if op.pending and op.pending["requested"](stage):
            pend = op.pending
        # deletes of this op that no allowed view undoes are done (the first entries of a folder tree)
        self.deleted |= {k for k in op.deletes if all(k not in a for a in alts)}
        self.inflight = (desc, alts, pend)

    def hold(self, secs):
        """A pause with handles open: no request of this thread is in the file system meanwhile."""
        self.busy = False
        time.sleep(secs)
        self.busy = True

    def _dead_soon(self):
        time.sleep(0.05)
        return self.ctx.proc.poll() is not None


# ---------------------------------------------------------------------------------- checks
def journal_open_intents(upper):
    p = os.path.join(upper, ".unionfs", ".copyup_TMP~", "delete-intents.log")
    try:
        with open(p, encoding="utf-8", errors="replace") as f:
            lines = f.read().splitlines()
    except OSError:
        return 0
    live = set()
    for ln in lines:
        f = ln.split(" ")
        if f[0] == "I" and len(f) > 1:
            live.add(f[1])
        elif f[0] == "D" and len(f) > 1:
            live.discard(f[1])
    return len(live)


def classify(zone, actual, alts, lower_cids):
    kinds = set()
    for k, e in actual.items():
        if k in zone.issue23 and all(k not in a for a in alts):
            kinds.add("issue23")
        elif k in zone.deleted and all(k not in a for a in alts):
            kinds.add("lost")
        elif all(k not in a for a in alts):
            kinds.add("hidden" if cid(e[0]) in lower_cids else "other")
        elif e[0] != DIR and cid(e[0]) in lower_cids and not any(k in a and a[k][0] == e[0] for a in alts):
            kinds.add("hidden")
    for k in set().union(*[a.keys() for a in alts]):
        if all(k in a for a in alts) and k not in actual:
            kinds.add("missing")
    if not kinds:
        kinds.add("attrs" if any(same_view(a, actual, with_attrs=False) for a in alts) else "other")
    return kinds


class Epoch:
    """Fresh branches for a few rounds (--epoch), so that lower-only files are there to copy up
    and rename: the workers use them up within a few rounds."""

    def __init__(self, base, n, T, extra):
        self.dir = os.path.join(base, f"e{n}")
        self.up, self.lo = make_branches(self.dir, T)
        self.lower_snapshot = tree(self.lo)
        self.lower_cids = {cid(v[0]) for v in self.lower_snapshot.values() if cid(v[0])}
        self.m = Mount(ARGS.exe, ARGS.drive, self.up, [self.lo], os.path.join(self.dir, "logs"), extra=extra, name="rk")
        m = self.m
        # setup through the union: in each zone a lower folder and a lower file are deleted, so
        # that deleted names (whiteouts) exist from the first round
        m.start()
        for z in range(T):
            d = os.path.join(m.root, f"z{z}", "dir3")
            for dirpath, dirnames, filenames in os.walk(d, topdown=False):
                for f in filenames:
                    os.remove(os.path.join(dirpath, f))
                for dd in dirnames:
                    os.rmdir(os.path.join(dirpath, dd))
            os.rmdir(d)
            os.remove(os.path.join(m.root, f"z{z}", "l02.txt"))
        view = tree(m.root)
        m.stop()
        self.zones = []
        for z in range(T):
            pre = f"z{z}\\"
            zv = {k: e for k, e in view.items() if k.startswith(pre) and k != pre}
            ldirs = sorted(k[:-1] for k, e in self.lower_snapshot.items() if e[0] == DIR and k.startswith(pre) and k.count("\\") == 2)
            self.zones.append(Zone(z, zv, ldirs))
        self.static = {k: e for k, e in view.items() if not any(k.startswith(f"z{z}\\") and k != f"z{z}\\" for z in range(T))}


def is_fail(vs):
    """A violation fails the part. Only with --issue23 expected, a violation of the class issue23
    alone in a random round does not; in a directed round every violation fails."""
    return any(v.get("directed") or not (v["kinds"] == ["issue23"] and ARGS.issue23 == "expected") for v in vs)


def main():
    seed = ARGS.seed if ARGS.seed is not None else int(time.time()) % 100000
    base = os.path.abspath(ARGS.work)
    if os.path.exists(base):
        shutil.rmtree(base, onerror=lambda f, p, e: (os.chmod(p, stat.S_IWRITE), f(p)))
    T = max(1, ARGS.threads)
    E = max(1, ARGS.epoch)
    extra = [x for x in ARGS.extra.split(",") if x]
    t0 = time.perf_counter()
    total = ARGS.kills + ARGS.point_rounds
    prnd = random.Random(ARGS.point_seed)
    results = {"RK1": {"rounds": 0, "viol": []},
               "RK2": {"rounds": 0, "viol": [], "hit": 0, "repair_hit": 0, "missed": [], "skip": None}}
    rounds_log = []
    stats = collections.Counter()
    violations = []
    errors_before_kill = []
    ep = None
    n_ep = 0

    def check(ep, k, part, crash_args, krnd):
        """A kill during the mount-time repair (sometimes), the mount, and the comparison with the
        model. Returns (crash point armed, stop)."""
        m = ep.m
        n_open = journal_open_intents(ep.up)
        if n_open and krnd.random() < ARGS.repair_kills:
            stats[f"{part} repair kills"] += 1
            m.start(wait=False)
            # busy waits: time.sleep can sleep a whole timer tick (up to 15.6 ms) on Windows
            end = time.perf_counter() + 10
            while time.perf_counter() < end and m.running() and "loaded" not in m.log_text():
                pass
            end = time.perf_counter() + krnd.uniform(0, 0.0015)
            while time.perf_counter() < end:
                pass
            m.kill()
            text = m.log_text()
            if "loaded" in text and "READY" not in text and text.count("repair: delete intent") < n_open:
                stats[f"{part} repair kills inside the repair"] += 1
        point_on = crash_args is not None
        try:
            m.start(extra=extra + crash_args if crash_args else None)
        except MountError:
            code = m.proc.returncode if m.proc else None
            if point_on and code == 2 and results["RK2"]["rounds"] == 0:
                results["RK2"]["skip"] = "the exe does not know --test-crash-at (usage error at start)"
                return None, True
            if point_on and code == 99:
                stats["RK2 crash points hit in the mount-time repair"] += 1
                m.start(extra=None)
                point_on = False
            else:
                raise
        actual = tree(m.root)
        bad = []
        for zn in ep.zones:
            act = {kk: e for kk, e in actual.items() if kk.startswith(zn.prefix) and kk != zn.prefix}
            if not any(same_view(a, act) for a in zn.alts):
                bad.append((zn, classify(zn, act, zn.alts, ep.lower_cids), closest_diff(zn.alts, act)))
            zn.v = act       # the actual values also fill what the model left open (times)
            zn.issue23 = set()
        st_act = {kk: e for kk, e in actual.items() if kk in ep.static or not any(kk.startswith(z.prefix) for z in ep.zones)}
        if not same_view(ep.static, st_act):
            bad.append((None, {"other"}, diff(ep.static, st_act)))
        seen = collections.defaultdict(list)
        for kk, e in actual.items():
            if cid(e[0]):
                seen[cid(e[0])].append(kk)
        two = {c: v for c, v in seen.items() if len(v) > 1}
        if two:
            bad.append((None, {"two-names"}, two))
        lower_now = tree(ep.lo)
        if lower_now != ep.lower_snapshot:
            bad.append((None, {"lower-changed"}, diff(ep.lower_snapshot, lower_now)))
        stop = False
        if bad:
            prev = rounds_log[-1] if rounds_log else {}
            kinds_all = sorted(set().union(*[b_[1] for b_ in bad]))
            rec = {"part": prev.get("part", part), "seed": seed, "kill": prev.get("round", k), "kinds": kinds_all,
                   "point": prev.get("point"), "directed": bool(prev.get("directed")),
                   "inflight": prev.get("inflight"), "work": ep.dir,
                   "diffs": {(b_[0].prefix if b_[0] else "root"): {"kinds": sorted(b_[1]), "diff": b_[2]} for b_ in bad},
                   "last_ops": {z.prefix: list(z.history) for z in ep.zones}}
            violations.append(rec)
            results[rec["part"]]["viol"].append(rec)
            print(f"VIOLATION {kinds_all} seed {seed} kill {rec['kill']} ({rec['part']}"
                  f"{', point ' + rec['point'] if rec['point'] else ''}; branches {ep.dir})", flush=True)
            for zone_key, dd in rec["diffs"].items():
                print(f"  {zone_key}: {dd['kinds']} {dd['diff']}", flush=True)
            for zk, ops in rec["last_ops"].items():
                print(f"  last operations of {zk}: {ops}", flush=True)
            if prev.get("inflight"):
                print(f"  in flight at the kill: {prev['inflight']}", flush=True)
            if ARGS.stop_on_violation and is_fail([rec]):
                stop = True
        return point_on, stop

    try:
        stop = False
        for k in range(total):
            point_round = k >= ARGS.kills
            part = "RK2" if point_round else "RK1"
            krnd = random.Random(f"p{ARGS.point_seed}/{k - ARGS.kills}/main" if point_round else f"{seed}/{k}/main")
            sched = SCHEDULE[(k - ARGS.kills) % len(SCHEDULE)] if point_round else (None, None)
            scen = sched[1]
            # each directed round starts on fresh branches, so it is the same in every run
            directed = scen is not None
            if ep is None or k % E == 0 or k == ARGS.kills or directed:
                if ep is not None:
                    # the check after the last kill of the epoch
                    _, stop = check(ep, k, part, None, krnd)
                    ep.m.stop()
                    if stop:
                        break
                    if not any(v["work"] == ep.dir for v in violations):
                        shutil.rmtree(ep.dir, onerror=lambda f, p, e: (os.chmod(p, stat.S_IWRITE), f(p)))
                ep = Epoch(base, n_ep, T, extra)
                n_ep += 1
            crash_args = None
            if point_round:
                if scen is None:
                    pt = sched[0]
                    crash_args = ["--test-crash-at", f"{pt}#{prnd.randint(1, 3)}"]
                else:
                    pt = sched[0].split("#")[0]
                    crash_args = ["--test-crash-at", sched[0]]
            point_on, stop = check(ep, k, part, crash_args, krnd)
            if stop:
                if ep.m.running():
                    ep.m.stop()
                break
            m = ep.m
            # the round
            ctx = Ctx(m.root, ep.up, m.proc, point_on)
            if point_round and scen is not None:
                # a directed round: one thread runs the fixed changes, the other zones rest
                zn = ep.zones[scen["zone"] % T]
                ws = [Worker(zn, ctx, random.Random(f"p{ARGS.point_seed}/{k - ARGS.kills}/{zn.idx}"),
                             script=scen["ops"] if point_on else [])]
            elif point_round:
                # RK2 is a fixed-seed part: its choices come from the point seed, not from --seed
                ws = [Worker(zn, ctx, random.Random(f"p{ARGS.point_seed}/{k - ARGS.kills}/{zn.idx}"),
                             focus=pt if point_on else None) for zn in ep.zones]
            else:
                ws = [Worker(zn, ctx, random.Random(f"{seed}/{k}/{zn.idx}")) for zn in ep.zones]
            for w in ws:
                w.start()
            exited_at_point = False
            if point_on:
                end = time.monotonic() + 3.0
                while time.monotonic() < end and m.running():
                    time.sleep(0.002)
                exited_at_point = not m.running() and m.proc.returncode == 99
            else:
                time.sleep(krnd.uniform(0.005, 0.25))
            ctx.kill_flag.set()
            for w in ws:
                w.busy_at_kill = w.busy
            m.kill()
            for w in ws:
                w.join(60)
                if w.is_alive():
                    raise RuntimeError("a worker thread hangs after the kill")
            results[part]["rounds"] += 1
            if exited_at_point:
                results["RK2"]["hit"] += 1
            elif point_on:
                # the round did not end at its crash point: it tested nothing of that point (a
                # point that is gone or no longer reached by these changes); the part fails
                results["RK2"]["missed"].append(f"round {k - ARGS.kills + 1} at {crash_args[1]}"
                                                f"{' (directed)' if directed else ''}")
            elif point_round and crash_args is not None:
                results["RK2"]["repair_hit"] += 1
            inflight = []
            pending_now = met_now = False
            for w in ws:
                zn = w.z
                stats["changes"] += len(w.done)
                stats["deletes"] += sum(1 for d in w.done if d.startswith(("delete ", "rmdir ", "rmtree ", "pending delete", "delete-on-close")))
                for d in w.done:
                    for kw in ("pending delete", "delete-on-close", "no share-delete", "truncate", "attributes", "time ", "rmtree", "case rename"):
                        if d.startswith(kw):
                            stats[kw.strip()] += 1
                zn.v = w.v
                zn.deleted |= w.deleted
                if w.inflight:
                    zn.alts = w.inflight[1]
                    inflight.append(f"{zn.prefix} {w.inflight[0]}")
                    pend = w.inflight[2]
                    if pend:
                        pending_now = True
                        if pend["tag"]:
                            zn.issue23 = set(pend["names"])
                            zn.deleted -= zn.issue23
                            met_now = True
                        else:
                            zn.deleted |= set(pend["names"])
                else:
                    zn.alts = [w.v]
                # a name that the model has again is no longer a deleted one
                zn.deleted -= set().union(*[a.keys() for a in zn.alts])
                if w.spontaneous:
                    errors_before_kill.append(f"kill {k}: {w.spontaneous}")
                    results[part]["errors"] = results[part].get("errors", 0) + 1
            for zn in ep.zones:
                if not any(w.z is zn for w in ws):
                    zn.alts = [zn.v]      # a zone without a thread in this round (directed rounds)
            # counted once per kill (several threads can have a pending SetDelete at one kill)
            if pending_now:
                stats[f"{part} kills while a SetDelete was pending"] += 1
            if met_now:
                stats[f"{part} kills while a pending SetDelete met a copy-up or rename"] += 1
            in_flight = sum(1 for w in ws if w.ended_by_kill)
            stats[f"{part} kills"] += 1
            stats[f"{part} thread requests busy at the kill"] += sum(1 for w in ws if w.busy_at_kill)
            if in_flight:
                stats[f"{part} kills that ended a request in flight"] += 1
            rounds_log.append({"part": part, "round": k, "changes": sum(len(w.done) for w in ws), "inflight": inflight,
                               "point": crash_args[1] if crash_args else None, "exited_at_point": exited_at_point,
                               "requests_ended": in_flight, "directed": directed})
            if (k + 1) % 25 == 0:
                print(f"{k + 1} rounds, {stats['changes']} changes, {len(violations)} violations", flush=True)
        if ep is not None and not stop:
            # the check after the last kill
            check(ep, total, "RK2" if total > ARGS.kills else "RK1", None, random.Random(f"{seed}/{total}/main"))
            ep.m.stop()
            if not any(v["work"] == ep.dir for v in violations):
                shutil.rmtree(ep.dir, onerror=lambda f, p, e: (os.chmod(p, stat.S_IWRITE), f(p)))
    finally:
        if ep is not None and ep.m.running():
            ep.m.kill()
    secs = time.perf_counter() - t0

    def count(vs):
        c = collections.Counter()
        for v in vs:
            for kd in v["kinds"]:
                c[kd] += 1
        return dict(c)

    def part_text(p):
        o23 = [v["kill"] for v in results[p]["viol"] if "issue23" in v["kinds"]]
        busy = f" ({stats[p + ' thread requests busy at the kill']} thread requests busy at the kill)" if p == "RK1" else ""
        return (f"{stats[p + ' kills that ended a request in flight']} of {stats[p + ' kills']} kills ended a request "
                f"in flight{busy}; "
                f"{stats[p + ' kills while a SetDelete was pending']} kills while a SetDelete was pending "
                f"({stats[p + ' kills while a pending SetDelete met a copy-up or rename']} of them in a copy-up or "
                f"rename of that entry); {stats[p + ' repair kills']} kills during the mount-time repair "
                f"({stats[p + ' repair kills inside the repair']} before its last intent was finished); "
                f"issue23 at kills {o23} (--issue23 {ARGS.issue23})")
    common = (f"{T} threads, fresh branches every {E} rounds; {stats['changes']} changes returned success "
              f"({stats['deletes']} deletes; {stats['pending delete']} pending-SetDelete sessions, "
              f"{stats['delete-on-close']} delete-on-close, {stats['no share-delete']} no-share-delete, "
              f"{stats['truncate']} truncates, {stats['attributes']} attribute and {stats['time']} time changes, "
              f"{stats['rmtree']} folder trees, {stats['case rename']} case renames, in both parts); "
              f"{len(errors_before_kill)} errors before a kill")
    issue23_kills = [v["kill"] for v in violations if "issue23" in v["kinds"]]
    checks = []
    r1 = results["RK1"]
    # A change that failed before the kill (a refused rename, a delete that was not refused, ...)
    # is a defect too: it fails the part, not only a line in the output.
    st1 = "FAIL" if is_fail(r1["viol"]) or r1.get("errors") else "PASS"
    checks.append({"id": "RK1", "title": "random kills: the view after each new mount is an allowed one",
                   "status": st1 if ARGS.kills else "SKIP", "seconds": round(secs, 3), "function": "random_kill_rounds",
                   "detail": f"seed {seed}: {r1['rounds']} random kills, {len(r1['viol'])} rounds with a violation "
                             f"{count(r1['viol'])}, {r1.get('errors', 0)} errors before a kill; {part_text('RK1')}; {common}"})
    if ARGS.point_rounds:
        r2 = results["RK2"]
        if not r2["skip"] and r2["rounds"] == 0:
            r2["skip"] = "no RK2 round ran (the run stopped before RK2)"
        if r2["skip"]:
            checks.append({"id": "RK2", "title": "crash points: the view after each new mount is an allowed one",
                           "status": "SKIP", "detail": r2["skip"], "function": "crash_point_rounds"})
        else:
            st2 = "FAIL" if is_fail(r2["viol"]) or r2.get("errors") or r2["missed"] else "PASS"
            missed = (f"{len(r2['missed'])} rounds did not reach their crash point {r2['missed']}"
                      if r2["missed"] else "every round reached its crash point")
            checks.append({"id": "RK2", "title": "crash points: the view after each new mount is an allowed one",
                           "status": st2, "function": "crash_point_rounds",
                           "detail": f"point seed {ARGS.point_seed}: {r2['rounds']} rounds, {r2['hit']} ended at their crash "
                                     f"point ({r2['repair_hit']} more in the mount-time repair); {missed}; "
                                     f"{len(r2['viol'])} rounds with a violation {count(r2['viol'])}, "
                                     f"{r2.get('errors', 0)} errors before a kill; "
                                     f"{part_text('RK2')}"})
    for c in checks:
        print("RESULT", c["id"], c["status"], c["detail"], flush=True)
    if errors_before_kill:
        print("errors before a kill:", errors_before_kill[:20], flush=True)
    if ARGS.json:
        doc = {"checks": checks, "seed": seed, "kills": ARGS.kills, "point_rounds": ARGS.point_rounds,
               "stats": dict(stats), "issue23_kills": issue23_kills, "errors_before_kill": errors_before_kill[:100],
               "violations": violations[:50], "rounds": rounds_log}
        with open(ARGS.json, "w", encoding="utf-8") as f:
            json.dump(doc, f, ensure_ascii=False, indent=1, default=str)
    return 1 if any(c["status"] == "FAIL" for c in checks) else 0


def random_kill_rounds():
    """RK1: random kills while 4 threads make changes (creates, deletes, renames, folder re-creates,
    truncates, attribute and time changes, pending SetDelete with changes and take-backs,
    FILE_DELETE_ON_CLOSE with and without a second handle, handles without FILE_SHARE_DELETE) and
    during the mount-time repair; after each new mount the view (names, content, file attributes
    and times) must be an allowed one.

    @relation(ISSUE-01, ISSUE-02, ISSUE-03, ISSUE-04, ISSUE-23, ISSUE-24, REQ-CRASH-04, REQ-CRASH-06, scope=function)
    """
    return main()


def crash_point_rounds():
    """RK2: the same workload; each round ends at a named crash point (--test-crash-at NAME#N) chosen
    from a fixed seed, and directed rounds with fixed changes end at fixed points; after each new
    mount the view must be an allowed one.

    @relation(ISSUE-23, ISSUE-24, REQ-CRASH-01, REQ-CRASH-02, REQ-CRASH-03, REQ-CRASH-04, REQ-CRASH-06, scope=function)
    """
    return main()


if __name__ == "__main__":
    sys.exit(random_kill_rounds())
