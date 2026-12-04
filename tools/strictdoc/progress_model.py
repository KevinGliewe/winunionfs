"""
Progress data of the WinUnionFs requirements, read through StrictDoc's API.

Both tools\\progress.py (text report and rule check) and the statistics
screen of the HTML export (progress_statistics.py) use this module, so both
show the same numbers.

The data comes from StrictDoc's traceability index. That is the same object
that StrictDoc builds for its HTML export. It holds the parsed documents, the
Parent relations and the links to source files (@relation markers in the code
and in the tests, and File relations in the documents).
"""

import re
from dataclasses import dataclass, field
from typing import Dict, Iterable, List, Optional, Set, Tuple

STATUSES: List[str] = [
    "Backlog",
    "In progress",
    "Implemented",
    "Verified",
    "Not planned",
]
OPEN_STATUSES = {"Backlog", "In progress"}
MILESTONES: List[str] = ["M0", "M1", "M2", "M3", "M4", "M5"]
MILESTONE_TITLES: Dict[str, str] = {
    "M0": "Foundation",
    "M1": "Crash consistency",
    "M2": "WinFsp crate gaps",
    "M3": "Speed and benchmarks",
    "M4": "Features",
    "M5": "Release",
}

# Where a linked file lives decides what it counts as. The root Cargo.toml holds the workspace
# lint settings, which enforce some requirements.
SOURCE_PREFIXES = ("crates/", "tools/", "Cargo.toml", "install.ps1", "uninstall.ps1", ".github/workflows/")
TEST_PREFIXES = ("tests/",)

# Automated checks that are not tests. A requirement names them in its VERIFICATION field with
# a line "Automated check: NAME[, NAME]". Such a requirement may be "Verified" without a linked
# test: it needs a linked source location (the place that enforces it, for example the lint
# setting), and with --require-passing-tests each named check must be reported as passed in
# this run (tools\progress.py --checks-passed NAME,...; tools\check.ps1 does that for the
# checks it ran successfully).
CHECKS: Dict[str, str] = {
    "build": "tools\\build.ps1 (release build) with no warning in its output",
    "lint": "tools\\build.ps1 -Check (rustfmt check, clippy on all targets, warnings are errors)",
    "docs": "tools\\docs.ps1 (StrictDoc export without warnings)",
    "system": "tools\\test.ps1 -Suite all (all system suites, no unexpected failure)",
    "install": "tests\\install\\run.ps1 (package and installer tests in both PowerShell versions)",
    "licenses": "tools\\licenses.ps1 -Check (THIRD-PARTY-LICENSES.txt is the same as a new one)",
}
_CHECK_LINE = re.compile(r"Automated check:\s*([a-z]+(?:\s*,\s*[a-z]+)*)")


@dataclass
class Item:
    """One GOAL or REQUIREMENT node."""

    node_type: str
    uid: str
    title: str
    document: str
    status: Optional[str] = None
    milestone: Optional[str] = None
    has_comment: bool = False
    has_rationale: bool = False
    # Names from "Automated check: ..." lines of the VERIFICATION field.
    checks: List[str] = field(default_factory=list)
    parents: List[str] = field(default_factory=list)
    source_links: List[str] = field(default_factory=list)
    test_links: List[str] = field(default_factory=list)
    # (test result UID, PASSED/FAILED/SKIPPED) from JUnit XML reports.
    test_results: List[Tuple[str, str]] = field(default_factory=list)
    # The linked test functions as (path, first line, last line), and the results of each one.
    test_functions: List[Tuple[str, int, int]] = field(default_factory=list)
    results_by_test: Dict[Tuple[str, int, int], List[Tuple[str, str]]] = field(default_factory=dict)

    def failed_tests(self) -> List[str]:
        return [uid for uid, status in self.test_results if status == "FAILED"]

    def tests_without_pass(self) -> List[str]:
        """The linked test functions that have no PASSED result (named by result UID or by
        file and line)."""
        missing = []
        for key in self.test_functions:
            results = self.results_by_test.get(key, [])
            if not any(status == "PASSED" for _, status in results):
                missing.append(results[0][0] if results else f"{key[0]}:{key[1]}")
        return missing


