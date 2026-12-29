"""Assemble a local recovery kit from tested executables and checked-in public data."""

import argparse
import hashlib
import io
import subprocess
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RESOURCES = ROOT / "ATProtoDrive/Support/Recovery"
READERS = {
    "macOS": ("Mach-O universal", "arm64", "x86_64"),
    "Linux-arm64": ("ELF 64-bit LSB", "aarch64"),
    "Linux-x86_64": ("ELF 64-bit LSB", "x86-64"),
}


def read_program(path, target):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"Expected a regular executable at {path}")
    program = path.read_bytes()
    # Check the same bytes that will go in the kit, without executing the file.
    description = subprocess.check_output(["file", "-b", "-"], input=program).decode()
    if (
        not all(part in description for part in READERS[target])
        or "executable" not in description
    ):
        raise ValueError(f"Unexpected binary for {target} in {path}")
    if target.startswith("Linux") and not any(
        s in description for s in ("statically linked", "static-pie")
    ):
        raise ValueError(f"Use a standalone static Linux executable for {target}")
    return program


def assemble(binaries):
    # Never walk a build or backup directory. Only the public fixture ships.
    files = {
        f"{target}/atd-recover": read_program(binaries / target / "atd-recover", target)
        for target in READERS
    }
    for path in (
        RESOURCES / "ATProtoDrive guide.pdf",
        RESOURCES / "Practice.atdlock",
        ROOT / "LICENSE-MIT",
        ROOT / "LICENSE-APACHE",
    ):
        files[path.name] = path.read_bytes()
    files["Read me.txt"] = (ROOT / "docs/recovery-kit.txt").read_bytes()
    files["SHA256SUMS"] = "".join(
        f"{hashlib.sha256(data).hexdigest()}  {name}\n"
        for name, data in sorted(files.items())
    ).encode()

    # Fixed member timestamps, ordering and modes make repeated packaging
    # independent of the source tree's modification times and permissions.
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w") as archive:
        for name, data in sorted(files.items()):
            item = zipfile.ZipInfo(f"RecoveryKit/{name}")
            item.create_system = 3
            item.external_attr = (
                0o100755 if name.endswith("/atd-recover") else 0o100644
            ) << 16
            archive.writestr(item, data, compress_type=zipfile.ZIP_DEFLATED)
    with zipfile.ZipFile(buffer) as archive:
        if archive.testzip() is not None:
            raise ValueError("Recovery kit failed its readback")
        for target in READERS:
            item = archive.getinfo(f"RecoveryKit/{target}/atd-recover")
            if item.external_attr >> 16 != 0o100755:
                raise ValueError(f"Missing executable permission for {target}")
    return buffer.getvalue()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "binaries",
        type=Path,
        help="Directory containing macOS, Linux-arm64 and Linux-x86_64",
    )
    parser.add_argument("output", type=Path, help="New zip file to create")
    args = parser.parse_args()
    try:
        data = assemble(args.binaries)
        with args.output.open("xb") as output:
            output.write(data)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        parser.error(str(exc))
    print(f"{hashlib.sha256(data).hexdigest()}  {args.output}")


if __name__ == "__main__":
    main()
