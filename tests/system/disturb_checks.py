r"""Checks DS1, DS2 and DS3 of the suite "disturb" (ISSUE-29): the system tests pass while a program
reads the repository tree, and they leave nothing of a test union in that tree.

DS1 (a check script of its own, run by tools\test.ps1 as the suite "disturb"):

    python -I disturb_checks.py --exe <winunionfs.exe> --drive T: --work <dir> --repo <repository>
                                [--renames 40] [--json <out.json>]

The check starts disturb.py on the repository folder (a stand-in for an editor's file watcher,
an indexer or the docs server: it walks the tree and opens each name it lists and each new or
changed name of a change event for 20 ms,
sharing read, write and delete). Then it makes fresh branches in <work> (tools\test.ps1 puts
<work> in the test place, outside the repository), mounts them itself (mountctl.py) and renames
--renames merged folders through the union, one after the other. Each folder is in the lower
branch with a nested tree and in the upper branch with one file, so each rename first copies the
lower files up and then moves the upper folder: the step that another program's handle blocks.

DS1 passes when no rename was refused, every renamed tree is complete under its new name, and
the disturber ran the whole time and opened folders and files. When <work> is inside the
repository (only with tools\test.ps1 -AllowTestRootInRepo, to show that the check has teeth),
the disturber sees the new files and the renames are refused now and then.

The script puts itself in a Windows job object (kill on close) before it starts any child, so
the disturber and the union process are in that job from their start; the job ends them when this
script ends, also when it is killed at any moment; the disturber is stopped first in the cleanup, so a mount
that fails (drive in use) cannot leave it running. --wait-before-mount (default 1 s) is the time
the disturber gets before the mount; the self-test (tools\selftest.ps1) makes it long and kills
this script in that time.

<work> must be a new folder, an empty one, or one that this script made (marker file
.ds1-work); anything else is refused, not removed.

DS2 and DS3 (the "verdict" form; tools\test.ps1 calls it once after the last suite of a run of
all suites):

    python -I disturb_checks.py verdict --record <reader-run.json> --repo <repository>
                                --results <.work\results> --ds1 <DS1 raw json> --json <out.json>

In a run of all suites, tools\test.ps1 starts a reader (disturb.py on the repository, the
settings of DS1: --mode both --hold-ms 20 --threads 4 --skip .git,.venv,target, and
--watch-new-only: a change event opens only a name that no walk has listed) before the first
suite and ends it by its PID after the last one. <reader-run.json> is the record of test.ps1:
the PID, the time when test.ps1 started the reader (started_at), the time when the first mount
suite started (first_mount_suite_at) and whether the reader ran then, whether the process still
ran after the last suite, the time of that look (stopped_at), the probe file (see below), and the
files of the reader (statistics, new names). The verdict writes DS1 (copied from --ds1), DS2 and
DS3 into one raw file.

DS2 passes only when all of this holds. The start: the reader ran when the first mount suite
started, and its own statistics say it started before that; the statistics name the PID of the
record and a start time not more than 5 s before started_at (so they are of this reader). The
settings: the reader read the repository folder itself (not a sub-folder) with the settings of
DS1 (skip list .git, .venv, target; mode both; 20 ms; 4 threads; --watch-new-only; links not
followed). The end: the process still ran after the last suite, the record has stopped_at, the
reader wrote its statistics at most 15 s before stopped_at, finished its last walk at most
max(90 s, 3 mean walk times) before it, and opened a folder and a file of its walk at most 30 s
before it; it queued no new name of a change event more than 30 s after its holders took the
last one. The probe: after the last suite tools\test.ps1 made a new file below the repository
(.work\results\reader-probe-*.txt); the reader's events file must name it, its last batch of
change events must come after it, and a holder must have taken a new name after it (the path
"open each new name at once" of an editor). The walk: at least one full walk (a walk counts only
when the repository folder could be listed); the holders opened or failed each name that the
last full walk listed (at most a tenth, or 20, failed); that walk listed at least 90 % of the
names that the same walk lists in the tree after the run; in all, opened folders and files and
failed at most a tenth of that (or 20); at least one change event; no ended thread. And every
other check of the run passed: DS1, DS3, and no unexpected failure in the result file of every
other suite of this run (written after the run started); the record must list the suites of the
run (the first mount suite and disturb among them). A reader that died, never started,
started late, read a wrong folder, or stopped reading, listing, opening or watching is a FAIL.

DS3 passes when nothing of a test union is below the repository (outside .git and outside
.work\mount, the state folder of tools\mount.ps1 for a union mounted by hand). Two sources: every
new name that the reader's change notification reported during the run (with the attributes it
had at that moment), and a walk of the whole tree after the reader ended. A name counts when it
is one of these: the metadata folder .unionfs or the copy-up temp folder .copyup_TMP~ of a
union, the journal delete-intents.log, a whiteout or opaque marker (*_HIDDEN~, *_OPAQUE~), the
marker file of a run folder or a test place, the lock file of a test place, the marker file of
the DS1 work folder, a state file of tools\mount.ps1 (pid-<n>.json, mount-args.json), a mount
log (the names of mount.ps1 and mountctl.py, or a .log file whose first line has the time stamp
of the union's log and that holds a line of a mount), a folder that holds an "upper" and a
"lower..." folder (branch folders), or a folder that is a link (a folder mount point of WinFsp is
one). Sources, editor files, the docs server and the normal outputs (target, .work\results,
.work\coverage, .work\docs, docs\test-reports, .venv) have none of these names. Why both
sources: a folder mount point exists only while its union runs, so only the change notification
sees it; the notification can lose events when its buffer is full (counted as "overflows"), and
then the walk still sees every file that stays. DS3 also fails when the events file is missing or
has fewer lines than the reader counted new names: then that source was lost.

    python -I disturb_checks.py scan --repo <tree> [--events <file>]

The same DS3 rules on a prepared tree (for tools\selftest.ps1). Prints the findings; exit code 1
when there is one.

Exit code 1 when a check failed. --json writes {"checks": [{"id", "title", "status", "detail",
"seconds", "function"}]} like the other suites.
"""
import argparse
import ctypes
import json
import os
import re
import shutil
import subprocess
import sys
import time
from ctypes import wintypes

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from hints import FOLDER_RENAME_REFUSED  # noqa: E402
from mountctl import Mount  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
CREATE_NO_WINDOW = 0x08000000
FILES = {"a.txt": "A", "b.txt": "B", "sub\\c.txt": "C", "sub\\deep\\d.txt": "D"}
WORK_MARKER = ".ds1-work"
OPEN_LIMIT = 30   # DS2: seconds without an open of the walk, or without a taken change event
ARGS = None   # DS1 arguments (set in ds1_main)
VARGS = None  # verdict arguments (set in verdict_main)

