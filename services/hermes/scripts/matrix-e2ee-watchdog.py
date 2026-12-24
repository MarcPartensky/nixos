#!/usr/bin/env python3
"""Watchdog for the Hermes Matrix gateway E2EE key sharing.

Failure mode it guards (hit repeatedly: 05/12, 09/12, 15/12, 19/12/2026):
an outbound olm session of the gateway toward one of @marc's devices
dies silently (ratchet desync). mautrix then keeps encrypting every new
megolm group session through the dead session, logs "successfully
shared", and marks the session shared - but the device can never decrypt
the m.room_key, never imports the session, never backs it up. The
messages of that rotation stay unreadable on that device forever (the
gateway does not back up keys and refuses key requests from users).

Detection is server-side and needs no trust in client logs: for the
Hermes room, compare the recent outbound megolm session_ids (events
sent by @hermes) against the server key backup (e2e_room_keys). Sessions
older than GRACE that are absent from the backup were never imported by
any of @marc's devices = the share path is broken for at least one.

Root cause fixed on 24/12/2026: `hermes send` was a second client on the
gateway's device (SEE hooks/matrix-live-send/handler.py). The watchdog
stays as a safety net.

Repair (only with --repair, which the systemd unit passes): ask the
gateway, over its matrix-live-send socket, to open fresh olm sessions
toward @marc's devices and drop the room's outbound session, then emit a
probe message so that it shares a brand new group session. The next
watchdog pass verifies the new session landed in the backup; if the
broken device still has not imported it, the repair repeats.

Runs as user hermes via the hermes-matrix-e2ee-watchdog systemd timer
(15 min). Read-only by default. Exit code 0 always except on hard
errors (DB unreachable): the alert is the stdout, delivered to the
Hermes room by the cronjob/sonde path - see the unit.
"""

import argparse
import json
import os
import socket
import sqlite3
import subprocess
import sys
import urllib.request
from datetime import datetime, timezone

ROOM_ID = "!bHIbXBYEcLDiMFtbse:matrix.marcpartensky.com"
HERMES_USER = "@hermes:matrix.marcpartensky.com"
MARC_USER = "@marc:matrix.marcpartensky.com"
HOMESERVER = "http://127.0.0.1:8008"
CRYPTO_DB = "/var/lib/hermes/.hermes/platforms/matrix/store/crypto.db"
GRACE_SECONDS = 30 * 60  # a healthy session is backed up within minutes
LOOKBACK_HOURS = 48
STATE_FILE = "/var/lib/hermes/.hermes/state/matrix-e2ee-watchdog.json"


PSQL = "/run/current-system/sw/bin/psql"
HERMES_BIN = os.environ.get("HERMES_BIN", "/run/current-system/sw/bin/hermes")
GATEWAY_SOCKET = "/var/lib/hermes/.hermes/matrix-send.sock"


def pg_query(sql: str) -> list:
    """Query the synapse DB with psql (hermes has no pg driver guaranteed)."""
    out = subprocess.run(
        [PSQL, "-h", "127.0.0.1", "-U", "matrix-synapse",
         "-d", "matrix-synapse", "-At", "-F", "|", "-c", sql],
        capture_output=True, text=True, timeout=60,
    )
    if out.returncode != 0:
        raise RuntimeError(f"psql failed: {out.stderr.strip()[:200]}")
    return [line.split("|") for line in out.stdout.strip().splitlines() if line]


def missing_sessions() -> list:
    """Recent @hermes megolm sessions absent from the server backup."""
    cutoff_ms = int((datetime.now(timezone.utc).timestamp() - LOOKBACK_HOURS * 3600) * 1000)
    grace_ms = int(datetime.now(timezone.utc).timestamp() * 1000) - GRACE_SECONDS * 1000
    rows = pg_query(
        "with recent as ("
        " select j.json::json->>'id' eid,"
        "        j.json::json->'content'->>'session_id' sid,"
        "        min((j.json::json->>'origin_server_ts')::bigint) ts"
        " from event_json j"
        f" where j.room_id='{ROOM_ID}'"
        f"   and j.json::json->>'sender'='{HERMES_USER}'"
        "   and j.json::json->'content'->>'algorithm' is not null"
        f"   and (j.json::json->>'origin_server_ts')::bigint > {cutoff_ms}"
        " group by 1,2)"
        " select r.sid, r.ts from recent r"
        " left join e2e_room_keys b on b.session_id=r.sid"
        f" where b.session_id is null and r.ts < {grace_ms}"
        " order by r.ts"
    )
    return [(sid, int(ts)) for sid, ts in rows]


def marc_devices() -> dict:
    """device_id -> curve25519 identity key, from the gateway crypto store."""
    con = sqlite3.connect(f"file:{CRYPTO_DB}?mode=ro", uri=True, timeout=15)
    try:
        rows = con.execute(
            "select device_id, identity_key from crypto_device"
            " where user_id=? and deleted=0", (MARC_USER,),
        ).fetchall()
    finally:
        con.close()
    return {dev: key for dev, key in rows}


