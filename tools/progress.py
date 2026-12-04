"""
Print the progress of the WinUnionFs requirements and check the tracking rules.

Run it with the Python of the StrictDoc environment:

    .venv\\Scripts\\python.exe tools\\progress.py            (report)
    .venv\\Scripts\\python.exe tools\\progress.py --check    (report + rules)

The report shows the status counts in total and per milestone, the counts
below each goal, and the open items (status Backlog or In progress).

--check exits with code 1 when a rule is broken. The rules are:

- every UID is unique;
- every requirement has a STATUS, a MILESTONE and a Parent relation, and each
  parent exists;
- "Not planned" has a reason in COMMENT or RATIONALE;
- with --require-test-links: "Verified" needs at least one linked test (a
  @relation marker in tests/ or a JUnit report, or a marker on a Rust unit
  test function that a JUnit result points to);
- with --require-source-links: "Implemented" and "Verified" need at least one
  linked source location (a @relation marker or File relation in crates/ or
  tools/).

- with --require-passing-tests: "Verified" needs a PASSED JUnit XML test
  result for every linked test function, and none of the results may be
  FAILED. A linked test without a result (it did not run, or it was skipped)
  breaks the rule.

Requirements that an automated check enforces instead of a test (a lint, a
build rule): the VERIFICATION field names the check on a line
"Automated check: NAME[, NAME]". The known names are build, lint, docs,
system, install and licenses (see CHECKS in tools\\strictdoc\\progress_model.py). Such a requirement
may be "Verified" without a linked test. Then --require-test-links demands a
linked source location instead (the place that enforces the rule, for example
the lint setting in Cargo.toml), and --require-passing-tests demands that each
named check is listed in --checks-passed. tools\\check.ps1 passes the checks
that it ran successfully in the same call, so a check counts only when it ran.
progress.py itself cannot see whether the checks ran: --checks-passed is
trusted input, and no file records the checks of an earlier call.

The test reports in docs\\test-reports are not checked for their age. A report
of a suite that did not run in the last call of tools\\test.ps1 stays as it
was, so run tools\\check.ps1 -System (all suites) before you trust
--require-passing-tests.

The link rules are off by default. --strict turns on the two link rules.

Test results: StrictDoc reads pytest JUnit XML files named
*.pytest.junit.xml (and *.nextest.junit.xml in the layout of cargo-nextest;
tools\\test.ps1 writes unit.nextest.junit.xml from the output of cargo test) that lie in
docs\\test-reports. Git ignores that folder's content. A result counts for a
requirement when the requirement and the result point to the same test
function (the requirement through an @relation marker in the test's
docstring).

The data comes from StrictDoc's own API (the traceability index that the HTML
export also uses), not from parsing the .sdoc text.

Exit codes: 0 = fine, 1 = a rule is broken (--check), 2 = StrictDoc could not
read the documents (for example an unknown STATUS or MILESTONE value, a UID
that is used twice, or a parent that does not exist; StrictDoc itself refuses
these, and its message is shown).
"""

import argparse
import contextlib
import io
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "tools", "strictdoc"))

import progress_model as pm  # noqa: E402


def build_index():  # noqa: ANN201
    from strictdoc import __version__  # noqa: PLC0415
    from strictdoc.api import (  # noqa: PLC0415
        DocumentTreeError,
        Parallelizer,
        ProjectConfigLoader,
        TraceabilityIndexBuilder,
    )

    log = io.StringIO()
    try:
        with contextlib.redirect_stdout(log):
            config = ProjectConfigLoader.load(ROOT)
            config.source_root_path = ROOT
            config.dir_for_sdoc_cache = os.path.join(
                ROOT, ".work", "strictdoc-cache", __version__
            )
            # The traceability index needs an HTML root, but nothing is
            # written there.
            config.export_output_html_root = os.path.join(
                ROOT, ".work", "docs", "html"
            )
            parallelizer = Parallelizer.create(False)
            index = TraceabilityIndexBuilder.create(
                project_config=config, parallelizer=parallelizer
            )
    except DocumentTreeError as error:
        sys.stderr.write(log.getvalue())
        sys.stderr.write(error.to_print_message() + "\n")
        sys.exit(2)
    except SystemExit:
        # StrictDoc prints a parse error (for example an unknown STATUS value or a
        # duplicate UID) to stdout, which is captured here, and then calls sys.exit(1).
        # Show its message and use the exit code for "could not read the documents".
        sys.stderr.write(log.getvalue())
        sys.stderr.write("StrictDoc could not read the documents (see the message above).\n")
        sys.exit(2)
    except Exception as error:  # noqa: BLE001
        sys.stderr.write(log.getvalue())
        sys.stderr.write(f"StrictDoc could not read the documents: {type(error).__name__}: {error}\n")
        sys.exit(2)

    # StrictDoc prints its progress to stdout. Pass on only the lines that
    # look like warnings or errors.
    for line in log.getvalue().splitlines():
        low = line.lower()
        if "warning" in low or "error" in low:
            sys.stderr.write("strictdoc: " + line + "\n")
    return index


