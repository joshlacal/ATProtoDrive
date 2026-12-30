#!/usr/bin/env bash
# Dual-track release CLI for ATProtoDrive.
# Runs identically on a maintainer's macOS workstation and on GitHub Actions runners:
#   1. Validates single-source version metadata (Version.xcconfig) and build-number increment.
#   2. Archives and exports ATProtoDrive.app using ExportOptions.plist and PR #49 Release signing.
#   3. Verifies XCTest gating, deep codesign signatures, Hardened Runtime, and secure timestamps.
#   4. Notarizes, staples, and Gatekeeper-assesses ATProtoDrive.app and packages a notarized/stapled
#      .dmg (default) or .zip distribution archive.
#   5. Builds, tests, and packages four-architecture RecoveryKit.zip via script/build_recovery_kit.sh.
#   6. Generates and verifies outer SHA256SUMS and RELEASE_NOTES.md with source commit SHAs.
#   7. Publishes the GitHub Release via `gh release create` unless --dry-run or --skip-publish is set.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT="$ROOT_DIR/ATProtoDrive.xcodeproj"
SCHEME="ATProtoDrive"
EXPORT_OPTIONS="$ROOT_DIR/ExportOptions.plist"
VERSION_XCCONFIG="$ROOT_DIR/Version.xcconfig"

DRY_RUN=0
SKIP_APP=0
SKIP_RECOVERY=0
SKIP_PUBLISH=0
FORMAT="dmg"
OUTPUT_DIR=""
TAG=""
READERS_DIR=""
SIGN_IDENTITY="${ATD_SIGN_IDENTITY:-Developer ID Application}"
NOTARY_PROFILE="${ATD_NOTARY_PROFILE:-}"
PRERELEASE=0
DRAFT=0

usage() {
  cat <<'EOF' >&2
usage: release.sh [options]

Options:
  --dry-run                 Run full build, notarization, stapling, packaging, recovery kit,
                            and checksum verification without creating a git tag or GitHub Release.
                            Allows a dirty working tree on local runs.
  --skip-app                Skip macOS app archive, notarization, and DMG/zip packaging.
  --skip-recovery           Skip RecoveryKit.zip build and verification.
  --skip-publish            Generate all artifacts, SHA256SUMS, and RELEASE_NOTES.md without
                            calling `gh release create`.
  --readers-dir <dir>       Prebuilt recovery reader binaries directory (e.g. Linux-arm64/,
                            Linux-x86_64/, and/or macOS/) passed to script/build_recovery_kit.sh.
  --format <dmg|zip>        App distribution archive format (default: dmg).
  --output-dir <dir>        Output directory for release artifacts
                            (default: .build/release/v<MARKETING_VERSION>).
  --tag <tag>               Release tag (default: v<MARKETING_VERSION>).
  --notary-profile <name>   xcrun notarytool Keychain profile (or env ATD_NOTARY_PROFILE, or CI
                            env vars NOTARY_KEY_PATH, NOTARY_KEY_ID, NOTARY_ISSUER_ID).
  --sign-identity <id>      Developer ID Application identity for DMG and atd-recover signing
                            (default: ATD_SIGN_IDENTITY or "Developer ID Application").
  --prerelease              Mark the GitHub Release as a prerelease.
  --draft                   Create the GitHub Release as a draft.
  -h, --help                Show this help message.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --skip-app)
      SKIP_APP=1
      shift
      ;;
    --skip-recovery)
      SKIP_RECOVERY=1
      shift
      ;;
    --skip-publish)
      SKIP_PUBLISH=1
      shift
      ;;
    --readers-dir)
      READERS_DIR="${2:-}"
      shift 2
      ;;
    --format)
      FORMAT="${2:-}"
      shift 2
      ;;
    --output-dir)
      OUTPUT_DIR="${2:-}"
      shift 2
      ;;
    --tag)
      TAG="${2:-}"
      shift 2
      ;;
    --notary-profile)
      NOTARY_PROFILE="${2:-}"
      shift 2
      ;;
    --sign-identity)
      SIGN_IDENTITY="${2:-}"
      shift 2
      ;;
    --prerelease)
      PRERELEASE=1
      shift
      ;;
    --draft)
      DRAFT=1
      shift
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

