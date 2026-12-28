#!/usr/bin/env python3
"""Fetch targeted release metadata into the offline Ports manifest cache.

Quiver details/releases and the optional /setup-file profile are cached by app
slug. Official GitHub stable-release assets are cached by repository. The
manifest builder treats these as additional verified sources, never as runtime
network dependencies.
"""

from __future__ import annotations

import argparse
import json
import urllib.request
from pathlib import Path

BASE = Path("/home/carter/.opencode/plan/port_manifest_build")
HEADERS = {"User-Agent": "kyodai-port-manifest-builder/1.0", "Accept": "application/vnd.github+json"}


def get_json(url: str):
    request = urllib.request.Request(url, headers=HEADERS)
    with urllib.request.urlopen(request, timeout=60) as response:
        return json.load(response)


def read_json(path: Path, fallback):
    if not path.exists():
        return fallback
    return json.loads(path.read_text())


def write_json(path: Path, value) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(value, ensure_ascii=False, separators=(",", ":")) + "\n")
    temporary.replace(path)


def cache_github(cache: Path, repositories: list[str]) -> None:
    if not repositories:
        return
    path = cache / "github_release_candidates.json"
    records = read_json(path, {})
    for repo in repositories:
        releases = get_json(f"https://api.github.com/repos/{repo}/releases?per_page=30")
        release = next((r for r in releases if not r.get("draft") and not r.get("prerelease")), None)
        if release is None:
            print(f"{repo}: no stable release; existing cache left unchanged")
            continue
        assets = []
        for asset in release.get("assets", []):
            digest = str(asset.get("digest") or "")
            assets.append({
                "name": asset.get("name"),
                "url": asset.get("browser_download_url"),
                "size": asset.get("size"),
                "sha256": digest.removeprefix("sha256:") if digest.startswith("sha256:") else "",
            })
        records[repo.lower()] = {
            "repository": repo,
            "release_tag": release.get("tag_name"),
            "published_at": release.get("published_at"),
            "assets": assets,
        }
        print(f"{repo}: cached {release.get('tag_name')} with {len(assets)} assets")
    write_json(path, records)


def cache_quiver(cache: Path, slugs: list[str]) -> None:
    if not slugs:
        return
    details_path = cache / "quiver_details.json"
    releases_path = cache / "quiver_releases.json"
    setup_path = cache / "quiver_setup_files.json"
    details = read_json(details_path, {})
    releases = read_json(releases_path, {})
    setup_files = read_json(setup_path, {})
    for slug in slugs:
        details[slug] = get_json(f"https://api.quiverlauncher.com/api/v1/apps/{slug}")
        release_payload = get_json(f"https://api.quiverlauncher.com/api/v1/apps/{slug}/releases")
        releases[slug] = release_payload.get("items", []) if isinstance(release_payload, dict) else release_payload
        try:
            setup = get_json(f"https://api.quiverlauncher.com/api/v1/apps/{slug}/setup-file")
            if isinstance(setup, dict) and isinstance(setup.get("text"), str):
                setup_files[slug] = json.loads(setup["text"])
            elif isinstance(setup, dict):
                setup_files[slug] = setup
            print(f"{slug}: cached details, {len(releases[slug])} releases, and setup-file")
        except Exception as error:
            # setupFiles embedded in the app payload remain usable without the
            # optional custom profile. Do not erase an existing cached profile.
            print(f"{slug}: cached details and {len(releases[slug])} releases; setup-file unavailable ({error})")
    write_json(details_path, details)
    write_json(releases_path, releases)
    write_json(setup_path, setup_files)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache-dir", type=Path, default=BASE)
    parser.add_argument("--repo", action="append", default=[], help="GitHub owner/repository; repeatable")
    parser.add_argument("--quiver-slug", action="append", default=[], help="Quiver app slug; repeatable")
    args = parser.parse_args()
    if not args.repo and not args.quiver_slug:
        parser.error("provide at least one --repo or --quiver-slug")
    cache_github(args.cache_dir, args.repo)
    cache_quiver(args.cache_dir, args.quiver_slug)


if __name__ == "__main__":
    main()
