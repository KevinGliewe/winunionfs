r"""Check DS1: merged folders can be renamed through the union while a program reads the
repository tree (OPEN-29).

    python -I disturb_checks.py --exe <winunionfs.exe> --drive T: --work <dir> --repo <repository>
                                [--renames 40] [--json <out.json>]

The check starts disturb.py on the repository folder (a stand-in for an editor's file watcher,
an indexer or the docs server: it walks the tree and opens each new or changed name for 20 ms,
sharing read, write and delete). Then it makes fresh branches in <work> (tools\test.ps1 puts
<work> in the test place, outside the repository), mounts them itself (mountctl.py) and renames
--renames merged folders through the union, one after the other. Each folder is in the lower
branch with a nested tree and in the upper branch with one file, so each rename first copies the
lower files up and then moves the upper folder: the step that another program's handle blocks.

DS1 passes when no rename was refused, every renamed tree is complete under its new name, and
the disturber ran the whole time and opened folders and files. When <work> is inside the
repository (only with tools\test.ps1 -AllowTestRootInRepo, to show that the check has teeth),
the disturber sees the new files and the renames are refused now and then.

Exit code 1 when the check failed. --json writes {"checks": [{"id", "title", "status", "detail",
"seconds", "function"}]} like the other suites.

The script puts itself in a Windows job object (kill on close) before it starts any child, so
the disturber and the union process are in that job from their start; the job ends them when this
script ends, also when it is killed at any moment; the disturber is stopped first in the cleanup, so a mount
that fails (drive in use) cannot leave it running. --wait-before-mount (default 1 s) is the time
the disturber gets before the mount; the self-test (tools\selftest.ps1) makes it long and kills
this script in that time.

<work> must be a new folder, an empty one, or one that this script made (marker file
.ds1-work); anything else is refused, not removed.
"""
import argparse
import ctypes
import json
import os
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

ap = argparse.ArgumentParser()
ap.add_argument("--exe", required=True)
ap.add_argument("--drive", default="T:")
ap.add_argument("--work", required=True)
ap.add_argument("--repo", required=True)
ap.add_argument("--renames", type=int, default=40)
ap.add_argument("--wait-before-mount", type=float, default=1.0)
ap.add_argument("--json", default=None)
ARGS = ap.parse_args()
if not ARGS.work.strip() or not ARGS.repo.strip():
    sys.exit("disturb_checks.py: --work and --repo must not be empty")
WORK = os.path.abspath(ARGS.work)
REPO = os.path.abspath(ARGS.repo)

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
    union that was assigned only after its mount answered stayed mounted, OPEN-29 re-check F1)."""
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


def ds1_merged_folder_renames_while_the_repository_is_read():
    """DS1: merged-folder renames through a union whose branches are in the test place succeed
    while a program walks the repository tree and opens each new file in it.

    @relation(OPEN-29, scope=function)
    """
    fresh_work(WORK)
    upper, lower = os.path.join(WORK, "upper"), os.path.join(WORK, "lower")
    n = ARGS.renames
    for i in range(n):
        for rel, data in FILES.items():
            put(os.path.join(lower, f"m{i:02d}", rel), data + str(i))
        put(os.path.join(upper, f"m{i:02d}", "u.txt"), f"U{i}")
    expect = {f"m{i:02d}": {**{rel: data + str(i) for rel, data in FILES.items()}, "u.txt": f"U{i}"} for i in range(n)}

    stats = os.path.join(WORK, "disturb-stats.json")
    job = kill_on_close_job()   # kept open until this process ends
    join_job(job)               # before any child starts
    disturber = subprocess.Popen(
        [sys.executable, "-I", "-X", "utf8", os.path.join(HERE, "disturb.py"), REPO, "--mode", "both", "--hold-ms", "20",
         "--threads", "4", "--skip", ".git,.venv,target", "--seconds", "300", "--stats", stats],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, creationflags=CREATE_NO_WINDOW)
    mount = Mount(ARGS.exe, ARGS.drive, upper, [lower], os.path.join(WORK, "logs"), name="DS1")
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
    where = "inside" if inside(WORK, REPO) else "outside"
    summary = (f"{n - len(refused) - len(other)} of {n} renames done in {secs:.1f} s; branches {where} the repository; "
               f"disturber: {st.get('folders', 0)} folders and {st.get('files', 0)} files opened, "
               f"{st.get('change_events', 0)} change events")
    assert not refused, f"{len(refused)} of {n} renames refused with error 5 ({', '.join(refused[:5])}); {FOLDER_RENAME_REFUSED}; {summary}"
    assert not other, f"renames failed: {', '.join(other[:5])}; {summary}"
    assert not wrong, f"wrong tree after the rename: {', '.join(wrong[:5])}; {summary}"
    assert alive and opened > 0, f"the disturber did not run the whole time (alive {alive}, {opened} opens); {summary}"
    return summary


CHECKS = [("DS1", "merged-folder renames while a program reads the repository", ds1_merged_folder_renames_while_the_repository_is_read)]

results = []
for cid, title, fn in CHECKS:
    t0 = time.perf_counter()
    try:
        status, detail = "PASS", fn()
    except Exception as e:  # noqa: BLE001
        status, detail = "FAIL", f"{type(e).__name__}: {e}"
    results.append({"id": cid, "title": title, "status": status, "detail": detail,
                    "seconds": round(time.perf_counter() - t0, 3), "function": fn.__name__})
    print(f"{status:5} {cid} {title}: {detail}", flush=True)
if ARGS.json:
    with open(ARGS.json, "w", encoding="utf-8") as f:
        json.dump({"checks": results}, f, ensure_ascii=False, indent=1)
sys.exit(1 if any(r["status"] != "PASS" for r in results) else 0)
