#!/usr/bin/env python3
"""Declarative settings for the extensions of the agent browser.

Chromium offers no way to configure an extension from outside the profile: no
policy carries per-extension preferences (the only exception is an extension
that publishes a `storage.managed_schema`, which none of ours does except
Bitwarden's enterprise fields). The only lever that works for every extension
is its own `chrome.storage`, reached over CDP from a page of that extension.

This script is that lever, and the only writer:

    chromium-hermes-extseed dump            # what the browser actually holds
    chromium-hermes-extseed check           # exit 1 if it drifted from the config
    chromium-hermes-extseed apply           # write the declared values
    chromium-hermes-extseed apply --dry-run # show what apply would change

The declared values come from extensions.nix (rendered to JSON by Nix and
passed with --declared), so the Nix config stays the single source of truth.

Only *preference* keys are declarable. Runtime state an extension keeps in the
same area (installation dates, generated user ids, per-tab caches, alarms)
belongs to the extension: seeding it would rewind it at every start, so the
seeder only ever writes the keys listed in the config and reads the rest.

No dependency beyond the standard library: this runs on ad-hoc macOS pythons,
in a launchd context, and on every Linux host.
"""

import argparse
import base64
import json
import os
import socket
import struct
import sys
import time
import urllib.parse
import urllib.request


# --- minimal WebSocket client (RFC 6455, text frames only) ------------------


class WebSocket:
    def __init__(self, url, timeout=15):
        parsed = urllib.parse.urlparse(url)
        self.sock = socket.create_connection((parsed.hostname, parsed.port or 80), timeout=timeout)
        path = parsed.path or "/"
        if parsed.query:
            path += "?" + parsed.query
        key = base64.b64encode(os.urandom(16)).decode()
        request = (
            f"GET {path} HTTP/1.1\r\n"
            f"Host: {parsed.hostname}:{parsed.port}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n"
        )
        self.sock.sendall(request.encode())
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise RuntimeError(f"websocket handshake closed by {url}")
            head += chunk
        header, self.buffer = head.split(b"\r\n\r\n", 1)
        status = header.split(b"\r\n")[0]
        if b" 101 " not in status + b" ":
            raise RuntimeError(f"websocket handshake refused: {status.decode(errors='replace')}")

    def _read(self, count):
        while len(self.buffer) < count:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise RuntimeError("websocket closed")
            self.buffer += chunk
        out, self.buffer = self.buffer[:count], self.buffer[count:]
        return out

    def _frame(self, opcode, payload):
        header = bytearray([0x80 | opcode])
        size = len(payload)
        if size < 126:
            header.append(0x80 | size)
        elif size < 65536:
            header.append(0x80 | 126)
            header += struct.pack("!H", size)
        else:
            header.append(0x80 | 127)
            header += struct.pack("!Q", size)
        mask = os.urandom(4)
        header += mask
        masked = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
        self.sock.sendall(bytes(header) + masked)

    def send(self, text):
        self._frame(0x1, text.encode())

    def recv(self):
        while True:
            first, second = self._read(2)
            opcode = first & 0x0F
            masked = second & 0x80
            size = second & 0x7F
            if size == 126:
                size = struct.unpack("!H", self._read(2))[0]
            elif size == 127:
                size = struct.unpack("!Q", self._read(8))[0]
            mask = self._read(4) if masked else None
            payload = self._read(size)
            if mask:
                payload = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
            if opcode == 0x9:  # ping
                self._frame(0xA, payload)
                continue
            if opcode == 0xA:  # pong
                continue
            if opcode == 0x8:
                raise RuntimeError("websocket closed by peer")
            return payload.decode()

    def close(self):
        try:
            self._frame(0x8, b"")
            self.sock.close()
        except Exception:
            pass


class Session:
    """One CDP connection, with the synchronous call/answer loop CDP expects."""

    def __init__(self, url):
        self.socket = WebSocket(url)
        self.next_id = 0

    def call(self, method, params=None):
        self.next_id += 1
        ident = self.next_id
        self.socket.send(json.dumps({"id": ident, "method": method, "params": params or {}}))
        while True:
            message = json.loads(self.socket.recv())
            if message.get("id") != ident:
                continue  # events are not subscribed to, but skip them anyway
            if "error" in message:
                raise RuntimeError(f"{method}: {json.dumps(message['error'])[:300]}")
            return message.get("result", {})

    def evaluate(self, expression):
        result = self.call(
            "Runtime.evaluate",
            {"expression": expression, "awaitPromise": True, "returnByValue": True},
        )
        if "exceptionDetails" in result:
            text = result["exceptionDetails"].get("text", "")
            detail = (result["exceptionDetails"].get("exception") or {}).get("description", "")
            raise RuntimeError(f"{text} {detail}".strip()[:300])
        return result.get("result", {}).get("value")

    def close(self):
        self.socket.close()


# --- browser plumbing ------------------------------------------------------


