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

``--native-signin-env-file`` (oauth only): keep that sign-in declaratively.
A fresh Linux install has a correct registry but NO
``gateway-connection-tokens.json`` at all, and the app then loops on "you are
not signed in" although DNS/TLS to the intra gateway are fine (measured on
the laptop, 20/12/2026). When the token store holds no usable entry for this
connection id -- or only an expired access token whose refresh is refused --
the script runs the gateway's own native PKCE flow with the ``basic``
provider (authorize on ``--public-url``, password-login, code, token, one
refresh to register the rotation) and writes the resulting pair. The
authorize step MUST use the public host: the intra door 302s there without
setting the PKCE cookie, so the pending flow would lose its state. When a
valid entry exists the script does nothing: the app owns its sliding
refresh. Never copy another machine's token store instead: its refresh
rotates, and two apps sharing one refresh disconnect each other.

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
import base64
import hashlib
import http.cookiejar
import json
import os
import secrets
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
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


def ensure(doc: dict, *, url: str, label: str, entry_id: str, auth_mode: str,
           set_primary: bool = True, token: str = "") -> bool:
    connections = doc["connections"]
    # The local entry is app-managed but mandatory; keep the app's own label.
    if not any(c.get("kind") == "local" for c in connections if isinstance(c, dict)):
        connections.insert(0, {"id": LOCAL_ID, "kind": "local", "label": DEFAULT_LOCAL_LABEL})
    target = normalize_url(url).lower()
    created = False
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
        created = True
    wanted = {"label": label, "url": normalize_url(url), "authMode": auth_mode}
    if token:
        # Token-kind session tokens live on the registry entry itself, as a
        # secret envelope (the Desktop re-encrypts it on save when the OS
        # keychain is available; plain is accepted on read).
        wanted["token"] = {"encoding": "plain", "value": token}
    changed = created
    for key, value in wanted.items():
        if match.get(key) != value:
            match[key] = value
            changed = True
    if set_primary:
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


