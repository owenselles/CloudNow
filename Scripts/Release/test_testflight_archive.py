import hashlib
import io
import os
from pathlib import Path
import plistlib
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import testflight_archive as archive_validation


BUNDLE_ID = "com.example.CloudNow"
VERSION = "1.2"
BUILD_NUMBER = "12.1.2"
ROOT = archive_validation.ARCHIVE_ROOT


class TestFlightArchiveTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.root = self.directory / ROOT
        self.app = self.root / archive_validation.APP_PATH
        self.app.mkdir(parents=True)
        executable = self.app / "CloudNow"
        executable.write_bytes(b"executable fixture")
        executable.chmod(0o755)
        self.write_app_info()
        self.write_archive_info()
        self.destination = self.directory / "destination"

    def write_app_info(self, **overrides):
        info = {
            "CFBundleIdentifier": BUNDLE_ID,
            "CFBundleShortVersionString": VERSION,
            "CFBundleVersion": BUILD_NUMBER,
            "CFBundlePackageType": "APPL",
            "CFBundleExecutable": "CloudNow",
            "DTSDKName": "appletvos27.2",
            "MinimumOSVersion": "26.2",
        }
        (self.app / "Info.plist").write_bytes(plistlib.dumps(info | overrides))

    def write_archive_info(self, application_path="Applications/CloudNow.app"):
        properties = {"ApplicationPath": application_path}
        (self.root / "Info.plist").write_bytes(plistlib.dumps({"ApplicationProperties": properties}))

    def make_archive(self, extra_members=()):
        path = self.directory / "archive.tar.gz"
        with tarfile.open(path, "w:gz") as archive:
            archive.add(self.root, arcname=ROOT)
            for member, data in extra_members:
                archive.addfile(member, io.BytesIO(data) if data else None)
        return path, hashlib.sha256(path.read_bytes()).hexdigest()

    def extract(self, extra_members=(), sha256=None, **inputs):
        path, digest = self.make_archive(extra_members)
        options = {"bundle_id": BUNDLE_ID, "version": VERSION, "build_number": BUILD_NUMBER}
        archive_validation.extract_archive(path, sha256 or digest, self.destination, **(options | inputs))

    def assert_rejected(self, extra_members=(), **inputs):
        with self.assertRaises(archive_validation.ArchiveError):
            self.extract(extra_members, **inputs)
        self.assertFalse((self.destination / ROOT).exists())

    @staticmethod
    def member(name, kind=tarfile.REGTYPE, link=""):
        member = tarfile.TarInfo(name)
        member.type = kind
        member.linkname = link
        return member, b""

    def test_extracts_valid_archive_with_internal_framework_links(self):
        framework = self.app / "Frameworks/Example.framework"
        version = framework / "Versions/A"
        version.mkdir(parents=True)
        (version / "Example").write_bytes(b"framework fixture")
        (framework / "Versions/Current").symlink_to("A")
        (framework / "Example").symlink_to("Versions/Current/Example")
        resources = self.app / "Resources"
        resources.mkdir()
        original = resources / "A.txt"
        original.write_text("fixture", encoding="utf-8")
        os.link(original, resources / "B.txt")

        self.extract()

        extracted = self.destination / ROOT / archive_validation.APP_PATH
        self.assertEqual((extracted / "Frameworks/Example.framework/Example").read_bytes(), b"framework fixture")
        self.assertEqual((extracted / "Resources/B.txt").read_text(encoding="utf-8"), "fixture")
        self.assertEqual((extracted / "Resources/A.txt").stat().st_ino, (extracted / "Resources/B.txt").stat().st_ino)
        self.assertTrue((extracted / "CloudNow").stat().st_mode & 0o111)

    def test_extracts_archive_produced_by_release_tar_command(self):
        resource = self.app / "Resource.txt"
        resource.write_text("fixture", encoding="utf-8")
        os.link(resource, self.app / "ResourceCopy.txt")
        (self.app / "ResourceLink.txt").symlink_to(resource.name)
        path = self.directory / "release.tar.gz"
        subprocess.run(
            ["tar", "-czf", str(path), "-C", str(self.directory), ROOT],
            env=os.environ | {"COPYFILE_DISABLE": "1"}, check=True, capture_output=True,
        )
        archive_validation.extract_archive(
            path, hashlib.sha256(path.read_bytes()).hexdigest(), self.destination,
            BUNDLE_ID, VERSION, BUILD_NUMBER,
        )
        extracted = self.destination / ROOT / archive_validation.APP_PATH
        self.assertEqual((extracted / "ResourceLink.txt").read_text(encoding="utf-8"), "fixture")
        self.assertEqual((extracted / "ResourceCopy.txt").read_text(encoding="utf-8"), "fixture")

    def test_rejects_mismatched_digest(self):
        self.assert_rejected(sha256="0" * 64)

    def test_requires_tvos_27_or_later_device_sdk_and_keeps_tvos_26_2_support(self):
        for overrides in (
            {"DTSDKName": "appletvos26.5"},
            {"DTSDKName": "appletvsimulator27.2"},
            {"DTSDKName": "appletvos"},
            {"MinimumOSVersion": "27.2"},
        ):
            with self.subTest(overrides=overrides):
                self.write_app_info(**overrides)
                self.assert_rejected()

    def test_accepts_newer_tvos_sdk_without_changing_the_deployment_target(self):
        self.write_app_info(DTSDKName="appletvos27.3")
        self.extract()

    def test_does_not_replace_an_existing_archive(self):
        self.extract()
        with self.assertRaises(archive_validation.ArchiveError):
            self.extract()
        self.assertTrue((self.destination / ROOT / archive_validation.APP_PATH).is_dir())

    def test_rejects_bundle_id_version_build_number_and_executable_mismatches(self):
        for overrides in (
            {"CFBundleIdentifier": "com.example.Different"},
            {"CFBundleShortVersionString": "1.3"},
            {"CFBundleVersion": "13"},
            {"CFBundleExecutable": "../different"},
        ):
            with self.subTest(overrides=overrides):
                self.write_app_info(**overrides)
                self.assert_rejected()

    def test_rejects_unexpected_archive_application_path(self):
        self.write_archive_info("../../Different.app")
        self.assert_rejected()

    def test_rejects_traversal_absolute_paths_and_unknown_roots(self):
        for name in ("../escape", "/absolute", "unexpected/file", f"{ROOT}/../escape", f"{ROOT}/a\\b"):
            with self.subTest(name=name):
                self.assert_rejected([self.member(name)])

    def test_rejects_duplicate_and_case_ambiguous_paths(self):
        for name in (f"{ROOT}/Info.plist", f"{ROOT}/info.PLIST"):
            with self.subTest(name=name):
                self.assert_rejected([self.member(name)])

    def test_rejects_unsafe_symbolic_and_hard_links(self):
        for kind, link in (
            (tarfile.SYMTYPE, "/etc/passwd"),
            (tarfile.SYMTYPE, "../../outside"),
            (tarfile.LNKTYPE, "outside"),
            (tarfile.LNKTYPE, f"{ROOT}/nonexistent"),
            (tarfile.LNKTYPE, f"{ROOT}/Products"),
        ):
            with self.subTest(kind=kind, link=link):
                self.assert_rejected([self.member(f"{ROOT}/link", kind, link)])

    def test_rejects_linked_parent_and_special_file(self):
        self.assert_rejected([
            self.member(f"{ROOT}/link", tarfile.SYMTYPE, "Products"),
            self.member(f"{ROOT}/link/nested"),
        ])
        self.assert_rejected([self.member(f"{ROOT}/fifo", tarfile.FIFOTYPE)])

    def test_rejects_directory_symbolic_link_cycle(self):
        left = self.root / "Left"
        right = self.root / "Right"
        left.mkdir()
        right.mkdir()
        (left / "link").symlink_to("../Right")
        (right / "link").symlink_to("../Left")
        self.assert_rejected()

    def test_rejects_application_link_outside_the_app_bundle(self):
        (self.app / "ArchiveInfo.plist").symlink_to("../../../Info.plist")
        self.assert_rejected()

    def test_rejects_missing_parent(self):
        self.assert_rejected([self.member(f"{ROOT}/missing/child")])

    def test_bounds_archive_sizes_and_members(self):
        for setting in ("MAX_ARCHIVE_BYTES", "MAX_EXTRACTED_BYTES", "MAX_MEMBERS"):
            with self.subTest(setting=setting), patch.object(archive_validation, setting, 1):
                self.assert_rejected()


if __name__ == "__main__":
    unittest.main()
