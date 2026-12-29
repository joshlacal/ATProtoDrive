#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE=""
PRODUCTS_DIR=""

usage() {
  cat <<'EOF' >&2
usage: verify_release_no_xctest.sh [--app <path/to/ATProtoDrive.app>] [--products-dir <path/to/Release>]

Verifies that:
  1. No production Swift source under ATProtoDrive/, ATProtoDriveFileProvider/, or
     ATProtoDriveSyncAgent/ references XCTestConfigurationFilePath or
     XCTestSessionIdentifier outside #if DEBUG blocks.
  2. When --app or --products-dir is provided, the compiled Release binaries for
     ATProtoDrive, ATProtoDriveFileProvider, and ATProtoDriveSyncAgent contain
     no XCTestConfigurationFilePath or XCTestSessionIdentifier strings.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app)
      APP_BUNDLE="${2:-}"
      shift 2
      ;;
    --products-dir)
      PRODUCTS_DIR="${2:-}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage
      exit 2
      ;;
  esac
done

python3 - "$ROOT_DIR" <<'PY'
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
source_dirs = [
    root / "ATProtoDrive",
    root / "ATProtoDriveFileProvider",
    root / "ATProtoDriveSyncAgent",
    root / "Packages/DriveCore/Sources",
]
forbidden = ("XCTestConfigurationFilePath", "XCTestSessionIdentifier")

# Track Swift #if / #elseif / #else / #endif conditional compilation blocks.
# Each frame is a tuple: (in_debug_branch: bool)
directive_re = re.compile(r"^\s*#(if|elseif|else|endif)\b(.*)$")
debug_cond_re = re.compile(r"\bDEBUG\b")

violations = []

for src_dir in source_dirs:
    if not src_dir.is_dir():
        continue
    for swift_file in sorted(src_dir.rglob("*.swift")):
        stack = []
        rel = swift_file.relative_to(root)
        lines = swift_file.read_text(encoding="utf-8").splitlines()
        for lineno, line in enumerate(lines, start=1):
            stripped = line.strip()
            m = directive_re.match(line)
            if m:
                kind, expr = m.group(1), m.group(2)
                if kind == "if":
                    is_debug = bool(debug_cond_re.search(expr)) and "!" not in expr
                    stack.append(is_debug)
                elif kind == "elseif":
                    is_debug = bool(debug_cond_re.search(expr)) and "!" not in expr
                    if stack:
                        stack[-1] = is_debug
                elif kind == "else":
                    if stack:
                        stack[-1] = False
                elif kind == "endif":
                    if stack:
                        stack.pop()
                continue

            if stripped.startswith("//"):
                continue

            in_debug = any(stack)
            if not in_debug:
                for token in forbidden:
                    if token in line:
                        violations.append(f"{rel}:{lineno}: ungated {token}: {stripped}")

if violations:
    print("FAIL: Found XCTest environment checks outside #if DEBUG in production sources:", file=sys.stderr)
    for v in violations:
        print(f"  {v}", file=sys.stderr)
    sys.exit(1)

print("PASS: All production Swift sources gate XCTest environment checks behind #if DEBUG.")
PY

check_binary() {
  local bin_path="$1"
  local label="$2"
  if [[ ! -f "$bin_path" ]]; then
    echo "error: expected Release binary not found for $label: $bin_path" >&2
    exit 1
  fi
  local matches
  matches="$(strings "$bin_path" | grep -E 'XCTestConfigurationFilePath|XCTestSessionIdentifier' || true)"
  if [[ -n "$matches" ]]; then
    echo "FAIL: Release binary for $label contains XCTest environment strings ($bin_path):" >&2
    echo "$matches" >&2
    exit 1
  fi
  echo "PASS: Release binary for $label has no XCTest environment strings ($bin_path)."
}

if [[ -n "$PRODUCTS_DIR" && -z "$APP_BUNDLE" ]]; then
  APP_BUNDLE="$PRODUCTS_DIR/ATProtoDrive.app"
fi

if [[ -n "$APP_BUNDLE" ]]; then
  check_binary "$APP_BUNDLE/Contents/MacOS/ATProtoDrive" "ATProtoDrive"
  check_binary "$APP_BUNDLE/Contents/PlugIns/ATProtoDriveFileProvider.appex/Contents/MacOS/ATProtoDriveFileProvider" "ATProtoDriveFileProvider"
  check_binary "$APP_BUNDLE/Contents/Helpers/ATProtoDriveSyncAgent.app/Contents/MacOS/ATProtoDriveSyncAgent" "ATProtoDriveSyncAgent"
fi
