#!/usr/bin/env python3
"""Validate and extract an unsigned archive for publication or TestFlight signing."""

import argparse
from collections import defaultdict, deque
import hashlib
import os
from pathlib import Path, PurePosixPath
import plistlib
import posixpath
import re
import shutil
import sys
import tarfile
import tempfile
import unicodedata
from xml.parsers.expat import ExpatError

from testflight_inputs import is_valid_build_number


ARCHIVE_ROOT = "CloudNow.xcarchive"
APP_PATH = "Products/Applications/CloudNow.app"
MAX_ARCHIVE_BYTES = 2 * 1024**3
MAX_EXTRACTED_BYTES = 8 * 1024**3
MAX_MEMBERS = 100_000
MAX_PLIST_BYTES = 4 * 1024**2


class ArchiveError(ValueError):
    pass


def validate_release_inputs(bundle_id, version, build_number):
    if not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", bundle_id):
        raise ArchiveError("Invalid configured bundle identifier.")
    if not re.fullmatch(r"[0-9]{1,4}\.[0-9]{1,2}(?:\.[0-9]{1,2})?", version):
        raise ArchiveError("Invalid requested TestFlight version.")
    if not is_valid_build_number(build_number):
        raise ArchiveError("Invalid requested TestFlight build number.")


def read_plist(path):
    if path.is_symlink() or not path.is_file() or path.stat().st_size > MAX_PLIST_BYTES:
        raise ArchiveError("Invalid archive property list.")
    with path.open("rb") as file:
        try:
            value = plistlib.load(file)
        except (plistlib.InvalidFileException, ValueError, TypeError, ExpatError) as error:
            raise ArchiveError("Invalid archive property list.") from error
    if not isinstance(value, dict):
        raise ArchiveError("Expected an archive property list dictionary.")
    return value


def validate_app(app, bundle_id, version, build_number):
    validate_release_inputs(bundle_id, version, build_number)
    if app.is_symlink() or not app.is_dir():
        raise ArchiveError("Expected the CloudNow application directory.")
    info = read_plist(app / "Info.plist")
    for key, expected, message in (
        ("CFBundleIdentifier", bundle_id, "Application bundle identifier differs from the configured identifier."),
        ("CFBundleShortVersionString", version, "Application version differs from the requested TestFlight version."),
        ("CFBundleVersion", build_number, "Application build differs from the requested TestFlight build number."),
        ("CFBundlePackageType", "APPL", "Expected an application bundle."),
        ("MinimumOSVersion", "26.2", "Expected a tvOS 26.2 deployment target."),
    ):
        if info.get(key) != expected:
            raise ArchiveError(message)
    sdk = re.fullmatch(r"appletvos([0-9]+)\.[0-9]+", str(info.get("DTSDKName")))
    if not sdk or int(sdk.group(1)) < 27:
        raise ArchiveError("Expected the tvOS 27 SDK or later for a device build.")
    executable = info.get("CFBundleExecutable")
    if not isinstance(executable, str) or not re.fullmatch(r"[A-Za-z0-9_.-]+", executable) or executable in {".", ".."}:
        raise ArchiveError("Invalid application executable name.")
    binary = app / executable
    if binary.is_symlink() or not binary.is_file() or not binary.stat().st_mode & 0o111:
        raise ArchiveError("Expected the application executable.")
    validate_extracted_links(app.resolve())


def archive_member_name(name):
    parts = name.split("/")
    if (
        not name or "\\" in name or "\0" in name
        or parts[0] != ARCHIVE_ROOT or any(part in {"", ".", ".."} for part in parts)
    ):
        raise ArchiveError("Archive member is outside the expected archive layout.")
    return name


def filesystem_key(name):
    # macOS installations can be case-insensitive and Unicode-normalization-insensitive.
    return unicodedata.normalize("NFC", name).casefold()


def validate_symlink_name(member, name):
    link = member.linkname
    if not link or posixpath.isabs(link) or "\\" in link or "\0" in link:
        raise ArchiveError("Archive symbolic link has an unsafe target.")
    target = posixpath.normpath(posixpath.join(posixpath.dirname(name), link))
    archive_member_name(target)


def inspect_archive(archive):
    members = []
    paths = {}
    extracted_size = 0
    for member in archive:
        if len(members) >= MAX_MEMBERS:
            raise ArchiveError("Archive contains too many entries.")
        name = archive_member_name(member.name.rstrip("/") if member.isdir() else member.name)
        key = filesystem_key(name)
        if key in paths:
            raise ArchiveError("Archive contains duplicate or ambiguous paths.")
        if member.issparse() or not (member.isfile() or member.isdir() or member.issym() or member.islnk()):
            raise ArchiveError("Archive contains an unsupported file type.")
        if member.isfile():
            extracted_size += member.size
            if member.size < 0 or extracted_size > MAX_EXTRACTED_BYTES:
                raise ArchiveError("Archive exceeds the extracted size limit.")
        elif member.issym():
            validate_symlink_name(member, name)
        elif member.islnk():
            target = archive_member_name(member.linkname)
            linked = paths.get(filesystem_key(target))
            if linked is None or linked[0] != target or not linked[1].isfile():
                raise ArchiveError("Archive hard link must refer to an earlier regular archive file.")
        paths[key] = (name, member)
        members.append(member)

    root = paths.get(filesystem_key(ARCHIVE_ROOT))
    if root is None or not root[1].isdir():
        raise ArchiveError("Expected a CloudNow archive root directory.")
    for name, _ in paths.values():
        for parent in PurePosixPath(name).parents:
            if str(parent) == ".":
                break
            entry = paths.get(filesystem_key(str(parent)))
            if entry is None or entry[0] != str(parent) or not entry[1].isdir():
                raise ArchiveError("Archive member has a missing, linked, non-directory, or ambiguous parent.")
    return members


