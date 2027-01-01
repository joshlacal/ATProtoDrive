#!/usr/bin/env python3
"""Validate stitch/prototypes/manifest.json against checked-in Swift sources and PNG assets."""

from __future__ import annotations

import argparse
import json
import re
import struct
import sys
from pathlib import Path

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
DECL_PATTERN_TEMPLATE = r"(?m)^\s*(?:(?:public|internal|private|fileprivate|open|final|indirect)\s+)*(?:struct|class|actor|enum|typealias)\s+{name}\b"
VALID_SURFACE_CATEGORIES = frozenset(
    {"core", "lens", "studio", "stage", "settings", "overlay"}
)
COVERAGE_RE = re.compile(r"^(\d+)/(\d+)$")


def read_png_size(path: Path) -> tuple[int, int]:
    data = path.read_bytes()
    if len(data) < 24 or data[:8] != PNG_SIGNATURE or data[12:16] != b"IHDR":
        raise ValueError(f"not a valid PNG file: {path}")
    width, height = struct.unpack(">II", data[16:24])
    return width, height


def validate_dimension_obj(
    obj: object, label: str, errors: list[str]
) -> tuple[int, int] | None:
    if not isinstance(obj, dict):
        errors.append(f"{label}: expected object with integer width and height")
        return None
    w, h = obj.get("width"), obj.get("height")
    if not (
        isinstance(w, int)
        and not isinstance(w, bool)
        and w > 0
        and isinstance(h, int)
        and not isinstance(h, bool)
        and h > 0
    ):
        errors.append(
            f"{label}: width and height must be positive integers (got {obj!r})"
        )
        return None
    return w, h


