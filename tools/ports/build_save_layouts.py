#!/usr/bin/env python3
"""Generate data/port_save_layouts.json from cached upstream port metadata.

This is intentionally a generator, not a per-port hand-authored override file.
It reuses the exact release profile sources used by build_manifest_v2.py:
embedded recomplauncher.json, tag-matched RL profiles, and Quiver profiles.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
from collections import Counter
from pathlib import Path

BASE = Path("/home/carter/.opencode/plan/port_manifest_build")
OUT = Path("data/port_save_layouts.json")


def emulator_tag(port_id: str, os_name: str) -> str:
    # Isolate formats by OS by default. The tag intentionally excludes paths so
    # upstream path migrations retain their position-indexed sync history.
    return "port-" + hashlib.sha256(f"{port_id}:{os_name}".encode("utf-8")).hexdigest()[:16]


def is_dict(value) -> bool:
    return isinstance(value, dict)


def path_candidate(path, root=None, os_list=None, if_path=None, kind=None) -> dict | None:
    if not isinstance(path, str) or not path:
        return None
    # No absolute paths, traversal, NULs, or Windows drive-qualified paths.
    if path.startswith(("/", "\\")) or "\x00" in path or ".." in path.replace("\\", "/").split("/") or ":" in path:
        return None
    return {
        "path": path,
        "root": root,
        "os": os_list or [],
        "if": if_path or "",
        "kind": kind or "save",
    }


def normalize_locations(raw_locations, inherited_root=None, inherited_kind=None):
    out = []
    if not isinstance(raw_locations, list):
        return out
    for loc in raw_locations:
        if not is_dict(loc):
            continue
        candidate = path_candidate(
            loc.get("path"),
            loc.get("root", inherited_root),
            loc.get("os"),
            loc.get("if"),
            loc.get("kind", inherited_kind),
        )
        if candidate:
            out.append(candidate)
    return out


def normalize_saves_value(raw):
    """Return ordered logical entries; each entry has ordered alternatives."""
    if isinstance(raw, str):
        raw = [raw]
    if not isinstance(raw, list):
        raw = [raw]
    entries = []
    for item in raw:
        if isinstance(item, str):
            candidate = path_candidate(item)
            if candidate:
                entries.append({"alternatives": [candidate]})
            continue
        if not is_dict(item):
            continue
        if isinstance(item.get("locations"), list):
            alternatives = normalize_locations(item["locations"], item.get("root"), item.get("kind"))
            if alternatives:
                entries.append({"alternatives": alternatives})
            continue
        # Single {path, if} entry or a saves-specific root object.
        candidate = path_candidate(item.get("path"), item.get("root"), item.get("os"), item.get("if"), item.get("kind"))
        if candidate:
            entries.append({"alternatives": [candidate]})
    return entries


def load_sources(base: Path):
    raw = json.loads((base / "raw_snapshots.json").read_text())
    quiver_setup = json.loads((base / "quiver_setup_files.json").read_text())
    zip_scans_raw = json.loads((base / "zip_scan_results.json").read_text())
    zip_scans = {str(url).lower(): scan for url, scan in zip_scans_raw.items()}
    archive_scans = json.loads((base / "archive_scan_results.json").read_text()) if (base / "archive_scan_results.json").exists() else {}
    rl_by_id = {}
    # Android catalog entries carry android_saves directly. Prefer the combined
    # RL entry when both snapshots contain the same project.
    for group in ("rl_android", "rl"):
        for entry in raw.get(group, []):
            if isinstance(entry, dict) and entry.get("id"):
                rl_by_id[entry["id"]] = entry
    q_by_slug = {e["slug"]: e for e in raw.get("quiver", []) if isinstance(e, dict) and e.get("slug")}
    return raw, rl_by_id, q_by_slug, quiver_setup, zip_scans, archive_scans


def rl_profile_for_build(rl_entry, tag):
    if not rl_entry:
        return None
    launcher = rl_entry.get("launcher")
    if isinstance(launcher, dict) and rl_entry.get("launcher_from", "release") == "release":
        if not tag or rl_entry.get("tag") == tag:
            return launcher
    ours = rl_entry.get("ours") or {}
    profile = ours.get("profile") if isinstance(ours, dict) else None
    if isinstance(profile, dict) and (not tag or ours.get("tag") == tag):
        return profile
    return None


def quiver_profile_for_build(q_entry, q_setup, tag):
    if not q_entry or not tag:
        return None
    # The original builder uses the selected verified release, which can be an
    # older stable pin while lastReleaseVersion points at a prerelease.
    verified_version = (q_entry.get("verified") or {}).get("version")
    if q_entry.get("lastReleaseVersion") != tag and verified_version != tag:
        return None
    slug = q_entry.get("slug")
    if slug and isinstance(q_setup.get(slug), dict):
        return q_setup[slug]
    profile = q_entry.get("profile")
    return profile if isinstance(profile, dict) else None


def embedded_profile_for_build(build, zip_scans, archive_scans):
    asset = build.get("asset") or {}
    url = str(asset.get("url", "")).lower()
    scan = zip_scans.get(url) or archive_scans.get(url)
    if isinstance(scan, dict) and isinstance(scan.get("recomplauncher_json"), dict):
        return scan["recomplauncher_json"]
    return None


def same_tag_embedded_profile(port, build, rl_entry, zip_scans, archive_scans):
    repo = str((rl_entry or {}).get("repo") or (port.get("links") or {}).get("source_repo_field") or "").lower()
    tag = str(build.get("release_tag", "")).lower()
    if not repo or not tag:
        return None
    needle = "github.com/" + repo + "/releases/download/" + tag + "/"
    for source in (zip_scans, archive_scans):
        for url, scan in source.items():
            if needle in url.lower() and isinstance(scan.get("recomplauncher_json"), dict):
                return scan["recomplauncher_json"]
    return None


def profile_for_build(port, build, rl_entry, q_entry, q_setup, zip_scans, archive_scans):
    plan_source = str(build.get("plan_source", ""))
    tag = str(build.get("release_tag", ""))
    if plan_source == "embedded_release_manifest":
        return embedded_profile_for_build(build, zip_scans, archive_scans)
    if plan_source == "embedded_release_manifest_same_tag":
        return same_tag_embedded_profile(port, build, rl_entry, zip_scans, archive_scans)
    if plan_source in ("primary_catalog_release_manifest", "catalog_curated_profile_pinned_tag", "catalog_fallback_profile"):
        return rl_profile_for_build(rl_entry, tag)
    if plan_source in ("secondary_catalog_cached_profile_same_tag", "native_gui_setup"):
        return quiver_profile_for_build(q_entry, q_setup, tag)
    return None


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", type=Path, default=BASE)
    parser.add_argument("--manifest", type=Path, default=Path("data/ports_manifest.json"))
    parser.add_argument("--output", type=Path, default=OUT)
    args = parser.parse_args()
    if not args.cache.is_dir():
        parser.error(f"cache directory not found: {args.cache}")

    _, rl_by_id, q_by_slug, q_setup, zip_scans, archive_scans = load_sources(args.cache)
    manifest = json.loads(args.manifest.read_text())
    ports_out = {}
    stats = Counter()
    skipped = Counter()

    for port in manifest.get("ports", []):
        port_id = str(port.get("id", ""))
        # Generated IDs carry a source prefix. Neutral catalog refs retain the
        # exact source IDs without depending on launcher-page URLs.
        source_id = port_id[2:] if port_id.startswith(("p_", "q_")) else port_id
        refs = port.get("catalog_refs") or {}
        primary_id = str(refs.get("primary") or source_id)
        secondary_id = str(refs.get("secondary") or source_id)
        rl_entry = rl_by_id.get(primary_id) or rl_by_id.get(primary_id.replace("_", "-"))
        q_entry = q_by_slug.get(secondary_id) or q_by_slug.get(secondary_id.replace("_", "-"))
        layouts = []
        for build in port.get("builds", []):
            profile = profile_for_build(port, build, rl_entry, q_entry, q_setup, zip_scans, archive_scans)
            os_name = str(build.get("os", ""))
            profile_source = str(build.get("plan_source") or "")
            if os_name == "android":
                # Android APKs have no desktop plan_source. Their save layout is
                # declared on the catalog entry (or its matched launcher profile).
                raw_saves = rl_entry.get("android_saves") if rl_entry else None
                if raw_saves is None and isinstance(profile, dict):
                    raw_saves = profile.get("android_saves")
                if raw_saves is not None:
                    profile_source = "primary_catalog_android_saves"
            else:
                if not isinstance(profile, dict):
                    skipped["no_profile"] += 1
                    continue
                raw_saves = profile.get("saves")
            entries = normalize_saves_value(raw_saves)
            if not entries:
                skipped["no_declared_saves"] += 1
                continue
            layouts.append({
                "os": os_name,
                "arch": str(build.get("arch", "x86_64")),
                "release_tag": str(build.get("release_tag", "")),
                "profile_source": profile_source,
                "emulator": emulator_tag(port_id, os_name),
                "android_saves_shared": bool(rl_entry.get("android_saves_shared", False)) if os_name == "android" and rl_entry else False,
                "entries": entries,
            })
            stats["layouts"] += 1
            stats["entries"] += len(entries)
            stats["alternatives"] += sum(len(e["alternatives"]) for e in entries)
        if layouts:
            ports_out[port_id] = {"layouts": layouts}
            stats["ports"] += 1

    output = {
        "schema_version": 1,
        "name": "Kyodai Generated Port Save Layouts",
        "description": "Ordered save/layout entries extracted from upstream port profiles. Settings are excluded from cloud sync by default.",
        "ports": ports_out,
        "stats": dict(stats),
        "skipped": dict(skipped),
    }
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(output, ensure_ascii=False, separators=(",", ":")) + "\n")
    print(json.dumps({"ports_with_layouts": stats["ports"], "layouts": stats["layouts"], "entries": stats["entries"], "alternatives": stats["alternatives"], "skipped": dict(skipped)}, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