case "$FORMAT" in
  dmg|zip) ;;
  *)
    echo "error: --format must be 'dmg' or 'zip' (got: $FORMAT)" >&2
    exit 2
    ;;
esac

read_xcconfig_key() {
  local content="$1"
  local key="$2"
  printf '%s\n' "$content" | awk -F= -v k="$key" '
    /^[[:space:]]*\/\// { next }
    /^[[:space:]]*$/ { next }
    {
      lhs = $1
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", lhs)
      if (lhs == k) {
        rhs = substr($0, index($0, "=") + 1)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", rhs)
        val = rhs
      }
    }
    END { print val }
  '
}

if [[ ! -f "$VERSION_XCCONFIG" ]]; then
  echo "error: missing version config file: $VERSION_XCCONFIG" >&2
  exit 1
fi

VERSION_CONTENT="$(<"$VERSION_XCCONFIG")"
MARKETING_VERSION="$(read_xcconfig_key "$VERSION_CONTENT" "MARKETING_VERSION")"
CURRENT_PROJECT_VERSION="$(read_xcconfig_key "$VERSION_CONTENT" "CURRENT_PROJECT_VERSION")"

if [[ -z "$MARKETING_VERSION" ]]; then
  echo "error: MARKETING_VERSION is empty in $VERSION_XCCONFIG" >&2
  exit 1
fi
if [[ ! "$CURRENT_PROJECT_VERSION" =~ ^[0-9]+$ || "$CURRENT_PROJECT_VERSION" -lt 1 ]]; then
  echo "error: CURRENT_PROJECT_VERSION must be a positive integer (got: '$CURRENT_PROJECT_VERSION')" >&2
  exit 1
fi

if [[ -z "$TAG" ]]; then
  TAG="v${MARKETING_VERSION}"
fi
if [[ -z "$OUTPUT_DIR" ]]; then
  OUTPUT_DIR="$ROOT_DIR/.build/release/${TAG}"
fi

# Verify tag aligns with MARKETING_VERSION (allows prerelease suffix like v1.0-rc.1)
if [[ "$TAG" != "v${MARKETING_VERSION}" && "$TAG" != "v${MARKETING_VERSION}-"* ]]; then
  echo "error: tag '$TAG' does not match MARKETING_VERSION '$MARKETING_VERSION' in Version.xcconfig" >&2
  exit 1
fi
if [[ "$TAG" == *-* ]]; then
  PRERELEASE=1
fi

echo "==> ATProtoDrive release pipeline"
echo "    Tag:                     $TAG"
echo "    MARKETING_VERSION:       $MARKETING_VERSION"
echo "    CURRENT_PROJECT_VERSION: $CURRENT_PROJECT_VERSION"
echo "    Format:                  $FORMAT"
echo "    Dry run:                 $DRY_RUN"
echo "    Output directory:        $OUTPUT_DIR"

# --- Pre-flight guardrail 1: clean working tree on non-dry-run releases ---
if (( ! DRY_RUN )); then
  if [[ -n "$(git -C "$ROOT_DIR" status --porcelain)" ]]; then
    echo "error: git working tree is dirty. Commit or stash changes, or pass --dry-run." >&2
    git -C "$ROOT_DIR" status --short >&2
    exit 1
  fi
fi

