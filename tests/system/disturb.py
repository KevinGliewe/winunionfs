r"""disturb.py - a stand-in for the programs that read a folder tree while tests run: the file
watcher of an editor, an indexer, a docs server, a virus scanner (ISSUE-29). It only opens, reads
and closes; it changes nothing.

    python -I disturb.py ROOT [ROOT ...] [--mode both] [--hold-ms 20] [--threads 4] [--seconds S]
                         [--skip .git,.venv,target] [--follow-mounts] [--stats FILE]
                         [--events FILE] [--parent-pid PID] [--watch-new-only]

Two kinds of work, chosen with --mode (walk, watch or both; default both):

walk    One walker thread lists the trees in a loop (it keeps the handle of each folder open
        while it lists it, like FindFirstFile does), and --threads holder threads open each
        folder and each file it finds. When a walk is done the next one starts. This is what an
        indexer or a scanner does.
watch   A recursive change notification (ReadDirectoryChangesW) on each root. Each new or changed
        name is opened at once by one of --threads more holder threads, the newest name first
        (a backlog is dropped). This is what an editor does when its file watcher reports a
        change (it reads the new file, or lists the new folder).

Each open is polite: it shares reading, writing and deleting with other programs
(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE), like a real program. A folder is opened
for listing, a file for reading (the first 4 KB are read). Each handle is kept for --hold-ms
milliseconds and then closed.

--skip      folder names that the walk does not enter (compared without case), with commas; a
            change event below such a folder is written to --events but its name is not opened
--watch-new-only
            a change event opens its name only when no walk has listed that name before (a new
            file or folder). Without it every new or changed name is opened. tools\test.ps1 uses
            it for the reader of a whole run, so that the reader does not block a save of a file
            that is already there (an editor that writes a temp file and renames it over the old
            file fails while another program holds the old file); new names, such as the files
            of a test union, are still opened at once.
--follow-mounts
            the walk also enters folders that are reparse points (junctions, the folder mount
            points of WinFsp). Without it they are opened but not entered, like most file
            watchers do.
--seconds   stop after this time (default: run until the process is ended)
--stats     a JSON file that is rewritten every second: opened folders and files, failed
            opens, finished walks, change events, lost event batches (overflows), new names, and
            the times (seconds since 1970) of the start, of this write and of the end of the last
            finished walk. A walk counts only when every root could be listed. It also has the
            times of the last folder and the last file that the walk's holders opened, of the last
            change-event name that was queued for opening, and of the last one that a holder took
            from that queue: a reader whose holders stopped while its walk goes on shows old times
            there. It also has the time of the last batch of change events, the settings of the
            reader (roots, skip list, mode, hold time, threads, --watch-new-only), and the counts
            of the last finished walk: names listed, opened and failed (a finished walk waits up to
            30 s until its holders took every name it listed). The last state is also printed at
            the end.

The reader ends itself with exit code 3 when one of its threads has ended (an error in the walk or
in the change notification): a reader that no longer reads must not look alive. The stats file
then names the threads (dead_threads).
--events    a text file: one line for each new name that the change notification reports (a
            name that was added, or the new name of a rename), written at once: the attributes
            of the name at that moment in hex (or "gone"), a TAB, the full path. A change of an
            existing file writes no line. A new folder is looked at again after 0.3 s and 2 s,
            and gets a second line when it has become a link by then (WinFsp makes the folder
            of a folder mount point first). tools\test.ps1 reads it for check DS3.
--parent-pid
            stop when the process with this PID has ended (so that the reader cannot outlive
            the test run that started it, also without a job object)

Standard library only.
"""
import argparse
import collections
import ctypes
import json
import os
import queue
import stat
import sys
import threading
import time
from ctypes import wintypes

