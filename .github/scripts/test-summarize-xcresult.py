#!/usr/bin/env python3
"""Tests for .github/scripts/summarize-xcresult.py."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPT = REPO_ROOT / ".github" / "scripts" / "summarize-xcresult.py"


class SummarizeXcresultTests(unittest.TestCase):
    def _run_script(self, payload: str, *, use_file: bool = True) -> str:
        if use_file:
            with tempfile.NamedTemporaryFile(
                mode="w", suffix=".json", encoding="utf-8", delete=False
            ) as tmp:
                tmp.write(payload)
                tmp_path = Path(tmp.name)
            try:
                proc = subprocess.run(
                    [sys.executable, str(SCRIPT), str(tmp_path)],
                    check=True,
                    capture_output=True,
                    text=True,
                )
            finally:
                tmp_path.unlink(missing_ok=True)
            return proc.stdout

        proc = subprocess.run(
            [sys.executable, str(SCRIPT)],
            input=payload,
            check=True,
            capture_output=True,
            text=True,
        )
        return proc.stdout

    def test_passing_summary(self) -> None:
        payload = json.dumps(
            {
                "result": "Passed",
                "totalTestCount": 42,
                "passedTests": 41,
                "failedTests": 0,
                "skippedTests": 1,
                "expectedFailures": 0,
                "testFailures": [],
            }
        )
        out = self._run_script(payload)
        self.assertIn("### macOS Test Results Summary", out)
        self.assertIn("**Result:** `Passed`", out)
        self.assertIn("**Total:** 42", out)
        self.assertIn("**Passed:** 41", out)
        self.assertIn("**Failed:** 0", out)
        self.assertIn("**Skipped:** 1", out)
        self.assertNotIn("#### Failing Tests", out)

    def test_failing_summary_lists_failed_tests_and_details(self) -> None:
        payload = json.dumps(
            {
                "result": "Failed",
                "totalTestCount": 10,
                "passedTests": 7,
                "failedTests": 2,
                "skippedTests": 0,
                "expectedFailures": 1,
                "testFailures": [
                    {
                        "testIdentifierString": "ATProtoDriveTests/SyncTests/testTimeout()",
                        "failureText": "Test exceeded\n   execution time allowance",
                    },
                    {
                        "targetName": "ATProtoDriveTests",
                        "testName": "testRecoveryExport()",
                        "failureText": "XCTAssertEqual failed: (1) is not equal to (2)",
                    },
                ],
            }
        )
        out = self._run_script(payload, use_file=False)
        self.assertIn("**Result:** `Failed`", out)
        self.assertIn("**Failed:** 2", out)
        self.assertIn("**Expected Failures:** 1", out)
        self.assertIn("#### Failing Tests", out)
        self.assertIn(
            "- `ATProtoDriveTests/SyncTests/testTimeout()`: Test exceeded execution time allowance",
            out,
        )
        self.assertIn(
            "- `ATProtoDriveTests/testRecoveryExport()`: XCTAssertEqual failed: (1) is not equal to (2)",
            out,
        )

    def test_malformed_json_does_not_fail(self) -> None:
        out = self._run_script("{not valid json")
        self.assertIn("### macOS Test Results Summary", out)
        self.assertIn("Unable to parse", out)


if __name__ == "__main__":
    unittest.main(verbosity=2)
