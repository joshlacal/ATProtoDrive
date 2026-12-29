#!/usr/bin/env python3
"""Unit tests for script/verify_swan_manifest_compat.py."""

from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path
from types import ModuleType


def _load_verifier() -> ModuleType:
    module_path = Path(__file__).resolve().with_name("verify_swan_manifest_compat.py")
    spec = importlib.util.spec_from_file_location(
        "verify_swan_manifest_compat", module_path
    )
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Could not load verifier module from {module_path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


compat = _load_verifier()


SWAN_MANIFEST_FIXTURE = """\
// swift-tools-version: 6.1
import PackageDescription
let package = Package(
    name: "Swan",
    dependencies: [
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", exact: "2.25.1"),
        .package(url: "https://github.com/apple/swift-http-types.git", exact: "1.6.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1"),
        .package(url: "https://github.com/apple/swift-log.git", exact: "1.15.1"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.101.3"),
    ]
)
"""

COMPATIBLE_DRIVE_SWAN_MANIFEST = """\
// swift-tools-version: 6.1
import PackageDescription
let package = Package(
    name: "DriveSwan",
    dependencies: [
        .package(path: "../../../Swan"),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.25.1"),
        .package(url: "https://github.com/apple/swift-http-types.git", from: "1.6.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", "3.15.1" ..< "6.0.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.6.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.101.3"),
    ]
)
"""

CONFLICTING_DRIVE_SWAN_MANIFEST = """\
// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "DriveSwan",
    dependencies: [
        .package(path: "../../../Swan"),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.30.0"),
        .package(url: "https://github.com/apple/swift-http-types.git", from: "1.8.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.1.2"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.6.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.106.0"),
    ]
)
"""


class VerifySwanManifestCompatTests(unittest.TestCase):
    def test_compatible_manifests_and_resolved_pass(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            swan = root / "Swan.swift"
            drive = root / "DriveSwan.swift"
            resolved = root / "Package.resolved"
            swan.write_text(SWAN_MANIFEST_FIXTURE, encoding="utf-8")
            drive.write_text(COMPATIBLE_DRIVE_SWAN_MANIFEST, encoding="utf-8")
            resolved.write_text(
                json.dumps(
                    {
                        "pins": [
                            {
                                "location": "https://github.com/hummingbird-project/hummingbird.git",
                                "state": {"version": "2.25.1"},
                            },
                            {
                                "location": "https://github.com/apple/swift-http-types.git",
                                "state": {"version": "1.6.0"},
                            },
                            {
                                "location": "https://github.com/apple/swift-crypto.git",
                                "state": {"version": "3.15.1"},
                            },
                            {
                                "location": "https://github.com/apple/swift-log.git",
                                "state": {"version": "1.15.1"},
                            },
                            {
                                "location": "https://github.com/apple/swift-nio.git",
                                "state": {"version": "2.101.3"},
                            },
                        ]
                    }
                ),
                encoding="utf-8",
            )

            errors, stats = compat.verify_compatibility(drive, swan, resolved)
            self.assertEqual(errors, [])
            self.assertEqual(stats["drive_swan_shared"], 5)

    def test_detects_all_four_empty_intersections_and_tools_version(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            swan = root / "Swan.swift"
            drive = root / "DriveSwan.swift"
            swan.write_text(SWAN_MANIFEST_FIXTURE, encoding="utf-8")
            drive.write_text(CONFLICTING_DRIVE_SWAN_MANIFEST, encoding="utf-8")

            errors, _ = compat.verify_compatibility(drive, swan)
            joined = "\n".join(errors)
            self.assertEqual(len(errors), 5, joined)
            self.assertIn("swift-tools-version conflict", joined)
            self.assertIn("hummingbird", joined)
            self.assertIn("swift-http-types", joined)
            self.assertIn("swift-crypto", joined)
            self.assertIn("swift-nio", joined)

    def test_detects_package_resolved_mismatch_against_swan_exact(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            swan = root / "Swan.swift"
            drive = root / "DriveSwan.swift"
            resolved = root / "Package.resolved"
            swan.write_text(SWAN_MANIFEST_FIXTURE, encoding="utf-8")
            drive.write_text(COMPATIBLE_DRIVE_SWAN_MANIFEST, encoding="utf-8")
            resolved.write_text(
                json.dumps(
                    {
                        "pins": [
                            {
                                "location": "https://github.com/apple/swift-log.git",
                                "state": {"version": "1.17.2"},
                            },
                            {
                                "location": "https://github.com/hummingbird-project/hummingbird.git",
                                "state": {"version": "2.30.0"},
                            },
                        ]
                    }
                ),
                encoding="utf-8",
            )

            errors, _ = compat.verify_compatibility(drive, swan, resolved)
            joined = "\n".join(errors)
            self.assertEqual(len(errors), 2, joined)
            self.assertIn("swift-log", joined)
            self.assertIn("hummingbird", joined)

    def test_comment_stripping_preserves_urls_and_ignores_commented_packages(
        self,
    ) -> None:
        raw = """\
// swift-tools-version: 6.1
// .package(url: "https://github.com/apple/swift-nio.git", exact: "9.9.9")
/* .package(url: "https://github.com/apple/swift-crypto.git", exact: "9.9.9") */
let package = Package(
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.101.3"), // inline comment
    ]
)
"""
        stripped = compat.strip_swift_comments(raw)
        calls = compat.extract_package_calls(stripped)
        self.assertEqual(len(calls), 1)
        self.assertIn("https://github.com/apple/swift-nio.git", calls[0])

    def test_version_range_boundary_intersections(self) -> None:
        r_half_open = compat.VersionRange(
            compat.SemVer(3, 15, 1),
            True,
            compat.SemVer(6, 0, 0),
            False,
            "3.15.1..<6.0.0",
        )
        r_exact_6 = compat.VersionRange(
            compat.SemVer(6, 0, 0), True, compat.SemVer(6, 0, 0), True, "exact 6.0.0"
        )
        r_exact_3151 = compat.VersionRange(
            compat.SemVer(3, 15, 1), True, compat.SemVer(3, 15, 1), True, "exact 3.15.1"
        )
        self.assertFalse(r_half_open.intersects(r_exact_6))
        self.assertTrue(r_half_open.intersects(r_exact_3151))


if __name__ == "__main__":
    unittest.main()
