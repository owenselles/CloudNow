from contextlib import redirect_stdout
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest
from unittest.mock import ANY, call, patch
import zipfile


SPEC = importlib.util.spec_from_file_location("beta_worker", Path(__file__).with_name("beta-worker.py"))
worker = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(worker)

PARENT = 123
RUN = 456
WORKFLOW = 789
BASE = "a" * 40
SOURCE = "b" * 40
BRANCH = f"feat/beta-{PARENT}"
DIGEST = "c" * 64
REF = {"ref": f"refs/heads/{BRANCH}", "object": {"type": "commit", "sha": SOURCE}}
NO_RUNNER = {"annotation_level": "failure",
             "message": "The job was not acquired by Runner of type hosted even after multiple attempts"}


def job_records(*unassigned):
    jobs = []
    for job_id, name in enumerate(sorted(worker.JOBS), start=1):
        job = {"id": job_id, "name": name, "status": "completed", "conclusion": "success"}
        if name in unassigned:
            job.update(conclusion="cancelled", runner_id=0, runner_name="", steps=[])
        elif unassigned and name == "handoff":
            job.update(conclusion="skipped")
        jobs.append(job)
    return jobs


def run_record():
    return {
        "id": RUN, "workflow_id": WORKFLOW, "head_branch": BRANCH,
        "head_sha": SOURCE, "event": "workflow_dispatch", "run_attempt": 1,
        "repository": {"id": worker.REPOSITORY_ID}, "head_repository": {"id": worker.REPOSITORY_ID},
        "actor": {"id": worker.BOT_ID, "login": "github-actions[bot]"},
        "triggering_actor": {"id": worker.BOT_ID},
        "status": "completed", "conclusion": "success",
    }


def manifest_record():
    return {
        "parent_run_id": str(PARENT), "worker_run_id": str(RUN), "base_sha": BASE,
        "source_sha": SOURCE, "version": "1.2", "build_number": "12.1",
        "archive": {"artifact_id": "10", "artifact_digest": DIGEST, "archive_sha256": DIGEST},
        "scan": {"artifact_id": "11", "artifact_digest": DIGEST},
    }


def artifact_record():
    return {
        "id": 10, "name": worker.ARCHIVE_NAME, "expired": False,
        "size_in_bytes": 1024, "digest": f"sha256:{DIGEST}",
        "workflow_run": {"id": RUN, "repository_id": worker.REPOSITORY_ID,
                         "head_repository_id": worker.REPOSITORY_ID, "head_sha": SOURCE,
                         "head_branch": BRANCH},
    }