def validate_manifest(repo_root: Path, manifest_path: Path) -> list[str]:
    errors: list[str] = []

    if not manifest_path.is_file():
        return [f"manifest not found: {manifest_path}"]

    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        return [f"invalid JSON in {manifest_path}: {exc}"]

    design_system = manifest.get("designSystem")
    if not isinstance(design_system, str) or not (repo_root / design_system).is_file():
        errors.append(f"designSystem file not found: {design_system!r}")

    validate_dimension_obj(manifest.get("designDimensions"), "designDimensions", errors)
    rendered_default = validate_dimension_obj(
        manifest.get("renderedImageSize"), "renderedImageSize", errors
    )

    screens = manifest.get("screens")
    if not isinstance(screens, list) or not screens:
        errors.append("screens must be a non-empty list")
        return errors

    seen_slugs: set[str] = set()
    seen_core_views: set[str] = set()
    for idx, entry in enumerate(screens):
        prefix = f"screens[{idx}]"
        if not isinstance(entry, dict):
            errors.append(f"{prefix}: expected JSON object")
            continue

        slug = entry.get("slug")
        if not isinstance(slug, str) or not slug:
            errors.append(f"{prefix}: missing non-empty slug")
        elif slug in seen_slugs:
            errors.append(f"{prefix}: duplicate slug {slug!r}")
        else:
            seen_slugs.add(slug)
            prefix = f"screens[{slug}]"

        surface_category = entry.get("surfaceCategory")
        if (
            not isinstance(surface_category, str)
            or surface_category not in VALID_SURFACE_CATEGORIES
        ):
            errors.append(
                f"{prefix}: surfaceCategory must be one of "
                f"{sorted(VALID_SURFACE_CATEGORIES)} (got {surface_category!r})"
            )

        tracked_core_view = entry.get("trackedCoreView")
        if tracked_core_view is not None:
            if not isinstance(tracked_core_view, str) or not tracked_core_view.strip():
                errors.append(
                    f"{prefix}: trackedCoreView must be null or a non-empty string "
                    f"(got {tracked_core_view!r})"
                )
            elif tracked_core_view in seen_core_views:
                errors.append(
                    f"{prefix}: duplicate trackedCoreView {tracked_core_view!r}"
                )
            else:
                seen_core_views.add(tracked_core_view)

        for required_field in ("swiftSourceCommit", "route", "stitchUrl"):
            val = entry.get(required_field)
            if not isinstance(val, str) or not val.strip():
                errors.append(f"{prefix}: missing non-empty {required_field}")

        source_rel = entry.get("sourceFile")
        view_name = entry.get("view")
        if not isinstance(source_rel, str) or not source_rel:
            errors.append(f"{prefix}: missing sourceFile")
        else:
            source_path = repo_root / source_rel
            if not source_path.is_file():
                errors.append(f"{prefix}: sourceFile does not exist: {source_rel}")
            elif not isinstance(view_name, str) or not view_name:
                errors.append(f"{prefix}: missing view name")
            else:
                source_text = source_path.read_text(encoding="utf-8")
                pattern = DECL_PATTERN_TEMPLATE.format(name=re.escape(view_name))
                if not re.search(pattern, source_text):
                    errors.append(
                        f"{prefix}: declared view {view_name!r} not found in {source_rel}"
                    )

        html_rel = entry.get("html")
        if not isinstance(html_rel, str) or not html_rel:
            errors.append(f"{prefix}: missing html path")
        else:
            html_path = repo_root / html_rel
            if not html_path.is_file() or html_path.stat().st_size == 0:
                errors.append(f"{prefix}: html file missing or empty: {html_rel}")

        png_rel = entry.get("png")
        expected_size = validate_dimension_obj(
            entry.get("imageSize"), f"{prefix}.imageSize", errors
        )
        if expected_size is None:
            expected_size = rendered_default

        if not isinstance(png_rel, str) or not png_rel:
            errors.append(f"{prefix}: missing png path")
        else:
            png_path = repo_root / png_rel
            if not png_path.is_file():
                errors.append(f"{prefix}: png file does not exist: {png_rel}")
            else:
                try:
                    actual_size = read_png_size(png_path)
                except ValueError as exc:
                    errors.append(f"{prefix}: {exc}")
                else:
                    if expected_size is not None and actual_size != expected_size:
                        errors.append(
                            f"{prefix}: PNG size {actual_size[0]}x{actual_size[1]} "
                            f"does not match recorded imageSize {expected_size[0]}x{expected_size[1]}"
                        )

    coverage = manifest.get("coreViewCoverage")
    if not isinstance(coverage, str) or not COVERAGE_RE.match(coverage):
        errors.append(
            f"coreViewCoverage must be '<covered>/<total>' (got {coverage!r})"
        )
    else:
        covered_str, total_str = COVERAGE_RE.match(coverage).groups()  # type: ignore[union-attr]
        covered, total = int(covered_str), int(total_str)
        if covered != len(seen_core_views):
            errors.append(
                f"coreViewCoverage claims {covered}/{total} but manifest has "
                f"{len(seen_core_views)} verified trackedCoreView entries"
            )
        if covered > total or total <= 0:
            errors.append(f"coreViewCoverage has invalid ratio: {coverage!r}")

    return errors


def main(argv: list[str] | None = None) -> int:
    repo_root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(
        description="Verify stitch/prototypes/manifest.json entries against repository sources and PNG dimensions."
    )
    parser.add_argument(
        "--manifest",
        type=Path,
        default=repo_root / "stitch/prototypes/manifest.json",
        help="Path to manifest.json (default: stitch/prototypes/manifest.json)",
    )
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=repo_root,
        help="Repository root directory",
    )
    args = parser.parse_args(argv)

    errors = validate_manifest(args.repo_root.resolve(), args.manifest.resolve())
    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1

    manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
    dd = manifest["designDimensions"]
    rs = manifest["renderedImageSize"]
    print(
        f"OK: verified {len(manifest['screens'])} prototype entries in "
        f"{args.manifest.relative_to(args.repo_root.resolve())} "
        f"(design {dd['width']}x{dd['height']}, rendered {rs['width']}x{rs['height']})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
