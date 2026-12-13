#!/usr/bin/env python3
"""Drop orphan connection keys from Hermes Desktop's state on the Mac.

Why this exists
---------------
Desktop derives one backend ownership id per connection it remembers:
``sshOwnershipKey(profile) = sha256(installationId + connectionScopeKey(profile))``
(electron-main.mjs), and each ownership gets its own remote
``hermes serve --isolated`` on the SSH host. Deleting a connection in the UI
rewrites ``connections.json`` but leaves the id in ``active-profile.json``
(``connectionProfiles``); the app then keeps resurrecting a backend for a
connection that no longer exists.

Measured 07/12/2026: 3 SSH entries removed from ``connections.json`` still gave
4 backends on tower (ownership 06e267c9, aa562e66, 5bbe7407, f93a1a95), because
``active-profile.json`` still named tower-lan, tower-tun and towerlocal-2.

This script only removes ids that are absent from ``connections.json``: a
connection added through the UI is written to both files at once, so it is never
touched, and the script is a no-op when everything is consistent.

Usage: prune.py [--dry-run]
"""

from __future__ import annotations

import json
import os
import sys

BASE = os.path.expanduser("~/Library/Application Support/Hermes")
# Two stores coexist since the registry moved to $HERMES_HOME (measured
# 12/12/2026): the live one the app writes today, and the legacy userData file it
# imported once (`importedFrom` in the registry). Liveness is the union of both.
CONNECTIONS = [
    os.path.expanduser("~/.hermes/gateway-connections.json"),
    os.path.join(BASE, "connections.json"),
]
PROFILES = [
    os.path.expanduser("~/.hermes/active-profile.json"),
    os.path.join(BASE, "active-profile.json"),
]
DRY = "--dry-run" in sys.argv


def load(path: str) -> dict | None:
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return None


def main() -> int:
    documents = [doc for doc in (load(path) for path in CONNECTIONS) if isinstance(doc, dict)]
    if not documents:
        return 0
    live = {
        entry.get("id")
        for doc in documents
        for entry in doc.get("connections") or []
        if isinstance(entry, dict)
    }
    stale: dict[str, list[str]] = {}
    for path in PROFILES:
        profiles = load(path)
        if not isinstance(profiles, dict):
            continue
        mapping = profiles.get("connectionProfiles")
        if not isinstance(mapping, dict):
            continue
        orphans = sorted(key for key in mapping if key not in live)
        if orphans:
            stale[path] = orphans
    if not stale:
        return 0
    if DRY:
        print(f"hermes-connections: would drop {stale}")
        return 0
    for path, orphans in stale.items():
        profiles = load(path)
        mapping = (profiles or {}).get("connectionProfiles")
        if not isinstance(mapping, dict):
            continue
        for key in orphans:
            mapping.pop(key)
        temporary = path + ".tmp"
        with open(temporary, "w", encoding="utf-8") as handle:
            json.dump(profiles, handle, indent=2)
        os.chmod(temporary, 0o600)
        os.replace(temporary, path)
        print(f"hermes-connections: dropped orphan connection profiles {orphans} from {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