class WorkerIdentityTests(unittest.TestCase):
    def test_testflight_archives_and_signing_use_xcode_27_2(self):
        workflows = Path(__file__).resolve().parents[2] / ".github" / "workflows"
        worker = (workflows / "beta-worker.yml").read_text(encoding="utf-8")
        release = (workflows / "testflight.yml").read_text(encoding="utf-8")
        beta = worker.split("\n  build:\n")[1].split("\n  handoff:\n")[0]
        stable, signing = release.split("\n  build:\n")[1].split("\n  release:\n")
        toolchain = "DEVELOPER_DIR: /Applications/Xcode_27.2.app/Contents/Developer\n"
        self.assertIn("      " + toolchain, beta.split("\n    steps:\n")[0])
        self.assertIn("\nenv:\n  " + toolchain, release.split("\njobs:\n")[0])
        self.assertEqual(release.count("DEVELOPER_DIR"), 1)
        for name, job in (("Beta", beta), ("Stable", stable), ("signing", signing)):
            with self.subTest(job=name):
                self.assertIn("    runs-on: xcode-27\n", job)
        for job in (beta, stable):
            self.assertIn("python3 Scripts/Release/testflight_archive.py validate-app", job)

    def test_beta_validation_keeps_intel_lint_and_apple_silicon_simulator(self):
        workflows = Path(__file__).resolve().parents[2] / ".github" / "workflows"
        build = (workflows / "beta-worker.yml").read_text(encoding="utf-8")
        lint = (workflows / "lint.yml").read_text(encoding="utf-8")
        tests = (workflows / "tests.yml").read_text(encoding="utf-8")
        coordinator = (workflows / "pr-beta-release.yml").read_text(encoding="utf-8")
        self.assertIn("checks: read", coordinator.split("\n  worker:\n")[1].split("\n  codeql_gate:\n")[0])
        self.assertIn("use_intel: true", build.split("\n  lint:\n")[1].split("\n  scan:\n")[0])
        self.assertIn("inputs.use_intel && 'macos-26-intel' || 'macos-latest'", lint)
        self.assertIn("DEVELOPER_DIR=/Applications/Xcode_26.6.app/Contents/Developer", lint)
        self.assertIn("runs-on: macos-26\n", tests)

    def test_beta_maps_every_protected_testflight_secret(self):
        workflows = Path(__file__).resolve().parents[2] / ".github" / "workflows"
        coordinator = (workflows / "pr-beta-release.yml").read_text(encoding="utf-8")
        signing = (workflows / "testflight.yml").read_text(encoding="utf-8")
        build = (workflows / "beta-worker.yml").read_text(encoding="utf-8")
        caller = coordinator.split("\n  testflight:\n", 1)[1].split("\n  publish:\n", 1)[0]
        declarations = signing.split("\n    secrets:\n", 1)[1].split("\nrun-name:", 1)[0]
        protected_job = signing.split("\n  release:\n", 1)[1]
        preflight = protected_job.split("Verify protected TestFlight credentials are available", 1)[1]
        preflight = preflight.split("Checkout release scripts only", 1)[0]
        self.assertIn("environment: testflight", protected_job)
        self.assertNotIn("secrets: inherit", caller)
        for name in ("APPLE_CERTIFICATE_BASE64", "APPLE_CERTIFICATE_PASSWORD",
                     "APPLE_PROVISIONING_PROFILE_BASE64", "ASC_KEY_ID",
                     "ASC_ISSUER_ID", "ASC_PRIVATE_KEY"):
            with self.subTest(secret=name):
                reference = f"{name}: ${{{{ secrets.{name} }}}}"
                self.assertIn(f"{name}:\n        required: true", declarations)
                self.assertIn(reference, caller)
                self.assertIn(reference, preflight)
                self.assertNotIn(reference, build)

    def test_archive_build_and_publication_use_configured_app_identifiers(self):
        workflows = Path(__file__).resolve().parents[2] / ".github" / "workflows"
        build = (workflows / "beta-worker.yml").read_text(encoding="utf-8")
        coordinator = (workflows / "pr-beta-release.yml").read_text(encoding="utf-8")
        self.assertIn("TEAM_ID: ${{ secrets.APPLE_TEAM_ID }}", build)
        self.assertIn("BUNDLE_ID: ${{ secrets.APPLE_BUNDLE_ID }}", build)
        self.assertIn('PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" DEVELOPMENT_TEAM="$TEAM_ID"', build)
        self.assertIn("BUNDLE_ID: ${{ secrets.APPLE_BUNDLE_ID }}", coordinator)
        self.assertIn('--bundle-id "$BUNDLE_ID"', coordinator)
        for workflow in (build, coordinator):
            self.assertNotIn("QJBAS8766Q", workflow)
            self.assertNotIn("com.owenselles.CloudNow2", workflow)

    def test_exact_run_identity_required(self):
        worker.validate_run(run_record(), RUN, WORKFLOW, BRANCH, SOURCE)
        for field, invalid in (("head_sha", BASE), ("head_branch", "main"), ("workflow_id", 1),
                               ("id", 1), ("event", "push"), ("run_attempt", 2),
                               ("head_repository", {"id": 3}), ("repository", {"id": 3}),
                               ("actor", {"id": 4, "login": "github-actions[bot]"}),
                               ("triggering_actor", {"id": 4})):
            with self.subTest(field=field), self.assertRaises(worker.WorkerError):
                worker.validate_run({**run_record(), field: invalid}, RUN, WORKFLOW, BRANCH, SOURCE)

    def test_expected_jobs_must_all_finish_successfully(self):
        jobs = job_records()
        worker.validate_jobs(jobs, "success")
        for invalid in (jobs[:-1], [*jobs, jobs[0]], [{**jobs[0], "conclusion": "failure"}, *jobs[1:]],
                        [{**jobs[0], "status": "in_progress"}, *jobs[1:]]):
            with self.assertRaises(worker.WorkerError):
                worker.validate_jobs(invalid, "success")

    def test_wait_rejects_failed_worker_without_accepting_artifacts(self):
        with redirect_stdout(io.StringIO()), \
             patch.object(worker, "api", return_value={**run_record(), "conclusion": "failure"}), \
             patch.object(worker, "api_pages", return_value=job_records()) as pages:
            with self.assertRaises(worker.WorkerError):
                worker.wait_for_worker(RUN, WORKFLOW, BRANCH, SOURCE, float("inf"))
            pages.assert_called_once_with(f"actions/runs/{RUN}/attempts/1/jobs", "jobs")

    def test_only_confirmed_allocation_failures_can_retry(self):
        for conclusion, annotations, changes in (
            ("cancelled", [NO_RUNNER], {}),
            ("failure", [], {}),
            ("failure", [{**NO_RUNNER, "annotation_level": "notice"}], {}),
            ("failure", [{**NO_RUNNER, "message": "Cancelled by user"}], {}),
            ("failure", [NO_RUNNER, {**NO_RUNNER, "message": "Other error"}], {}),
            ("failure", [NO_RUNNER], {"build": {"runner_id": 123}}),
            ("failure", [NO_RUNNER], {"build": {"steps": [{"name": "Checkout"}]}}),
            ("failure", [NO_RUNNER], {"tests / tests": {"conclusion": "failure"}}),
            ("failure", [NO_RUNNER], {"authorize": {"conclusion": "failure"}}),
            ("failure", [NO_RUNNER], {"handoff": {"conclusion": "failure"}}),
        ):
            jobs = [{**job, **changes.get(job["name"], {})} for job in job_records("build")]
            with self.subTest(conclusion=conclusion, annotations=annotations, changes=changes), \
                 patch.object(worker, "api", return_value=annotations):
                with self.assertRaises(worker.WorkerError) as error:
                    worker.validate_jobs(jobs, conclusion)
                self.assertNotIsInstance(error.exception, worker.RunnerUnavailable)

    def test_cancel_verifies_run_and_skips_completed_run(self):
        with patch.object(worker, "api", return_value=run_record()) as api:
            worker.cancel_worker(RUN, WORKFLOW, BRANCH, SOURCE)
            api.assert_called_once_with(f"actions/runs/{RUN}")
        with patch.object(worker, "api", return_value={**run_record(), "head_sha": BASE}) as api:
            with self.assertRaises(worker.WorkerError):
                worker.cancel_worker(RUN, WORKFLOW, BRANCH, SOURCE)
            api.assert_called_once_with(f"actions/runs/{RUN}")

    def test_api_retries_only_read_requests(self):
        failure = subprocess.CompletedProcess([], 1, "", "")
        success = subprocess.CompletedProcess([], 0, '{"id": 1}', "")
        with patch.object(worker.subprocess, "run", side_effect=[failure, success]) as command, \
             patch.object(worker.time, "sleep"):
            self.assertEqual(worker.api("actions/runs/1"), {"id": 1})
            self.assertEqual(command.call_count, 2)
        with patch.object(worker.subprocess, "run", return_value=failure) as command:
            with self.assertRaises(worker.WorkerError):
                worker.api("actions/workflows/1/dispatches", "POST", {})
            self.assertEqual(command.call_count, 1)

    def coordinator_environment(self, temporary):
        return {"GITHUB_REPOSITORY": worker.REPOSITORY, "GITHUB_REPOSITORY_ID": str(worker.REPOSITORY_ID),
                "GITHUB_REF": "refs/heads/main", "GITHUB_RUN_ATTEMPT": "1",
                "GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_RUN_ID": str(PARENT),
                "GITHUB_WORKFLOW_REF": f"{worker.REPOSITORY}/.github/workflows/pr-beta-release.yml@refs/heads/main",
                "GITHUB_ACTOR": "aarikmudgal", "GITHUB_ACTOR_ID": "29233905",
                "GITHUB_TRIGGERING_ACTOR": "aarikmudgal", "GITHUB_SHA": BASE, "SOURCE_SHA": SOURCE,
                "VERSION": "1.2", "BUILD_NUMBER": "12.1", "RUNNER_TEMP": temporary}

    def test_dispatch_pins_the_ref_and_uses_the_returned_run_id(self):
        responses = [REF, {"workflow_run_id": RUN}]
        with tempfile.TemporaryDirectory() as temporary, redirect_stdout(io.StringIO()), \
             patch.dict(os.environ, self.coordinator_environment(temporary), clear=True), \
             patch.object(worker, "get_worker_workflow_id", return_value=WORKFLOW), \
             patch.object(worker, "api", side_effect=responses) as api, \
             patch.object(worker, "write_output") as output, \
             patch.object(worker, "wait_for_worker") as wait, \
             patch.object(worker, "verify_handoff") as handoff:
            worker.dispatch()
            api.assert_any_call(f"actions/workflows/{WORKFLOW}/dispatches", "POST", {
                "ref": BRANCH, "inputs": {"parent_run_id": str(PARENT), "base_sha": BASE,
                                          "source_sha": SOURCE, "version": "1.2", "build_number": "12.1"},
            })
            output.assert_called_once_with("worker_run_id", RUN)
            wait.assert_called_once_with(RUN, WORKFLOW, BRANCH, SOURCE, ANY)
            handoff.assert_called_once_with(RUN, PARENT, BRANCH, BASE, SOURCE, "1.2", "12.1",
                                            Path(temporary) / "beta-worker")

    def test_capacity_failure_dispatches_fresh_worker_and_only_accepts_its_handoff(self):
        jobs = job_records("build", "tests / tests", "lint / lint")
        annotations = [NO_RUNNER, {"annotation_level": "notice", "message": "Capacity constraints"}]
        responses = [REF, {"workflow_run_id": RUN}, {**run_record(), "conclusion": "failure"},
                     annotations, annotations, annotations, REF, {"workflow_run_id": RUN + 1},
                     {**run_record(), "id": RUN + 1}]
        with tempfile.TemporaryDirectory() as temporary, redirect_stdout(io.StringIO()) as log, \
             patch.dict(os.environ, self.coordinator_environment(temporary), clear=True), \
             patch.object(worker, "get_worker_workflow_id", return_value=WORKFLOW), \
             patch.object(worker, "api", side_effect=responses) as api, \
             patch.object(worker, "api_pages", side_effect=[jobs, job_records()]), \
             patch.object(worker, "write_output") as output, patch.object(worker.time, "sleep") as sleep, \
             patch.object(worker, "verify_handoff") as handoff:
            worker.dispatch()
            self.assertIn("::warning::GitHub could not assign hosted runners", log.getvalue())
            sleep.assert_called_once_with(worker.RETRY_DELAY_SECONDS)
            dispatches = [entry for entry in api.call_args_list if entry.args[1:2] == ("POST",)]
            self.assertEqual(len(dispatches), 2)
            self.assertEqual(dispatches[0], dispatches[1])
            for job in jobs:
                if job["conclusion"] == "cancelled":
                    api.assert_any_call(f"check-runs/{job['id']}/annotations?per_page=100")
            self.assertEqual(output.call_args_list, [call("worker_run_id", RUN), call("worker_run_id", RUN + 1)])
            handoff.assert_called_once_with(RUN + 1, PARENT, BRANCH, BASE, SOURCE, "1.2", "12.1",
                                            Path(temporary) / "beta-worker")

    def test_recovery_is_bounded_and_rechecks_ref_and_run_id(self):
        moved = {**REF, "object": {"type": "commit", "sha": BASE}}
        for retry, expected, waits in (([moved], "integration ref", 1),
                                       ([REF, {"workflow_run_id": RUN}], "run ID", 1),
                                       ([REF, {"workflow_run_id": RUN + 1}], "no runner", 2)):
            with self.subTest(expected=expected), tempfile.TemporaryDirectory() as temporary, \
                 redirect_stdout(io.StringIO()), \
                 patch.dict(os.environ, self.coordinator_environment(temporary), clear=True), \
                 patch.object(worker, "get_worker_workflow_id", return_value=WORKFLOW), \
                 patch.object(worker, "api", side_effect=[REF, {"workflow_run_id": RUN}, *retry]), \
                 patch.object(worker, "write_output"), patch.object(worker.time, "sleep") as sleep, \
                 patch.object(worker, "wait_for_worker", side_effect=worker.RunnerUnavailable("no runner")) as wait, \
                 patch.object(worker, "verify_handoff") as handoff:
                with self.assertRaisesRegex(worker.WorkerError, expected):
                    worker.dispatch()
                self.assertEqual(wait.call_count, waits)
                self.assertEqual(wait.call_args_list[0].args[-1], wait.call_args_list[-1].args[-1])
                sleep.assert_called_once()
                handoff.assert_not_called()

    def test_no_retry_when_wait_budget_exhausted(self):
        with tempfile.TemporaryDirectory() as temporary, redirect_stdout(io.StringIO()), \
             patch.dict(os.environ, self.coordinator_environment(temporary), clear=True), \
             patch.object(worker, "get_worker_workflow_id", return_value=WORKFLOW), \
             patch.object(worker, "dispatch_worker", return_value=RUN) as start, \
             patch.object(worker.time, "monotonic", side_effect=[0, worker.WAIT_SECONDS - 1]), \
             patch.object(worker.time, "sleep") as sleep, \
             patch.object(worker, "wait_for_worker", side_effect=worker.RunnerUnavailable("no runner")):
            with self.assertRaises(worker.RunnerUnavailable):
                worker.dispatch()
            start.assert_called_once()
            sleep.assert_not_called()

    def test_dispatch_rejects_moved_integration_ref(self):
        ref = {"ref": f"refs/heads/{BRANCH}", "object": {"type": "commit", "sha": BASE}}
        with tempfile.TemporaryDirectory() as temporary, \
             patch.dict(os.environ, self.coordinator_environment(temporary), clear=True), \
             patch.object(worker, "get_worker_workflow_id", return_value=WORKFLOW), \
             patch.object(worker, "api", return_value=ref) as api:
            with self.assertRaises(worker.WorkerError):
                worker.dispatch()
            api.assert_called_once_with(f"git/ref/heads/{BRANCH}")


