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

from dataclasses import dataclass, field
from typing import Dict, Iterable, List, Optional, Tuple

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

# Where a linked file lives decides what it counts as.
SOURCE_PREFIXES = ("crates/", "tools/")
TEST_PREFIXES = ("tests/",)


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
    parents: List[str] = field(default_factory=list)
    source_links: List[str] = field(default_factory=list)
    test_links: List[str] = field(default_factory=list)
    # (test result UID, PASSED/FAILED/SKIPPED) from JUnit XML reports.
    test_results: List[Tuple[str, str]] = field(default_factory=list)

    def failed_tests(self) -> List[str]:
        return [uid for uid, status in self.test_results if status == "FAILED"]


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
            )
            item.parents = [
                p.reserved_uid or "?"
                for p in traceability_index.get_parent_requirements(node)
            ]
            paths = file_index.map_reqs_uids_to_paths.get(uid, [])
            _classify(paths, item)
            if item.test_links and results_by_range:
                for key in _marker_ranges(file_index, node):
                    item.test_results.extend(results_by_range.get(key, []))
            if node.node_type == "GOAL":
                project.goals.append(item)
            else:
                project.requirements.append(item)

    project.duplicate_uids = sorted(u for u, n in seen.items() if n > 1)
    return project


def check(
    project: Project,
    *,
    require_test_links: bool,
    require_source_links: bool,
    require_passing_tests: bool = False,
) -> List[str]:
    """Return a list of broken rules; an empty list means all rules hold."""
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
        if require_test_links and req.status == "Verified" and not req.test_links:
            problems.append(f"{where}: 'Verified' but no linked test")
        if require_passing_tests and req.status == "Verified":
            if not req.test_results:
                problems.append(f"{where}: 'Verified' but no test result in a JUnit report")
            elif req.failed_tests():
                problems.append(
                    f"{where}: 'Verified' but test(s) failed: "
                    + ", ".join(req.failed_tests())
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
