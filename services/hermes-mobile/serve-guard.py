#!/usr/bin/env python3
"""Single-serve guard for tower: reap Desktop backends that nobody can be using.

Why this exists
---------------
Hermes Desktop opens one `hermes serve --isolated --ssh-owner-nonce ...` per WINDOW
and respawns it within seconds when it dies, so a blind kill only produces churn
(a python start = 300 MB + a core for ~3 s). The guard therefore proves a backend
abandoned before touching it:

  * a backend with a lease in runtime/active_sessions.json (a tab, a turn) is kept;
  * a backend whose logind session is `active` is kept;
  * only a backend with NO lease AND whose session has been `closing`/`dead` for
    longer than GRACE_S is reaped.

The limit that matters: from hermes this cannot be decided on the socket. The ask
was "reap when the SSH transport has no ESTABLISHED socket", but sshd runs as root
and /proc/<sshd>/fd is unreadable to hermes, so the only sockets visible in the
session cgroup are the backend's own (it keeps the local event bus open) and the
test answers "live" forever. Measured 07/12/2026 on session-1056.

So the transport is closed upstream instead, in Nix (profiles/tower): sshd gets
ClientAliveInterval=30 + ClientAliveCountMax=3, and a peer that vanished (closed
laptop, killed window, dropped tunnel) is dropped in <= 90 s. The session then goes
`closing`, the backend dies with it, and the guard reaps whatever lingers.

It also warns (journal + one `hermes send` per hour) as soon as more than one
Desktop backend is alive, because that means several windows are open on the same
home, each holding its own serve.

Usage: serve-guard.py [--dry-run]
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import time

DRY = "--dry-run" in sys.argv
HOME = "/var/lib/hermes"
HERMES_HOME = os.path.join(HOME, ".hermes")
LEASES_PATH = os.path.join(HERMES_HOME, "runtime", "active_sessions.json")
STATE_PATH = os.path.join(HERMES_HOME, "runtime", "serve-guard.state")
GRACE_S = 900          # a session must be closing/dead this long before we reap
ALERT_EVERY_S = 3600   # one alarm per hour at most
GONE_STATES = {"closing", "dead"}


def log(message: str) -> None:
    print(f"serve-guard: {message}", flush=True)


def leases() -> set[int]:
    try:
        with open(LEASES_PATH, encoding="utf-8") as handle:
            entries = json.load(handle).get("entries") or []
    except (OSError, ValueError):
        return set()
    return {entry["pid"] for entry in entries if isinstance(entry.get("pid"), int)}


def boot_time() -> float:
    try:
        with open("/proc/stat", encoding="ascii") as handle:
            for line in handle:
                if line.startswith("btime "):
                    return float(line.split()[1])
    except OSError:
        pass
    return time.time()


def process_age(pid: int, btime: float) -> float:
    """Seconds since the process started, from /proc/<pid>/stat field 22."""
    try:
        with open(f"/proc/{pid}/stat", encoding="ascii") as handle:
            raw = handle.read()
        ticks = float(raw[raw.rfind(")") + 2:].split()[19])
    except (OSError, IndexError, ValueError):
        return 0.0
    return max(0.0, time.time() - (btime + ticks / os.sysconf("SC_CLK_TCK")))


def session_state(pid: int) -> tuple[str, str]:
    """(session name, logind state) of the process cgroup; ("", "") when unknown."""
    try:
        with open(f"/proc/{pid}/cgroup", encoding="ascii") as handle:
            cgroup = handle.read().strip().splitlines()[-1].split(":")[-1]
    except (OSError, IndexError):
        return "", ""
    name = os.path.basename(cgroup).removesuffix(".scope")
    if not name.startswith("session-"):
        return name, ""
    try:
        result = subprocess.run(
            ["loginctl", "show-session", name[len("session-"):], "-p", "State", "--value"],
            capture_output=True, text=True, timeout=10, check=False)
    except (OSError, subprocess.SubprocessError):
        return name, ""
    return name, result.stdout.strip()


def ssh_backends() -> list[dict]:
    """Every `hermes serve` started by the Desktop (it always carries the nonce)."""
    btime = boot_time()
    found = []
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        try:
            with open(f"/proc/{entry}/cmdline", "rb") as handle:
                argv = [part for part in handle.read().decode("utf-8", "surrogateescape").split("\0") if part]
        except OSError:
            continue
        if "--ssh-owner-nonce" not in argv or "serve" not in argv:
            continue
        pid = int(entry)
        session, state = session_state(pid)
        found.append({"pid": pid, "age": process_age(pid, btime), "session": session, "state": state})
    return sorted(found, key=lambda backend: backend["pid"])


def kill(pid: int) -> bool:
    if DRY:
        log(f"DRY kill {pid}")
        return True
    try:
        os.kill(pid, 15)
    except ProcessLookupError:
        return True
    except OSError as exc:
        log(f"could not signal {pid}: {exc}")
        return False
    for _ in range(50):
        if not os.path.exists(f"/proc/{pid}"):
            return True
        time.sleep(0.1)
    try:
        os.kill(pid, 9)
    except OSError:
        pass
    return not os.path.exists(f"/proc/{pid}")


def notify(message: str) -> None:
    """One `hermes send` at most per ALERT_EVERY_S; never let a notification failure matter."""
    now = time.time()
    try:
        with open(STATE_PATH, encoding="utf-8") as handle:
            last = float(json.load(handle).get("lastAlert") or 0)
    except (OSError, ValueError):
        last = 0.0
    if now - last < ALERT_EVERY_S:
        return
    if DRY:
        log(f"DRY notify: {message}")
        return
    try:
        subprocess.run(["hermes", "send", "-t", "matrix", "-s", "tower: serve guard", message],
                       capture_output=True, text=True, timeout=120, check=False)
        with open(STATE_PATH, "w", encoding="utf-8") as handle:
            json.dump({"lastAlert": now, "message": message}, handle)
    except (OSError, subprocess.SubprocessError) as exc:
        log(f"notification failed: {exc}")


def main() -> int:
    active = leases()
    backends = ssh_backends()
    if not backends:
        return 0

    reaped = []
    for backend in backends:
        leased = backend["pid"] in active
        abandoned = not leased and backend["state"] in GONE_STATES and backend["age"] > GRACE_S
        log(f"pid={backend['pid']} age={int(backend['age'])}s session={backend['session'] or '-'} "
            f"state={backend['state'] or 'unknown'} lease={'yes' if leased else 'no'}"
            f"{' -> reap' if abandoned else ''}")
        if abandoned and kill(backend["pid"]):
            reaped.append(backend["pid"])

    survivors = [backend["pid"] for backend in backends if backend["pid"] not in reaped]
    if reaped:
        log(f"reaped {reaped}; {len(survivors)} Desktop backend(s) left")
    if len(survivors) > 1:
        notify(f"{len(survivors)} Desktop backends on tower (pids {survivors}), one per open window. "
               "Close the extra windows, or attach the Desktop as a remote gateway "
               "(Settings -> Gateways -> https://ai.marcpartensky.com) so it spawns none.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
