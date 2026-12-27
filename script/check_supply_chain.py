#!/usr/bin/env python3
"""Static supply-chain integrity checks for ATProtoDrive manifests and lockfiles."""

from __future__ import annotations

import json
from pathlib import Path
import re
import sys
import tomllib

ROOT = Path(__file__).resolve().parents[1]
HEX40 = re.compile(r"^[0-9a-f]{40}$")


def check_pbxproj(errors: list[str]) -> dict[str, str]:
    path = ROOT / "ATProtoDrive.xcodeproj/project.pbxproj"
    text = path.read_text(encoding="utf-8")

    if "XCLocalSwiftPackageReference" in text:
        errors.append(f"{path.relative_to(ROOT)}: contains forbidden XCLocalSwiftPackageReference")

    for lineno, line in enumerate(text.splitlines(), 1):
        if "../" in line and not re.search(r"@(?:executable_path|loader_path|rpath)/", line):
            errors.append(
                f"{path.relative_to(ROOT)}:{lineno}: contains relative parent path '../'"
            )

    remote_re = re.compile(
        r"isa = XCRemoteSwiftPackageReference;\s*"
        r'repositoryURL = "([^"]+)";\s*'
        r"requirement = \{\s*"
        r"kind = ([^;]+);\s*"
        r"revision = ([0-9a-fA-F]+);\s*"
        r"\};",
        re.MULTILINE,
    )
    pinned: dict[str, str] = {}
    for match in remote_re.finditer(text):
        url, kind, revision = match.group(1), match.group(2).strip(), match.group(3).strip()
        if kind != "revision":
            errors.append(f"{path.relative_to(ROOT)}: {url} must use kind = revision (got {kind})")
        if not HEX40.match(revision):
            errors.append(
                f"{path.relative_to(ROOT)}: {url} revision '{revision}' is not a 40-char lowercase hex SHA"
            )
        identity = url.rstrip("/").rsplit("/", 1)[-1].removesuffix(".git").lower()
        pinned[identity] = revision

    for required in ("petrel", "swan"):
        if required not in pinned:
            errors.append(
                f"{path.relative_to(ROOT)}: missing commit-pinned XCRemoteSwiftPackageReference for '{required}'"
            )

    return pinned


def check_package_resolved(errors: list[str], pbxproj_pins: dict[str, str]) -> None:
    path = ROOT / "ATProtoDrive.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    data = json.loads(path.read_text(encoding="utf-8"))
    pins = data.get("pins")
    if not isinstance(pins, list) or not pins:
        errors.append(f"{path.relative_to(ROOT)}: missing or empty 'pins' list")
        return

    by_identity: dict[str, dict] = {}
    for pin in pins:
        identity = pin.get("identity", "")
        kind = pin.get("kind", "")
        revision = (pin.get("state") or {}).get("revision", "")
        if kind != "remoteSourceControl":
            errors.append(
                f"{path.relative_to(ROOT)}: pin '{identity}' has non-remote kind '{kind}'"
            )
        if not HEX40.match(revision):
            errors.append(
                f"{path.relative_to(ROOT)}: pin '{identity}' has invalid revision '{revision}'"
            )
        by_identity[identity] = pin

    for required, expected_rev in pbxproj_pins.items():
        if required not in by_identity:
            errors.append(f"{path.relative_to(ROOT)}: missing pin for '{required}'")
        else:
            actual_rev = (by_identity[required].get("state") or {}).get("revision", "")
            if actual_rev != expected_rev:
                errors.append(
                    f"{path.relative_to(ROOT)}: pin '{required}' revision {actual_rev} "
                    f"does not match project.pbxproj ({expected_rev})"
                )


def check_integration_packages(errors: list[str]) -> None:
    integration_dir = ROOT / "Integration"
    manifests = sorted(integration_dir.rglob("Package.swift"))
    if not manifests:
        errors.append("Integration/**/Package.swift: no Package.swift files found")
        return

    for path in manifests:
        text = path.read_text(encoding="utf-8")
        rel = path.relative_to(ROOT)
        for lineno, line in enumerate(text.splitlines(), 1):
            if "../" in line:
                errors.append(f"{rel}:{lineno}: contains relative parent path '../'")
            if ".package(path:" in line:
                errors.append(f"{rel}:{lineno}: contains local .package(path:) dependency")

    test_swan = ROOT / "script/test_swan.sh"
    if test_swan.exists():
        for lineno, line in enumerate(test_swan.read_text(encoding="utf-8").splitlines(), 1):
            if re.search(r"\.\./(Swan|Petrel|labyrinth|catbird-atproto)", line):
                errors.append(
                    f"{test_swan.relative_to(ROOT)}:{lineno}: references sibling checkout '{line.strip()}'"
                )


def check_cargo_toml(errors: list[str]) -> None:
    path = ROOT / "DriveLabyrinth/Cargo.toml"
    rel = path.relative_to(ROOT)
    text = path.read_text(encoding="utf-8")
    for lineno, line in enumerate(text.splitlines(), 1):
        stripped = line.lstrip()
        if stripped.startswith("#"):
            continue
        if "../" in line:
            errors.append(f"{rel}:{lineno}: contains relative parent path '../'")

    data = tomllib.loads(text)
    labyrinth = (data.get("dependencies") or {}).get("labyrinth")
    if not isinstance(labyrinth, dict):
        errors.append(f"{rel}: [dependencies].labyrinth must be an inline table with git + rev")
    else:
        if "path" in labyrinth:
            errors.append(f"{rel}: labyrinth must not use a local path dependency")
        if not labyrinth.get("git"):
            errors.append(f"{rel}: labyrinth must specify a git URL")
        rev = labyrinth.get("rev", "")
        if not HEX40.match(rev):
            errors.append(f"{rel}: labyrinth rev '{rev}' must be a 40-char lowercase hex SHA")


def check_cargo_lock(errors: list[str]) -> None:
    path = ROOT / "DriveLabyrinth/Cargo.lock"
    rel = path.relative_to(ROOT)
    data = tomllib.loads(path.read_text(encoding="utf-8"))
    packages = data.get("package") or []
    if not packages:
        errors.append(f"{rel}: contains no [[package]] entries")
        return

    for pkg in packages:
        name = pkg.get("name", "<unknown>")
        if name == "drive-labyrinth":
            continue
        source = pkg.get("source")
        if not source:
            errors.append(f"{rel}: non-root package '{name}' is missing a 'source' entry")
            continue
        if source.startswith("git+"):
            if "#" not in source or not HEX40.match(source.rsplit("#", 1)[1]):
                errors.append(
                    f"{rel}: git package '{name}' source '{source}' lacks a 40-char commit SHA"
                )
        elif source.startswith("registry+"):
            if not pkg.get("checksum"):
                errors.append(f"{rel}: registry package '{name}' is missing a 'checksum'")
        else:
            errors.append(f"{rel}: package '{name}' has unexpected source '{source}'")


def main() -> int:
    errors: list[str] = []
    pbxproj_pins = check_pbxproj(errors)
    check_package_resolved(errors, pbxproj_pins)
    check_integration_packages(errors)
    check_cargo_toml(errors)
    check_cargo_lock(errors)

    if errors:
        print("Supply-chain integrity check FAILED:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print("Supply-chain integrity check PASSED.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
