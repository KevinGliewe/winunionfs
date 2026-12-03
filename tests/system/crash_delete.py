r"""Crash-delete check CD1 (verifier finding (b) of the C++ version).

A crash in the middle of a delete must not bring back the lower version of the file. The mount
for phase 1 uses the test hook --test-crash-in-delete: the file system process exits right after
it wrote the whiteout marker and before it removed the upper file. Phase 2 runs after a fresh
mount. The file must show the UPPER content (never the old lower text), and a second delete must
hide it for good.

    python -I crash_delete.py <union-root> <lab> 1
    python -I crash_delete.py <union-root> <lab> 2 [--json <out.json>]

tools\test.ps1 (suite "crash") does the mounts. The lab had this check without an ID, inside
tests\crash_delete.ps1; the steps are the same.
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
if args.phase == "1":
    with open(p, "ab") as f:
        f.write(b"+UPPER")
    print("before delete:", open(p, "rb").read())
    try:
        os.remove(p)  # the file system process exits inside this delete
        print("delete returned")
    except OSError as e:
        print("delete raised", type(e).__name__, getattr(e, "winerror", None))
else:
    print("marker on disk:", os.path.exists(marker), "| upper file on disk:", os.path.exists(upper))
    data = open(p, "rb").read() if os.path.exists(p) else None
    print("after remount:", data)
    ok = data is not None and data.endswith(b"+UPPER")
    os.remove(p)
    gone = not os.path.exists(p) and "common.txt" not in os.listdir(U)
    print("second delete hides it:", gone)
    passed = ok and gone
    why = ("upper version survived the crash, lower text not resurrected" if ok else "lower version came back or file lost")
    print("RESULT", "PASS" if passed else "FAIL", f"({why})")
    if args.json:
        detail = f"{why}; after remount {data!r}; second delete hides it: {gone}"
        doc = {"checks": [{"id": "CD1", "title": "crash in the middle of a delete does not bring back the lower version",
                           "status": "PASS" if passed else "FAIL", "detail": detail}]}
        with open(args.json, "w", encoding="utf-8") as f:
            json.dump(doc, f, ensure_ascii=False, indent=1)
