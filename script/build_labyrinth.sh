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
metadata_dir=""
cleanup() {
    if [[ -n "$staged_lib" ]]; then
        rm -f "$staged_lib"
    fi
    if [[ -n "$staged_depfile" ]]; then
        rm -f "$staged_depfile"
    fi
    if [[ -n "$metadata_dir" ]]; then
        rm -rf "$metadata_dir"
    fi
}
trap cleanup EXIT

libraries=()
targets=()
depfiles=()
for arch in $ARCHS; do
    case "${PLATFORM_NAME:-macosx}:$arch" in
        macosx:arm64) target=aarch64-apple-darwin ;;
        macosx:x86_64) target=x86_64-apple-darwin ;;
        iphoneos:arm64) target=aarch64-apple-ios ;;
        iphonesimulator:arm64) target=aarch64-apple-ios-sim ;;
        iphonesimulator:x86_64) target=x86_64-apple-ios ;;
        *) echo "error: Unsupported platform/architecture ${PLATFORM_NAME:-macosx}:$arch" >&2; exit 1 ;;
    esac
    "${runner[@]}" "${cargo_args[@]}" --target "$target"
    library="$CARGO_TARGET_DIR/$target/$profile/libdrive_labyrinth.a"
    depfile="$CARGO_TARGET_DIR/$target/$profile/libdrive_labyrinth.d"
    if [[ ! -f "$depfile" ]]; then
        echo "error: Expected Cargo dependency file not found: $depfile" >&2
        exit 1
    fi
    libraries+=("$library")
    targets+=("$target")
    depfiles+=("$depfile")
done

