#!/usr/bin/env python3
# system-health-guard: detect services that start again and again (a "slow" crash
# loop, which systemd's default start limit misses because each attempt lasts
# longer than the 10 s window) and stop them before they burn the CPU, then
# report through Gotify (which the gotify-matrix relay copies into the Matrix
# room, so marc sees it on the phone and in Element).
#
# Design notes:
#  - The signal is "ExecMainStartTimestamp changed", not NRestarts: an external
#    supervisor (Sablier, docker restart, a script) also starts units, and those
#    starts never increment NRestarts.
#  - Auto-stop needs two independent signals: a start churn AND CPU actually
#    burnt (or systemd itself in auto-restart). A unit that loads config files
#    three times in a minute is not a runaway.
#  - Silence is the normal state: one message per event, not a banner per tick.
#
# All messages delivered to marc are in French; code and comments in English.
from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor

import yaml  # provided by python3.withPackages (pyyaml)

SYSTEMCTL = "/run/current-system/systemd/bin/systemctl"
if not os.path.exists(SYSTEMCTL):
    SYSTEMCTL = "/run/current-system/sw/bin/systemctl"

DEFAULTS = {
    "loop_window_s": 600,  # a unit starting 5 times in 10 min is looping
    "loop_min_starts": 5,
    "loop_min_cores": 0.15,  # ... and must burn CPU to be worth a stop
    "loop_dedup_s": 1800,
    "max_stops_per_unit": 2,  # per 6 h, then we only report
    "failed_dedup_s": 6 * 3600,
    "hot_cores": 3.0,  # sustained CPU on a single unit
    "hot_ticks": 5,
    "hot_dedup_s": 2 * 3600,
    "never_stop": [
        r"^systemd-",
        r"^dbus",
        r"^user@",
        r"^getty",
        r"^sshd",
        r"^tailscaled",
        r"^k3s",
        r"^containerd",
        r"^postgresql",
        r"^hermes",  # the agent stack: stopping it kills the alerting itself
        r"^newt",
        r"^pangolin",
        r"^sablier",
        r"^synapse",
        r"^nginx",
        r"^gotify",
        r"^zitadel",
        r"^vaultwarden",
        r"^immich-",  # has its own window and a job queue
        r"^nix-",
        r"^atticd",
        r"^zfs",
        r"^network",
        r"^firewall",
        r"^nixos-",
        r"^hermes-once3",
        r"^podman\.service",
    ],
    "hot_ignore": [
        r"^nix-",
        r"^k3s",
        r"^postgresql",
        r"^podman",
        r"^atticd",
        r"^immich-",
        r"^beef",
        r"^synapse",
        r"^windmill",
        r"^nixos-",
        r"^hermes",
    ],
}


def log(msg: str) -> None:
    print(f"system-health-guard: {msg}", flush=True)


