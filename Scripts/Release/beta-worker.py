#!/usr/bin/env python3
"""Dispatch the branch-scoped beta worker and verify its immutable artifacts."""

import hashlib
import json
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import sys
import time
import zipfile


REPOSITORY = "owenselles/CloudNow"
REPOSITORY_ID = 1207891965
BOT_ID = 41898282
AUTHORIZED_ACTORS = {"owenselles": "16057141", "aarikmudgal": "29233905"}
WORKFLOW = "beta-worker.yml"
WORKFLOW_PATH = f".github/workflows/{WORKFLOW}"
API_VERSION = "2026-03-10"
JOBS = {"authorize", "tests / tests", "lint / lint", "scan / scan", "build", "handoff"}
REPORT_FILES = {"commit.txt", "codeql-version.json"} | {
    f"{language}{suffix}"
    for language in ("swift", "python", "actions")
    for suffix in (".sarif", "-database.json")
}
ARCHIVE_FILE = "CloudNow.xcarchive.tar.gz"
MANIFEST_NAME = "cloudnow-beta-worker-manifest"
SCAN_NAME = "cloudnow-beta-worker-scan"
ARCHIVE_NAME = "cloudnow-beta-worker-archive"
REPORT_LIMIT = 128 * 1024**2
ARCHIVE_LIMIT = 2 * 1024**3
MANIFEST_LIMIT = 1024**2
WAIT_SECONDS = 150 * 60
POLL_SECONDS = 20
RETRY_DELAY_SECONDS = 60
NO_RUNNER = "The job was not acquired by Runner of type hosted even after multiple attempts"


class WorkerError(Exception):
    pass


class RunnerUnavailable(WorkerError):
    """GitHub could not assign a runner and no validation step failed."""


def identifier(value):
    if not isinstance(value, str) or not re.fullmatch(r"[1-9][0-9]{0,19}", value):
        raise WorkerError("Expected a positive numeric GitHub ID.")
    return int(value)


def commit(value):
    if not isinstance(value, str) or not re.fullmatch(r"[0-9a-f]{40}", value):
        raise WorkerError("Expected a pinned Git commit SHA.")
    return value


def digest(value):
    if not isinstance(value, str) or not re.fullmatch(r"(?:sha256:)?[0-9a-f]{64}", value):
        raise WorkerError("Expected a SHA-256 digest.")
    return value.removeprefix("sha256:")


def sha256_file(path):
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def api_arguments(path, method="GET"):
    return ["gh", "api", "--method", method, "-H", "Accept: application/vnd.github+json",
            "-H", f"X-GitHub-Api-Version: {API_VERSION}", f"repos/{REPOSITORY}/{path}"]


def api(path, method="GET", payload=None):
    command = api_arguments(path, method)
    if payload is not None:
        command.extend(("--input", "-"))
    # Read-only requests may encounter transient API errors. Never retry a dispatch,
    # because a request that completed server-side could have already created a run.
    attempts = 3 if method == "GET" else 1
    for attempt in range(attempts):
        try:
            result = subprocess.run(command, input=json.dumps(payload) if payload is not None else None,
                                    capture_output=True, text=True, timeout=60, check=False)
            if not result.returncode:
                return json.loads(result.stdout) if result.stdout else None
        except subprocess.TimeoutExpired:
            if attempt == attempts - 1:
                raise WorkerError(f"GitHub Actions API request timed out: {method} {path}.") from None
        if attempt + 1 < attempts:
            time.sleep(2)
    raise WorkerError(f"GitHub Actions API request failed: {method} {path} (exit {result.returncode}).")


def api_pages(path, key):
    separator = "&" if "?" in path else "?"
    rows = []
    for page in range(1, 21):
        response = api(f"{path}{separator}per_page=100&page={page}")
        batch = response[key]
        rows.extend(batch)
        if len(batch) < 100:
            if response["total_count"] != len(rows):
                raise WorkerError("GitHub Actions results changed while retrieving the run.")
            return rows
    raise WorkerError("The worker returned too many Actions results.")


