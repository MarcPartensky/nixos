#!/usr/bin/env python3
"""CPU usage of tower, broken down by task at several granularities.

Levels: machine -> cgroup slice -> Hermes instance (unit or login scope)
        -> process -> thread.

Reads /proc and /sys/fs/cgroup only, never signals anything.
Run as the hermes agent account (it can read every process on tower).

Installed as `hcpu`.

Usage: hcpu [seconds] [--loop] [--no-threads]
  hcpu            one snapshot over 5s, threads included
  hcpu 10         one snapshot over 10s
  hcpu --loop     refresh every sample until Ctrl-C
"""
import collections
import glob
import os
import re
import sys
import time

CLK = os.sysconf("SC_CLK_TCK")


def read(path):
    try:
        with open(path, "r", errors="ignore") as fh:
            return fh.read()
    except OSError:
        return None


def snapshot():
    """pid -> dict(comm, ticks, uid, leaf, args)"""
    table = {}
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        stat = read(f"/proc/{pid}/stat")
        if not stat:
            continue
        rp = stat.rfind(")")
        comm = stat[stat.find("(") + 1:rp]
        rest = stat[rp + 2:].split()
        ticks = int(rest[11]) + int(rest[12])
        status = read(f"/proc/{pid}/status") or ""
        m = re.search(r"^Uid:\s+(\d+)", status, re.M)
        cg = read(f"/proc/{pid}/cgroup") or ""
        cm = re.search(r"0::(/\S+)", cg)
        path = cm.group(1) if cm else "?"
        table[pid] = {
            "comm": comm,
            "ticks": ticks,
            "uid": m.group(1) if m else "?",
            "path": path,
            "leaf": path.rstrip("/").rsplit("/", 1)[-1],
            "args": (read(f"/proc/{pid}/cmdline") or "").replace("\0", " ").strip(),
        }
    return table


def thread_ticks(pid):
    out = {}
    for tid in os.listdir(f"/proc/{pid}/task"):
        stat = read(f"/proc/{pid}/task/{tid}/stat")
        if not stat:
            continue
        rp = stat.rfind(")")
        rest = stat[rp + 2:].split()
        name = (read(f"/proc/{pid}/task/{tid}/comm") or "").strip()
        out[tid] = (name, int(rest[11]) + int(rest[12]))
    return out


def cgroup_usec(path):
    txt = read(path + "/cpu.stat")
    if not txt:
        return None
    m = re.search(r"usage_usec (\d+)", txt)
    return int(m.group(1)) if m else None


def _comm(args):
    """basename of the executable in a /proc cmdline string"""
    first = args.split(" ")[0] if args else "?"
    return os.path.basename(first) or first


def label(leaf, members):
    args = [a for _, a in members]
    serve = [a for a in args if re.search(r"bin/hermes serve", a)]
    if "hermes-mobile-serve" in leaf:
        port = "?"
        for a in serve:
            m = re.search(r"--port (\d+)", a)
            if m:
                port = m.group(1)
                break
        return f"{leaf} (mobile serve :{port})"
    if "hermes-agent" in leaf:
        return f"{leaf} (gateway)"
    if "hermes-backend" in leaf:
        return f"{leaf} (backend)"
    if serve:
        a = serve[0]
        bits = []
        m = re.search(r"--port (\d+)", a)
        if m:
            bits.append(":" + m.group(1))
        m = re.search(r"ssh-session-token-file \S*/(\S+)", a)
        if m:
            bits.append("tok " + m.group(1))
        return f"{leaf} (desktop window {' '.join(bits)})"
    comms = collections.Counter(_comm(a) for _, a in members)
    return f"{leaf} ({', '.join(n for n, _ in comms.most_common(3))})"


