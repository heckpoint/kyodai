# Ports validation

Run from the repository root with Godot 4.7+.

## Pure helpers

```sh
godot --headless --path . --script res://tools/ports/test_port_support.gd
```

Covers N64 byte-order normalization, hash/CRC/ID matching, JSON-null handling,
launch argument substitution, executable resolution, and staged copies.

## Real RomM catalog

A successful **Full Sync** populates top-level, per-file, and archive-member
hashes directly from RomM. Hash metadata is never populated by a separate
backfill or by opening Ports. The Ports page only shows builds compatible with
the current OS/architecture and a matching synced ROM.

```sh
godot --headless --path . res://tools/ports/test_port_catalog.tscn
```

The catalog test uses in-memory fixtures for strict accept/reject checks and
does not alter library rows.

## Shared views

```sh
godot --headless --path . res://tools/ports/test_library_views.tscn
```

Opens the real main scene and checks Library/Favorites/Ports toolbar chrome,
A–Z allocation, default setup tiers, and platform-signal ownership.

## Majora's Mask Recompiled (Linux)

After a full sync that includes the USA Majora's Mask N64 ROM:

```sh
godot --headless --path . res://tools/ports/test_port_install.tscn
```

Verifies the pinned release install, nested archive extraction, ROM SHA-1,
`mm.n64.us.1.0.z64` delivery, `portable.txt`, and launch arguments. To also
start the real game for 12 seconds and check local session state:

```sh
godot --headless --path . res://tools/ports/test_port_install.tscn -- --launch-port
```

The test closes the child process afterward. It does not upload saves or write
RomM `now_playing` state. Android APK installation requires separate on-device
validation.
