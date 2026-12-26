#!/usr/bin/env python3
"""Regression tests for selecting and assigning external TestFlight groups."""

import importlib.util
import io
import os
import tempfile
import time
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import ANY, Mock, patch
from urllib.parse import parse_qs, urlsplit


spec = importlib.util.spec_from_file_location("distribute_testflight", Path(__file__).with_name("distribute-testflight.py"))
distribution = importlib.util.module_from_spec(spec)
spec.loader.exec_module(distribution)


def group(identifier, name, internal=False):
    return {"id": identifier, "attributes": {"name": name, "isInternalGroup": internal}}


class TestExternalGroups(unittest.TestCase):
    def setUp(self):
        self.client = Mock()
        self.client.list_resources.return_value = [
            group("beta-internal", "Beta", internal=True),
            group("beta-external", "Beta"),
            group("stable-external", "Stable"),
        ]

    def test_selects_exact_external_groups_in_one_lookup(self):
        selected = distribution.find_external_groups(self.client, "app", ["Stable", "Beta"])
        self.assertEqual(selected, {"Stable": "stable-external", "Beta": "beta-external"})
        self.client.list_resources.assert_called_once_with("/apps/app/betaGroups", ANY)

    def test_rejects_missing_or_ambiguous_group(self):
        invalid_groups = (
            [group("internal", "Beta", internal=True)],
            [group("first", "Beta"), group("second", "Beta")],
        )
        for groups in invalid_groups:
            with self.subTest(groups=groups):
                self.client.list_resources.return_value = [group("stable", "Stable"), *groups]
                with self.assertRaises(distribution.ReleaseError):
                    distribution.find_external_groups(self.client, "app", ["Stable", "Beta"])

    def test_assigns_both_groups_in_one_request(self):
        groups = distribution.find_external_groups(self.client, "app", ["Stable", "Beta"])
        self.client.list_resources.return_value = []
        with redirect_stdout(io.StringIO()):
            distribution.add_group_access(self.client, "new-build", groups)
        self.client.request.assert_called_once_with(
            "POST", "/builds/new-build/relationships/betaGroups",
            {"data": [{"type": "betaGroups", "id": "stable-external"},
                      {"type": "betaGroups", "id": "beta-external"}]},
        )

    def test_only_adds_missing_group(self):
        self.client.list_resources.side_effect = [[{"id": "build"}], [{"id": "other"}]]
        with redirect_stdout(io.StringIO()):
            distribution.add_group_access(self.client, "build", {"Stable": "stable-external", "Beta": "beta-external"})
        self.client.request.assert_called_once_with(
            "POST", "/builds/build/relationships/betaGroups",
            {"data": [{"type": "betaGroups", "id": "beta-external"}]},
        )

    def test_existing_assignment_is_idempotent(self):
        self.client.list_resources.return_value = [{"id": "build"}]
        with redirect_stdout(io.StringIO()):
            distribution.add_group_access(self.client, "build", {"Beta": "beta-external"})
        self.client.request.assert_not_called()


