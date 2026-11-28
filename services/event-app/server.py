#!/usr/bin/env python3
"""NYC events aggregator: HTTP API + single-page front.

Reads two public sources (Meetup, Luma) through `sources.build()`, caches the
normalized payload on disk, and serves it to the front, which does all the
filtering in the browser (one fetch, no round trip per keystroke).

Env:
  EVENT_APP_HOST   bind address (default 127.0.0.1)
  EVENT_APP_PORT   port (default 9180)
  EVENT_APP_STATE  state directory (default /var/lib/event-app)
  EVENT_APP_INDEX  path to index.html (default ./index.html)
  EVENT_APP_TTL    cache lifetime in seconds (default 1800)
  EVENT_APP_DAYS   horizon of the sweep in days (default 45)
"""

from __future__ import annotations

import gzip
import json
import os
import re
import threading
import time
import traceback
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse
from zoneinfo import ZoneInfo

import sources

HOST = os.environ.get("EVENT_APP_HOST", "127.0.0.1")
PORT = int(os.environ.get("EVENT_APP_PORT", "9180"))
STATE = Path(os.environ.get("EVENT_APP_STATE", "/var/lib/event-app"))
INDEX = Path(os.environ.get("EVENT_APP_INDEX", str(Path(__file__).with_name("index.html"))))
TTL = int(os.environ.get("EVENT_APP_TTL", "1800"))
DAYS = int(os.environ.get("EVENT_APP_DAYS", "45"))
CACHE_FILE = STATE / "events.json"

TZ = ZoneInfo("America/New_York")

_lock = threading.Lock()
_payload: dict | None = None
_building = False
_last_error: str | None = None
_last_attempt = 0.0


def log(msg: str) -> None:
    print(f"[event-app] {datetime.now(TZ).isoformat(timespec='seconds')} {msg}", flush=True)


# --------------------------------------------------------------------------- #
# Cache
# --------------------------------------------------------------------------- #

def _load_cache() -> dict | None:
    try:
        with CACHE_FILE.open(encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, json.JSONDecodeError):
        return None


def _cache_age(payload: dict | None) -> float:
    if not payload:
        return float("inf")
    try:
        built = datetime.fromisoformat(payload["built_at"])
    except (KeyError, ValueError):
        return float("inf")
    return (datetime.now(TZ) - built).total_seconds()


def rebuild() -> None:
    """Sweep both sources and swap the payload in. Safe to call concurrently."""
    global _payload, _building, _last_error, _last_attempt
    with _lock:
        if _building:
            return
        _building = True
        _last_attempt = time.time()
    try:
        log(f"rebuild start (window {DAYS} days)")
        payload = sources.build(days=DAYS)
        STATE.mkdir(parents=True, exist_ok=True)
        tmp = CACHE_FILE.with_suffix(".json.tmp")
        with tmp.open("w", encoding="utf-8") as fh:
            json.dump(payload, fh, ensure_ascii=False)
        tmp.replace(CACHE_FILE)
        with _lock:
            _payload = payload
            _last_error = None
        log(f"rebuild done: {len(payload['events'])} events, "
            f"{len(payload.get('errors') or [])} source errors")
    except Exception as err:  # noqa: BLE001 - the loop must survive anything
        with _lock:
            _last_error = f"{type(err).__name__}: {err}"
        log("rebuild failed:\n" + traceback.format_exc())
    finally:
        with _lock:
            _building = False


def _maintainer() -> None:
    """Rebuild at startup, then every TTL, retrying fast after a failure."""
    while True:
        payload = _payload
        age = _cache_age(payload)
        if _last_error and age > 300:
            delay = 300
        elif age >= TTL:
            delay = 0
        else:
            delay = max(30.0, TTL - age)
        if delay == 0:
            rebuild()
            time.sleep(5)
        else:
            time.sleep(delay)


# --------------------------------------------------------------------------- #
# ICS
# --------------------------------------------------------------------------- #

def _ics_escape(text: str | None) -> str:
    return (text or "").replace("\\", "\\\\").replace(",", "\\,").replace(";", "\\;").replace("\n", "\\n")


