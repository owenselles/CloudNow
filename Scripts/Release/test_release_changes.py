import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from release_changes import classify_push, requires_release


class ReleasePathTests(unittest.TestCase):
    def test_only_non_app_paths_skip_release(self):
        paths = (
            "README.md", "CONTRIBUTING.md", "AGENTS.md", "CLAUDE.md", "LICENSE",
            "index.html", "privacy.html", ".gitlab-ci.yml", ".gitlab-ci.yaml", ".gitignore",
            ".git-blame-ignore-revs", ".pre-commit-config.yaml", ".swiftformat", ".swiftlint.yml",
            "skills-lock.json", "Local.xcconfig.example", "CloudNow.xctestplan",
            "Documentation/TestFlight.md", "docs/community/discord/README.md",
            "Scripts/Release/sign-testflight.sh", "Scripts/Discord/discord.py", "Scripts/test.sh",
            ".github/workflows/build-ipa.yml", ".github/CODEOWNERS", ".gitlab/jobs/release.yml",
            ".agents/skills/SKILL.md", ".claude/skills/SKILL.md", "App Store Media/image.png",
            "CloudNowTests/Test.swift", "CloudNowUITests/Test.swift",
        )
        for path in paths:
            with self.subTest(path=path):
                self.assertFalse(requires_release([path]))
        self.assertFalse(requires_release(paths))
        self.assertFalse(requires_release([]))

    def test_app_project_and_unknown_paths_require_release(self):
        paths = (
            "CloudNow/App.swift", "CloudNow/Info.plist", "CloudNow/Resources/image.png",
            "CloudNow.xcodeproj/project.pbxproj", "Package.resolved", "new-build-config.yml",
            "Local.xcconfig", "README.md.backup", "ScriptsExtra/tool.sh", "CloudNowTestsExtra/unit.swift",
            "unknown.md", "cloudnowtests/unit.swift",
        )
        for path in paths:
            with self.subTest(path=path):
                self.assertTrue(requires_release([path]))
                self.assertTrue(requires_release(["README.md", "Scripts/test.sh", path]))


class MainPushReleaseTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.repository = self.directory / "repo"
        self.repository.mkdir()
        self.range_file = self.directory / "main-push-range.txt"
        self.git("init", "--initial-branch=main")
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.com")
        self.write("README.md", "Old docs\n")
        self.write("CloudNow/App.swift", "Old app\n")
        self.write("Scripts/test.sh", "Old script\n")
        self.before = self.commit("Initial")

    def git(self, *args):
        return subprocess.run(
            ["git", *args], cwd=self.repository, check=True, capture_output=True, text=True,
        ).stdout.strip()

    def write(self, path, content):
        destination = self.repository / path
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_text(content, encoding="utf-8")

    def commit(self, title):
        self.git("add", "--all")
        self.git("commit", "-m", title)
        return self.git("rev-parse", "HEAD")

    def record_range(self, before, head):
        self.range_file.write_text(f"{before}\n{head}\n", encoding="ascii")

    def decide(self, head, *, before=None, expected_head=None):
        self.record_range(self.before if before is None else before, head)
        return classify_push(self.range_file, head if expected_head is None else expected_head, cwd=self.repository)[0]

    def test_skips_documentation_and_script_changes(self):
        self.write("README.md", "New docs\n")
        (self.repository / "Scripts/test.sh").unlink()
        self.write(".github/workflows/build-ipa.yml", "name: Release\n")
        self.assertFalse(self.decide(self.commit("Non-app changes")))

    def test_requires_release_for_earlier_app_change_in_multi_commit_push(self):
        self.write("CloudNow/App.swift", "New app\n")
        self.commit("App change")
        self.write("README.md", "New docs\n")
        self.assertTrue(self.decide(self.commit("Docs change")))

    def test_skips_net_empty_range(self):
        self.write("CloudNow/App.swift", "New app\n")
        self.commit("App change")
        self.write("CloudNow/App.swift", "Old app\n")
        self.assertFalse(self.decide(self.commit("Revert app change")))

    def test_requires_release_for_app_file_deletion(self):
        (self.repository / "CloudNow/App.swift").unlink()
        self.assertTrue(self.decide(self.commit("Remove app code")))

    def test_rename_checks_both_old_and_new_paths(self):
        self.git("mv", "CloudNow/App.swift", "Scripts/App.swift")
        moved_out = self.commit("Move app code out")
        self.assertTrue(self.decide(moved_out))
        self.git("mv", "Scripts/App.swift", "CloudNow/App.swift")
        self.assertTrue(self.decide(self.commit("Move app code back"), before=moved_out))

    def test_uncertain_push_range_requires_release(self):
        self.write("README.md", "New docs\n")
        head = self.commit("Docs change")
        for before in ("invalid", "0" * 40, "f" * 40):
            with self.subTest(before=before):
                self.assertTrue(self.decide(head, before=before))

        for payload in (self.before, f"{self.before}\n{head}\nextra\n"):
            with self.subTest(payload=payload):
                self.range_file.write_text(payload, encoding="ascii")
                self.assertTrue(classify_push(self.range_file, head, cwd=self.repository)[0])
        self.range_file.unlink()
        self.assertTrue(classify_push(self.range_file, head, cwd=self.repository)[0])

    def test_stale_range_or_checkout_requires_release(self):
        self.write("README.md", "New docs\n")
        head = self.commit("Docs change")
        self.assertTrue(self.decide(head, expected_head=self.before))
        self.record_range(self.before, head)
        self.git("checkout", "--detach", self.before)
        self.assertTrue(classify_push(self.range_file, head, cwd=self.repository)[0])

    def test_cli_writes_workflow_output_and_summary(self):
        self.write("README.md", "New docs\n")
        head = self.commit("Docs change")
        self.record_range(self.before, head)
        output = self.directory / "output"
        summary = self.directory / "summary"
        environment = os.environ | {"GITHUB_OUTPUT": str(output), "GITHUB_STEP_SUMMARY": str(summary)}
        subprocess.run(
            [sys.executable, str(Path(__file__).with_name("release_changes.py").resolve()), str(self.range_file), head],
            cwd=self.repository, env=environment, check=True, capture_output=True,
        )
        self.assertEqual(output.read_text(), "release_required=false\n")
        self.assertIn("IPA release skipped", summary.read_text())


if __name__ == "__main__":
    unittest.main()
