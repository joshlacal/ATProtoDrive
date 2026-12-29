#!/usr/bin/env bash
set -euo pipefail

# Regenerate the checked-in SwiftLint baseline (.swiftlint-baseline.json)
# with deterministic JSON formatting so pre-existing findings are tracked
# cleanly while any newly introduced SwiftLint violations fail strictly.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

swiftlint_bin="${SWIFTLINT_BIN:-swiftlint}"
if ! command -v "$swiftlint_bin" >/dev/null 2>&1; then
    echo "error: swiftlint binary not found (${swiftlint_bin}); install with: brew install swiftlint" >&2
    exit 1
fi

tmp_dir="${TMPDIR:-/tmp}"
tmp_baseline="$(mktemp "${tmp_dir%/}/swiftlint-baseline.XXXXXX")"
trap 'rm -f "$tmp_baseline"' EXIT

# SwiftLint exits 2 when strict violations are recorded while writing the baseline.
status=0
"$swiftlint_bin" lint --strict --config .swiftlint.yml --write-baseline "$tmp_baseline" || status=$?
if [[ "$status" -ne 0 && "$status" -ne 2 ]]; then
    exit "$status"
fi

python3 - "$tmp_baseline" ".swiftlint-baseline.json" <<'PY'
import json
import sys
from pathlib import Path

src = Path(sys.argv[1])
dst = Path(sys.argv[2])

entries = json.loads(src.read_text(encoding="utf-8"))
entries.sort(
    key=lambda item: (
        item["violation"]["location"].get("file", ""),
        item["violation"]["location"].get("line") or 0,
        item["violation"]["location"].get("character") or 0,
        item["violation"].get("ruleIdentifier", ""),
        item.get("text", ""),
    )
)
dst.write_text(
    json.dumps(entries, indent=2, sort_keys=True, ensure_ascii=False) + "\n",
    encoding="utf-8",
)
print(f"Wrote {len(entries)} baselined SwiftLint violations to {dst}")
PY