def write_output(name, value):
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        print(f"{name}={value}", file=output)


def validate_run(run, run_id, workflow_id, branch, source_sha):
    actor = run.get("actor") or {}
    triggering_actor = run.get("triggering_actor") or {}
    if not (
        run.get("id") == run_id
        and run.get("workflow_id") == workflow_id
        and run.get("head_branch") == branch
        and run.get("head_sha") == source_sha
        and run.get("event") == "workflow_dispatch"
        and run.get("run_attempt") == 1
        and (run.get("repository") or {}).get("id") == REPOSITORY_ID
        and (run.get("head_repository") or {}).get("id") == REPOSITORY_ID
        and actor.get("id") == BOT_ID and actor.get("login") == "github-actions[bot]"
        and triggering_actor.get("id") == BOT_ID
    ):
        raise WorkerError("Dispatched worker identity, branch, commit or attempt does not match the release.")


def runner_unavailable(job):
    # A queued job can also be cancelled by a person. Require GitHub's own
    # allocation error on the unstarted job before dispatching another worker.
    if (job.get("conclusion") not in ("cancelled", "failure")
            or job.get("runner_id") != 0 or job.get("runner_name") != "" or job.get("steps") != []):
        return False
    job_id = identifier(str(job.get("id")))
    annotations = api(f"check-runs/{job_id}/annotations?per_page=100")
    failures = [item.get("message") for item in annotations if item.get("annotation_level") == "failure"]
    return failures == [NO_RUNNER]


def validate_jobs(jobs, conclusion):
    if len(jobs) != len(JOBS) or {job.get("name") for job in jobs} != JOBS:
        raise WorkerError("Dispatched worker did not report the expected validation jobs.")
    if any(job.get("status") != "completed" for job in jobs):
        raise WorkerError("The beta worker reported unfinished validation jobs.")
    failed = {job["name"]: job for job in jobs if job.get("conclusion") != "success"}
    if conclusion == "success" and not failed:
        return
    blocked = failed.keys() - {"handoff"}
    if (conclusion == "failure" and blocked and "authorize" not in blocked
            and failed.get("handoff", {}).get("conclusion") == "skipped"
            and all(runner_unavailable(failed[name]) for name in sorted(blocked))):
        raise RunnerUnavailable(f"GitHub could not assign hosted runners for {', '.join(sorted(blocked))}.")
    details = f" Unsuccessful jobs: {', '.join(sorted(failed))}." if failed else ""
    raise WorkerError(f"Dispatched beta worker did not succeed.{details}")


def validate_artifact(metadata, artifact_id, name, run_id, branch, source_sha, limit, expected_digest=None):
    run = metadata.get("workflow_run") or {}
    if not (
        metadata.get("id") == artifact_id
        and metadata.get("name") == name
        and metadata.get("expired") is False
        and type(metadata.get("size_in_bytes")) is int
        and 0 < metadata["size_in_bytes"] <= limit
        and run.get("id") == run_id
        and run.get("repository_id") == REPOSITORY_ID
        and run.get("head_repository_id") == REPOSITORY_ID
        and run.get("head_branch") == branch
        and run.get("head_sha") == source_sha
    ):
        raise WorkerError("Artifact metadata does not match the expected run, source or artifact name.")
    actual_digest = digest(metadata.get("digest"))
    if expected_digest is not None and actual_digest != digest(expected_digest):
        raise WorkerError("Artifact digest differs from the verified handoff manifest.")
    return actual_digest


def download_zip(artifact_id, path, limit, expected_digest):
    with path.open("xb") as output:
        result = subprocess.run(api_arguments(f"actions/artifacts/{artifact_id}/zip"),
                                stdout=output, stderr=subprocess.PIPE, timeout=600, check=False)
    if result.returncode or path.stat().st_size > limit:
        raise WorkerError("Artifact ZIP download failed or exceeded its size limit.")
    if sha256_file(path) != expected_digest:
        raise WorkerError("Artifact ZIP SHA-256 verification failed.")


