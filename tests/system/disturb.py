r"""disturb.py - a stand-in for the programs that read a folder tree while tests run: the file
watcher of an editor, an indexer, a docs server, a virus scanner (OPEN-29). It only opens, reads
and closes; it changes nothing.

    python -I disturb.py ROOT [ROOT ...] [--mode both] [--hold-ms 20] [--threads 4] [--seconds S]
                         [--skip .git,.venv,target] [--follow-mounts] [--stats FILE]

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

--skip      folder names that the walk does not enter (compared without case), with commas
--follow-mounts
            the walk also enters folders that are reparse points (junctions, the folder mount
            points of WinFsp). Without it they are opened but not entered, like most file
            watchers do.
--seconds   stop after this time (default: run until the process is ended)
--stats     a JSON file that is rewritten every second: opened folders and files, failed
            opens, finished walks, change events. The last state is also printed at the end.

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


class Stats:
    def __init__(self):
        self.lock = threading.Lock()
        self.folders = 0
        self.files = 0
        self.failed = 0
        self.walks = 0
        self.events = 0
        self.started = time.time()

    def add(self, **kw):
        with self.lock:
            for k, v in kw.items():
                setattr(self, k, getattr(self, k) + v)

    def doc(self):
        with self.lock:
            return {"pid": os.getpid(), "seconds": round(time.time() - self.started, 1), "folders": self.folders,
                    "files": self.files, "failed_opens": self.failed, "walks": self.walks, "change_events": self.events}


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


def holder(q, stats, hold, follow, stop):
    buf = ctypes.create_string_buffer(4096)
    got = wintypes.DWORD()
    while not stop.is_set():
        try:
            path, is_dir = q.get(timeout=0.2)
        except (queue.Empty, IndexError):
            continue
        if is_dir is None:   # from a change event: find out what it is
            attrs = k32.GetFileAttributesW(path)
            if attrs == 0xFFFFFFFF:
                continue   # gone again
            is_dir = bool(attrs & 0x10)
        h = open_handle(path, is_dir, follow)
        if h is None:
            stats.add(failed=1)
            continue
        try:
            if not is_dir:
                k32.ReadFile(h, buf, 4096, ctypes.byref(got), None)
            time.sleep(hold)
        finally:
            k32.CloseHandle(h)
        stats.add(**({"folders": 1} if is_dir else {"files": 1}))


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


def walker(roots, q, stats, skip, follow, stop):
    while not stop.is_set():
        todo = list(roots)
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
                        put(q, (e.path, is_dir), stop)
                        if is_dir and e.name.lower() not in skip and (follow or not is_reparse(e)):
                            todo.append(e.path)
            except OSError:
                stats.add(failed=1)
        stats.add(walks=1)


def watcher(root, q, stats, stop):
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
        off = 0
        raw = buf.raw[:got.value]
        while got.value and off < len(raw):
            nxt, action, nlen = int.from_bytes(raw[off:off + 4], "little"), int.from_bytes(raw[off + 4:off + 8], "little"), \
                int.from_bytes(raw[off + 8:off + 12], "little")
            name = raw[off + 12:off + 12 + nlen].decode("utf-16-le", "replace")
            stats.add(events=1)
            if action in (1, 3, 5):   # added, modified, renamed (new name)
                q.put_nowait((os.path.join(root, name), None))
            if not nxt:
                break
            off += nxt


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
    a = ap.parse_args()
    skip = {x.strip().lower() for x in a.skip.split(",") if x.strip()}
    roots = [os.path.abspath(r) for r in a.roots]
    stats, stop = Stats(), threading.Event()
    hold = a.hold_ms / 1000.0
    threads = []
    if a.mode in ("walk", "both"):
        wq = queue.Queue(maxsize=256)
        threads.append(threading.Thread(target=walker, args=(roots, wq, stats, skip, a.follow_mounts, stop), daemon=True))
        threads += [threading.Thread(target=holder, args=(wq, stats, hold, a.follow_mounts, stop), daemon=True)
                    for _ in range(max(1, a.threads))]
    if a.mode in ("watch", "both"):
        eq = Newest()
        threads += [threading.Thread(target=watcher, args=(r, eq, stats, stop), daemon=True) for r in roots]
        threads += [threading.Thread(target=holder, args=(eq, stats, hold, a.follow_mounts, stop), daemon=True)
                    for _ in range(max(1, a.threads))]
    for t in threads:
        t.start()
    end = time.monotonic() + a.seconds if a.seconds > 0 else None
    try:
        while end is None or time.monotonic() < end:
            time.sleep(1.0)
            if a.stats:
                tmp = a.stats + ".tmp"
                with open(tmp, "w", encoding="utf-8") as f:
                    json.dump(stats.doc(), f)
                os.replace(tmp, a.stats)
    except KeyboardInterrupt:
        pass
    stop.set()
    print(json.dumps(stats.doc()), flush=True)
    return 0   # the threads are daemons: a watcher may wait in ReadDirectoryChangesW


if __name__ == "__main__":
    sys.exit(main())
