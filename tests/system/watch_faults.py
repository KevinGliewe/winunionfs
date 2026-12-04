r"""Watcher fault checks WF1-WF6: the branch watchers survive errors and panics (ISSUE-05, ISSUE-10).

    python -I watch_faults.py --exe <winunionfs.exe> --drive T: --work <dir> [--json <out.json>] [--only WF1,WF3]

Each check builds fresh branches in <work>\<ID>-<n> (upper, lowerA with sub\, lowerB with
live_mod.txt and live_del.txt), starts winunionfs.exe itself (mountctl.py) with the test option
--test-fault, and checks two things:

- The log shows the failure and the new start of the watch, for each branch that had the fault.
- Changes made directly in the branches show up in the merged view afterwards. The live checks
  are the same idea as the battery checks L1 to L5: a new file in lowerB, a changed file in
  lowerB, a deleted file in lowerB, a new file in upper, a new file in lowerA\sub that is also
  listed.

The checks:
  WF1  fault watch.read: the first ReadDirectoryChangesW request of each branch fails, and the
       changes it returned are lost. The mount uses a 30 s lookup cache (--dir-info-timeout), so
       the lost changes show at once only because the watcher drops the cached data.
  WF2  fault watch.start: the first start of the watch of each branch fails.
  WF3  fault watch.panic: the watcher thread of each branch panics once. The log has the panic
       (the thread, the place and the message) and the process keeps running.
  WF4  the lowerB folder is deleted from outside and created again with other content.
  WF5  fault watch.start#1+: the watch never starts. The waits between tries grow (no spin),
       and a stop while the watcher waits is quick.
  WF6  --no-watch with a fault option: no watcher runs, the fault does nothing, and direct
       changes show after the cache timeouts (1 s; the limit is 2.5 s).

Exit code 1 when a check failed. --json writes {"checks": [{"id", "title", "status", "detail",
"seconds", "function"}]} like the other suites. Standard library only.
"""
import argparse
import json
import os
import re
import shutil
import sys
import time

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

LIVE_TIMEOUT = 10.0
BRANCHES = {0: "upper", 1: "lowerA", 2: "lowerB"}
LINE = re.compile(r"watch: branch (\d+) \(.*?\): (.*)$")


class Lab:
    """Fresh branches for one check: <work>\\<ID>-<n>\\{upper,lowerA,lowerB,logs}."""

    n = 0

    def __init__(self, cid, extra):
        Lab.n += 1
        self.dir = os.path.join(WORK, f"{cid}-{Lab.n}")
        if os.path.exists(self.dir):
            shutil.rmtree(self.dir)
        self.br = {name: os.path.join(self.dir, name) for name in BRANCHES.values()}
        for p in self.br.values():
            os.makedirs(p)
        self.put("lowerA", "sub\\a_old.txt", b"lowerA sub\n")
        self.put("lowerB", "live_mod.txt", b"old content of live_mod\n")
        self.put("lowerB", "live_del.txt", b"delete me\n")
        self.put("lowerB", "b_old.txt", b"old lowerB file\n")
        self.mount = Mount(ARGS.exe, ARGS.drive, self.br["upper"], [self.br["lowerA"], self.br["lowerB"]],
                           os.path.join(self.dir, "logs"), extra=extra, name=cid)

    def b(self, branch, rel):
        return os.path.join(self.br[branch], rel)

    def u(self, rel=""):
        return os.path.join(self.mount.root, rel)

    def put(self, branch, rel, data):
        p = self.b(branch, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "wb") as f:
            f.write(data)


def eventually(fn, timeout=LIVE_TIMEOUT, interval=0.05):
    """Calls fn() -> (ok, seen) until ok or timeout; an OSError counts as not ok."""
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


def content_is(path, data):
    with open(path, "rb") as f:
        got = f.read()
    return got == data, got[:60]


def watch_lines(lab):
    """[(branch, text)] of the watcher's log lines."""
    out = []
    for line in lab.mount.log_text().splitlines():
        m = LINE.search(line)
        if m:
            out.append((int(m.group(1)), m.group(2)))
    return out


def wait_log(lab, what, pred, timeout=15.0):
    ok, _, el = eventually(lambda: (pred(watch_lines(lab)), None), timeout)
    if not ok:
        tail = "\n".join(lab.mount.log_text().splitlines()[-15:])
        raise AssertionError(f"the log does not show {what} within {timeout:.0f} s; log tail:\n{tail}")
    return el


def failed_and_restarted(lab, branches, failure_text):
    """Waits until the log shows, for each branch, a failure that contains `failure_text` and a
    later new start of the watch."""
    def ok(lines):
        for b in branches:
            fails = [i for i, (bb, t) in enumerate(lines) if bb == b and failure_text in t and "cached data dropped" in t]
            starts = [i for i, (bb, t) in enumerate(lines) if bb == b and "the watch runs again" in t]
            if not fails or not starts or starts[-1] < fails[0]:
                return False
        return True
    return wait_log(lab, f"'{failure_text}' and a new start for branches {sorted(branches)}", ok)