def prune_foreign(doc: dict, *, url: str, keep_urls: list[str] | None = None) -> list[str]:
    """Drop every connection that is neither ``local`` nor the target URL.

    Returns the removed ids. The app spawns one remote ``hermes serve
    --isolated`` per connection it remembers, so anything else here is a second
    agent (and the window may sit on it instead of the gateway).
    """
    targets = {normalize_url(url).lower()} | {
        normalize_url(u).lower() for u in (keep_urls or [])
    }
    kept: list = []
    removed: list[str] = []
    for entry in doc["connections"]:
        if not isinstance(entry, dict):
            continue
        same = (
            entry.get("kind") in ("remote", "cloud")
            and normalize_url(str(entry.get("url", ""))).lower() in targets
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


def load_token_env(path: Path) -> str:
    """Read HERMES_SERVE_TOKEN from a KEY=VALUE env file (never logged)."""
    for line in path.read_text().splitlines():
        line = line.strip()
        if line.startswith("HERMES_SERVE_TOKEN="):
            return line.split("=", 1)[1].strip().strip('"').strip("'")
    raise ValueError(f"{path} has no HERMES_SERVE_TOKEN")


def seed_token_store(store_path: Path, entry_id: str, token: str, url: str) -> None:
    """Write tokens[entry_id].accessToken in gateway-connection-tokens.json.

    The Desktop refuses to connect a token-auth machine until a token is
    saved for it (fleet-roster), so the registry entry alone is not enough.
    """
    if store_path.exists():
        doc = json.loads(store_path.read_text())
        if not isinstance(doc, dict):
            raise ValueError(f"{store_path} is not a JSON object")
    else:
        doc = {"version": 1, "revision": 0, "tokens": {}, "unbound": {}, "undecrypted": {}}
    tokens = doc.setdefault("tokens", {})
    entry = tokens.get(entry_id)
    if not isinstance(entry, dict):
        entry = {
            "refreshToken": "",
            "expiresAt": 4102444800000,
            "provider": "",
            "userId": "",
            "baseUrl": url,
        }
        tokens[entry_id] = entry
    entry["accessToken"] = token
    if isinstance(doc.get("revision"), int):
        doc["revision"] += 1
    store(store_path, doc, existed=store_path.exists())


def load_basic_auth_env(path: Path) -> tuple[str, str]:
    """(username, password) from a KEY=VALUE env file (never logged).

    Accepts the gateway's `HERMES_DASHBOARD_BASIC_AUTH_*` names (the merged
    `hermes_env` sops secret) and the bare `BASIC_AUTH_*` ones.
    """
    values: dict[str, str] = {}
    for line in path.read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            key, value = line.split("=", 1)
            values[key.strip()] = value.strip().strip('"').strip("'")
    for names in (
        ("HERMES_DASHBOARD_BASIC_AUTH_USERNAME", "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD"),
        ("BASIC_AUTH_USERNAME", "BASIC_AUTH_PASSWORD"),
    ):
        username, password = values.get(names[0], ""), values.get(names[1], "")
        if username and password:
            return username, password
    raise ValueError(f"{path} holds no basic-auth username/password")


def _native_request(opener, method: str, url: str, body: dict | None = None,
                    headers: dict | None = None) -> tuple[int, object]:
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(url, data=data, method=method, headers=headers or {})
    if body is not None:
        request.add_header("Content-Type", "application/json")
    try:
        with opener.open(request, timeout=20) as response:
            raw = response.read().decode(errors="replace")
            status = response.status
    except urllib.error.HTTPError as error:
        raw = error.read().decode(errors="replace")
        status = error.code
    try:
        return status, json.loads(raw) if raw else None
    except ValueError:
        return status, None


def write_native_entry(token_store: Path, entry_id: str, payload: dict,
                       *, base_url: str, user_id: str) -> None:
    """Store one native sign-in pair in gateway-connection-tokens.json."""
    if token_store.exists():
        doc = json.loads(token_store.read_text())
        if not isinstance(doc, dict):
            raise ValueError(f"{token_store} is not a JSON object")
    else:
        doc = {"version": 1, "revision": 0, "tokens": {}, "unbound": {}, "undecrypted": {}}
    tokens = doc.setdefault("tokens", {})
    if not isinstance(tokens, dict):
        raise ValueError(f"{token_store} has no tokens object")
    tokens[entry_id] = {
        "accessToken": payload["access_token"],
        "refreshToken": payload.get("refresh_token", ""),
        "expiresAt": int(payload["expires_at"]),
        "provider": payload.get("provider", "basic"),
        "userId": payload.get("user_id") or user_id,
        "baseUrl": normalize_url(base_url),
    }
    store(token_store, doc, existed=token_store.exists())


def native_signin(env_file: Path, *, public_url: str, gateway_url: str,
                  entry_id: str, token_store: Path, dry_run: bool = False) -> int:
    """Keep a native (basic provider) sign-in for this connection id.

    No-op when the token store already holds a live entry (the app rotates
    it itself); refreshes an expired one once; otherwise runs the gateway's
    native PKCE password flow and stores the fresh pair. Returns 0 on
    success/skip, 1 when the sign-in could not be established -- activation
    wraps the call in `|| true`, the next activation retries.
    """
    username = password = ""
    existing: dict = {}
    try:
        if token_store.exists():
            doc = json.loads(token_store.read_text())
            if isinstance(doc, dict) and isinstance(doc.get("tokens"), dict):
                entry = doc["tokens"].get(entry_id)
                if isinstance(entry, dict):
                    existing = entry
    except (OSError, ValueError):
        existing = {}
    expires_at = existing.get("expiresAt")
    if (existing.get("accessToken") and existing.get("refreshToken")
            and isinstance(expires_at, int) and expires_at > int(time.time()) + 60):
        print(f"hermes-connection: token store already signed in for {entry_id} "
              f"(provider {existing.get('provider', '?')})")
        return 0
    if dry_run:
        print(f"hermes-connection: would sign in natively for {entry_id} "
              f"via {normalize_url(public_url)}")
        return 0
    try:
        username, password = load_basic_auth_env(env_file)
    except (OSError, ValueError) as error:
        print(f"hermes-connection: native sign-in skipped ({error})")
        return 1
    jar = http.cookiejar.CookieJar()
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
    opener.addheaders = [("User-Agent", "hermes-gateway-connection")]
    public = normalize_url(public_url)
    gateway = normalize_url(gateway_url)
    try:
        # An expired access token with a live refresh: rotate it in place.
        refresh_old = existing.get("refreshToken") or ""
        if refresh_old:
            status, payload = _native_request(
                opener, "POST", f"{gateway}/auth/native/refresh",
                {"refresh_token": refresh_old,
                 "provider": existing.get("provider") or "basic"})
            if status == 200 and isinstance(payload, dict) and payload.get("access_token"):
                write_native_entry(token_store, entry_id, payload, base_url=gateway,
                                   user_id=str(existing.get("userId", username)))
                print(f"hermes-connection: refreshed native sign-in for {entry_id}")
                return 0
        verifier = secrets.token_urlsafe(48)
        challenge = base64.urlsafe_b64encode(
            hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
        state = secrets.token_urlsafe(24)
        query = urllib.parse.urlencode({
            "code_challenge": challenge,
            "code_challenge_method": "S256",
            "redirect_uri": "http://127.0.0.1:8765/callback",
            "state": state,
            "provider": "basic",
        })
        status, _ = _native_request(opener, "GET", f"{public}/auth/native/authorize?{query}")
        if status != 200:
            print(f"hermes-connection: native authorize returned HTTP {status}")
            return 1
        status, payload = _native_request(
            opener, "POST", f"{public}/auth/password-login",
            {"provider": "basic", "username": username, "password": password})
        if status != 200 or not isinstance(payload, dict) or not payload.get("next"):
            print(f"hermes-connection: password-login returned HTTP {status}")
            return 1
        params = urllib.parse.parse_qs(urllib.parse.urlparse(payload["next"]).query)
        code = params.get("code", [""])[0]
        if not code or params.get("state", [""])[0] != state:
            print("hermes-connection: native callback missing code/state")
            return 1
        status, payload = _native_request(
            opener, "POST", f"{gateway}/auth/native/token",
            {"code": code, "code_verifier": verifier})
        if status != 200 or not isinstance(payload, dict) or not payload.get("access_token"):
            print(f"hermes-connection: native token exchange returned HTTP {status}")
            return 1
        # The bearer must work alone on the intra door, and one refresh
        # registers the rotation with the gateway before the app sees it.
        status, me = _native_request(
            opener, "GET", f"{gateway}/api/auth/me",
            headers={"Authorization": f"Bearer {payload['access_token']}"})
        if status != 200:
            print(f"hermes-connection: native bearer refused by {gateway} (HTTP {status})")
            return 1
        user_id = str(me.get("user_id", username)) if isinstance(me, dict) else username
        if payload.get("refresh_token"):
            status, refreshed = _native_request(
                opener, "POST", f"{gateway}/auth/native/refresh",
                {"refresh_token": payload["refresh_token"],
                 "provider": payload.get("provider", "basic")})
            if status == 200 and isinstance(refreshed, dict) and refreshed.get("access_token"):
                payload = refreshed
        write_native_entry(token_store, entry_id, payload, base_url=gateway,
                           user_id=user_id)
        print(f"hermes-connection: signed in natively for {entry_id} "
              f"(provider {payload.get('provider', 'basic')})")
        return 0
    except (urllib.error.URLError, TimeoutError, OSError, ValueError, KeyError) as error:
        print(f"hermes-connection: native sign-in failed ({type(error).__name__})")
        return 1


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--store", required=True)
    parser.add_argument("--url", required=True)
    parser.add_argument("--label", default="tower")
    parser.add_argument("--id", default="hermes-intra")
    parser.add_argument("--auth-mode", default="oauth", choices=("oauth", "token"))
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument(
        "--no-primary",
        action="store_true",
        help="seed this connection without taking over primary/launchMode",
    )
    parser.add_argument(
        "--keep-url",
        action="append",
        default=[],
        metavar="URL",
        help="extra URL that --prune must keep (repeatable)",
    )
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
    parser.add_argument(
        "--token-env-file",
        default="",
        metavar="PATH",
        help="env file holding HERMES_SERVE_TOKEN; also seeds the Desktop "
        "session-token store for this connection id",
    )
    parser.add_argument(
        "--token-store",
        default="",
        metavar="PATH",
        help="gateway-connection-tokens.json path (default: sibling of --store)",
    )
    parser.add_argument(
        "--native-signin-env-file",
        default="",
        metavar="PATH",
        help="env file holding the gateway basic-auth credentials; keeps a "
        "native sign-in for this connection (oauth mode only)",
    )
    parser.add_argument(
        "--public-url",
        default="",
        metavar="URL",
        help="public gateway URL the native authorize step must run on "
        "(the intra door 302s there without setting the PKCE cookie)",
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
    session_token = ""
    if args.token_env_file:
        try:
            session_token = load_token_env(Path(os.path.expanduser(args.token_env_file)))
        except (OSError, ValueError) as error:
            print(f"hermes-connection: token store left untouched ({error})")
            return 1
    changed = ensure(doc, url=args.url, label=args.label, entry_id=args.id, auth_mode=args.auth_mode,
                   set_primary=not args.no_primary, token=session_token)
    if args.token_env_file and args.auth_mode != "token" and not args.dry_run:
        token_store = (
            Path(os.path.expanduser(args.token_store))
            if args.token_store
            else path.parent / "gateway-connection-tokens.json"
        )
        try:
            seed_token_store(token_store, args.id, session_token, args.url)
        except (OSError, ValueError) as error:
            print(f"hermes-connection: token store left untouched ({error})")
            return 1
    if args.native_signin_env_file and args.auth_mode != "token" and not args.no_primary:
        token_store = (
            Path(os.path.expanduser(args.token_store))
            if args.token_store
            else path.parent / "gateway-connection-tokens.json"
        )
        # The token store is keyed by the FINAL registry id (ensure may have
        # suffixed it on a collision): resolve it by URL like the app does.
        resolved_id = next(
            (
                str(c.get("id", args.id))
                for c in doc["connections"]
                if isinstance(c, dict)
                and normalize_url(str(c.get("url", ""))).lower()
                == normalize_url(args.url).lower()
            ),
            args.id,
        )
        rc = native_signin(
            Path(os.path.expanduser(args.native_signin_env_file)),
            public_url=args.public_url or args.url,
            gateway_url=args.url,
            entry_id=resolved_id,
            token_store=token_store,
            dry_run=args.dry_run,
        )
        if rc != 0:
            return rc
    removed: list[str] = []
    extras: list[tuple[Path, dict, bool, list[str]]] = []
    if args.prune:
        removed = prune_foreign(doc, url=args.url, keep_urls=args.keep_url)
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
            extra_removed = prune_foreign(extra_doc, url=args.url, keep_urls=args.keep_url)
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