def extract_zip(path, directory, filenames, limit):
    directory.mkdir()
    with zipfile.ZipFile(path) as archive:
        files = archive.infolist()
        if len(files) != len(filenames) or {item.filename for item in files} != filenames:
            raise WorkerError("An artifact ZIP contains missing, duplicate or unexpected paths.")
        if any(item.is_dir() or stat.S_IFMT(item.external_attr >> 16) not in (0, stat.S_IFREG)
               for item in files):
            raise WorkerError("Artifact ZIP entries must be regular files.")
        if sum(item.file_size for item in files) > limit:
            raise WorkerError("Artifact ZIP exceeded its uncompressed size limit.")
        for item in files:
            with archive.open(item) as source, (directory / item.filename).open("xb") as output:
                remaining = item.file_size
                while block := source.read(1024 * 1024):
                    remaining -= len(block)
                    if remaining < 0:
                        raise WorkerError("Artifact ZIP file exceeds its stated size.")
                    output.write(block)
                if remaining:
                    raise WorkerError("Artifact ZIP file is truncated.")


def transfer_artifact(artifact_id, name, run_id, branch, source_sha, directory, filenames, limit,
                      expected_digest=None):
    metadata = api(f"actions/artifacts/{artifact_id}")
    actual_digest = validate_artifact(metadata, artifact_id, name, run_id, branch, source_sha, limit,
                                      expected_digest)
    zip_path = directory.with_suffix(".zip")
    download_zip(artifact_id, zip_path, limit, actual_digest)
    try:
        extract_zip(zip_path, directory, filenames, limit)
    finally:
        zip_path.unlink()


def validate_manifest(manifest, parent_id, worker_id, base_sha, source_sha, version, build_number):
    expected = {"parent_run_id": str(parent_id), "worker_run_id": str(worker_id), "base_sha": base_sha,
                "source_sha": source_sha, "version": version, "build_number": build_number}
    if not isinstance(manifest, dict) or set(manifest) != set(expected) | {"archive", "scan"}:
        raise WorkerError("Invalid worker handoff manifest.")
    if any(manifest[key] != value for key, value in expected.items()):
        raise WorkerError("Worker manifest does not describe the selected release.")
    archive = manifest["archive"]
    scan = manifest["scan"]
    if (not isinstance(archive, dict) or set(archive) != {"artifact_id", "artifact_digest", "archive_sha256"}
            or not isinstance(scan, dict) or set(scan) != {"artifact_id", "artifact_digest"}):
        raise WorkerError("Invalid artifact entries in the worker handoff manifest.")
    archive_id, scan_id = identifier(archive["artifact_id"]), identifier(scan["artifact_id"])
    if archive_id == scan_id:
        raise WorkerError("Worker archive and scan artifact IDs must be different.")
    digest(archive["artifact_digest"])
    digest(scan["artifact_digest"])
    digest(archive["archive_sha256"])
    return archive_id, scan_id


def verify_report_commit(directory, source_sha):
    if (directory / "commit.txt").read_text(encoding="utf-8").strip() != source_sha:
        raise WorkerError("CodeQL reports do not match the pinned source commit.")


def unique_json_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise WorkerError("Worker handoff manifest contains duplicate JSON keys.")
        result[key] = value
    return result


def get_worker_workflow_id():
    workflow = api(f"actions/workflows/{WORKFLOW}")
    if workflow.get("path") != WORKFLOW_PATH or workflow.get("state") != "active":
        raise WorkerError("The beta worker workflow is missing or inactive.")
    workflow_id = workflow.get("id")
    if type(workflow_id) is not int or workflow_id < 1:
        raise WorkerError("GitHub did not return a valid beta worker workflow ID.")
    return workflow_id


def cancel_worker(run_id, workflow_id, branch, source_sha):
    run = api(f"actions/runs/{run_id}")
    validate_run(run, run_id, workflow_id, branch, source_sha)
    if run.get("status") != "completed":
        api(f"actions/runs/{run_id}/cancel", "POST")


