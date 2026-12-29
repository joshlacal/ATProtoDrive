#!/usr/bin/env python3
"""Regression tests for script/build_labyrinth.sh.

Verifies:
1. Active local sibling Cargo manifests (including enclosing workspace manifests)
   and all Rust source paths are tracked in drive_labyrinth.d, while inactive
   optional/dev-only local crates are excluded.
2. Manifest-only changes in labyrinth, labyrinth-protocol, atproto-spaces, and
   Petrel (both crate and workspace manifests) invalidate the build output.
3. Byte-identical rebuilds retain the no-relink path by preserving the
   libdrive_labyrinth.a modification timestamp.
4. Missing or empty Cargo dependency files fail safely without clobbering
   existing outputs or leaving temporary files behind.
5. Release builds, unset DERIVED_FILE_DIR, and xcrun lipo failure cleanup work.
"""

import os
import shutil
import stat
import subprocess
import tempfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
BUILD_SCRIPT = REPO_ROOT / "script" / "build_labyrinth.sh"


def unescape_dep(token):
    out = []
    esc = False
    for ch in token:
        if esc:
            out.append(ch)
            esc = False
        elif ch == "\\":
            esc = True
        else:
            out.append(ch)
    if esc:
        out.append("\\")
    return "".join(out)


def parse_generated_depfile(path):
    content = path.read_text(encoding="utf-8")
    lines = [line for line in content.splitlines() if line.strip()]
    assert len(lines) == 1, f"Expected single depfile rule line, got: {lines}"
    line = lines[0]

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
    assert colon > 0, f"Missing target separator in depfile: {line}"

    target = unescape_dep(line[:colon])
    rhs = line[colon + 1 :]
    prereqs = []
    tok = []
    esc = False
    for ch in rhs:
        if esc:
            tok.append(ch)
            esc = False
        elif ch == "\\":
            esc = True
        elif ch in (" ", "\t"):
            if tok:
                prereqs.append("".join(tok))
                tok = []
        else:
            tok.append(ch)
    if esc:
        tok.append("\\")
    if tok:
        prereqs.append("".join(tok))
    return target, prereqs


def is_out_of_date(output_lib, input_paths, depfile):
    """Simulate Xcode's timestamp check against inputPaths + dependencyFile."""
    if not output_lib.exists():
        return True
    out_mtime = output_lib.stat().st_mtime_ns
    target, prereqs = parse_generated_depfile(depfile)
    assert Path(target) == output_lib, (target, str(output_lib))
    for path in list(input_paths) + [Path(p) for p in prereqs]:
        if not path.exists() or path.stat().st_mtime_ns > out_mtime:
            return True
    return False


