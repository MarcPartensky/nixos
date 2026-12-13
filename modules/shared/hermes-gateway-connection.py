#!/usr/bin/env python3
"""Seed the Hermes Desktop gateway registry with ONE named gateway, idempotently.

Why this exists
---------------
Desktop keeps its gateway list in ``$HERMES_HOME/gateway-connections.json`` (the
app reads and rewrites it; see ``createGatewayConnectionsStore`` in
``electron-main.mjs``). Marc wants every surface -- the Webapp, the desktop on
macOS, the desktop on tower, the phone -- logged into the *same* gateway,
reachable as ``https://hermes.intra.marcpartensky.com``, instead of a per-device
SSH tunnel that spawns its own ``hermes serve --isolated`` on tower.

The registry itself is app state (ids, timestamps, tokens), so it is NOT declared
as a file. This script only *edits in place*, at activation and at login:

* it never rewrites a file it cannot parse (a corrupt registry is left alone),
* it writes only when something actually changed (so it cannot fight the app),
* the remote entry is identified by its NORMALIZED URL, the same identity the
  app dedupes on, so re-running it is a no-op,
* with ``--prune`` it removes every OTHER connection (the legacy ``ssh`` entry
  to ``hermes@127.0.0.1`` first of all): the app opens one remote
  ``hermes serve --isolated`` per connection it remembers, so a leftover entry
  is a second agent and 300-500 MB on the host, and the window ends up on it
  instead of the gateway. ``--prune`` keeps ``local`` and the target URL only,
  and also drops the ``connectionProfiles`` keys of the removed ids: those keys
  survive a deletion and keep resurrecting the backend (measured on macOS,
  07/12/2026).

Entry shape (``normalizeConnectionInput``, kind ``remote``):
``{id, kind: "remote", label, url, authMode: "oauth"}``. ``authMode: "oauth"``
is the browser sign-in path: the gate on this gateway is engaged
(``webapp.public_url`` is set), and in gated mode the process session token is
NOT accepted, only the session cookie. Sign in once per device; the cookie
refreshes for 30 days.

Usage: hermes-gateway-connection.py --store PATH --url URL [--label NAME]
       [--id ID] [--auth-mode oauth|token] [--dry-run]
       [--prune] [--profiles PATH ...] [--extra PATH ...]

``--extra`` is a second registry the app may still consult (the legacy
``$XDG_CONFIG_HOME/Hermes/connections.json`` on Linux): it is pruned when it
exists and never created. ``--profiles`` is an ``active-profile.json`` whose
``connectionProfiles`` map names connection ids.
"""

from __future__ import annotations

import argparse
import json
import os
import tempfile
from pathlib import Path

LOCAL_ID = "local"
DEFAULT_LOCAL_LABEL = "This device"


def normalize_url(value: str) -> str:
    """Same normalization the app dedupes on: trimmed, no trailing slashes."""
    return (value or "").strip().rstrip("/")


def load(path: Path) -> tuple[dict, bool]:
    """(document, existed). A missing file gives a fresh v2 registry."""
    try:
        raw = path.read_text(encoding="utf-8-sig")
    except FileNotFoundError:
        return {"version": 2, "revision": 0, "connections": []}, False
    doc = json.loads(raw)
    if not isinstance(doc, dict) or not isinstance(doc.get("connections", []), list):
        raise ValueError("registry is not a v2 object")
    doc.setdefault("connections", [])
    return doc, True


def ensure(doc: dict, *, url: str, label: str, entry_id: str, auth_mode: str) -> bool:
    connections = doc["connections"]
    # The local entry is app-managed but mandatory; keep the app's own label.
    if not any(c.get("kind") == "local" for c in connections if isinstance(c, dict)):
        connections.insert(0, {"id": LOCAL_ID, "kind": "local", "label": DEFAULT_LOCAL_LABEL})
    target = normalize_url(url).lower()
    match = next(
        (
            c
            for c in connections
            if isinstance(c, dict)
            and c.get("kind") in ("remote", "cloud")
            and normalize_url(str(c.get("url", ""))).lower() == target
        ),
        None,
    )
    if match is None:
        # An id collision with another connection would confuse the app's
        # active-profile map: pick a free one.
        taken = {c.get("id") for c in connections if isinstance(c, dict)}
        while entry_id in taken:
            entry_id += "-2"
        match = {"id": entry_id, "kind": "remote", "label": label,
                 "url": normalize_url(url), "authMode": auth_mode}
        connections.append(match)
    wanted = {"label": label, "url": normalize_url(url), "authMode": auth_mode}
    changed = False
    for key, value in wanted.items():
        if match.get(key) != value:
            match[key] = value
            changed = True
    for key, value in (("primary", match["id"]), ("launchMode", "primary")):
        if doc.get(key) != value:
            doc[key] = value
            changed = True
    return changed


def store(path: Path, doc: dict, *, existed: bool) -> None:
    revision = doc.get("revision")
    doc["revision"] = (revision if isinstance(revision, int) else 0) + 1
    if not existed:
        path.parent.mkdir(parents=True, exist_ok=True)
    handle, temporary = tempfile.mkstemp(dir=str(path.parent), prefix=f".{path.name}.", suffix=".tmp")
    try:
        with os.fdopen(handle, "w", encoding="utf-8") as out:
            json.dump(doc, out, indent=2)
            out.write("\n")
        os.chmod(temporary, 0o600)
        os.replace(temporary, path)
    except BaseException:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise


def prune_foreign(doc: dict, *, url: str) -> list[str]:
    """Drop every connection that is neither ``local`` nor the target URL.

    Returns the removed ids. The app spawns one remote ``hermes serve
    --isolated`` per connection it remembers, so anything else here is a second
    agent (and the window may sit on it instead of the gateway).
    """
    target = normalize_url(url).lower()
    kept: list = []
    removed: list[str] = []
    for entry in doc["connections"]:
        if not isinstance(entry, dict):
            continue
        same = (
            entry.get("kind") in ("remote", "cloud")
            and normalize_url(str(entry.get("url", ""))).lower() == target
        )
        if entry.get("kind") == "local" or same:
            kept.append(entry)
        else:
            removed.append(str(entry.get("id", "")))
    if removed:
        doc["connections"] = kept
        # A pointer left on a dead id makes the app look for a connection that
        # no longer exists; the caller re-points primary at the target.
        for key in ("lastUsed",):
            if str(doc.get(key, "")) in removed:
                doc[key] = ""
    return removed


def prune_profiles(path: Path, live_ids: set[str], *, dry_run: bool = False) -> list[str]:
    """Drop ``connectionProfiles`` keys that no live connection answers to.

    Those keys survive a deletion on the app side and keep resurrecting the
    backend of a connection that is gone (measured on macOS, 07/12/2026).
    """
    try:
        raw = path.read_text(encoding="utf-8-sig")
    except FileNotFoundError:
        return []
    try:
        doc = json.loads(raw)
    except ValueError:
        return []
    if not isinstance(doc, dict):
        return []
    mapping = doc.get("connectionProfiles")
    if not isinstance(mapping, dict):
        return []
    orphans = sorted(str(key) for key in mapping if str(key) not in live_ids)
    if not orphans or dry_run:
        return orphans
    for key in list(mapping):
        if str(key) not in live_ids:
            mapping.pop(key, None)
    handle, temporary = tempfile.mkstemp(dir=str(path.parent), prefix=f".{path.name}.", suffix=".tmp")
    try:
        with os.fdopen(handle, "w", encoding="utf-8") as out:
            json.dump(doc, out, indent=2)
            out.write("\n")
        os.chmod(temporary, 0o600)
        os.replace(temporary, path)
    except BaseException:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise
    return orphans


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--store", required=True)
    parser.add_argument("--url", required=True)
    parser.add_argument("--label", default="tower")
    parser.add_argument("--id", default="hermes-intra")
    parser.add_argument("--auth-mode", default="oauth", choices=("oauth", "token"))
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument(
        "--prune",
        action="store_true",
        help="remove every connection that is not `local` or --url, and the "
             "connectionProfiles keys of the removed ids",
    )
    parser.add_argument(
        "--profiles",
        action="append",
        default=[],
        metavar="PATH",
        help="active-profile.json to clean (repeatable, missing files are skipped)",
    )
    parser.add_argument(
        "--extra",
        action="append",
        default=[],
        metavar="PATH",
        help="second registry to prune when it exists (repeatable, never created)",
    )
    args = parser.parse_args()

    path = Path(os.path.expanduser(args.store))
    try:
        doc, existed = load(path)
    except (OSError, ValueError) as error:
        # Never clobber a registry the app owns but we cannot read: the app
        # quarantines a corrupt file itself, and a bad rewrite would lose
        # every connection marc created in the UI.
        print(f"hermes-connection: {path} unreadable ({error}); left untouched")
        return 1
    changed = ensure(doc, url=args.url, label=args.label, entry_id=args.id, auth_mode=args.auth_mode)
    removed: list[str] = []
    extras: list[tuple[Path, dict, bool, list[str]]] = []
    if args.prune:
        removed = prune_foreign(doc, url=args.url)
        for raw_path in args.extra:
            extra_path = Path(os.path.expanduser(raw_path))
            if extra_path == path:
                continue
            try:
                extra_doc, extra_existed = load(extra_path)
            except (OSError, ValueError):
                print(f"hermes-connection: {extra_path} unreadable; left untouched")
                continue
            if not extra_existed:
                continue
            extra_changed = ensure(
                extra_doc,
                url=args.url,
                label=args.label,
                entry_id=args.id,
                auth_mode=args.auth_mode,
            )
            extra_removed = prune_foreign(extra_doc, url=args.url)
            if extra_removed or extra_changed:
                extras.append((extra_path, extra_doc, extra_existed, extra_removed))
                removed.extend(extra_removed)
    live_ids = {str(c.get("id", "")) for c in doc["connections"] if isinstance(c, dict)}
    orphan_profiles: list[tuple[Path, list[str]]] = []
    if args.prune and args.profiles:
        for raw_path in args.profiles:
            profile_path = Path(os.path.expanduser(raw_path))
            orphans = prune_profiles(profile_path, live_ids, dry_run=args.dry_run)
            if orphans:
                orphan_profiles.append((profile_path, orphans))
    if not changed and not removed and not orphan_profiles:
        print(f"hermes-connection: {path} already names {args.url} as primary")
        return 0
    if args.dry_run:
        print(f"hermes-connection: would set {args.url} as primary in {path}")
        if removed:
            print(f"hermes-connection: would drop connections {sorted(removed)}")
        for profile_path, orphans in orphan_profiles:
            print(f"hermes-connection: would drop orphan profiles {orphans} from {profile_path}")
        return 0
    store(path, doc, existed=existed)
    for extra_path, extra_doc, extra_existed, extra_removed in extras:
        store(extra_path, extra_doc, existed=extra_existed)
        print(f"hermes-connection: dropped connections {sorted(extra_removed)} from {extra_path}")
    if removed:
        print(f"hermes-connection: dropped connections {sorted(set(removed))} from {path}")
    print(f"hermes-connection: {args.url} is now the primary gateway in {path}")
    return 0



if __name__ == "__main__":
    raise SystemExit(main())
