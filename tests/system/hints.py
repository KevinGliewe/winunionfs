r"""Short explanations for failures whose cause is usually outside the union (ISSUE-29, ISSUE-30).

    from hints import rename_folder
    rename_folder(src, dst)     # os.rename; on "access denied" the error text names the likely cause

Standard library only.
"""
import os

FOLDER_RENAME_REFUSED = ("likely cause: another program (an editor, an indexer, a virus scanner) had a file or "
                         "folder open below this folder in the upper branch (see ISSUE-29 and ISSUE-30)")

# For "access denied" of a union operation that need not be a folder rename (a create, a delete,
# a copy-up): the crash-window checks get it for each operation.
OPERATION_REFUSED = ("possible cause: another program (an editor, an indexer, a virus scanner) had a file or "
                     "folder open in a branch at this name or below it (see ISSUE-29 and ISSUE-30)")


def explain(err):
    """The text of an OSError; for error 5 (access denied) with the likely cause of a refused
    folder rename added."""
    text = f"{type(err).__name__}: {err}"
    if getattr(err, "winerror", None) == 5:
        text += " -- " + FOLDER_RENAME_REFUSED
    return text


def rename_folder(src, dst):
    """os.rename of a folder. When it fails with error 5 the new PermissionError carries the
    likely cause in its text."""
    try:
        os.rename(src, dst)
    except PermissionError as e:
        if getattr(e, "winerror", None) != 5:
            raise
        raise PermissionError(e.errno, f"{e.strerror} -- {FOLDER_RENAME_REFUSED}", src, 5, dst) from e