GENERIC_READ = 0x80000000
FILE_LIST_DIRECTORY = 0x0001
FILE_READ_ATTRIBUTES = 0x0080
SYNCHRONIZE = 0x00100000
SHARE_ALL = 7
OPEN_EXISTING = 3
FILE_FLAG_BACKUP_SEMANTICS = 0x02000000
FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000
INVALID = wintypes.HANDLE(-1).value
# FILE_NOTIFY_CHANGE_FILE_NAME | DIR_NAME | SIZE | LAST_WRITE | CREATION
NOTIFY_FILTER = 0x1 | 0x2 | 0x8 | 0x10 | 0x40

k32 = ctypes.WinDLL("kernel32", use_last_error=True)
k32.CreateFileW.restype = wintypes.HANDLE
k32.CreateFileW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD,
                            wintypes.DWORD, wintypes.HANDLE]
k32.ReadFile.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD, ctypes.POINTER(wintypes.DWORD), ctypes.c_void_p]
k32.CloseHandle.argtypes = [wintypes.HANDLE]
k32.ReadDirectoryChangesW.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD, wintypes.BOOL, wintypes.DWORD,
                                      ctypes.POINTER(wintypes.DWORD), ctypes.c_void_p, ctypes.c_void_p]
k32.GetFileAttributesW.argtypes = [wintypes.LPCWSTR]
k32.GetFileAttributesW.restype = wintypes.DWORD
k32.OpenProcess.restype = wintypes.HANDLE
k32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
k32.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
k32.WaitForSingleObject.restype = wintypes.DWORD


class Stats:
    def __init__(self):
        self.lock = threading.Lock()
        self.folders = 0
        self.files = 0
        self.failed = 0
        self.walks = 0
        self.events = 0
        self.overflows = 0
        self.new_names = 0
        self.started = time.time()
        self.last_walk_at = 0.0
        # The times of the last folder and the last file that a holder of the walk opened, and of
        # the last change-event name that was queued for opening and that a holder of the watch
        # took (opened, failed, or found gone). A reader whose holders stopped while its walk and
        # its statistics go on shows old times here.
        self.walk_folder_at = 0.0
        self.walk_file_at = 0.0
        self.watch_queued_at = 0.0
        self.watch_taken_at = 0.0
        self.last_event_at = 0.0   # the last batch of change events
        self.dead_threads = []
        # The settings of this reader (roots, skip list, mode, ...), so that a check can see what it
        # read and how.
        self.settings = {}
        # The names that the holders took of each walk: {walk number: [opened, failed]}; and the
        # counts of the last finished walk: names listed, opened and failed. When the walk is done,
        # the walker waits until the holders took every name it listed, so the counts are complete.
        self.handled = {}
        self.last_walk_listed = 0
        self.last_walk_opened = 0
        self.last_walk_failed = 0

    def add(self, **kw):
        with self.lock:
            for k, v in kw.items():
                setattr(self, k, getattr(self, k) + v)

    def walk_item(self, walk_no, opened):
        """A holder took a name of walk `walk_no` and opened it (or failed to)."""
        with self.lock:
            c = self.handled.setdefault(walk_no, [0, 0])
            c[0 if opened else 1] += 1

    def walk_taken(self, walk_no):
        with self.lock:
            return sum(self.handled.get(walk_no, (0, 0)))

    def walk_done(self, walk_no, listed):
        with self.lock:
            self.walks += 1
            self.last_walk_at = time.time()
            opened, failed = self.handled.pop(walk_no, [0, 0])
            self.last_walk_listed, self.last_walk_opened, self.last_walk_failed = listed, opened, failed
            for k in [k for k in self.handled if k < walk_no]:
                del self.handled[k]

    def mark(self, name):
        with self.lock:
            setattr(self, name, time.time())

    def doc(self):
        with self.lock:
            now = time.time()
            return {"pid": os.getpid(), "seconds": round(now - self.started, 1), "folders": self.folders,
                    "files": self.files, "failed_opens": self.failed, "walks": self.walks, "change_events": self.events,
                    "overflows": self.overflows, "new_names": self.new_names, "started_at": round(self.started, 3),
                    "updated_at": round(now, 3), "last_walk_at": round(self.last_walk_at, 3),
                    "walk_folder_at": round(self.walk_folder_at, 3), "walk_file_at": round(self.walk_file_at, 3),
                    "watch_queued_at": round(self.watch_queued_at, 3), "watch_taken_at": round(self.watch_taken_at, 3),
                    "last_event_at": round(self.last_event_at, 3), "last_walk_listed": self.last_walk_listed,
                    "last_walk_opened": self.last_walk_opened, "last_walk_failed": self.last_walk_failed,
                    "settings": dict(self.settings), "dead_threads": list(self.dead_threads)}


