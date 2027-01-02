#!/usr/bin/env python3
"""Deterministic SwiftPM manifest & lockfile compatibility checker for Drive and Swan.

Verifies that:
1. Integration/Swan/Package.swift and sibling Swan/Package.swift have non-empty
   version/revision intersections for every shared remote package dependency,
   and that Integration/Swan/Package.swift does not require a newer
   swift-tools-version than Swan/Package.swift.
2. When sibling Petrel/Package.swift is present, its shared remote package
   dependencies also have non-empty intersections with Swan/Package.swift.
3. ATProtoDrive's Package.resolved satisfies the remote package constraints
   declared by Swan/Package.swift, Integration/Swan/Package.swift, and (when
   present) Petrel/Package.swift.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from dataclasses import dataclass
from pathlib import Path

SEMVER_RE = re.compile(r"^(\d+)(?:\.(\d+))?(?:\.(\d+))?$")
TOOLS_VERSION_RE = re.compile(
    r"^\s*//\s*swift-tools-version\s*:\s*(\d+(?:\.\d+){1,2})\b"
)


@dataclass(frozen=True, order=True)
class SemVer:
    major: int
    minor: int
    patch: int

    @classmethod
    def parse(cls, raw: str) -> SemVer:
        match = SEMVER_RE.match(raw.strip())
        if not match:
            raise ValueError(f"unsupported semantic version: {raw!r}")
        major = int(match.group(1))
        minor = int(match.group(2) or 0)
        patch = int(match.group(3) or 0)
        return cls(major, minor, patch)

    def __str__(self) -> str:
        return f"{self.major}.{self.minor}.{self.patch}"


@dataclass(frozen=True)
class VersionRange:
    lower: SemVer
    lower_inclusive: bool
    upper: SemVer | None
    upper_inclusive: bool
    display: str

    def contains(self, version: SemVer) -> bool:
        if self.lower_inclusive:
            if version < self.lower:
                return False
        else:
            if version <= self.lower:
                return False
        if self.upper is not None:
            if self.upper_inclusive:
                if version > self.upper:
                    return False
            else:
                if version >= self.upper:
                    return False
        return True

    def intersects(self, other: VersionRange) -> bool:
        # Greatest lower bound
        if self.lower > other.lower:
            lo, lo_inc = self.lower, self.lower_inclusive
        elif other.lower > self.lower:
            lo, lo_inc = other.lower, other.lower_inclusive
        else:
            lo, lo_inc = self.lower, (self.lower_inclusive and other.lower_inclusive)

        # Least upper bound
        if self.upper is None:
            hi, hi_inc = other.upper, other.upper_inclusive
        elif other.upper is None:
            hi, hi_inc = self.upper, self.upper_inclusive
        elif self.upper < other.upper:
            hi, hi_inc = self.upper, self.upper_inclusive
        elif other.upper < self.upper:
            hi, hi_inc = other.upper, other.upper_inclusive
        else:
            hi, hi_inc = self.upper, (self.upper_inclusive and other.upper_inclusive)

        if hi is None:
            return True
        if lo < hi:
            return True
        if lo == hi:
            return lo_inc and hi_inc
        return False


@dataclass(frozen=True)
class PackageRequirement:
    url: str
    canonical_url: str
    version_range: VersionRange | None = None
    revision: str | None = None
    branch: str | None = None

    def describe(self) -> str:
        if self.version_range is not None:
            return self.version_range.display
        if self.revision is not None:
            return f"revision {self.revision}"
        if self.branch is not None:
            return f"branch {self.branch}"
        return "unspecified"


@dataclass(frozen=True)
class ManifestSummary:
    name: str
    tools_version: SemVer | None
    dependencies: dict[str, PackageRequirement]


def canonicalize_url(url: str) -> str:
    cleaned = url.strip().rstrip("/")
    if cleaned.lower().endswith(".git"):
        cleaned = cleaned[:-4]
    return cleaned.lower()


def strip_swift_comments(text: str) -> str:
    """Remove Swift // and nested /* ... */ comments while preserving string literals."""
    out: list[str] = []
    i = 0
    n = len(text)
    in_string = False
    block_depth = 0

    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""

        if block_depth > 0:
            if ch == "/" and nxt == "*":
                block_depth += 1
                i += 2
            elif ch == "*" and nxt == "/":
                block_depth -= 1
                i += 2
            else:
                if ch == "\n":
                    out.append("\n")
                i += 1
            continue

        if in_string:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(nxt)
                i += 2
            elif ch == '"':
                in_string = False
                i += 1
            else:
                i += 1
            continue

        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
        elif ch == "/" and nxt == "/":
            i += 2
            while i < n and text[i] != "\n":
                i += 1
        elif ch == "/" and nxt == "*":
            block_depth = 1
            i += 2
        else:
            out.append(ch)
            i += 1

    return "".join(out)


