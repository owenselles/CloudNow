from contextlib import redirect_stdout
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch


SPEC = importlib.util.spec_from_file_location("beta_source", Path(__file__).with_name("beta-source.py"))
beta_source = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(beta_source)


BASE_REPOSITORY = {"full_name": "owenselles/CloudNow", "id": 1207891965}
FORK_REPOSITORY = {"full_name": "andrusha/CloudNow", "id": 2345678}
REPOSITORY_ENV = {
    "GITHUB_REPOSITORY": BASE_REPOSITORY["full_name"],
    "GITHUB_REPOSITORY_ID": str(BASE_REPOSITORY["id"]),
}


class BetaSourceTests(unittest.TestCase):
    pr = {"number": 150, "branch": "feat/example", "sha": "b" * 40,
          "repository": BASE_REPOSITORY["full_name"], "repository_id": BASE_REPOSITORY["id"]}
    fork_pr = {"number": 160, "branch": "feat/example", "sha": "b" * 40,
               "repository": FORK_REPOSITORY["full_name"], "repository_id": FORK_REPOSITORY["id"]}

    def setUp(self):
        environment = patch.dict(os.environ, REPOSITORY_ENV)
        environment.start()
        self.addCleanup(environment.stop)

    def pr_response(self, pr):
        return {
            "number": pr["number"], "state": "open", "title": "Example",
            "base": {"ref": "main", "repo": BASE_REPOSITORY.copy()},
            "head": {
                "ref": pr["branch"], "sha": pr["sha"],
                "repo": {"full_name": pr["repository"], "id": pr["repository_id"]},
            },
        }

    def test_parse_pr_numbers_preserves_order(self):
        self.assertEqual(beta_source.parse_pr_numbers("151, 150, 152"), [151, 150, 152])
        self.assertEqual(beta_source.parse_pr_numbers("150"), [150])

    def test_beta_workflows_disable_actions_cache(self):
        workflows = Path(__file__).resolve().parents[2] / ".github" / "workflows"
        for name in ("pr-beta-release.yml", "beta-worker.yml", "beta-codeql.yml"):
            with self.subTest(workflow=name):
                lines = (workflows / name).read_text(encoding="utf-8").splitlines()
                self.assertIn("cache-mode: none", lines)
                modes = [line.strip() for line in lines if line.lstrip().startswith("cache-mode:")]
                self.assertEqual(modes, ["cache-mode: none"])

    def test_parse_rejects_invalid_or_duplicate_numbers(self):
        for value in ("", "0", "-1", "150,", "150 151", "150,150", "#150"):
            with self.subTest(value=value), self.assertRaises(beta_source.BetaError):
                beta_source.parse_pr_numbers(value)

    def test_reads_same_repository_and_fork_pull_requests(self):
        for pr in (self.pr, self.fork_pr):
            with self.subTest(repository=pr["repository"]), patch.object(
                beta_source, "api", return_value=self.pr_response(pr)
            ) as api:
                self.assertEqual(beta_source.read_pr(pr["number"]), (pr, "Example"))
                api.assert_called_once_with(f"pulls/{pr['number']}")

    def test_rejects_closed_pr_or_pr_with_wrong_base_or_source(self):
        response = self.pr_response(self.fork_pr)
        invalid_responses = (
            {**response, "number": self.pr["number"]},
            {**response, "state": "closed"},
            {**response, "base": {**response["base"], "ref": "dev"}},
            {**response, "base": {**response["base"], "repo": FORK_REPOSITORY}},
            {**response, "base": {
                **response["base"], "repo": {**BASE_REPOSITORY, "id": FORK_REPOSITORY["id"]},
            }},
            {**response, "head": {**response["head"], "repo": None}},
            {**response, "head": {**response["head"], "repo": {**FORK_REPOSITORY, "id": 0}}},
            {**response, "head": {**response["head"], "ref": None}},
            {**response, "head": {**response["head"], "sha": "invalid"}},
        )
        for invalid in invalid_responses:
            with self.subTest(response=invalid), patch.object(beta_source, "api", return_value=invalid):
                with self.assertRaises(beta_source.BetaError):
                    beta_source.read_pr(self.fork_pr["number"])

    def test_resolve_accepts_dotted_build_and_only_decodes_user_notes(self):
        for build_number in ("12.1", "12.1.2"):
            with self.subTest(build_number=build_number):
                environment = {
                    **REPOSITORY_ENV,
                    "PR_NUMBERS": "150",
                    "VERSION": "1.8.0",
                    "BUILD_NUMBER": build_number,
                    "GITHUB_SHA": "a" * 40,
                    "GITHUB_RUN_ID": "123",
                    "WHAT_TO_TEST": r"First\nSecond\\n" + "\nThird",
                }
                replacements = {
                    "read_pr": Mock(return_value=(self.pr, r"PR title with literal \n")),
                    "require_pr_checks": Mock(),
                    "recheck_prs": Mock(),
                    "combine": Mock(return_value="c" * 40),
                    "git": Mock(),
                    "write_output": Mock(),
                }
                with patch.dict(os.environ, environment, clear=True), patch.multiple(beta_source, **replacements):
                    beta_source.resolve()

                replacements["write_output"].assert_any_call(
                    "what_to_test",
                    "Included pull requests:\n#150 — PR title with literal \\n\n"
                    "https://github.com/owenselles/CloudNow/pull/150\n\nFirst\nSecond\\n\nThird",
                )
                manifest = next(
                    call.args[1] for call in replacements["write_output"].call_args_list
                    if call.args[0] == "source_manifest"
                )
                self.assertEqual(json.loads(manifest)["prs"], [self.pr])

    def test_resolve_rejects_invalid_build_number_before_pr_access(self):
        for build_number in ("12.", "12.01", "12.1.2.3", "12.100"):
            with self.subTest(build_number=build_number), patch.dict(os.environ, {
                "PR_NUMBERS": "150", "VERSION": "1.8.0", "BUILD_NUMBER": build_number,
            }, clear=True), patch.object(beta_source, "read_pr") as read_pr:
                with self.assertRaisesRegex(beta_source.BetaError, "Invalid TestFlight build number"):
                    beta_source.resolve()
                read_pr.assert_not_called()

    def test_verify_requires_original_base_and_heads(self):
        pr = self.fork_pr
        manifest = {"base_sha": "a" * 40, "commit_sha": "c" * 40, "prs": [pr]}
        with patch.dict(os.environ, {
            "GITHUB_SHA": manifest["base_sha"],
            "SOURCE_SHA": manifest["commit_sha"],
            "SOURCE_MANIFEST": json.dumps(manifest),
        }), patch.object(beta_source, "read_pr", return_value=(pr, "Example")) as read_pr:
            beta_source.verify()
            read_pr.assert_called_once_with(pr["number"])
            changes = {"sha": "d" * 40, "branch": "feat/different", "repository": "other/CloudNow",
                       "repository_id": pr["repository_id"] + 1}
            for field, value in changes.items():
                with self.subTest(field=field):
                    read_pr.return_value = ({**pr, field: value}, "Example")
                    with self.assertRaisesRegex(beta_source.BetaError, "PR #160 changed"):
                        beta_source.verify()
            with patch.dict(os.environ, {"SOURCE_SHA": "e" * 40}):
                with self.assertRaisesRegex(beta_source.BetaError, "selected source SHA"):
                    beta_source.verify()

    def test_manifest_requires_valid_source_repository(self):
        manifest = {"base_sha": "a" * 40, "commit_sha": "c" * 40,
                    "prs": [self.fork_pr]}
        with patch.dict(os.environ, {"GITHUB_SHA": manifest["base_sha"], "SOURCE_SHA": manifest["commit_sha"]}):
            self.assertEqual(beta_source.validate_manifest(manifest), manifest)
            invalid_prs = (
                {key: value for key, value in self.fork_pr.items() if key != "repository"},
                {**self.fork_pr, "repository": "https://github.com/andrusha/CloudNow"},
                {**self.fork_pr, "repository_id": True},
                {**self.fork_pr, "repository_id": 0},
            )
            for pr in invalid_prs:
                with self.subTest(pr=pr), self.assertRaisesRegex(beta_source.BetaError, "Invalid PR"):
                    beta_source.validate_manifest({**manifest, "prs": [pr]})

    def workflow_run(self, attempt=1, conclusion="success", *, pr=None):
        pr = self.pr if pr is None else pr
        associations = [] if pr["repository_id"] != BASE_REPOSITORY["id"] else [
            {"number": pr["number"], "head": {"sha": pr["sha"]}}
        ]
        return {
            "event": "pull_request", "head_sha": pr["sha"], "status": "completed",
            "head_branch": pr["branch"],
            "head_repository": {"full_name": pr["repository"], "id": pr["repository_id"]},
            "repository": BASE_REPOSITORY.copy(), "pull_requests": associations,
            "run_number": 1, "run_attempt": attempt, "conclusion": conclusion,
        }

    def pr_check_api(self, *, pr=None, files=None, checks=None, statuses=None):
        pr = self.pr if pr is None else pr
        sha = pr["sha"]
        codeql = {"app": {"slug": "github-advanced-security"}, "name": "CodeQL",
                  "status": "completed", "conclusion": "success"}
        statuses = [{"context": "CI", "state": "success"}] if statuses is None else statuses
        return {
            f"pulls/{pr['number']}/files": [files if files is not None else [{"filename": "CloudNow/App.swift"}]],
            "actions/workflows/tests.yml/runs": [{"workflow_runs": [self.workflow_run(pr=pr)]}],
            "actions/workflows/lint.yml/runs": [{"workflow_runs": [self.workflow_run(pr=pr)]}],
            f"commits/{sha}/check-runs": [{"check_runs": checks if checks is not None else [codeql]}],
            f"commits/{sha}/status": [{"statuses": statuses}],
        }

    def test_requires_all_checks_for_exact_head(self):
        responses = self.pr_check_api()
        with patch.object(beta_source, "api", side_effect=lambda path, **kwargs: responses[path]) as api:
            beta_source.require_pr_checks(self.pr)
            self.assertEqual(api.call_count, len(responses))

    def test_rejects_missing_or_unsuccessful_codeql(self):
        passing_check = {"app": {"slug": "github-actions"}, "name": "Tests", "status": "completed",
                         "conclusion": "success"}
        failing_codeql = {"app": {"slug": "github-advanced-security"}, "name": "CodeQL",
                          "status": "completed", "conclusion": "failure"}
        for check in (passing_check, failing_codeql):
            responses = self.pr_check_api(checks=[check])
            with self.subTest(check=check), patch.object(
                beta_source, "api", side_effect=lambda path, **kwargs: responses[path]
            ), self.assertRaisesRegex(beta_source.BetaError, "CodeQL"):
                beta_source.require_pr_checks(self.pr)

    def test_fork_without_default_codeql_can_proceed_to_dedicated_scan(self):
        passing_check = {"app": {"slug": "github-actions"}, "name": "Tests", "status": "completed",
                         "conclusion": "success"}
        responses = self.pr_check_api(pr=self.fork_pr, checks=[passing_check])
        output = io.StringIO()
        with (
            patch.object(beta_source, "api", side_effect=lambda path, **kwargs: responses[path]) as api,
            redirect_stdout(output),
        ):
            beta_source.require_pr_checks(self.fork_pr)
            self.assertEqual(api.call_count, len(responses))
        self.assertIn("dedicated CodeQL analysis before release", output.getvalue())

    def test_fork_with_reported_failed_or_pending_codeql_cannot_proceed(self):
        codeql = {"app": {"slug": "github-advanced-security"}, "name": "CodeQL"}
        for status, conclusion in (("completed", "failure"), ("in_progress", None)):
            responses = self.pr_check_api(
                pr=self.fork_pr, checks=[{**codeql, "status": status, "conclusion": conclusion}],
            )
            with self.subTest(status=status), patch.object(
                beta_source, "api", side_effect=lambda path, **kwargs: responses[path]
            ):
                with self.assertRaisesRegex(beta_source.BetaError, "CodeQL"):
                    beta_source.require_pr_checks(self.fork_pr)

    def test_fork_with_unsuccessful_reported_commit_status_cannot_proceed(self):
        responses = self.pr_check_api(pr=self.fork_pr, statuses=[{"context": "review", "state": "pending"}])
        with patch.object(beta_source, "api", side_effect=lambda path, **kwargs: responses[path]):
            with self.assertRaisesRegex(beta_source.BetaError, "unsuccessful commit statuses"):
                beta_source.require_pr_checks(self.fork_pr)

    def test_workflow_requires_exact_source_identity_and_base_repository(self):
        fork_run = self.workflow_run(pr=self.fork_pr)
        self.assertTrue(beta_source.workflow_matches_pr(fork_run, self.fork_pr))
        self.assertTrue(beta_source.workflow_matches_pr(self.workflow_run(), self.pr))
        variants = (
            {"event": "push"},
            {"head_sha": "e" * 40},
            {"head_branch": "feat/other"},
            {"head_repository": BASE_REPOSITORY},
            {"head_repository": {**FORK_REPOSITORY, "full_name": "another/CloudNow"}},
            {"head_repository": {**FORK_REPOSITORY, "id": FORK_REPOSITORY["id"] + 1}},
            {"repository": FORK_REPOSITORY},
            {"repository": {**BASE_REPOSITORY, "id": FORK_REPOSITORY["id"]}},
            {"pull_requests": [{"number": self.pr["number"], "head": {"sha": self.fork_pr["sha"]}}]},
            {"pull_requests": [{"number": self.fork_pr["number"], "head": {"sha": "e" * 40}}]},
            {"pull_requests": None},
        )
        for variant in variants:
            with self.subTest(variant=variant):
                self.assertFalse(beta_source.workflow_matches_pr({**fork_run, **variant}, self.fork_pr))

        self.assertFalse(beta_source.workflow_matches_pr({**self.workflow_run(), "pull_requests": []}, self.pr))
        self.assertTrue(beta_source.workflow_matches_pr({**fork_run, "pull_requests": [
            {"number": self.fork_pr["number"], "head": {"sha": self.fork_pr["sha"]}}
        ]}, self.fork_pr))

    def test_rejects_workflow_rename(self):
        responses = self.pr_check_api(files=[{"filename": "notes.txt",
                                             "previous_filename": ".github/workflows/tests.yml"}])
        with patch.object(beta_source, "api", side_effect=lambda path, **kwargs: responses[path]):
            with self.assertRaisesRegex(beta_source.BetaError, "changes workflow files"):
                beta_source.require_pr_checks(self.pr)

    def test_rejects_protected_release_and_local_action_changes_even_when_reviewed(self):
        for path in ("Scripts/Release/sign-testflight.sh", ".github/actions/setup/action.yml",
                     "Scripts/.gitattributes", ".gitmodules", ".lfsconfig"):
            responses = self.pr_check_api(files=[{"filename": "notes.txt", "previous_filename": path}])
            with self.subTest(path=path), patch.dict(os.environ, {"REVIEW_SENSITIVE_CHANGES": "true"}), patch.object(
                beta_source, "api", side_effect=lambda endpoint, **kwargs: responses[endpoint]
            ), self.assertRaisesRegex(beta_source.BetaError, "changes trusted release or CI files"):
                beta_source.require_pr_checks(self.pr)

    def test_sensitive_build_and_test_files_require_explicit_review(self):
        for path in ("Scripts/validate_coverage.py", "CloudNow.xcodeproj/project.pbxproj", "Package.resolved"):
            responses = self.pr_check_api(files=[{"filename": path}])
            with self.subTest(path=path), patch.object(
                beta_source, "api", side_effect=lambda endpoint, **kwargs: responses[endpoint]
            ):
                with patch.dict(os.environ, {"REVIEW_SENSITIVE_CHANGES": "false"}), self.assertRaisesRegex(
                    beta_source.BetaError, "security-sensitive build or CI files"
                ):
                    beta_source.require_pr_checks(self.pr)
                with patch.dict(os.environ, {"REVIEW_SENSITIVE_CHANGES": "true"}):
                    beta_source.require_pr_checks(self.pr)

    def test_latest_matching_workflow_attempt_must_pass(self):
        for pr in (self.pr, self.fork_pr):
            older = self.workflow_run(pr=pr)
            latest = self.workflow_run(attempt=2, conclusion="failure", pr=pr)
            unrelated = self.workflow_run(attempt=3, pr=pr)
            unrelated["head_sha"] = "d" * 40
            with self.subTest(pr=pr["number"]), patch.object(beta_source, "api", return_value=[
                {"workflow_runs": [older, latest, unrelated]}
            ]):
                with self.assertRaisesRegex(beta_source.BetaError, "not completed successfully"):
                    beta_source.require_workflow_success(pr, "tests.yml", "Tests")
                latest["conclusion"] = "success"
                beta_source.require_workflow_success(pr, "tests.yml", "Tests")


class CombinedCommitTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        directory = Path(temporary.name)
        self.remote = directory / "remote.git"
        self.seed = directory / "seed"
        self.checkout = directory / "checkout"
        self.git(directory, "init", "--bare", str(self.remote))
        self.git(directory, "init", "--initial-branch=main", str(self.seed))
        self.git(self.seed, "config", "user.name", "Test")
        self.git(self.seed, "config", "user.email", "test@example.com")
        (self.seed / "common.txt").write_text("base\n")
        self.git(self.seed, "add", ".")
        self.git(self.seed, "commit", "-m", "Base")
        self.base = self.git(self.seed, "rev-parse", "HEAD")
        self.git(self.seed, "remote", "add", "origin", str(self.remote))
        self.git(self.seed, "push", "origin", "main")

    @staticmethod
    def git(directory, *args):
        result = subprocess.run(["git", *args], cwd=directory, check=True, capture_output=True, text=True)
        return result.stdout.strip()

    def make_pr(self, number, filename, contents, *, repository=BASE_REPOSITORY):
        branch = f"feat/example-{number}"
        self.git(self.seed, "checkout", "-b", branch, self.base)
        path = self.seed / filename
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(contents)
        self.git(self.seed, "add", ".")
        self.git(self.seed, "commit", "-m", branch)
        self.git(self.seed, "push", "origin", f"HEAD:refs/pull/{number}/head")
        return {"number": number, "branch": branch, "sha": self.git(self.seed, "rev-parse", "HEAD"),
                "repository": repository["full_name"], "repository_id": repository["id"]}

    def clone_checkout(self):
        self.git(self.seed.parent, "clone", "--branch", "main", str(self.remote), str(self.checkout))
        self.git(self.checkout, "checkout", "--detach", self.base)
        original_directory = os.getcwd()
        os.chdir(self.checkout)
        self.addCleanup(os.chdir, original_directory)

    def test_combines_all_prs_and_uses_lease_for_cleanup(self):
        first = self.make_pr(150, "first.txt", "first\n")
        second = self.make_pr(151, "second.txt", "second\n", repository=FORK_REPOSITORY)
        self.clone_checkout()
        prs = [first, second]
        commit = beta_source.combine(self.base, prs)
        for sha in (self.base, first["sha"], second["sha"]):
            self.git(self.checkout, "merge-base", "--is-ancestor", sha, commit)
        self.assertEqual((self.checkout / "first.txt").read_text(), "first\n")
        self.assertEqual((self.checkout / "second.txt").read_text(), "second\n")

        manifest = {"base_sha": self.base, "commit_sha": commit, "prs": prs}
        with patch.dict(os.environ, {
            "GITHUB_RUN_ID": "123", "GITHUB_SHA": self.base,
            "SOURCE_SHA": commit, "SOURCE_MANIFEST": json.dumps(manifest),
        }):
            ref = beta_source.candidate_ref()
            beta_source.git("push", f"--force-with-lease={ref}:", "origin", f"{commit}:{ref}")
            with self.assertRaises(beta_source.BetaError):
                beta_source.git("push", f"--force-with-lease={ref}:", "origin", f"{self.base}:{ref}")
            self.git(self.checkout, "push", "--force", "origin", f"{self.base}:{ref}")
            with self.assertRaises(beta_source.BetaError):
                beta_source.cleanup()
            self.git(self.checkout, "push", "origin", f"{commit}:{ref}")
            beta_source.cleanup()
            beta_source.cleanup()
            self.assertEqual(self.git(self.checkout, "ls-remote", "origin", ref), "")
            self.assertTrue(self.git(self.checkout, "ls-remote", "origin", "refs/heads/main"))

    def test_rejects_moved_fork_pull_request_ref(self):
        pr = self.make_pr(160, "first.txt", "first\n", repository=FORK_REPOSITORY)
        self.clone_checkout()
        (self.seed / "first.txt").write_text("changed\n")
        self.git(self.seed, "add", ".")
        self.git(self.seed, "commit", "-m", "Advance fork source")
        self.git(self.seed, "push", "origin", "HEAD:refs/pull/160/head")

        with self.assertRaisesRegex(beta_source.BetaError, "Fetched commit does not match PR #160"):
            beta_source.combine(self.base, [pr])
        self.assertEqual(self.git(self.checkout, "rev-parse", "HEAD"), self.base)

    def test_rejects_deleted_fork_pull_request_ref(self):
        pr = self.make_pr(160, "first.txt", "first\n", repository=FORK_REPOSITORY)
        self.clone_checkout()
        self.git(self.seed, "push", "origin", ":refs/pull/160/head")

        with self.assertRaisesRegex(beta_source.BetaError, "Git fetch failed"):
            beta_source.combine(self.base, [pr])
        self.assertEqual(self.git(self.checkout, "rev-parse", "HEAD"), self.base)

    def test_stops_on_conflict(self):
        first = self.make_pr(150, "common.txt", "first\n")
        second = self.make_pr(151, "common.txt", "second\n")
        self.clone_checkout()
        with self.assertRaisesRegex(beta_source.BetaError, "PR #151 conflicts.*common.txt"):
            beta_source.combine(self.base, [first, second])
        self.assertEqual(self.git(self.checkout, "status", "--porcelain"), "")

    def test_rejects_workflow_changes_in_git_even_if_api_omitted_them(self):
        pr = self.make_pr(150, ".github/workflows/example.yml", "name: Example\n")
        self.clone_checkout()
        with self.assertRaisesRegex(beta_source.BetaError, "PR #150 changes workflow files"):
            beta_source.combine(self.base, [pr])

    def test_rejects_protected_release_changes_in_git_even_if_reviewed(self):
        pr = self.make_pr(160, "Scripts/Release/example.py", "print('unsafe')\n", repository=FORK_REPOSITORY)
        self.clone_checkout()
        with patch.dict(os.environ, {"REVIEW_SENSITIVE_CHANGES": "true"}), self.assertRaisesRegex(
            beta_source.BetaError, "PR #160 changes trusted release or CI files"
        ):
            beta_source.combine(self.base, [pr])

    def test_detects_sensitive_git_changes_and_allows_explicit_review(self):
        pr = self.make_pr(160, "Scripts/validate_coverage.py", "print('coverage')\n", repository=FORK_REPOSITORY)
        self.clone_checkout()
        with patch.dict(os.environ, {"REVIEW_SENSITIVE_CHANGES": "false"}), self.assertRaisesRegex(
            beta_source.BetaError, "PR #160 changes security-sensitive build or CI files"
        ):
            beta_source.combine(self.base, [pr])
        with patch.dict(os.environ, {"REVIEW_SENSITIVE_CHANGES": "true"}):
            commit = beta_source.combine(self.base, [pr])
            self.git(self.checkout, "merge-base", "--is-ancestor", pr["sha"], commit)


if __name__ == "__main__":
    unittest.main()
