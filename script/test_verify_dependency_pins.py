#!/usr/bin/env python3
"""Unit tests for script/verify_dependency_pins.py and script/verify_release_no_xctest.sh."""

from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
VERIFIER = REPO_ROOT / "script" / "verify_dependency_pins.py"
XCTEST_VERIFIER = REPO_ROOT / "script" / "verify_release_no_xctest.sh"


def copy_manifests_fixture(dest: Path) -> Path:
    files = [
        Path("ATProtoDrive.xcodeproj/project.pbxproj"),
        Path("ATProtoDrive.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"),
        Path("Integration/Swan/Package.swift"),
        Path("Integration/Swan/Client/Package.swift"),
        Path("DriveLabyrinth/Cargo.toml"),
        Path("DriveLabyrinth/Cargo.lock"),
        Path("DriveLabyrinth/deny.toml"),
    ]
    for rel in files:
        src = REPO_ROOT / rel
        dst = dest / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dst)
    return dest


class DependencyPinsVerifierTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="atd-pin-verify-")
        self.tmp_path = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def run_verifier(self, root: Path) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(VERIFIER), "--root", str(root)],
            capture_output=True,
            text=True,
        )

    def test_current_repository_passes(self) -> None:
        proc = self.run_verifier(REPO_ROOT)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("PASS:", proc.stdout)

    def test_rejects_cargo_relative_path_dependency(self) -> None:
        fixture = copy_manifests_fixture(self.tmp_path / "cargo-path")
        cargo_toml = fixture / "DriveLabyrinth" / "Cargo.toml"
        text = cargo_toml.read_text(encoding="utf-8")
        cargo_toml.write_text(
            text.replace(
                'labyrinth = { version = "0.1.0", git = "https://github.com/joshlacal/labyrinth.git", rev = "165081ed8057afd15f609adc51a6c29f554f70a0", default-features = false }',
                'labyrinth = { path = "../../labyrinth", default-features = false }',
            ),
            encoding="utf-8",
        )
        proc = self.run_verifier(fixture)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("forbidden local path", proc.stderr)

    def test_rejects_cargo_wildcard_dependency(self) -> None:
        fixture = copy_manifests_fixture(self.tmp_path / "cargo-wildcard")
        cargo_toml = fixture / "DriveLabyrinth" / "Cargo.toml"
        text = cargo_toml.read_text(encoding="utf-8")
        cargo_toml.write_text(
            text.replace('subtle = "2.6"', 'subtle = "*"'),
            encoding="utf-8",
        )
        proc = self.run_verifier(fixture)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("wildcard version '*'", proc.stderr)

    def test_rejects_swiftpm_floating_range(self) -> None:
        fixture = copy_manifests_fixture(self.tmp_path / "swift-floating")
        pkg = fixture / "Integration" / "Swan" / "Package.swift"
        text = pkg.read_text(encoding="utf-8")
        pkg.write_text(
            text.replace('exact: "1.15.1"', 'from: "1.6.0"'),
            encoding="utf-8",
        )
        proc = self.run_verifier(fixture)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("floating SwiftPM 'from:' range", proc.stderr)

    def test_rejects_local_cargo_override_file(self) -> None:
        fixture = copy_manifests_fixture(self.tmp_path / "local-override")
        override = fixture / "DriveLabyrinth" / ".cargo" / "config.toml"
        override.parent.mkdir(parents=True, exist_ok=True)
        override.write_text("# local override\n", encoding="utf-8")
        proc = self.run_verifier(fixture)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("DriveLabyrinth/.cargo/config.toml", proc.stderr)

    def test_rejects_missing_source_in_cargo_lock(self) -> None:
        fixture = copy_manifests_fixture(self.tmp_path / "missing-lock-source")
        lock = fixture / "DriveLabyrinth" / "Cargo.lock"
        text = lock.read_text(encoding="utf-8")
        lock.write_text(
            text.replace(
                'source = "git+https://github.com/joshlacal/labyrinth.git?rev=165081ed8057afd15f609adc51a6c29f554f70a0#165081ed8057afd15f609adc51a6c29f554f70a0"\n',
                "",
                1,
            ),
            encoding="utf-8",
        )
        proc = self.run_verifier(fixture)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("has no 'source' URL", proc.stderr)

    def test_rejects_swan_in_app_pbxproj_graph(self) -> None:
        fixture = copy_manifests_fixture(self.tmp_path / "swan-in-app-graph")
        pbx = fixture / "ATProtoDrive.xcodeproj" / "project.pbxproj"
        text = pbx.read_text(encoding="utf-8")
        swan_block = (
            '\t\tA10000000000000000000051 /* XCRemoteSwiftPackageReference "Swan" */ = {\n'
            "\t\t\tisa = XCRemoteSwiftPackageReference;\n"
            '\t\t\trepositoryURL = "https://github.com/joshlacal/Swan.git";\n'
            "\t\t\trequirement = {\n"
            "\t\t\t\tkind = revision;\n"
            "\t\t\t\trevision = cdc75e67ea908047e91817493a84c2d2fd1a75ba;\n"
            "\t\t\t};\n"
            "\t\t};\n"
            "/* End XCRemoteSwiftPackageReference section */"
        )
        pbx.write_text(
            text.replace("/* End XCRemoteSwiftPackageReference section */", swan_block, 1),
            encoding="utf-8",
        )
        proc = self.run_verifier(fixture)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("must not depend on Swan in the app graph", proc.stderr)

    def test_verify_release_no_xctest_rejects_unguarded_reference(self) -> None:
        fake_root = self.tmp_path / "xctest-leak"
        script_dst = fake_root / "script" / "verify_release_no_xctest.sh"
        script_dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(XCTEST_VERIFIER, script_dst)
        script_dst.chmod(0o755)

        swift_src = fake_root / "ATProtoDrive" / "Leak.swift"
        swift_src.parent.mkdir(parents=True, exist_ok=True)
        swift_src.write_text(
            'import Foundation\nlet leaked = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"]\n',
            encoding="utf-8",
        )

        proc = subprocess.run(
            ["bash", str(script_dst)],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("ungated XCTestConfigurationFilePath", proc.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
