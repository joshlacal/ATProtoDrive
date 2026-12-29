#!/usr/bin/env python3
"""Tests for .github/scripts/checkout-siblings.sh and check-sibling-pins.py."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CHECKOUT_HELPER = REPO_ROOT / ".github" / "scripts" / "checkout-siblings.sh"
PIN_CHECKER = REPO_ROOT / ".github" / "scripts" / "check-sibling-pins.py"


def run_git(cwd: Path, *args: str) -> str:
    env = os.environ.copy()
    env.update(
        {
            "GIT_AUTHOR_NAME": "Test Author",
            "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Test Author",
            "GIT_COMMITTER_EMAIL": "test@example.com",
        }
    )
    proc = subprocess.run(
        ["git", *args],
        cwd=cwd,
        env=env,
        check=True,
        capture_output=True,
        text=True,
    )
    return proc.stdout.strip()


def create_bare_sibling(bare_root: Path, name: str) -> str:
    work = bare_root / f"_work_{name}"
    work.mkdir(parents=True)
    run_git(work, "init", "-q", "-b", "main")
    (work / "README.md").write_text(f"# {name}\n", encoding="utf-8")
    run_git(work, "add", "README.md")
    run_git(work, "commit", "-q", "-m", "initial commit")
    pinned_sha = run_git(work, "rev-parse", "HEAD")

    bare = bare_root / f"{name}.git"
    run_git(bare_root, "clone", "-q", "--bare", str(work), str(bare))
    shutil.rmtree(work)
    return pinned_sha


def setup_fake_repo(workspace: Path, pins: dict[str, str]) -> Path:
    fake_repo = workspace / "ATProtoDrive"
    scripts_dir = fake_repo / ".github" / "scripts"
    scripts_dir.mkdir(parents=True)
    (fake_repo / ".github" / "sibling-pins.json").write_text(
        json.dumps(pins, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    for helper in (CHECKOUT_HELPER, PIN_CHECKER):
        dst = scripts_dir / helper.name
        shutil.copy2(helper, dst)
        dst.chmod(0o755)
    return fake_repo


class SiblingHelpersSafetyTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="atd-sibling-test-")
        self.tmp_path = Path(self._tmp.name)
        self.bare_root = self.tmp_path / "remotes"
        self.bare_root.mkdir()
        self.pins = {
            name: create_bare_sibling(self.bare_root, name)
            for name in ("Petrel", "Swan", "catbird-atproto", "labyrinth")
        }
        self.base_env = os.environ.copy()
        self.base_env["SIBLING_GIT_BASE_URL"] = f"file://{self.bare_root}"

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_checkout_siblings_refuses_existing_default_parent_and_preserves_marker(
        self,
    ) -> None:
        ws = self.tmp_path / "local-dev-checkout"
        fake_repo = setup_fake_repo(ws, self.pins)

        existing_sibling = ws / "Petrel"
        existing_sibling.mkdir(parents=True)
        marker = existing_sibling / "UNCOMMITTED_WORK.txt"
        marker.write_text("keep-intact\n", encoding="utf-8")

        proc = subprocess.run(
            ["./.github/scripts/checkout-siblings.sh", "Petrel", "labyrinth"],
            cwd=fake_repo,
            env=self.base_env,
            capture_output=True,
            text=True,
        )

        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("already exists", proc.stderr)
        self.assertEqual(marker.read_text(encoding="utf-8"), "keep-intact\n")
        self.assertFalse((ws / "labyrinth").exists())

    def test_checkout_siblings_refuses_dangling_symlink(self) -> None:
        ws = self.tmp_path / "symlink-checkout"
        fake_repo = setup_fake_repo(ws, self.pins)
        custom_dest = self.tmp_path / "symlink-dest"
        custom_dest.mkdir()
        dangling = custom_dest / "Swan"
        dangling.symlink_to(self.tmp_path / "does-not-exist")

        proc = subprocess.run(
            [
                "./.github/scripts/checkout-siblings.sh",
                "--dest",
                str(custom_dest),
                "Swan",
            ],
            cwd=fake_repo,
            env=self.base_env,
            capture_output=True,
            text=True,
        )

        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("already exists", proc.stderr)
        self.assertTrue(dangling.is_symlink())

    def test_checkout_siblings_named_and_all_succeed_in_fresh_workspace(self) -> None:
        ws = self.tmp_path / "fresh-checkout"
        fake_repo = setup_fake_repo(ws, self.pins)
        named_dest = self.tmp_path / "named-dest"

        proc = subprocess.run(
            [
                "./.github/scripts/checkout-siblings.sh",
                "--dest",
                str(named_dest),
                "labyrinth",
                "Petrel",
                "catbird-atproto",
            ],
            cwd=fake_repo,
            env=self.base_env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        for name in ("labyrinth", "Petrel", "catbird-atproto"):
            self.assertEqual(
                run_git(named_dest / name, "rev-parse", "HEAD"), self.pins[name]
            )
        self.assertFalse((named_dest / "Swan").exists())

        all_dest = self.tmp_path / "all-dest"
        proc_all = subprocess.run(
            [
                "./.github/scripts/checkout-siblings.sh",
                "--dest",
                str(all_dest),
                "--all",
            ],
            cwd=fake_repo,
            env=self.base_env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc_all.returncode, 0, proc_all.stderr)
        for name, expected_sha in self.pins.items():
            self.assertEqual(
                run_git(all_dest / name, "rev-parse", "HEAD"), expected_sha
            )

    def test_checkout_siblings_fails_closed_on_malformed_manifest(self) -> None:
        cases = [
            ("invalid-json", "{not valid json\n"),
            ("empty-object", "{}\n"),
            (
                "bad-sha",
                json.dumps(
                    {**self.pins, "Swan": "not-a-valid-sha"},
                    indent=2,
                    sort_keys=True,
                )
                + "\n",
            ),
        ]
        for label, manifest_text in cases:
            with self.subTest(case=label):
                ws = self.tmp_path / f"malformed-{label}"
                fake_repo = setup_fake_repo(ws, self.pins)
                (fake_repo / ".github" / "sibling-pins.json").write_text(
                    manifest_text, encoding="utf-8"
                )
                dest = self.tmp_path / f"malformed-dest-{label}"
                proc = subprocess.run(
                    [
                        "./.github/scripts/checkout-siblings.sh",
                        "--dest",
                        str(dest),
                        "--all",
                    ],
                    cwd=fake_repo,
                    env=self.base_env,
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(proc.returncode, 0)
                self.assertFalse(dest.exists())

    def test_helper_avoids_bash4_only_builtins(self) -> None:
        content = CHECKOUT_HELPER.read_text(encoding="utf-8")
        self.assertIsNone(
            re.search(r"\b(mapfile|readarray)\b", content),
            "checkout-siblings.sh must remain compatible with macOS /bin/bash (Bash 3.2)",
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
