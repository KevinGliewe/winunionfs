#!/usr/bin/env python3
r"""Turn the raw output of one test suite into the common result files.

    python results.py battery <battery.json>      --suite NAME --out <dir>
    python results.py checks  <raw-checks.json>   --suite NAME --out <dir>
    python results.py unit    <cargo-test-output> --suite NAME --out <dir> [--exit-code N]

It writes <dir>\<NAME>.json and <dir>\<NAME>.junit.xml and prints one summary line.
Exit code: 0 when every failed check is on the expected-failures list, 1 otherwise.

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


def check(cid, title, status, detail="", seconds=None):
    status = status.upper()
    if status not in STATUSES:
        status = "ERROR"
    return {"id": cid, "title": title, "status": status, "detail": detail, "seconds": seconds}


def from_battery(path):
    with open(path, encoding="utf-8") as f:
        doc = json.load(f)
    return [check(t["id"], t["title"], t["result"], t.get("detail", ""), t.get("seconds")) for t in doc["tests"]]


def from_checks(path):
    with open(path, encoding="utf-8") as f:
        doc = json.load(f)
    return [check(c["id"], c["title"], c["status"], c.get("detail", ""), c.get("seconds")) for c in doc["checks"]]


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


def main():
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
