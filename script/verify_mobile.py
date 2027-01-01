"""Inspect the two built mobile products without requiring provisioning."""

import hashlib
import plistlib
import re
import subprocess
import sys
from pathlib import Path


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def output(*args):
    return subprocess.check_output(["xcrun", *args], text=True)


def receipt(path):
    with path.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    print(digest, path)


def verify(products, sdk, platform, number):
    directory = products / f"Debug-{sdk}"
    app = directory / "DriveMobile.app"
    extension = app / "PlugIns/DriveFiles.appex"
    host = plistlib.loads((app / "Info.plist").read_bytes())
    provider = plistlib.loads((extension / "Info.plist").read_bytes())
    details = provider["NSExtension"]
    require(
        details["NSExtensionPointIdentifier"] == "com.apple.fileprovider-nonui"
        and details["NSExtensionPrincipalClass"] == "ATProtoDriveFileProviderExtension"
        and details["NSExtensionFileProviderSupportsEnumeration"],
        "Wrong extension entry point",
    )
    require(
        provider["CFBundleIdentifier"] == host["CFBundleIdentifier"] + ".DriveFiles",
        "Provider bundle ID mismatch",
    )
    require(
        host["ATProtoDriveAppGroup"].startswith("group.")
        and host["ATProtoDriveAppGroup"]
        == provider["ATProtoDriveAppGroup"]
        == details["NSExtensionFileProviderDocumentGroup"]
        and host["ATProtoDriveKeychainGroup"] == provider["ATProtoDriveKeychainGroup"]
        and host["ATProtoDriveKeychainGroup"].endswith(
            "blue.catbird.atprotodrive.shared"
        ),
        "Shared group mismatch",
    )
    for bundle, info in ((app, host), (extension, provider)):
        binary = bundle / info["CFBundleExecutable"]
        build = output("vtool", "-show-build", binary)
        require(
            re.search(rf"platform\s+{platform}\b", build)
            and re.search(r"minos\s+18\.0\b", build)
            and "arm64" in output("lipo", "-archs", binary).split(),
            f"Wrong platform or deployment target for {binary}",
        )
        receipt(binary)
    library = directory / "libdrive_labyrinth.a"
    platforms = set(re.findall(r"\bplatform\s+(\w+)", output("otool", "-l", library)))
    require(platforms == {number}, f"Unexpected Rust platforms: {platforms}")
    receipt(library)


if __name__ == "__main__":
    root = Path(sys.argv[1]) / "Build/Products"
    verify(root, "iphonesimulator", "IOSSIMULATOR", "7")
    verify(root, "iphoneos", "IOS", "2")