class ArtifactTests(unittest.TestCase):
    def test_manifest_binds_run_source_version_and_distinct_artifacts(self):
        def verify(manifest):
            return worker.validate_manifest(manifest, PARENT, RUN, BASE, SOURCE, "1.2", "12.1")

        self.assertEqual(verify(manifest_record()), (10, 11))
        for field, invalid in (("source_sha", BASE), ("base_sha", SOURCE), ("worker_run_id", "9"),
                               ("parent_run_id", "9"), ("version", "1.3"), ("build_number", "12.2"),
                               ("other", "unexpected")):
            with self.subTest(field=field), self.assertRaises(worker.WorkerError):
                verify({**manifest_record(), field: invalid})
        manifest = manifest_record()
        manifest["scan"]["artifact_id"] = "10"
        with self.assertRaises(worker.WorkerError):
            verify(manifest)
        with self.assertRaises(worker.WorkerError):
            json.loads('{"archive": {}, "archive": {}}', object_pairs_hook=worker.unique_json_object)

    def test_artifact_requires_exact_metadata_and_digest(self):
        def verify(metadata, expected=DIGEST):
            return worker.validate_artifact(metadata, 10, worker.ARCHIVE_NAME, RUN, BRANCH, SOURCE, 4096,
                                            expected)

        self.assertEqual(verify(artifact_record()), DIGEST)
        for field, invalid in (("id", 11), ("name", "unknown"), ("expired", True), ("size_in_bytes", 4097),
                               ("digest", "d" * 64), ("workflow_run", {"id": 1})):
            with self.subTest(field=field), self.assertRaises(worker.WorkerError):
                verify({**artifact_record(), field: invalid})
        with self.assertRaises(worker.WorkerError):
            verify(artifact_record(), "e" * 64)

    def test_extract_allows_only_flat_expected_regular_files(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            archive = root / "valid.zip"
            with zipfile.ZipFile(archive, "w") as output:
                output.writestr("test.sarif", "{}")
            worker.extract_zip(archive, root / "valid", {"test.sarif"}, 100)
            self.assertEqual((root / "valid" / "test.sarif").read_text(), "{}")

            for idx, name in enumerate(("../test.sarif", "/test.sarif", "directory/test.sarif")):
                archive = root / f"invalid-{idx}.zip"
                with zipfile.ZipFile(archive, "w") as output:
                    output.writestr(name, "{}")
                with self.assertRaises(worker.WorkerError):
                    worker.extract_zip(archive, root / f"invalid-{idx}", {"test.sarif"}, 100)

            archive = root / "link.zip"
            link = zipfile.ZipInfo("test.sarif")
            link.create_system = 3
            link.external_attr = (stat.S_IFLNK | 0o777) << 16
            with zipfile.ZipFile(archive, "w") as output:
                output.writestr(link, "../other")
            with self.assertRaises(worker.WorkerError):
                worker.extract_zip(archive, root / "link", {"test.sarif"}, 100)

            archive = root / "large.zip"
            with zipfile.ZipFile(archive, "w") as output:
                output.writestr("test.sarif", "a" * 101)
            with self.assertRaises(worker.WorkerError):
                worker.extract_zip(archive, root / "large", {"test.sarif"}, 100)

    def test_verify_handoff_rejects_mismatched_archive_or_report(self):
        archive_content = b"unsigned archive"
        manifest = manifest_record()
        manifest["archive"]["archive_sha256"] = hashlib.sha256(archive_content).hexdigest()

        for bad_report, bad_archive in ((False, False), (True, False), (False, True)):
            with self.subTest(bad_report=bad_report, bad_archive=bad_archive), tempfile.TemporaryDirectory() as temp:
                directory = Path(temp)

                def transfer(artifact_id, _name, _run_id, _branch, _source_sha, destination,
                             _filenames, _limit, _expected_digest=None):
                    destination.mkdir()
                    if artifact_id == 12:
                        (destination / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
                    elif artifact_id == 11:
                        (destination / "commit.txt").write_text(BASE if bad_report else SOURCE, encoding="utf-8")
                    elif artifact_id == 10:
                        (destination / worker.ARCHIVE_FILE).write_bytes(b"corrupt" if bad_archive else archive_content)
                    else:
                        self.fail("Unexpected artifact ID")

                with patch.object(worker, "api_pages", return_value=[{"id": 12, "name": worker.MANIFEST_NAME}]), \
                     patch.object(worker, "transfer_artifact", side_effect=transfer), \
                     patch.object(worker, "write_output") as output:
                    args = (RUN, PARENT, BRANCH, BASE, SOURCE, "1.2", "12.1", directory)
                    if bad_report or bad_archive:
                        with self.assertRaises(worker.WorkerError):
                            worker.verify_handoff(*args)
                        output.assert_not_called()
                    else:
                        worker.verify_handoff(*args)
                        output.assert_called_once_with("archive_sha256", manifest["archive"]["archive_sha256"])


if __name__ == "__main__":
    unittest.main()
