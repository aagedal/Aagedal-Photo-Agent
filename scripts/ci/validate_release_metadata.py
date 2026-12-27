#!/usr/bin/env python3
"""Validate credential-free release metadata before CI or release signing."""

from __future__ import annotations

import argparse
import base64
import binascii
import plistlib
import re
import sys
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlparse


SPARKLE_NAMESPACE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
VERSION_PATTERN = re.compile(r"[0-9]+(?:\.[0-9]+){2}")
RELEASE_VERSION_PATTERN = re.compile(r"[0-9]+(?:\.[0-9]+){2}(?:-(?:beta|rc)\.[1-9][0-9]*)?")
SOURCE_REVISION_PATTERN = re.compile(r"[0-9a-f]{40}")
DEVELOPMENT_AURAFACE_PUBLIC_KEY = base64.b64decode(
    "1A0bQ1ZA4sVlGfHc3/jnRz9On108K+v/0xjnqMGGDDs=", validate=True
)


@dataclass(frozen=True)
class ReleaseSettings:
    version: str
    build: int
    minimum_system_version: str
    release_version: str


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def unique_build_setting(project: str, key: str) -> str:
    values = set(
        re.findall(rf"^\s*{re.escape(key)}\s*=\s*([^;]+);", project, re.MULTILINE)
    )
    require(values, f"Xcode project does not declare {key}")
    require(len(values) == 1, f"Xcode project has inconsistent {key} values: {sorted(values)}")
    return next(iter(values)).strip()


def read_release_settings(root: Path) -> ReleaseSettings:
    project_path = root / "Aagedal Photo Agent.xcodeproj/project.pbxproj"
    project = project_path.read_text(encoding="utf-8")
    version = unique_build_setting(project, "MARKETING_VERSION")
    build_text = unique_build_setting(project, "CURRENT_PROJECT_VERSION")
    minimum_system_version = unique_build_setting(project, "MACOSX_DEPLOYMENT_TARGET")
    require(VERSION_PATTERN.fullmatch(version) is not None, f"invalid MARKETING_VERSION: {version}")
    require(build_text.isdigit() and int(build_text) > 0, f"invalid CURRENT_PROJECT_VERSION: {build_text}")
    require(
        re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,2}", minimum_system_version) is not None,
        f"invalid MACOSX_DEPLOYMENT_TARGET: {minimum_system_version}",
    )
    release_version = (
        unique_build_setting(project, "AAGEDAL_RELEASE_VERSION").strip('"')
        if re.search(r"^\s*AAGEDAL_RELEASE_VERSION\s*=", project, re.MULTILINE)
        else version
    )
    require(RELEASE_VERSION_PATTERN.fullmatch(release_version) is not None,
            f"invalid AAGEDAL_RELEASE_VERSION: {release_version}")
    require(release_version.split("-", 1)[0] == version,
            "AAGEDAL_RELEASE_VERSION must match MARKETING_VERSION")
    return ReleaseSettings(version, int(build_text), minimum_system_version, release_version)


def decoded_base64(value: str, field: str, expected_bytes: int) -> bytes:
    try:
        decoded = base64.b64decode(value, validate=True)
    except (binascii.Error, ValueError) as error:
        raise ValueError(f"{field} is not valid base64") from error
    require(len(decoded) == expected_bytes, f"{field} must decode to {expected_bytes} bytes")
    return decoded


