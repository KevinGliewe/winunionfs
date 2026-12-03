"""
Statistics screen of the WinUnionFs requirements (StrictDoc custom generator).

strictdoc_config.py names this class in "statistics_generator". StrictDoc then
calls ProgressByMilestoneGenerator.export() instead of its own generator when
it renders the "Project statistics" screen. The screen shows:

- the status counts of all requirements;
- the status counts per milestone (M0 to M5);
- the status counts below each goal;
- the open items (status Backlog or In progress);
- for each requirement, how many of its linked tests passed in the reports of
  docs\\test-reports (or the automated check it relies on);
- the result of the rule check of tools\\progress.py.

On the web server (tools\\docs.ps1 -Serve) each count links to the search
screen with the matching query. The static HTML export has no search screen,
so the counts have no links there.
"""

from datetime import datetime
from typing import List, Optional, Union

from markupsafe import Markup
from strictdoc.api import (
    GitClient,
    HTMLTemplates,
    LinkRenderer,
    Metric,
    MetricSection,
    ProjectConfig,
    ProjectStatisticsViewObject,
    TraceabilityIndex,
)

from . import progress_model as pm


def _q(project_config: ProjectConfig, query: str) -> Optional[str]:
    if not project_config.is_running_on_server:
        return None
    return "search?q=" + query


class ProgressByMilestoneGenerator:
    @staticmethod
    def export(
        project_config: ProjectConfig,
        traceability_index: TraceabilityIndex,
        link_renderer: LinkRenderer,
        html_templates: HTMLTemplates,
    ) -> Markup:
        project = pm.collect(traceability_index)
        metrics: List[Union[Metric, MetricSection]] = []

        general = MetricSection(name="General information", metrics=[])
        metrics.append(general)
        general.metrics.append(
            Metric(name="Project name", value=project_config.project_title)
        )
        general.metrics.append(
            Metric(
                name="Statistics generation date",
                value=datetime.today().strftime("%Y-%m-%d %H:%M:%S"),
            )
        )
        general.metrics.append(
            Metric(
                name="Git commit",
                value=GitClient().get_commit_hash() or "(no commit yet)",
            )
        )
        general.metrics.append(
            Metric(name="Goals", value=str(len(project.goals)))
        )
        general.metrics.append(
            Metric(
                name="Requirements",
                value=str(len(project.requirements)),
                link=_q(project_config, "node.is_requirement()"),
            )
        )

        def status_section(title: str, milestone: Optional[str]) -> None:
            section = MetricSection(name=title, metrics=[])
            metrics.append(section)
            counts = project.count(milestone)
            total = sum(counts.values())
            done = counts["Verified"] + counts["Implemented"]
            for status in pm.STATUSES:
                query = f'(node.is_requirement() and node["STATUS"] == "{status}")'
                if milestone is not None:
                    query = (
                        "(node.is_requirement() and "
                        f'node["STATUS"] == "{status}" and '
                        f'node["MILESTONE"] == "{milestone}")'
                    )
                section.metrics.append(
                    Metric(
                        name=status,
                        value=str(counts[status]),
                        link=_q(project_config, query),
                    )
                )
            if counts["(missing)"]:
                section.metrics.append(
                    Metric(
                        name="STATUS missing or unknown",
                        value=str(counts["(missing)"]),
                    )
                )
            planned = total - counts["Not planned"]
            section.metrics.append(
                Metric(
                    name="Implemented or Verified (of planned)",
                    value=f"{done} of {planned}",
                )
            )

        status_section("All requirements by status", None)
        for milestone in pm.MILESTONES:
            status_section(
                f"Milestone {milestone} {pm.MILESTONE_TITLES[milestone]}",
                milestone,
            )

        goals = MetricSection(name="Requirements below each goal", metrics=[])
        metrics.append(goals)
        rollup = pm.goal_rollup(project)
        for goal in project.goals:
            counts = rollup[goal.uid]
            text = ", ".join(
                f"{status} {counts[status]}"
                for status in pm.STATUSES
                if counts[status]
            )
            goals.metrics.append(
                Metric(name=f"{goal.uid} {goal.title}", value=text or "none")
            )

        open_section = MetricSection(
            name="Open items (Backlog or In progress)", metrics=[]
        )
        metrics.append(open_section)
        for item in project.open_items():
            open_section.metrics.append(
                Metric(
                    name=f"{item.uid} {item.title}",
                    value=f"{item.status}, {item.milestone}",
                )
            )

        # StrictDoc 0.33.0 shows a test result on the page of the test function and in the
        # test report, but not on the requirement page. This section puts the results of the
        # linked tests next to each requirement.
        results = MetricSection(
            name="Test results of the linked tests (from docs\\test-reports)", metrics=[]
        )
        metrics.append(results)
        for req in project.requirements:
            if req.checks and req.status == "Verified":
                results.metrics.append(
                    Metric(
                        name=f"{req.uid} ({req.status})",
                        value="automated check: " + ", ".join(req.checks),
                    )
                )
                continue
            if not req.test_functions:
                continue
            passed = len(req.test_functions) - len(req.tests_without_pass())
            failed = req.failed_tests()
            text = f"{passed} of {len(req.test_functions)} linked tests passed"
            if failed:
                text += ", FAILED: " + ", ".join(u.rsplit(".", 1)[-1] for u in failed)
            missing = [t for t in req.tests_without_pass() if t not in failed]
            if missing:
                text += ", no passing result: " + ", ".join(t.rsplit(".", 1)[-1] for t in missing)
            results.metrics.append(Metric(name=f"{req.uid} ({req.status})", value=text))

        rules = MetricSection(name="Rule check (tools\\progress.py --check)", metrics=[])
        metrics.append(rules)
        for label, strict in (
            ("Basic rules", False),
            ("With link rules (Verified needs a test, Implemented needs code)", True),
        ):
            problems = pm.check(
                project,
                require_test_links=strict,
                require_source_links=strict,
            )
            rules.metrics.append(
                Metric(
                    name=label,
                    value="pass" if not problems else f"{len(problems)} problem(s)",
                )
            )

        view_object = ProjectStatisticsViewObject(
            traceability_index=traceability_index,
            project_config=project_config,
            link_renderer=link_renderer,
            metrics=metrics,
        )
        return view_object.render_screen(html_templates.jinja_environment())
