#!/usr/bin/env bash
# Validates .github/sibling-pins.json so release workflows and local release runs
# only accept exact 40-character lowercase hex commit SHAs for all four siblings.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PINS_FILE="$ROOT_DIR/.github/sibling-pins.json"
REPO_OWNER="${SIBLING_REPO_OWNER:-joshlacal}"
VERIFY_REMOTE=0
GITHUB_OUTPUT_FILE=""

usage() {
  cat <<'EOF' >&2
usage: verify_sibling_pins.sh [options]

Options:
  --pins-file <path>      Path to sibling-pins.json (default: .github/sibling-pins.json)
  --owner <owner>         GitHub owner/org for remote verification (default: joshlacal)
  --verify-remote         Verify each pinned commit exists on GitHub via the GitHub REST API
                          (uses SIBLING_REPOS_TOKEN or GITHUB_TOKEN if set)
  --github-output <path>  Write validated pin outputs in GitHub Actions GITHUB_OUTPUT format
  -h, --help              Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --pins-file)
      PINS_FILE="${2:-}"
      shift 2
      ;;
    --owner)
      REPO_OWNER="${2:-}"
      shift 2
      ;;
    --verify-remote)
      VERIFY_REMOTE=1
      shift
      ;;
    --github-output)
      GITHUB_OUTPUT_FILE="${2:-}"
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

if [[ -z "$PINS_FILE" || ! -f "$PINS_FILE" ]]; then
  echo "error: sibling pins file not found: ${PINS_FILE:-<empty>}" >&2
  exit 1
fi

if [[ ! "$REPO_OWNER" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "error: invalid GitHub owner '${REPO_OWNER}'" >&2
  exit 1
fi

echo "==> Validating sibling repository pins in $PINS_FILE"

PARSED_PINS="$(python3 - "$PINS_FILE" <<'PY'
import json
import re
import sys

REQUIRED = ("Petrel", "Swan", "labyrinth", "catbird-atproto")
SHA_RE = re.compile(r"^[0-9a-f]{40}$")
pins_path = sys.argv[1]


def reject_duplicates(pairs):
    seen = {}
    for key, val in pairs:
        if key in seen:
            raise ValueError(f"{pins_path}: duplicate key {key!r}")
        seen[key] = val
    return seen


try:
    with open(pins_path, "r", encoding="utf-8") as fh:
        data = json.load(fh, object_pairs_hook=reject_duplicates)
except (OSError, json.JSONDecodeError, ValueError) as exc:
    print(f"error: {exc}", file=sys.stderr)
    sys.exit(1)

if not isinstance(data, dict) or not data:
    print(f"error: {pins_path}: must be a non-empty JSON object", file=sys.stderr)
    sys.exit(1)

unexpected = sorted(set(data.keys()) - set(REQUIRED))
if unexpected:
    print(
        f"error: {pins_path}: unexpected sibling key(s): {', '.join(unexpected)}",
        file=sys.stderr,
    )
    sys.exit(1)

for name in REQUIRED:
    if name not in data:
        print(f"error: {pins_path}: missing required sibling pin {name!r}", file=sys.stderr)
        sys.exit(1)
    sha = data[name]
    if not isinstance(sha, str) or not SHA_RE.fullmatch(sha):
        print(
            f"error: {pins_path}: {name} must be an exact 40-character lowercase "
            f"hexadecimal commit SHA; symbolic refs and short SHAs are rejected (got: {sha!r})",
            file=sys.stderr,
        )
        sys.exit(1)
    print(f"{name}\t{sha}")
PY
)"

verify_remote_commit() {
  local name="$1"
  local repo="${REPO_OWNER}/${name}"
  local ref="$2"
  local api_url="https://api.github.com/repos/${repo}/commits/${ref}"
  local token="${SIBLING_REPOS_TOKEN:-${GITHUB_TOKEN:-}}"
  local -a curl_args=(
    -sS
    -H "Accept: application/vnd.github+json"
    -H "X-GitHub-Api-Version: 2022-11-28"
    -w $'\n%{http_code}'
  )
  if [[ -n "$token" ]]; then
    curl_args+=(-H "Authorization: Bearer ${token}")
  fi

  local response http_code body resolved_sha
  if ! response="$(curl "${curl_args[@]}" "$api_url")"; then
    echo "error: failed to query GitHub API for ${name} (${repo}@${ref})" >&2
    exit 1
  fi
  http_code="${response##*$'\n'}"
  body="${response%$'\n'*}"

  if [[ "$http_code" != "200" ]]; then
    echo "error: failed to verify commit ${ref} in ${repo} (HTTP ${http_code})" >&2
    exit 1
  fi

  resolved_sha="$(printf '%s' "$body" | python3 -c 'import json, sys; print(json.load(sys.stdin).get("sha", ""))')"
  if [[ "$resolved_sha" != "$ref" ]]; then
    echo "error: commit verification mismatch for ${repo}: expected ${ref}, got '${resolved_sha}'" >&2
    exit 1
  fi
  echo "    verified remote commit: ${repo}@${ref}"
}

PETREL_REF=""
SWAN_REF=""
LABYRINTH_REF=""
CATBIRD_ATPROTO_REF=""

while IFS=$'\t' read -r name sha; do
  [[ -z "$name" ]] && continue
  case "$name" in
    Petrel) PETREL_REF="$sha" ;;
    Swan) SWAN_REF="$sha" ;;
    labyrinth) LABYRINTH_REF="$sha" ;;
    catbird-atproto) CATBIRD_ATPROTO_REF="$sha" ;;
  esac
  if (( VERIFY_REMOTE )); then
    verify_remote_commit "$name" "$sha"
  fi
done <<< "$PARSED_PINS"

if [[ -n "$GITHUB_OUTPUT_FILE" ]]; then
  {
    echo "petrel_repo=${REPO_OWNER}/Petrel"
    echo "petrel_ref=${PETREL_REF}"
    echo "swan_repo=${REPO_OWNER}/Swan"
    echo "swan_ref=${SWAN_REF}"
    echo "labyrinth_repo=${REPO_OWNER}/labyrinth"
    echo "labyrinth_ref=${LABYRINTH_REF}"
    echo "catbird_atproto_repo=${REPO_OWNER}/catbird-atproto"
    echo "catbird_atproto_ref=${CATBIRD_ATPROTO_REF}"
  } >> "$GITHUB_OUTPUT_FILE"
fi

echo "PASS: All four sibling pins are exact 40-character commit SHAs."