def create_fixture_workspace(base):
    """Create a real multi-crate sibling graph with a locked Cargo.lock."""
    ws = base / "Dev Workspace"
    ws.mkdir()

    # Petrel workspace (enclosing workspace Cargo.toml + member crate)
    petrel_ws = ws / "Petrel" / "rust"
    petrel_core = petrel_ws / "crates" / "petrel-core"
    (petrel_core / "src").mkdir(parents=True)
    petrel_ws_manifest = petrel_ws / "Cargo.toml"
    petrel_ws_manifest.write_text(
        '[workspace]\nmembers = ["crates/petrel-core"]\nresolver = "2"\n\n'
        '[workspace.package]\nversion = "0.1.0"\nedition = "2021"\n',
        encoding="utf-8",
    )
    petrel_core_manifest = petrel_core / "Cargo.toml"
    petrel_core_manifest.write_text(
        '[package]\nname = "petrel-core"\nversion.workspace = true\nedition.workspace = true\n',
        encoding="utf-8",
    )
    petrel_core_rs = petrel_core / "src" / "lib.rs"
    petrel_core_rs.write_text("pub fn petrel() -> u32 { 1 }\n", encoding="utf-8")

    # atproto-spaces sibling crate
    spaces = ws / "catbird-atproto" / "atproto-spaces"
    (spaces / "src").mkdir(parents=True)
    spaces_manifest = spaces / "Cargo.toml"
    spaces_manifest.write_text(
        '[package]\nname = "atproto-spaces"\nversion = "0.1.0"\nedition = "2021"\n\n'
        '[dependencies]\npetrel-core = { path = "../../Petrel/rust/crates/petrel-core" }\n',
        encoding="utf-8",
    )
    spaces_rs = spaces / "src" / "lib.rs"
    spaces_rs.write_text(
        "pub fn spaces() -> u32 { petrel_core::petrel() }\n", encoding="utf-8"
    )

    # labyrinth-protocol sibling crate
    lab_proto = ws / "labyrinth" / "crates" / "labyrinth-protocol"
    (lab_proto / "src").mkdir(parents=True)
    lab_proto_manifest = lab_proto / "Cargo.toml"
    lab_proto_manifest.write_text(
        '[package]\nname = "labyrinth-protocol"\nversion = "0.1.0"\nedition = "2021"\n',
        encoding="utf-8",
    )
    lab_proto_rs = lab_proto / "src" / "lib.rs"
    lab_proto_rs.write_text("pub fn proto() -> u32 { 2 }\n", encoding="utf-8")

    # labyrinth sibling crate
    lab = ws / "labyrinth"
    (lab / "src").mkdir(parents=True)
    lab_manifest = lab / "Cargo.toml"
    lab_manifest.write_text(
        '[package]\nname = "labyrinth"\nversion = "0.1.0"\nedition = "2021"\n\n'
        "[dependencies]\n"
        'labyrinth-protocol = { path = "crates/labyrinth-protocol" }\n'
        'atproto-spaces = { path = "../catbird-atproto/atproto-spaces" }\n',
        encoding="utf-8",
    )
    lab_rs = lab / "src" / "lib.rs"
    lab_rs.write_text(
        "pub fn value() -> u32 { labyrinth_protocol::proto() + atproto_spaces::spaces() }\n",
        encoding="utf-8",
    )

    # Inactive optional crate and inactive dev-dependency crate
    opt_crate = ws / "inactive-optional"
    (opt_crate / "src").mkdir(parents=True)
    opt_manifest = opt_crate / "Cargo.toml"
    opt_manifest.write_text(
        '[package]\nname = "inactive-optional"\nversion = "0.1.0"\nedition = "2021"\n',
        encoding="utf-8",
    )
    (opt_crate / "src" / "lib.rs").write_text("pub fn unused() {}\n", encoding="utf-8")

    dev_crate = ws / "inactive-dev"
    (dev_crate / "src").mkdir(parents=True)
    dev_manifest = dev_crate / "Cargo.toml"
    dev_manifest.write_text(
        '[package]\nname = "inactive-dev"\nversion = "0.1.0"\nedition = "2021"\n',
        encoding="utf-8",
    )
    (dev_crate / "src" / "lib.rs").write_text(
        "pub fn dev_only() {}\n", encoding="utf-8"
    )

    # ATProtoDrive/DriveLabyrinth
    srcroot = ws / "ATProtoDrive"
    dl = srcroot / "DriveLabyrinth"
    (dl / "src").mkdir(parents=True)
    dl_manifest = dl / "Cargo.toml"
    dl_manifest.write_text(
        '[package]\nname = "drive-labyrinth"\nversion = "0.1.0"\nedition = "2021"\n\n'
        '[lib]\ncrate-type = ["staticlib", "rlib"]\n\n'
        "[dependencies]\n"
        'labyrinth = { path = "../../labyrinth" }\n'
        'inactive-optional = { path = "../../inactive-optional", optional = true }\n\n'
        "[dev-dependencies]\n"
        'inactive-dev = { path = "../../inactive-dev" }\n\n'
        "[features]\n"
        'recovery-cli = ["dep:inactive-optional"]\n',
        encoding="utf-8",
    )
    dl_rs = dl / "src" / "lib.rs"
    dl_rs.write_text(
        '#[no_mangle]\npub extern "C" fn drive_val() -> u32 { labyrinth::value() }\n',
        encoding="utf-8",
    )

    real_cargo = shutil.which("cargo")
    assert real_cargo, "cargo must be installed to run script/test_build_labyrinth.py"
    subprocess.run(
        [real_cargo, "generate-lockfile"], cwd=dl, check=True, capture_output=True
    )

    return {
        "real_cargo": real_cargo,
        "srcroot": srcroot,
        "dl": dl,
        "dl_manifest": dl_manifest,
        "dl_lock": dl / "Cargo.lock",
        "dl_rs": dl_rs,
        "lab_manifest": lab_manifest,
        "lab_rs": lab_rs,
        "lab_proto_manifest": lab_proto_manifest,
        "lab_proto_rs": lab_proto_rs,
        "spaces_manifest": spaces_manifest,
        "spaces_rs": spaces_rs,
        "petrel_core_manifest": petrel_core_manifest,
        "petrel_core_rs": petrel_core_rs,
        "petrel_ws_manifest": petrel_ws_manifest,
        "opt_manifest": opt_manifest,
        "dev_manifest": dev_manifest,
    }


