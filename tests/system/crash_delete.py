r"""Crash-delete check CD1 (verifier finding (b) of the C++ version, and ISSUE-04).

A crash in the middle of a delete must not bring back the lower version of the file. The mount
for phase 1 uses the crash point delete.after-whiteout (--test-crash-at, formerly
--test-crash-in-delete): the file system process exits right after it wrote the whiteout marker
and before it removed the upper file. Phase 2 runs after a fresh mount.

What phase 2 accepts (changed with the delete-intent journal of M1):
- The old lower text must never be visible.
- When DeleteFile reported success in phase 1 (WinFsp completes the Cleanup of a dead file system
  as done), the name must be gone after the new mount: the mount-time repair finishes the
  recorded delete. Before M1, the upper version came back in this case, and this check accepted
  that; that was the lost delete of ISSUE-04.
- When DeleteFile reported an error, the upper version may also still be visible; then a second
  delete must hide the name for good.

    python -I crash_delete.py <union-root> <lab> 1
    python -I crash_delete.py <union-root> <lab> 2 [--json <out.json>]

tools\test.ps1 (suite "crash") does the mounts. The two phases are functions, so that the
StrictDoc test report can point at the function that decides the result (check_after_remount).
"""
import argparse
import json
import os

ap = argparse.ArgumentParser()
ap.add_argument("union")
ap.add_argument("lab")
ap.add_argument("phase", choices=("1", "2"))
ap.add_argument("--json", default=None)
args = ap.parse_args()
U, LAB = args.union, args.lab

p = os.path.join(U, "common.txt")
marker = os.path.join(LAB, "branches", "upper", ".unionfs", "common.txt_HIDDEN~")
upper = os.path.join(LAB, "branches", "upper", "common.txt")
lower = os.path.join(LAB, "branches", "lowerA", "common.txt")
phase1 = os.path.join(LAB, "cd1-phase1.json")


def delete_and_crash():
    """Phase 1: copy common.txt up, then delete it; the hooked process exits inside the delete."""
    with open(p, "ab") as f:
        f.write(b"+UPPER")
    print("before delete:", open(p, "rb").read())
    try:
        os.remove(p)  # the file system process exits inside this delete
        reported = True
        print("delete returned")
    except OSError as e:
        reported = False
        print("delete raised", type(e).__name__, getattr(e, "winerror", None))
    with open(phase1, "w", encoding="utf-8") as f:
        json.dump({"delete_reported_done": reported}, f)


def check_after_remount():
    """CD1, phase 2 after a new mount: the old lower text never comes back; a delete that
    returned success stays done; otherwise the upper version may stay, and a second delete hides
    it for good.

    @relation(REQ-DEL-05, ISSUE-04, scope=function)
    """
    with open(phase1, encoding="utf-8") as f:
        reported = json.load(f)["delete_reported_done"]
    lower_text = open(lower, "rb").read()
    print("delete reported done in phase 1:", reported)
    print("marker on disk:", os.path.exists(marker), "| upper file on disk:", os.path.exists(upper))
    data = open(p, "rb").read() if os.path.exists(p) else None
    print("after remount:", data)
    no_lower = data != lower_text
    if data is None:
        gone = "common.txt" not in os.listdir(U)
        ok = no_lower and gone and os.path.exists(marker) and not os.path.exists(upper)
        why = "the delete is complete after the new mount (marker on disk, upper file gone)"
    elif reported:
        ok, gone = False, False
        why = "a delete that returned success came back"
    else:
        ok = no_lower and data.endswith(b"+UPPER")
        os.remove(p)
        gone = not os.path.exists(p) and "common.txt" not in os.listdir(U)
        ok = ok and gone
        why = "the upper version survived the crash, a second delete hides it"
    if not no_lower:
        why = "the old lower text came back"
    passed = ok and os.path.exists(lower)
    print("RESULT", "PASS" if passed else "FAIL", f"({why})")
    if args.json:
        detail = f"{why}; delete reported done: {reported}; after remount {data!r}"
        doc = {"checks": [{"id": "CD1", "title": "crash in the middle of a delete does not bring back the lower version",
                           "status": "PASS" if passed else "FAIL", "detail": detail,
                           "function": "check_after_remount"}]}
        with open(args.json, "w", encoding="utf-8") as f:
            json.dump(doc, f, ensure_ascii=False, indent=1)


if args.phase == "1":
    delete_and_crash()
else:
    check_after_remount()