def validate_info_plist(root: Path, *, require_production_model_key: bool = False) -> None:
    path = root / "Aagedal Photo Agent/Info.plist"
    with path.open("rb") as handle:
        info = plistlib.load(handle)
    require(info.get("CFBundleShortVersionString") == "$(MARKETING_VERSION)",
            "Info.plist must derive CFBundleShortVersionString from MARKETING_VERSION")
    require(info.get("CFBundleVersion") == "$(CURRENT_PROJECT_VERSION)",
            "Info.plist must derive CFBundleVersion from CURRENT_PROJECT_VERSION")
    require(info.get("AagedalSourceRevision") == "$(AAGEDAL_SOURCE_REVISION)",
            "Info.plist must derive AagedalSourceRevision from AAGEDAL_SOURCE_REVISION")
    require(info.get("LSMinimumSystemVersion") == "$(MACOSX_DEPLOYMENT_TARGET)",
            "Info.plist must derive LSMinimumSystemVersion from MACOSX_DEPLOYMENT_TARGET")
    feed_url = str(info.get("SUFeedURL", ""))
    parsed_feed = urlparse(feed_url)
    require(parsed_feed.scheme == "https" and parsed_feed.netloc and parsed_feed.path.endswith(".xml"),
            "SUFeedURL must be an absolute HTTPS XML URL")
    sparkle_key = decoded_base64(str(info.get("SUPublicEDKey", "")), "SUPublicEDKey", 32)
    model_key = decoded_base64(str(info.get("AuraFaceDistributionPublicEd25519Key", "")),
                               "AuraFaceDistributionPublicEd25519Key", 32)
    require(model_key != sparkle_key,
            "AuraFaceDistributionPublicEd25519Key must differ from SUPublicEDKey")
    if require_production_model_key:
        require(
            model_key != DEVELOPMENT_AURAFACE_PUBLIC_KEY,
            "AuraFaceDistributionPublicEd25519Key is the development trust anchor; "
            "configure the reviewed production model key before releasing",
        )


def validate_built_app_source_revision(app: Path, expected_source_revision: str) -> None:
    require(SOURCE_REVISION_PATTERN.fullmatch(expected_source_revision) is not None,
            "expected source revision must be exactly 40 lowercase hexadecimal characters")
    info_path = app / "Contents/Info.plist"
    require(info_path.is_file(), f"built app has no Info.plist: {info_path}")
    with info_path.open("rb") as handle:
        info = plistlib.load(handle)
    embedded = info.get("AagedalSourceRevision")
    require(isinstance(embedded, str) and SOURCE_REVISION_PATTERN.fullmatch(embedded) is not None,
            "built app AagedalSourceRevision must be exactly 40 lowercase hexadecimal characters")
    require(embedded == expected_source_revision,
            f"built app source revision {embedded} does not match expected {expected_source_revision}")


def validate_changelog(root: Path, settings: ReleaseSettings) -> None:
    version = settings.release_version
    changelog = (root / "CHANGELOG.md").read_text(encoding="utf-8")
    heading = re.search(
        rf"^##[ \t]+{re.escape(version)}(?:[ \t]+[^\n]*)?$", changelog, re.MULTILINE
    )
    require(heading is not None, f"CHANGELOG.md has no section for {version}")
    section_start = heading.end()
    next_heading = re.search(r"^##\s+", changelog[section_start:], re.MULTILINE)
    section_end = section_start + next_heading.start() if next_heading else len(changelog)
    section = changelog[section_start:section_end]
    highlights = re.search(r"^###\s+Highlights\s*$", section, re.MULTILINE)
    require(highlights is not None, f"CHANGELOG.md {settings.version} has no Highlights section")
    highlights_start = highlights.end()
    next_subheading = re.search(r"^###\s+", section[highlights_start:], re.MULTILINE)
    highlights_end = (
        highlights_start + next_subheading.start() if next_subheading else len(section)
    )
    highlight_text = section[highlights_start:highlights_end]
    bullets = re.findall(r"^-\s+\S.*$", highlight_text, re.MULTILINE)
    require(bullets, f"CHANGELOG.md {settings.version} Highlights has no release-note bullet")
    require("]]>" not in highlight_text,
            "CHANGELOG.md Highlights contains a CDATA terminator that would break appcast.xml")


def validate_security_policy(root: Path, settings: ReleaseSettings) -> None:
    security = (root / "SECURITY.md").read_text(encoding="utf-8")
    release_line = f"{settings.version.rsplit('.', 1)[0]}.x"
    require(
        f"Supported release line: `{release_line}`" in security,
        f"SECURITY.md must declare Supported release line: `{release_line}`",
    )


def child_text(item: ET.Element, local_name: str) -> str:
    child = item.find(f"{{{SPARKLE_NAMESPACE}}}{local_name}")
    return "" if child is None or child.text is None else child.text.strip()


