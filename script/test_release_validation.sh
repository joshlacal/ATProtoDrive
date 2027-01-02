#!/usr/bin/env bash
# Local no-publish validation test for sibling revision pinning and release pre-flight checks.
# Keeps signing, publishing, tag creation, and CI release job execution completely out of scope.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERIFY_SCRIPT="$ROOT_DIR/script/verify_sibling_pins.sh"
RELEASE_SCRIPT="$ROOT_DIR/script/release.sh"
PINS_FILE="$ROOT_DIR/.github/sibling-pins.json"
LEGACY_PINS_FILE="$ROOT_DIR/.github/sibling-pins.env"
CHECK_PINS_SCRIPT="$ROOT_DIR/.github/scripts/check-sibling-pins.py"
WORKFLOW_FILE="$ROOT_DIR/.github/workflows/release.yml"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/atd-release-validation.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

TESTS_RUN=0

pass() {
  TESTS_RUN=$((TESTS_RUN + 1))
  echo "  [PASS] $1"
}

fail() {
  echo "  [FAIL] $1" >&2
  exit 1
}

write_pins_variant() {
  local dest="$1"
  local key="$2"
  local new_val="$3"
  python3 - "$PINS_FILE" "$dest" "$key" "$new_val" <<'PY'
import json
import sys

src, dst, key, val = sys.argv[1:5]
with open(src, "r", encoding="utf-8") as fh:
    data = json.load(fh)
data[key] = val
with open(dst, "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY
}

expect_verify_rejects() {
  local label="$1"
  local candidate_file="$2"
  local output
  if output="$("$VERIFY_SCRIPT" --pins-file "$candidate_file" 2>&1)"; then
    fail "$label: expected verify_sibling_pins.sh to reject, but it exited 0"
  fi
  if [[ -z "$output" ]]; then
    fail "$label: expected diagnostic error output"
  fi
  pass "$label"
}

echo "==> Running local no-publish release pin validation tests"

# 0. Single source of truth: .github/sibling-pins.env must not exist, and check-sibling-pins.py passes
if [[ -e "$LEGACY_PINS_FILE" ]]; then
  fail "duplicate sibling pin file still exists: $LEGACY_PINS_FILE"
fi
pass "no duplicate .github/sibling-pins.env file exists"

python3 "$CHECK_PINS_SCRIPT" >/dev/null
pass ".github/scripts/check-sibling-pins.py validates .github/sibling-pins.json and all workflows"

# 1. Checked-in .github/sibling-pins.json passes and emits 40-char hex SHAs to GITHUB_OUTPUT
GH_OUT="$TMP_DIR/github_output.txt"
"$VERIFY_SCRIPT" --pins-file "$PINS_FILE" --github-output "$GH_OUT" >/dev/null
for key in petrel_ref swan_ref labyrinth_ref catbird_atproto_ref; do
  val="$(awk -F= -v k="$key" '$1 == k { print $2 }' "$GH_OUT")"
  if [[ ! "$val" =~ ^[0-9a-f]{40}$ ]]; then
    fail "checked-in pins emitted non-40-char SHA for $key: '$val'"
  fi
done
pass "checked-in .github/sibling-pins.json validates and emits exact 40-char SHAs"

# 2. Rejects symbolic 'main' branch ref for each of the four siblings
for repo in Petrel Swan labyrinth catbird-atproto; do
  bad_file="$TMP_DIR/symbolic-main-${repo}.json"
  write_pins_variant "$bad_file" "$repo" "main"
  expect_verify_rejects "rejects symbolic ref 'main' in ${repo}" "$bad_file"
done

# 3. Rejects other symbolic refs (HEAD, refs/heads/*, tags, remote branches)
for sym_ref in "HEAD" "refs/heads/main" "v1.0.0" "refs/tags/v1.0.0" "origin/main"; do
  bad_file="$TMP_DIR/symbolic-${TESTS_RUN}.json"
  write_pins_variant "$bad_file" "Petrel" "$sym_ref"
  expect_verify_rejects "rejects symbolic ref '${sym_ref}'" "$bad_file"
done

# 4. Rejects abbreviated, overlong, uppercase, and non-hex SHAs
for bad_sha in \
  "fdfb032" \
  "fdfb032a8dfb4ebeda4d48d53e92161d0e4f63f" \
  "fdfb032a8dfb4ebeda4d48d53e92161d0e4f63f30" \
  "FDFB032A8DFB4EBEDA4D48D53E92161D0E4F63F3" \
  "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz" \
  ""; do
  bad_file="$TMP_DIR/bad-sha-${TESTS_RUN}.json"
  write_pins_variant "$bad_file" "labyrinth" "$bad_sha"
  expect_verify_rejects "rejects invalid SHA '${bad_sha}'" "$bad_file"
done

# 5. Rejects missing key, duplicate JSON key, unexpected key, invalid JSON, and empty object
missing_file="$TMP_DIR/missing-ref.json"
python3 - "$PINS_FILE" "$missing_file" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)
del data["Swan"]
with open(sys.argv[2], "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2)
    fh.write("\n")
PY
expect_verify_rejects "rejects missing Swan key" "$missing_file"

dup_file="$TMP_DIR/dup-key.json"
cat > "$dup_file" <<'JSON'
{
  "Petrel": "fdfb032a8dfb4ebeda4d48d53e92161d0e4f63f3",
  "Petrel": "fdfb032a8dfb4ebeda4d48d53e92161d0e4f63f3",
  "Swan": "cdc75e67ea908047e91817493a84c2d2fd1a75ba",
  "catbird-atproto": "a5b4438fddddcbecbdb22b48fbe8b5c2a05eac7a",
  "labyrinth": "f3471a9eacced352fed7310aafe789b45bdb1aaf"
}
JSON
expect_verify_rejects "rejects duplicate JSON key" "$dup_file"

unknown_file="$TMP_DIR/unknown-key.json"
write_pins_variant "$unknown_file" "extra-repo" "fdfb032a8dfb4ebeda4d48d53e92161d0e4f63f3"
expect_verify_rejects "rejects unexpected sibling key" "$unknown_file"

invalid_json="$TMP_DIR/invalid.json"
printf '{not valid json\n' > "$invalid_json"
expect_verify_rejects "rejects invalid JSON" "$invalid_json"

empty_json="$TMP_DIR/empty.json"
printf '{}\n' > "$empty_json"
expect_verify_rejects "rejects empty JSON object" "$empty_json"

# 6. Verify release.yml gates all downstream jobs on prepare's remote pin verification
#    and consumes .github/sibling-pins.json via .github/scripts/checkout-siblings.sh
python3 - "$WORKFLOW_FILE" <<'PY'
import pathlib
import re
import sys

text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")

# Split top-level jobs under "jobs:"
jobs_match = re.search(r"^jobs:\n([\s\S]+)$", text, re.MULTILINE)
assert jobs_match, "missing jobs: section in release.yml"
jobs_body = jobs_match.group(1)

job_headers = list(re.finditer(r"^  ([A-Za-z0-9_-]+):\s*$", jobs_body, re.MULTILINE))
assert job_headers, "no jobs found in release.yml"

jobs = {}
for idx, m in enumerate(job_headers):
    name = m.group(1)
    start = m.end()
    end = job_headers[idx + 1].start() if idx + 1 < len(job_headers) else len(jobs_body)
    jobs[name] = jobs_body[start:end]

assert "prepare" in jobs, "missing prepare job in release.yml"
prepare_body = jobs["prepare"]
assert "python3 .github/scripts/check-sibling-pins.py" in prepare_body, (
    "prepare job must run python3 .github/scripts/check-sibling-pins.py"
)
assert "./script/verify_sibling_pins.sh --verify-remote" in prepare_body, (
    "prepare job must run ./script/verify_sibling_pins.sh --verify-remote"
)

downstream_jobs = [name for name in jobs if name != "prepare"]
assert downstream_jobs, "expected downstream release jobs"
for name in downstream_jobs:
    body = jobs[name]
    has_single = bool(re.search(r"^    needs:\s*prepare\s*$", body, re.MULTILINE))
    has_list = bool(re.search(r"^    needs:\n(?:      - .+\n)*      - prepare\s*$", body, re.MULTILINE))
    assert has_single or has_list, f"job '{name}' must depend on 'prepare' before running"
    assert "./.github/scripts/checkout-siblings.sh" in body, (
        f"job '{name}' must check out siblings via ./.github/scripts/checkout-siblings.sh"
    )

assert "sibling-pins.env" not in text, "release.yml must not reference legacy sibling-pins.env"
assert not re.search(r"^\s*ref:\s*", text, re.MULTILINE), (
    "release.yml must not use inline checkout ref: overrides; use checkout-siblings.sh instead"
)

assert "release-macos" in jobs, "missing release-macos job in release.yml"
macos_body = jobs["release-macos"]
assert re.search(r"^    runs-on:\s*xcode-27\s*$", macos_body, re.MULTILINE), (
    "release-macos job must run on xcode-27 (Swift 6.4-capable Xcode 27 runner)"
)
assert "macos-15" not in macos_body, (
    "release-macos job must not use macos-15 (defaults to Xcode 16.4 / Swift 6.1)"
)
assert re.search(
    r"^      DEVELOPER_DIR:\s*/Applications/Xcode_27\.2\.app/Contents/Developer\s*$",
    macos_body,
    re.MULTILINE,
), "release-macos job must set DEVELOPER_DIR to /Applications/Xcode_27.2.app/Contents/Developer"

checkout_idx = macos_body.find("./.github/scripts/checkout-siblings.sh --all")
preflight_idx = macos_body.find("xcodebuild -resolvePackageDependencies")
signing_idx = macos_body.find("security create-keychain")
release_idx = macos_body.find("workspace/ATProtoDrive/script/release.sh")
assert checkout_idx != -1, "release-macos must check out all siblings"
assert preflight_idx != -1, "release-macos must preflight package resolution with xcodebuild -resolvePackageDependencies"
assert signing_idx != -1, "release-macos must configure ephemeral signing keychain"
assert release_idx != -1, "release-macos must invoke script/release.sh"
assert checkout_idx < preflight_idx < signing_idx < release_idx, (
    "release-macos must run toolchain & package-resolution preflight after sibling checkout and before signing"
)
assert "xcodebuild -version" in macos_body and "xcrun swift --version" in macos_body, (
    "release-macos preflight must check xcodebuild -version and xcrun swift --version"
)
PY
pass "release.yml gates all downstream jobs on prepare pin checks, uses checkout-siblings.sh, and preflights Xcode 27 / Swift 6.4 before signing"

# 7. Local no-publish release.sh pre-flight check (no signing, no publishing, no tag creation)
TAGS_BEFORE="$(git -C "$ROOT_DIR" tag --list)"

GOOD_OUT="$TMP_DIR/release-good"
"$RELEASE_SCRIPT" \
  --dry-run \
  --skip-app \
  --skip-recovery \
  --skip-publish \
  --output-dir "$GOOD_OUT" >/dev/null
if [[ ! -f "$GOOD_OUT/RELEASE_NOTES.md" ]]; then
  fail "no-publish release.sh dry-run did not write RELEASE_NOTES.md"
fi
pass "no-publish release.sh pre-flight passes with checked-in exact SHAs"

BAD_PINS="$TMP_DIR/release-symbolic.json"
write_pins_variant "$BAD_PINS" "Petrel" "main"
BAD_OUT="$TMP_DIR/release-bad"
if ATD_SIBLING_PINS_FILE="$BAD_PINS" "$RELEASE_SCRIPT" \
  --dry-run \
  --skip-app \
  --skip-recovery \
  --skip-publish \
  --output-dir "$BAD_OUT" >/dev/null 2>&1; then
  fail "release.sh accepted symbolic ref in ATD_SIBLING_PINS_FILE"
fi
if [[ -f "$BAD_OUT/RELEASE_NOTES.md" ]]; then
  fail "release.sh wrote RELEASE_NOTES.md despite symbolic sibling ref"
fi
pass "no-publish release.sh rejects symbolic sibling refs before staging output"

TAGS_AFTER="$(git -C "$ROOT_DIR" tag --list)"
if [[ "$TAGS_BEFORE" != "$TAGS_AFTER" ]]; then
  fail "validation test unexpectedly modified git tags"
fi
pass "no git tags created during validation test"

# 8. Xcode project.pbxproj integrity: no duplicate object UUIDs, no undefined UUID refs,
#    and Version.xcconfig wired to both project-level Debug and Release configurations.
python3 - "$ROOT_DIR/ATProtoDrive.xcodeproj/project.pbxproj" <<'PY'
from collections import Counter
from pathlib import Path
import re
import sys

pbx = Path(sys.argv[1]).read_text(encoding="utf-8")
defs = re.findall(r"^\t\t([0-9A-Fa-f]{24})\s*(?:/\*.*?\*/\s*)?=\s*\{", pbx, re.M)
counts = Counter(defs)
dups = {k: v for k, v in counts.items() if v > 1}
assert not dups, f"duplicate object UUIDs in project.pbxproj: {dups}"

refs = set(re.findall(r"\b([0-9A-F]{24})\b", pbx))
missing = sorted(refs - set(defs))
assert not missing, f"undefined object UUID references in project.pbxproj: {missing}"

ver_matches = re.findall(
    r"^\t\t([0-9A-Fa-f]{24})\s*/\*\s*Version\.xcconfig\s*\*/\s*=\s*\{isa = PBXFileReference;",
    pbx,
    re.M,
)
assert len(ver_matches) == 1, f"expected 1 Version.xcconfig PBXFileReference, found {ver_matches}"
ver_id = ver_matches[0]
base_refs = re.findall(
    rf"baseConfigurationReference = {ver_id} /\* Version\.xcconfig \*/;",
    pbx,
)
assert len(base_refs) == 2, f"expected 2 baseConfigurationReference entries for Version.xcconfig, found {len(base_refs)}"
PY
pass "project.pbxproj has unique object UUIDs and valid Version.xcconfig wiring"

echo "PASS: All ${TESTS_RUN} local no-publish release validation checks passed."