def report(seconds, show_threads):
    # Every slice that can hold a task, whoever runs the command: the Hermes
    # units, the system, and one line per logged-in user (each Desktop window
    # and each cron worker lives under its user slice).
    roots = ["/sys/fs/cgroup/hermes.slice", "/sys/fs/cgroup/system.slice"]
    roots += sorted(glob.glob("/sys/fs/cgroup/user.slice/user-*.slice"))

    snap_a = snapshot()
    cg_a = {r: cgroup_usec(r) for r in roots}

    t0 = time.time()
    time.sleep(seconds)
    dt = time.time() - t0

    snap_b = snapshot()
    cg_b = {r: cgroup_usec(r) for r in roots}
    load = (read("/proc/loadavg") or "").split()[:3]
    ncpu = os.cpu_count()

    per_proc = {}
    for pid, p in snap_b.items():
        if pid in snap_a and p["ticks"] >= snap_a[pid]["ticks"]:
            pct = 100.0 * (p["ticks"] - snap_a[pid]["ticks"]) / (CLK * dt)
            if pct > 0.2:
                per_proc[pid] = dict(p, pct=pct)

    by_leaf = collections.defaultdict(list)
    for pid, p in per_proc.items():
        by_leaf[p["leaf"]].append((p["pct"], p["args"]))

    total = sum(p["pct"] for p in per_proc.values())
    print(f"tower CPU by task, {dt:.1f}s sample, {ncpu} threads, "
          f"load {'/'.join(load)}")
    print()
    print("LEVEL 1 machine")
    print(f"  {total:.0f}% of one core summed = {total / ncpu:.0f}% of the "
          f"{ncpu} cores (system.slice included)")
    print()
    print("LEVEL 2 cgroup slice")
    for r in roots:
        if cg_a[r] and cg_b[r]:
            pct = (cg_b[r] - cg_a[r]) / (dt * 1e6) * 100
            print(f"  {pct:6.0f}%  {r.replace('/sys/fs/cgroup/', '')}")
    print()
    print("LEVEL 3 Hermes instance (unit or login scope)")
    rows = []
    for leaf, members in by_leaf.items():
        if leaf.startswith(("hermes-", "session-", "app-")):
            rows.append((sum(p for p, _ in members),
                         label(leaf, [(p, a) for p, a in members])))
    for pct, name in sorted(rows, reverse=True):
        print(f"  {pct:6.0f}%  {name}")
    print()
    print("LEVEL 4 top processes (any user)")
    for pid, p in sorted(per_proc.items(), key=lambda kv: -kv[1]["pct"])[:12]:
        print(f"  {p['pct']:6.1f}%  pid {pid:>8}  uid {p['uid']:>4} "
              f"{p['comm'][:18]:<18} {p['args'][:64]}")
    print()
    if show_threads:
        cands = [p for p in per_proc.values()
                 if p["leaf"].startswith(("hermes-", "session-", "app-"))]
        if cands:
            hot = max(cands, key=lambda p: p["pct"])
            hot_pid = next(pid for pid, p in per_proc.items() if p is hot)
            ta = thread_ticks(hot_pid)
            t0 = time.time()
            time.sleep(min(3.0, seconds))
            tb = thread_ticks(hot_pid)
            dt2 = time.time() - t0
            rows = []
            for tid, (name, ticks) in tb.items():
                if tid in ta:
                    pct = 100.0 * (ticks - ta[tid][1]) / (CLK * dt2)
                    if pct >= 1:
                        rows.append((pct, tid, name))
            print(f"LEVEL 5 threads of the hottest Hermes task "
                  f"(pid {hot_pid}, {hot['comm']}, {hot['pct']:.0f}%)")
            for pct, tid, name in sorted(rows, reverse=True)[:10]:
                print(f"  {pct:6.1f}%  tid {tid:>8}  {name}")
            print()


def main():
    # Line-buffered so --loop keeps streaming when stdout is a pipe (ssh, tee).
    sys.stdout.reconfigure(line_buffering=True)
    argv = sys.argv[1:]
    loop = any(a in ("-l", "--loop", "-w", "--watch") for a in argv)
    show_threads = "--no-threads" not in argv
    seconds = 5.0
    for arg in argv:
        try:
            seconds = float(arg)
        except ValueError:
            pass
    while True:
        if loop:
            print("\033[H\033[2J", end="")
        report(seconds, show_threads)
        if not loop:
            return


if __name__ == "__main__":
    try:
        main()
    except (KeyboardInterrupt, BrokenPipeError):
        pass