def live_checks(lab, tag, limit=LIVE_TIMEOUT):
    """L1-L5 in short: each direct change in a branch must show in the merged view within
    `limit` seconds."""
    notes = []

    def need(what, fn):
        ok, seen, el = eventually(fn, limit)
        if not ok:
            raise AssertionError(f"{tag}: {what}: not seen after {limit:.1f} s (saw {seen})")
        notes.append(f"{what} {el:.2f}s")

    data = f"new file in lowerB ({tag})\n".encode()
    lab.put("lowerB", f"{tag}_b.txt", data)
    need("L1 new lowerB file", lambda: content_is(lab.u(f"{tag}_b.txt"), data))

    content_is(lab.u("live_mod.txt"), b"")  # read it once, so it may be cached
    data = f"changed in lowerB ({tag})\n".encode()
    lab.put("lowerB", "live_mod.txt", data)
    need("L2 changed lowerB file", lambda: content_is(lab.u("live_mod.txt"), data))

    if os.path.exists(lab.b("lowerB", "live_del.txt")):
        os.remove(lab.b("lowerB", "live_del.txt"))
        need("L3 deleted lowerB file", lambda: (not os.path.lexists(lab.u("live_del.txt")), "still there"))

    data = f"new file in upper ({tag})\n".encode()
    lab.put("upper", f"{tag}_u.txt", data)
    need("L4 new upper file", lambda: content_is(lab.u(f"{tag}_u.txt"), data))

    os.listdir(lab.u("sub"))  # list it first, so a cached listing exists
    data = f"new file in lowerA\\sub ({tag})\n".encode()
    lab.put("lowerA", f"sub\\{tag}_a.txt", data)
    need("L5 new lowerA\\sub file", lambda: content_is(lab.u(f"sub\\{tag}_a.txt"), data))
    need("L5 listed", lambda: (f"{tag}_a.txt" in os.listdir(lab.u("sub")), "not listed"))
    return ", ".join(notes)


def lost_changes(lab, failure_text):
    """One direct change in each branch. With the faults watch.read and watch.panic it is the
    change whose notification the fault drops. Before it, the root and sub\\ are listed through
    the union, so the union has cached listings that say the new names do not exist. Returns
    after the log shows the failure and the new start of all three watches, and checks that
    the three new files are visible."""
    os.listdir(lab.u())
    os.listdir(lab.u("sub"))
    files = {"upper": "lost_u.txt", "lowerA": "sub\\lost_a.txt", "lowerB": "lost_b.txt"}
    for br, rel in files.items():
        lab.put(br, rel, f"lost change in {br}\n".encode())
    el = failed_and_restarted(lab, BRANCHES.keys(), failure_text)
    t0 = time.perf_counter()
    for br, rel in files.items():
        data = f"lost change in {br}\n".encode()
        ok, seen, _ = eventually(lambda: content_is(lab.u(rel), data), 5.0)
        if not ok:
            raise AssertionError(f"{rel}: the change made in {br} while the watch failed is not visible after 5 s (saw {seen})")
    return f"log showed the failures and new starts after {el:.2f}s; the 3 lost changes visible after {time.perf_counter() - t0:.2f}s"


def run_with(cid, extra, body):
    lab = Lab(cid, extra)
    lab.mount.start()
    try:
        out = body(lab)
        assert lab.mount.running(), f"the file system process ended (exit code {lab.mount.proc.returncode})"
    finally:
        lab.mount.stop()
    return out


# ---------------------------------------------------------------------------------------- checks

def wf1_read_error():
    """WF1: a failed ReadDirectoryChangesW request (fault watch.read, once per branch): the log
    shows the failure and the new start, the changes of the failed request are visible because
    the cached data was dropped, and later direct changes show up (L1-L5).

    @relation(ISSUE-05, scope=function)
    """
    def body(lab):
        a = lost_changes(lab, "ReadDirectoryChangesW failed with error 64")
        return a + "; " + live_checks(lab, "wf1")
    return run_with("WF1", ["--test-fault", "watch.read", "--dir-info-timeout", "30000"], body)


def wf2_start_error():
    """WF2: the watch of each branch cannot start at first (fault watch.start): the log shows it
    and the new start, and direct changes show up (L1-L5).

    @relation(ISSUE-05, scope=function)
    """
    def body(lab):
        el = failed_and_restarted(lab, BRANCHES.keys(), "cannot start the watch")
        return f"log showed the failures and new starts after {el:.2f}s; " + live_checks(lab, "wf2")
    return run_with("WF2", ["--test-fault", "watch.start"], body)


def wf3_panic():
    """WF3: the watcher thread of each branch panics once (fault watch.panic): the panic is
    caught and logged with the thread and the place, the watch starts again, the process keeps
    running, and direct changes show up (L1-L5).

    @relation(ISSUE-10, scope=function)
    """
    def body(lab):
        a = lost_changes(lab, "the watcher thread panicked: test fault watch.panic")
        log = lab.mount.log_text()
        for b in BRANCHES:
            assert re.search(rf"panic in thread watch-{b} at .*watch\.rs:\d+: test fault watch\.panic on branch {b}", log), \
                f"the panic hook did not log the panic of branch {b}"
        return a + "; " + live_checks(lab, "wf3")
    return run_with("WF3", ["--test-fault", "watch.panic", "--dir-info-timeout", "30000"], body)


