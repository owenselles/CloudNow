#!/usr/bin/env python3
"""Resolve, combine, and recheck the pinned source of a beta release."""

import datetime
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import uuid

from testflight_inputs import BUILD_NUMBER_DESCRIPTION, decode_what_to_test, is_valid_build_number


SHA = re.compile(r"[0-9a-f]{40}")
REPOSITORY_NAME = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")
PROTECTED_PATHS = (".github/workflows/", ".github/actions/", "Scripts/Release/")
PROTECTED_NAMES = {".gitattributes", ".gitmodules", ".lfsconfig"}
SENSITIVE_PATHS = ("Scripts/", ".github/", ".gitlab/", ".agents/", ".claude/")
SENSITIVE_SUFFIXES = (".xcconfig", ".entitlements", ".xcscheme", ".xcfilelist", ".xctestplan",
                      ".sh", ".bash", ".zsh", ".py", ".rb", ".pl")
SENSITIVE_NAMES = {"Package.swift", "Package.resolved", ".gitattributes", ".gitmodules",
                   "Makefile", "CMakeLists.txt", ".gitlab-ci.yml", ".gitlab-ci.yaml"}


class BetaError(Exception):
    pass


def parse_pr_numbers(value):
    parts = [part.strip() for part in value.split(",")]
    if any(not re.fullmatch(r"[1-9][0-9]*", part) for part in parts):
        raise BetaError("Enter one or more positive PR numbers separated by commas.")
    numbers = [int(part) for part in parts]
    if len(set(numbers)) != len(numbers):
        raise BetaError("PR numbers must be unique.")
    return numbers


def api(path, *, paginate=False, params=()):
    command = ["gh", "api", "--method", "GET", "-H", "Accept: application/vnd.github+json"]
    if paginate:
        command.extend(["--paginate", "--slurp", "-F", "per_page=100"])
    command.append(f"repos/{os.environ['GITHUB_REPOSITORY']}/{path}")
    for key, value in params:
        command.extend(["-f", f"{key}={value}"])
    response = subprocess.run(command, capture_output=True, text=True, check=False)
    if response.returncode != 0:
        raise BetaError(f"GitHub API request failed for {path} (exit {response.returncode}).")
    return json.loads(response.stdout)


def base_repository_matches(repo):
    return (
        repo.get("full_name") == os.environ["GITHUB_REPOSITORY"]
        and repo.get("id") == int(os.environ["GITHUB_REPOSITORY_ID"])
    )


def valid_repository(name, repository_id):
    return (
        isinstance(name, str) and REPOSITORY_NAME.fullmatch(name) is not None
        and type(repository_id) is int and repository_id > 0
    )


def is_fork(pr):
    return pr["repository_id"] != int(os.environ["GITHUB_REPOSITORY_ID"])


def read_pr(number):
    pr = api(f"pulls/{number}")
    base = pr.get("base") or {}
    head = pr.get("head") or {}
    repo = head.get("repo") or {}
    if (
        pr.get("number") != number or pr.get("state") != "open"
        or base.get("ref") != "main" or not base_repository_matches(base.get("repo") or {})
    ):
        raise BetaError(f"PR #{number} must be open and target main in this repository.")
    if not valid_repository(repo.get("full_name"), repo.get("id")):
        raise BetaError(f"PR #{number} must have an existing source repository.")
    if not isinstance(head.get("ref"), str) or not head["ref"]:
        raise BetaError(f"PR #{number} has no source branch.")
    if not isinstance(head.get("sha"), str) or not SHA.fullmatch(head["sha"]):
        raise BetaError(f"PR #{number} head does not point to a commit.")
    return {
        "number": number, "branch": head["ref"], "sha": head["sha"],
        "repository": repo["full_name"], "repository_id": repo["id"],
    }, pr["title"]


def successful(check):
    return check["status"] == "completed" and check["conclusion"] == "success"


def workflow_matches_pr(run, pr):
    source = run.get("head_repository") or {}
    if (
        run.get("event") != "pull_request" or run.get("head_sha") != pr["sha"]
        or run.get("head_branch") != pr["branch"]
        or source.get("full_name") != pr["repository"] or source.get("id") != pr["repository_id"]
        or not base_repository_matches(run.get("repository") or {})
    ):
        return False

    associations = run.get("pull_requests")
    # GitHub omits pull request associations for runs from forks.
    if associations == []:
        return is_fork(pr)
    return any(item.get("number") == pr["number"] and (item.get("head") or {}).get("sha") == pr["sha"]
               for item in (associations or []))


