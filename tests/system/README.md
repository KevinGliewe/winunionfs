# System tests

These tests mount a real union and check it through the file system. `tools\test.ps1` runs them
(see the main README). The files here can also be run by hand against a union that is already
mounted.

| File | What it does |
|---|---|
| `make_fixture.py` | Makes the test fixture: `<work>\branches\{upper,lowerA,lowerB}` and `MANIFEST.json`. Priority: upper > lowerA > lowerB. |
| `union_battery.py` | The shared battery, 48 checks: I0, M1-M10 (merge), W1-W10 (write), D1-D5 (delete), L1-L6 (live branch changes), C1-C11 (compatibility), P1-P4 (speed against NTFS), I1. Unchanged copy from the lab. |
| `extra_checks.py` | X1-X9: lookup cache, direct branch edits, mmap during copy-up, running exe, delete-on-close, case, nested rename, two mounts, clean lower branches. |
| `rust_checks.py` | R1-R6: POSIX delete and rename, and the three findings of the C++ verifier. |
| `crash_delete.py` | CD1: the process exits in the middle of a delete; after a new mount the lower text must not come back. |
| `remount.ps1` | Unmounts and mounts again with the same parameters. Battery check D5 calls it. |
| `results.py` | Turns the output of a suite into `<suite>.json` and `<suite>.junit.xml`. |
| `expected-failures.txt` | The list of checks that are known to fail (only C8). |

A "fresh fixture" matters: the W, D and L checks change the branches, and I0 fails when the
fixture is not new.

## Run by hand

```powershell
$w = "$PWD\.work\manual"
python tests\system\make_fixture.py $w --force
pwsh -NoProfile -File tools\mount.ps1 -Drive T -Upper "$w\branches\upper" -Lower "$w\branches\lowerA,$w\branches\lowerB" -StateDir "$w\state"
python -I -X utf8 tests\system\rust_checks.py T:\ $w
pwsh -NoProfile -File tools\unmount.ps1 -StateDir "$w\state"
```

The battery takes its paths as options:

```powershell
python -I -X utf8 tests\system\union_battery.py --union T:\ --lab $w --label manual --out "$w\battery.json" --upper "$w\branches\upper"
```

Without `--remount-cmd`, check D5 is SKIP.

## Result format

`results.py` writes one JSON file per suite:

```json
{"suite": "battery", "summary": {"total": 48, "PASS": 47, "FAIL": 1, "SKIP": 0, "ERROR": 0, "TIMEOUT": 0,
 "expected_failures": 1, "unexpected_failures": 0},
 "unexpected_failures": [], "unexpected_passes": [],
 "checks": [{"id": "C8", "title": "...", "status": "FAIL", "detail": "...", "seconds": 0.11, "expected_failure": true}]}
```

A check fails when its status is FAIL, ERROR or TIMEOUT. In the JUnit file an expected failure is
written as "skipped", so CI tools do not count it as a failure.