def validate_extracted_links(root):
    # Include physical directory edges as well as symlink edges to detect directory cycles.
    edges = defaultdict(set)
    for directory, directories, files in os.walk(root, followlinks=False):
        parent = Path(directory)
        edges[parent]
        for name in directories + files:
            path = parent / name
            if path.is_symlink():
                target = path.resolve(strict=True)
                if not target.is_relative_to(root):
                    raise ArchiveError("Archive symbolic link escapes the archive root.")
                if target.is_dir():
                    edges[parent].add(target)
            elif path.is_dir():
                edges[parent].add(path)

    indegree = {node: 0 for node in edges}
    for targets in edges.values():
        for target in targets:
            indegree[target] = indegree.get(target, 0) + 1
    ready = deque(node for node, degree in indegree.items() if not degree)
    visited = 0
    while ready:
        node = ready.popleft()
        visited += 1
        for target in edges[node]:
            indegree[target] -= 1
            if not indegree[target]:
                ready.append(target)
    if visited != len(indegree):
        raise ArchiveError("Archive contains a directory symbolic-link cycle.")


def copy_archive_members(archive, members, staging):
    # Create physical directories and files first. Links cannot influence where data is written.
    for member in members:
        if member.isdir():
            (staging / member.name).mkdir(parents=True, exist_ok=True)
    for member in members:
        if not member.isfile():
            continue
        path = staging / member.name
        with archive.extractfile(member) as source, path.open("xb") as destination:
            shutil.copyfileobj(source, destination, length=1024 * 1024)
        if path.stat().st_size != member.size:
            raise ArchiveError("Archive file size differs from its member metadata.")
        path.chmod(0o755 if member.mode & 0o100 else 0o644)
    for member in members:
        path = staging / member.name
        if member.islnk():
            os.link(staging / member.linkname, path)
        elif member.issym():
            path.symlink_to(member.linkname)


def validate_archive_layout(root, bundle_id, version, build_number):
    properties = read_plist(root / "Info.plist").get("ApplicationProperties")
    if not isinstance(properties, dict) or properties.get("ApplicationPath") != "Applications/CloudNow.app":
        raise ArchiveError("Unexpected application path in the archive metadata.")
    app = root / APP_PATH
    for directory in (root, root / "Products", app.parent):
        if directory.is_symlink() or not directory.is_dir():
            raise ArchiveError("Invalid archive application directory layout.")
    if {entry.name for entry in app.parent.iterdir() if entry.suffix == ".app"} != {app.name}:
        raise ArchiveError("Expected exactly one CloudNow application in the archive.")
    validate_app(app, bundle_id, version, build_number)


def extract_archive(path, sha256, destination, bundle_id, version, build_number):
    validate_release_inputs(bundle_id, version, build_number)
    if not re.fullmatch(r"[0-9a-f]{64}", sha256):
        raise ArchiveError("Invalid expected archive SHA-256 digest.")
    if path.is_symlink() or not path.is_file() or path.stat().st_size > MAX_ARCHIVE_BYTES:
        raise ArchiveError("Invalid archive file or compressed size.")
    destination.mkdir(parents=True, exist_ok=True)
    destination = destination.resolve()
    final = destination / ARCHIVE_ROOT
    if os.path.lexists(final):
        raise ArchiveError("Archive extraction destination already exists.")
    with path.open("rb") as file:
        digest = hashlib.sha256()
        for block in iter(lambda: file.read(1024 * 1024), b""):
            digest.update(block)
        if digest.hexdigest() != sha256:
            raise ArchiveError("Archive digest mismatch.")
        file.seek(0)
        with tarfile.open(fileobj=file, mode="r:gz") as archive:
            members = inspect_archive(archive)
            with tempfile.TemporaryDirectory(prefix="testflight-extract-", dir=destination) as staging:
                copy_archive_members(archive, members, Path(staging))
                root = Path(staging) / ARCHIVE_ROOT
                validate_extracted_links(root)
                validate_archive_layout(root, bundle_id, version, build_number)
                root.rename(final)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    extract = commands.add_parser("extract")
    extract.add_argument("--archive", required=True, type=Path)
    extract.add_argument("--sha256", required=True)
    extract.add_argument("--destination", required=True, type=Path)
    app = commands.add_parser("validate-app")
    app.add_argument("--app", required=True, type=Path)
    for command in (extract, app):
        command.add_argument("--bundle-id", required=True)
        command.add_argument("--version", required=True)
        command.add_argument("--build-number", required=True)
    args = parser.parse_args(argv)
    try:
        if args.command == "extract":
            extract_archive(args.archive, args.sha256, args.destination, args.bundle_id, args.version, args.build_number)
        else:
            validate_app(args.app, args.bundle_id, args.version, args.build_number)
    except (ArchiveError, OSError, tarfile.TarError, ValueError, RuntimeError, EOFError) as error:
        print(f"TestFlight archive validation failed: {str(error)!r}", file=sys.stderr)
        return 1
    print("TestFlight archive validation passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