def require_workflow_success(pr, workflow, label):
    sha, number = pr["sha"], pr["number"]
    pages = api(
        f"actions/workflows/{workflow}/runs",
        paginate=True,
        params=(("event", "pull_request"), ("head_sha", sha)),
    )
    candidates = [
        run
        for page in pages
        for run in page["workflow_runs"]
        if workflow_matches_pr(run, pr)
    ]
    if not candidates:
        raise BetaError(f"{label} has no run for PR #{number} at {sha}.")
    latest = max(candidates, key=lambda run: (run["run_number"], run["run_attempt"]))
    if not successful(latest):
        raise BetaError(f"{label} has not completed successfully for PR #{number} at {sha}.")


def sensitive_paths(paths):
    return sorted({path for path in paths if (
        path.startswith(SENSITIVE_PATHS) or path.endswith(SENSITIVE_SUFFIXES)
        or ".xcodeproj/" in path or ".xcworkspace/" in path
        or path.rsplit("/", 1)[-1] in SENSITIVE_NAMES
    )})


def check_change_policy(paths, label):
    if any(path.startswith(".github/workflows/") for path in paths):
        raise BetaError(f"{label} changes workflow files, which beta releases do not support.")
    if any(path.startswith(PROTECTED_PATHS) or path.rsplit("/", 1)[-1] in PROTECTED_NAMES for path in paths):
        raise BetaError(f"{label} changes trusted release or CI files, which must be merged before beta release.")
    sensitive = sensitive_paths(paths)
    if sensitive and os.environ.get("REVIEW_SENSITIVE_CHANGES") != "true":
        raise BetaError(f"{label} changes security-sensitive build or CI files: {json.dumps(sensitive)}. "
                        "Review these changes and enable the reviewed sensitive changes input to proceed.")
    return sensitive


def require_pr_checks(pr):
    sha, number = pr["sha"], pr["number"]
    pages = api(f"pulls/{number}/files", paginate=True)
    paths = [file[field] for page in pages for file in page
             for field in ("filename", "previous_filename") if file.get(field)]
    check_change_policy(paths, f"PR #{number}")

    require_workflow_success(pr, "tests.yml", "The PR Tests workflow")
    require_workflow_success(pr, "lint.yml", "The PR Lint workflow")

    pages = api(f"commits/{sha}/check-runs", paginate=True, params=(("filter", "latest"),))
    checks = [check for page in pages for check in page["check_runs"]]
    if not checks:
        raise BetaError(f"No check runs were found for PR #{number} at {sha}.")
    unsuccessful = [
        f"{check['app']['slug']} / {check['name']}: {check['status']} ({check['conclusion']})"
        for check in checks if not successful(check)
    ]
    if unsuccessful:
        raise BetaError(f"PR #{number} has unsuccessful check runs: {', '.join(unsuccessful)}")
    if not any(check["app"]["slug"] == "github-advanced-security" and check["name"] == "CodeQL"
               for check in checks):
        if not is_fork(pr):
            raise BetaError(f"The PR #{number} CodeQL check has not completed successfully.")
        print(f"::notice::Fork PR #{number} has no default CodeQL check. "
              "The combined beta commit will undergo dedicated CodeQL analysis before release.")

    pages = api(f"commits/{sha}/status", paginate=True)
    unsuccessful = [
        f"{status['context']}: {status['state']}"
        for page in pages for status in page["statuses"] if status["state"] != "success"
    ]
    if unsuccessful:
        raise BetaError(f"PR #{number} has unsuccessful commit statuses: {', '.join(unsuccessful)}")


def recheck_prs(prs):
    for expected in prs:
        current, _ = read_pr(expected["number"])
        if current != expected:
            raise BetaError(f"PR #{expected['number']} changed during the beta release. Run the workflow again.")