class TestDistribution(unittest.TestCase):
    def environment(self, groups):
        return {
            "ASC_KEY_ID": "AAAAAAAAAA",
            "ASC_ISSUER_ID": "00000000-0000-0000-0000-000000000000",
            "ASC_PRIVATE_KEY": "fake key",
            "APPLE_BUNDLE_ID": "example.cloudnow",
            "VERSION": "1.8.0",
            "BUILD_NUMBER": "43",
            "TESTFLIGHT_GROUPS": groups,
        }

    def test_rejects_unknown_duplicate_or_empty_groups_before_api_access(self):
        for groups in ("Testers", "Beta Unknown", "Stable Stable", ""):
            with self.subTest(groups=groups), patch.dict(os.environ, self.environment(groups), clear=True), \
                    patch.object(distribution, "AppStoreConnect") as connect:
                with self.assertRaisesRegex(distribution.ReleaseError, "TESTFLIGHT_GROUPS"):
                    distribution.main()
                connect.assert_not_called()

    def test_rejects_invalid_build_number_before_api_access(self):
        for build_number in ("12.", "12.01", "12.1.2.3", "12.100"):
            with self.subTest(build_number=build_number), patch.dict(
                os.environ, self.environment("Stable") | {"BUILD_NUMBER": build_number}, clear=True
            ), patch.object(distribution, "AppStoreConnect") as connect:
                with self.assertRaisesRegex(distribution.ReleaseError, "BUILD_NUMBER is not a valid build number"):
                    distribution.main()
                connect.assert_not_called()

    def test_find_build_matches_exact_dotted_build_number(self):
        for build_number in ("12.1", "12.1.2", "12.1.0"):
            with self.subTest(build_number=build_number):
                client = Mock()
                expected = {
                    "id": "build",
                    "attributes": {"version": build_number, "processingState": "VALID"},
                    "relationships": {"preReleaseVersion": {"data": {"id": "version"}}},
                }
                client.request.return_value = {
                    "data": [{**expected, "id": "other", "attributes": {**expected["attributes"], "version": "12"}}, expected],
                    "included": [{"id": "version", "attributes": {"version": "1.8.0", "platform": "TV_OS"}}],
                }
                with redirect_stdout(io.StringIO()):
                    build = distribution.find_build(client, "app", "1.8.0", build_number, time.monotonic() + 1)

                self.assertEqual(build, expected)
                method, url = client.request.call_args.args
                self.assertEqual(method, "GET")
                self.assertEqual(urlsplit(url).path, "/builds")
                self.assertEqual(parse_qs(urlsplit(url).query)["filter[version]"], [build_number])

    def test_writes_multiline_notes_to_app_store_connect(self):
        client = Mock()
        client.list_resources.return_value = []
        notes = "Verify login.\nCheck streaming."

        with redirect_stdout(io.StringIO()):
            distribution.set_what_to_test(client, "build", "en-US", notes)

        client.request.assert_called_once_with(
            "POST", "/betaBuildLocalizations",
            {"data": {"type": "betaBuildLocalizations", "attributes": {"locale": "en-US", "whatsNew": notes},
                      "relationships": {"build": {"data": {"type": "builds", "id": "build"}}}}},
        )

    def test_preflight_has_no_build_side_effects(self):
        client = Mock()
        client.list_resources.return_value = [group("stable", "Stable"), group("beta", "Beta")]
        replacements = {
            "AppStoreConnect": Mock(return_value=client),
            "find_app": Mock(return_value=("app", "en-US")),
            "find_build": Mock(),
        }
        with patch.dict(os.environ, self.environment("Stable Beta"), clear=True):
            with patch.multiple(distribution, **replacements), redirect_stdout(io.StringIO()):
                distribution.main(check_groups_only=True)
        client.list_resources.assert_called_once_with("/apps/app/betaGroups", ANY)
        replacements["find_build"].assert_not_called()
        client.request.assert_not_called()
        client.close.assert_called_once()

    def test_missing_second_group_stops_before_upload_or_distribution(self):
        for preflight in (True, False):
            with self.subTest(preflight=preflight), patch.dict(os.environ, self.environment("Stable Beta"), clear=True), \
                    patch.object(distribution, "AppStoreConnect") as connect, \
                    patch.object(distribution, "find_app", return_value=("app", "en-US")):
                client = connect.return_value
                client.list_resources.return_value = [group("stable", "Stable"), group("internal", "Beta", internal=True)]
                with self.assertRaisesRegex(distribution.ReleaseError, "Beta"):
                    distribution.main(check_groups_only=preflight)
                client.request.assert_not_called()
                client.close.assert_called_once()

    def test_selected_groups_share_notes_notifications_and_review(self):
        for groups, stable_release in (("Beta", False), ("Stable", True), ("Beta", True), ("Stable Beta", True)):
            with self.subTest(groups=groups, stable_release=stable_release), tempfile.TemporaryDirectory() as directory:
                client = Mock()
                client.list_resources.return_value = [group("stable", "Stable"), group("beta", "Beta")]
                replacements = {
                    "AppStoreConnect": Mock(return_value=client),
                    "find_app": Mock(return_value=("app", "en-US")),
                    "find_build": Mock(return_value={"id": "build"}),
                    "set_what_to_test": Mock(),
                    "enable_automatic_tester_notifications": Mock(),
                    "add_group_access": Mock(),
                    "submit_for_review": Mock(return_value={"attributes": {"betaReviewState": "WAITING_FOR_REVIEW"}}),
                    "wait_for_approval": Mock(),
                }
                build_number = "12.1.2" if stable_release else "12.1"
                expected_notes = "Test login.\nCheck C:\\new\nCheck streaming."
                # The Beta resolver has already processed its user-entered notes.
                notes = r"Test login.\nCheck C:\\new" + "\nCheck streaming." if stable_release else expected_notes
                summary = Path(directory) / "summary"
                env = self.environment(groups) | {
                    "BUILD_NUMBER": build_number, "WHAT_TO_TEST": notes, "GITHUB_STEP_SUMMARY": str(summary),
                }
                with patch.dict(os.environ, env, clear=True):
                    with patch.multiple(distribution, **replacements), redirect_stdout(io.StringIO()):
                        distribution.main(decode_notes=stable_release)
                selected = {name: name.lower() for name in groups.split()}
                label = " and ".join(selected)
                replacements["find_build"].assert_called_once_with(client, "app", "1.8.0", build_number, ANY)
                replacements["set_what_to_test"].assert_called_once_with(client, "build", "en-US", expected_notes)
                replacements["enable_automatic_tester_notifications"].assert_called_once_with(client, "build")
                replacements["add_group_access"].assert_called_once_with(client, "build", selected)
                replacements["submit_for_review"].assert_called_once_with(client, "build")
                replacements["wait_for_approval"].assert_called_once_with(client, "build", ANY, label)
                self.assertIn(f"eligible testers in {label}.", summary.read_text(encoding="utf-8"))
                client.close.assert_called_once()


if __name__ == "__main__":
    unittest.main()