@dataclass
class Project:
    goals: List[Item] = field(default_factory=list)
    requirements: List[Item] = field(default_factory=list)
    duplicate_uids: List[str] = field(default_factory=list)

    def count(
        self, milestone: Optional[str] = None
    ) -> Dict[str, int]:
        result = {status: 0 for status in STATUSES}
        result["(missing)"] = 0
        for item in self.requirements:
            if milestone is not None and item.milestone != milestone:
                continue
            key = item.status if item.status in result else "(missing)"
            result[key] += 1
        return result

    def open_items(self) -> List[Item]:
        return [r for r in self.requirements if r.status in OPEN_STATUSES]


def _field(node, name: str) -> Optional[str]:  # noqa: ANN001
    value = node.get_meta_field_value_by_title(name)
    if value is not None:
        return value.strip()
    fields = node.ordered_fields_lookup.get(name)
    if fields:
        return fields[0].get_text_value().strip()
    return None


def _classify(paths: Iterable[str], item: Item) -> None:
    for path in paths:
        posix = path.replace("\\", "/")
        if posix.startswith(TEST_PREFIXES) or posix.endswith(".junit.xml"):
            item.test_links.append(posix)
        elif posix.startswith(SOURCE_PREFIXES):
            item.source_links.append(posix)


_REPO_ROOT = __import__("pathlib").Path(__file__).resolve().parents[2]
_FN_LINE = re.compile(r"^\s*(pub(\([^)]*\))?\s+)?(async\s+)?(unsafe\s+)?fn\s")


def is_rust_test_function(lines: List[str], begin: int, end: int) -> bool:
    """True when the function in lines[begin..end] (1-based, as StrictDoc gives the range of a
    marked function) carries a #[test] attribute. The range can start at the doc comment, so
    the attributes are read from the `fn` line upwards, over attributes and comments only."""
    fn_line = next((i for i in range(begin - 1, min(end, len(lines))) if _FN_LINE.match(lines[i])), None)
    if fn_line is None:
        return False
    i = fn_line - 1
    while i >= 0:
        s = lines[i].strip()
        if s in ("#[test]", "#[::core::prelude::v1::test]"):
            return True
        if not (s.startswith("#[") or s.startswith("//")):
            return False
        i -= 1
    return False


def _is_rust_unit_test(key: Tuple[str, int, int]) -> bool:
    path, begin, end = key
    if not path.endswith(".rs"):
        return False
    try:
        lines = (_REPO_ROOT / path).read_text(encoding="utf-8").splitlines()
    except OSError:
        return False
    return is_rust_test_function(lines, begin, end)


def _marker_ranges(file_index, node) -> List[Tuple[str, int, int]]:  # noqa: ANN001
    """(path, first line, last line) of every function or range marker."""
    result = []
    for path, markers in file_index.get_requirement_file_links(node):
        for marker in markers:
            begin = getattr(marker, "ng_range_line_begin", None)
            end = getattr(marker, "ng_range_line_end", None)
            if begin is not None and end is not None:
                result.append((path.replace("\\", "/"), begin, end))
    return result


def _test_results_by_range(
    traceability_index, file_index  # noqa: ANN001
) -> Dict[Tuple[str, int, int], List[Tuple[str, str]]]:
    """
    Index the TEST_RESULT nodes of JUnit XML reports by the test function
    they point to. StrictDoc links a test result to a test function, and a
    requirement to the same function through its @relation marker; the
    shared (file, line range) joins the two.
    """
    from strictdoc.api import SDocDocumentIterator, SDocNode  # noqa: PLC0415

    by_range: Dict[Tuple[str, int, int], List[Tuple[str, str]]] = {}
    for document in traceability_index.document_tree.document_list:
        for node, _ in SDocDocumentIterator(document).all_content(
            print_fragments=False
        ):
            if not isinstance(node, SDocNode) or node.node_type != "TEST_RESULT":
                continue
            status = _field(node, "STATUS") or "?"
            for key in _marker_ranges(file_index, node):
                by_range.setdefault(key, []).append(
                    (node.reserved_uid or "?", status)
                )
    return by_range


