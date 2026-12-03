r"""Random-kill check RK1: a loop of changes through the union while the file system process is
killed at random moments, with a check of the merged view after each new mount.

    python -I random_kill.py --exe <winunionfs.exe> --drive T: --work <dir> [--kills N] [--seed S] [--json <out.json>]

Each round: mount, compare the merged view with the model, start a worker thread that makes
random changes (create, append, delete, rename of files and folders, rename onto a deleted
name, creating a deleted lower folder again), wait a random time (5 to 250 ms), then kill the
process (TerminateProcess on the PID this script started). The worker stops at its first
error. The next round mounts again and checks.

The model is the expected merged view: path -> content (files) or "<dir>" (folders). Every
change that returned success is certain. The change that was running when the process died
(at most one, the worker is a single thread) may be done or not done, so after the next mount
the view must be equal to the model without that change or with it. For a new file that was
being written, an empty file is also allowed (the create was done, the write was not).

When the view is neither, the round counts as a violation and is classified:
  hidden    - a lower file's text is visible at a path where the model has no such text
              (deleted or shadowed lower content came back)
  two-names - the same file (the same content ID) is visible under two names
  lost      - a name that a delete which returned success removed is back
  other     - any other difference
The check passes when no round has a violation and the lower branch did not change.

Each file's content starts with a unique ID ("L7|", "N12|"). Appends add text behind it.
--json writes {"checks": [...]} with the ID RK1, like the other suites. Standard library only.
"""
import argparse
import json
import os
import random
import shutil
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mountctl import Mount  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("--exe", required=True)
ap.add_argument("--drive", default="T:")
ap.add_argument("--work", required=True)
ap.add_argument("--kills", type=int, default=20)
ap.add_argument("--seed", type=int, default=None)
ap.add_argument("--json", default=None)
ap.add_argument("--extra", default="", help="more winunionfs options, separated by commas")
ARGS = ap.parse_args()

DIR = "<dir>"


def tree(root):
    out = {}
    for dirpath, dirnames, filenames in os.walk(root):
        rel = os.path.relpath(dirpath, root)
        for d in dirnames:
            out[os.path.normpath(os.path.join(rel, d)) + "\\"] = DIR
        for f in filenames:
            p = os.path.join(dirpath, f)
            key = os.path.normpath(os.path.join(rel, f))
            try:
                with open(p, "rb") as fh:
                    out[key] = fh.read().decode("utf-8", "replace")
            except OSError as e:
                out[key] = f"<unreadable {e.winerror}>"
    return out


