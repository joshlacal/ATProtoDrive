#!/usr/bin/env python3
"""Format `xcrun xcresulttool get test-results summary` JSON as Markdown."""

from __future__ import annotations

import json
import sys
from pathlib import Path
from typing import Any

MAX_FAILURE_TEXT_LEN = 240


def _collapse_whitespace(text: str) -> str:
    collapsed = " ".join(text.split())
    if len(collapsed) > MAX_FAILURE_TEXT_LEN:
        return collapsed[: MAX_FAILURE_TEXT_LEN - 3].rstrip() + "..."
    return collapsed


def _format_failure(failure: dict[str, Any]) -> str:
    identifier = failure.get("testIdentifierString")
    if not identifier:
        target = failure.get("targetName")
        test_name = failure.get("testName")
        if target and test_name:
            identifier = f"{target}/{test_name}"
        elif test_name:
            identifier = str(test_name)
        else:
            identifier = "Unknown test"

    safe_id = str(identifier).replace("`", "'")
    failure_text = failure.get("failureText")
    if failure_text:
        detail = _collapse_whitespace(str(failure_text))
        if detail:
            return f"- `{safe_id}`: {detail}"
    return f"- `{safe_id}`"


def render_summary(raw_text: str) -> str:
    lines = ["### macOS Test Results Summary", ""]
    try:
        data = json.loads(raw_text)
    except json.JSONDecodeError as exc:
        lines.append(
            f"Unable to parse `xcresulttool` summary JSON (`{exc.msg}`)."
        )
        return "\n".join(lines) + "\n"

    if not isinstance(data, dict):
        lines.append("Unexpected `xcresulttool` summary format (expected JSON object).")
        return "\n".join(lines) + "\n"

    result = str(data.get("result") or "Unknown")
    total = data.get("totalTestCount", 0)
    passed = data.get("passedTests", 0)
    failed = data.get("failedTests", 0)
    skipped = data.get("skippedTests", 0)
    expected_failures = data.get("expectedFailures", 0)

    metrics = [
        f"**Result:** `{result}`",
        f"**Total:** {total}",
        f"**Passed:** {passed}",
        f"**Failed:** {failed}",
        f"**Skipped:** {skipped}",
    ]
    if expected_failures:
        metrics.append(f"**Expected Failures:** {expected_failures}")

    lines.append("- " + " | ".join(metrics))

    failures = data.get("testFailures")
    if isinstance(failures, list) and failures:
        lines.extend(["", "#### Failing Tests", ""])
        for entry in failures:
            if isinstance(entry, dict):
                lines.append(_format_failure(entry))
            else:
                lines.append(f"- `{entry}`")

    return "\n".join(lines) + "\n"


def main(argv: list[str]) -> int:
    if len(argv) > 2:
        sys.stderr.write("Usage: summarize-xcresult.py [summary.json|-]\n")
        return 2

    if len(argv) == 2 and argv[1] != "-":
        raw_text = Path(argv[1]).read_text(encoding="utf-8")
    else:
        raw_text = sys.stdin.read()

    sys.stdout.write(render_summary(raw_text))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