class Newest:
    """The change events, newest first; at most 512 are kept (older ones are dropped), like a
    watcher that keeps up with the present and skips a backlog."""

    def __init__(self):
        self.items = collections.deque(maxlen=512)
        self.ready = threading.Event()

    def put_nowait(self, item):
        self.items.append(item)
        self.ready.set()

    def get(self, timeout):
        if not self.items:
            self.ready.clear()
            self.ready.wait(timeout)
        return self.items.pop()   # IndexError when it is still empty


def open_handle(path, is_dir, follow):
    access = (FILE_LIST_DIRECTORY if is_dir else GENERIC_READ) | FILE_READ_ATTRIBUTES | SYNCHRONIZE
    flags = FILE_FLAG_BACKUP_SEMANTICS | (0 if follow else FILE_FLAG_OPEN_REPARSE_POINT)
    h = k32.CreateFileW(path, access, SHARE_ALL, None, OPEN_EXISTING, flags, None)
    return None if h in (None, INVALID) else h


def holder(q, stats, hold, follow, stop, kind):
    """kind: "walk" (the names of the walk) or "watch" (the names of change events)."""
    buf = ctypes.create_string_buffer(4096)
    got = wintypes.DWORD()
    while not stop.is_set():
        try:
            path, is_dir, walk_no = q.get(timeout=0.2)
        except (queue.Empty, IndexError):
            continue
        if kind == "watch":
            stats.mark("watch_taken_at")
        if is_dir is None:   # from a change event: find out what it is
            attrs = k32.GetFileAttributesW(path)
            if attrs == 0xFFFFFFFF:
                continue   # gone again
            is_dir = bool(attrs & 0x10)
        h = open_handle(path, is_dir, follow)
        if h is None:
            stats.add(failed=1)
            if kind == "walk":
                stats.walk_item(walk_no, False)
            continue
        try:
            if not is_dir:
                k32.ReadFile(h, buf, 4096, ctypes.byref(got), None)
            time.sleep(hold)
        finally:
            k32.CloseHandle(h)
        stats.add(**({"folders": 1} if is_dir else {"files": 1}))
        if kind == "walk":
            stats.mark("walk_folder_at" if is_dir else "walk_file_at")
            stats.walk_item(walk_no, True)


def put(q, item, stop):
    while not stop.is_set():
        try:
            q.put(item, timeout=0.2)
            return
        except queue.Full:
            continue


def is_reparse(entry):
    try:
        return bool(entry.stat(follow_symlinks=False).st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT)
    except OSError:
        return True


WALK_DRAIN_SECONDS = 30   # how long a finished walk waits for its holders to take its last names