def write_shims(bin_dir, fixture):
    """Create cargo and xcrun shims; cargo metadata delegates to real cargo."""
    cargo_shim = bin_dir / "cargo"
    cargo_shim.write_text(
        """#!/usr/bin/env python3
import os
from pathlib import Path
import subprocess
import sys

real_cargo = os.environ["REAL_CARGO"]
args = sys.argv[1:]
if args and args[0] == "metadata":
    sys.exit(subprocess.call([real_cargo] + args))

assert args and args[0] == "build", f"Unexpected cargo args: {args}"
profile = "release" if "--release" in args else "debug"
target = args[args.index("--target") + 1]
out_dir = Path(os.environ["CARGO_TARGET_DIR"]) / target / profile
out_dir.mkdir(parents=True, exist_ok=True)

payload = os.environ.get("MOCK_LIB_PAYLOAD", "v1")
(out_dir / "libdrive_labyrinth.a").write_text(f"{target}:{profile}:{payload}\\n", encoding="utf-8")

dep_mode = os.environ.get("MOCK_DEPFILE_MODE", "normal")
dep_path = out_dir / "libdrive_labyrinth.d"
if dep_mode == "missing" or (dep_mode == "missing-x86_64" and target == "x86_64-apple-darwin"):
    if dep_path.exists():
        dep_path.unlink()
elif dep_mode == "empty":
    dep_path.write_text(f"{out_dir / 'libdrive_labyrinth.a'}:\\n", encoding="utf-8")
else:
    sources = os.environ["MOCK_RS_SOURCES"].split("\\n")
    def esc(p):
        return p.replace("\\\\", "\\\\\\\\").replace(" ", "\\\\ ").replace(":", "\\\\:").replace("#", "\\\\#")
    escaped_target = esc(str(out_dir / "libdrive_labyrinth.a"))
    # Include a line continuation, duplicate entry, and phony rule like real rustc/cargo
    lines = [
        f"{escaped_target}: {esc(sources[0])} \\\\",
        "  " + " ".join(esc(s) for s in sources[1:] + [sources[0]]),
        f"{esc(sources[0])}:",
    ]
    dep_path.write_text("\\n".join(lines) + "\\n", encoding="utf-8")
""",
        encoding="utf-8",
    )
    cargo_shim.chmod(cargo_shim.stat().st_mode | stat.S_IXUSR)

    xcrun_shim = bin_dir / "xcrun"
    xcrun_shim.write_text(
        """#!/usr/bin/env python3
import os
from pathlib import Path
import sys

args = sys.argv[1:]
assert args[:2] == ["lipo", "-create"], f"Unexpected xcrun args: {args}"
if os.environ.get("MOCK_LIPO_FAIL") == "1":
    out_path = Path(args[args.index("-output") + 1])
    out_path.write_text("partial", encoding="utf-8")
    sys.stderr.write("simulated lipo failure\\n")
    sys.exit(1)

out_idx = args.index("-output")
inputs = args[2:out_idx]
output = Path(args[out_idx + 1])
chunks = [Path(p).read_bytes() for p in inputs]
output.write_bytes(b"".join(chunks))
""",
        encoding="utf-8",
    )
    xcrun_shim.chmod(xcrun_shim.stat().st_mode | stat.S_IXUSR)


