#!/usr/bin/env python3
"""Verify and inspect release archives for the Ports manifest builder.

Usage: --asset 'https://...=sha256hex' (repeatable). Downloads are held only in
memory. The cache stores paths, ELF candidates, and embedded recomplauncher.json
profiles for both zip and compressed-tar assets.
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
import tarfile
import urllib.request
import zipfile
from pathlib import Path

BASE = Path("/home/carter/.opencode/plan/port_manifest_build")
MAX_ASSET_BYTES = 256 * 1024 * 1024


def clean_name(name: str) -> str:
    return name.replace("\\", "/").removeprefix("./")


def common_top(names: list[str]) -> str | None:
    meaningful = [n for n in names if n and not n.startswith("__MACOSX/")]
    tops = {n.split("/", 1)[0] for n in meaningful if "/" in n}
    if len(tops) != 1:
        return None
    top = next(iter(tops)) + "/"
    return top if all(n == top.rstrip("/") or n.startswith(top) for n in meaningful) else None


def slim_name(name: str, top: str | None) -> str:
    return name[len(top):] if top and name.startswith(top) else name


def read_json_bytes(data: bytes):
    try:
        value = json.loads(data.decode("utf-8-sig"))
        return value if isinstance(value, dict) else None
    except Exception:
        return None


def inspect_zip(data: bytes):
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        members = [m for m in archive.infolist() if not m.is_dir() and "__MACOSX/" not in m.filename]
        top = common_top([clean_name(m.filename) for m in members])
        entries = []
        executables = []
        profile = None
        for member in members:
            path = slim_name(clean_name(member.filename), top)
            if not path:
                continue
            mode_exec = bool((member.external_attr >> 16) & 0o111)
            entries.append({"path": path, "size": member.file_size, "x": mode_exec})
            basename = os.path.basename(path)
            if path.lower() == "recomplauncher.json" and profile is None:
                profile = read_json_bytes(archive.read(member))
            # Only read a small prefix from plausible native executables.
            if member.file_size >= 40000 and not basename.lower().endswith((".so", ".dll", ".a", ".lib")) and ".so." not in basename.lower():
                if mode_exec or "." not in basename or basename == "AppRun":
                    with archive.open(member) as source:
                        if source.read(4) == b"\x7fELF":
                            executables.append(path)
        return top, entries, executables, profile


def inspect_tar(data: bytes):
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:*") as archive:
        members = [m for m in archive.getmembers() if m.isfile()]
        top = common_top([clean_name(m.name) for m in members])
        entries = []
        executables = []
        profile = None
        for member in members:
            path = slim_name(clean_name(member.name), top)
            if not path:
                continue
            mode_exec = bool(member.mode & 0o111)
            entries.append({"path": path, "size": member.size, "x": mode_exec})
            basename = os.path.basename(path)
            if path.lower() == "recomplauncher.json" and profile is None:
                source = archive.extractfile(member)
                profile = read_json_bytes(source.read() if source else b"")
            if member.size >= 40000 and not basename.lower().endswith((".so", ".dll", ".a", ".lib")) and ".so." not in basename.lower():
                if mode_exec or "." not in basename or basename == "AppRun":
                    source = archive.extractfile(member)
                    if source and source.read(4) == b"\x7fELF":
                        executables.append(path)
        return top, entries, executables, profile


def scan(url: str, expected_sha256: str):
    request = urllib.request.Request(url, headers={"User-Agent": "kyodai-port-manifest-builder/1.0"})
    with urllib.request.urlopen(request, timeout=180) as response:
        data = response.read(MAX_ASSET_BYTES + 1)
    if len(data) > MAX_ASSET_BYTES:
        raise ValueError(f"asset exceeds {MAX_ASSET_BYTES} bytes")
    actual = hashlib.sha256(data).hexdigest()
    if actual.lower() != expected_sha256.lower():
        raise ValueError(f"SHA-256 mismatch: expected {expected_sha256}, got {actual}")
    lower = url.lower()
    if lower.endswith(".zip"):
        top, entries, executables, profile = inspect_zip(data)
        archive_type = "zip"
    elif lower.endswith((".tar.gz", ".tgz", ".tar.xz", ".tar.bz2", ".tar.zst")):
        top, entries, executables, profile = inspect_tar(data)
        archive_type = "tar.gz"
    else:
        raise ValueError("scanner supports zip and compressed-tar assets")
    return {
        "size": len(data),
        "sha256": actual,
        "single_top": top,
        "entry_count": len(entries),
        "entries": entries,
        "executables": executables,
        "recomplauncher_json": profile,
        "type": archive_type,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache-dir", type=Path, default=BASE)
    parser.add_argument("--asset", action="append", default=[], help="URL=expected_sha256; repeatable")
    args = parser.parse_args()
    if not args.asset:
        parser.error("provide at least one --asset URL=sha256")
    output = args.cache_dir / "archive_scan_results.json"
    records = json.loads(output.read_text()) if output.exists() else {}
    for spec in args.asset:
        url, separator, expected = spec.rpartition("=")
        if not separator or not url or len(expected) != 64:
            parser.error(f"invalid --asset (expected URL=64-char-sha256): {spec}")
        print(f"Scanning {url}", flush=True)
        result = scan(url, expected)
        records[url.lower()] = result
        print(json.dumps({
            "sha256_verified": True,
            "entries": result["entry_count"],
            "executables": result["executables"][:10],
            "embedded_profile": bool(result["recomplauncher_json"]),
        }))
    temporary = output.with_suffix(".json.tmp")
    temporary.write_text(json.dumps(records, ensure_ascii=False, separators=(",", ":")) + "\n")
    temporary.replace(output)


if __name__ == "__main__":
    main()
