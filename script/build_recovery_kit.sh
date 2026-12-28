#!/usr/bin/env bash
# Build, sign, notarize, package, and verify the four-architecture ATProtoDrive RecoveryKit.zip.
# Invocable standalone, from script/release.sh, or in single-target mode from Linux CI runners.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DRIVE_LABYRINTH_DIR="$ROOT_DIR/DriveLabyrinth"
PRACTICE_FIXTURE="$ROOT_DIR/ATProtoDrive/Support/Recovery/Practice.atdlock"

OUTPUT_ZIP="$ROOT_DIR/.build/release/RecoveryKit.zip"
WORK_DIR="$ROOT_DIR/.build/recovery-kit"
READERS_DIR=""
LINUX_ARM64_BIN=""
LINUX_X86_64_BIN=""
MACOS_UNIVERSAL_BIN=""
SINGLE_TARGET=""
OUTPUT_BINARY=""

SIGN_IDENTITY="${ATD_SIGN_IDENTITY:-Developer ID Application}"
NOTARY_PROFILE="${ATD_NOTARY_PROFILE:-}"
SKIP_SIGN=0
SKIP_NOTARIZE=0
SKIP_TEST=0

usage() {
  cat <<'EOF' >&2
usage: build_recovery_kit.sh [options]

Assemble mode (default):
  Builds missing atd-recover targets (aarch64-apple-darwin, x86_64-apple-darwin,
  aarch64-unknown-linux-musl, x86_64-unknown-linux-musl), creates/signs/notarizes
  the universal macOS binary, packages RecoveryKit.zip via script/package_recovery.py,
  verifies internal SHA256SUMS, and runs script/test_recovery.py against Practice.atdlock.

Single-target mode (--target <triple> --output-binary <path>):
  Builds a single Rust target binary and runs script/test_recovery.py when the target
  matches the current host platform (used by Linux CI runners).

Options:
  --output <path>           Output RecoveryKit.zip path (default: .build/release/RecoveryKit.zip)
  --work-dir <dir>          Staging directory (default: .build/recovery-kit)
  --readers-dir <dir>       Directory with prebuilt readers (macOS/, Linux-arm64/, Linux-x86_64/)
  --linux-arm64 <path>      Prebuilt aarch64-unknown-linux-musl atd-recover binary
  --linux-x86_64 <path>     Prebuilt x86_64-unknown-linux-musl atd-recover binary
  --macos-universal <path>  Prebuilt signed/notarized universal macOS atd-recover binary
  --target <triple>         Single-target build mode (e.g. x86_64-unknown-linux-musl)
  --output-binary <path>    Destination binary path for --target mode
  --sign-identity <id>      Developer ID signing identity (default: ATD_SIGN_IDENTITY or "Developer ID Application")
  --notary-profile <name>   xcrun notarytool Keychain profile (or set NOTARY_KEY_PATH/NOTARY_KEY_ID/NOTARY_ISSUER_ID)
  --skip-sign               Skip codesign on universal macOS binary (local dev only)
  --skip-notarize           Skip notarytool submission on universal macOS binary (local dev only)
  --skip-test               Skip script/test_recovery.py verification
  -h, --help                Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --output)
      OUTPUT_ZIP="${2:-}"
      shift 2
      ;;
    --work-dir)
      WORK_DIR="${2:-}"
      shift 2
      ;;
    --readers-dir)
      READERS_DIR="${2:-}"
      shift 2
      ;;
    --linux-arm64)
      LINUX_ARM64_BIN="${2:-}"
      shift 2
      ;;
    --linux-x86_64)
      LINUX_X86_64_BIN="${2:-}"
      shift 2
      ;;
    --macos-universal)
      MACOS_UNIVERSAL_BIN="${2:-}"
      shift 2
      ;;
    --target)
      SINGLE_TARGET="${2:-}"
      shift 2
      ;;
    --output-binary)
      OUTPUT_BINARY="${2:-}"
      shift 2
      ;;
    --sign-identity)
      SIGN_IDENTITY="${2:-}"
      shift 2
      ;;
    --notary-profile)
      NOTARY_PROFILE="${2:-}"
      shift 2
      ;;
    --skip-sign)
      SKIP_SIGN=1
      shift
      ;;
    --skip-notarize)
      SKIP_NOTARIZE=1
      shift
      ;;
    --skip-test)
      SKIP_TEST=1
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

