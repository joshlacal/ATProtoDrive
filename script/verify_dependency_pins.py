#!/usr/bin/env python3
"""Verify that ATProtoDrive manifests and sibling pins enforce immutable provenance.

Checks:
1. .github/sibling-pins.json: valid JSON object mapping sibling repository names
   to 40-char lowercase hex SHAs, including all required siblings (Petrel, Swan,
   catbird-atproto, labyrinth).
2. ATProtoDrive.xcodeproj/project.pbxproj: every XCLocalSwiftPackageReference must
   point to a direct sibling directory (../<Repo>) pinned in
   .github/sibling-pins.json; any XCRemoteSwiftPackageReference must pin a 40-char
   lowercase hex revision or exactVersion.
3. .github/workflows/*.yml: no hardcoded sibling revision env vars, no inline
   joshlacal/<sibling> checkouts/clones, and every repo passed to
   .github/scripts/checkout-siblings.sh is declared in .github/sibling-pins.json.
4. ATProtoDrive.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
   is valid JSON and records 40-char lowercase hex revisions for every pin.
5. Integration/Swan/Package.swift and Integration/Swan/Client/Package.swift:
   every .package(path: ...) must point to a pinned sibling (../../../<Repo> in
   .github/sibling-pins.json), and every remote .package(url: ...) must pin an
   exact version or 40-char revision with zero floating version ranges (from:,
   .upToNextMajor, .upToNextMinor, branch:, ..<, ...).
6. DriveLabyrinth/Cargo.toml: zero wildcard versions ("*") in dependency/patch
   tables; any local path dependency must point to a sibling pinned in
   .github/sibling-pins.json (../../<Repo>[/...]); any git dependency/patch must
   specify a 40-char lowercase hex rev (no branch/tag).
7. DriveLabyrinth/Cargo.lock: every registry package has a checksum, every git
   package has an immutable 40-char hex rev, all 9 expected sibling crates are
   present, and no non-sibling external crate is missing a source URL.
8. DriveLabyrinth/deny.toml: bans wildcards != "allow", sets unknown-git = "deny",
   and sets unknown-registry = "deny".
"""

from __future__ import annotations

import argparse
import json
import re
import shlex
import sys
import tomllib
from pathlib import Path

REQUIRED_SIBLINGS = ("Petrel", "Swan", "catbird-atproto", "labyrinth")

SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
REPO_NAME_RE = re.compile(r"^[A-Za-z0-9._-]+$")
DIRECT_SIBLING_RE = re.compile(r"^\.\./([A-Za-z0-9._-]+)$")
SWAN_SIBLING_RE = re.compile(r"^\.\./\.\./\.\./([A-Za-z0-9._-]+)$")
CARGO_SIBLING_RE = re.compile(r"^\.\./\.\./([A-Za-z0-9._-]+)(?:/.*)?$")
GIT_LOCK_SOURCE_RE = re.compile(r"^git\+https://[^#]+#[0-9a-f]{40}$")

REV_ENV_RE = re.compile(
    r"^\s*([A-Z0-9_]+_REV)\s*:\s*[\"']?([0-9a-fA-F]{7,40})[\"']?\s*(?:#.*)?$",
    re.MULTILINE,
)
CHECKOUT_SIBLING_REPO_RE = re.compile(
    r"^\s*repository\s*:\s*[\"']?joshlacal/([A-Za-z0-9._-]+)[\"']?\s*(?:#.*)?$",
    re.MULTILINE,
)
INLINE_REF_SHA_RE = re.compile(
    r"^\s*ref\s*:\s*[\"']?([0-9a-fA-F]{40})[\"']?\s*(?:#.*)?$",
    re.MULTILINE,
)
DIRECT_GIT_CLONE_OR_FETCH_RE = re.compile(
    r"\bgit\b[^\n]*https://github\.com/joshlacal/([A-Za-z0-9._-]+?)(?:\.git)?(?:\s|[\"']|$)",
)
HELPER_CALL_RE = re.compile(
    r"(?:^|[;&|]\s*|\s)(?:\./(?:[A-Za-z0-9._-]+/)?)?\.github/scripts/checkout-siblings\.sh\b([^\n#]*)",
    re.MULTILINE,
)