def http_json(port, path):
    with urllib.request.urlopen(f"http://127.0.0.1:{port}{path}", timeout=5) as response:
        return json.load(response)


def browser_session(port):
    return Session(http_json(port, "/json/version")["webSocketDebuggerUrl"])


def extension_target(port, extension_id):
    for target in http_json(port, "/json/list"):
        if target.get("url", "").startswith(f"chrome-extension://{extension_id}/"):
            return target
    return None


READ = """(async () => {
  const areas = {};
  if (typeof chrome === "undefined" || !chrome.storage) return areas;
  for (const area of ["local", "sync"]) {
    if (!chrome.storage[area]) continue;
    try { areas[area] = await chrome.storage[area].get(null); } catch (e) { areas[area] = null; }
  }
  return areas;
})()"""


def open_page(port, extension_id, page):
    """A page of the extension, in a background tab, gives access to its storage."""
    browser = browser_session(port)
    try:
        created = browser.call(
            "Target.createTarget",
            {"url": f"chrome-extension://{extension_id}/{page}", "background": True},
        )["targetId"]
    finally:
        browser.close()
    deadline = time.time() + 10
    while time.time() < deadline:
        target = None
        for candidate in http_json(port, "/json/list"):
            if candidate.get("url", "").startswith(f"chrome-extension://{extension_id}/"):
                target = candidate
                break
        if target:
            return created, target
        time.sleep(0.2)
    raise RuntimeError(f"extension page {extension_id}/{page} did not appear")


def close_page(port, target_id):
    browser = browser_session(port)
    try:
        browser.call("Target.closeTarget", {"targetId": target_id})
    except Exception:
        pass
    finally:
        browser.close()


def with_extension(port, extension, action):
    """Run `action(session)` against the extension, opening a page only if needed."""
    target = extension_target(port, extension["id"])
    opened = None
    if not target:
        if not extension.get("probe"):
            raise RuntimeError("no running process and no probe page declared")
        opened, target = open_page(port, extension["id"], extension["probe"])
    session = Session(target["webSocketDebuggerUrl"])
    try:
        return action(session)
    finally:
        session.close()
        if opened:
            close_page(port, opened)


def read_areas(session):
    """Read local+sync. An extension page created a moment ago may still be on
    its initial empty document, where `chrome.storage` does not exist yet:
    poll instead of believing the first {} that comes back."""
    last = {}
    for _ in range(30):
        last = session.evaluate(READ) or {}
        if last:
            return last
        time.sleep(0.2)
    return last


def diff(declared, current):
    missing = {}
    for area, values in (declared.get("settings") or {}).items():
        held = current.get(area) or {}
        for key, value in values.items():
            if key not in held or held[key] != value:
                missing.setdefault(area, {})[key] = value
    return missing


def write_areas(session, changes):
    for area, values in changes.items():
        expression = (
            f"(async () => {{ await chrome.storage.{area}.set({json.dumps(values)}); "
            f"return await chrome.storage.{area}.get(null); }})()"
        )
        session.evaluate(expression)


def verify_areas(held, declared):
    """Compare a read-back against the declared values: the write is only real
    if the value comes back equal."""
    wrong = {}
    for area, values in (declared.get("settings") or {}).items():
        for key, value in values.items():
            if (held.get(area) or {}).get(key) != value:
                wrong[f"{area}.{key}"] = {"want": value, "got": (held.get(area) or {}).get(key)}
    return wrong


# --- commands --------------------------------------------------------------


def select(extensions, only):
    if not only:
        return extensions
    wanted = set(only)
    chosen = [ext for ext in extensions if ext["name"] in wanted or ext["id"] in wanted]
    unknown = wanted - {ext["name"] for ext in chosen} - {ext["id"] for ext in chosen}
    if unknown:
        raise SystemExit(f"unknown extension(s): {', '.join(sorted(unknown))}")
    return chosen


def cmd_dump(port, extensions, as_json):
    report = {}
    for extension in extensions:
        try:
            areas = with_extension(port, extension, read_areas)
            report[extension["name"]] = {"id": extension["id"], "state": areas}
        except Exception as error:  # noqa: BLE001 - reported, not raised
            report[extension["name"]] = {"id": extension["id"], "error": str(error)}
    if as_json:
        print(json.dumps(report, indent=2, sort_keys=True))
        return 0
    for name, entry in report.items():
        if "error" in entry:
            print(f"{name:<26} ERROR {entry['error']}")
            continue
        counts = ", ".join(
            f"{area}={len(values)}" for area, values in (entry["state"] or {}).items()
        ) or "no storage"
        print(f"{name:<26} {counts}")
    return 0


def declares_settings(extension):
    """True when some storage area of this entry owns keys.

    Nix always renders both areas, so an entry with nothing declared arrives as
    {"local": {}, "sync": {}} -- truthy as a dict, which would otherwise open a
    page on an extension that has nothing to enforce."""
    settings = extension.get("settings") or {}
    return any(settings.get(area) for area in ("local", "sync"))


