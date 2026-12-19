#!/usr/bin/env python3
"""Regression tests for selecting and assigning external TestFlight groups."""

import importlib.util
import io
import os
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import ANY, Mock, patch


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
                env = self.environment(name) | {"WHAT_TO_TEST": "Test notes"}
                with patch.dict(os.environ, env, clear=True):
                    with patch.multiple(distribution, **replacements), redirect_stdout(io.StringIO()):
                        distribution.main()
                replacements["find_external_group"].assert_called_once_with(client, "app", name)
                replacements["set_what_to_test"].assert_called_once_with(client, "build", "en-US", "Test notes")
                replacements["add_group_access"].assert_called_once_with(client, "build", identifier, name)
                replacements["wait_for_approval"].assert_called_once_with(client, "build", ANY, name)
                client.close.assert_called_once()


if __name__ == "__main__":
    unittest.main()