def collect(traceability_index) -> Project:  # noqa: ANN001
    """Read all GOAL and REQUIREMENT nodes from a built traceability index."""
    # Imported here so that this module can be imported without StrictDoc
    # (for example by a syntax check).
    from strictdoc.api import SDocDocumentIterator, SDocNode  # noqa: PLC0415

    project = Project()
    seen: Dict[str, int] = {}
    file_index = traceability_index.get_file_traceability_index()
    results_by_range = _test_results_by_range(traceability_index, file_index)

    for document in traceability_index.document_tree.document_list:
        iterator = SDocDocumentIterator(document)
        for node, _ in iterator.all_content(print_fragments=False):
            if not isinstance(node, SDocNode):
                continue
            if node.node_type not in ("GOAL", "REQUIREMENT"):
                continue
            uid = node.reserved_uid or "(no UID)"
            seen[uid] = seen.get(uid, 0) + 1
            item = Item(
                node_type=node.node_type,
                uid=uid,
                title=node.reserved_title or "",
                document=document.title,
                status=_field(node, "STATUS"),
                milestone=_field(node, "MILESTONE"),
                has_comment=bool(_field(node, "COMMENT")),
                has_rationale=bool(_field(node, "RATIONALE")),
                checks=verification_checks(_field(node, "VERIFICATION") or ""),
            )
            item.parents = [
                p.reserved_uid or "?"
                for p in traceability_index.get_parent_requirements(node)
            ]
            paths = file_index.map_reqs_uids_to_paths.get(uid, [])
            _classify(paths, item)
            ranges = _marker_ranges(file_index, node)
            # A Rust unit test lives next to the code in crates/, so its path does not say that
            # it is a test. A marked function with a #[test] attribute is a test function, also
            # when no JUnit result points to it (then it is a linked test without a result); a
            # marked function that a JUnit result points to is one too, wherever it is.
            unit_tests = [
                k for k in ranges if not k[0].startswith(TEST_PREFIXES) and (k in results_by_range or _is_rust_unit_test(k))
            ]
            for key in unit_tests:
                item.test_links.append(f"{key[0]}:{key[1]}")
            if item.test_links:
                for key in ranges:
                    is_test = key[0].startswith(TEST_PREFIXES) or key in unit_tests
                    if not is_test or key in item.results_by_test:
                        continue
                    results = results_by_range.get(key, [])
                    item.test_functions.append(key)
                    item.results_by_test[key] = results
                    item.test_results.extend(results)
            if node.node_type == "GOAL":
                project.goals.append(item)
            else:
                project.requirements.append(item)

    project.duplicate_uids = sorted(u for u, n in seen.items() if n > 1)
    return project


def verification_checks(text: str) -> List[str]:
    """The check names of all "Automated check: a, b" lines in a VERIFICATION text."""
    names: List[str] = []
    for match in _CHECK_LINE.finditer(text):
        for name in match.group(1).split(","):
            name = name.strip()
            if name and name not in names:
                names.append(name)
    return names


