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

staged_lib=""
staged_depfile=""
cleanup() {
    if [[ -n "$staged_lib" ]]; then
        rm -f "$staged_lib"
    fi
    if [[ -n "$staged_depfile" ]]; then
        rm -f "$staged_depfile"
    fi
}
trap cleanup EXIT

libraries=()
depfiles=()
for arch in $ARCHS; do
    case "$arch" in
        arm64) target=aarch64-apple-darwin ;;
        x86_64) target=x86_64-apple-darwin ;;
        *) echo "error: Unsupported macOS architecture $arch" >&2; exit 1 ;;
    esac
    "${runner[@]}" "${cargo_args[@]}" --target "$target"
    libraries+=("$CARGO_TARGET_DIR/$target/$profile/libdrive_labyrinth.a")
    depfile="$CARGO_TARGET_DIR/$target/$profile/libdrive_labyrinth.d"
    if [[ -f "$depfile" ]]; then
        depfiles+=("$depfile")
    fi
done

mkdir -p "$BUILT_PRODUCTS_DIR"
output_lib="$BUILT_PRODUCTS_DIR/libdrive_labyrinth.a"
staged_lib="$(mktemp "$BUILT_PRODUCTS_DIR/libdrive_labyrinth.a.tmp.XXXXXX")"
xcrun lipo -create "${libraries[@]}" -output "$staged_lib"
if [[ -f "$output_lib" ]] && cmp -s "$staged_lib" "$output_lib"; then
    rm -f "$staged_lib"
    staged_lib=""
else
    chmod 644 "$staged_lib"
    mv -f "$staged_lib" "$output_lib"
    staged_lib=""
fi

if [[ -n "${DERIVED_FILE_DIR:-}" ]]; then
    mkdir -p "$DERIVED_FILE_DIR"
    staged_depfile="$(mktemp "$DERIVED_FILE_DIR/drive_labyrinth.d.tmp.XXXXXX")"
    awk_program='
        function escape_dep(s,    out, i, c) {
            out = ""
            for (i = 1; i <= length(s); i++) {
                c = substr(s, i, 1)
                if (c == "\\" || c == " " || c == ":" || c == "#") {
                    out = out "\\" c
                } else {
                    out = out c
                }
            }
            return out
        }
        BEGIN {
            target = escape_dep(ENVIRON["DEP_TARGET"])
            pending = ""
            count = 0
        }
        FNR == 1 {
            pending = ""
        }
        {
            sub(/\r$/, "")
            line = pending $0
            if (line ~ /\\$/) {
                bs = 0
                for (i = length(line); i >= 1 && substr(line, i, 1) == "\\"; i--) bs++
                if (bs % 2 == 1) {
                    pending = substr(line, 1, length(line) - 1) " "
                    next
                }
            }
            pending = ""
            if (line ~ /^[[:space:]]*$/ || line ~ /^[[:space:]]*#/) next
            colon = 0
            esc = 0
            n = length(line)
            for (i = 1; i <= n; i++) {
                c = substr(line, i, 1)
                if (esc) {
                    esc = 0
                } else if (c == "\\") {
                    esc = 1
                } else if (c == ":") {
                    colon = i
                    break
                }
            }
            if (colon == 0) next
            rhs = substr(line, colon + 1)
            tok = ""
            esc = 0
            m = length(rhs)
            for (i = 1; i <= m; i++) {
                c = substr(rhs, i, 1)
                if (esc) {
                    tok = tok "\\" c
                    esc = 0
                } else if (c == "\\") {
                    esc = 1
                } else if (c == " " || c == "\t") {
                    if (tok != "") {
                        if (!(tok in seen)) {
                            seen[tok] = 1
                            deps[++count] = tok
                        }
                        tok = ""
                    }
                } else {
                    tok = tok c
                }
            }
            if (esc) tok = tok "\\"
            if (tok != "") {
                if (!(tok in seen)) {
                    seen[tok] = 1
                    deps[++count] = tok
                }
            }
        }
        END {
            printf "%s:", target
            for (i = 1; i <= count; i++) {
                printf " %s", deps[i]
            }
            printf "\n"
        }
    '
    if (( ${#depfiles[@]} > 0 )); then
        DEP_TARGET="$output_lib" awk "$awk_program" "${depfiles[@]}" > "$staged_depfile"
    else
        DEP_TARGET="$output_lib" awk "$awk_program" </dev/null > "$staged_depfile"
    fi
    chmod 644 "$staged_depfile"
    mv -f "$staged_depfile" "$DERIVED_FILE_DIR/drive_labyrinth.d"
    staged_depfile=""
fi
