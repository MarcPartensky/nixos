"""Replace the maunium.net logos of the bridge spaces with local uploads.

See default.nix. Usage: space-logos.py <settings.json>
"""

import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

BASE = os.environ.get("MATRIX_URL", "http://127.0.0.1:8008")


def call(token, user, method, path, body=None, content_type="application/json"):
    separator = "&" if "?" in path else "?"
    url = f"{BASE}{path}{separator}user_id={urllib.parse.quote(user)}"
    data = json.dumps(body).encode() if isinstance(body, dict) else body
    request = urllib.request.Request(url, data=data, method=method, headers={
        "Authorization": f"Bearer {token}", "Content-Type": content_type})
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def state(token, user, room, event_type):
    path = f"/_matrix/client/v3/rooms/{urllib.parse.quote(room)}/state/{event_type}/"
    try:
        return call(token, user, "GET", path)
    except urllib.error.HTTPError as exc:
        if exc.code in (403, 404):
            return {}
        raise


def wait_ready():
    for _ in range(60):
        try:
            with urllib.request.urlopen(BASE + "/_matrix/client/versions", timeout=5):
                return
        except OSError:
            time.sleep(2)
    raise SystemExit("homeserver not answering")


def fix_bot(token, user, remote, png):
    local = None
    for room in call(token, user, "GET", "/_matrix/client/v3/joined_rooms")["joined_rooms"]:
        if state(token, user, room, "m.room.avatar").get("url") != remote:
            continue
        if state(token, user, room, "m.room.create").get("type") != "m.space":
            continue
        if local is None:
            with open(png, "rb") as handle:
                local = call(token, user, "POST", "/_matrix/media/v3/upload?filename=logo.png",
                             handle.read(), "image/png")["content_uri"]
        path = f"/_matrix/client/v3/rooms/{urllib.parse.quote(room)}/state/m.room.avatar/"
        call(token, user, "PUT", path, {"url": local})
        print(f"{user}: {room} -> {local}", flush=True)


def main():
    with open(sys.argv[1], encoding="utf-8") as handle:
        settings = json.load(handle)
    with open(os.path.join(os.environ["CREDENTIALS_DIRECTORY"], "token"), encoding="utf-8") as handle:
        token = handle.read().strip()
    wait_ready()
    failed = False
    for bot, media_id, icon in settings["logos"]:
        user = f"@{bot}:{settings['domain']}"
        try:
            fix_bot(token, user, f"mxc://maunium.net/{media_id}",
                    os.path.join(settings["icons"], icon + ".png"))
        except (OSError, KeyError, ValueError) as exc:
            failed = True
            detail = exc.read().decode(errors="replace")[:200] if isinstance(exc, urllib.error.HTTPError) else ""
            print(f"{user}: {exc} {detail}", file=sys.stderr, flush=True)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