def walker(roots, q, stats, skip, follow, stop, known):
    walk_no = 0
    while not stop.is_set():
        walk_no += 1
        todo = list(roots)
        listed_roots = 0
        listed = 0
        while todo and not stop.is_set():
            d = todo.pop()
            try:
                with os.scandir(d) as it:   # the folder handle stays open while it is listed
                    for e in it:
                        if stop.is_set():
                            break
                        try:
                            is_dir = e.is_dir(follow_symlinks=follow)
                        except OSError:
                            continue
                        known.add(os.path.normcase(e.path))
                        put(q, (e.path, is_dir, walk_no), stop)
                        listed += 1
                        if is_dir and e.name.lower() not in skip and (follow or not is_reparse(e)):
                            todo.append(e.path)
                if d in roots:
                    listed_roots += 1
            except OSError:
                stats.add(failed=1)
        if stop.is_set():
            break
        if listed_roots == len(roots):
            # The holders take the last names of this walk from the queue: wait for them, so that
            # the counts of the walk are complete (a holder that skips names shows here).
            end = time.monotonic() + WALK_DRAIN_SECONDS
            while stats.walk_taken(walk_no) < listed and time.monotonic() < end and not stop.is_set():
                time.sleep(0.05)
            stats.walk_done(walk_no, listed)
        else:
            time.sleep(1.0)   # a root that cannot be listed: no walk is counted, and no busy loop


class EventLog:
    """The --events file: one line per new name, written and flushed at once (a kill of the
    reader keeps every line written before it)."""

    def __init__(self, path):
        self.lock = threading.Lock()
        self.f = open(path, "a", encoding="utf-8") if path else None
        self.later = queue.Queue()
        self.thread = None
        if self.f is not None:
            self.thread = threading.Thread(target=self.look_again, name="look-again", daemon=True)
            self.thread.start()

    def write(self, path, attrs=None):
        if self.f is None:
            return
        if attrs is None:
            attrs = k32.GetFileAttributesW(path)
        text = "gone" if attrs == 0xFFFFFFFF else f"{attrs:x}"
        with self.lock:
            self.f.write(f"{text}\t{path}\n")
            self.f.flush()
        if attrs != 0xFFFFFFFF and attrs & 0x10 and not attrs & 0x400:
            # A new folder can become a link a moment later (WinFsp makes the folder of a folder
            # mount point first): look at it again after 0.3 s and 2 s.
            now = time.monotonic()
            self.later.put((now + 0.3, path, 1))

    def look_again(self):
        while True:
            due, path, n = self.later.get()
            time.sleep(max(0.0, due - time.monotonic()))
            attrs = k32.GetFileAttributesW(path)
            if attrs != 0xFFFFFFFF and attrs & 0x10 and attrs & 0x400:
                with self.lock:
                    self.f.write(f"{attrs:x}\t{path}\n")
                    self.f.flush()
            elif n == 1 and attrs != 0xFFFFFFFF:
                self.later.put((due + 1.7, path, 2))


def watcher(root, q, stats, stop, log, skip, known, new_only):
    h = k32.CreateFileW(root, FILE_LIST_DIRECTORY | SYNCHRONIZE, SHARE_ALL, None, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, None)
    if h in (None, INVALID):
        stats.add(failed=1)
        return
    buf = ctypes.create_string_buffer(64 * 1024)
    got = wintypes.DWORD()
    while not stop.is_set():
        if not k32.ReadDirectoryChangesW(h, buf, len(buf), True, NOTIFY_FILTER, ctypes.byref(got), None, None):
            time.sleep(0.1)
            continue
        stats.mark("last_event_at")
        if not got.value:   # the system lost events (its buffer was full)
            stats.add(overflows=1)
            continue
        off = 0
        raw = buf.raw[:got.value]
        while off < len(raw):
            nxt, action, nlen = int.from_bytes(raw[off:off + 4], "little"), int.from_bytes(raw[off + 4:off + 8], "little"), \
                int.from_bytes(raw[off + 8:off + 12], "little")
            name = raw[off + 12:off + 12 + nlen].decode("utf-16-le", "replace")
            stats.add(events=1)
            path = os.path.join(root, name)
            if action in (1, 5):   # added, renamed (new name)
                stats.add(new_names=1)
                log.write(path)
            if action in (1, 3, 5):   # added, modified, renamed (new name)
                below_skip = any(part.lower() in skip for part in name.split("\\")[:-1])
                if not below_skip and not (new_only and os.path.normcase(path) in known):
                    q.put_nowait((path, None, None))
                    stats.mark("watch_queued_at")
            if not nxt:
                break
            off += nxt