def check(
    project: Project,
    *,
    require_test_links: bool,
    require_source_links: bool,
    require_passing_tests: bool = False,
    checks_passed: Optional[Set[str]] = None,
) -> List[str]:
    """Return a list of broken rules; an empty list means all rules hold.

    A "Verified" requirement is proven either by tests (a linked test, and with
    require_passing_tests a PASSED JUnit result for every linked test function and no failed
    result) or by the automated checks named in its VERIFICATION field (a linked source
    location, and with require_passing_tests every named check in checks_passed).

    checks_passed is trusted input: nothing here can tell whether the caller really ran the
    checks. tools\\check.ps1 passes only the checks that it ran successfully in the same call.
    """
    passed = checks_passed or set()
    problems: List[str] = []
    for uid in project.duplicate_uids:
        problems.append(f"{uid}: UID is used more than once")
    known = {i.uid for i in project.goals} | {
        i.uid for i in project.requirements
    }
    for req in project.requirements:
        where = f"{req.uid} ({req.document})"
        if req.uid == "(no UID)":
            problems.append(f"requirement '{req.title}' has no UID")
        if req.status not in STATUSES:
            problems.append(f"{where}: STATUS missing or unknown: {req.status}")
        if req.milestone not in MILESTONES:
            problems.append(
                f"{where}: MILESTONE missing or unknown: {req.milestone}"
            )
        if not req.parents:
            problems.append(f"{where}: no Parent relation")
        for parent in req.parents:
            if parent not in known:
                problems.append(f"{where}: parent {parent} is not a goal or requirement")
        if req.status == "Not planned" and not (req.has_comment or req.has_rationale):
            problems.append(f"{where}: 'Not planned' needs a reason in COMMENT or RATIONALE")
        for name in req.checks:
            if name not in CHECKS:
                problems.append(f"{where}: unknown automated check '{name}' (known: {', '.join(CHECKS)})")
        by_check = req.status == "Verified" and bool(req.checks)
        if by_check:
            if require_test_links and not req.source_links:
                problems.append(
                    f"{where}: 'Verified' by automated check but no linked source location "
                    "(the place that enforces it)"
                )
            if require_passing_tests:
                missing = [n for n in req.checks if n not in passed]
                if missing:
                    problems.append(
                        f"{where}: 'Verified' by automated check, but not reported as passed: "
                        + ", ".join(missing)
                    )
                if req.failed_tests():
                    problems.append(
                        f"{where}: 'Verified' but test(s) failed: " + ", ".join(req.failed_tests())
                    )
        if require_test_links and req.status == "Verified" and not by_check and not req.test_links:
            problems.append(f"{where}: 'Verified' but no linked test")
        if require_passing_tests and req.status == "Verified" and not by_check:
            if not req.test_results:
                problems.append(f"{where}: 'Verified' but no test result in a JUnit report")
            elif req.failed_tests():
                problems.append(
                    f"{where}: 'Verified' but test(s) failed: "
                    + ", ".join(req.failed_tests())
                )
            # Every linked test must have passed, not just one of them: a test that did not run
            # (no result) or was skipped proves nothing.
            without_pass = req.tests_without_pass()
            if without_pass and req.test_results:
                problems.append(
                    f"{where}: 'Verified' but linked test(s) without a passing result: "
                    + ", ".join(without_pass)
                )
        if (
            require_source_links
            and req.status in ("Implemented", "Verified")
            and not req.source_links
        ):
            problems.append(
                f"{where}: '{req.status}' but no linked source location"
            )
    return problems


def goal_rollup(project: Project) -> Dict[str, Dict[str, int]]:
    """Status counts of all requirements below each goal (any depth)."""
    children: Dict[str, List[Item]] = {}
    for req in project.requirements:
        for parent in req.parents:
            children.setdefault(parent, []).append(req)

    rollup: Dict[str, Dict[str, int]] = {}
    for goal in project.goals:
        counts = {status: 0 for status in STATUSES}
        stack = list(children.get(goal.uid, []))
        visited = set()
        while stack:
            req = stack.pop()
            if req.uid in visited:
                continue
            visited.add(req.uid)
            if req.status in counts:
                counts[req.status] += 1
            stack.extend(children.get(req.uid, []))
        rollup[goal.uid] = counts
    return rollup