# --- Pre-flight guardrail 2: CURRENT_PROJECT_VERSION must be incremented vs previous v* tag ---
check_build_number_incremented() {
  local prev_tag
  prev_tag="$(git -C "$ROOT_DIR" tag --list 'v*' --sort=-version:refname | grep -Fxv "$TAG" | head -n 1 || true)"
  if [[ -z "$prev_tag" ]]; then
    echo "==> No previous v* tag found; accepting CURRENT_PROJECT_VERSION=$CURRENT_PROJECT_VERSION for initial release."
    return 0
  fi

  local prev_build=""
  local prev_xcconfig=""
  if prev_xcconfig="$(git -C "$ROOT_DIR" show "${prev_tag}:Version.xcconfig" 2>/dev/null)"; then
    prev_build="$(read_xcconfig_key "$prev_xcconfig" "CURRENT_PROJECT_VERSION")"
  else
    prev_build="$(git -C "$ROOT_DIR" show "${prev_tag}:ATProtoDrive.xcodeproj/project.pbxproj" 2>/dev/null \
      | awk -F'[=;]' '/CURRENT_PROJECT_VERSION/ { gsub(/[^0-9]/, "", $2); if ($2 + 0 > max) max = $2 + 0 } END { if (max > 0) print max }' || true)"
  fi

  if [[ -n "$prev_build" && "$prev_build" =~ ^[0-9]+$ ]]; then
    if (( CURRENT_PROJECT_VERSION <= prev_build )); then
      echo "error: CURRENT_PROJECT_VERSION ($CURRENT_PROJECT_VERSION) must be greater than previous tag $prev_tag ($prev_build)." >&2
      echo "       Increment CURRENT_PROJECT_VERSION in Version.xcconfig before releasing." >&2
      exit 1
    fi
    echo "==> Verified CURRENT_PROJECT_VERSION incremented: $prev_build ($prev_tag) -> $CURRENT_PROJECT_VERSION ($TAG)"
  fi
}

check_build_number_incremented

# --- Pre-flight guardrail 3: sibling pins must be exact 40-character commit SHAs ---
SIBLING_PINS_FILE="${ATD_SIBLING_PINS_FILE:-$ROOT_DIR/.github/sibling-pins.json}"
"$ROOT_DIR/script/verify_sibling_pins.sh" --pins-file "$SIBLING_PINS_FILE"

# --- Helpers ---
notary_args() {
  if [[ -n "$NOTARY_PROFILE" ]]; then
    printf '%s\n' "--keychain-profile" "$NOTARY_PROFILE"
  elif [[ -n "${NOTARY_KEY_PATH:-}" && -n "${NOTARY_KEY_ID:-}" && -n "${NOTARY_ISSUER_ID:-}" ]]; then
    printf '%s\n' "--key" "$NOTARY_KEY_PATH" "--key-id" "$NOTARY_KEY_ID" "--issuer" "$NOTARY_ISSUER_ID"
  else
    return 1
  fi
}

require_notary_credentials() {
  if ! notary_args >/dev/null 2>&1; then
    echo "error: notarization credentials not configured." >&2
    echo "       Pass --notary-profile <profile> (or set ATD_NOTARY_PROFILE), or set NOTARY_KEY_PATH, NOTARY_KEY_ID, and NOTARY_ISSUER_ID." >&2
    exit 1
  fi
}

submit_notary() {
  local artifact="$1"
  local -a auth_args=()
  local line
  while IFS= read -r line; do
    auth_args+=("$line")
  done < <(notary_args)

  echo "==> Submitting $(basename "$artifact") to Apple Notary Service"
  xcrun notarytool submit "$artifact" "${auth_args[@]}" --wait
}

run_xcodebuild() {
  local -a runner=(xcodebuild)
  if [[ -n "${CTL_AGENT:-}" && -x "$HOME/.cargo/bin/ctl" ]]; then
    runner=("$HOME/.cargo/bin/ctl" run --slot xcode -- xcodebuild)
  fi
  if [[ -n "${CTL_AGENT:-}" ]]; then
    "${runner[@]}" "$@" "CTL_AGENT=$CTL_AGENT"
  else
    "${runner[@]}" "$@"
  fi
}

verify_xcode_version_alignment() {
  echo "==> Verifying single-source version alignment across all Xcode targets"
  local target settings mv cv
  for target in ATProtoDrive ATProtoDriveFileProvider ATProtoDriveSyncAgent ATProtoDriveTests; do
    settings="$(xcodebuild -project "$PROJECT" -target "$target" -configuration Release -showBuildSettings 2>/dev/null)"
    mv="$(printf '%s\n' "$settings" | awk -F' = ' '/^[[:space:]]*MARKETING_VERSION = / { print $2; exit }')"
    cv="$(printf '%s\n' "$settings" | awk -F' = ' '/^[[:space:]]*CURRENT_PROJECT_VERSION = / { print $2; exit }')"
    if [[ "$mv" != "$MARKETING_VERSION" || "$cv" != "$CURRENT_PROJECT_VERSION" ]]; then
      echo "error: target $target resolved MARKETING_VERSION='$mv' CURRENT_PROJECT_VERSION='$cv', expected '$MARKETING_VERSION' / '$CURRENT_PROJECT_VERSION'" >&2
      exit 1
    fi
    echo "    $target: MARKETING_VERSION=$mv, CURRENT_PROJECT_VERSION=$cv"
  done
}