def cmd_check(port, extensions):
    drifting = 0
    for extension in extensions:
        if not declares_settings(extension):
            continue
        try:
            missing = with_extension(port, extension, lambda session: diff(extension, read_areas(session)))
        except Exception as error:  # noqa: BLE001
            print(f"{extension['name']}: ERROR {error}")
            drifting += 1
            continue
        if missing:
            drifting += 1
            keys = ", ".join(f"{area}.{key}" for area, values in missing.items() for key in values)
            print(f"{extension['name']}: drift -> {keys}")
        else:
            print(f"{extension['name']}: ok")
    return 1 if drifting else 0


def cmd_apply(port, extensions, dry_run):
    failed = 0
    for extension in extensions:
        if not declares_settings(extension):
            continue

        def action(session):
            current = read_areas(session)
            changes = diff(extension, current)
            if not changes:
                return "unchanged", {}, {}
            if dry_run:
                return "would change", changes, {}
            write_areas(session, changes)
            # Read back in the SAME page: closing and reopening the extension
            # page between the write and the check races the target teardown
            # ("websocket closed") and proves nothing about the same context.
            return "applied", changes, verify_areas(read_areas(session), extension)

        try:
            outcome, changes, wrong = with_extension(port, extension, action)
        except Exception as error:  # noqa: BLE001
            print(f"{extension['name']}: ERROR {error}")
            failed += 1
            continue
        if outcome == "unchanged":
            print(f"{extension['name']}: unchanged")
            continue
        keys = ", ".join(f"{area}.{key}" for area, values in changes.items() for key in values)
        if dry_run:
            print(f"{extension['name']}: would change -> {keys}")
            continue
        if wrong:
            print(f"{extension['name']}: applied {keys} but read-back disagrees: {json.dumps(wrong)[:200]}")
            failed += 1
        else:
            print(f"{extension['name']}: applied -> {keys}")
    return 1 if failed else 0


def main():
    parser = argparse.ArgumentParser(description="Declarative extension settings for the agent browser.")
    parser.add_argument("command", choices=["dump", "check", "apply"])
    parser.add_argument("--port", type=int, default=int(os.environ.get("CHROMIUM_HERMES_PORT", "9222")))
    parser.add_argument("--declared", help="JSON rendered from extensions.nix")
    parser.add_argument(
        "--profile",
        default=os.environ.get("CHROMIUM_HERMES_PROFILE") or os.path.expanduser("~/.chromium-hermes-agent"),
        help="profile directory, read only by `dump` to list what was loaded",
    )
    parser.add_argument("--only", action="append", default=[], help="limit to one extension (name or id)")
    parser.add_argument("--json", action="store_true", help="dump: machine-readable output")
    parser.add_argument("--dry-run", action="store_true", help="apply: show the changes, write nothing")
    arguments = parser.parse_args()

    extensions = []
    if arguments.declared:
        with open(arguments.declared, encoding="utf-8") as handle:
            extensions = json.load(handle)
    elif arguments.command != "dump":
        raise SystemExit("--declared is required for check/apply")

    try:
        http_json(arguments.port, "/json/version")
    except Exception as error:  # noqa: BLE001
        raise SystemExit(f"no CDP endpoint on 127.0.0.1:{arguments.port} ({error})")
    if not extensions:
        extensions = dump_all(arguments.profile)
    extensions = select(extensions, arguments.only)

    if arguments.command == "dump":
        return cmd_dump(arguments.port, extensions, arguments.json)
    if arguments.command == "check":
        return cmd_check(arguments.port, extensions)
    return cmd_apply(arguments.port, extensions, arguments.dry_run)


def dump_all(profile):
    """Without --declared, dump every extension the profile loaded."""
    import pathlib

    secure = pathlib.Path(profile) / "Default" / "Secure Preferences"
    if not secure.exists():
        raise SystemExit(f"no profile at {secure}")
    with secure.open(encoding="utf-8") as handle:
        settings = json.load(handle)["extensions"]["settings"]
    extensions = []
    for extension_id, entry in settings.items():
        manifest_path = pathlib.Path(entry.get("path", "")) / "manifest.json"
        if not manifest_path.exists():
            continue
        with manifest_path.open(encoding="utf-8") as handle:
            manifest = json.load(handle)
        if "theme" in manifest:
            # A theme has no background, no popup and no storage: nothing to read.
            continue
        probe = (manifest.get("options_ui") or {}).get("page") or manifest.get("options_page")
        if not probe:
            probe = (manifest.get("action") or {}).get("default_popup") or manifest.get("options_page")
        name = manifest.get("name", extension_id)
        extensions.append({"name": name, "id": extension_id, "probe": probe, "settings": {}})
    return extensions


if __name__ == "__main__":
    sys.exit(main())