def extract_package_calls(text: str) -> list[str]:
    """Extract balanced argument lists for every `.package(...)` call."""
    calls: list[str] = []
    pattern = re.compile(r"\.package\s*\(")
    pos = 0
    n = len(text)

    while True:
        match = pattern.search(text, pos)
        if not match:
            break
        start = match.end()
        depth = 1
        i = start
        in_string = False
        while i < n and depth > 0:
            ch = text[i]
            if in_string:
                if ch == "\\" and i + 1 < n:
                    i += 2
                    continue
                if ch == '"':
                    in_string = False
            else:
                if ch == '"':
                    in_string = True
                elif ch == "(":
                    depth += 1
                elif ch == ")":
                    depth -= 1
            i += 1
        if depth == 0:
            calls.append(text[start : i - 1])
        pos = i

    return calls


def parse_version_requirement(
    args: str,
) -> tuple[VersionRange | None, str | None, str | None]:
    m = re.search(r'\bexact\s*:\s*"([^"]+)"', args)
    if m:
        ver = SemVer.parse(m.group(1))
        return VersionRange(ver, True, ver, True, f"exact {ver}"), None, None

    m = re.search(r'\.upToNextMajor\s*\(\s*from\s*:\s*"([^"]+)"\s*\)', args)
    if m:
        lo = SemVer.parse(m.group(1))
        hi = SemVer(lo.major + 1, 0, 0)
        return VersionRange(lo, True, hi, False, f"from {lo} ({lo}..<{hi})"), None, None

    m = re.search(r'\.upToNextMinor\s*\(\s*from\s*:\s*"([^"]+)"\s*\)', args)
    if m:
        lo = SemVer.parse(m.group(1))
        hi = SemVer(lo.major, lo.minor + 1, 0)
        return (
            VersionRange(lo, True, hi, False, f"upToNextMinor {lo} ({lo}..<{hi})"),
            None,
            None,
        )

    m = re.search(r'\bfrom\s*:\s*"([^"]+)"', args)
    if m:
        lo = SemVer.parse(m.group(1))
        hi = SemVer(lo.major + 1, 0, 0)
        return VersionRange(lo, True, hi, False, f"from {lo} ({lo}..<{hi})"), None, None

    m = re.search(r'"([^"]+)"\s*\.\.<\s*"([^"]+)"', args)
    if m:
        lo = SemVer.parse(m.group(1))
        hi = SemVer.parse(m.group(2))
        return VersionRange(lo, True, hi, False, f"{lo}..<{hi}"), None, None

    m = re.search(r'"([^"]+)"\s*\.\.\.\s*"([^"]+)"', args)
    if m:
        lo = SemVer.parse(m.group(1))
        hi = SemVer.parse(m.group(2))
        return VersionRange(lo, True, hi, True, f"{lo}...{hi}"), None, None

    m = re.search(r'\brevision\s*:\s*"([^"]+)"', args)
    if m:
        return None, m.group(1).strip(), None

    m = re.search(r'\bbranch\s*:\s*"([^"]+)"', args)
    if m:
        return None, None, m.group(1).strip()

    return None, None, None


def parse_manifest(path: Path, label: str | None = None) -> ManifestSummary:
    raw = path.read_text(encoding="utf-8")
    tools_version: SemVer | None = None
    for line in raw.splitlines()[:5]:
        m = TOOLS_VERSION_RE.match(line)
        if m:
            tools_version = SemVer.parse(m.group(1))
            break

    stripped = strip_swift_comments(raw)
    deps: dict[str, PackageRequirement] = {}
    for call_args in extract_package_calls(stripped):
        url_match = re.search(r'\burl\s*:\s*"([^"]+)"', call_args)
        if not url_match:
            continue
        url = url_match.group(1)
        canon = canonicalize_url(url)
        vrange, rev, branch = parse_version_requirement(call_args)
        deps[canon] = PackageRequirement(
            url=url,
            canonical_url=canon,
            version_range=vrange,
            revision=rev,
            branch=branch,
        )

    return ManifestSummary(
        name=label or str(path),
        tools_version=tools_version,
        dependencies=deps,
    )


def compare_manifests(
    left: ManifestSummary, right: ManifestSummary, check_tools_version: bool = False
) -> list[str]:
    errors: list[str] = []

    if (
        check_tools_version
        and left.tools_version is not None
        and right.tools_version is not None
    ):
        if left.tools_version > right.tools_version:
            errors.append(
                f"swift-tools-version conflict: {left.name} requires {left.tools_version} "
                f"but {right.name} uses {right.tools_version}"
            )

    shared = sorted(set(left.dependencies) & set(right.dependencies))
    for key in shared:
        req_l = left.dependencies[key]
        req_r = right.dependencies[key]
        if req_l.version_range is not None and req_r.version_range is not None:
            if not req_l.version_range.intersects(req_r.version_range):
                errors.append(
                    f"empty version intersection for {key}: "
                    f"{left.name} requires {req_l.describe()} vs "
                    f"{right.name} requires {req_r.describe()}"
                )
        elif req_l.revision is not None and req_r.revision is not None:
            if req_l.revision != req_r.revision:
                errors.append(
                    f"revision conflict for {key}: "
                    f"{left.name} pins {req_l.revision} vs "
                    f"{right.name} pins {req_r.revision}"
                )

    return errors