run_cargo() {
  local -a runner=(cargo)
  if [[ -n "${CTL_AGENT:-}" && -x "$HOME/.cargo/bin/ctl" ]]; then
    runner=("$HOME/.cargo/bin/ctl" run --slot cargo -- cargo)
  fi
  (
    cd "$DRIVE_LABYRINTH_DIR"
    export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$DRIVE_LABYRINTH_DIR/target}"
    "${runner[@]}" "$@"
  )
}

build_target() {
  local target="$1"
  local dest="$2"
  local target_dir="${CARGO_TARGET_DIR:-$DRIVE_LABYRINTH_DIR/target}"

  echo "==> Building atd-recover for $target"
  if ! run_cargo build --locked --release --features recovery-cli --bin atd-recover --target "$target"; then
    echo "error: failed to build atd-recover for $target." >&2
    case "$target" in
      *-unknown-linux-musl)
        echo "hint: install target with 'rustup target add $target' and configure a musl cross-linker, or pass prebuilt Linux readers via --readers-dir." >&2
        ;;
      *-apple-darwin)
        echo "hint: install target with 'rustup target add $target'." >&2
        ;;
    esac
    exit 1
  fi

  local built_bin="$target_dir/$target/release/atd-recover"
  if [[ ! -f "$built_bin" ]]; then
    echo "error: expected built binary not found: $built_bin" >&2
    exit 1
  fi

  mkdir -p "$(dirname "$dest")"
  cp "$built_bin" "$dest"
  chmod 0755 "$dest"
}

verify_sha256_file() {
  local dir="$1"
  local sums_file="$2"
  (
    cd "$dir"
    if command -v shasum >/dev/null 2>&1; then
      shasum -a 256 -c "$sums_file"
    elif command -v sha256sum >/dev/null 2>&1; then
      sha256sum -c "$sums_file"
    else
      echo "error: neither shasum nor sha256sum is available" >&2
      exit 1
    fi
  )
}

notary_args() {
  if [[ -n "$NOTARY_PROFILE" ]]; then
    printf '%s\n' "--keychain-profile" "$NOTARY_PROFILE"
  elif [[ -n "${NOTARY_KEY_PATH:-}" && -n "${NOTARY_KEY_ID:-}" && -n "${NOTARY_ISSUER_ID:-}" ]]; then
    printf '%s\n' "--key" "$NOTARY_KEY_PATH" "--key-id" "$NOTARY_KEY_ID" "--issuer" "$NOTARY_ISSUER_ID"
  else
    return 1
  fi
}

notarize_macos_binary() {
  local binary="$1"
  local -a auth_args=()
  local line
  while IFS= read -r line; do
    auth_args+=("$line")
  done < <(notary_args || true)

  if [[ "${#auth_args[@]}" -eq 0 ]]; then
    echo "error: notarization credentials not configured." >&2
    echo "       Pass --notary-profile <profile> (or ATD_NOTARY_PROFILE), or set NOTARY_KEY_PATH, NOTARY_KEY_ID, and NOTARY_ISSUER_ID." >&2
    exit 1
  fi

  local notary_zip="$WORK_DIR/atd-recover-macos-notary.zip"
  rm -f "$notary_zip"
  ditto -c -k --keepParent "$binary" "$notary_zip"

  echo "==> Submitting universal macOS atd-recover for notarization"
  xcrun notarytool submit "$notary_zip" "${auth_args[@]}" --wait
  rm -f "$notary_zip"
}