def _ics_utc(value: str) -> str:
    dt = datetime.fromisoformat(value)
    return dt.astimezone(timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def ics_for(event: dict) -> str:
    start = event.get("start")
    end = event.get("end")
    if not start:
        raise ValueError("event has no start")
    if not end:
        end = (datetime.fromisoformat(start) + timedelta(hours=2)).isoformat()
    place = ", ".join(p for p in (event.get("venue"), event.get("address")) if p)
    lines = [
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        "PRODID:-//hermes//event-app//EN",
        "CALSCALE:GREGORIAN",
        "BEGIN:VEVENT",
        f"UID:{event['id']}@event.marcpartensky.com",
        f"DTSTAMP:{_ics_utc(start)}",
        f"DTSTART:{_ics_utc(start)}",
        f"DTEND:{_ics_utc(end)}",
        f"SUMMARY:{_ics_escape(event.get('title'))}",
        f"LOCATION:{_ics_escape(place)}",
        f"URL:{event.get('url') or ''}",
        f"DESCRIPTION:{_ics_escape((event.get('description') or '')[:900])}",
        "END:VEVENT",
        "END:VCALENDAR",
    ]
    return "\r\n".join(lines) + "\r\n"


# --------------------------------------------------------------------------- #
# HTTP
# --------------------------------------------------------------------------- #

class Handler(BaseHTTPRequestHandler):
    server_version = "event-app/1.0"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # quieter journal
        return

    def _send(self, code: int, body: bytes, ctype: str, extra: dict | None = None,
              gzipped: bool = False) -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        if gzipped:
            self.send_header("Content-Encoding", "gzip")
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _json(self, code: int, payload) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode()
        accepts_gzip = "gzip" in (self.headers.get("Accept-Encoding") or "")
        if accepts_gzip and len(body) > 1024:
            body = gzip.compress(body, 6)
            self._send(code, body, "application/json; charset=utf-8", gzipped=True)
        else:
            self._send(code, body, "application/json; charset=utf-8")

    def do_HEAD(self):  # noqa: N802
        self.do_GET()

    def do_POST(self):  # noqa: N802
        path = urlparse(self.path).path
        if path == "/api/refresh":
            threading.Thread(target=rebuild, daemon=True).start()
            self._json(202, {"started": True, "building": _building})
            return
        self._json(404, {"error": "not found"})

    def do_GET(self):  # noqa: N802
        url = urlparse(self.path)
        path = url.path
        query = parse_qs(url.query)

        if path == "/healthz":
            self._json(200, {"ok": True})
            return

        if path == "/api/status":
            payload = _payload
            self._json(200, {
                "ok": bool(payload),
                "building": _building,
                "built_at": (payload or {}).get("built_at"),
                "age_seconds": int(_cache_age(payload)) if payload else None,
                "events": len((payload or {}).get("events") or []),
                "ttl": TTL,
                "last_error": _last_error,
                "errors": (payload or {}).get("errors") or [],
            })
            return

        if path == "/api/events":
            payload = _payload
            if not payload:
                self._json(503, {"error": "cache not ready", "building": _building,
                                 "last_error": _last_error})
                return
            body = json.dumps(payload, ensure_ascii=False).encode()
            etag = '"%s"' % (payload.get("built_at") or "0")
            if self.headers.get("If-None-Match") == etag:
                self._send(304, b"", "application/json", {"ETag": etag})
                return
            if "gzip" in (self.headers.get("Accept-Encoding") or ""):
                self._send(200, gzip.compress(body, 6), "application/json; charset=utf-8",
                           {"ETag": etag}, gzipped=True)
            else:
                self._send(200, body, "application/json; charset=utf-8", {"ETag": etag})
            return

        if path == "/api/refresh":
            threading.Thread(target=rebuild, daemon=True).start()
            self._json(202, {"started": True})
            return

        if path == "/api/ics":
            payload = _payload or {}
            wanted = (query.get("id") or [""])[0]
            event = next((e for e in payload.get("events") or [] if e["id"] == wanted), None)
            if not event:
                self._json(404, {"error": "unknown event id"})
                return
            body = ics_for(event).encode()
            slug = re.sub(r"[^a-zA-Z0-9]+", "-", event.get("title") or "event").strip("-")[:60]
            self._send(200, body, "text/calendar; charset=utf-8",
                       {"Content-Disposition": f'attachment; filename="{slug or "event"}.ics"'})
            return

        if path in ("/", "/index.html"):
            try:
                body = INDEX.read_bytes()
            except OSError:
                self._send(500, b"index.html missing", "text/plain")
                return
            self._send(200, body, "text/html; charset=utf-8")
            return

        self._json(404, {"error": "not found"})


def main() -> None:
    global _payload
    STATE.mkdir(parents=True, exist_ok=True)
    cached = _load_cache()
    if cached:
        _payload = cached
        log(f"cache loaded: {len(cached.get('events') or [])} events, "
            f"age {int(_cache_age(cached))}s")
    threading.Thread(target=_maintainer, daemon=True).start()
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    log(f"listening on http://{HOST}:{PORT} (state {STATE}, ttl {TTL}s)")
    server.serve_forever()


if __name__ == "__main__":
    main()