def make_branches(base):
    if os.path.exists(base):
        shutil.rmtree(base)
    up, lo = os.path.join(base, "upper"), os.path.join(base, "lower")
    os.makedirs(up)
    os.makedirs(lo)

    def put(root, rel, text):
        p = os.path.join(root, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w", encoding="utf-8") as f:
            f.write(text)
    n = 0
    for i in range(16):
        n += 1
        put(lo, f"l{i:02d}.txt", f"L{n}|lower file")
    for d in range(6):
        for i in range(3):
            n += 1
            put(lo, f"d{d}\\f{i}.txt", f"L{n}|lower file in a folder")
        if d % 2 == 0:
            n += 1
            put(lo, f"d{d}\\sub\\s.txt", f"L{n}|lower file deeper")
    # files and folders that are in both branches (the upper copy wins)
    for i in range(0, 16, 3):
        n += 1
        put(up, f"l{i:02d}.txt", f"U{n}|upper copy")
    for d in (1, 3):
        n += 1
        put(up, f"d{d}\\u.txt", f"U{n}|upper file in a merged folder")
    return up, lo


def cid(text):
    return text.split("|", 1)[0] if text != DIR and "|" in text else None


class Model:
    """The expected view and the helpers that apply one change to a copy of it."""

    def __init__(self, view):
        self.v = dict(view)

    @staticmethod
    def move(v, old, new):
        out = {}
        for k, val in v.items():
            if k == old or k.startswith(old + "\\") or k == old + "\\":
                out[new + k[len(old):]] = val
            else:
                out[k] = val
        return out


class Worker(threading.Thread):
    """Makes random changes until the first error. Each change is logged as
    (description, state before, list of allowed states after, finished)."""

    def __init__(self, root, model, rnd, counter, lower_dirs):
        super().__init__(daemon=True)
        self.root = root
        self.v = dict(model)
        self.rnd = rnd
        self.counter = counter
        self.lower_dirs = lower_dirs
        self.done = []          # (description, state after) of changes that returned success
        self.inflight = None    # (description, state before, [allowed states]) of the change that failed
        self.stop_flag = False

    def u(self, rel):
        return os.path.join(self.root, rel.rstrip("\\"))

    def files(self):
        return [k for k, val in self.v.items() if val != DIR]

    def dirs(self):
        return [k[:-1] for k, val in self.v.items() if val == DIR]

    def new_name(self, prefix, ext="", at_root=False):
        """A new name in the root or in a folder at most 2 levels deep (paths stay short)."""
        self.counter[0] += 1
        parents = [""] if at_root else [""] + [d + "\\" for d in self.dirs() if d.count("\\") < 2]
        return self.rnd.choice(parents) + f"{prefix}{self.counter[0]}{ext}", self.counter[0]

    def pick_op(self):
        r = self.rnd.random()
        files, dirs = self.files(), self.dirs()
        deleted_dirs = [d for d in self.lower_dirs if d + "\\" not in self.v and "\\" not in d]
        if r < 0.20 or not files:
            return self.op_create()
        if r < 0.32:
            return self.op_append(self.rnd.choice(files))
        if r < 0.52:
            return self.op_delete_file(self.rnd.choice(files))
        if r < 0.68:
            return self.op_rename_file(self.rnd.choice(files))
        if r < 0.76 and dirs:
            empty = [d for d in dirs if not any(k.startswith(d + "\\") for k in self.v)]
            if empty:
                return self.op_rmdir(self.rnd.choice(empty))
            return self.op_delete_file(self.rnd.choice(files))
        if r < 0.84 and deleted_dirs:
            return self.op_mkdir(self.rnd.choice(deleted_dirs))
        if r < 0.92 and dirs:
            d = self.rnd.choice(dirs)
            if deleted_dirs and self.rnd.random() < 0.5 and "\\" not in d:
                return self.op_rename_dir(d, self.rnd.choice(deleted_dirs))
            return self.op_rename_dir(d, None)
        return self.op_mkdir(None)

    # each op returns (description, function that runs it and returns the allowed states)
    def op_create(self):
        name, n = self.new_name("n", ".txt")
        text = f"N{n}|new"
        before = dict(self.v)

        def run(step):
            step[0] = 0
            f = open(self.u(name), "xb")
            step[0] = 1
            try:
                f.write(text.encode())
                f.flush()
                step[0] = 2
            finally:
                f.close()
            step[0] = 3
        empty, full = {**before, name: ""}, {**before, name: text}

        def allowed(step):
            # 0: the open failed (the file may exist, empty); 1: open done, the write failed;
            # 2 or more: the write returned
            return [before, empty] if step == 0 else ([empty, full] if step == 1 else [full])
        return f"create {name}", run, allowed, full

    def op_append(self, name):
        before = dict(self.v)
        add = f"+A{self.counter[0]}"
        after = {**before, name: before[name] + add}

        def run(step):
            with open(self.u(name), "ab") as f:
                f.write(add.encode())
        return f"append {name}", run, lambda step: [before, after], after

    def op_delete_file(self, name):
        before = dict(self.v)
        after = {k: v for k, v in before.items() if k != name}
        return f"delete {name}", lambda step: os.remove(self.u(name)), lambda step: [before, after], after

    def op_rmdir(self, d):
        before = dict(self.v)
        after = {k: v for k, v in before.items() if k != d + "\\"}
        return f"rmdir {d}", lambda step: os.rmdir(self.u(d)), lambda step: [before, after], after

    def op_rename_file(self, name):
        before = dict(self.v)
        others = [f for f in self.files() if f != name]
        if others and self.rnd.random() < 0.25:
            target = self.rnd.choice(others)      # replace an existing file
            after = {k: v for k, v in before.items() if k != name}
            after[target] = before[name]
            return f"replace {name} -> {target}", lambda step: os.replace(self.u(name), self.u(target)), lambda step: [before, after], after
        target, _ = self.new_name("r", ".txt")
        after = Model.move(before, name, target)
        return f"rename {name} -> {target}", lambda step: os.rename(self.u(name), self.u(target)), lambda step: [before, after], after

    def op_rename_dir(self, d, target):
        before = dict(self.v)
        if target is None:
            target, _ = self.new_name("rd", at_root=True)
        after = Model.move(before, d, target)
        return f"rename dir {d} -> {target}", lambda step: os.rename(self.u(d), self.u(target)), lambda step: [before, after], after

    def op_mkdir(self, name):
        if name is None:
            name, _ = self.new_name("nd")
        before = dict(self.v)
        after = {**before, name + "\\": DIR}
        return f"mkdir {name}", lambda step: os.mkdir(self.u(name)), lambda step: [before, after], after

    def run(self):
        while not self.stop_flag:
            desc, fn, allowed, after = self.pick_op()
            step = [0]
            try:
                fn(step)
            except OSError as e:
                self.inflight = (f"{desc} ({type(e).__name__} {e.winerror})", allowed(step[0]))
                return
            except Exception as e:  # noqa: BLE001
                self.inflight = (f"{desc} ({type(e).__name__}: {e})", allowed(step[0]))
                return
            self.v = after
            self.done.append(desc)


def classify(actual, allowed, certain_before, deleted_names, lower_texts):
    """Names the kinds of difference between `actual` and every allowed state."""
    kinds = set()
    texts_allowed = {}
    for st in allowed:
        for k, val in st.items():
            texts_allowed.setdefault(k, set()).add(val)
    for k, val in actual.items():
        if val != DIR and cid(val) in lower_texts and val not in texts_allowed.get(k, set()):
            kinds.add("hidden")
    seen = {}
    for k, val in actual.items():
        c = cid(val)
        if c:
            seen.setdefault(c, []).append(k)
    if any(len(v) > 1 for v in seen.values()):
        kinds.add("two-names")
    for k in actual:
        if k in deleted_names and all(k not in st for st in allowed):
            kinds.add("lost")
    return sorted(kinds) or ["other"]


def diff(a, b):
    keys = sorted(set(a) | set(b))
    return {k: (a.get(k), b.get(k)) for k in keys if a.get(k) != b.get(k)}


def main():
    seed = ARGS.seed if ARGS.seed is not None else int(time.time()) % 100000
    rnd = random.Random(seed)
    base = os.path.abspath(ARGS.work)
    up, lo = make_branches(base)
    lower_snapshot = tree(lo)
    lower_texts = {cid(v) for v in lower_snapshot.values() if cid(v)}
    lower_dirs = sorted(k[:-1] for k, v in lower_snapshot.items() if v == DIR)
    extra = [x for x in ARGS.extra.split(",") if x]
    m = Mount(ARGS.exe, ARGS.drive, up, [lo], os.path.join(base, "logs"), extra=extra, name="rk")
    t0 = time.perf_counter()
    m.start()
    model = tree(m.root)
    m.stop()
    counter = [0]
    rounds, violations = [], []
    ops_done = 0
    reported_deletes = 0
    inflight_state = None   # (allowed states) after the last kill
    deleted_names = set()
    try:
        for k in range(ARGS.kills):
            m.start()
            actual = tree(m.root)
            allowed = inflight_state or [model]
            match = next((st for st in allowed if st == actual), None)
            if match is None:
                kinds = classify(actual, allowed, model, deleted_names, lower_texts)
                violations.append({"round": k, "kinds": kinds, "diff_to_model": diff(model, actual),
                                   "last_change": rounds[-1]["inflight"] if rounds else None})
                print(f"round {k}: VIOLATION {kinds}: {diff(model, actual)}", flush=True)
                model = actual
            else:
                model = match
            w = Worker(m.root, model, rnd, counter, lower_dirs)
            w.start()
            time.sleep(rnd.uniform(0.005, 0.25))
            m.kill()
            w.stop_flag = True
            w.join(60)
            if w.is_alive():
                raise RuntimeError("the worker thread hangs after the kill")
            ops_done += len(w.done)
            reported_deletes += sum(1 for d in w.done if d.startswith(("delete ", "rmdir ")))
            for d in w.done:
                if d.startswith("delete "):
                    deleted_names.add(d.split(" ", 1)[1])
                elif d.startswith("rmdir "):
                    deleted_names.add(d.split(" ", 1)[1] + "\\")
            model = w.v
            inflight_state = w.inflight[1] if w.inflight else None
            rounds.append({"round": k, "changes": len(w.done), "inflight": w.inflight[0] if w.inflight else None})
            if (k + 1) % 25 == 0:
                print(f"{k + 1} kills, {ops_done} changes, {len(violations)} violations", flush=True)
        # the last check after the last kill
        m.start()
        actual = tree(m.root)
        allowed = inflight_state or [model]
        if not any(st == actual for st in allowed):
            kinds = classify(actual, allowed, model, deleted_names, lower_texts)
            violations.append({"round": ARGS.kills, "kinds": kinds, "diff_to_model": diff(model, actual)})
            print(f"final: VIOLATION {kinds}: {diff(model, actual)}", flush=True)
        m.stop()
    finally:
        if m.running():
            m.kill()
    lower_ok = tree(lo) == lower_snapshot
    secs = time.perf_counter() - t0
    by_kind = {}
    for v in violations:
        for kd in v["kinds"]:
            by_kind[kd] = by_kind.get(kd, 0) + 1
    passed = not violations and lower_ok
    detail = (f"seed {seed}: {ARGS.kills} kills, {ops_done} changes returned success ({reported_deletes} deletes), "
              f"{len(violations)} rounds with a violation {by_kind}; lower branch unchanged: {lower_ok}")
    print("RESULT", "PASS" if passed else "FAIL", detail, flush=True)
    if ARGS.json:
        doc = {"checks": [{"id": "RK1", "title": "random kills: no hidden lower content, no entry under two names, no reported delete lost",
                           "status": "PASS" if passed else "FAIL", "detail": detail, "seconds": round(secs, 3),
                           "function": "random_kill_rounds"}],
               "seed": seed, "kills": ARGS.kills, "violations": violations[:50], "rounds": rounds}
        with open(ARGS.json, "w", encoding="utf-8") as f:
            json.dump(doc, f, ensure_ascii=False, indent=1)
    return 0 if passed else 1


def random_kill_rounds():
    """RK1: random kills during creates, deletes, renames and folder re-creates; after each new
    mount the view must be the model with or without the change that was running.

    @relation(OPEN-01, OPEN-02, OPEN-03, OPEN-04, scope=function)
    """
    return main()


if __name__ == "__main__":
    sys.exit(random_kill_rounds())
