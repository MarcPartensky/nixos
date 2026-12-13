"""HTTP relay of the Coupe-circuit switch (Hugues's PC).

The phone app talks to this relay over HTTPS; the relay talks to the token API
running on Hugues's PC (`switch-api.ps1`, reached through the ssh reverse
tunnel 2284 -> 8099, published locally by hugues-switch-forward). The relay
never holds a shell on the PC: the PC API only accepts Status|On|Off.

  POST /api/login   {"password": "..."}       -> {"ok", "token", "expires_at"}
  GET  /api/state                             -> {"ok", "reachable", "active", ...}
  POST /api/switch  {"active": bool, "minutes": int}
  GET  /healthz                               -> {"ok": true}

Auth: `Authorization: Bearer <token>` on everything but /api/login and
/healthz. Password: PBKDF2-SHA256 hash in the sops secret (Marc wants a single
password, no second factor).

Environment:
  HS_PORT              listen port (loopback)
  HS_STATE             state directory (sessions.json)
  HS_PC_URL            base URL of the PC API (http://127.0.0.1:2299)
  HS_PC_TOKEN_FILE     file holding the PC API token
  HS_PASSWORD_HASH_FILE  file holding the PBKDF2 hash of the app password
  HS_SESSION_DAYS      lifetime of a session token (default 180)
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import os
import secrets
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PORT = int(os.environ.get("HS_PORT", "9145"))
STATE_DIR = Path(os.environ.get("HS_STATE", "/var/lib/hugues-switch"))
PC_URL = os.environ.get("HS_PC_URL", "http://127.0.0.1:2299").rstrip("/")
PC_TOKEN_FILE = os.environ.get("HS_PC_TOKEN_FILE", "")
PASSWORD_HASH_FILE = os.environ.get("HS_PASSWORD_HASH_FILE", "")
SESSION_DAYS = int(os.environ.get("HS_SESSION_DAYS", "180"))

SESSIONS_FILE = STATE_DIR / "sessions.json"
PC_TIMEOUT = 60  # the PC runs a PowerShell script: "on" can take ~20 s
STATE_CACHE_SECONDS = 5

_lock = threading.Lock()
_pc_token = ""
_password_hash = ""
_failures: dict[str, list[float]] = {}
_state_at = 0.0
_state_payload: dict | None = None


def log(message: str) -> None:
    print(f"{time.strftime('%Y-%m-%dT%H:%M:%S')} {message}", flush=True)


def read_secret(path: str, label: str) -> str:
    try:
        value = Path(path).read_text(encoding="utf-8").strip()
    except OSError as exc:
        log(f"FATAL: cannot read {label} at {path}: {exc}")
        sys.exit(1)
    if not value:
        log(f"FATAL: {label} at {path} is empty")
        sys.exit(1)
    return value


def pbkdf2_check(password: str, encoded: str) -> bool:
    try:
        scheme, iterations, salt_b64, hash_b64 = encoded.split("$", 3)
        if scheme != "pbkdf2_sha256":
            return False
        salt = base64.b64decode(salt_b64)
        expected = base64.b64decode(hash_b64)
        got = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, int(iterations))
    except Exception:  # noqa: BLE001 - any malformed hash is a refusal
        return False
    return hmac.compare_digest(got, expected)


def load_sessions() -> dict[str, float]:
    try:
        raw = json.loads(SESSIONS_FILE.read_text(encoding="utf-8"))
        return {str(k): float(v) for k, v in raw.items()}
    except (OSError, ValueError):
        return {}


def save_sessions(sessions: dict[str, float]) -> None:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    tmp = SESSIONS_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(sessions), encoding="utf-8")
    tmp.replace(SESSIONS_FILE)


def new_session() -> tuple[str, float]:
    token = secrets.token_urlsafe(32)
    expires_at = time.time() + SESSION_DAYS * 86400
    with _lock:
        sessions = load_sessions()
        now = time.time()
        sessions = {k: v for k, v in sessions.items() if v > now}
        sessions[token] = expires_at
        save_sessions(sessions)
    return token, expires_at


def session_valid(token: str) -> bool:
    with _lock:
        sessions = load_sessions()
    expires_at = sessions.get(token)
    if not expires_at or expires_at <= time.time():
        return False
    return True


def prune_session(token: str) -> None:
    with _lock:
        sessions = load_sessions()
        sessions.pop(token, None)
        save_sessions(sessions)


def pc_request(method: str, path: str, body: bytes | None = None) -> tuple[int, dict]:
    token = _pc_token
    req = urllib.request.Request(
        f"{PC_URL}{path}",
        data=body,
        method=method,
        headers={"X-Token": token, "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=PC_TIMEOUT) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8", "replace"))
    except urllib.error.HTTPError as exc:
        try:
            return exc.code, json.loads(exc.read().decode("utf-8", "replace"))
        except ValueError:
            return exc.code, {"ok": False, "error": f"http {exc.code}"}
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        return 0, {"ok": False, "error": f"PC unreachable: {exc}"}


def shape(payload: dict) -> dict:
    """Normalizes the PC API answer into what the app renders."""
    if not payload.get("ok"):
        return {
            "ok": True,
            "reachable": False,
            "error": payload.get("error", "PC unreachable"),
            "checked_at": time.time(),
        }
    result = payload.get("result") or {}
    return {
        "ok": True,
        "reachable": True,
        "active": bool(result.get("Active")),
        "tunnel": bool(result.get("Tunnel")),
        "llm": bool(result.get("Llm")),
        "vnc": bool(result.get("Vnc")),
        "sessions": result.get("Sessions"),
        "pending_restore": result.get("PendingRestore"),
        "tasks": result.get("Tasks") or {},
        "checked_at": time.time(),
        "version": payload.get("version"),
    }


def pc_state(use_cache: bool = True) -> dict:
    global _state_at, _state_payload
    now = time.time()
    if use_cache and _state_payload and now - _state_at < STATE_CACHE_SECONDS:
        return dict(_state_payload)
    _, payload = pc_request("GET", "/status")
    shaped = shape(payload)
    if shaped.get("reachable"):
        _state_at = now
        _state_payload = shaped
    return shaped


class Handler(BaseHTTPRequestHandler):
    server_version = "hugues-switch/1"

    def log_message(self, format: str, *args) -> None:  # noqa: A002 - stdlib signature
        log(f"{self.address_string()} {format % args}")

    # -- helpers ------------------------------------------------------------
    def _json(self, code: int, payload: dict) -> None:
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _bearer(self) -> str:
        header = self.headers.get("Authorization", "")
        if header.lower().startswith("bearer "):
            return header[7:].strip()
        return ""

    def _authorized(self) -> bool:
        token = self._bearer()
        if token and session_valid(token):
            return True
        self._json(401, {"ok": False, "error": "unauthorized"})
        return False

    def _body(self) -> dict:
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0 or length > 4096:
            return {}
        try:
            return json.loads(self.rfile.read(length).decode("utf-8", "replace"))
        except ValueError:
            return {}

    def _throttled(self) -> bool:
        ip = self.client_address[0]
        now = time.time()
        with _lock:
            hits = [t for t in _failures.get(ip, []) if now - t < 300]
            _failures[ip] = hits
        if len(hits) >= 6:
            self._json(429, {"ok": False, "error": "too many attempts, wait 5 minutes"})
            return True
        return False

    def _record_failure(self) -> None:
        ip = self.client_address[0]
        with _lock:
            _failures.setdefault(ip, []).append(time.time())

    # -- routes -------------------------------------------------------------
    def do_GET(self) -> None:  # noqa: N802 - stdlib naming
        path = self.path.split("?", 1)[0].rstrip("/") or "/"
        if path == "/healthz":
            self._json(200, {"ok": True})
            return
        if path == "/api/state":
            if not self._authorized():
                return
            self._json(200, pc_state())
            return
        self._json(404, {"ok": False, "error": "not found"})

    def do_POST(self) -> None:  # noqa: N802 - stdlib naming
        path = self.path.split("?", 1)[0].rstrip("/") or "/"

        if path == "/api/login":
            if self._throttled():
                return
            body = self._body()
            password = str(body.get("password") or "")
            if not password or not pbkdf2_check(password, _password_hash):
                self._record_failure()
                log(f"login refused from {self.client_address[0]}")
                self._json(401, {"ok": False, "error": "bad password"})
                return
            token, expires_at = new_session()
            log(f"login ok from {self.client_address[0]}, session until {time.ctime(expires_at)}")
            self._json(200, {"ok": True, "token": token, "expires_at": expires_at})
            return

        if path == "/api/logout":
            if not self._authorized():
                return
            prune_session(self._bearer())
            self._json(200, {"ok": True})
            return

        if path == "/api/switch":
            if not self._authorized():
                return
            body = self._body()
            active = body.get("active")
            if not isinstance(active, bool):
                self._json(400, {"ok": False, "error": "active must be true or false"})
                return
            minutes = body.get("minutes") or 0
            try:
                minutes = max(0, min(1440, int(minutes)))
            except (TypeError, ValueError):
                minutes = 0
            action = "on" if active else "off"
            log(f"switch {action} minutes={minutes} from {self.client_address[0]}")
            query = f"action={action}"
            if action == "off" and minutes:
                query += f"&minutes={minutes}"
            code, payload = pc_request("POST", f"/switch?{query}")
            if code == 0:
                # The PC answers nothing: the cut may well have succeeded (it
                # kills the tunnel this request travelled on), so report a
                # reachable-unknown rather than a failure.
                self._json(200, {"ok": True, "reachable": False, "requested": action,
                                 "error": payload.get("error", "PC unreachable"),
                                 "checked_at": time.time()})
                return
            global _state_at, _state_payload
            _state_at = 0.0
            _state_payload = None
            self._json(200, pc_state(use_cache=False))
            return

        self._json(404, {"ok": False, "error": "not found"})


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def main() -> None:
    global _password_hash, _pc_token
    _password_hash = read_secret(PASSWORD_HASH_FILE, "password hash")
    _pc_token = read_secret(PC_TOKEN_FILE, "PC API token")
    log(f"relay on 127.0.0.1:{PORT}, PC at {PC_URL}, state {SESSIONS_FILE}")
    Server(("127.0.0.1", PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