def run_build(
    fixture,
    bin_dir,
    built_dir,
    derived_dir,
    archs="arm64 x86_64",
    config="Debug",
    payload="v1",
    depfile_mode="normal",
    lipo_fail=False,
    include_derived=True,
):
    rs_sources = [
        str(fixture["dl_rs"]),
        str(fixture["lab_rs"]),
        str(fixture["lab_proto_rs"]),
        str(fixture["spaces_rs"]),
        str(fixture["petrel_core_rs"]),
    ]
    env = os.environ.copy()
    env.pop("CTL_AGENT", None)
    env["CARGO_HOME"] = str(bin_dir.parent / "empty_cargo_home")
    env["PATH"] = "{}:{}".format(bin_dir, env.get("PATH", ""))
    env["REAL_CARGO"] = fixture["real_cargo"]
    env["SRCROOT"] = str(fixture["srcroot"])
    env["BUILT_PRODUCTS_DIR"] = str(built_dir)
    env["CONFIGURATION"] = config
    env["ARCHS"] = archs
    env["MOCK_LIB_PAYLOAD"] = payload
    env["MOCK_DEPFILE_MODE"] = depfile_mode
    env["MOCK_RS_SOURCES"] = "\n".join(rs_sources)
    if lipo_fail:
        env["MOCK_LIPO_FAIL"] = "1"
    else:
        env.pop("MOCK_LIPO_FAIL", None)
    if include_derived:
        env["DERIVED_FILE_DIR"] = str(derived_dir)
    else:
        env.pop("DERIVED_FILE_DIR", None)

    return subprocess.run(
        ["/bin/bash", str(BUILD_SCRIPT)],
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )


def assert_no_temp_files(*dirs):
    for directory in dirs:
        if not directory.exists():
            continue
        leftovers = [p.name for p in directory.iterdir() if ".tmp." in p.name]
        assert not leftovers, f"Leftover temporary files in {directory}: {leftovers}"


