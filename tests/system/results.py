#!/usr/bin/env python3
r"""Turn the raw output of one test suite into the common result files.

    python results.py battery <battery.json>      --suite NAME --out <dir>
    python results.py checks  <raw-checks.json>   --suite NAME --out <dir>
    python results.py unit    <cargo-test-output> --suite NAME --out <dir> [--exit-code N]

    python results.py pytest --results <dir> --suites battery,battery-folder,extra --out docs\test-reports
    python results.py nextest <cargo-test-output> --out docs\test-reports [--exit-code N]

The first three forms write <dir>\<NAME>.json and <dir>\<NAME>.junit.xml and print one summary
line. Exit code: 0 when every failed check is on the expected-failures list, 1 otherwise.

The "pytest" form reads the <suite>.json files of the suites that ran and writes one StrictDoc
test report per test module: battery, extra, rust, crash, crashwin, kill, watchfault, disturb
and crosscheck .pytest.junit.xml (see REPORT_GROUPS). Exit code 1 when a report could not be written.

Common JSON format:
    {"suite", "source", "created", "expected_failures_file",
     "summary": {"total", "PASS", "FAIL", "SKIP", "ERROR", "TIMEOUT",
                 "expected_failures", "unexpected_failures"},
     "unexpected_failures": [ids], "unexpected_passes": [ids],
     "checks": [{"id", "title", "status", "detail", "seconds", "expected_failure"}]}

A check fails when its status is FAIL, ERROR or TIMEOUT. The expected failures are listed in
expected-failures.txt next to this file. Standard library only.
"""
import argparse
import json
import os
import re
import sys
from datetime import datetime
from xml.sax.saxutils import quoteattr

HERE = os.path.dirname(os.path.abspath(__file__))
EXPECTED_FILE = os.path.join(HERE, "expected-failures.txt")
FAILED = ("FAIL", "ERROR", "TIMEOUT")
STATUSES = ("PASS", "FAIL", "SKIP", "ERROR", "TIMEOUT")


def load_expected(path=EXPECTED_FILE):
    """{id: reason} from expected-failures.txt."""
    out = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split(None, 1)
            out[parts[0]] = parts[1] if len(parts) > 1 else ""
    return out


def check(cid, title, status, detail="", seconds=None, function=None):
    status = status.upper()
    if status not in STATUSES:
        status = "ERROR"
    return {"id": cid, "title": title, "status": status, "detail": detail, "seconds": seconds, "function": function}


def from_battery(path):
    # Each battery check is the function t_<id> in union_battery.py (for example t_m1 for M1).
    with open(path, encoding="utf-8") as f:
        doc = json.load(f)
    return [check(t["id"], t["title"], t["result"], t.get("detail", ""), t.get("seconds"), "t_" + t["id"].lower())
            for t in doc["tests"]]


def from_checks(path):
    with open(path, encoding="utf-8") as f:
        doc = json.load(f)
    return [check(c["id"], c["title"], c["status"], c.get("detail", ""), c.get("seconds"), c.get("function"))
            for c in doc["checks"]]


UNIT_LINE = re.compile(r"^test (.+?) \.\.\. (ok|FAILED|ignored)\b")


def from_unit(path, exit_code):
    """Reads the text output of 'cargo test' (libtest lines 'test NAME ... ok')."""
    with open(path, encoding="utf-8", errors="replace") as f:
        text = f.read()
    checks = []
    for line in text.splitlines():
        m = UNIT_LINE.match(line.strip())
        if m:
            name, res = m.group(1), m.group(2)
            status = {"ok": "PASS", "FAILED": "FAIL", "ignored": "SKIP"}[res]
            checks.append(check(name, name, status))
    if exit_code not in (None, 0) and not any(c["status"] in FAILED for c in checks):
        # cargo failed before or outside a test (for example a compile error)
        tail = " | ".join(text.strip().splitlines()[-5:])[:400]
        checks.append(check("cargo-test", "cargo test ran to the end", "ERROR", f"exit code {exit_code}: {tail}"))
    if not checks:
        checks.append(check("cargo-test", "cargo test found tests", "ERROR", "no test lines in the output"))
    return checks