def parent_alive(handle):
    """True while the process of `handle` (from OpenProcess) runs."""
    return k32.WaitForSingleObject(handle, 0) == 0x102   # WAIT_TIMEOUT


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("roots", nargs="+")
    ap.add_argument("--mode", choices=["walk", "watch", "both"], default="both")
    ap.add_argument("--hold-ms", type=float, default=20.0)
    ap.add_argument("--threads", type=int, default=4)
    ap.add_argument("--seconds", type=float, default=0.0)
    ap.add_argument("--skip", default="")
    ap.add_argument("--follow-mounts", action="store_true")
    ap.add_argument("--stats", default=None)
    ap.add_argument("--events", default=None)
    ap.add_argument("--parent-pid", type=int, default=0)
    ap.add_argument("--watch-new-only", action="store_true")
    a = ap.parse_args()
    skip = {x.strip().lower() for x in a.skip.split(",") if x.strip()}
    roots = [os.path.abspath(r) for r in a.roots]
    stats, stop = Stats(), threading.Event()
    stats.settings = {"roots": roots, "skip": sorted(skip), "mode": a.mode, "hold_ms": a.hold_ms, "threads": a.threads,
                      "watch_new_only": a.watch_new_only, "follow_mounts": a.follow_mounts}
    log = EventLog(a.events)
    parent = None
    if a.parent_pid:
        parent = k32.OpenProcess(SYNCHRONIZE, False, a.parent_pid)
        if not parent:
            print(f"disturb.py: the parent process {a.parent_pid} does not run", file=sys.stderr, flush=True)
            return 2
    hold = a.hold_ms / 1000.0
    known = set()   # the names that a walk has listed (normcase paths)
    threads = []
    if a.mode in ("walk", "both"):
        wq = queue.Queue(maxsize=256)
        threads.append(threading.Thread(target=walker, name="walker", daemon=True,
                                        args=(roots, wq, stats, skip, a.follow_mounts, stop, known)))
        threads += [threading.Thread(target=holder, name=f"walk-holder-{i}", args=(wq, stats, hold, a.follow_mounts, stop, "walk"),
                                     daemon=True) for i in range(max(1, a.threads))]
    if a.mode in ("watch", "both"):
        eq = Newest()
        threads += [threading.Thread(target=watcher, name=f"watcher-{i}", daemon=True,
                                     args=(r, eq, stats, stop, log, skip, known, a.watch_new_only))
                    for i, r in enumerate(roots)]
        threads += [threading.Thread(target=holder, name=f"watch-holder-{i}", args=(eq, stats, hold, a.follow_mounts, stop, "watch"),
                                     daemon=True) for i in range(max(1, a.threads))]
    for t in threads:
        t.start()
    if log.thread is not None:
        threads.append(log.thread)
    end = time.monotonic() + a.seconds if a.seconds > 0 else None
    code = 0
    try:
        while end is None or time.monotonic() < end:
            time.sleep(1.0)
            if parent is not None and not parent_alive(parent):
                break
            dead = [t.name for t in threads if not t.is_alive()]
            if dead:
                with stats.lock:
                    stats.dead_threads = dead
                print(f"disturb.py: these threads have ended: {', '.join(dead)}; the reader stops", file=sys.stderr, flush=True)
                code = 3
            if a.stats:
                # The rename over the old file fails while another program (or a holder thread
                # of this reader, when the file lies in a tree that it reads) has the old file
                # open: then the next second tries again.
                tmp = a.stats + ".tmp"
                try:
                    with open(tmp, "w", encoding="utf-8") as f:
                        json.dump(stats.doc(), f)
                    os.replace(tmp, a.stats)
                except OSError:
                    pass
            if code:
                break
    except KeyboardInterrupt:
        pass
    stop.set()
    print(json.dumps(stats.doc()), flush=True)
    return code   # the threads are daemons: a watcher may wait in ReadDirectoryChangesW


if __name__ == "__main__":
    sys.exit(main())