def wf4_branch_folder_deleted_and_created_again():
    """WF4: the lowerB folder is deleted from outside and created again with other content. The
    watch of lowerB fails, starts again when the folder is back, the merged view shows the new
    content and not the old one, and direct changes show up (L1-L5).

    @relation(ISSUE-05, scope=function)
    """
    def body(lab):
        assert os.path.exists(lab.u("b_old.txt"))
        shutil.rmtree(lab.br["lowerB"])
        wait_log(lab, "a failure of the watch of lowerB",
                 lambda lines: any(b == 2 and "cached data dropped" in t for b, t in lines))
        ok, seen, _ = eventually(lambda: (os.makedirs(lab.br["lowerB"]) or True, None))
        assert ok, f"cannot create the lowerB folder again ({seen})"
        lab.put("lowerB", "b_new.txt", b"new lowerB file\n")
        lab.put("lowerB", "live_mod.txt", b"live_mod again\n")
        wait_log(lab, "a new start of the watch of lowerB",
                 lambda lines: any(b == 2 and "the watch runs again" in t for b, t in lines))
        ok, seen, el = eventually(lambda: content_is(lab.u("b_new.txt"), b"new lowerB file\n"))
        assert ok, f"b_new.txt not visible ({seen})"
        ok, seen, _ = eventually(lambda: (not os.path.lexists(lab.u("b_old.txt")), "still there"))
        assert ok, "b_old.txt of the deleted folder is still visible"
        fails = [t for b, t in watch_lines(lab) if b == 2 and "cached data dropped" in t]
        return f"{len(fails)} failure(s) logged for lowerB ({fails[0]}); new content visible after {el:.2f}s; " + \
            live_checks(lab, "wf4")
    return run_with("WF4", [], body)


def wf5_no_spin_and_quick_stop():
    """WF5: the watch never starts (fault watch.start#1+). The waits between tries grow from
    100 ms, so the watcher does not spin; a stop while the watchers wait ends the process fast.

    @relation(ISSUE-05, scope=function)
    """
    lab = Lab("WF5", ["--test-fault", "watch.start#1+"])
    lab.mount.start()
    try:
        wait_log(lab, "a wait of 3200 ms", lambda lines: any("next try in 3200 ms" in t for _, t in lines))
        content_is(lab.u("b_old.txt"), b"")  # the union still works without a watch
        t0 = time.perf_counter()
        lab.mount.stop()
        took = time.perf_counter() - t0
    finally:
        if lab.mount.running():
            lab.mount.kill()
    code = lab.mount.proc.returncode
    assert code == 0, f"the stop did not end the process cleanly (exit code {code})"
    assert took < 5.0, f"the stop took {took:.1f} s"
    waits = {}
    for b, t in watch_lines(lab):
        m = re.search(r"next try in (\d+) ms", t)
        if m:
            waits.setdefault(b, []).append(int(m.group(1)))
    for b in BRANCHES:
        w = waits.get(b, [])
        assert w[:6] == [100, 200, 400, 800, 1600, 3200], f"branch {b}: waits {w}"
        assert len(w) <= 8, f"branch {b}: {len(w)} tries in a few seconds"
    assert "the watch runs again" not in lab.mount.log_text()
    return f"waits per branch {waits[0]}; the stop took {took:.2f}s (with the unmount)"


def wf6_no_watch():
    """WF6: with --no-watch no watcher runs, so the fault option does nothing, and direct changes
    show after the cache timeouts: L1-L5, each with a limit of 2.5 s (the timeouts are 1 s; the
    rest is room for the polling and a busy machine).

    @relation(ISSUE-05, REQ-LIVE-04, scope=function)
    """
    def body(lab):
        log = lab.mount.log_text()
        assert "watch=0" in log, "READY does not say watch=0"
        notes = live_checks(lab, "wf6", limit=2.5)
        log = lab.mount.log_text()
        assert "watch: branch" not in log and "fault point" not in log and "panic" not in log, "a watcher ran"
        return notes
    return run_with("WF6", ["--no-watch", "--test-fault", "watch.panic"], body)


CHECKS = [
    ("WF1", "a failed watch request: logged, cache dropped, watch back, L1-L5 pass", wf1_read_error),
    ("WF2", "a watch that cannot start: logged, tried again, L1-L5 pass", wf2_start_error),
    ("WF3", "a panic in a watcher thread: caught, logged, watch back, L1-L5 pass", wf3_panic),
    ("WF4", "a branch folder deleted and created again: watch back, new content, L1-L5 pass", wf4_branch_folder_deleted_and_created_again),
    ("WF5", "a watch that never starts: growing waits, quick stop", wf5_no_spin_and_quick_stop),
    ("WF6", "--no-watch: no watcher, the fault does nothing, L1-L5 pass after the timeouts", wf6_no_watch),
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
        print(f"{cid:4} {status} ({secs:.1f} s) {title}: {detail}", flush=True)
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