def sh(args: list[str], timeout: int = 30) -> str:
    try:
        res = subprocess.run(
            args, capture_output=True, text=True, timeout=timeout, check=False
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        log(f"command failed ({args[0]}): {exc}")
        return ""
    if res.returncode != 0:
        log(f"command rc={res.returncode}: {' '.join(args)} :: {res.stderr.strip()[:200]}")
    return res.stdout


def list_services() -> list[dict]:
    out = sh([SYSTEMCTL, "list-units", "--type=service", "--all", "--no-pager", "--output=json"])
    try:
        return json.loads(out or "[]")
    except json.JSONDecodeError:
        log("list-units returned invalid JSON")
        return []


def show_props(units: list[str]) -> dict[str, dict]:
    """Query every unit through a few parallel systemctl calls.

    One call for 306 units takes ~9 s (DBus round-trips per unit); chunks of 40
    across 8 threads bring it under a second, which matters for a 60 s tick.
    """
    if not units:
        return {}
    props = [
        "Id",
        "Description",
        "ActiveState",
        "SubState",
        "ExecMainStartTimestamp",
        "NRestarts",
        "ControlGroup",
    ]
    chunks = [units[i : i + 40] for i in range(0, len(units), 40)]

    def one(chunk: list[str]) -> str:
        args = [SYSTEMCTL, "show", "--no-pager", *(f"-p{p}" for p in props), *chunk]
        return sh(args, timeout=60)

    result: dict[str, dict] = {}
    with ThreadPoolExecutor(max_workers=8) as pool:
        for out in pool.map(one, chunks):
            current: dict[str, str] = {}
            for line in out.splitlines():
                if not line.strip():
                    if current.get("Id"):
                        result[current["Id"]] = current
                    current = {}
                    continue
                key, _, value = line.partition("=")
                current[key] = value
            if current.get("Id"):
                result[current["Id"]] = current
    return result


def read_cpu_cores(cgroup: str, previous: float | None, dt: float) -> tuple[float, float | None]:
    """Return (cores over dt, usage_usec snapshot) for a cgroup path."""
    if not cgroup:
        return 0.0, previous
    stat = f"/sys/fs/cgroup{cgroup}/cpu.stat"
    try:
        with open(stat, encoding="utf-8") as handle:
            usage = next(
                int(line.split()[1]) for line in handle if line.startswith("usage_usec")
            )
    except (OSError, StopIteration):
        return 0.0, previous
    if previous is None or dt <= 0:
        return 0.0, float(usage)
    return max(0.0, (usage - previous) / 1e6 / dt), float(usage)


def notify(title: str, message: str, priority: int = 6) -> bool:
    """Deliver one alert.

    The transport is an external notifier (SHG_NOTIFY_CMD): on tower it is a
    wrapper that drops to user hermes and runs `hermes send --to matrix:<room>`,
    the same proven path as the gotify-matrix relay. Gotify itself moved to the
    VPS on 20/11/2026 and the local token no longer authenticates, so Matrix is
    the channel that actually reaches marc's phone. The text is passed on stdin
    to avoid any quoting problem with long multi-line messages.
    """
    text = f"{title}\n\n{message}"
    cmd = os.environ.get("SHG_NOTIFY_CMD", "").strip()
    if not cmd:
        log(f"no notifier configured (SHG_NOTIFY_CMD), alert in the journal only: {text.replace(chr(10), ' | ')}")
        return False
    for attempt in (1, 2):
        try:
            res = subprocess.run(
                shlex.split(cmd), input=text, text=True, capture_output=True, timeout=120, check=False
            )
            if res.returncode == 0:
                return True
            log(f"notifier rc={res.returncode}: {res.stderr.strip()[:200]}")
        except (OSError, subprocess.TimeoutExpired) as exc:
            log(f"notifier failed: {exc}")
        time.sleep(3)
    log(f"ALERT NOT DELIVERED: {text.replace(chr(10), ' | ')}")
    return False


class Guard:
    def __init__(self, settings: dict, state_dir: str, dry_run: bool):
        self.tick = int(time.time())
        self.s = settings
        self.dry = dry_run
        self.state_path = os.path.join(state_dir, "state.yaml")
        self.state = self._load()
        self.actions: list[str] = []
        self.alerts: list[tuple[str, str, int]] = []

    def _load(self) -> dict:
        try:
            with open(self.state_path, encoding="utf-8") as handle:
                data = yaml.safe_load(handle) or {}
        except (OSError, yaml.YAMLError):
            data = {}
        data.setdefault("version", 1)
        data.setdefault("units", {})
        data.setdefault("baselined", False)
        return data

    def _save(self) -> None:
        if self.dry:
            return
        tmp = f"{self.state_path}.tmp"
        with open(tmp, "w", encoding="utf-8") as handle:
            yaml.safe_dump(self.state, handle, sort_keys=True)
        os.replace(tmp, self.state_path)

    def _unit_state(self, unit: str) -> dict:
        return self.state["units"].setdefault(unit, {})

    def _dt(self) -> float:
        last = self.state.get("last_tick")
        self.state["last_tick"] = self.tick
        if not last:
            return 0.0
        return max(1.0, min(600.0, self.tick - float(last)))

    def _stop(self, unit: str, reason: str) -> bool:
        if self.dry:
            self.actions.append(f"systemctl stop {unit}  ({reason})")
            return True
        out = sh([SYSTEMCTL, "stop", unit], timeout=120)
        log(f"stopped {unit}: {reason}")
        return True

    def check_loops(self, props: dict[str, dict], cores: dict[str, float]) -> None:
        window = self.s["loop_window_s"]
        min_starts = self.s["loop_min_starts"]
        for unit, prop in props.items():
            if prop.get("ActiveState") not in {"active", "activating", "failed"}:
                continue
            start = (prop.get("ExecMainStartTimestamp") or "").strip()
            if not start:
                continue
            entry = self._unit_state(unit)
            starts: list[int] = [
                int(ts) for ts in entry.get("starts", []) if int(ts) >= self.tick - 6 * window
            ]
            if entry.get("last_start") != start:
                entry["last_start"] = start
                starts.append(self.tick)
            entry["starts"] = starts[-40:]
            recent = [ts for ts in starts if ts >= self.tick - window]
            if len(recent) < min_starts:
                continue
            burned = cores.get(unit, 0.0)
            restarting = prop.get("SubState") == "auto-restart"
            if burned < self.s["loop_min_cores"]:
                # CPU is the ONLY signal that justifies a stop. Churn that
                # costs nothing is not the bug we hunt: a reverse tunnel that
                # retries every 10 s while its peer sleeps burns ~0.01 core, and
                # cutting it would kill a service marc expects to come back by
                # itself. Measured 05/12/2026: an earlier version stopped
                # mac-mcp-chrome-tunnel and phone-mcp-tunnel at "0.00 core"
                # simply because systemd was in auto-restart. The state detail
                # below still reports the auto-restart, it just does not act.
                continue

            blocked = any(re.search(pat, unit) for pat in self.s["never_stop"])
            stops = [int(ts) for ts in entry.get("stops", []) if int(ts) >= self.tick - 6 * 3600]
            alert_key = entry.get("alerted_loop")
            already = alert_key and self.tick - int(alert_key) < self.s["loop_dedup_s"]
            if already:
                continue

            detail = (
                f"{len(recent)} démarrages en {window // 60} min "
                f"(état {prop.get('ActiveState')}/{prop.get('SubState')}), "
                f"{burned:.2f} cœur consommé au dernier tick"
            )
            if not blocked and len(stops) < self.s["max_stops_per_unit"]:
                self._stop(unit, "crash loop")
                stops.append(self.tick)
                entry["stops"] = stops[-12:]
                title = "🛑 Boucle de redémarrage arrêtée (tower)"
                body = (
                    f"{unit}\n{detail}\n\n"
                    f"Arrêté pour protéger le CPU. Pour revenir :\n"
                    f"  sudo systemctl reset-failed {unit} && sudo systemctl start {unit}\n"
                    f"(après avoir corrigé la cause, sinon il rebouclera)"
                )
            else:
                why = "unité protégée" if blocked else "déjà arrêtée récemment"
                title = "🛑 Boucle de redémarrage (tower)"
                body = (
                    f"{unit}\n{detail}\n\n"
                    f"PAS arrêtée automatiquement ({why}).\n"
                    f"À couper à la main : sudo systemctl stop {unit}"
                )
            entry["alerted_loop"] = self.tick
            entry["alerted_failed"] = self.tick
            self.alerts.append((title, body, 8))

    def check_failed(self, props: dict[str, dict]) -> None:
        dedup = self.s["failed_dedup_s"]
        for unit, prop in props.items():
            if prop.get("ActiveState") != "failed":
                continue
            entry = self._unit_state(unit)
            last = entry.get("alerted_failed")
            if last and self.tick - int(last) < dedup:
                continue
            if not self.state["baselined"]:
                entry["alerted_failed"] = self.tick  # do not storm on the first run
                continue
            entry["alerted_failed"] = self.tick
            self.alerts.append(
                (
                    "⚠️ Service en échec (tower)",
                    f"{unit} est en état failed (pas une boucle : il ne redémarre plus).\n"
                    f"Journal : journalctl -u {unit} -n 40",
                    5,
                )
            )

    def check_hot(self, props: dict[str, dict], cores: dict[str, float]) -> None:
        for unit, prop in props.items():
            if prop.get("ActiveState") != "active":
                continue
            if any(re.search(pat, unit) for pat in self.s["hot_ignore"]):
                continue
            entry = self._unit_state(unit)
            history = [float(c) for c in entry.get("hot", [])][: self.s["hot_ticks"]]
            history.insert(0, round(cores.get(unit, 0.0), 2))
            entry["hot"] = history[: self.s["hot_ticks"]]
            if len(history) < self.s["hot_ticks"]:
                continue
            if min(history) < self.s["hot_cores"]:
                continue
            last = entry.get("alerted_hot")
            if last and self.tick - int(last) < self.s["hot_dedup_s"]:
                continue
            entry["alerted_hot"] = self.tick
            self.alerts.append(
                (
                    "🔥 Service qui mange le CPU (tower)",
                    f"{unit} tourne à {min(history):.1f} cœurs depuis "
                    f"{self.s['hot_ticks']} minutes.\n"
                    f"Pas forcément une boucle : journalctl -u {unit} -n 40",
                    6,
                )
            )

    def run(self) -> int:
        dt = self._dt()
        services = list_services()
        # Only units that carry a main process can loop: an inactive (dead)
        # unit has no start timestamp and no CPU to measure.
        names = [
            svc["unit"]
            for svc in services
            if svc.get("unit") and svc.get("active") != "inactive"
        ]
        props = show_props(names)
        # Transient units (every `systemd-run`, including podman's healthcheck
        # probes every 30 s per container) are born "failed" when the probe
        # returns non-zero, and each one carries a random name: reporting them
        # means a fresh alert per probe, which is exactly the notification noise
        # marc rejects. systemd tags all of them "[systemd-run] ...".
        transient = {
            unit
            for unit, prop in props.items()
            if (prop.get("Description") or "").startswith("[systemd-run]")
        }
        for unit in transient:
            props.pop(unit, None)
        cores: dict[str, float] = {}
        for unit, prop in props.items():
            entry = self._unit_state(unit)
            value, snapshot = read_cpu_cores(
                prop.get("ControlGroup", ""), entry.get("cpu_usec"), dt
            )
            if snapshot is not None:
                entry["cpu_usec"] = snapshot
            cores[unit] = value

        self.check_loops(props, cores)
        self.check_failed(props)
        self.check_hot(props, cores)
        self.state["baselined"] = True
        self.state["last_tick"] = self.tick
        self._save()

        for title, body, priority in self.alerts:
            if self.dry:
                self.actions.append(f"ALERT {title} :: {body.replace(chr(10), ' | ')}")
            else:
                log(f"alert: {title} :: {body.replace(chr(10), ' | ')}")
                notify(title, body, priority)
        if self.dry and self.actions:
            for line in self.actions:
                print(line)
        return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--state-dir", default="/var/lib/system-health-guard")
    parser.add_argument("--config", default="/etc/system-health-guard.yaml")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--show-state", action="store_true")
    parser.add_argument("--print-state", action="store_true")
    args = parser.parse_args()

    settings = dict(DEFAULTS)
    try:
        with open(args.config, encoding="utf-8") as handle:
            settings.update(yaml.safe_load(handle) or {})
    except (OSError, yaml.YAMLError):
        log(f"config {args.config} unreadable, using defaults")

    if args.show_state:
        with open(os.path.join(args.state_dir, "state.yaml"), encoding="utf-8") as handle:
            print(handle.read())
        return 0

    os.makedirs(args.state_dir, exist_ok=True)
    guard = Guard(settings, args.state_dir, args.dry_run)
    try:
        rc = guard.run()
        if args.print_state:
            print(yaml.safe_dump(guard.state, sort_keys=True))
        return rc
    except Exception as exc:  # the guard must never die silently
        log(f"crash: {exc!r}")
        notify(
            "💥 system-health-guard a planté (tower)",
            f"Le garde-fou ne tourne plus correctement : {exc!r}\n"
            f"Journal : journalctl -u system-health-guard -n 40",
            8,
        )
        return 0


if __name__ == "__main__":
    sys.exit(main())