def validate_manifest(manifest):
    if not isinstance(manifest, dict) or set(manifest) != {"base_sha", "commit_sha", "prs"}:
        raise BetaError("Invalid beta source manifest.")
    for field in ("base_sha", "commit_sha"):
        if not isinstance(manifest[field], str) or not SHA.fullmatch(manifest[field]):
            raise BetaError(f"Invalid {field} in beta source manifest.")
    prs = manifest["prs"]
    if not isinstance(prs, list) or not prs:
        raise BetaError("Invalid PR list in beta source manifest.")
    numbers = []
    for pr in prs:
        if (not isinstance(pr, dict) or set(pr) != {"number", "branch", "sha", "repository", "repository_id"}
                or type(pr["number"]) is not int or pr["number"] < 1
                or not isinstance(pr["branch"], str) or not pr["branch"]
                or not isinstance(pr["sha"], str) or not SHA.fullmatch(pr["sha"])
                or not valid_repository(pr["repository"], pr["repository_id"])):
            raise BetaError("Invalid PR in beta source manifest.")
        numbers.append(pr["number"])
    if len(set(numbers)) != len(numbers):
        raise BetaError("Duplicate PR numbers in beta source manifest.")
    if manifest["base_sha"] != os.environ["GITHUB_SHA"]:
        raise BetaError("Beta base does not match the main commit that dispatched this workflow.")
    if manifest["commit_sha"] != os.environ["SOURCE_SHA"]:
        raise BetaError("Beta commit does not match the selected source SHA.")
    return manifest


def git(*args, check=True):
    command = ["git", "-c", "core.hooksPath=/dev/null", "-c", "submodule.recurse=false",
               "-c", "credential.helper=",
               "-c", "credential.helper=!gh auth git-credential", *args]
    environment = os.environ.copy()
    environment["GIT_LFS_SKIP_SMUDGE"] = "1"
    if args[0] not in {"fetch", "push", "ls-remote"}:
        environment.pop("GH_TOKEN", None)
    result = subprocess.run(command, capture_output=True, text=True, check=False, env=environment)
    if check and result.returncode != 0:
        raise BetaError(f"Git {args[0]} failed: {result.stderr.strip()}")
    return result


def changed_paths(base, head):
    result = git("diff", "--name-only", "--no-ext-diff", "--no-renames", "-z", base, head, "--")
    return [path for path in result.stdout.split("\0") if path]


def combine(base_sha, prs):
    if git("rev-parse", "HEAD").stdout.strip() != base_sha:
        raise BetaError("The checkout does not match the pinned main commit.")
    for pr in prs:
        git("fetch", "--no-tags", "--no-recurse-submodules", "origin", f"refs/pull/{pr['number']}/head")
        if git("rev-parse", "FETCH_HEAD").stdout.strip() != pr["sha"]:
            raise BetaError(f"Fetched commit does not match PR #{pr['number']}.")
        merge_base = git("merge-base", base_sha, pr["sha"]).stdout.strip()
        check_change_policy(changed_paths(merge_base, pr["sha"]), f"PR #{pr['number']}")

    git("config", "user.name", "github-actions[bot]")
    git("config", "user.email", "41898282+github-actions[bot]@users.noreply.github.com")
    for pr in prs:
        result = git("merge", "--no-ff", "--no-edit", "--no-gpg-sign", "--no-verify",
                     pr["sha"], check=False)
        if result.returncode != 0:
            paths = git("diff", "--name-only", "--diff-filter=U").stdout.splitlines()
            git("merge", "--abort", check=False)
            if paths:
                raise BetaError(f"PR #{pr['number']} conflicts with the selected PRs or main: {', '.join(paths)}")
            raise BetaError(f"Could not merge PR #{pr['number']}: {result.stderr.strip()}")
    commit_sha = git("rev-parse", "HEAD").stdout.strip()
    check_change_policy(changed_paths(base_sha, commit_sha), "The combined beta commit")
    return commit_sha


def candidate_ref():
    run_id = os.environ["GITHUB_RUN_ID"]
    if not re.fullmatch(r"[1-9][0-9]*", run_id):
        raise BetaError("Invalid GitHub Actions run ID.")
    return f"refs/heads/feat/beta-{run_id}"


def write_output(name, value):
    delimiter = uuid.uuid4().hex
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        output.write(f"{name}<<{delimiter}\n{value}\n{delimiter}\n")


