#!/usr/bin/env bash
# Validates .github/sibling-pins.env so release workflows and local release runs
# only accept exact 40-character lowercase hex commit SHAs for all four siblings.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PINS_FILE="$ROOT_DIR/.github/sibling-pins.env"
VERIFY_REMOTE=0
GITHUB_OUTPUT_FILE=""

usage() {
  cat <<'EOF' >&2
usage: verify_sibling_pins.sh [options]

Options:
  --pins-file <path>      Path to sibling-pins.env (default: .github/sibling-pins.env)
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

PETREL_REPO=""
PETREL_REF=""
SWAN_REPO=""
SWAN_REF=""
LABYRINTH_REPO=""
LABYRINTH_REF=""
CATBIRD_ATPROTO_REPO=""
CATBIRD_ATPROTO_REF=""

set_unique() {
  local key="$1"
  local current="$2"
  local line_no="$3"
  if [[ -n "$current" ]]; then
    echo "error: ${PINS_FILE}:${line_no}: duplicate key '$key'" >&2
    exit 1
  fi
}

line_no=0
while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
  line_no=$((line_no + 1))
  line="${raw_line%$'\r'}"
  if [[ "$line" =~ ^[[:space:]]*$ || "$line" =~ ^[[:space:]]*# ]]; then
    continue
  fi
  if [[ "$line" != *=* ]]; then
    echo "error: ${PINS_FILE}:${line_no}: expected KEY=VALUE assignment" >&2
    exit 1
  fi
  key="${line%%=*}"
  value="${line#*=}"
  case "$key" in
    PETREL_REPO)
      set_unique "$key" "$PETREL_REPO" "$line_no"
      PETREL_REPO="$value"
      ;;
    PETREL_REF)
      set_unique "$key" "$PETREL_REF" "$line_no"
      PETREL_REF="$value"
      ;;
    SWAN_REPO)
      set_unique "$key" "$SWAN_REPO" "$line_no"
      SWAN_REPO="$value"
      ;;
    SWAN_REF)
      set_unique "$key" "$SWAN_REF" "$line_no"
      SWAN_REF="$value"
      ;;
    LABYRINTH_REPO)
      set_unique "$key" "$LABYRINTH_REPO" "$line_no"
      LABYRINTH_REPO="$value"
      ;;
    LABYRINTH_REF)
      set_unique "$key" "$LABYRINTH_REF" "$line_no"
      LABYRINTH_REF="$value"
      ;;
    CATBIRD_ATPROTO_REPO)
      set_unique "$key" "$CATBIRD_ATPROTO_REPO" "$line_no"
      CATBIRD_ATPROTO_REPO="$value"
      ;;
    CATBIRD_ATPROTO_REF)
      set_unique "$key" "$CATBIRD_ATPROTO_REF" "$line_no"
      CATBIRD_ATPROTO_REF="$value"
      ;;
    *)
      echo "error: ${PINS_FILE}:${line_no}: unexpected key '$key'" >&2
      exit 1
      ;;
  esac
done < "$PINS_FILE"

verify_remote_commit() {
  local name="$1"
  local repo="$2"
  local ref="$3"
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

validate_pin() {
  local name="$1"
  local repo_var="$2"
  local ref_var="$3"
  local repo="$4"
  local ref="$5"

  if [[ -z "$repo" ]]; then
    echo "error: ${repo_var} is missing or empty in ${PINS_FILE}" >&2
    exit 1
  fi
  if [[ ! "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    echo "error: ${repo_var} must be in 'owner/repo' format (got: '${repo}')" >&2
    exit 1
  fi
  if [[ -z "$ref" ]]; then
    echo "error: ${ref_var} is missing or empty in ${PINS_FILE}" >&2
    exit 1
  fi
  if [[ ! "$ref" =~ ^[0-9a-f]{40}$ ]]; then
    echo "error: ${ref_var} must be an exact 40-character lowercase hexadecimal commit SHA; symbolic refs and short SHAs are rejected (got: '${ref}')" >&2
    exit 1
  fi

  if (( VERIFY_REMOTE )); then
    verify_remote_commit "$name" "$repo" "$ref"
  fi
}

echo "==> Validating sibling repository pins in $PINS_FILE"
validate_pin "Petrel" "PETREL_REPO" "PETREL_REF" "$PETREL_REPO" "$PETREL_REF"
validate_pin "Swan" "SWAN_REPO" "SWAN_REF" "$SWAN_REPO" "$SWAN_REF"
validate_pin "labyrinth" "LABYRINTH_REPO" "LABYRINTH_REF" "$LABYRINTH_REPO" "$LABYRINTH_REF"
validate_pin "catbird-atproto" "CATBIRD_ATPROTO_REPO" "CATBIRD_ATPROTO_REF" "$CATBIRD_ATPROTO_REPO" "$CATBIRD_ATPROTO_REF"

if [[ -n "$GITHUB_OUTPUT_FILE" ]]; then
  {
    echo "petrel_repo=${PETREL_REPO}"
    echo "petrel_ref=${PETREL_REF}"
    echo "swan_repo=${SWAN_REPO}"
    echo "swan_ref=${SWAN_REF}"
    echo "labyrinth_repo=${LABYRINTH_REPO}"
    echo "labyrinth_ref=${LABYRINTH_REF}"
    echo "catbird_atproto_repo=${CATBIRD_ATPROTO_REPO}"
    echo "catbird_atproto_ref=${CATBIRD_ATPROTO_REF}"
  } >> "$GITHUB_OUTPUT_FILE"
fi

echo "PASS: All four sibling pins are exact 40-character commit SHAs."
