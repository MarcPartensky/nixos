#!/usr/bin/env python3
"""CS 1.6 control page + HLDS launcher for tower.

Sablier only wakes on HTTP, so this page is the door: opening it (tailnet
``https://cs16`` or cs16.marcpartensky.com behind the sablier-sd-cs16
middleware) starts the HLDS process, and the server stops itself when it has
been empty for ``EMPTY_STOP_SECONDS``. The game traffic itself is plain UDP
27015, never proxied: a CS client joins ``connect <ip>:27015`` directly with
the tailnet IP of tower (or whatever TCP/UDP tunnel marc uses that day).

State lives in /var/lib/cs16 (StateDirectory of the unit): the SteamCMD
download of app 90 (~1 GB) and HOME/.steam for the client identity. The
binaries come from SteamCDN at first start (Valve's own installer, login
anonymous, HLDS is free) and are validated on every start with
``app_update 90 validate`` so the tree can be wiped and rebuilt by hand.
"""

import json
import os
import shutil
import socket
import struct
import subprocess
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE = os.environ.get("CS16_STATE", "/var/lib/cs16")
HLDS_DIR = os.path.join(STATE, "hlds")
STEAMCMD_DIR = os.path.join(STATE, "steamcmd")
GAME_PORT = int(os.environ.get("CS16_GAME_PORT", "27015"))
HTTP_PORT = int(os.environ.get("CS16_HTTP_PORT", "9199"))
STEAM_RUN = os.environ.get("CS16_STEAM_RUN", "")
MAXPLAYERS = os.environ.get("CS16_MAXPLAYERS", "16")
HOSTNAME = os.environ.get("CS16_HOSTNAME", "tower cs16")
EMPTY_STOP_SECONDS = int(os.environ.get("CS16_EMPTY_STOP_SECONDS", "600"))
STEAMCMD_URL = "https://steamcdn-a.akamaihd.net/client/installer/steamcmd_linux.tar.gz"

lock = threading.Lock()
state = {
    "phase": "stopped",  # stopped | installing | starting | running | error
    "log": [],
    "started_at": None,
    "empty_since": None,
    "error": None,
    "hlds_pid": None,
    "empty_stop_seconds": EMPTY_STOP_SECONDS,
}


def slog(msg):
    line = f"{time.strftime('%H:%M:%S')} {msg}"
    state["log"] = (state["log"] + [line])[-60:]
    print(line, flush=True)


def installed():
    return os.path.isfile(os.path.join(HLDS_DIR, "cstrike", "liblist.gam")) and os.path.isfile(
        os.path.join(HLDS_DIR, "hlds_run")
    )


def ensure_steamcmd():
    script = os.path.join(STEAMCMD_DIR, "steamcmd.sh")
    if os.path.isfile(script):
        return script
    os.makedirs(STEAMCMD_DIR, exist_ok=True)
    archive = os.path.join(STATE, "steamcmd.tar.gz")
    slog("downloading steamcmd")
    urllib.request.urlretrieve(STEAMCMD_URL, archive)
    shutil.unpack_archive(archive, STEAMCMD_DIR)
    return script


def run_steamcmd_install():
    steamcmd = ensure_steamcmd()
    subprocess.run(
        [STEAM_RUN, steamcmd, "+quit"],
        cwd=STEAMCMD_DIR,
        check=False,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=600,
    )
    slog("app_update 90 (cstrike) ...")
    proc = subprocess.run(
        [
            STEAM_RUN,
            steamcmd,
            "+force_install_dir",
            HLDS_DIR,
            "+login",
            "anonymous",
            "+app_set_config",
            "90",
            "mod",
            "cstrike",
            "+app_update",
            "90",
            "validate",
            "+quit",
        ],
        cwd=STEAMCMD_DIR,
        capture_output=True,
        text=True,
        timeout=1800,
    )
    tail = (proc.stdout or "")[-2000:]
    if "Success! App '90' fully installed" not in tail and proc.returncode != 0:
        raise RuntimeError(f"steamcmd failed rc={proc.returncode}: {tail[-400:]}")