def stale_olm_devices(devices: dict) -> list:
    """Devices with NO olm session at all toward the gateway.

    A present session cannot be judged dead from the store alone: a
    session the gateway created outbound never gets a reply tracked on
    it (last_decrypted stays at creation even when the device imports
    every key fine - verified 19/12/2026 on all 7 of @marc's devices).
    Renegotiating is therefore only done when the backup
    check proves the share path broken (missing recent sessions) - see
    main(). Here we only report devices fully absent, which is a real
    broken state (gateway would skip them silently on every share).
    """
    con = sqlite3.connect(f"file:{CRYPTO_DB}?mode=ro", uri=True, timeout=15)
    try:
        rows = con.execute(
            "select sender_key from crypto_olm_session where account_id=?",
            (HERMES_USER,),
        ).fetchall()
    finally:
        con.close()
    have = {r[0] for r in rows}
    return [(dev, "no olm session")
            for dev, key in devices.items() if key not in have]


def ask_gateway(request: dict) -> dict:
    """One request to the gateway's matrix-live-send socket."""
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(90)
        sock.connect(GATEWAY_SOCKET)
        sock.sendall(json.dumps(request).encode("utf-8"))
        sock.shutdown(socket.SHUT_WR)
        raw = b"".join(iter(lambda: sock.recv(65536), b""))
    return json.loads(raw)


def repair() -> tuple:
    """(done, actions). The gateway renegotiates; this process never writes to
    crypto.db, whose sessions the gateway caches in memory."""
    try:
        answer = ask_gateway({"op": "renegotiate", "room_id": ROOM_ID, "user_id": MARC_USER})
    except (OSError, ValueError) as exc:
        return False, [f"passerelle injoignable, rien n'est modifie: {exc}"]
    if not answer.get("success"):
        return False, [f"renegociation refusee: {answer.get('error')}"]
    actions = [f"sessions olm renegociees: {', '.join(answer.get('devices') or [])}"]
    probe = ("Watchdog E2EE (tower) : renegociation des sessions de cles "
             "apres perte detectee cote backup serveur. Ignore ce message.")
    out = subprocess.run(
        [HERMES_BIN, "send", "-t", f"matrix:{ROOM_ID}", probe],
        capture_output=True, text=True, timeout=180,
    )
    actions.append(f"sonde envoyee (rc={out.returncode})")
    return True, actions


def load_state() -> dict:
    try:
        with open(STATE_FILE) as fh:
            return json.load(fh)
    except Exception:
        return {}


def save_state(state: dict) -> None:
    try:
        os.makedirs(os.path.dirname(STATE_FILE), exist_ok=True)
        with open(STATE_FILE, "w") as fh:
            json.dump(state, fh)
    except Exception:
        pass


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--repair", action="store_true",
                    help="reset stale olm sessions and emit a probe")
    args = ap.parse_args()

    missing = missing_sessions()
    devices = marc_devices()
    stale = stale_olm_devices(devices)

    if not missing and not stale:
        return 0

    state = load_state()
    fresh = []
    lines = []
    if missing:
        # Recent missing sessions = active breakage. Old ones (before the
        # last repair) are already-lost messages: they age out of the
        # lookback, and a pass with only old ones stays silent (they were
        # already reported when fresh).
        fresh = [m for m in missing if m[1] > state.get("last_repair_ts", 0)]
        if fresh:
            lines.append(
                f"matrix-e2ee-watchdog: {len(missing)} session(s) megolm @hermes "
                f"absente(s) du backup serveur (salle Hermes), dont {len(fresh)} recente(s):")
            for sid, ts in fresh[:10]:
                when = datetime.fromtimestamp(ts / 1000, timezone.utc).strftime("%m-%d %H:%M")
                lines.append(f"  - {sid[:16]}... ({when} UTC)")
    if stale:
        lines.append("sessions olm suspectees:")
        for device_id, why in stale:
            lines.append(f"  - {device_id}: {why}")

    if args.repair and (stale or fresh):
        # Backup check proves the share path is broken: renegotiate with
        # EVERY @marc device (the broken one cannot be told apart from
        # the store alone), then probe.
        done, actions = repair()
        lines.append("reparation:")
        for action in actions:
            lines.append(f"  - {action}")
        if not done:
            print("\n".join(lines))
            return 0
        state["last_repair"] = datetime.now(timezone.utc).isoformat()
        state["last_repair_ts"] = int(datetime.now(timezone.utc).timestamp() * 1000)
        state["last_missing"] = [sid for sid, _ in missing]
        save_state(state)
        lines.append("verification au prochain passage: la nouvelle session "
                     "doit apparaitre dans le backup (sinon re-reparation).")

    print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main())