def resolve():
    numbers = parse_pr_numbers(os.environ["PR_NUMBERS"])
    requested_branch = os.environ.get("REQUESTED_BRANCH", "").removeprefix("refs/heads/")
    if requested_branch and len(numbers) != 1:
        raise BetaError("The optional branch must be omitted when selecting multiple PRs.")
    if not re.fullmatch(r"[0-9]{1,4}\.[0-9]{1,2}(\.[0-9]{1,2})?", os.environ["VERSION"]):
        raise BetaError("Invalid TestFlight version.")
    if not is_valid_build_number(os.environ["BUILD_NUMBER"]):
        raise BetaError(f"Invalid TestFlight build number. {BUILD_NUMBER_DESCRIPTION}")

    base_sha = os.environ["GITHUB_SHA"]
    if not SHA.fullmatch(base_sha):
        raise BetaError("Invalid pinned main commit.")
    prs, titles = [], []
    for number in numbers:
        pr, title = read_pr(number)
        if requested_branch and requested_branch != pr["branch"]:
            raise BetaError(f"PR #{number} uses branch '{pr['branch']}', not '{requested_branch}'.")
        require_pr_checks(pr)
        prs.append(pr)
        titles.append(title)

    recheck_prs(prs)
    commit_sha = combine(base_sha, prs)
    recheck_prs(prs)
    manifest = {"base_sha": base_sha, "commit_sha": commit_sha, "prs": prs}
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        rows = [f"| #{pr['number']} | {pr['repository']} | `{pr['sha']}` |" for pr in prs]
        reviewed = sensitive_paths(changed_paths(base_sha, commit_sha))
        reviewed_json = json.dumps(reviewed).replace("`", "\\u0060")
        with Path(summary).open("a", encoding="utf-8") as file:
            file.write(f"### Combined beta source\n\nBase main: `{base_sha}`\n\n"
                       f"Candidate: `{commit_sha}`\n\n"
                       "| PR | Source repository | Reviewed head commit |\n| --- | --- | --- |\n"
                       + "\n".join(rows) + f"\n\nSensitive build/CI paths in combined diff: `{reviewed_json}`\n")
    date = datetime.datetime.now(datetime.timezone.utc).strftime("%Y.%m.%d")
    tag = f"v{date}-{commit_sha[:7]}-beta.{'.'.join(map(str, numbers))}"
    notes = ["Included pull requests:"]
    for number, title in zip(numbers, titles):
        notes.append(f"#{number} — {title}\nhttps://github.com/{os.environ['GITHUB_REPOSITORY']}/pull/{number}")
    user_notes = decode_what_to_test(os.environ.get("WHAT_TO_TEST", ""))
    if user_notes.strip():
        notes.extend(["", user_notes])

    # Create a unique ref with an explicit nonexistence lease. The ref keeps the
    # combined commit accessible to independent read-only runners until cleanup.
    ref = candidate_ref()
    git("push", f"--force-with-lease={ref}:", "origin", f"{commit_sha}:{ref}")
    write_output("commit_sha", commit_sha)
    write_output("source_manifest", json.dumps(manifest, separators=(",", ":")))
    write_output("tag", tag)
    write_output("what_to_test", "\n".join(notes))


def verify():
    manifest = validate_manifest(json.loads(os.environ["SOURCE_MANIFEST"]))
    recheck_prs(manifest["prs"])


def cleanup():
    manifest = validate_manifest(json.loads(os.environ["SOURCE_MANIFEST"]))
    ref = candidate_ref()
    sha = manifest["commit_sha"]
    # The lease makes cleanup safe if a maintainer has moved the candidate ref.
    if not git("ls-remote", "--heads", "origin", ref).stdout.strip():
        return
    result = git("push", f"--force-with-lease={ref}:{sha}", "origin", f":{ref}", check=False)
    if result.returncode != 0 and git("ls-remote", "--heads", "origin", ref).stdout.strip():
        raise BetaError(f"Could not delete the temporary beta branch: {result.stderr.strip()}")


def main():
    commands = {"resolve": resolve, "verify": verify, "cleanup": cleanup}
    if len(sys.argv) != 2 or sys.argv[1] not in commands:
        raise BetaError("Usage: beta-source.py resolve|verify|cleanup")
    commands[sys.argv[1]]()


if __name__ == "__main__":
    try:
        main()
    except (BetaError, KeyError, TypeError, ValueError) as error:
        print(f"::error::{error}", file=sys.stderr)
        sys.exit(1)
