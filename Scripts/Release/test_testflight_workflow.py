"""Exercise the TestFlight workflow's group selection without uploading a build."""

from pathlib import Path
import subprocess
import tempfile
from textwrap import dedent
import unittest


WORKFLOW = (Path(__file__).resolve().parents[2] / ".github/workflows/testflight.yml").read_text(encoding="utf-8")
AUTHORIZE = WORKFLOW.split("\n  authorize:\n", 1)[1].split("\n      - name: Validate version", 1)[0]


class TestFlightWorkflowTests(unittest.TestCase):
    def test_only_stable_dispatch_offers_both_groups_by_default(self):
        dispatch, reusable = WORKFLOW.split("\n  workflow_call:\n", 1)
        for key, group in (("include_external_testers", "Stable"), ("include_beta_testers", "Beta")):
            with self.subTest(group=group):
                self.assertIn(
                    f"      {key}:\n        description: Include external {group} testers\n"
                    "        type: boolean\n        default: true\n", dispatch,
                )
                self.assertNotIn(key, reusable.split("\n    secrets:\n", 1)[0])
                self.assertIn("INCLUDE_" + group.upper() + ": ${{ inputs." + key + " }}", AUTHORIZE)

    def authorize(self, stable, beta, *, beta_release=False):
        workflow = "pr-beta-release.yml" if beta_release else "testflight.yml"
        script = dedent(AUTHORIZE.split("\n        run: |\n", 1)[1])
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "outputs"
            env = {
                "GITHUB_ACTOR": "owenselles", "TRIGGERING_ACTOR": "owenselles", "ACTOR_ID": "16057141",
                "GITHUB_REPOSITORY": "owenselles/CloudNow", "REPOSITORY_ID": "1207891965",
                "GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_RUN_ATTEMPT": "1", "GITHUB_REF": "refs/heads/main",
                "GITHUB_WORKFLOW_REF": f"owenselles/CloudNow/.github/workflows/{workflow}@refs/heads/main",
                "BETA_SOURCE_SHA": "a" * 40 if beta_release else "", "SOURCE_MANIFEST": "{}" if beta_release else "",
                "BETA_ARCHIVE_ID": "123" if beta_release else "", "BETA_ARCHIVE_SHA256": "b" * 64 if beta_release else "",
                "INCLUDE_STABLE": stable, "INCLUDE_BETA": beta, "GITHUB_OUTPUT": str(output),
            }
            subprocess.run(["bash"], input=script, text=True, cwd=directory, env=env, check=True, timeout=5)
            return dict(line.split("=", 1) for line in output.read_text(encoding="utf-8").splitlines())

    def test_stable_group_checkboxes_are_independent(self):
        for stable, beta, groups in (
            ("true", "true", "Stable Beta"), ("true", "false", "Stable"),
            ("false", "true", "Beta"), ("false", "false", ""),
        ):
            with self.subTest(stable=stable, beta=beta):
                outputs = self.authorize(stable, beta)
                self.assertEqual(outputs["mode"], "stable")
                self.assertEqual(outputs["tester_groups"], groups)

    def test_beta_release_always_targets_only_beta(self):
        for stable, beta in (("", ""), ("true", "false"), ("true", "true")):
            with self.subTest(stable=stable, beta=beta):
                outputs = self.authorize(stable, beta, beta_release=True)
                self.assertEqual(outputs["mode"], "beta")
                self.assertEqual(outputs["tester_groups"], "Beta")

    def test_preflight_and_distribution_share_the_authorized_groups(self):
        self.assertIn("tester_groups: ${{ steps.authorize.outputs.tester_groups }}", AUTHORIZE)
        release = WORKFLOW.split("\n  release:\n", 1)[1]
        config, steps = release.split("\n    steps:\n", 1)
        self.assertIn("TESTFLIGHT_GROUPS: ${{ needs.authorize.outputs.tester_groups }}", config)
        self.assertNotIn("TESTFLIGHT_GROUPS:", steps)
        for step in ("Verify external TestFlight groups before upload", "Distribute to external TestFlight testers"):
            self.assertIn(f"- name: {step}\n" + "        if: ${{ env.TESTFLIGHT_GROUPS != '' }}", steps)


if __name__ == "__main__":
    unittest.main()
