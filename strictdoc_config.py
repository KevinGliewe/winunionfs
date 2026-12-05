"""
StrictDoc project configuration for WinUnionFs.

StrictDoc 0.33.0 reads this file (strictdoc_config.py) from the folder that is
given to "strictdoc export" or "strictdoc server". The older strictdoc.toml
format is deprecated in this version: it prints a warning and cannot declare
grammar aliases. So this project uses the Python format.

Paths are relative to the repository root. Run StrictDoc through
tools\\docs.ps1 or tools\\progress.py; both pass the repository root.
"""

from strictdoc.core.project_config import ProjectConfig


def create_config() -> ProjectConfig:
    return ProjectConfig(
        project_title="WinUnionFs requirements and progress",
        project_features=[
            # Stable screens: document table, traceability, deep traceability.
            "TABLE_SCREEN",
            "TRACEABILITY_SCREEN",
            "DEEP_TRACEABILITY_SCREEN",
            # Search screen of the web server (query language: see docs/DEVELOPMENT.md,
            # section "Requirements and progress", and docs/04_milestones.sdoc).
            "SEARCH",
            # Statistics screen; it uses the generator named below, which
            # adds status counts per milestone.
            "PROJECT_STATISTICS_SCREEN",
            # Coverage matrix of requirements and their relations.
            "TRACEABILITY_MATRIX_SCREEN",
            # Links from requirements to source files and tests (@relation
            # markers in crates/ and tests/, JUnit XML test reports).
            "REQUIREMENT_TO_SOURCE_TRACEABILITY",
        ],
        # Only the documents in docs/ are requirement documents.
        include_doc_paths=[
            "/docs/**",
        ],
        exclude_doc_paths=[
            "/.venv/**",
            "/.work/**",
            "/target/**",
            "/output/**",
        ],
        # Source files that may carry @relation markers: the Rust code, the
        # Python system tests, the repository scripts and the workspace
        # Cargo.toml (its lint settings enforce REQ-CODE-01 and REQ-CODE-02).
        include_source_paths=[
            "/Cargo.toml",
            "/crates/**.rs",
            "/tests/**.py",
            "/tools/**.py",
            "/tools/**.ps1",
            # The installer at the root and the CI workflow (release and install
            # requirements).
            "/install.ps1",
            "/uninstall.ps1",
            "/.github/workflows/*.yml",
        ],
        exclude_source_paths=[
            "/.venv/**",
            "/.work/**",
            "/target/**",
            "/output/**",
            "**/target/**",
        ],
        statistics_generator=(
            "tools.strictdoc.progress_statistics.ProgressByMilestoneGenerator"
        ),
        # The web server listens on this computer only.
        server_host="127.0.0.1",
        server_port=5111,
    )
