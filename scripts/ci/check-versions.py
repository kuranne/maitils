#!/usr/bin/env python3
"""Validate Maitils release tags, core/app version parity, and plugin SemVer."""

from __future__ import annotations

import argparse
import glob
import os
import plistlib
import re
import sys
import tomllib

TAG_RE = re.compile(r"^v\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?$")
SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?$")

CORE_MANIFESTS = (
    "core/maitils-abi/Cargo.toml",
    "core/maitils-core/Cargo.toml",
    "core/maitils-ffi/Cargo.toml",
    "core/maitils-plugin-sdk/Cargo.toml",
)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument(
        "--tag",
        help="Validate SemVer tag and require core/app manifests to match it.",
    )
    group.add_argument(
        "--resolve-from-env",
        action="store_true",
        help="Resolve tag from INPUT_TAG or REF_NAME, verify parity, and write GITHUB_OUTPUT.",
    )
    return parser.parse_args()


def load_versions() -> tuple[str, dict[str, str], dict[str, str]]:
    with open("platforms/macos/Resources/Info.plist", "rb") as f:
        info_version = plistlib.load(f)["CFBundleShortVersionString"]

    core_versions: dict[str, str] = {}
    for path in CORE_MANIFESTS:
        with open(path, "rb") as f:
            core_versions[path] = tomllib.load(f)["package"]["version"]

    plugin_versions: dict[str, str] = {}
    for path in sorted(glob.glob("plugins/*/Cargo.toml")):
        with open(path, "rb") as f:
            plugin_versions[path] = tomllib.load(f)["package"]["version"]

    return info_version, core_versions, plugin_versions


def main() -> int:
    args = parse_args()
    tag: str | None = args.tag

    if args.resolve_from_env:
        tag = os.environ.get("INPUT_TAG") or os.environ.get("REF_NAME") or ""
        if not TAG_RE.match(tag):
            print(
                f"Error: Invalid semver tag '{tag}' (expected vX.Y.Z or vX.Y.Z-prerelease).",
                file=sys.stderr,
            )
            return 1
        github_output = os.environ.get("GITHUB_OUTPUT")
        if github_output:
            with open(github_output, "a", encoding="utf-8") as f:
                f.write(f"release_tag={tag}\n")
        print(f"Resolved release tag: {tag}")
    elif tag is not None and not TAG_RE.match(tag):
        print(
            f"Error: Invalid semver tag '{tag}' (expected vX.Y.Z or vX.Y.Z-prerelease).",
            file=sys.stderr,
        )
        return 1

    info_version, core_versions, plugin_versions = load_versions()
    expected = tag[1:] if tag else info_version

    mismatches: list[str] = []
    if info_version != expected:
        mismatches.append(
            f"platforms/macos/Resources/Info.plist={info_version} (expected {expected})"
        )
    for path, ver in core_versions.items():
        if ver != expected:
            mismatches.append(f"{path}={ver} (expected {expected})")

    invalid_plugins = [
        f"{path}={ver}"
        for path, ver in plugin_versions.items()
        if not SEMVER_RE.match(ver)
    ]

    if mismatches or invalid_plugins:
        if mismatches:
            print(
                "Version mismatch:\n  - " + "\n  - ".join(mismatches),
                file=sys.stderr,
            )
        if invalid_plugins:
            print(
                "Invalid plugin SemVer:\n  - " + "\n  - ".join(invalid_plugins),
                file=sys.stderr,
            )
        return 1

    if tag:
        print(
            f"Core/app versions match tag {tag} ({expected}); "
            f"validated independent SemVer across {len(plugin_versions)} plugins"
        )
    else:
        print(
            f"Core/app parity verified ({info_version} across {len(CORE_MANIFESTS)} core crates and Info.plist); "
            f"validated independent SemVer across {len(plugin_versions)} plugins"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
