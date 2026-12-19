#!/usr/bin/env python3
"""Decide whether a tested main push needs an automatic IPA release."""

import os
from pathlib import Path
import re
import subprocess
import sys


SHA = re.compile(r"[0-9a-f]{40}")
NON_APP_DIRECTORIES = (
    "Documentation/",
    "docs/",
    "Scripts/",
    ".github/",
    ".gitlab/",
    ".agents/",
    ".claude/",
    "App Store Media/",
    "CloudNowTests/",
    "CloudNowUITests/",
)
NON_APP_FILES = {
    "README.md",
    "CONTRIBUTING.md",
    "AGENTS.md",
    "CLAUDE.md",
    "LICENSE",
    "index.html",
    "privacy.html",
    ".gitlab-ci.yml",
    ".gitlab-ci.yaml",
    ".gitignore",
    ".git-blame-ignore-revs",
    ".pre-commit-config.yaml",
    ".swiftformat",
    ".swiftlint.yml",
    "skills-lock.json",
    "Local.xcconfig.example",
    "CloudNow.xctestplan",
}


def requires_release(paths):
    return any(path not in NON_APP_FILES and not path.startswith(NON_APP_DIRECTORIES) for path in paths)


def git(*args, cwd=None):
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True).stdout


def classify_push(range_file, expected_head, *, cwd=None):
    """Return a release decision and summary using the exact main push range."""
    try:
        before, head = Path(range_file).read_text(encoding="ascii").splitlines()
        if not SHA.fullmatch(before) or not SHA.fullmatch(head) or before == "0" * 40:
            return True, "Release required: invalid main push range."
        if head != expected_head or git("rev-parse", "--verify", "HEAD", cwd=cwd).strip() != head.encode("ascii"):
            return True, "Release required: push range does not match the tested commit."
        if git("cat-file", "-t", before, cwd=cwd).strip() != b"commit":
            return True, "Release required: main push base is not a commit."

        changed = git(
            "diff", "--name-only", "--no-renames", "-z", "--no-relative",
            "--no-ext-diff", "--ignore-submodules=none", before, head, "--", cwd=cwd,
        )
        if changed and not changed.endswith(b"\0"):
            return True, "Release required: incomplete push diff."
        paths = [os.fsdecode(path) for path in changed[:-1].split(b"\0")] if changed else []
    except (OSError, ValueError, subprocess.SubprocessError):
        return True, "Release required: unable to determine the complete main push diff."

    if requires_release(paths):
        return True, "Release required: app or unclassified files changed."
    return False, f"IPA release skipped: {len(paths)} changed paths do not affect the app build."


def main(args):
    if len(args) == 2:
        required, summary = classify_push(*args)
    else:
        required, summary = True, "Release required: missing main push range or tested commit."

    result = f"release_required={'true' if required else 'false'}"
    print(summary)
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with Path(output).open("a", encoding="utf-8") as file:
            file.write(f"{result}\n")
    else:
        print(result)

    step_summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if step_summary:
        try:
            with Path(step_summary).open("a", encoding="utf-8") as file:
                file.write(f"{summary}\n")
        except OSError:
            print("Unable to write the workflow summary.", file=sys.stderr)


if __name__ == "__main__":
    main(sys.argv[1:])