def wait_for_worker(run_id, workflow_id, branch, source_sha, deadline):
    previous_status = None
    while time.monotonic() < deadline:
        run = api(f"actions/runs/{run_id}")
        validate_run(run, run_id, workflow_id, branch, source_sha)
        status = run.get("status")
        if status != previous_status:
            print(f"Beta worker {run_id} status: {status}", flush=True)
            previous_status = status
        if status == "completed":
            jobs = api_pages(f"actions/runs/{run_id}/attempts/1/jobs", "jobs")
            validate_jobs(jobs, run.get("conclusion"))
            return
        time.sleep(POLL_SECONDS)
    raise WorkerError("Timed out waiting for the dispatched beta worker.")


def verify_handoff(run_id, parent_id, branch, base_sha, source_sha, version, build_number, directory):
    candidates = api_pages(f"actions/runs/{run_id}/artifacts?name={MANIFEST_NAME}", "artifacts")
    if len(candidates) != 1 or candidates[0].get("name") != MANIFEST_NAME:
        raise WorkerError("Expected exactly one immutable worker handoff manifest.")
    manifest_id = identifier(str(candidates[0].get("id")))
    transfer_artifact(manifest_id, MANIFEST_NAME, run_id, branch, source_sha, directory / "manifest",
                      {"manifest.json"}, MANIFEST_LIMIT)
    manifest = json.loads((directory / "manifest" / "manifest.json").read_text(encoding="utf-8"),
                          object_pairs_hook=unique_json_object)
    archive_id, scan_id = validate_manifest(manifest, parent_id, run_id, base_sha, source_sha,
                                            version, build_number)
    if manifest_id in (archive_id, scan_id):
        raise WorkerError("Worker handoff uses conflicting artifact IDs.")

    transfer_artifact(scan_id, SCAN_NAME, run_id, branch, source_sha, directory / "reports",
                      REPORT_FILES, REPORT_LIMIT, manifest["scan"]["artifact_digest"])
    verify_report_commit(directory / "reports", source_sha)
    transfer_artifact(archive_id, ARCHIVE_NAME, run_id, branch, source_sha, directory / "archive",
                      {ARCHIVE_FILE}, ARCHIVE_LIMIT, manifest["archive"]["artifact_digest"])
    archive_digest = sha256_file(directory / "archive" / ARCHIVE_FILE)
    if archive_digest != digest(manifest["archive"]["archive_sha256"]):
        raise WorkerError("Unsigned archive SHA-256 verification failed.")

    write_output("archive_sha256", archive_digest)


def coordinator_context():
    actor = os.environ["GITHUB_ACTOR"]
    if (os.environ["GITHUB_REPOSITORY"] != REPOSITORY
            or os.environ["GITHUB_REPOSITORY_ID"] != str(REPOSITORY_ID)
            or os.environ["GITHUB_REF"] != "refs/heads/main"
            or os.environ["GITHUB_EVENT_NAME"] != "workflow_dispatch"
            or os.environ["GITHUB_WORKFLOW_REF"] != f"{REPOSITORY}/.github/workflows/pr-beta-release.yml@refs/heads/main"
            or os.environ["GITHUB_RUN_ATTEMPT"] != "1"
            or AUTHORIZED_ACTORS.get(actor) != os.environ["GITHUB_ACTOR_ID"]
            or os.environ["GITHUB_TRIGGERING_ACTOR"] != actor):
        raise WorkerError("The worker may only be coordinated by the authorized main release workflow.")
    parent_id = identifier(os.environ["GITHUB_RUN_ID"])
    base_sha = commit(os.environ["GITHUB_SHA"])
    source_sha = commit(os.environ["SOURCE_SHA"])
    return parent_id, f"feat/beta-{parent_id}", base_sha, source_sha