verify_bundle_signature() {
  local bundle_path="$1"
  local label="$2"
  echo "==> Verifying signature for $label ($bundle_path)"
  codesign --verify --deep --strict --verbose=2 "$bundle_path"

  local details
  details="$(codesign -dvv "$bundle_path" 2>&1)"
  echo "$details"
  if ! printf '%s\n' "$details" | grep -q "Developer ID Application"; then
    echo "error: $label is not signed with Developer ID Application" >&2
    exit 1
  fi
  if ! printf '%s\n' "$details" | grep -q "runtime"; then
    echo "error: Hardened Runtime is not enabled on $label" >&2
    exit 1
  fi
  if ! printf '%s\n' "$details" | grep -q "Timestamp="; then
    echo "error: secure timestamp is missing on $label" >&2
    exit 1
  fi
}

write_and_verify_sha256sums() {
  local dir="$1"
  shift
  local -a files=("$@")
  (
    cd "$dir"
    if command -v shasum >/dev/null 2>&1; then
      shasum -a 256 "${files[@]}" > SHA256SUMS
      shasum -a 256 -c SHA256SUMS
    elif command -v sha256sum >/dev/null 2>&1; then
      sha256sum "${files[@]}" > SHA256SUMS
      sha256sum -c SHA256SUMS
    else
      echo "error: neither shasum nor sha256sum is available" >&2
      exit 1
    fi
  )
}

git_sha_or_missing() {
  local dir="$1"
  if [[ -d "$dir/.git" || -f "$dir/.git" ]]; then
    local sha dirty=""
    sha="$(git -C "$dir" rev-parse HEAD 2>/dev/null || echo "unknown")"
    if [[ -n "$(git -C "$dir" status --porcelain 2>/dev/null || true)" ]]; then
      dirty=" (dirty)"
    fi
    printf '%s%s' "$sha" "$dirty"
  else
    printf 'not present'
  fi
}

mkdir -p "$OUTPUT_DIR"
WORK_DIR="$ROOT_DIR/.build/release-work-${TAG}"
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR"

ASSETS=()