EXPECTED_SIBLING_CRATES = frozenset(
    {
        "atproto-spaces",
        "labyrinth",
        "labyrinth-protocol",
        "petrel-api",
        "petrel-atproto",
        "petrel-core",
        "petrel-crypto",
        "petrel-oauth-scopes",
        "petrel-spaces",
    }
)

SWIFT_MANIFESTS = (
    Path("Packages/DriveCore/Package.swift"),
    Path("Integration/Swan/Package.swift"),
    Path("Integration/Swan/Client/Package.swift"),
)

FLOATING_SWIFTPM_PATTERNS = (
    (re.compile(r"\bfrom\s*:"), "floating SwiftPM 'from:' range"),
    (re.compile(r"\.upToNextMajor\s*\("), "floating SwiftPM '.upToNextMajor' range"),
    (re.compile(r"\.upToNextMinor\s*\("), "floating SwiftPM '.upToNextMinor' range"),
    (re.compile(r"\bbranch\s*:"), "floating SwiftPM 'branch:' reference"),
    (re.compile(r"\.\.<|\.\.\."), "floating SwiftPM version range operator"),
)


def load_sibling_pins(root: Path) -> tuple[dict[str, str], list[str]]:
    errors: list[str] = []
    manifest_path = root / ".github" / "sibling-pins.json"
    if not manifest_path.is_file():
        return {}, [f"Missing sibling pin manifest: {manifest_path}"]

    try:
        data = json.loads(manifest_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        return {}, [f".github/sibling-pins.json: invalid JSON: {exc}"]

    if not isinstance(data, dict) or not data:
        return {}, [".github/sibling-pins.json: must be a non-empty JSON object"]

    pins: dict[str, str] = {}
    for repo, sha in data.items():
        if not isinstance(repo, str) or not REPO_NAME_RE.fullmatch(repo):
            errors.append(
                f".github/sibling-pins.json: invalid sibling repository name {repo!r}"
            )
            continue
        if not isinstance(sha, str) or not SHA40_RE.fullmatch(sha):
            errors.append(
                f".github/sibling-pins.json: sibling {repo!r} must map to a 40-char lowercase hex SHA, got {sha!r}"
            )
            continue
        pins[repo] = sha

    for required in REQUIRED_SIBLINGS:
        if required not in pins:
            errors.append(
                f".github/sibling-pins.json: missing required sibling pin {required!r}"
            )

    return pins, errors


def _validate_local_swift_package(
    root: Path,
    base_dir: Path,
    rel_val: str,
    source_label: str,
    sibling_pins: dict[str, str],
    errors: list[str],
) -> str | None:
    if not rel_val or Path(rel_val).is_absolute():
        errors.append(
            f"{source_label}: local package path {rel_val!r} must be a relative in-repo package or direct sibling repository"
        )
        return None
    repo_root = root.resolve()
    candidate = (base_dir / rel_val).resolve()
    if candidate != repo_root and repo_root in candidate.parents:
        if not (candidate / "Package.swift").is_file():
            errors.append(
                f"{source_label}: in-repo local package {rel_val!r} is missing Package.swift"
            )
        return None
    if candidate.parent == repo_root.parent and REPO_NAME_RE.fullmatch(candidate.name):
        repo_name = candidate.name
        if repo_name not in sibling_pins:
            errors.append(
                f"{source_label}: local sibling {rel_val!r} is not pinned in .github/sibling-pins.json"
            )
        return repo_name
    errors.append(
        f"{source_label}: local package path {rel_val!r} must point to an in-repo SwiftPM package or a direct sibling repository"
    )
    return None


def check_pbxproj(
    root: Path, sibling_pins: dict[str, str]
) -> tuple[dict[str, str], set[str], list[str]]:
    errors: list[str] = []
    remote_revs: dict[str, str] = {}
    local_siblings: set[str] = set()
    pbx = root / "ATProtoDrive.xcodeproj" / "project.pbxproj"
    if not pbx.is_file():
        return remote_revs, local_siblings, [f"Missing Xcode project file: {pbx}"]

    text = pbx.read_text(encoding="utf-8")

    local_block_re = re.compile(
        r"isa\s*=\s*XCLocalSwiftPackageReference\s*;(.*?)\n\t\t\};",
        re.DOTALL,
    )
    for block in local_block_re.finditer(text):
        body = block.group(1)
        rel_match = re.search(r"relativePath\s*=\s*([^;\n]+);", body)
        rel_val = rel_match.group(1).strip().strip('"') if rel_match else ""
        repo_name = _validate_local_swift_package(
            root=root,
            base_dir=root,
            rel_val=rel_val,
            source_label="ATProtoDrive.xcodeproj/project.pbxproj",
            sibling_pins=sibling_pins,
            errors=errors,
        )
        if repo_name is not None:
            local_siblings.add(repo_name)

    remote_block_re = re.compile(
        r"isa\s*=\s*XCRemoteSwiftPackageReference\s*;(.*?)\n\t\t\};",
        re.DOTALL,
    )
    for block in remote_block_re.finditer(text):
        body = block.group(1)
        url_match = re.search(r'repositoryURL\s*=\s*"([^"]+)"\s*;', body)
        kind_match = re.search(r"kind\s*=\s*([A-Za-z0-9_]+)\s*;", body)
        rev_match = re.search(r"revision\s*=\s*([0-9a-fA-F]+)\s*;", body)
        url = url_match.group(1) if url_match else "<unknown>"
        kind = kind_match.group(1) if kind_match else "<missing>"
        if kind == "revision":
            rev = rev_match.group(1) if rev_match else ""
            if not SHA40_RE.fullmatch(rev):
                errors.append(
                    f"ATProtoDrive.xcodeproj/project.pbxproj: {url} must pin a 40-char lowercase hex revision, got {rev!r}"
                )
            else:
                remote_revs[url] = rev
        elif kind == "exactVersion":
            pass
        else:
            errors.append(
                f"ATProtoDrive.xcodeproj/project.pbxproj: {url} uses disallowed requirement kind {kind!r} (expected 'revision' or 'exactVersion')"
            )

    if not local_siblings and not remote_revs:
        errors.append(
            "ATProtoDrive.xcodeproj/project.pbxproj: no Swift package references found"
        )

    return remote_revs, local_siblings, errors


def _extract_helper_repos(arg_string: str) -> list[str]:
    try:
        tokens = shlex.split(arg_string)
    except ValueError:
        tokens = arg_string.split()

    repos: list[str] = []
    i = 0
    while i < len(tokens):
        tok = tokens[i]
        if tok in ("&&", "||", ";", "|"):
            break
        if tok == "--dest":
            i += 2
            continue
        if tok.startswith("--dest=") or tok in ("--all", "--") or tok.startswith("-"):
            i += 1
            continue
        if "$" in tok:
            i += 1
            continue
        repos.append(tok)
        i += 1
    return repos


def check_workflows(root: Path, sibling_pins: dict[str, str]) -> list[str]:
    errors: list[str] = []
    workflows_dir = root / ".github" / "workflows"
    files: list[Path] = []
    if workflows_dir.is_dir():
        files.extend(sorted(workflows_dir.glob("*.yml")))
        files.extend(sorted(workflows_dir.glob("*.yaml")))
    actions_dir = root / ".github" / "actions"
    if actions_dir.is_dir():
        files.extend(sorted(actions_dir.glob("**/action.yml")))
        files.extend(sorted(actions_dir.glob("**/action.yaml")))

    if not files:
        return [f"No workflow files found under {workflows_dir}"]

    for path in files:
        rel = path.relative_to(root)
        text = path.read_text(encoding="utf-8")

        for match in REV_ENV_RE.finditer(text):
            errors.append(
                f"{rel}: hardcoded sibling revision env var {match.group(1)}={match.group(2)}; "
                "use .github/sibling-pins.json instead"
            )

        for match in CHECKOUT_SIBLING_REPO_RE.finditer(text):
            errors.append(
                f"{rel}: inline checkout of joshlacal/{match.group(1)}; "
                "use .github/scripts/checkout-siblings.sh instead"
            )

        for match in INLINE_REF_SHA_RE.finditer(text):
            errors.append(
                f"{rel}: inline hardcoded commit ref {match.group(1)}; "
                "use .github/sibling-pins.json instead"
            )

        for match in DIRECT_GIT_CLONE_OR_FETCH_RE.finditer(text):
            repo_name = match.group(1)
            errors.append(
                f"{rel}: direct git clone/fetch of joshlacal/{repo_name}; "
                "use .github/scripts/checkout-siblings.sh instead"
            )

        for match in HELPER_CALL_RE.finditer(text):
            requested = _extract_helper_repos(match.group(1))
            for repo_name in requested:
                if repo_name not in sibling_pins:
                    errors.append(
                        f"{rel}: checkout-siblings.sh requests {repo_name!r}, "
                        "which is absent from .github/sibling-pins.json"
                    )

    return errors


def check_package_resolved(
    root: Path, expected_remote_revs: dict[str, str]
) -> list[str]:
    errors: list[str] = []
    resolved = (
        root
        / "ATProtoDrive.xcodeproj"
        / "project.xcworkspace"
        / "xcshareddata"
        / "swiftpm"
        / "Package.resolved"
    )
    if not resolved.is_file():
        return [f"Missing Package.resolved: {resolved}"]

    try:
        data = json.loads(resolved.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        return [f"Package.resolved: invalid JSON: {exc}"]

    pins = data.get("pins")
    if not isinstance(pins, list) or not pins:
        return ["Package.resolved: 'pins' must be a non-empty list"]

    by_location: dict[str, dict] = {}
    for pin in pins:
        loc = pin.get("location", "")
        state = pin.get("state", {})
        rev = state.get("revision", "")
        if not isinstance(rev, str) or not SHA40_RE.fullmatch(rev):
            errors.append(
                f"Package.resolved: pin {pin.get('identity')!r} has invalid revision {rev!r}"
            )
        if isinstance(loc, str):
            by_location[loc] = pin

    for url, expected_rev in expected_remote_revs.items():
        pin = by_location.get(url)
        if not pin:
            errors.append(f"Package.resolved: missing pin for {url}")
            continue
        actual_rev = pin.get("state", {}).get("revision")
        if actual_rev != expected_rev:
            errors.append(
                f"Package.resolved: revision mismatch for {url}: expected {expected_rev}, got {actual_rev!r}"
            )

    return errors


def check_swift_manifests(root: Path, sibling_pins: dict[str, str]) -> list[str]:
    errors: list[str] = []
    pkg_call_re = re.compile(r"\.package\s*\(([^)]*)\)", re.DOTALL)

    for rel_path in SWIFT_MANIFESTS:
        path = root / rel_path
        if not path.is_file():
            errors.append(f"Missing SwiftPM manifest: {rel_path}")
            continue
        text = path.read_text(encoding="utf-8")
        # Strip full-line comments without touching // inside quoted URLs.
        cleaned = "\n".join(
            line for line in text.splitlines() if not line.lstrip().startswith("//")
        )
        calls = list(pkg_call_re.finditer(cleaned))
        if not calls:
            errors.append(f"{rel_path}: no .package(...) declarations found")
            continue

        for call in calls:
            args = call.group(1)
            path_match = re.search(r'\bpath\s*:\s*"([^"]+)"', args)
            if path_match:
                local_path = path_match.group(1)
                _validate_local_swift_package(
                    root=root,
                    base_dir=path.parent,
                    rel_val=local_path,
                    source_label=str(rel_path),
                    sibling_pins=sibling_pins,
                    errors=errors,
                )
                continue
            if re.search(r"\bpath\s*:", args):
                errors.append(
                    f"{rel_path}: malformed .package(path: ...) declaration: .package({args.strip()})"
                )
                continue
            for pat, desc in FLOATING_SWIFTPM_PATTERNS:
                if pat.search(args):
                    errors.append(
                        f"{rel_path}: {desc} is forbidden: .package({args.strip()})"
                    )
            rev_match = re.search(r'\brevision\s*:\s*"([^"]+)"', args)
            exact_match = re.search(r'\bexact\s*:\s*"([^"]+)"', args)
            if rev_match:
                rev = rev_match.group(1)
                if not SHA40_RE.fullmatch(rev):
                    errors.append(
                        f"{rel_path}: revision must be 40-char lowercase hex, got {rev!r}"
                    )
            elif not exact_match:
                errors.append(
                    f"{rel_path}: .package({args.strip()}) must specify either 'revision:' or 'exact:'"
                )

    return errors


def _validate_cargo_dep_table(
    table: dict,
    section_label: str,
    sibling_pins: dict[str, str],
    errors: list[str],
) -> None:
    for dep_name, spec in table.items():
        if isinstance(spec, str):
            if spec.strip() == "*":
                errors.append(
                    f"DriveLabyrinth/Cargo.toml: [{section_label}] dependency {dep_name!r} uses wildcard version '*'"
                )
            continue
        if not isinstance(spec, dict):
            continue
        if "path" in spec:
            local_path = spec["path"]
            if not isinstance(local_path, str):
                errors.append(
                    f"DriveLabyrinth/Cargo.toml: [{section_label}] dependency {dep_name!r} has non-string path {local_path!r}"
                )
            else:
                sibling_match = CARGO_SIBLING_RE.fullmatch(local_path)
                if not sibling_match:
                    errors.append(
                        f"DriveLabyrinth/Cargo.toml: [{section_label}] dependency {dep_name!r} path {local_path!r} must point to a pinned sibling '../../<Repo>[/...]'"
                    )
                else:
                    repo_name = sibling_match.group(1)
                    if repo_name not in sibling_pins:
                        errors.append(
                            f"DriveLabyrinth/Cargo.toml: [{section_label}] dependency {dep_name!r} sibling {local_path!r} is not pinned in .github/sibling-pins.json"
                        )
        version = spec.get("version")
        if isinstance(version, str) and version.strip() == "*":
            errors.append(
                f"DriveLabyrinth/Cargo.toml: [{section_label}] dependency {dep_name!r} uses wildcard version '*'"
            )
        if "git" in spec:
            rev = spec.get("rev")
            if not isinstance(rev, str) or not SHA40_RE.fullmatch(rev):
                errors.append(
                    f"DriveLabyrinth/Cargo.toml: [{section_label}] git dependency {dep_name!r} must pin a 40-char lowercase hex rev, got {rev!r}"
                )
            for forbidden_key in ("branch", "tag"):
                if forbidden_key in spec:
                    errors.append(
                        f"DriveLabyrinth/Cargo.toml: [{section_label}] git dependency {dep_name!r} must not use floating {forbidden_key!r}"
                    )


def check_cargo_toml(root: Path, sibling_pins: dict[str, str]) -> list[str]:
    errors: list[str] = []
    cargo_toml = root / "DriveLabyrinth" / "Cargo.toml"
    if not cargo_toml.is_file():
        return [f"Missing Cargo manifest: {cargo_toml}"]

    try:
        data = tomllib.loads(cargo_toml.read_text(encoding="utf-8"))
    except tomllib.TOMLDecodeError as exc:
        return [f"DriveLabyrinth/Cargo.toml: invalid TOML: {exc}"]

    for key in ("dependencies", "dev-dependencies", "build-dependencies"):
        if isinstance(data.get(key), dict):
            _validate_cargo_dep_table(data[key], key, sibling_pins, errors)

    targets = data.get("target")
    if isinstance(targets, dict):
        for target_cfg, target_table in targets.items():
            if not isinstance(target_table, dict):
                continue
            for key in ("dependencies", "dev-dependencies", "build-dependencies"):
                if isinstance(target_table.get(key), dict):
                    _validate_cargo_dep_table(
                        target_table[key],
                        f"target.{target_cfg}.{key}",
                        sibling_pins,
                        errors,
                    )

    patches = data.get("patch")
    if isinstance(patches, dict):
        for source_name, patch_table in patches.items():
            if isinstance(patch_table, dict):
                _validate_cargo_dep_table(
                    patch_table, f"patch.{source_name}", sibling_pins, errors
                )

    return errors


def check_cargo_lock(root: Path) -> list[str]:
    errors: list[str] = []
    cargo_lock = root / "DriveLabyrinth" / "Cargo.lock"
    if not cargo_lock.is_file():
        return [f"Missing Cargo lockfile: {cargo_lock}"]

    try:
        data = tomllib.loads(cargo_lock.read_text(encoding="utf-8"))
    except tomllib.TOMLDecodeError as exc:
        return [f"DriveLabyrinth/Cargo.lock: invalid TOML: {exc}"]

    packages = data.get("package")
    if not isinstance(packages, list) or not packages:
        return ["DriveLabyrinth/Cargo.lock: missing [[package]] entries"]

    by_name: dict[str, list[dict]] = {}
    for pkg in packages:
        name = pkg.get("name", "")
        source = pkg.get("source")
        by_name.setdefault(name, []).append(pkg)
        if name == "drive-labyrinth":
            continue
        if not isinstance(source, str) or not source:
            if name not in EXPECTED_SIBLING_CRATES:
                errors.append(
                    f"DriveLabyrinth/Cargo.lock: external package {name!r} ({pkg.get('version')}) has no 'source' URL"
                )
            continue
        if source.startswith("git+"):
            if not GIT_LOCK_SOURCE_RE.fullmatch(source):
                errors.append(
                    f"DriveLabyrinth/Cargo.lock: git package {name!r} has non-immutable source {source!r}"
                )
        elif source.startswith("registry+"):
            if not pkg.get("checksum"):
                errors.append(
                    f"DriveLabyrinth/Cargo.lock: registry package {name!r} is missing checksum"
                )

    for sibling_crate in sorted(EXPECTED_SIBLING_CRATES):
        entries = by_name.get(sibling_crate, [])
        if not entries:
            errors.append(
                f"DriveLabyrinth/Cargo.lock: expected sibling crate {sibling_crate!r} not found"
            )
            continue
        for entry in entries:
            src = entry.get("source")
            if src is not None and (
                not isinstance(src, str) or not GIT_LOCK_SOURCE_RE.fullmatch(src)
            ):
                errors.append(
                    f"DriveLabyrinth/Cargo.lock: sibling crate {sibling_crate!r} must be a local sibling path or pinned git+https source, got {src!r}"
                )

    return errors


def check_deny_toml(root: Path) -> list[str]:
    errors: list[str] = []
    deny_toml = root / "DriveLabyrinth" / "deny.toml"
    if not deny_toml.is_file():
        return [f"Missing deny.toml: {deny_toml}"]

    try:
        data = tomllib.loads(deny_toml.read_text(encoding="utf-8"))
    except tomllib.TOMLDecodeError as exc:
        return [f"DriveLabyrinth/deny.toml: invalid TOML: {exc}"]

    bans = data.get("bans", {})
    wildcards = bans.get("wildcards")
    if wildcards not in ("deny", "warn"):
        errors.append(
            f"DriveLabyrinth/deny.toml: [bans].wildcards must be 'deny' or 'warn', got {wildcards!r}"
        )

    sources = data.get("sources", {})
    if sources.get("unknown-git") != "deny":
        errors.append(
            f"DriveLabyrinth/deny.toml: [sources].unknown-git must be 'deny', got {sources.get('unknown-git')!r}"
        )
    if sources.get("unknown-registry") != "deny":
        errors.append(
            f"DriveLabyrinth/deny.toml: [sources].unknown-registry must be 'deny', got {sources.get('unknown-registry')!r}"
        )

    return errors


def check_repo(root: Path) -> list[str]:
    errors: list[str] = []
    sibling_pins, sibling_errors = load_sibling_pins(root)
    errors.extend(sibling_errors)
    remote_revs, _local_siblings, pbx_errors = check_pbxproj(root, sibling_pins)
    errors.extend(pbx_errors)
    errors.extend(check_workflows(root, sibling_pins))
    errors.extend(check_package_resolved(root, remote_revs))
    errors.extend(check_swift_manifests(root, sibling_pins))
    errors.extend(check_cargo_toml(root, sibling_pins))
    errors.extend(check_cargo_lock(root))
    errors.extend(check_deny_toml(root))
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parents[1],
        help="Repository root directory (defaults to parent of script/)",
    )
    args = parser.parse_args()
    root = args.root.resolve()

    errors = check_repo(root)
    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1

    print(
        "PASS: All sibling pins, Xcode, SwiftPM, Cargo, Cargo.lock, workflow, and deny.toml provenance checks succeeded."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
