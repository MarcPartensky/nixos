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

Repair (only with --repair, which the systemd unit passes): for every
@marc device with no live olm session to the gateway, delete the stale
olm session and the room's outbound session, then emit a probe message
in the room via `hermes send` so the gateway renegotiates fresh olm
sessions (pubkey claim) and shares a brand new group session. The next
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
import shutil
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
HERMES_BIN = "/run/current-system/sw/bin/hermes"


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
    Deleting an existing session is therefore only done when the backup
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


def repair(stale: list, devices: dict) -> list:
    actions = []
    ts = datetime.now().strftime("%Y%m%d-%H%M%S")
    for suf in ("", "-wal"):
        src = CRYPTO_DB + suf
        if os.path.exists(src):
            shutil.copy2(src, f"{CRYPTO_DB}.bak-{ts}-watchdog{suf if suf == '' else ''}")
    con = sqlite3.connect(CRYPTO_DB, timeout=15)
    try:
        for device_id, why in stale:
            key = devices[device_id]
            n = con.execute(
                "delete from crypto_olm_session where sender_key=? and account_id=?",
                (key, HERMES_USER),
            ).rowcount
            actions.append(f"olm {device_id}: deleted {n} session(s) ({why})")
        n = con.execute(
            "delete from crypto_megolm_outbound_session"
            " where room_id=? and account_id=?", (ROOM_ID, HERMES_USER),
        ).rowcount
        actions.append(f"outbound megolm {ROOM_ID[:12]}...: deleted {n} (forces rotation)")
        con.commit()
    finally:
        con.close()
    # Probe message through the gateway itself: renegotiates the olm
    # sessions (fresh pubkey claim) and shares a new group session.
    probe = ("Watchdog E2EE (tower) : renegociation des sessions de cles "
             "apres perte detectee cote backup serveur. Ignore ce message.")
    out = subprocess.run(
        [HERMES_BIN, "send", "-t", f"matrix:{ROOM_ID}", probe],
        capture_output=True, text=True, timeout=120,
    )
    actions.append(f"sonde envoyee (rc={out.returncode})")
    return actions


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
        # Backup check proves the share path is broken: reset EVERY
        # @marc device's olm session (the broken one cannot be told
        # apart from the store alone) plus the outbound megolm session,
        # then probe. Healthy devices just renegotiate a fresh session.
        reset = stale + [(dev, "reset_all (backup missing)")
                          for dev in devices if dev not in {d for d, _ in stale}]
        lines.append("reparation:")
        for action in repair(reset, devices):
            lines.append(f"  - {action}")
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