# A job object that ends its processes when its last handle is closed (this script ends or is
# killed): JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE.
_k32 = ctypes.WinDLL("kernel32", use_last_error=True)
_k32.CreateJobObjectW.restype = wintypes.HANDLE
_k32.CreateJobObjectW.argtypes = [ctypes.c_void_p, wintypes.LPCWSTR]
_k32.SetInformationJobObject.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD]
_k32.AssignProcessToJobObject.argtypes = [wintypes.HANDLE, wintypes.HANDLE]


class _IoCounters(ctypes.Structure):
    _fields_ = [(n, ctypes.c_ulonglong) for n in ("r_ops", "w_ops", "o_ops", "r_bytes", "w_bytes", "o_bytes")]


class _BasicLimits(ctypes.Structure):
    _fields_ = [("PerProcessUserTimeLimit", ctypes.c_longlong), ("PerJobUserTimeLimit", ctypes.c_longlong),
                ("LimitFlags", wintypes.DWORD), ("MinimumWorkingSetSize", ctypes.c_size_t),
                ("MaximumWorkingSetSize", ctypes.c_size_t), ("ActiveProcessLimit", wintypes.DWORD),
                ("Affinity", ctypes.c_size_t), ("PriorityClass", wintypes.DWORD), ("SchedulingClass", wintypes.DWORD)]


class _ExtendedLimits(ctypes.Structure):
    _fields_ = [("BasicLimitInformation", _BasicLimits), ("IoInfo", _IoCounters), ("ProcessMemoryLimit", ctypes.c_size_t),
                ("JobMemoryLimit", ctypes.c_size_t), ("PeakProcessMemoryUsed", ctypes.c_size_t),
                ("PeakJobMemoryUsed", ctypes.c_size_t)]


def kill_on_close_job():
    job = _k32.CreateJobObjectW(None, None)
    if not job:
        raise OSError(ctypes.get_last_error(), "CreateJobObject failed")
    info = _ExtendedLimits()
    info.BasicLimitInformation.LimitFlags = 0x2000   # JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    if not _k32.SetInformationJobObject(job, 9, ctypes.byref(info), ctypes.sizeof(info)):   # JobObjectExtendedLimitInformation
        raise OSError(ctypes.get_last_error(), "SetInformationJobObject failed")
    return job


_k32.GetCurrentProcess.restype = wintypes.HANDLE
_k32.IsProcessInJob.argtypes = [wintypes.HANDLE, wintypes.HANDLE, ctypes.POINTER(wintypes.BOOL)]


def join_job(job):
    """Puts this script itself in the job. Each process it starts afterwards is in the job from its
    creation on, so there is no moment in which a kill of this script leaves a child running (a
    union that was assigned only after its mount answered stayed mounted, ISSUE-29 re-check F1)."""
    if not _k32.AssignProcessToJobObject(job, _k32.GetCurrentProcess()):
        raise OSError(ctypes.get_last_error(), "AssignProcessToJobObject failed for this script")


