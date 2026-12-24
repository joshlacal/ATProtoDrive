#!/bin/bash
# Xcode chooses the Swift architectures. Build and link exactly the same Rust slices.
set -euo pipefail
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
cd "$SRCROOT/DriveLabyrinth"
profile=debug
cargo_args=(build --locked)
if [[ "$CONFIGURATION" == Release ]]; then
    profile=release
    cargo_args+=(--release)
fi
runner=(cargo)
if [[ -n "${CTL_AGENT:-}" && -x "$HOME/.cargo/bin/ctl" ]]; then
    runner=("$HOME/.cargo/bin/ctl" run --slot cargo -- cargo)
fi
export CARGO_TARGET_DIR="$SRCROOT/DriveLabyrinth/target"
libraries=()
for arch in $ARCHS; do
    case "$arch" in
        arm64) target=aarch64-apple-darwin ;;
        x86_64) target=x86_64-apple-darwin ;;
        *) echo "error: Unsupported macOS architecture $arch" >&2; exit 1 ;;
    esac
    "${runner[@]}" "${cargo_args[@]}" --target "$target"
    libraries+=("$CARGO_TARGET_DIR/$target/$profile/libdrive_labyrinth.a")
done
mkdir -p "$BUILT_PRODUCTS_DIR"
xcrun lipo -create "${libraries[@]}" -output "$BUILT_PRODUCTS_DIR/libdrive_labyrinth.a"
