"""Keep one space holding every conversation, and no room marked "direct".

See default.nix. Usage: all-chats.py <user id> <space id> [--dry-run]
"""

import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

BASE = os.environ.get("MATRIX_URL", "http://127.0.0.1:8008")
API = "/_matrix/client/v3"


def quote(value):
    return urllib.parse.quote(value, safe="")


class Client:
    def __init__(self, token, user):
        self.token, self.user = token, user

    def call(self, method, path, body=None):
        url = f"{BASE}{API}{path}?user_id={quote(self.user)}"
        data = None if body is None else json.dumps(body).encode()
        for _ in range(20):
            request = urllib.request.Request(url, data=data, method=method, headers={
                "Authorization": f"Bearer {self.token}", "Content-Type": "application/json"})
            try:
                with urllib.request.urlopen(request, timeout=30) as response:
                    return json.load(response)
            except urllib.error.HTTPError as exc:
                if exc.code != 429:
                    raise
                wait = json.load(exc).get("retry_after_ms", 1000) / 1000
                time.sleep(min(wait, 10) + 0.05)
        raise SystemExit("still rate limited after 20 tries")

    def get_or_none(self, path):
        """None only when the server says the thing does not exist."""
        try:
            return self.call("GET", path)
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                return None
            raise


def wait_ready():
    for _ in range(60):
        try:
            with urllib.request.urlopen(BASE + "/_matrix/client/versions", timeout=5):
                return
        except OSError:
            time.sleep(2)
    raise SystemExit("homeserver not answering")


def fill_space(client, space, dry_run):
    """Add the missing conversations. Never removes: a room that was left is
    not displayed anyway."""
    known = {event["state_key"]
             for event in client.call("GET", f"/rooms/{quote(space)}/state")
             if event["type"] == "m.space.child" and event["content"].get("via")}
    added = 0
    for room in client.call("GET", "/joined_rooms")["joined_rooms"]:
        if room == space or room in known:
            continue
        create = client.get_or_none(f"/rooms/{quote(room)}/state/m.room.create/")
        if create is None or create.get("type") == "m.space":
            continue
        if not dry_run:
            client.call("PUT", f"/rooms/{quote(space)}/state/m.space.child/{quote(room)}",
                        {"via": [client.user.split(":", 1)[1]]})
        added += 1
    return added


def clear_directs(client, dry_run):
    path = f"/user/{quote(client.user)}/account_data/m.direct"
    marked = client.get_or_none(path) or {}
    count = sum(len(rooms) for rooms in marked.values())
    if marked and not dry_run:
        client.call("PUT", path, {})
    return count


def main():
    user, space = sys.argv[1:3]
    dry_run = "--dry-run" in sys.argv[3:]
    with open(os.path.join(os.environ["CREDENTIALS_DIRECTORY"], "token"), encoding="utf-8") as handle:
        client = Client(handle.read().strip(), user)
    wait_ready()
    if client.call("GET", "/account/whoami")["user_id"] != user:
        raise SystemExit("the token does not act as the expected user")
    added = fill_space(client, space, dry_run)
    cleared = clear_directs(client, dry_run)
    if added or cleared:
        print(f"{'would add' if dry_run else 'added'} {added} rooms, unmarked {cleared} directs", flush=True)


if __name__ == "__main__":
    main()