def a2s_info(port):
    """One A2S_INFO query; returns dict (players/maxplayers/map) or None."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(2.0)
    try:
        sock.sendto(b"\xff\xff\xff\xffTSource Engine Query\x00", ("127.0.0.1", port))
        data, _ = sock.recvfrom(8192)
    except OSError:
        return None
    finally:
        sock.close()
    if len(data) < 6 or data[:4] != b"\xff\xff\xff\xff" or data[4:5] != b"I":
        return None
    body = data[5:]
    fields = []
    rest = body
    for _ in range(5):
        end = rest.find(b"\x00")
        if end < 0:
            return None
        fields.append(rest[:end].decode("utf-8", "replace"))
        rest = rest[end + 1 :]
    # fields: name, map, folder, game ; then appid(2) players maxplayers bots ...
    if len(rest) < 7:
        return None
    players, maxplayers = rest[2], rest[3]
    return {"name": fields[0], "map": fields[1], "players": players, "maxplayers": maxplayers}


class HldsProcess:
    # steam-run wraps the real binary in bubblewrap, and hlds_run re-execs
    # itself once (the "restart in 10 seconds" path after a Steam init
    # failure): the long-lived process is a grandchild, so liveness and
    # signals go through hlds_run's own -pidfile, not the Popen pid. hlds_run
    # writes it next to the binary (cwd), and keeps it current across
    # restarts; the wrapper shell sits in its own session (start_new_session)
    # so stop() can also signal the group as a fallback.
    PIDFILE = os.path.join(HLDS_DIR, "hlds.pid")

    def __init__(self):
        self.proc = None

    def start(self):
        os.makedirs(HLDS_DIR, exist_ok=True)
        self.proc = subprocess.Popen(
            [
                STEAM_RUN,
                "./hlds_run",
                "-game",
                "cstrike",
                "-pidfile",
                self.PIDFILE,
                "-strictportbind",
                "-ip",
                "0.0.0.0",
                "-port",
                str(GAME_PORT),
                "-maxplayers",
                MAXPLAYERS,
                "+map",
                "de_dust2",
                "+hostname",
                HOSTNAME,
            ],
            cwd=HLDS_DIR,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        return self.proc

    def _pid(self):
        try:
            with open(self.PIDFILE) as fh:
                return int(fh.read().strip())
        except (OSError, ValueError):
            return None

    def alive(self):
        pid = self._pid()
        if pid is None:
            return False
        try:
            os.kill(pid, 0)
        except OSError:
            return False
        return True

    def stop(self):
        pid = self._pid()
        if pid is not None:
            try:
                os.kill(pid, 15)
            except OSError:
                pass
            for _ in range(30):
                if not self.alive():
                    break
                time.sleep(0.5)
            if self.alive():
                try:
                    os.kill(pid, 9)
                except OSError:
                    pass
        if self.proc is not None and self.proc.poll() is None:
            try:
                os.killpg(self.proc.pid, 15)
            except OSError:
                pass
        self.proc = None
        try:
            os.unlink(self.PIDFILE)
        except OSError:
            pass


hlds = HldsProcess()


def worker_start():
    with lock:
        if state["phase"] in ("starting", "installing", "running"):
            return
        state["phase"] = "installing" if not installed() else "starting"
        state["error"] = None
    try:
        if not installed():
            run_steamcmd_install()
        with lock:
            state["phase"] = "starting"
        hlds.start()
        slog("hlds launching")
        for _ in range(60):
            if a2s_info(GAME_PORT):
                break
            if hlds.proc.poll() is not None and not hlds.alive():
                raise RuntimeError(f"hlds exited early rc={hlds.proc.returncode}")
            time.sleep(1)
        else:
            raise RuntimeError("hlds did not answer A2S_INFO within 60s")
        with lock:
            state["phase"] = "running"
            state["started_at"] = time.time()
            state["empty_since"] = None
        slog("server is up")
    except Exception as exc:  # noqa: BLE001 - surfaced on the page
        slog(f"start failed: {exc}")
        hlds.stop()
        with lock:
            state["phase"] = "error" if installed() else "stopped"
            state["error"] = str(exc)


def worker_watchdog():
    while True:
        time.sleep(15)
        with lock:
            if state["phase"] != "running":
                continue
        info = a2s_info(GAME_PORT)
        if not hlds.alive() and info is None:
            with lock:
                if state["phase"] == "running":
                    state["phase"] = "stopped"
                    state["empty_since"] = None
            slog("hlds died, marked stopped")
            continue
        if info is None:
            continue
        now = time.time()
        with lock:
            if info["players"] > 0:
                state["empty_since"] = None
            elif state["empty_since"] is None:
                state["empty_since"] = now
            idle = now - state["empty_since"]
        if info["players"] == 0 and idle >= EMPTY_STOP_SECONDS:
            slog(f"empty for {int(idle)}s, stopping the server")
            hlds.stop()
            with lock:
                state["phase"] = "stopped"
                state["empty_since"] = None
                state["started_at"] = None


PAGE = """<!doctype html>
<meta charset=utf-8>
<meta name=viewport content="width=device-width,initial-scale=1">
<title>CS 1.6 - tower</title>
<style>
 body{background:#1e1e2e;color:#cdd6f4;font:16px system-ui;margin:2rem;max-width:44rem}
 h1{font-size:1.4rem} code{background:#313244;padding:.15em .4em;border-radius:6px}
 .log{background:#181825;border:1px solid #45475a;border-radius:10px;padding:1rem;white-space:pre-wrap;font:13px monospace}
 button{background:#b4befe;color:#1e1e2e;border:0;border-radius:10px;padding:.6rem 1.2rem;font:600 16px system-ui;cursor:pointer}
 button[disabled]{opacity:.4}
 .ok{color:#a6e3a1}.warn{color:#f9e2af}.err{color:#f38ba8}
</style>
<h1>Counter-Strike 1.6 - tower</h1>
<p>Etat : <b id=st>...</b> <span id=info></span></p>
<p>Pour jouer (client CS 1.6) : <code>connect &lt;ip tailnet de tower&gt;:27015</code>
- le serveur ecoute sur le UDP/tailnet de cette machine, jamais a travers Sablier.</p>
<p><button id=start>Demarrer le serveur</button>
 <button id=stop>Arreter</button></p>
<p class=warn>Le serveur s'arrete tout seul apres
{empty} min sans joueur.</p>
<pre class=log id=log></pre>
<script>
const $=id=>document.getElementById(id);
async function poll(){{
  try{{
    const s=await(await fetch('/status')).json();
    $('st').textContent=s.phase;
    $('st').className=s.phase=='running'?'ok':s.phase=='error'?'err':'warn';
    $('info').textContent=s.info?`(${"${s.info.players}"}/${"${s.info.maxplayers}"} sur ${"${s.info.map}"})`:'';
    $('start').disabled=['starting','installing','running'].includes(s.phase);
    $('stop').disabled=s.phase=='stopped';
    $('log').textContent=s.log.join('\\n');
  }}catch(e){{$('st').textContent='page injoignable'}};
}}
$('start').onclick=async()=>{{await fetch('/start',{{method:'POST'}});poll();}};
$('stop').onclick=async()=>{{await fetch('/stop',{{method:'POST'}});poll();}};
poll(); setInterval(poll,3000);
</script>
"""


class Handler(BaseHTTPRequestHandler):
    def _json(self, obj):
        body = json.dumps(obj).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _status(self):
        with lock:
            snap = dict(state)
        snap["info"] = a2s_info(GAME_PORT) if snap["phase"] == "running" else None
        snap["installed"] = installed()
        return snap

    def do_GET(self):
        if self.path == "/status":
            self._json(self._status())
        elif self.path == "/healthz":
            body = b"ok"
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif self.path == "/":
            body = PAGE.format(empty=max(1, EMPTY_STOP_SECONDS // 60)).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_error(404)

    def do_POST(self):
        if self.path == "/start":
            threading.Thread(target=worker_start, daemon=True).start()
            self._json(self._status())
        elif self.path == "/stop":
            hlds.stop()
            with lock:
                state["phase"] = "stopped"
                state["empty_since"] = None
                state["started_at"] = None
            slog("stopped by request")
            self._json(self._status())
        else:
            self.send_error(404)

    def log_message(self, fmt, *args):
        print(f"{self.address_string()} {fmt % args}", flush=True)


def main():
    os.makedirs(STATE, exist_ok=True)
    threading.Thread(target=worker_watchdog, daemon=True).start()
    ThreadingHTTPServer(("127.0.0.1", HTTP_PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
