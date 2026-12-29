#!/usr/bin/env python3
"""Verify that ATProtoDrive manifests pin all dependencies to immutable revisions or exact versions.

Checks:
1. ATProtoDrive.xcodeproj/project.pbxproj has zero XCLocalSwiftPackageReference or
   relative parent sibling paths, every XCRemoteSwiftPackageReference pins an
   immutable 40-char lowercase hex commit revision (or exact version), and the app
   graph does not mix Swan into Xcode alongside a conflicting Petrel revision.
2. ATProtoDrive.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
   is valid JSON and records matching 40-char revisions for every remote package
   referenced by ATProtoDrive.xcodeproj/project.pbxproj.
3. Integration/Swan/Package.swift and Integration/Swan/Client/Package.swift have
   zero .package(path: ...) entries and zero floating version ranges (from:,
   .upToNextMajor, .upToNextMinor, branch:, ..<, ...).
4. DriveLabyrinth/Cargo.toml has zero relative path dependencies, zero wildcard
   versions ("*") in dependency/patch tables, and every git dependency/patch
   specifies a 40-char lowercase hex rev (no branch/tag).
5. DriveLabyrinth/Cargo.lock records explicit source URLs for every package other
   than drive-labyrinth itself, including git+https://...#<40-hex> sources for all
   9 external sibling crates.
6. DriveLabyrinth/deny.toml sets wildcards = "deny".
7. Opt-in local developer override files (DriveLabyrinth/.cargo/config.toml,
   *.local.xcworkspace) are not tracked in git.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import tomllib
from pathlib import Path

SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
GIT_LOCK_SOURCE_RE = re.compile(r"^git\+https://[^#]+#[0-9a-f]{40}$")

EXPECTED_EXTERNAL_SIBLING_CRATES = (
    "atproto-spaces",
    "labyrinth",
    "labyrinth-protocol",
    "petrel-api",
    "petrel-atproto",
    "petrel-core",
    "petrel-crypto",
    "petrel-oauth-scopes",
    "petrel-spaces",
)

SWIFT_MANIFESTS = (
    Path("Integration/Swan/Package.swift"),
    Path("Integration/Swan/Client/Package.swift"),
)

FLOATING_SWIFTPM_PATTERNS = (
    (re.compile(r"\bfrom\s*:"), "floating SwiftPM 'from:' range"),
    (re.compile(r"\.upToNextMajor\s*\("), "floating SwiftPM '.upToNextMajor' range"),
    (re.compile(r"\.upToNextMinor\s*\("), "floating SwiftPM '.upToNextMinor' range"),
    (re.compile(r"\bbranch\s*:"), "floating SwiftPM 'branch:' reference"),
    (re.compile(r"\.\.<|\.\.\."), "floating SwiftPM version range operator"),
)


def check_pbxproj(root: Path) -> tuple[dict[str, str], list[str]]:
    errors: list[str] = []
    remote_revs: dict[str, str] = {}
    pbx = root / "ATProtoDrive.xcodeproj" / "project.pbxproj"
    if not pbx.is_file():
        return remote_revs, [f"Missing Xcode project file: {pbx}"]

    text = pbx.read_text(encoding="utf-8")

    if "XCLocalSwiftPackageReference" in text:
        errors.append(
            "ATProtoDrive.xcodeproj/project.pbxproj: contains forbidden XCLocalSwiftPackageReference"
        )

    for match in re.finditer(r"relativePath\s*=\s*([^;\n]+);", text):
        rel_val = match.group(1).strip().strip('"')
        if ".." in rel_val:
            errors.append(
                f"ATProtoDrive.xcodeproj/project.pbxproj: relative sibling path {rel_val!r} is forbidden"
            )

    remote_block_re = re.compile(
        r"isa\s*=\s*XCRemoteSwiftPackageReference\s*;(.*?)\n\t\t\};",
        re.DOTALL,
    )
    blocks = list(remote_block_re.finditer(text))
    if not blocks:
        errors.append(
            "ATProtoDrive.xcodeproj/project.pbxproj: no XCRemoteSwiftPackageReference entries found"
        )

    for block in blocks:
        body = block.group(1)
        url_match = re.search(r'repositoryURL\s*=\s*"([^"]+)"\s*;', body)
        kind_match = re.search(r"kind\s*=\s*([A-Za-z0-9_]+)\s*;", body)
        rev_match = re.search(r"revision\s*=\s*([0-9a-fA-F]+)\s*;", body)
        url = url_match.group(1) if url_match else "<unknown>"
        kind = kind_match.group(1) if kind_match else "<missing>"
        if kind == "revision":
            rev = rev_match.group(1) if rev_match else ""
            if not SHA40_RE.fullmatch(rev):
                errors.append(
                    f"ATProtoDrive.xcodeproj/project.pbxproj: {url} must pin a 40-char lowercase hex revision, got {rev!r}"
                )
            else:
                remote_revs[url] = rev
        elif kind == "exactVersion":
            pass
        else:
            errors.append(
                f"ATProtoDrive.xcodeproj/project.pbxproj: {url} uses disallowed requirement kind {kind!r} (expected 'revision' or 'exactVersion')"
            )

    has_swan = any(url.rstrip("/").endswith("/Swan.git") for url in remote_revs)
    if has_swan:
        errors.append(
            "ATProtoDrive.xcodeproj/project.pbxproj: must not depend on Swan in the app graph (Swan pins a conflicting Petrel revision; keep Swan in the separate Integration/Swan graph)"
        )

    return remote_revs, errors


def check_package_resolved(root: Path, expected_remote_revs: dict[str, str]) -> list[str]:
    errors: list[str] = []
    resolved = (
        root
        / "ATProtoDrive.xcodeproj"
        / "project.xcworkspace"
        / "xcshareddata"
        / "swiftpm"
        / "Package.resolved"
    )
    if not resolved.is_file():
        return [f"Missing Package.resolved: {resolved}"]

    try:
        data = json.loads(resolved.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        return [f"Package.resolved: invalid JSON: {exc}"]

    pins = data.get("pins")
    if not isinstance(pins, list) or not pins:
        return ["Package.resolved: 'pins' must be a non-empty list"]

    by_location: dict[str, dict] = {}
    for pin in pins:
        loc = pin.get("location", "")
        state = pin.get("state", {})
        rev = state.get("revision", "")
        if not isinstance(rev, str) or not SHA40_RE.fullmatch(rev):
            errors.append(
                f"Package.resolved: pin {pin.get('identity')!r} has invalid revision {rev!r}"
            )
        if isinstance(loc, str):
            by_location[loc] = pin

    for url, expected_rev in expected_remote_revs.items():
        pin = by_location.get(url)
        if not pin:
            errors.append(f"Package.resolved: missing pin for {url}")
            continue
        actual_rev = pin.get("state", {}).get("revision")
        if actual_rev != expected_rev:
            errors.append(
                f"Package.resolved: revision mismatch for {url}: expected {expected_rev}, got {actual_rev!r}"
            )

    return errors


def check_swift_manifests(root: Path) -> list[str]:
    errors: list[str] = []
    pkg_call_re = re.compile(r"\.package\s*\(([^)]*)\)", re.DOTALL)

    for rel_path in SWIFT_MANIFESTS:
        path = root / rel_path
        if not path.is_file():
            errors.append(f"Missing SwiftPM manifest: {rel_path}")
            continue
        text = path.read_text(encoding="utf-8")
        # Strip full-line comments without touching // inside quoted URLs.
        cleaned = "\n".join(
            line for line in text.splitlines() if not line.lstrip().startswith("//")
        )
        calls = list(pkg_call_re.finditer(cleaned))
        if not calls:
            errors.append(f"{rel_path}: no .package(...) declarations found")
            continue

        for call in calls:
            args = call.group(1)
            if re.search(r"\bpath\s*:", args):
                errors.append(
                    f"{rel_path}: relative/local .package(path: ...) is forbidden: .package({args.strip()})"
                )
                continue
            for pat, desc in FLOATING_SWIFTPM_PATTERNS:
                if pat.search(args):
                    errors.append(
                        f"{rel_path}: {desc} is forbidden: .package({args.strip()})"
                    )
            rev_match = re.search(r'\brevision\s*:\s*"([^"]+)"', args)
            exact_match = re.search(r'\bexact\s*:\s*"([^"]+)"', args)
            if rev_match:
                if not SHA40_RE.fullmatch(rev_match.group(1)):
                    errors.append(
                        f"{rel_path}: revision must be 40-char lowercase hex, got {rev_match.group(1)!r}"
                    )
            elif not exact_match:
                errors.append(
                    f"{rel_path}: .package({args.strip()}) must specify either 'revision:' or 'exact:'"
                )

    return errors


def _validate_cargo_dep_table(
    table: dict, section_label: str, errors: list[str]
) -> None:
    for dep_name, spec in table.items():
        if isinstance(spec, str):
            if spec.strip() == "*":
                errors.append(
                    f"DriveLabyrinth/Cargo.toml: [{section_label}] dependency {dep_name!r} uses wildcard version '*'"
                )
            continue
        if not isinstance(spec, dict):
            continue
        if "path" in spec:
            errors.append(
                f"DriveLabyrinth/Cargo.toml: [{section_label}] dependency {dep_name!r} uses forbidden local path {spec['path']!r}"
            )
        version = spec.get("version")
        if isinstance(version, str) and version.strip() == "*":
            errors.append(
                f"DriveLabyrinth/Cargo.toml: [{section_label}] dependency {dep_name!r} uses wildcard version '*'"
            )
        if "git" in spec:
            rev = spec.get("rev")
            if not isinstance(rev, str) or not SHA40_RE.fullmatch(rev):
                errors.append(
                    f"DriveLabyrinth/Cargo.toml: [{section_label}] git dependency {dep_name!r} must pin a 40-char lowercase hex rev, got {rev!r}"
                )
            for forbidden_key in ("branch", "tag"):
                if forbidden_key in spec:
                    errors.append(
                        f"DriveLabyrinth/Cargo.toml: [{section_label}] git dependency {dep_name!r} must not use floating {forbidden_key!r}"
                    )


def check_cargo_toml(root: Path) -> list[str]:
    errors: list[str] = []
    cargo_toml = root / "DriveLabyrinth" / "Cargo.toml"
    if not cargo_toml.is_file():
        return [f"Missing Cargo manifest: {cargo_toml}"]

    try:
        data = tomllib.loads(cargo_toml.read_text(encoding="utf-8"))
    except tomllib.TOMLDecodeError as exc:
        return [f"DriveLabyrinth/Cargo.toml: invalid TOML: {exc}"]

    for key in ("dependencies", "dev-dependencies", "build-dependencies"):
        if isinstance(data.get(key), dict):
            _validate_cargo_dep_table(data[key], key, errors)

    targets = data.get("target")
    if isinstance(targets, dict):
        for target_cfg, target_table in targets.items():
            if not isinstance(target_table, dict):
                continue
            for key in ("dependencies", "dev-dependencies", "build-dependencies"):
                if isinstance(target_table.get(key), dict):
                    _validate_cargo_dep_table(
                        target_table[key], f"target.{target_cfg}.{key}", errors
                    )

    patches = data.get("patch")
    if isinstance(patches, dict):
        for source_name, patch_table in patches.items():
            if isinstance(patch_table, dict):
                _validate_cargo_dep_table(patch_table, f"patch.{source_name}", errors)

    return errors


def check_cargo_lock(root: Path) -> list[str]:
    errors: list[str] = []
    cargo_lock = root / "DriveLabyrinth" / "Cargo.lock"
    if not cargo_lock.is_file():
        return [f"Missing Cargo lockfile: {cargo_lock}"]

    try:
        data = tomllib.loads(cargo_lock.read_text(encoding="utf-8"))
    except tomllib.TOMLDecodeError as exc:
        return [f"DriveLabyrinth/Cargo.lock: invalid TOML: {exc}"]

    packages = data.get("package")
    if not isinstance(packages, list) or not packages:
        return ["DriveLabyrinth/Cargo.lock: missing [[package]] entries"]

    by_name: dict[str, list[dict]] = {}
    for pkg in packages:
        name = pkg.get("name", "")
        source = pkg.get("source")
        by_name.setdefault(name, []).append(pkg)
        if name == "drive-labyrinth":
            continue
        if not isinstance(source, str) or not source:
            errors.append(
                f"DriveLabyrinth/Cargo.lock: external package {name!r} ({pkg.get('version')}) has no 'source' URL"
            )
            continue
        if source.startswith("git+"):
            if not GIT_LOCK_SOURCE_RE.fullmatch(source):
                errors.append(
                    f"DriveLabyrinth/Cargo.lock: git package {name!r} has non-immutable source {source!r}"
                )
        elif source.startswith("registry+"):
            if not pkg.get("checksum"):
                errors.append(
                    f"DriveLabyrinth/Cargo.lock: registry package {name!r} is missing checksum"
                )

    for sibling_crate in EXPECTED_EXTERNAL_SIBLING_CRATES:
        entries = by_name.get(sibling_crate, [])
        if not entries:
            errors.append(
                f"DriveLabyrinth/Cargo.lock: expected sibling crate {sibling_crate!r} not found"
            )
            continue
        for entry in entries:
            src = entry.get("source", "")
            if not isinstance(src, str) or not GIT_LOCK_SOURCE_RE.fullmatch(src):
                errors.append(
                    f"DriveLabyrinth/Cargo.lock: sibling crate {sibling_crate!r} must have pinned git+https source, got {src!r}"
                )

    return errors


def check_deny_toml(root: Path) -> list[str]:
    errors: list[str] = []
    deny_toml = root / "DriveLabyrinth" / "deny.toml"
    if not deny_toml.is_file():
        return [f"Missing deny.toml: {deny_toml}"]

    try:
        data = tomllib.loads(deny_toml.read_text(encoding="utf-8"))
    except tomllib.TOMLDecodeError as exc:
        return [f"DriveLabyrinth/deny.toml: invalid TOML: {exc}"]

    bans = data.get("bans", {})
    if bans.get("wildcards") != "deny":
        errors.append(
            f"DriveLabyrinth/deny.toml: [bans].wildcards must be 'deny', got {bans.get('wildcards')!r}"
        )

    sources = data.get("sources", {})
    if sources.get("unknown-git") != "deny":
        errors.append(
            f"DriveLabyrinth/deny.toml: [sources].unknown-git must be 'deny', got {sources.get('unknown-git')!r}"
        )
    if sources.get("unknown-registry") != "deny":
        errors.append(
            f"DriveLabyrinth/deny.toml: [sources].unknown-registry must be 'deny', got {sources.get('unknown-registry')!r}"
        )

    return errors


def check_no_committed_local_overrides(root: Path) -> list[str]:
    errors: list[str] = []
    if not (root / ".git").exists():
        # Fallback for non-git temp directories in tests: inspect filesystem directly.
        local_cargo_cfg = root / "DriveLabyrinth" / ".cargo" / "config.toml"
        if local_cargo_cfg.exists():
            errors.append(
                "DriveLabyrinth/.cargo/config.toml must not be committed (local developer override)"
            )
        return errors

    proc = subprocess.run(
        ["git", "-C", str(root), "ls-files"],
        check=True,
        capture_output=True,
        text=True,
    )
    for tracked in proc.stdout.splitlines():
        if tracked == "DriveLabyrinth/.cargo/config.toml":
            errors.append(
                "DriveLabyrinth/.cargo/config.toml is tracked in git; local Cargo overrides must stay gitignored"
            )
        if ".local.xcworkspace" in tracked:
            errors.append(
                f"{tracked} is tracked in git; local Xcode override workspaces must stay gitignored"
            )
    return errors


def check_repo(root: Path) -> list[str]:
    errors: list[str] = []
    remote_revs, pbx_errors = check_pbxproj(root)
    errors.extend(pbx_errors)
    errors.extend(check_package_resolved(root, remote_revs))
    errors.extend(check_swift_manifests(root))
    errors.extend(check_cargo_toml(root))
    errors.extend(check_cargo_lock(root))
    errors.extend(check_deny_toml(root))
    errors.extend(check_no_committed_local_overrides(root))
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parents[1],
        help="Repository root directory (defaults to parent of script/)",
    )
    args = parser.parse_args()
    root = args.root.resolve()

    errors = check_repo(root)
    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1

    print(
        "PASS: All Xcode, SwiftPM, Cargo, Cargo.lock, and deny.toml dependency pins and provenance checks succeeded."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