def finish(suite, source, checks, out_dir):
    expected = load_expected()
    for c in checks:
        c["expected_failure"] = c["id"] in expected
    unexpected = [c["id"] for c in checks if c["status"] in FAILED and not c["expected_failure"]]
    xpass = [c["id"] for c in checks if c["status"] == "PASS" and c["expected_failure"]]
    summary = {k: sum(1 for c in checks if c["status"] == k) for k in STATUSES}
    summary["total"] = len(checks)
    summary["expected_failures"] = sum(1 for c in checks if c["status"] in FAILED and c["expected_failure"])
    summary["unexpected_failures"] = len(unexpected)
    doc = {
        "suite": suite,
        "source": os.path.basename(source),
        "created": datetime.now().isoformat(timespec="seconds"),
        "expected_failures_file": "tests/system/expected-failures.txt",
        "summary": summary,
        "unexpected_failures": unexpected,
        "unexpected_passes": xpass,
        "checks": checks,
    }
    os.makedirs(out_dir, exist_ok=True)
    with open(os.path.join(out_dir, f"{suite}.json"), "w", encoding="utf-8") as f:
        json.dump(doc, f, ensure_ascii=False, indent=1)
    write_junit(os.path.join(out_dir, f"{suite}.junit.xml"), suite, checks, expected)
    line = (f"{suite}: {summary['PASS']} pass, {summary['FAIL'] + summary['ERROR'] + summary['TIMEOUT']} fail "
            f"({summary['expected_failures']} expected), {summary['SKIP']} skip, {summary['total']} total")
    if unexpected:
        line += " | UNEXPECTED FAILURES: " + ", ".join(unexpected)
    if xpass:
        line += " | expected to fail but passed: " + ", ".join(xpass) + " (update expected-failures.txt)"
    print(line)
    return 1 if unexpected else 0


def write_junit(path, suite, checks, expected):
    """JUnit XML. An expected failure is written as 'skipped', so that CI tools do not count it."""
    fails = sum(1 for c in checks if c["status"] == "FAIL" and not c["expected_failure"])
    errors = sum(1 for c in checks if c["status"] in ("ERROR", "TIMEOUT") and not c["expected_failure"])
    skipped = sum(1 for c in checks if c["status"] == "SKIP" or (c["status"] in FAILED and c["expected_failure"]))
    total_time = sum(c["seconds"] or 0 for c in checks)
    out = ['<?xml version="1.0" encoding="UTF-8"?>',
           f'<testsuites name={quoteattr("winunionfs")} tests="{len(checks)}" failures="{fails}" errors="{errors}">',
           f'  <testsuite name={quoteattr(suite)} tests="{len(checks)}" failures="{fails}" errors="{errors}" '
           f'skipped="{skipped}" time="{total_time:.3f}">']
    for c in checks:
        name = f"{c['id']} {c['title']}" if c["title"] != c["id"] else c["id"]
        head = f'    <testcase classname={quoteattr(suite)} name={quoteattr(name)} time="{(c["seconds"] or 0):.3f}"'
        detail = c["detail"] or ""
        if c["status"] in FAILED and c["expected_failure"]:
            msg = f"expected failure: {expected.get(c['id'], '')} | {detail}"
            out += [head + ">", f"      <skipped message={quoteattr(msg)}/>", "    </testcase>"]
        elif c["status"] == "FAIL":
            out += [head + ">", f"      <failure message={quoteattr(detail)}/>", "    </testcase>"]
        elif c["status"] in ("ERROR", "TIMEOUT"):
            out += [head + ">", f"      <error message={quoteattr(c['status'] + ': ' + detail)}/>", "    </testcase>"]
        elif c["status"] == "SKIP":
            out += [head + ">", f"      <skipped message={quoteattr(detail)}/>", "    </testcase>"]
        else:
            out.append(head + "/>")
    out += ["  </testsuite>", "</testsuites>", ""]
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(out))


# ----------------------------------------------------------------------------- StrictDoc reports
#
# StrictDoc reads JUnit XML files named *.pytest.junit.xml as test reports (the "pytest dialect").
# In that dialect, classname is the dotted path of the test module from the repository root and
# name is the plain name of the test function. StrictDoc finds the function in the source file
# and joins the result to the requirements through the @relation marker in the function's
# docstring. StrictDoc 0.33.0 stops with an error on an <error> element, so a check with the
# status ERROR or TIMEOUT is written as <failure>. An expected failure is written as <skipped>.
# A UID (classname.name) may occur only once in all reports, so the battery on the drive and on
# the folder mount go into one report: a function fails there when it failed on either mount.