if (( ${#libraries[@]} == 0 )); then
    echo "error: No architectures specified in ARCHS" >&2
    exit 1
fi

mkdir -p "$BUILT_PRODUCTS_DIR"
output_lib="$BUILT_PRODUCTS_DIR/libdrive_labyrinth.a"

if [[ -n "${DERIVED_FILE_DIR:-}" ]]; then
    mkdir -p "$DERIVED_FILE_DIR"
    metadata_dir="$(mktemp -d "${TMPDIR:-/tmp}/build_labyrinth_meta.XXXXXX")"
    metadata_files=()
    for target in "${targets[@]}"; do
        meta_file="$metadata_dir/$target.json"
        "${runner[@]}" metadata --format-version 1 --locked --filter-platform "$target" > "$meta_file"
        metadata_files+=("$meta_file")
    done

    staged_depfile="$(mktemp "$DERIVED_FILE_DIR/drive_labyrinth.d.tmp.XXXXXX")"
    python3 - "$output_lib" "${#depfiles[@]}" "${depfiles[@]}" "${metadata_files[@]}" > "$staged_depfile" <<'PY'
import json
import pathlib
import re
import sys

WORKSPACE_HEADER_RE = re.compile(r"^\s*\[workspace(?:\s*\]|\.)")


def escape_dep(path):
    out = []
    for ch in path:
        if ch in ("\\", " ", ":", "#"):
            out.append("\\" + ch)
        else:
            out.append(ch)
    return "".join(out)


def parse_depfile(dep_path):
    deps = []
    pending = ""
    with open(dep_path, "r", encoding="utf-8", errors="surrogateescape") as handle:
        raw_lines = handle.readlines()

    logical_lines = []
    for raw in raw_lines:
        line = raw.rstrip("\n").rstrip("\r")
        combined = pending + line
        if combined.endswith("\\"):
            bs = 0
            idx = len(combined) - 1
            while idx >= 0 and combined[idx] == "\\":
                bs += 1
                idx -= 1
            if bs % 2 == 1:
                pending = combined[:-1] + " "
                continue
        pending = ""
        logical_lines.append(combined)
    if pending:
        logical_lines.append(pending)

    for line in logical_lines:
        stripped = line.lstrip()
        if not stripped or stripped.startswith("#"):
            continue
        colon = -1
        esc = False
        for i, ch in enumerate(line):
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == ":":
                colon = i
                break
        if colon < 0:
            continue
        rhs = line[colon + 1 :]
        tok = []
        esc = False
        for ch in rhs:
            if esc:
                tok.append("\\" + ch)
                esc = False
            elif ch == "\\":
                esc = True
            elif ch in (" ", "\t"):
                if tok:
                    deps.append("".join(tok))
                    tok = []
            else:
                tok.append(ch)
        if esc:
            tok.append("\\")
        if tok:
            deps.append("".join(tok))

    if not deps:
        raise SystemExit(
            "error: Cargo dependency file contains no prerequisites: {}".format(dep_path)
        )
    return deps


def find_enclosing_workspace_manifest(manifest_path):
    current = pathlib.Path(manifest_path).parent.parent
    while True:
        candidate = current / "Cargo.toml"
        if candidate.is_file():
            try:
                with candidate.open("r", encoding="utf-8", errors="ignore") as handle:
                    for line in handle:
                        if WORKSPACE_HEADER_RE.match(line):
                            return str(candidate)
            except OSError:
                pass
        parent = current.parent
        if parent == current:
            break
        current = parent
    return None


def collect_local_manifests(meta_path):
    with open(meta_path, "r", encoding="utf-8") as handle:
        meta = json.load(handle)

    packages = {pkg["id"]: pkg for pkg in meta.get("packages", [])}
    resolve = meta.get("resolve") or {}
    nodes = {node["id"]: node for node in resolve.get("nodes", [])}

    roots = []
    if resolve.get("root"):
        roots.append(resolve["root"])
    else:
        roots.extend(meta.get("workspace_members", []))

    active_ids = []
    visited = set()
    stack = list(roots)
    while stack:
        pkg_id = stack.pop()
        if pkg_id in visited:
            continue
        visited.add(pkg_id)
        active_ids.append(pkg_id)
        node = nodes.get(pkg_id)
        if not node:
            continue
        for dep in node.get("deps", []):
            dep_kinds = dep.get("dep_kinds", [])
            if not dep_kinds or any(dk.get("kind") != "dev" for dk in dep_kinds):
                stack.append(dep["pkg"])

    manifests = []
    for pkg_id in active_ids:
        pkg = packages.get(pkg_id)
        if not pkg or pkg.get("source") is not None:
            continue
        manifest_path = pkg.get("manifest_path")
        if manifest_path:
            manifests.append(manifest_path)
            ws_manifest = find_enclosing_workspace_manifest(manifest_path)
            if ws_manifest:
                manifests.append(ws_manifest)

    if not manifests:
        raise SystemExit(
            "error: No active local Cargo manifests found in metadata: {}".format(meta_path)
        )
    return manifests


def main():
    output_lib = sys.argv[1]
    dep_count = int(sys.argv[2])
    depfiles = sys.argv[3 : 3 + dep_count]
    metadata_files = sys.argv[3 + dep_count :]

    seen = set()
    ordered_deps = []

    def add_escaped(token):
        if token not in seen:
            seen.add(token)
            ordered_deps.append(token)

    for dep_path in depfiles:
        for token in parse_depfile(dep_path):
            add_escaped(token)

    for meta_path in metadata_files:
        for manifest_path in collect_local_manifests(meta_path):
            add_escaped(escape_dep(manifest_path))

    if not ordered_deps:
        raise SystemExit("error: Generated dependency file has no prerequisites")

    sys.stdout.write("{}: {}\n".format(escape_dep(output_lib), " ".join(ordered_deps)))


if __name__ == "__main__":
    main()
PY
fi

staged_lib="$(mktemp "$BUILT_PRODUCTS_DIR/libdrive_labyrinth.a.tmp.XXXXXX")"
xcrun lipo -create "${libraries[@]}" -output "$staged_lib"

if [[ -n "$staged_depfile" ]]; then
    chmod 644 "$staged_depfile"
    mv -f "$staged_depfile" "$DERIVED_FILE_DIR/drive_labyrinth.d"
    staged_depfile=""
fi

if [[ -f "$output_lib" ]] && cmp -s "$staged_lib" "$output_lib"; then
    rm -f "$staged_lib"
    staged_lib=""
else
    chmod 644 "$staged_lib"
    mv -f "$staged_lib" "$output_lib"
    staged_lib=""
fi
