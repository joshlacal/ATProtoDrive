#!/usr/bin/env python3
"""Unit tests for script/verify_dependency_pins.py and script/verify_release_no_xctest.sh."""

from __future__ import annotations

import json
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
        Path(".github/sibling-pins.json"),
        Path(".github/workflows/ci.yml"),
        Path(".github/workflows/swan-integration.yml"),
        Path("ATProtoDrive.xcodeproj/project.pbxproj"),
        Path(
            "ATProtoDrive.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        ),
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

    def test_rejects_unpinned_local_xcode_sibling(self) -> None:
        fixture = copy_manifests_fixture(self.tmp_path / "unpinned-xcode-sibling")
        pins_path = fixture / ".github" / "sibling-pins.json"
        pins = json.loads(pins_path.read_text(encoding="utf-8"))
        del pins["Swan"]
        pins_path.write_text(json.dumps(pins, indent=2) + "\n", encoding="utf-8")
        proc = self.run_verifier(fixture)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("is not pinned in .github/sibling-pins.json", proc.stderr)

    def test_rejects_sibling_pin_mismatch_with_cargo_and_swan_manifests(self) -> None:
        fixture = copy_manifests_fixture(self.tmp_path / "pin-mismatch")
        pins_path = fixture / ".github" / "sibling-pins.json"
        pins = json.loads(pins_path.read_text(encoding="utf-8"))
        pins["Petrel"] = "0" * 40
        pins_path.write_text(json.dumps(pins, indent=2) + "\n", encoding="utf-8")
        proc = self.run_verifier(fixture)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("does not match .github/sibling-pins.json", proc.stderr)

    def test_rejects_hardcoded_sibling_checkout_in_workflow(self) -> None:
        fixture = copy_manifests_fixture(self.tmp_path / "workflow-inline-checkout")
        ci_yml = fixture / ".github" / "workflows" / "ci.yml"
        text = ci_yml.read_text(encoding="utf-8")
        ci_yml.write_text(
            text
            + "\n      - uses: actions/checkout@v4\n        with:\n          repository: joshlacal/Petrel\n",
            encoding="utf-8",
        )
        proc = self.run_verifier(fixture)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("inline checkout of joshlacal/Petrel", proc.stderr)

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
