import importlib.util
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


class BetaSourceTests(unittest.TestCase):
    pr = {"number": 150, "branch": "feat/example", "sha": "b" * 40}

    def test_parse_pr_numbers_preserves_order(self):
        self.assertEqual(beta_source.parse_pr_numbers("151, 150, 152"), [151, 150, 152])
        self.assertEqual(beta_source.parse_pr_numbers("150"), [150])

    def test_parse_rejects_invalid_or_duplicate_numbers(self):
        for value in ("", "0", "-1", "150,", "150 151", "150,150", "#150"):
            with self.subTest(value=value), self.assertRaises(beta_source.BetaError):
                beta_source.parse_pr_numbers(value)

    def test_resolve_accepts_dotted_build_and_only_decodes_user_notes(self):
        for build_number in ("12.1", "12.1.2"):
            with self.subTest(build_number=build_number):
                environment = {
                    "PR_NUMBERS": "150",
                    "VERSION": "1.8.0",
                    "BUILD_NUMBER": build_number,
                    "GITHUB_SHA": "a" * 40,
                    "GITHUB_REPOSITORY": "owenselles/CloudNow",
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

    def test_resolve_rejects_invalid_build_number_before_pr_access(self):
        for build_number in ("12.", "12.01", "12.1.2.3", "12.100"):
            with self.subTest(build_number=build_number), patch.dict(os.environ, {
                "PR_NUMBERS": "150", "VERSION": "1.8.0", "BUILD_NUMBER": build_number,
            }, clear=True), patch.object(beta_source, "read_pr") as read_pr:
                with self.assertRaisesRegex(beta_source.BetaError, "Invalid TestFlight build number"):
                    beta_source.resolve()
                read_pr.assert_not_called()

    def test_verify_requires_original_base_and_heads(self):
        pr = {"number": 150, "branch": "feat/example", "sha": "b" * 40}
        manifest = {"base_sha": "a" * 40, "commit_sha": "c" * 40, "prs": [pr]}
        with patch.dict(os.environ, {
            "GITHUB_SHA": manifest["base_sha"],
            "SOURCE_SHA": manifest["commit_sha"],
            "SOURCE_MANIFEST": json.dumps(manifest),
        }), patch.object(beta_source, "read_pr", return_value=(pr, "Example")) as read_pr:
            beta_source.verify()
            read_pr.assert_called_once_with(150)
            read_pr.return_value = ({**pr, "sha": "d" * 40}, "Example")
            with self.assertRaisesRegex(beta_source.BetaError, "PR #150 changed"):
                beta_source.verify()
            with patch.dict(os.environ, {"SOURCE_SHA": "e" * 40}):
                with self.assertRaisesRegex(beta_source.BetaError, "selected source SHA"):
                    beta_source.verify()

    def workflow_run(self, attempt=1, conclusion="success"):
        return {"event": "pull_request", "head_sha": self.pr["sha"], "status": "completed",
                "pull_requests": [{"number": self.pr["number"], "head": {"sha": self.pr["sha"]}}],
                "run_number": 1, "run_attempt": attempt, "conclusion": conclusion}

    def pr_check_api(self, *, files=None, checks=None):
        sha = self.pr["sha"]
        codeql = {"app": {"slug": "github-advanced-security"}, "name": "CodeQL",
                  "status": "completed", "conclusion": "success"}
        return {
            "pulls/150/files": [files if files is not None else [{"filename": "CloudNow/App.swift"}]],
            "actions/workflows/tests.yml/runs": [{"workflow_runs": [self.workflow_run()]}],
            "actions/workflows/lint.yml/runs": [{"workflow_runs": [self.workflow_run()]}],
            f"commits/{sha}/check-runs": [{"check_runs": checks if checks is not None else [codeql]}],
            f"commits/{sha}/status": [{"statuses": [{"context": "CI", "state": "success"}]}],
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

    def test_rejects_workflow_rename(self):
        responses = self.pr_check_api(files=[{"filename": "notes.txt",
                                             "previous_filename": ".github/workflows/tests.yml"}])
        with patch.object(beta_source, "api", side_effect=lambda path, **kwargs: responses[path]):
            with self.assertRaisesRegex(beta_source.BetaError, "changes workflow files"):
                beta_source.require_pr_checks(self.pr)

    def test_latest_matching_workflow_attempt_must_pass(self):
        older = self.workflow_run()
        latest = self.workflow_run(attempt=2, conclusion="failure")
        unrelated = self.workflow_run(attempt=3)
        unrelated["head_sha"] = "d" * 40
        with patch.object(beta_source, "api", return_value=[{"workflow_runs": [older, latest, unrelated]}]):
            with self.assertRaisesRegex(beta_source.BetaError, "not completed successfully"):
                beta_source.require_workflow_success(self.pr, "tests.yml", "Tests")
            latest["conclusion"] = "success"
            beta_source.require_workflow_success(self.pr, "tests.yml", "Tests")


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

    def make_pr(self, number, filename, contents):
        branch = f"feat/example-{number}"
        self.git(self.seed, "checkout", "-b", branch, self.base)
        path = self.seed / filename
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(contents)
        self.git(self.seed, "add", ".")
        self.git(self.seed, "commit", "-m", branch)
        self.git(self.seed, "push", "origin", branch)
        return {"number": number, "branch": branch, "sha": self.git(self.seed, "rev-parse", "HEAD")}

    def clone_checkout(self):
        self.git(self.seed.parent, "clone", "--branch", "main", str(self.remote), str(self.checkout))
        self.git(self.checkout, "checkout", "--detach", self.base)
        original_directory = os.getcwd()
        os.chdir(self.checkout)
        self.addCleanup(os.chdir, original_directory)

    def test_combines_all_prs_and_uses_lease_for_cleanup(self):
        first = self.make_pr(150, "first.txt", "first\n")
        second = self.make_pr(151, "second.txt", "second\n")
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


if __name__ == "__main__":
    unittest.main()