def dispatch_worker(workflow_id, branch, inputs, previous_id):
    ref = api(f"git/ref/heads/{branch}")
    target = ref.get("object") or {}
    if (ref.get("ref") != f"refs/heads/{branch}" or target.get("type") != "commit"
            or target.get("sha") != inputs["source_sha"]):
        raise WorkerError("Temporary integration ref does not match the pinned commit.")
    response = api(f"actions/workflows/{workflow_id}/dispatches", "POST", {"ref": branch, "inputs": inputs})
    run_id = (response or {}).get("workflow_run_id")
    if type(run_id) is not int or run_id < 1 or run_id in (int(inputs["parent_run_id"]), previous_id):
        raise WorkerError("GitHub did not return the dispatched beta worker run ID.")
    write_output("worker_run_id", run_id)
    print(f"Beta worker: https://github.com/{REPOSITORY}/actions/runs/{run_id}", flush=True)
    return run_id


def dispatch():
    parent_id, branch, base_sha, source_sha = coordinator_context()
    workflow_id = get_worker_workflow_id()
    version, build_number = os.environ["VERSION"], os.environ["BUILD_NUMBER"]
    inputs = {"parent_run_id": str(parent_id), "base_sha": base_sha, "source_sha": source_sha,
              "version": version, "build_number": build_number}
    deadline = time.monotonic() + WAIT_SECONDS
    run_id = None
    for attempt in range(2):
        run_id = dispatch_worker(workflow_id, branch, inputs, run_id)
        try:
            wait_for_worker(run_id, workflow_id, branch, source_sha, deadline)
            directory = Path(os.environ["RUNNER_TEMP"]) / "beta-worker"
            directory.mkdir()
            verify_handoff(run_id, parent_id, branch, base_sha, source_sha, version, build_number, directory)
            return
        except RunnerUnavailable as error:
            if attempt or time.monotonic() + RETRY_DELAY_SECONDS >= deadline:
                raise
            print(f"::warning::{error} Dispatching one fresh worker for the same commit "
                  f"in {RETRY_DELAY_SECONDS} seconds.", flush=True)
            time.sleep(RETRY_DELAY_SECONDS)
        except (Exception, KeyboardInterrupt):
            try:
                cancel_worker(run_id, workflow_id, branch, source_sha)
            except (WorkerError, KeyError, TypeError, ValueError, OSError, subprocess.SubprocessError):
                print("::warning::Could not cancel the identified beta worker.", file=sys.stderr)
            raise


def cancel():
    value = os.environ.get("WORKER_RUN_ID", "")
    if value:
        _, branch, _, source_sha = coordinator_context()
        cancel_worker(identifier(value), get_worker_workflow_id(), branch, source_sha)


def download_reports():
    parent_id, _, base_sha, _ = coordinator_context()
    artifact_id = identifier(os.environ["ARTIFACT_ID"])
    artifact_digest = digest(os.environ["ARTIFACT_DIGEST"])
    report_name = os.environ["REPORT_NAME"]
    directory = Path(os.environ["REPORT_DIRECTORY"])
    report_sha = commit(os.environ["REPORT_SHA"])
    transfer_artifact(artifact_id, report_name, parent_id, "main", base_sha, directory,
                      REPORT_FILES, REPORT_LIMIT, artifact_digest)
    verify_report_commit(directory, report_sha)


def interrupted(_signum, _frame):
    raise KeyboardInterrupt


def main():
    commands = {"dispatch": dispatch, "cancel": cancel, "download-reports": download_reports}
    if len(sys.argv) != 2 or sys.argv[1] not in commands:
        raise WorkerError("Usage: beta-worker.py dispatch|cancel|download-reports")
    signal.signal(signal.SIGTERM, interrupted)
    commands[sys.argv[1]]()


if __name__ == "__main__":
    try:
        main()
    except (WorkerError, KeyError, TypeError, ValueError, OSError, subprocess.SubprocessError,
            zipfile.BadZipFile, KeyboardInterrupt) as error:
        print(f"::error::{error or 'Beta worker coordinator interrupted.'}", file=sys.stderr)
        sys.exit(1)