def main():
    with tempfile.TemporaryDirectory(prefix="test-build-labyrinth-") as tmp:
        base = Path(tmp).resolve()
        fixture = create_fixture_workspace(base)
        bin_dir = base / "bin"
        bin_dir.mkdir()
        write_shims(bin_dir, fixture)

        built_dir = base / "Built Products"
        derived_dir = base / "Derived Files"
        output_lib = built_dir / "libdrive_labyrinth.a"
        depfile = derived_dir / "drive_labyrinth.d"
        input_paths = [BUILD_SCRIPT, fixture["dl_manifest"], fixture["dl_lock"]]

        # 1. Initial universal Debug build tracks all .rs files and active local sibling manifests.
        res = run_build(
            fixture, bin_dir, built_dir, derived_dir, archs="arm64 x86_64", payload="v1"
        )
        assert res.returncode == 0, res.stderr
        assert output_lib.is_file()
        assert depfile.is_file()
        assert_no_temp_files(built_dir, derived_dir)

        target, prereqs = parse_generated_depfile(depfile)
        assert Path(target) == output_lib
        assert len(prereqs) == len(set(prereqs)), "Duplicate prerequisites in depfile"
        prereq_set = set(prereqs)

        expected_sources = {
            str(fixture["dl_rs"]),
            str(fixture["lab_rs"]),
            str(fixture["lab_proto_rs"]),
            str(fixture["spaces_rs"]),
            str(fixture["petrel_core_rs"]),
        }
        expected_manifests = {
            str(fixture["dl_manifest"]),
            str(fixture["lab_manifest"]),
            str(fixture["lab_proto_manifest"]),
            str(fixture["spaces_manifest"]),
            str(fixture["petrel_core_manifest"]),
            str(fixture["petrel_ws_manifest"]),
        }
        assert expected_sources.issubset(prereq_set), (
            f"Missing Rust sources: {expected_sources - prereq_set}"
        )
        assert expected_manifests.issubset(prereq_set), (
            f"Missing local manifests: {expected_manifests - prereq_set}"
        )
        assert str(fixture["opt_manifest"]) not in prereq_set, (
            "Inactive optional crate should not be tracked"
        )
        assert str(fixture["dev_manifest"]) not in prereq_set, (
            "Inactive dev-dependency should not be tracked"
        )

        # Anchor output_lib mtime slightly in the future so clean check sees up-to-date.
        base_mtime = output_lib.stat().st_mtime_ns + 1_000_000_000
        os.utime(output_lib, ns=(base_mtime, base_mtime))
        assert not is_out_of_date(output_lib, input_paths, depfile)

        # 2. Regression test: manifest-only change in each active sibling crate invalidates build.
        sibling_manifests = [
            ("labyrinth", fixture["lab_manifest"]),
            ("labyrinth-protocol", fixture["lab_proto_manifest"]),
            ("atproto-spaces", fixture["spaces_manifest"]),
            ("petrel-core", fixture["petrel_core_manifest"]),
            ("Petrel workspace", fixture["petrel_ws_manifest"]),
        ]
        for idx, (label, manifest) in enumerate(sibling_manifests, start=2):
            cur_mtime = output_lib.stat().st_mtime_ns
            # Edit only the sibling Cargo.toml (no .rs file, no DriveLabyrinth/Cargo.toml or Cargo.lock)
            manifest.write_text(
                manifest.read_text(encoding="utf-8") + f"# manifest-only edit {idx}\n",
                encoding="utf-8",
            )
            newer_mtime = cur_mtime + 2_000_000_000
            os.utime(manifest, ns=(newer_mtime, newer_mtime))

            assert is_out_of_date(output_lib, input_paths, depfile), (
                f"Manifest-only change in {label} did not invalidate build"
            )

            # Rebuild with changed bytes -> libdrive_labyrinth.a must update content and mtime.
            res = run_build(
                fixture,
                bin_dir,
                built_dir,
                derived_dir,
                archs="arm64 x86_64",
                payload=f"v{idx}",
            )
            assert res.returncode == 0, res.stderr
            assert f"v{idx}" in output_lib.read_text(encoding="utf-8")
            updated_mtime = newer_mtime + 1_000_000_000
            os.utime(output_lib, ns=(updated_mtime, updated_mtime))
            assert not is_out_of_date(output_lib, input_paths, depfile)

        # 3. No-relink path: byte-identical rebuild preserves libdrive_labyrinth.a mtime.
        stable_mtime = output_lib.stat().st_mtime_ns - 5_000_000_000
        os.utime(output_lib, ns=(stable_mtime, stable_mtime))
        stable_payload = f"v{len(sibling_manifests) + 1}"
        res = run_build(
            fixture,
            bin_dir,
            built_dir,
            derived_dir,
            archs="arm64 x86_64",
            payload=stable_payload,
        )
        assert res.returncode == 0, res.stderr
        assert output_lib.stat().st_mtime_ns == stable_mtime, (
            "Identical rebuild unexpectedly modified libdrive_labyrinth.a mtime"
        )
        assert_no_temp_files(built_dir, derived_dir)

        # 4. Missing or empty Cargo depfile fails safely without clobbering existing files.
        saved_depfile = depfile.read_text(encoding="utf-8")
        saved_lib = output_lib.read_bytes()
        for mode in ("missing", "missing-x86_64", "empty"):
            res = run_build(
                fixture,
                bin_dir,
                built_dir,
                derived_dir,
                archs="arm64 x86_64",
                payload="should-not-commit",
                depfile_mode=mode,
            )
            assert res.returncode != 0, (
                f"Expected non-zero exit for depfile mode {mode}"
            )
            assert "error:" in res.stderr, f"Expected clear error message for {mode}"
            assert depfile.read_text(encoding="utf-8") == saved_depfile
            assert output_lib.read_bytes() == saved_lib
            assert output_lib.stat().st_mtime_ns == stable_mtime
            assert_no_temp_files(built_dir, derived_dir)

        # 5. xcrun lipo failure cleans up staged files and preserves existing outputs.
        res = run_build(
            fixture,
            bin_dir,
            built_dir,
            derived_dir,
            archs="arm64",
            payload="lipo-fail",
            lipo_fail=True,
        )
        assert res.returncode != 0
        assert depfile.read_text(encoding="utf-8") == saved_depfile
        assert output_lib.read_bytes() == saved_lib
        assert_no_temp_files(built_dir, derived_dir)

        # 6. Single-arch Release build and unset DERIVED_FILE_DIR.
        res = run_build(
            fixture,
            bin_dir,
            built_dir,
            derived_dir,
            archs="arm64",
            config="Release",
            payload="release-v1",
            include_derived=False,
        )
        assert res.returncode == 0, res.stderr
        assert "aarch64-apple-darwin:release:release-v1" in output_lib.read_text(
            encoding="utf-8"
        )
        assert_no_temp_files(built_dir, derived_dir)

    print(
        "PASS: build_labyrinth.sh tracks active sibling manifests, fails safely on missing depfiles, and preserves no-relink on identical output."
    )


if __name__ == "__main__":
    main()