def check_package_resolved(
    resolved_path: Path, manifests: list[ManifestSummary]
) -> list[str]:
    errors: list[str] = []
    data = json.loads(resolved_path.read_text(encoding="utf-8"))
    pins = data.get("pins", [])
    by_url: dict[str, dict[str, object]] = {}
    for pin in pins:
        location = pin.get("location")
        if isinstance(location, str):
            by_url[canonicalize_url(location)] = pin

    for manifest in manifests:
        for key in sorted(manifest.dependencies):
            req = manifest.dependencies[key]
            pin = by_url.get(key)
            if pin is None:
                continue
            state = pin.get("state") or {}
            if not isinstance(state, dict):
                continue
            if req.version_range is not None:
                raw_ver = state.get("version")
                if isinstance(raw_ver, str):
                    ver = SemVer.parse(raw_ver)
                    if not req.version_range.contains(ver):
                        errors.append(
                            f"Package.resolved pin mismatch for {key}: "
                            f"resolved version {ver} does not satisfy {manifest.name} "
                            f"requirement {req.describe()}"
                        )
            elif req.revision is not None:
                raw_rev = state.get("revision")
                if isinstance(raw_rev, str) and raw_rev != req.revision:
                    errors.append(
                        f"Package.resolved revision mismatch for {key}: "
                        f"resolved revision {raw_rev} does not match {manifest.name} "
                        f"revision {req.revision}"
                    )

    return errors


def verify_compatibility(
    drive_swan_manifest: Path,
    swan_manifest: Path,
    package_resolved: Path | None = None,
    petrel_manifest: Path | None = None,
) -> tuple[list[str], dict[str, int]]:
    errors: list[str] = []
    for required, label in (
        (drive_swan_manifest, "Drive/Swan integration manifest"),
        (swan_manifest, "Swan manifest"),
    ):
        if not required.is_file():
            errors.append(f"{label} not found: {required}")
    if package_resolved is not None and not package_resolved.is_file():
        errors.append(f"Package.resolved not found: {package_resolved}")
    if errors:
        return errors, {}

    drive_swan = parse_manifest(drive_swan_manifest, "Integration/Swan/Package.swift")
    swan = parse_manifest(swan_manifest, "Swan/Package.swift")
    errors.extend(compare_manifests(drive_swan, swan, check_tools_version=True))

    manifests_for_resolved = [drive_swan, swan]
    petrel_shared = 0
    if petrel_manifest is not None and petrel_manifest.is_file():
        petrel = parse_manifest(petrel_manifest, "Petrel/Package.swift")
        petrel_shared = len(set(petrel.dependencies) & set(swan.dependencies))
        errors.extend(compare_manifests(petrel, swan, check_tools_version=False))
        manifests_for_resolved.append(petrel)

    if package_resolved is not None:
        errors.extend(check_package_resolved(package_resolved, manifests_for_resolved))

    stats = {
        "drive_swan_shared": len(set(drive_swan.dependencies) & set(swan.dependencies)),
        "petrel_swan_shared": petrel_shared,
        "swan_deps": len(swan.dependencies),
    }
    return errors, stats


def main(argv: list[str] | None = None) -> int:
    repo_root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(
        description="Verify Drive and Swan SwiftPM manifests and Package.resolved are mutually resolvable."
    )
    parser.add_argument(
        "--drive-swan-manifest",
        type=Path,
        default=repo_root / "Integration/Swan/Package.swift",
        help="Path to Integration/Swan/Package.swift",
    )
    parser.add_argument(
        "--swan-manifest",
        type=Path,
        default=repo_root.parent / "Swan/Package.swift",
        help="Path to sibling Swan/Package.swift",
    )
    parser.add_argument(
        "--petrel-manifest",
        type=Path,
        default=repo_root.parent / "Petrel/Package.swift",
        help="Optional path to sibling Petrel/Package.swift",
    )
    parser.add_argument(
        "--package-resolved",
        type=Path,
        default=repo_root
        / "ATProtoDrive.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
        help="Path to ATProtoDrive Package.resolved",
    )
    args = parser.parse_args(argv)

    petrel_path = args.petrel_manifest if args.petrel_manifest.is_file() else None
    errors, stats = verify_compatibility(
        drive_swan_manifest=args.drive_swan_manifest.resolve(),
        swan_manifest=args.swan_manifest.resolve(),
        package_resolved=args.package_resolved.resolve()
        if args.package_resolved
        else None,
        petrel_manifest=petrel_path.resolve() if petrel_path else None,
    )
    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1

    print(
        f"OK: Drive/Swan SwiftPM manifests and Package.resolved are compatible "
        f"({stats['drive_swan_shared']} shared Drive/Swan deps, "
        f"{stats['petrel_swan_shared']} shared Petrel/Swan deps, "
        f"{stats['swan_deps']} Swan deps checked)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