# --- Step 1: Build, verify, notarize, staple, and package ATProtoDrive.app ---
if (( ! SKIP_APP )); then
  require_notary_credentials
  if [[ ! -f "$EXPORT_OPTIONS" ]]; then
    echo "error: ExportOptions.plist not found at $EXPORT_OPTIONS" >&2
    exit 1
  fi

  verify_xcode_version_alignment

  ARCHIVE_PATH="$WORK_DIR/ATProtoDrive.xcarchive"
  EXPORT_DIR="$WORK_DIR/export"
  EXPORTED_APP="$EXPORT_DIR/ATProtoDrive.app"

  echo "==> Archiving Release build to $ARCHIVE_PATH"
  run_xcodebuild archive \
    -project "$PROJECT" \
    -scheme "$SCHEME" \
    -configuration Release \
    -destination 'generic/platform=macOS' \
    -archivePath "$ARCHIVE_PATH"

  echo "==> Exporting Developer ID signed app bundle using ExportOptions.plist"
  run_xcodebuild -exportArchive \
    -archivePath "$ARCHIVE_PATH" \
    -exportOptionsPlist "$EXPORT_OPTIONS" \
    -exportPath "$EXPORT_DIR"

  if [[ ! -d "$EXPORTED_APP" ]]; then
    echo "error: exported app bundle not found at $EXPORTED_APP" >&2
    exit 1
  fi

  echo "==> Verifying Release binaries contain no XCTest environment checks"
  "$ROOT_DIR/script/verify_release_no_xctest.sh" --app "$EXPORTED_APP"

  verify_bundle_signature "$EXPORTED_APP" "ATProtoDrive.app"
  verify_bundle_signature "$EXPORTED_APP/Contents/PlugIns/ATProtoDriveFileProvider.appex" "ATProtoDriveFileProvider.appex"
  verify_bundle_signature "$EXPORTED_APP/Contents/Helpers/ATProtoDriveSyncAgent.app" "ATProtoDriveSyncAgent.app"

  APP_NOTARY_ZIP="$WORK_DIR/ATProtoDrive-notary.zip"
  echo "==> Creating temporary zip for app notarization"
  ditto -c -k --keepParent "$EXPORTED_APP" "$APP_NOTARY_ZIP"
  submit_notary "$APP_NOTARY_ZIP"
  rm -f "$APP_NOTARY_ZIP"

  echo "==> Stapling and validating notarization ticket on ATProtoDrive.app"
  xcrun stapler staple "$EXPORTED_APP"
  xcrun stapler validate "$EXPORTED_APP"

  echo "==> Assessing Gatekeeper acceptance on ATProtoDrive.app"
  spctl --assess --type execute --verbose=4 "$EXPORTED_APP"

  if [[ "$FORMAT" == "dmg" ]]; then
    DMG_NAME="ATProtoDrive-${MARKETING_VERSION}.dmg"
    DMG_PATH="$OUTPUT_DIR/$DMG_NAME"
    DMG_STAGE="$WORK_DIR/dmg-stage"
    rm -rf "$DMG_STAGE" "$DMG_PATH"
    mkdir -p "$DMG_STAGE"
    ditto "$EXPORTED_APP" "$DMG_STAGE/ATProtoDrive.app"
    ln -s /Applications "$DMG_STAGE/Applications"

    echo "==> Packaging compressed DMG: $DMG_PATH"
    hdiutil create \
      -volname "ATProtoDrive ${MARKETING_VERSION}" \
      -srcfolder "$DMG_STAGE" \
      -ov \
      -format UDZO \
      "$DMG_PATH"

    echo "==> Signing DMG with '$SIGN_IDENTITY'"
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
    codesign --verify --strict --verbose=2 "$DMG_PATH"

    submit_notary "$DMG_PATH"

    echo "==> Stapling and validating notarization ticket on $DMG_NAME"
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler validate "$DMG_PATH"

    echo "==> Assessing Gatekeeper acceptance on $DMG_NAME"
    spctl --assess --type open --context context:primary-signature --verbose=4 "$DMG_PATH"

    ASSETS+=("$DMG_NAME")
  else
    ZIP_NAME="ATProtoDrive-${MARKETING_VERSION}.zip"
    ZIP_PATH="$OUTPUT_DIR/$ZIP_NAME"
    rm -f "$ZIP_PATH"
    echo "==> Packaging notarized and stapled app archive: $ZIP_PATH"
    ditto -c -k --keepParent "$EXPORTED_APP" "$ZIP_PATH"
    ASSETS+=("$ZIP_NAME")
  fi
fi

# --- Step 2: Build, sign, notarize, package, and test RecoveryKit.zip ---
if (( ! SKIP_RECOVERY )); then
  RECOVERY_ZIP_NAME="RecoveryKit.zip"
  RECOVERY_ZIP_PATH="$OUTPUT_DIR/$RECOVERY_ZIP_NAME"

  RECOVERY_ARGS=(
    --output "$RECOVERY_ZIP_PATH"
    --work-dir "$WORK_DIR/recovery-kit"
    --sign-identity "$SIGN_IDENTITY"
  )
  if [[ -n "$READERS_DIR" ]]; then
    RECOVERY_ARGS+=(--readers-dir "$READERS_DIR")
  fi
  if [[ -n "$NOTARY_PROFILE" ]]; then
    RECOVERY_ARGS+=(--notary-profile "$NOTARY_PROFILE")
  fi

  echo "==> Building and verifying RecoveryKit.zip"
  "$ROOT_DIR/script/build_recovery_kit.sh" "${RECOVERY_ARGS[@]}"
  ASSETS+=("$RECOVERY_ZIP_NAME")