sign_and_verify_macos_binary() {
  local binary="$1"
  echo "==> Signing universal macOS atd-recover with '$SIGN_IDENTITY' (Hardened Runtime + timestamp)"
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$binary"

  echo "==> Verifying codesign signature on universal macOS atd-recover"
  codesign --verify --strict --verbose=2 "$binary"

  local details
  details="$(codesign -dvv "$binary" 2>&1)"
  echo "$details"
  if ! printf '%s\n' "$details" | grep -q "runtime"; then
    echo "error: Hardened Runtime flag missing on $binary" >&2
    exit 1
  fi
  if ! printf '%s\n' "$details" | grep -q "Timestamp="; then
    echo "error: secure timestamp missing on $binary" >&2
    exit 1
  fi
}

host_matches_target() {
  local target="$1"
  local os arch
  os="$(uname -s)"
  arch="$(uname -m)"
  case "$os:$arch:$target" in
    Darwin:*:*-apple-darwin) return 0 ;;
    Linux:x86_64:x86_64-unknown-linux-*) return 0 ;;
    Linux:aarch64:aarch64-unknown-linux-*|Linux:arm64:aarch64-unknown-linux-*) return 0 ;;
    *) return 1 ;;
  esac
}

# --- Single-target mode (used by native Linux CI runners) ---
if [[ -n "$SINGLE_TARGET" ]]; then
  if [[ -z "$OUTPUT_BINARY" ]]; then
    echo "error: --target requires --output-binary <path>" >&2
    exit 2
  fi
  build_target "$SINGLE_TARGET" "$OUTPUT_BINARY"
  if (( ! SKIP_TEST )) && host_matches_target "$SINGLE_TARGET"; then
    echo "==> Running script/test_recovery.py on $OUTPUT_BINARY against Practice.atdlock"
    python3 "$ROOT_DIR/script/test_recovery.py" "$OUTPUT_BINARY" "$PRACTICE_FIXTURE"
  fi
  echo "PASS: Built $SINGLE_TARGET binary at $OUTPUT_BINARY"
  exit 0
fi

# --- Full four-architecture kit assembly mode ---
if [[ -n "$READERS_DIR" ]]; then
  if [[ -z "$MACOS_UNIVERSAL_BIN" && -f "$READERS_DIR/macOS/atd-recover" ]]; then
    MACOS_UNIVERSAL_BIN="$READERS_DIR/macOS/atd-recover"
  fi
  if [[ -z "$LINUX_ARM64_BIN" && -f "$READERS_DIR/Linux-arm64/atd-recover" ]]; then
    LINUX_ARM64_BIN="$READERS_DIR/Linux-arm64/atd-recover"
  fi
  if [[ -z "$LINUX_X86_64_BIN" && -f "$READERS_DIR/Linux-x86_64/atd-recover" ]]; then
    LINUX_X86_64_BIN="$READERS_DIR/Linux-x86_64/atd-recover"
  fi
fi

rm -rf "$WORK_DIR"
STAGING_READERS="$WORK_DIR/readers"
mkdir -p "$STAGING_READERS/macOS" "$STAGING_READERS/Linux-arm64" "$STAGING_READERS/Linux-x86_64"

# 1. macOS universal binary
if [[ -n "$MACOS_UNIVERSAL_BIN" ]]; then
  echo "==> Using prebuilt universal macOS atd-recover: $MACOS_UNIVERSAL_BIN"
  cp "$MACOS_UNIVERSAL_BIN" "$STAGING_READERS/macOS/atd-recover"
  chmod 0755 "$STAGING_READERS/macOS/atd-recover"
else
  if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "error: building macOS universal atd-recover requires macOS (or pass --macos-universal / --readers-dir)" >&2
    exit 1
  fi
  build_target "aarch64-apple-darwin" "$WORK_DIR/slices/atd-recover-arm64"
  build_target "x86_64-apple-darwin" "$WORK_DIR/slices/atd-recover-x86_64"

  echo "==> Merging universal macOS atd-recover with xcrun lipo"
  xcrun lipo -create \
    "$WORK_DIR/slices/atd-recover-arm64" \
    "$WORK_DIR/slices/atd-recover-x86_64" \
    -output "$STAGING_READERS/macOS/atd-recover"
  chmod 0755 "$STAGING_READERS/macOS/atd-recover"

  if (( ! SKIP_SIGN )); then
    sign_and_verify_macos_binary "$STAGING_READERS/macOS/atd-recover"
  fi
  if (( ! SKIP_NOTARIZE )); then
    notarize_macos_binary "$STAGING_READERS/macOS/atd-recover"
  fi
