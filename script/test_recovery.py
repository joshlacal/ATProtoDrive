"""Exercise the independent reader against a synthetic Swift writer attachment or bundled practice archive."""

import json
import subprocess
import sys
import tempfile
import unicodedata
from pathlib import Path

# Public fixture only. It has never been used with an actual user's data.
PUBLIC_CODE = b"20LC ZD9E E37Z W3DN TV6M E8H6 TKNT D46N C9P1 2TJQ\n"


def samples_from(artifacts):
    if artifacts.is_file():
        return [artifacts]
    matches = [
        attachment["exportedFileName"]
        for test in json.loads((artifacts / "manifest.json").read_text())
        if test["testIdentifier"].startswith(
            "DriveScaleTests/testStandaloneRecoverySample"
        )
        for attachment in test["attachments"]
        if attachment["suggestedHumanReadableName"].startswith(
            "Public standalone recovery fixture"
        )
    ]
    # One from a library on this Mac and one from a storage v3 drive.
    if len(matches) != 2 or any(Path(name).name != name for name in matches):
        raise ValueError(
            "Expected two standalone recovery attachments exported by xcresulttool"
        )
    return [artifacts / name for name in matches]


def check(executable, archive):

    def run(*args, code=PUBLIC_CODE, success=True):
        result = subprocess.run(
            [executable, "--code-stdin", *args],
            input=code,
            capture_output=True,
            timeout=30,
            check=False,
        )
        assert code.strip() not in result.stdout + result.stderr
        assert (result.returncode == 0) == success, result.stderr.decode()
        if success:
            print(result.stdout.decode().strip())

    with tempfile.TemporaryDirectory(prefix="atd-interop-") as temp:
        parent = Path(temp)
        out = parent / "Recovered"
        run("verify", archive)
        run("extract", archive, out, code=b"not a code\n", success=False)
        assert not out.exists()
        data = archive.read_bytes()
        bad = parent / "damaged.atdlock"
        for changed in (
            data[:-1],
            data + b"extra",
            data[:1000] + bytes([data[1000] ^ 1]) + data[1001:],
        ):
            bad.write_bytes(changed)
            run("extract", bad, out, success=False)
            assert not out.exists()
        assert set(parent.iterdir()) == {bad}
        run("extract", archive, out)
        run("extract", archive, out, success=False)
        root = out / "Public sample"
        expected = {
            ".empty": b"",
            "Notes.txt": b"Updated",
            "Été – 京都.txt": b"Winter",
            "Subfolder/Data.bin": b"R" * (2 * 384 * 1024) + b"Final block",
        }
        files = {}
        directories = set()
        for item in out.rglob("*"):
            assert not item.is_symlink() and (item.stat().st_mode & 0o077) == 0
            if item.is_dir():
                directories.add(str(item.relative_to(out)))
            else:
                files[unicodedata.normalize("NFC", str(item.relative_to(root)))] = (
                    item.read_bytes()
                )
        assert set(directories) == {"Public sample", "Public sample/Subfolder"}
        assert files == expected
        assert int((root / "Subfolder/Data.bin").stat().st_mtime) == 1612345678
        print(
            "PASS. Current contents, repeated blocks, names, file modes and date match."
        )
        print(
            "PASS. History and Trash excluded. Wrong code, truncation, trailing data, changed bytes and replacement refused."
        )


if __name__ == "__main__":
    if len(sys.argv) != 3 or not __debug__:
        raise SystemExit(
            "Use python3 script/test_recovery.py ATD_RECOVER EXPORTED_ATTACHMENTS_OR_PUBLIC_SAMPLE without -O"
        )
    for sample in samples_from(Path(sys.argv[2]).resolve()):
        check(Path(sys.argv[1]).resolve(), sample)