REPORT_GROUPS = {
    # report name: (module path, suites whose results go into it)
    "battery": ("tests.system.union_battery", ("battery", "battery-folder")),
    "extra": ("tests.system.extra_checks", ("extra",)),
    "rust": ("tests.system.rust_checks", ("rust",)),
    "crash": ("tests.system.crash_delete", ("crash",)),
    "crashwin": ("tests.system.crash_windows", ("crashwin",)),
    "kill": ("tests.system.random_kill", ("kill",)),
    "watchfault": ("tests.system.watch_faults", ("watchfault",)),
    "disturb": ("tests.system.disturb_checks", ("disturb",)),
    "crosscheck": ("tests.system.format_crosscheck", ("crosscheck",)),
}
REPO_ROOT = os.path.dirname(os.path.dirname(HERE))


def _function_exists(module, function):
    path = os.path.join(REPO_ROOT, *module.split(".")) + ".py"
    with open(path, encoding="utf-8") as f:
        return re.search(rf"^def {re.escape(function)}\(", f.read(), re.MULTILINE) is not None


def write_pytest_report(name, out_dir, results_dir, suites):
    """Writes <out_dir>/<name>.pytest.junit.xml from the common JSON files of `suites`.
    Returns a list of problems; on a problem the report is removed, so no old result stays."""
    module, _ = REPORT_GROUPS[name]
    path = os.path.join(out_dir, f"{name}.pytest.junit.xml")
    problems, runs = [], []
    for suite in suites:
        try:
            with open(os.path.join(results_dir, f"{suite}.json"), encoding="utf-8") as f:
                runs.append((suite, json.load(f)))
        except (OSError, ValueError) as e:
            problems.append(f"{suite}: no result file ({e})")
    by_function = {}
    for suite, doc in runs:
        for c in doc["checks"]:
            fn = c.get("function")
            if not fn or not _function_exists(module, fn):
                problems.append(f"{suite}: check {c['id']} has no test function in {module} "
                                f"(status {c['status']}: {c.get('detail', '')[:120]})")
                continue
            by_function.setdefault(fn, []).append((suite, c))
    if problems:
        if os.path.exists(path):
            os.remove(path)
        return problems

    cases, fails, skips = [], 0, 0
    for fn, entries in by_function.items():
        seconds = sum(c.get("seconds") or 0 for _, c in entries)
        bad = [(s, c) for s, c in entries if c["status"] in FAILED and not c.get("expected_failure")]
        passed = [(s, c) for s, c in entries if c["status"] == "PASS"]
        head = f'    <testcase classname={quoteattr(module)} name={quoteattr(fn)} time="{seconds:.3f}"'
        if bad:
            fails += 1
            msg = "; ".join(f"{s} {c['id']}: {c['status']}: {c.get('detail') or ''}" for s, c in bad)
            cases += [head + ">", f"      <failure message={quoteattr(msg[:2000])}/>", "    </testcase>"]
        elif passed:
            cases.append(head + "/>")
        else:
            skips += 1
            msg = "; ".join(f"{s} {c['id']}: " + ("expected failure" if c.get("expected_failure") else "skipped")
                            + f": {c.get('detail') or ''}" for s, c in entries)
            cases += [head + ">", f"      <skipped message={quoteattr(msg[:2000])}/>", "    </testcase>"]
    total = len(by_function)
    stamp = datetime.now().isoformat(timespec="seconds")
    out = ['<?xml version="1.0" encoding="UTF-8"?>',
           f'<testsuites name={quoteattr("winunionfs")} tests="{total}" failures="{fails}" errors="0">',
           f'  <testsuite name={quoteattr(name + " (" + ", ".join(suites) + ")")} tests="{total}" failures="{fails}" '
           f'errors="0" skipped="{skips}" timestamp="{stamp}">']
    out += cases + ["  </testsuite>", "</testsuites>", ""]
    os.makedirs(out_dir, exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(out))
    print(f"{name}.pytest.junit.xml: {total} test functions, {fails} failed, {skips} skipped ({', '.join(suites)})")
    return []