fi

# 2. Linux arm64 musl binary
if [[ -n "$LINUX_ARM64_BIN" ]]; then
  echo "==> Using prebuilt Linux-arm64 atd-recover: $LINUX_ARM64_BIN"
  cp "$LINUX_ARM64_BIN" "$STAGING_READERS/Linux-arm64/atd-recover"
  chmod 0755 "$STAGING_READERS/Linux-arm64/atd-recover"
else
  build_target "aarch64-unknown-linux-musl" "$STAGING_READERS/Linux-arm64/atd-recover"
fi

# 3. Linux x86_64 musl binary
if [[ -n "$LINUX_X86_64_BIN" ]]; then
  echo "==> Using prebuilt Linux-x86_64 atd-recover: $LINUX_X86_64_BIN"
  cp "$LINUX_X86_64_BIN" "$STAGING_READERS/Linux-x86_64/atd-recover"
  chmod 0755 "$STAGING_READERS/Linux-x86_64/atd-recover"
else
  build_target "x86_64-unknown-linux-musl" "$STAGING_READERS/Linux-x86_64/atd-recover"
fi

# 4. Assemble RecoveryKit.zip deterministically via script/package_recovery.py
mkdir -p "$(dirname "$OUTPUT_ZIP")"
TMP_ZIP="$WORK_DIR/RecoveryKit.zip"
rm -f "$TMP_ZIP"
echo "==> Packaging RecoveryKit.zip via script/package_recovery.py"
python3 "$ROOT_DIR/script/package_recovery.py" "$STAGING_READERS" "$TMP_ZIP"
mv -f "$TMP_ZIP" "$OUTPUT_ZIP"

# 5. Unpack, verify internal SHA256SUMS, and test native binary against Practice.atdlock
CHECK_DIR="$WORK_DIR/checked-kit"
rm -rf "$CHECK_DIR"
mkdir -p "$CHECK_DIR"
if command -v ditto >/dev/null 2>&1; then
  ditto -x -k "$OUTPUT_ZIP" "$CHECK_DIR"
else
  python3 -m zipfile -e "$OUTPUT_ZIP" "$CHECK_DIR"
  chmod 0755 "$CHECK_DIR/RecoveryKit/macOS/atd-recover" \
    "$CHECK_DIR/RecoveryKit/Linux-arm64/atd-recover" \
    "$CHECK_DIR/RecoveryKit/Linux-x86_64/atd-recover"
fi

echo "==> Verifying internal RecoveryKit SHA256SUMS"
verify_sha256_file "$CHECK_DIR/RecoveryKit" "SHA256SUMS"

if (( ! SKIP_TEST )); then
  NATIVE_BIN=""
  case "$(uname -s):$(uname -m)" in
    Darwin:*)
      NATIVE_BIN="$CHECK_DIR/RecoveryKit/macOS/atd-recover"
      ;;
    Linux:x86_64)
      NATIVE_BIN="$CHECK_DIR/RecoveryKit/Linux-x86_64/atd-recover"
      ;;
    Linux:aarch64|Linux:arm64)
      NATIVE_BIN="$CHECK_DIR/RecoveryKit/Linux-arm64/atd-recover"
      ;;
  esac

  if [[ -n "$NATIVE_BIN" ]]; then
    echo "==> Testing $NATIVE_BIN against unpacked Practice.atdlock"
    python3 "$ROOT_DIR/script/test_recovery.py" \
      "$NATIVE_BIN" \
      "$CHECK_DIR/RecoveryKit/Practice.atdlock"
  else
    echo "warning: no native recovery binary for host $(uname -s)/$(uname -m); skipping runtime test" >&2
  fi
fi

echo "PASS: RecoveryKit assembled and verified at $OUTPUT_ZIP"