def validate_appcast(root: Path, settings: ReleaseSettings) -> int:
    appcast_path = root / "appcast.xml"
    try:
        document = ET.parse(appcast_path)
    except ET.ParseError as error:
        raise ValueError(f"appcast.xml is not well-formed XML: {error}") from error

    items = document.findall("./channel/item")
    require(items, "appcast.xml has no release items")
    versions: set[str] = set()
    builds: set[int] = set()
    current_build: int | None = None
    previous_build: int | None = None
    for index, item in enumerate(items, start=1):
        short_version = child_text(item, "shortVersionString")
        build_text = child_text(item, "version")
        minimum_system_version = child_text(item, "minimumSystemVersion")
        require(RELEASE_VERSION_PATTERN.fullmatch(short_version) is not None,
                f"appcast item {index} has invalid shortVersionString: {short_version}")
        require(build_text.isdigit() and int(build_text) > 0,
                f"appcast item {short_version} has invalid build: {build_text}")
        channel = child_text(item, "channel")
        is_prerelease = "-beta." in short_version or "-rc." in short_version
        require(channel == ("beta" if is_prerelease else ""),
                f"appcast item {short_version} has incorrect release channel")
        build = int(build_text)
        require(short_version not in versions, f"appcast has duplicate version {short_version}")
        require(build not in builds, f"appcast has duplicate build {build}")
        require(previous_build is None or build < previous_build,
                "appcast items must be ordered by strictly decreasing build number")
        versions.add(short_version)
        builds.add(build)
        previous_build = build

        title = (item.findtext("title") or "").strip()
        require(title == f"Version {short_version}",
                f"appcast item {short_version} title does not match its version")
        require(minimum_system_version != "", f"appcast item {short_version} has no minimum OS")
        enclosure = item.find("enclosure")
        require(enclosure is not None, f"appcast item {short_version} has no enclosure")
        attributes = enclosure.attrib
        require(attributes.get(f"{{{SPARKLE_NAMESPACE}}}version") == build_text,
                f"appcast item {short_version} enclosure build does not match")
        require(attributes.get(f"{{{SPARKLE_NAMESPACE}}}shortVersionString") == short_version,
                f"appcast item {short_version} enclosure version does not match")
        require(attributes.get("type") == "application/octet-stream",
                f"appcast item {short_version} enclosure has unexpected content type")
        url = urlparse(attributes.get("url", ""))
        require(url.scheme == "https" and url.netloc and url.path.endswith(f"-{short_version}.dmg"),
                f"appcast item {short_version} enclosure must be an absolute HTTPS versioned DMG URL")
        length = attributes.get("length", "")
        require(length.isdigit() and int(length) > 0,
                f"appcast item {short_version} has invalid enclosure length")
        decoded_base64(
            attributes.get(f"{{{SPARKLE_NAMESPACE}}}edSignature", ""),
            f"appcast item {short_version} EdDSA signature",
            64,
        )
        if short_version == settings.release_version:
            current_build = build

    if current_build is not None:
        require(current_build == settings.build,
                f"appcast {settings.version} build {current_build} does not match project build {settings.build}")
    else:
        require(max(builds) < settings.build,
                f"project build {settings.build} must exceed every published appcast build")
    return len(items)


def validate(root: Path, *, require_production_model_key: bool = False) -> tuple[ReleaseSettings, int]:
    settings = read_release_settings(root)
    validate_info_plist(root, require_production_model_key=require_production_model_key)
    if settings.release_version != settings.version:
        info = plistlib.loads((root / "Aagedal Photo Agent/Info.plist").read_bytes())
        require(info.get("AagedalReleaseVersion") == "$(AAGEDAL_RELEASE_VERSION)",
                "prerelease Info.plist must derive AagedalReleaseVersion from AAGEDAL_RELEASE_VERSION")
    validate_changelog(root, settings)
    validate_security_policy(root, settings)
    item_count = validate_appcast(root, settings)
    return settings, item_count


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path.cwd(), help="repository root")
    parser.add_argument(
        "--require-production-model-key",
        action="store_true",
        help="reject the checked-in AuraFace development trust anchor",
    )
    arguments = parser.parse_args()
    try:
        settings, item_count = validate(
            arguments.root.resolve(),
            require_production_model_key=arguments.require_production_model_key,
        )
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        print(f"release metadata validation failed: {error}", file=sys.stderr)
        return 1
    print(
        "release metadata validation passed: "
        f"{settings.release_version} ({settings.build}), macOS {settings.minimum_system_version}, "
        f"{item_count} published appcast item(s)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