def assert_in_job(job, proc):
    inside = wintypes.BOOL(0)
    if not _k32.IsProcessInJob(int(proc._handle), job, ctypes.byref(inside)) or not inside.value:
        raise OSError(ctypes.get_last_error(), f"PID {proc.pid} is not in the job of this script")


def fresh_work(work):
    """Makes <work> new; removes an old one only when this script made it (marker file)."""
    if os.path.exists(work):
        if os.path.splitdrive(work)[1].strip("\\/") == "":
            sys.exit(f"disturb_checks.py: --work {work} is a drive root")
        if os.listdir(work) and not os.path.isfile(os.path.join(work, WORK_MARKER)):
            sys.exit(f"disturb_checks.py: --work {work} is not empty and has no {WORK_MARKER} file; it is not removed")
        shutil.rmtree(work)
    os.makedirs(work)
    with open(os.path.join(work, WORK_MARKER), "w", encoding="utf-8") as f:
        f.write("work folder of disturb_checks.py (DS1)\n")


def put(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(data)


def listing(root):
    out = {}
    for dirpath, _dirs, files in os.walk(root):
        for n in files:
            p = os.path.join(dirpath, n)
            with open(p, encoding="utf-8") as f:
                out[os.path.relpath(p, root)] = f.read()
    return out


def inside(path, root):
    p, r = os.path.normcase(os.path.abspath(path)) + "\\", os.path.normcase(os.path.abspath(root)).rstrip("\\") + "\\"
    return p.startswith(r)


# ----------------------------------------------------------------------------- DS3 rules
FILE_ATTRIBUTE_DIRECTORY = 0x10
FILE_ATTRIBUTE_REPARSE_POINT = 0x400
UNION_NAMES = {
    ".unionfs": "the metadata folder of a union",
    ".copyup_tmp~": "the copy-up temp folder of a union",
    "delete-intents.log": "a delete-intent journal",
    ".winunionfs-test-run": "the marker file of a run folder",
    ".winunionfs-test-place": "the marker file of a test place",
    ".winunionfs-test-place.lock": "the lock file of a test place",
    ".ds1-work": "the marker file of the DS1 work folder",
    "mount-args.json": "a state file of a test mount (tools\\mount.ps1)",
}
PID_FILE = re.compile(r"^pid-\d+\.json$", re.IGNORECASE)
MOUNT_PS1_LOG = re.compile(r"^winunionfs-\d{8}-\d{6}-\d{3}\.log$", re.IGNORECASE)
MOUNTCTL_LOG = re.compile(r"^[A-Za-z0-9_]+-\d{4}\.log$")
LOG_HEAD = re.compile(r"^\d\d:\d\d:\d\d\.\d{3} ")
LOG_WORDS = ("READY pid=", "opaque markers from", " mounted ", " stopping", " stopped")
# Not looked at: git's own folder, and the state folder of a union that a person mounts by hand
# with tools\mount.ps1 and its default -StateDir.
SKIPPED = ((".git",), (".work", "mount"))


def is_mount_log(path):
    """A .log file whose first line has the time stamp of the union's log, and that holds a line
    that only a mount writes."""
    try:
        with open(path, "rb") as f:
            head = f.read(8192).decode("utf-8", "replace")
    except OSError:
        return False
    return bool(LOG_HEAD.match(head)) and any(w in head for w in LOG_WORDS)


def classify(path, name, parent_name, attrs):
    """The reason why the name belongs to a test union, or None. attrs: the file attributes, or
    None when the name was gone when it was looked at."""
    low = name.lower()
    if low in UNION_NAMES:
        return UNION_NAMES[low]
    if low.endswith("_hidden~"):
        return "a whiteout marker"
    if low.endswith("_opaque~"):
        return "an opaque marker"
    if PID_FILE.match(name):
        return "a state file of a test mount (tools\\mount.ps1)"
    if MOUNT_PS1_LOG.match(name):
        return "a mount log (tools\\mount.ps1)"
    if MOUNTCTL_LOG.match(name) and parent_name.lower() == "logs":
        return "a mount log of a check script (mountctl.py)"
    if attrs is not None and attrs & FILE_ATTRIBUTE_DIRECTORY and attrs & FILE_ATTRIBUTE_REPARSE_POINT:
        return "a folder that is a link (a folder mount point, a junction)"
    if attrs is not None and not attrs & FILE_ATTRIBUTE_DIRECTORY and low.endswith(".log") and is_mount_log(path):
        return "a mount log (its text is the log of a union)"
    return None


def branch_sets(children):
    """children: {folder: set of names of its subfolders}. The folders that hold an "upper" and
    a "lower..." folder."""
    return [d for d, names in children.items()
            if "upper" in {n.lower() for n in names} and any(n.lower().startswith("lower") for n in names)]


def rel_parts(path, repo):
    """The parts of `path` below `repo`, or None when it is not below it."""
    p, r = os.path.normcase(os.path.abspath(path)), os.path.normcase(os.path.abspath(repo)).rstrip("\\")
    if not p.startswith(r + "\\"):
        return None
    return os.path.abspath(path)[len(r) + 1:].split("\\")


def skipped(parts):
    low = [x.lower() for x in parts]
    return any(low[:len(s)] == list(s) for s in SKIPPED)


def scan_tree(repo):
    """The DS3 walk: every entry below `repo` (no link is followed). Returns (findings, entries)."""
    findings, children, entries = [], {}, 0
    todo = [repo]
    while todo:
        d = todo.pop()
        try:
            it = list(os.scandir(d))
        except OSError:
            continue
        for e in it:
            parts = rel_parts(e.path, repo)
            if parts is None or skipped(parts):
                continue
            entries += 1
            try:
                attrs = e.stat(follow_symlinks=False).st_file_attributes
            except OSError:
                attrs = None
            why = classify(e.path, e.name, os.path.basename(d), attrs)
            if why:
                findings.append(("\\".join(parts), why, "walk"))
            if attrs is not None and attrs & FILE_ATTRIBUTE_DIRECTORY:
                children.setdefault(d, set()).add(e.name)
                if not attrs & FILE_ATTRIBUTE_REPARSE_POINT:
                    todo.append(e.path)
    for d in branch_sets(children):
        findings.append(("\\".join(rel_parts(d, repo)), "branch folders (an upper and a lower folder)", "walk"))
    return findings, entries


def scan_events(repo, events):
    """The DS3 check of the new names that the reader saw. Returns (findings, lines)."""
    findings, children, lines = [], {}, 0
    try:
        with open(events, encoding="utf-8", errors="replace") as f:
            raw = f.read().splitlines()
    except OSError:
        return findings, None
    for line in raw:
        attrs_text, _, path = line.partition("\t")
        if not path:
            continue
        lines += 1
        parts = rel_parts(path, repo)
        if parts is None or skipped(parts):
            continue
        attrs = None if attrs_text == "gone" else int(attrs_text, 16) if re.fullmatch(r"[0-9a-f]+", attrs_text) else None
        why = classify(path, os.path.basename(path), os.path.basename(os.path.dirname(path)), attrs)
        if why:
            findings.append(("\\".join(parts), why, "change event"))
        if attrs is not None and attrs & FILE_ATTRIBUTE_DIRECTORY:
            children.setdefault(os.path.dirname(path), set()).add(os.path.basename(path))
    for d in branch_sets(children):
        parts = rel_parts(d, repo)
        if parts is not None:
            findings.append(("\\".join(parts), "branch folders (an upper and a lower folder)", "change event"))
    return findings, lines


def ds3_findings(repo, events):
    """All DS3 findings (each path once) and a short text of what was looked at."""
    f1, entries = scan_tree(repo)
    f2, lines = (scan_events(repo, events) if events else ([], None))
    seen, out = set(), []
    for rel, why, src in f1 + f2:
        if rel.lower() not in seen:
            seen.add(rel.lower())
            out.append((rel, why, src))
    looked = f"{entries} entries walked after the run" + (
        f", {lines} new names from the reader's change events" if lines is not None else ", no change events (no file)")
    return out, looked


# ----------------------------------------------------------------------------- the checks
def ds1_merged_folder_renames_while_the_repository_is_read():
    """DS1: merged-folder renames through a union whose branches are in the test place succeed
    while a program walks the repository tree and opens each new file in it.

    @relation(ISSUE-29, scope=function)
    """
    work, repo = os.path.abspath(ARGS.work), os.path.abspath(ARGS.repo)
    fresh_work(work)
    upper, lower = os.path.join(work, "upper"), os.path.join(work, "lower")
    n = ARGS.renames
    for i in range(n):
        for rel, data in FILES.items():
            put(os.path.join(lower, f"m{i:02d}", rel), data + str(i))
        put(os.path.join(upper, f"m{i:02d}", "u.txt"), f"U{i}")
    expect = {f"m{i:02d}": {**{rel: data + str(i) for rel, data in FILES.items()}, "u.txt": f"U{i}"} for i in range(n)}

    stats = os.path.join(work, "disturb-stats.json")
    job = kill_on_close_job()   # kept open until this process ends
    join_job(job)               # before any child starts
    disturber = subprocess.Popen(
        [sys.executable, "-I", "-X", "utf8", os.path.join(HERE, "disturb.py"), repo, "--mode", "both", "--hold-ms", "20",
         "--threads", "4", "--skip", ".git,.venv,target", "--seconds", "300", "--stats", stats],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, creationflags=CREATE_NO_WINDOW)
    mount = Mount(ARGS.exe, ARGS.drive, upper, [lower], os.path.join(work, "logs"), name="DS1")
    refused, other = [], []
    try:
        assert_in_job(job, disturber)
        time.sleep(ARGS.wait_before_mount)   # the disturber sets up its change notification and starts its walk
        mount.start()
        assert_in_job(job, mount.proc)
        t0 = time.perf_counter()
        for i in range(n):
            src, dst = os.path.join(mount.root, f"m{i:02d}"), os.path.join(mount.root, f"r{i:02d}")
            try:
                os.rename(src, dst)
            except OSError as e:
                (refused if e.winerror == 5 else other).append(f"m{i:02d}: {type(e).__name__} {e.winerror}")
        secs = time.perf_counter() - t0
        wrong = []
        for i in range(n):
            name = f"m{i:02d}"
            moved = not any(r.startswith(name + ":") for r in refused + other)
            got = listing(os.path.join(mount.root, f"r{i:02d}" if moved else name))
            if got != expect[name] or os.path.exists(os.path.join(mount.root, name)) == moved:
                wrong.append(name)
        alive = disturber.poll() is None
    finally:
        # The disturber first: mount.stop() can raise (drive still in use), and the disturber
        # must not outlive the check.
        try:
            if disturber.poll() is None:
                disturber.kill()
                disturber.wait(30)
        finally:
            mount.stop()
    try:
        with open(stats, encoding="utf-8") as f:
            st = json.load(f)
    except (OSError, ValueError):
        st = {}
    opened = st.get("folders", 0) + st.get("files", 0)
    where = "inside" if inside(work, repo) else "outside"
    summary = (f"{n - len(refused) - len(other)} of {n} renames done in {secs:.1f} s; branches {where} the repository; "
               f"disturber: {st.get('folders', 0)} folders and {st.get('files', 0)} files opened, "
               f"{st.get('change_events', 0)} change events")
    assert not refused, f"{len(refused)} of {n} renames refused with error 5 ({', '.join(refused[:5])}); {FOLDER_RENAME_REFUSED}; {summary}"
    assert not other, f"renames failed: {', '.join(other[:5])}; {summary}"
    assert not wrong, f"wrong tree after the rename: {', '.join(wrong[:5])}; {summary}"
    assert alive and opened > 0, f"the disturber did not run the whole time (alive {alive}, {opened} opens); {summary}"
    return summary


class Skip(Exception):
    """The check did not run (its text says why)."""


def _record():
    with open(VARGS.record, encoding="utf-8") as f:
        return json.load(f)


def _reader_stats(rec):
    try:
        with open(rec.get("stats") or "", encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def ds3_nothing_of_a_test_union_in_the_repository():
    """DS3: after a run of all suites, nothing of a test union is below the repository (outside
    .git): no run folder, branch folder, folder mount point, mount log, state file of a test
    mount, metadata folder, journal, whiteout or opaque marker, run or place marker. Sources: the
    reader's change events during the run and a walk of the tree after it.

    @relation(ISSUE-29, scope=function)
    """
    rec = _record()
    if not rec.get("reader"):
        raise Skip(rec.get("why_off") or "no reader in this run")
    found, looked = ds3_findings(os.path.abspath(VARGS.repo), rec.get("events"))
    st = _reader_stats(rec)
    lost = st.get("overflows", 0)
    note = f"{looked}; lost event batches (overflows): {lost}"
    if found:
        counts = {}
        for _rel, why, src in found:
            counts[(why, src)] = counts.get((why, src), 0) + 1
        per_reason = ", ".join(f"{why} (seen by the {src}): {n}" for (why, src), n in sorted(counts.items()))
        raise AssertionError(f"{len(found)} names of a test union below the repository; per reason: {per_reason}; first "
                             "names: " + "; ".join(f"{rel} ({why}, seen by the {src})" for rel, why, src in found[:8])
                             + f"; {note}")
    # The change events are the only source that sees a folder mount point (it is gone after the
    # run). A missing events file, or fewer lines than the reader counted new names, means that
    # source was lost: then DS3 cannot say that nothing came and went.
    lines = _event_lines(rec.get("events"))
    assert lines is not None, f"the reader's change events are missing ({rec.get('events')}); {note}"
    assert lines >= st.get("new_names", 0), (f"the events file has {lines} lines, but the reader counted "
                                             f"{st.get('new_names', 0)} new names; {note}")
    return f"nothing of a test union below the repository; {note}"


def _event_lines(path):
    """The number of lines of the reader's events file, or None when there is no such file."""
    try:
        with open(path or "", encoding="utf-8", errors="replace") as f:
            return sum(1 for ln in f if "\t" in ln)
    except OSError:
        return None


# The settings of the reader of a run (tools\common.ps1 Start-Reader): the settings of DS1.
READER_SETTINGS = {"skip": [".git", ".venv", "target"], "mode": "both", "hold_ms": 20.0, "threads": 4,
                   "watch_new_only": True, "follow_mounts": False}
WALK_SHARE = 0.9   # DS2: the last full walk listed at least this share of the names of the tree
PROBE_LIMIT = 30   # DS2: seconds between the probe file and the last batch of change events


def _start_problems(rec, st):
    """The reader of this run started before the first mount suite, and its statistics are its own."""
    out = []
    first_at, began = rec.get("first_mount_suite_at") or 0, st.get("started_at") or 0
    if not rec.get("seen_before_first_mount_suite") or not first_at:
        out.append("the reader was not seen running when the first mount suite "
                   f"({rec.get('first_mount_suite')}) started")
    elif not began or began >= first_at:
        out.append(f"the reader started {began - first_at:.0f} s after the first mount suite "
                   f"({rec.get('first_mount_suite')}) started (its statistics give the start time)")
    if st.get("pid") != rec.get("pid"):
        out.append(f"the statistics name the PID {st.get('pid')}, but the reader of this run has the PID {rec.get('pid')}")
    asked = rec.get("started_at") or 0
    if not asked:
        out.append("the record has no time of the start of the reader (started_at)")
    elif not began or began < asked - 5:
        out.append(f"the statistics say that the reader started {asked - began:.0f} s before this run started it: they "
                   "are not of this reader")
    return out


def _settings_problems(settings, repo):
    """The reader read the repository folder with the settings of DS1 (not a sub-folder, no
    longer skip list)."""
    out = []
    roots = [os.path.normcase(os.path.abspath(r)) for r in settings.get("roots") or []]
    if roots != [os.path.normcase(repo)]:
        out.append(f"the reader read {settings.get('roots')}, not the repository folder {repo}")
    for key, want in READER_SETTINGS.items():
        got = settings.get(key)
        if key == "skip":
            got = sorted(x.lower() for x in got or [])
        if got != want:
            out.append(f"the reader ran with {key} = {got!r}, not {want!r}")
    return out


def count_walk(repo, skip):
    """The names that a full walk of the reader lists in `repo` now: every entry of every folder it
    enters (no link, no folder of the skip list)."""
    n, todo = 0, [repo]
    while todo:
        d = todo.pop()
        try:
            it = list(os.scandir(d))
        except OSError:
            continue
        for e in it:
            n += 1
            try:
                st = e.stat(follow_symlinks=False)
            except OSError:
                continue
            if stat_is_dir(st) and not st.st_file_attributes & FILE_ATTRIBUTE_REPARSE_POINT and e.name.lower() not in skip:
                todo.append(e.path)
    return n


def stat_is_dir(st):
    return bool(st.st_file_attributes & FILE_ATTRIBUTE_DIRECTORY)


def _walk_problems(st, repo):
    """The last full walk listed the whole tree and its holders opened each name it listed."""
    out = []
    listed, opened, failed = st.get("last_walk_listed", 0), st.get("last_walk_opened", 0), st.get("last_walk_failed", 0)
    if st.get("walks", 0) >= 1:
        if opened + failed < listed:
            out.append(f"the reader's last full walk listed {listed} names, but its holders opened only {opened} and "
                       f"failed {failed}: it does not open what it lists")
        elif failed > max(20, listed // 10):
            out.append(f"the reader's last full walk failed to open {failed} of {listed} names")
        tree = count_walk(repo, set(READER_SETTINGS["skip"]))
        if listed < WALK_SHARE * tree:
            out.append(f"the reader's last full walk listed {listed} names, but the tree has {tree} (below "
                       f"{WALK_SHARE:.0%}): it did not read the whole tree")
    return out


def _probe_problems(rec, st):
    """After the last suite, tools\\test.ps1 made a new file below the repository (the probe): the
    reader's change notification reported it and a holder took a new name after it."""
    out = []
    path, at = rec.get("probe_path") or "", rec.get("probe_at") or 0
    if not path or not at:
        return ["the run made no probe file after the last suite (probe_path, probe_at), so the change notification "
                "of the reader was not checked at the end of the run"]
    try:
        with open(rec.get("events") or "", encoding="utf-8", errors="replace") as f:
            seen = any(ln.rstrip("\n").partition("\t")[2].lower() == path.lower() for ln in f)
    except OSError:
        seen = False
    if not seen:
        out.append(f"the reader's change events do not have the probe file {path} that was made after the last suite: "
                   "its change notification did not work at the end of the run")
    last = st.get("last_event_at") or 0
    if last < at or last - at > PROBE_LIMIT:
        out.append(f"the reader's last batch of change events is not from the probe after the last suite "
                   f"(last batch {last - at:+.0f} s from the probe)")
    if (st.get("watch_taken_at") or 0) < at:
        out.append("no holder of the reader took a new name of a change event after the probe file was made: it "
                   "stopped opening new names during the run")
    return out


def ds2_the_reader_ran_through_the_whole_run(ds1_status, ds3_status):
    """DS2: the whole run of all suites passed while a reader (disturb.py, the settings of DS1)
    read the repository tree: the reader started before the first mount suite (its own
    statistics say so), read the repository folder with the settings of DS1, still ran after the
    last one, finished at least one full walk and opened each name it listed, listed nearly the
    whole tree, opened names, saw changes, still wrote its statistics, still walked and still
    opened names near the end of the run, reported and opened the probe file made after the last
    suite, and every other check of the run passed.

    @relation(ISSUE-29, scope=function)
    """
    rec = _record()
    if not rec.get("reader"):
        raise Skip(rec.get("why_off") or "no reader in this run")
    st = _reader_stats(rec)
    problems = []
    if not rec.get("started"):
        problems.append(f"the reader did not start ({rec.get('start_error') or 'no reason given'})")
    else:
        problems += _start_problems(rec, st)
        problems += _settings_problems(st.get("settings") or {}, os.path.abspath(VARGS.repo))
    if rec.get("started") and not rec.get("alive_after_last_suite"):
        problems.append(f"the reader (PID {rec.get('pid')}) did not run any more after the last suite "
                        f"({rec.get('last_suite')}): it died or was ended during the run ({rec.get('ended') or ''})")
    if st.get("walks", 0) < 1:
        problems.append(f"the reader finished no full walk of the repository (walks {st.get('walks', 0)})")
    # Did it really read the repository the whole time? Its own statistics say so, independent of
    # the check of test.ps1 above (a reader whose threads stopped, or that reads a wrong folder,
    # still looks alive from outside).
    opened, failed = st.get("folders", 0) + st.get("files", 0), st.get("failed_opens", 0)
    if opened < 1:
        problems.append("the reader opened no folder and no file")
    elif failed > max(20, opened // 10):
        problems.append(f"the reader failed to open {failed} names but opened only {opened}")
    if st.get("change_events", 0) < 1:
        problems.append("the reader's change notification saw no change (every suite writes its result below the "
                        "repository)")
    if st.get("dead_threads"):
        problems.append(f"threads of the reader had ended: {', '.join(st['dead_threads'])}")
    stopped = rec.get("stopped_at") or 0
    if rec.get("started") and not stopped:
        problems.append("the record has no time of the look at the reader after the last suite (stopped_at): the time "
                        "rules cannot be checked")
    if rec.get("started"):
        problems += _walk_problems(st, os.path.abspath(VARGS.repo))
        problems += _probe_problems(rec, st)
    if rec.get("started") and stopped:
        upd = st.get("updated_at") or 0
        if stopped - upd > 15:
            problems.append(f"the reader's last statistics were written {stopped - upd:.0f} s before the end of the last "
                            "suite (it writes them every second): it stopped working during the run")
        walks, last, began = st.get("walks", 0), st.get("last_walk_at") or 0, st.get("started_at") or 0
        if walks >= 1 and last and began:
            limit = max(90.0, 3 * (last - began) / walks)
            if stopped - last > limit:
                problems.append(f"the reader's last full walk ended {stopped - last:.0f} s before the end of the last "
                                f"suite (limit {limit:.0f} s): its walk stopped during the run")
        # The holders open what the walk lists, all the time: a reader whose holders stopped
        # while its walk and its statistics go on still looks busy above.
        for key, what in (("walk_folder_at", "folder"), ("walk_file_at", "file")):
            at = st.get(key) or 0
            if not at:
                problems.append(f"the reader's walk opened no {what} (no time of its last {what} open)")
            elif stopped - at > OPEN_LIMIT:
                problems.append(f"the reader's walk opened its last {what} {stopped - at:.0f} s before the end of the last "
                                f"suite (limit {OPEN_LIMIT} s): it stopped opening during the run")
        queued, taken = st.get("watch_queued_at") or 0, st.get("watch_taken_at") or 0
        if queued - taken > OPEN_LIMIT:
            problems.append(f"the reader queued a new name of a change event {queued - taken:.0f} s after its holders took "
                            f"the last one (limit {OPEN_LIMIT} s): it stopped opening new names during the run")
    others = []
    suites = rec.get("suites") or []
    if rec.get("started") and (len(suites) < 2 or rec.get("first_mount_suite") not in suites or "disturb" not in suites):
        problems.append(f"the record lists the suites {suites}: a run of all suites has the first mount suite "
                        f"({rec.get('first_mount_suite')}), the other suites and disturb")
    for suite in suites:
        if suite == "disturb":
            continue
        path = os.path.join(VARGS.results, f"{suite}.json")
        try:
            with open(path, encoding="utf-8") as f:
                doc = json.load(f)
        except (OSError, ValueError):
            problems.append(f"suite {suite} has no result file")
            continue
        if doc.get("created", "") < rec.get("run_started", ""):
            problems.append(f"the result of suite {suite} is older than this run")
        elif doc.get("unexpected_failures"):
            problems.append(f"suite {suite} failed: {', '.join(doc['unexpected_failures'][:5])}")
        else:
            others.append(suite)
    if ds1_status != "PASS":
        problems.append(f"DS1 did not pass ({ds1_status})")
    if ds3_status != "PASS":
        problems.append(f"DS3 did not pass ({ds3_status})")
    stat_text = (f"reader PID {rec.get('pid')}: {st.get('seconds', 0)} s, {st.get('walks', 0)} walks, "
                 f"{st.get('folders', 0)} folders and {st.get('files', 0)} files opened, {st.get('failed_opens', 0)} failed opens, "
                 f"{st.get('change_events', 0)} change events, {st.get('new_names', 0)} new names, "
                 f"{st.get('overflows', 0)} overflows")
    stat_text += (f"; last full walk: {st.get('last_walk_listed', 0)} names listed, {st.get('last_walk_opened', 0)} opened, "
                  f"{st.get('last_walk_failed', 0)} failed")
    assert not problems, "; ".join(problems) + f"; {stat_text}"
    return (f"the reader ran from before the first mount suite ({rec.get('first_mount_suite')}) to after the last one "
            f"({rec.get('last_suite')}) on the repository with the settings of DS1, and saw and opened the probe file "
            f"after the last suite; {len(others)} other suites, DS1 and DS3 passed; {stat_text}")


def run_check(cid, title, fn, *a):
    t0 = time.perf_counter()
    try:
        status, detail = "PASS", fn(*a)
    except Skip as e:
        status, detail = "SKIP", str(e)
    except Exception as e:  # noqa: BLE001
        status, detail = "FAIL", f"{type(e).__name__}: {e}"
    print(f"{status:5} {cid} {title}: {detail}", flush=True)
    return {"id": cid, "title": title, "status": status, "detail": detail,
            "seconds": round(time.perf_counter() - t0, 3), "function": fn.__name__}


DS1 = ("DS1", "merged-folder renames while a program reads the repository")
DS2 = ("DS2", "the whole run passed while a reader read the repository")
DS3 = ("DS3", "nothing of a test union in the repository after the run")


def write_json(path, results):
    if path:
        with open(path, "w", encoding="utf-8") as f:
            json.dump({"checks": results}, f, ensure_ascii=False, indent=1)


def ds1_main(argv):
    global ARGS
    ap = argparse.ArgumentParser()
    ap.add_argument("--exe", required=True)
    ap.add_argument("--drive", default="T:")
    ap.add_argument("--work", required=True)
    ap.add_argument("--repo", required=True)
    ap.add_argument("--renames", type=int, default=40)
    ap.add_argument("--wait-before-mount", type=float, default=1.0)
    ap.add_argument("--json", default=None)
    ARGS = ap.parse_args(argv)
    if not ARGS.work.strip() or not ARGS.repo.strip():
        sys.exit("disturb_checks.py: --work and --repo must not be empty")
    results = [run_check(*DS1, ds1_merged_folder_renames_while_the_repository_is_read)]
    write_json(ARGS.json, results)
    return 1 if any(r["status"] != "PASS" for r in results) else 0


def verdict_main(argv):
    global VARGS
    ap = argparse.ArgumentParser(prog="disturb_checks.py verdict")
    ap.add_argument("--record", required=True)
    ap.add_argument("--repo", required=True)
    ap.add_argument("--results", required=True)
    ap.add_argument("--ds1", required=True)
    ap.add_argument("--json", required=True)
    VARGS = ap.parse_args(argv)
    try:
        with open(VARGS.ds1, encoding="utf-8") as f:
            ds1 = [c for c in json.load(f)["checks"] if c.get("id") == "DS1"]
    except (OSError, ValueError, KeyError):
        ds1 = []
    if not ds1:
        ds1 = [{"id": DS1[0], "title": DS1[1], "status": "ERROR", "detail": "DS1 wrote no result",
                "seconds": 0, "function": ds1_merged_folder_renames_while_the_repository_is_read.__name__}]
    ds3 = run_check(*DS3, ds3_nothing_of_a_test_union_in_the_repository)
    ds2 = run_check(*DS2, ds2_the_reader_ran_through_the_whole_run, ds1[0]["status"], ds3["status"])
    results = ds1 + [ds2, ds3]
    write_json(VARGS.json, results)
    return 1 if any(r["status"] not in ("PASS", "SKIP") for r in results) else 0


def scan_main(argv):
    ap = argparse.ArgumentParser(prog="disturb_checks.py scan")
    ap.add_argument("--repo", required=True)
    ap.add_argument("--events", default=None)
    a = ap.parse_args(argv)
    found, looked = ds3_findings(os.path.abspath(a.repo), a.events)
    for rel, why, src in found:
        print(f"FOUND {rel} ({why}, seen by the {src})")
    print(f"{len(found)} findings; {looked}")
    return 1 if found else 0


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "verdict":
        sys.exit(verdict_main(sys.argv[2:]))
    if len(sys.argv) > 1 and sys.argv[1] == "scan":
        sys.exit(scan_main(sys.argv[2:]))
    sys.exit(ds1_main(sys.argv[1:]))