def table(counts: dict) -> str:
    parts = [f"{status}: {counts[status]}" for status in pm.STATUSES]
    if counts.get("(missing)"):
        parts.append(f"STATUS missing: {counts['(missing)']}")
    total = sum(counts.values())
    return f"{total:3d} total | " + " | ".join(parts)


def report(project: pm.Project) -> None:
    print("WinUnionFs requirements and progress")
    print("=" * 36)
    print(f"Goals: {len(project.goals)}   Requirements: {len(project.requirements)}")
    print()
    print("All requirements")
    print("  " + table(project.count()))
    print()
    print("Per milestone")
    for milestone in pm.MILESTONES:
        name = f"{milestone} {pm.MILESTONE_TITLES[milestone]}"
        print(f"  {name:<24} " + table(project.count(milestone)))
    print()
    print("Below each goal (all levels)")
    rollup = pm.goal_rollup(project)
    for goal in project.goals:
        counts = rollup[goal.uid]
        text = ", ".join(
            f"{status} {counts[status]}" for status in pm.STATUSES if counts[status]
        )
        print(f"  {goal.uid:<4} {goal.title:<45} {text or 'none'}")
    print()
    open_items = project.open_items()
    print(f"Open items ({len(open_items)}, status Backlog or In progress)")
    for item in sorted(open_items, key=lambda i: (i.milestone or "", i.uid)):
        print(f"  {item.milestone}  {item.uid:<11} {item.status:<12} {item.title}")
    not_planned = [r for r in project.requirements if r.status == "Not planned"]
    if not_planned:
        print()
        print("Not planned")
        for item in not_planned:
            print(f"  {item.milestone}  {item.uid:<11} {item.title}")
    print()
    linked_src = sum(1 for r in project.requirements if r.source_links)
    linked_test = sum(1 for r in project.requirements if r.test_links)
    with_results = sum(1 for r in project.requirements if r.test_results)
    passing = sum(
        1 for r in project.requirements if r.test_results and not r.failed_tests()
        and any(status == "PASSED" for _, status in r.test_results)
    )
    all_passing = sum(
        1 for r in project.requirements if r.test_functions and not r.failed_tests()
        and not r.tests_without_pass()
    )
    print(
        f"Links: {linked_src} requirement(s) with a source location, "
        f"{linked_test} with a test, {with_results} with a JUnit test result "
        f"({passing} with a passing result and no failed one, {all_passing} with a "
        "passing result for every linked test)"
    )
    by_check = [r for r in project.requirements if r.checks]
    if by_check:
        print()
        print("Proven by an automated check (VERIFICATION 'Automated check: ...')")
        for item in by_check:
            print(f"  {item.uid:<11} {item.status:<12} {', '.join(item.checks)}")
    failing = [r for r in project.requirements if r.failed_tests()]
    if failing:
        print()
        print("Requirements with failed tests")
        for item in failing:
            print(f"  {item.uid:<11} {item.status:<12} " + ", ".join(item.failed_tests()))


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Progress report and rule check of the WinUnionFs requirements."
    )
    parser.add_argument("--check", action="store_true", help="check the rules; exit 1 when one is broken")
    parser.add_argument("--require-test-links", action="store_true", help="'Verified' needs a linked test")
    parser.add_argument("--require-source-links", action="store_true", help="'Implemented'/'Verified' need a linked source location")
    parser.add_argument(
        "--require-passing-tests",
        action="store_true",
        help="'Verified' needs a JUnit test result of a linked test, and none of them may fail",
    )
    parser.add_argument(
        "--checks-passed",
        default="",
        metavar="NAMES",
        help="comma-separated automated checks that passed in this run ("
        + ", ".join(pm.CHECKS) + "); used with --require-passing-tests",
    )
    parser.add_argument("--strict", action="store_true", help="both link rules")
    parser.add_argument("--quiet", action="store_true", help="with --check: print only problems")
    args = parser.parse_args()

    index = build_index()
    project = pm.collect(index)
    if not args.quiet:
        report(project)

    if not args.check:
        return 0

    need_tests = args.require_test_links or args.strict
    need_source = args.require_source_links or args.strict
    need_results = args.require_passing_tests
    checks_passed = {n.strip() for n in args.checks_passed.split(",") if n.strip()}
    unknown = sorted(checks_passed - set(pm.CHECKS))
    if unknown:
        parser.error("unknown check name(s) in --checks-passed: " + ", ".join(unknown))
    problems = pm.check(
        project,
        require_test_links=need_tests,
        require_source_links=need_source,
        require_passing_tests=need_results,
        checks_passed=checks_passed,
    )
    rules = "basic rules"
    extra = []
    if need_tests:
        extra.append("test links")
    if need_source:
        extra.append("source links")
    if need_results:
        extra.append("passing test results")
        extra.append("checks passed: " + (", ".join(sorted(checks_passed)) or "none"))
    if extra:
        rules += " + " + " + ".join(extra)
    print()
    if problems:
        print(f"CHECK FAILED ({rules}): {len(problems)} problem(s)")
        for problem in problems:
            print("  " + problem)
        return 1
    print(f"CHECK PASSED ({rules})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