fi

# --- Step 3: Generate and verify outer SHA256SUMS ---
if [[ "${#ASSETS[@]}" -gt 0 ]]; then
  echo "==> Generating and verifying outer SHA256SUMS"
  write_and_verify_sha256sums "$OUTPUT_DIR" "${ASSETS[@]}"
fi

# --- Step 4: Generate RELEASE_NOTES.md with source commit SHAs ---
NOTES_FILE="$OUTPUT_DIR/RELEASE_NOTES.md"
ATPROTODRIVE_SHA="$(git_sha_or_missing "$ROOT_DIR")"
PETREL_SHA="$(git_sha_or_missing "$ROOT_DIR/../Petrel")"
SWAN_SHA="$(git_sha_or_missing "$ROOT_DIR/../Swan")"
LABYRINTH_SHA="$(git_sha_or_missing "$ROOT_DIR/../labyrinth")"
CATBIRD_ATPROTO_SHA="$(git_sha_or_missing "$ROOT_DIR/../catbird-atproto")"

cat > "$NOTES_FILE" <<EOF
# ATProtoDrive ${TAG}

- **Version:** ${MARKETING_VERSION} (build ${CURRENT_PROJECT_VERSION})
- **System Requirements:** macOS 15.0+ (Sequoia)

## Verification

Verify all downloaded release assets against \`SHA256SUMS\`:

\`\`\`sh
shasum -a 256 -c SHA256SUMS
\`\`\`

\`ATProtoDrive.app\` (including embedded \`ATProtoDriveFileProvider.appex\` and \`ATProtoDriveSyncAgent.app\`) is signed with \`Developer ID Application\`, Hardened Runtime enabled, notarized by Apple, and stapled.

\`RecoveryKit.zip\` contains universal macOS and static Linux (\`arm64\` and \`x86_64\`) \`atd-recover\` binaries, the offline recovery guide, \`Practice.atdlock\`, licenses, and an internal \`SHA256SUMS\` manifest.

## Source Revisions

| Repository | Commit SHA |
| --- | --- |
| \`ATProtoDrive\` | \`${ATPROTODRIVE_SHA}\` |
| \`Petrel\` | \`${PETREL_SHA}\` |
| \`Swan\` | \`${SWAN_SHA}\` |
| \`labyrinth\` | \`${LABYRINTH_SHA}\` |
| \`catbird-atproto\` | \`${CATBIRD_ATPROTO_SHA}\` |
EOF

echo "==> Wrote release notes to $NOTES_FILE"

# --- Step 5: Publish GitHub Release ---
if (( DRY_RUN || SKIP_PUBLISH )); then
  if (( DRY_RUN )); then
    echo "PASS: Dry run complete. Artifacts staged in $OUTPUT_DIR (no git tag or GitHub Release created)."
  else
    echo "PASS: Build and packaging complete (--skip-publish). Artifacts staged in $OUTPUT_DIR."
  fi
  exit 0
fi

if [[ "${#ASSETS[@]}" -eq 0 ]]; then
  echo "error: no release assets produced to publish (both --skip-app and --skip-recovery were set)" >&2
  exit 1
fi

if ! command -v gh >/dev/null 2>&1; then
  echo "error: GitHub CLI (gh) is required to publish releases" >&2
  exit 1
fi

UPLOAD_FILES=()
for asset in "${ASSETS[@]}"; do
  UPLOAD_FILES+=("$OUTPUT_DIR/$asset")
done
UPLOAD_FILES+=("$OUTPUT_DIR/SHA256SUMS")

GH_ARGS=(
  release create "$TAG"
  "${UPLOAD_FILES[@]}"
  --title "ATProtoDrive ${TAG}"
  --notes-file "$NOTES_FILE"
)
if (( PRERELEASE )); then
  GH_ARGS+=(--prerelease)
fi
if (( DRAFT )); then
  GH_ARGS+=(--draft)
fi

echo "==> Publishing GitHub Release $TAG"
gh "${GH_ARGS[@]}"
echo "PASS: Published GitHub Release $TAG"
