#!/usr/bin/env python3
"""Regression tests for selecting and assigning external TestFlight groups."""

import importlib.util
import io
import os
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

    def test_selects_exact_external_group(self):
        for name, identifier in (("Beta", "beta-external"), ("Stable", "stable-external")):
            with self.subTest(group=name):
                self.assertEqual(distribution.find_external_group(self.client, "app", name), identifier)

    def test_rejects_missing_or_ambiguous_group(self):
        invalid_groups = (
            [group("internal", "Beta", internal=True)],
            [group("first", "Beta"), group("second", "Beta")],
        )
        for groups in invalid_groups:
            with self.subTest(groups=groups):
                self.client.list_resources.return_value = groups
                with self.assertRaises(distribution.ReleaseError):
                    distribution.find_external_group(self.client, "app", "Beta")

    def test_assigns_build_only_to_selected_group(self):
        group_id = distribution.find_external_group(self.client, "app", "Stable")
        self.client.list_resources.return_value = []
        with redirect_stdout(io.StringIO()):
            distribution.add_group_access(self.client, "new-build", group_id, "Stable")
        self.client.request.assert_called_once_with(
            "POST",
            "/betaGroups/stable-external/relationships/builds",
            {"data": [{"type": "builds", "id": "new-build"}]},
        )

    def test_existing_assignment_is_idempotent(self):
        self.client.list_resources.return_value = [{"id": "build"}]
        with redirect_stdout(io.StringIO()):
            distribution.add_group_access(self.client, "build", "beta-external", "Beta")
        self.client.request.assert_not_called()


class TestDistribution(unittest.TestCase):
    def environment(self, name):
        return {
            "ASC_KEY_ID": "AAAAAAAAAA",
            "ASC_ISSUER_ID": "00000000-0000-0000-0000-000000000000",
            "ASC_PRIVATE_KEY": "fake key",
            "APPLE_BUNDLE_ID": "example.cloudnow",
            "VERSION": "1.8.0",
            "BUILD_NUMBER": "43",
            "TESTFLIGHT_GROUP": name,
        }

    def test_rejects_unknown_group_before_api_access(self):
        with patch.dict(os.environ, self.environment("Testers"), clear=True):
            with patch.object(distribution, "AppStoreConnect") as connect:
                with self.assertRaisesRegex(distribution.ReleaseError, "Beta.*Stable"):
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
        replacements = {
            "AppStoreConnect": Mock(return_value=client),
            "find_app": Mock(return_value=("app", "en-US")),
            "find_external_group": Mock(return_value="beta-external"),
            "find_build": Mock(),
            "add_group_access": Mock(),
        }
        with patch.dict(os.environ, self.environment("Beta"), clear=True):
            with patch.multiple(distribution, **replacements), redirect_stdout(io.StringIO()):
                distribution.main(check_group_only=True)
        replacements["find_external_group"].assert_called_once_with(client, "app", "Beta")
        replacements["find_build"].assert_not_called()
        replacements["add_group_access"].assert_not_called()
        client.close.assert_called_once()

    def test_selected_group_is_used_through_external_review(self):
        for name, identifier in (("Beta", "beta-external"), ("Stable", "stable-external")):
            with self.subTest(group=name):
                client = Mock()
                replacements = {
                    "AppStoreConnect": Mock(return_value=client),
                    "find_app": Mock(return_value=("app", "en-US")),
                    "find_external_group": Mock(return_value=identifier),
                    "find_build": Mock(return_value={"id": "build"}),
                    "set_what_to_test": Mock(),
                    "enable_automatic_tester_notifications": Mock(),
                    "add_group_access": Mock(),
                    "submit_for_review": Mock(return_value={"attributes": {"betaReviewState": "WAITING_FOR_REVIEW"}}),
                    "wait_for_approval": Mock(),
                }
                build_number = "12.1" if name == "Beta" else "12.1.2"
                expected_notes = "Test login.\nCheck C:\\new\nCheck streaming."
                # The Beta resolver has already processed its user-entered notes.
                notes = expected_notes if name == "Beta" else r"Test login.\nCheck C:\\new" + "\nCheck streaming."
                env = self.environment(name) | {"BUILD_NUMBER": build_number, "WHAT_TO_TEST": notes}
                with patch.dict(os.environ, env, clear=True):
                    with patch.multiple(distribution, **replacements), redirect_stdout(io.StringIO()):
                        distribution.main(decode_notes=name == "Stable")
                replacements["find_external_group"].assert_called_once_with(client, "app", name)
                replacements["find_build"].assert_called_once_with(client, "app", "1.8.0", build_number, ANY)
                replacements["set_what_to_test"].assert_called_once_with(client, "build", "en-US", expected_notes)
                replacements["add_group_access"].assert_called_once_with(client, "build", identifier, name)
                replacements["wait_for_approval"].assert_called_once_with(client, "build", ANY, name)
                client.close.assert_called_once()


if __name__ == "__main__":
    unittest.main()
