import hashlib
import importlib.util
import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest
from unittest.mock import patch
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
        jobs = [{"name": name, "status": "completed", "conclusion": "success"} for name in sorted(worker.JOBS)]
        worker.validate_jobs(jobs)
        for invalid in (jobs[:-1], [*jobs, jobs[0]], [{**jobs[0], "conclusion": "failure"}, *jobs[1:]],
                        [{**jobs[0], "status": "in_progress"}, *jobs[1:]]):
            with self.assertRaises(worker.WorkerError):
                worker.validate_jobs(invalid)

    def test_wait_rejects_failed_worker_without_accepting_artifacts(self):
        with patch.object(worker, "api", return_value={**run_record(), "conclusion": "failure"}), \
             patch.object(worker, "api_pages") as pages:
            with self.assertRaises(worker.WorkerError):
                worker.wait_for_worker(RUN, WORKFLOW, BRANCH, SOURCE)
            pages.assert_not_called()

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
        ref = {"ref": f"refs/heads/{BRANCH}", "object": {"type": "commit", "sha": SOURCE}}
        responses = [ref, {"workflow_run_id": RUN}]
        with tempfile.TemporaryDirectory() as temporary, \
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
            wait.assert_called_once_with(RUN, WORKFLOW, BRANCH, SOURCE)
            handoff.assert_called_once_with(RUN, PARENT, BRANCH, BASE, SOURCE, "1.2", "12.1",
                                            Path(temporary) / "beta-worker")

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
