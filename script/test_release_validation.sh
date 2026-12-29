#!/usr/bin/env bash
# Local no-publish validation test for sibling revision pinning and release pre-flight checks.
# Keeps signing, publishing, tag creation, and CI release job execution completely out of scope.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERIFY_SCRIPT="$ROOT_DIR/script/verify_sibling_pins.sh"
RELEASE_SCRIPT="$ROOT_DIR/script/release.sh"
PINS_FILE="$ROOT_DIR/.github/sibling-pins.env"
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
  awk -F= -v k="$key" -v v="$new_val" '
    $1 == k { print k "=" v; next }
    { print }
  ' "$PINS_FILE" > "$dest"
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

# 1. Checked-in .github/sibling-pins.env passes and emits 40-char hex SHAs to GITHUB_OUTPUT
GH_OUT="$TMP_DIR/github_output.txt"
"$VERIFY_SCRIPT" --pins-file "$PINS_FILE" --github-output "$GH_OUT" >/dev/null
for key in petrel_ref swan_ref labyrinth_ref catbird_atproto_ref; do
  val="$(awk -F= -v k="$key" '$1 == k { print $2 }' "$GH_OUT")"
  if [[ ! "$val" =~ ^[0-9a-f]{40}$ ]]; then
    fail "checked-in pins emitted non-40-char SHA for $key: '$val'"
  fi
done
pass "checked-in .github/sibling-pins.env validates and emits exact 40-char SHAs"

# 2. Rejects symbolic 'main' branch ref for each of the four siblings
for var in PETREL_REF SWAN_REF LABYRINTH_REF CATBIRD_ATPROTO_REF; do
  bad_file="$TMP_DIR/symbolic-main-${var}.env"
  write_pins_variant "$bad_file" "$var" "main"
  expect_verify_rejects "rejects symbolic ref 'main' in ${var}" "$bad_file"
done

# 3. Rejects other symbolic refs (HEAD, refs/heads/*, tags, remote branches)
for sym_ref in "HEAD" "refs/heads/main" "v1.0.0" "refs/tags/v1.0.0" "origin/main"; do
  bad_file="$TMP_DIR/symbolic-${TESTS_RUN}.env"
  write_pins_variant "$bad_file" "PETREL_REF" "$sym_ref"
  expect_verify_rejects "rejects symbolic ref '${sym_ref}'" "$bad_file"
done

# 4. Rejects abbreviated, overlong, uppercase, and non-hex SHAs
for bad_sha in \
  "c89d4f2" \
  "c89d4f2fd1b9c880f2b1768ef2125a92d349d0d" \
  "c89d4f2fd1b9c880f2b1768ef2125a92d349d0d20" \
  "C89D4F2FD1B9C880F2B1768EF2125A92D349D0D2" \
  "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz" \
  ""; do
  bad_file="$TMP_DIR/bad-sha-${TESTS_RUN}.env"
  write_pins_variant "$bad_file" "LABYRINTH_REF" "$bad_sha"
  expect_verify_rejects "rejects invalid SHA '${bad_sha}'" "$bad_file"
done

# 5. Rejects missing key, malformed repo, duplicate key, and unexpected key
missing_file="$TMP_DIR/missing-ref.env"
grep -v '^SWAN_REF=' "$PINS_FILE" > "$missing_file"
expect_verify_rejects "rejects missing SWAN_REF" "$missing_file"

bad_repo_file="$TMP_DIR/bad-repo.env"
write_pins_variant "$bad_repo_file" "SWAN_REPO" "not-a-repo"
expect_verify_rejects "rejects malformed SWAN_REPO" "$bad_repo_file"

dup_file="$TMP_DIR/dup-key.env"
cp "$PINS_FILE" "$dup_file"
echo "PETREL_REF=c89d4f2fd1b9c880f2b1768ef2125a92d349d0d2" >> "$dup_file"
expect_verify_rejects "rejects duplicate key" "$dup_file"

unknown_file="$TMP_DIR/unknown-key.env"
cp "$PINS_FILE" "$unknown_file"
echo "EXTRA_REF=main" >> "$unknown_file"
expect_verify_rejects "rejects unexpected key" "$unknown_file"

# 6. Verify release.yml gates all downstream jobs on prepare's remote pin verification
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
assert "./script/verify_sibling_pins.sh" in prepare_body, "prepare job must run ./script/verify_sibling_pins.sh"
assert "--verify-remote" in prepare_body, "prepare job must verify remote commits with --verify-remote"
assert '--github-output "$GITHUB_OUTPUT"' in prepare_body, "prepare job must emit verified outputs to GITHUB_OUTPUT"

downstream_jobs = [name for name in jobs if name != "prepare"]
assert downstream_jobs, "expected downstream release jobs"
for name in downstream_jobs:
    body = jobs[name]
    has_single = bool(re.search(r"^    needs:\s*prepare\s*$", body, re.MULTILINE))
    has_list = bool(re.search(r"^    needs:\n(?:      - .+\n)*      - prepare\s*$", body, re.MULTILINE))
    assert has_single or has_list, f"job '{name}' must depend on 'prepare' before running"

# Ensure every actions/checkout ref uses needs.prepare.outputs.*_ref (never a symbolic ref)
for ref_line in re.findall(r"^\s*ref:\s*(.+?)\s*$", text, re.MULTILINE):
    assert re.match(r"^\$\{\{\s*needs\.prepare\.outputs\.[a-z_]+_ref\s*\}\}$", ref_line), (
        f"unexpected checkout ref in release.yml: {ref_line}"
    )
PY
pass "release.yml gates all downstream jobs on prepare remote pin verification"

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

BAD_PINS="$TMP_DIR/release-symbolic.env"
write_pins_variant "$BAD_PINS" "PETREL_REF" "main"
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

echo "PASS: All ${TESTS_RUN} local no-publish release validation checks passed."