def write_nextest_report(source, out_dir, crate, exit_code):
    """Writes <out_dir>/unit.nextest.junit.xml from the text output of 'cargo test'.

    StrictDoc reads JUnit files named *.nextest.junit.xml in the layout of cargo-nextest:
    classname is the crate name and name is the test path inside the crate
    (``union::crash_tests::kill_while_a_lower_file_is_renamed``). StrictDoc joins the two to the
    Rust path of the test function (``winunionfs::union::crash_tests::...``) and links the result
    to the requirements through the @relation marker in the function's doc comment.
    cargo-nextest is not installed here; this file is written from libtest's own lines, in the
    same layout. When cargo test failed outside a test (for example a build error), no report is
    written and an old one is removed, so that no stale result stays."""
    path = os.path.join(out_dir, "unit.nextest.junit.xml")
    checks = [c for c in from_unit(source, exit_code) if c["id"] != "cargo-test"]
    if not checks or (exit_code not in (None, 0) and not any(c["status"] == "FAIL" for c in checks)):
        if os.path.exists(path):
            os.remove(path)
        print("unit.nextest.junit.xml not written: cargo test did not run to the end")
        return 1
    fails = sum(1 for c in checks if c["status"] == "FAIL")
    skips = sum(1 for c in checks if c["status"] == "SKIP")
    out = ['<?xml version="1.0" encoding="UTF-8"?>',
           f'<testsuites name="nextest-run" tests="{len(checks)}" failures="{fails}" errors="0">',
           f'  <testsuite name={quoteattr(crate)} tests="{len(checks)}" disabled="{skips}" errors="0" failures="{fails}">']
    for c in checks:
        head = f'    <testcase name={quoteattr(c["id"])} classname={quoteattr(crate)} time="0.000"'
        if c["status"] == "FAIL":
            out += [head + ">", '      <failure message="the test failed"/>', "    </testcase>"]
        elif c["status"] == "SKIP":
            out += [head + ">", "      <skipped/>", "    </testcase>"]
        else:
            out.append(head + "/>")
    out += ["  </testsuite>", "</testsuites>", ""]
    os.makedirs(out_dir, exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(out))
    print(f"unit.nextest.junit.xml: {len(checks)} tests, {fails} failed, {skips} skipped")
    return 0


def nextest_main(argv):
    ap = argparse.ArgumentParser(description="write the StrictDoc (cargo-nextest layout) report of the unit tests")
    ap.add_argument("source", help="the text output of 'cargo test'")
    ap.add_argument("--out", required=True, help="folder for unit.nextest.junit.xml (docs/test-reports)")
    ap.add_argument("--crate", default="winunionfs")
    ap.add_argument("--exit-code", type=int, default=None)
    args = ap.parse_args(argv)
    return write_nextest_report(args.source, args.out, args.crate, args.exit_code)


def pytest_main(argv):
    ap = argparse.ArgumentParser(description="write StrictDoc (pytest dialect) JUnit reports")
    ap.add_argument("--results", required=True, help="folder with the <suite>.json files")
    ap.add_argument("--suites", required=True, help="comma-separated suites that ran (unit is ignored)")
    ap.add_argument("--out", required=True, help="folder for <report>.pytest.junit.xml (docs/test-reports)")
    args = ap.parse_args(argv)
    ran = [s.strip() for s in args.suites.split(",") if s.strip()]
    rc = 0
    for name, (_module, members) in REPORT_GROUPS.items():
        suites = [s for s in members if s in ran]
        if not suites:
            continue
        problems = write_pytest_report(name, args.out, args.results, suites)
        if problems:
            rc = 1
            print(f"{name}.pytest.junit.xml not written:")
            for p in problems:
                print("  " + p)
    return rc


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "pytest":
        return pytest_main(sys.argv[2:])
    if len(sys.argv) > 1 and sys.argv[1] == "nextest":
        return nextest_main(sys.argv[2:])
    ap = argparse.ArgumentParser(description="convert suite output into the common result files")
    ap.add_argument("kind", choices=("battery", "checks", "unit"))
    ap.add_argument("source")
    ap.add_argument("--suite", required=True)
    ap.add_argument("--out", required=True, help="folder for <suite>.json and <suite>.junit.xml")
    ap.add_argument("--exit-code", type=int, default=None, help="unit only: exit code of cargo test")
    args = ap.parse_args()
    if args.kind == "battery":
        checks = from_battery(args.source)
    elif args.kind == "checks":
        checks = from_checks(args.source)
    else:
        checks = from_unit(args.source, args.exit_code)
    return finish(args.suite, args.source, checks, args.out)


if __name__ == "__main__":
    sys.exit(main())
