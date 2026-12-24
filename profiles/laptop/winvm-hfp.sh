#!/usr/bin/env bash
# Windows test VM on this machine, its sound card wired to the Bluetooth headset (HFP).
# No root, and the Bluetooth radio stays with the host. Usage: winvm-hfp open|start|stop|sound|status
# `open` is for a desktop entry: starts the VM or brings its window forward, and says what it does.
# `sound` gives the headset back to the VM after another program (a datap on this machine) had it.
# WINVM_HEADSET=NAME is connected first if no headset is.
# WINVM_NET=off cuts the VM from the network (SSH from this machine still works): only sound is left.
# WINVM_DISPLAY=window opens the screen of the VM in a window (no window by default).
set -euo pipefail
V=${WINVM_DIR:-/var/lib/hermes/vms}; O=${WINVM_OVMF:-/run/libvirt/nix-ovmf}; M=${WINVM_MEM:-3072}
SSH=${WINVM_SSH_PORT:-2222}; D=${WINVM_DISPLAY:-none}
[ "${WINVM_NET:-on}" = off ] && NET=on || NET=off  # QEMU's `restrict`
[ "$D" = window ] && D=gtk,window-close=off,zoom-to-fit=on,show-menubar=off
ISO=(); [ -n "${WINVM_ISO:-}" ] && ISO=(-drive "file=$WINVM_ISO,if=none,id=iso0,format=raw,readonly=on,media=cdrom" -device usb-storage,bus=xhci.0,drive=iso0)
R=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}; U=winvm-hfp
headset() {
    read -r IN OUT < <(pw-dump | python3 -c '
import json, sys
i = o = ""
for x in json.load(sys.stdin):
    p = (x.get("info") or {}).get("props") or {}; n = p.get("node.name", "")
    if n.startswith("bluez_input.") and p.get("bluez5.loopback"): i = i or n
    if n.startswith("bluez_output.") and p.get("media.class") == "Audio/Sink": o = o or n
print(i, o)')
}
case "${1:-status}" in
  start)
    ! systemctl --user is-active -q $U || { echo "already running"; exit 0; }
    headset
    # Not connected yet: do it here. The first attempt often fails while the profiles come up.
    for _ in $(seq "${TRIES:-4}"); do
      if [ -n "$IN" ] && [ -n "$OUT" ] || [ -z "${WINVM_HEADSET:-}" ]; then break; fi
      echo "connecting $WINVM_HEADSET..."
      A=$(bluetoothctl devices | awk -v n="$WINVM_HEADSET" 'index($0, n) {print $2; exit}')
      [ -n "$A" ] || { echo "$WINVM_HEADSET is not paired with this machine"; exit 1; }
      bluetoothctl --timeout 20 connect "$A" >/dev/null 2>&1 || true
      sleep 4; headset
    done
    A="pipewire,id=a1"
    if [ -n "$IN" ] && [ -n "$OUT" ]; then
      echo "headset: $IN / $OUT"; A+=",in.name=$IN,out.name=$OUT"
    else
      echo "no Bluetooth headset connected"; [ -n "${WINVM_ANY_SOUND:-}" ] || exit 1
    fi
    exec systemd-run --user --unit=$U --collect "$(command -v qemu-system-x86_64)" \
      -name $U -machine q35,accel=kvm -cpu host -smp 4,sockets=1,cores=4,threads=1 -m "$M" \
      -drive if=pflash,format=raw,readonly=on,file="$O/edk2-x86_64-code.fd" \
      -drive if=pflash,format=raw,file="$V/OVMF_VARS.fd" \
      -device ich9-ahci,id=sata0 \
      -drive file="$V/win11.qcow2",if=none,id=disk0,format=qcow2,cache=writeback,discard=unmap \
      -device ide-hd,drive=disk0,bus=sata0.0 \
      -netdev "user,id=n0,restrict=$NET,hostfwd=tcp:127.0.0.1:$SSH-10.0.2.15:22" -device e1000,netdev=n0 \
      -device qemu-xhci,id=xhci -device usb-tablet,bus=xhci.0 -vga std -display "$D" "${ISO[@]}" \
      -audiodev "$A" \
      -device intel-hda,id=hda -device hda-duplex,bus=hda.0,audiodev=a1 \
      -rtc base=localtime,clock=host -qmp "unix:$R/$U.sock,server=on,wait=off" ;;
  open)
    say() {
      busctl --user call org.freedesktop.Notifications /org/freedesktop/Notifications org.freedesktop.Notifications \
        Notify 'susssasa{sv}i' Windows 0 distributor-logo-windows Windows "$1" 0 0 6000 >/dev/null 2>&1 || true
    }
    if systemctl --user is-active -q $U; then
      ID=$(niri msg --json windows | python3 -c '
import json, sys
print(next((w["id"] for w in json.load(sys.stdin) if sys.argv[1] in (w["title"] or "")), ""))' "$U")
      if [ -n "$ID" ]; then exec niri msg action focus-window --id "$ID"; fi
      say "Already running, without a window"; exit 0
    fi
    say "Starting, about 30 s"
    # Windows opens even when the headset (tower) is away: ordinary sound then, and no datap.
    if ! LOG=$(TRIES=2 WINVM_ANY_SOUND=1 WINVM_DISPLAY=window bash "$0" start 2>&1); then
      say "Cannot start: $(tail -n 1 <<<"$LOG")"; echo "$LOG" >&2; exit 1
    fi
    if grep -q "^no Bluetooth headset" <<<"$LOG"; then say "Started without the headset: datap will not connect. Once it is there: winvm-hfp sound"; fi ;;
  sound)
    headset; echo "headset: $IN / $OUT"
    pw-dump | python3 -c '
import json, sys
for x in json.load(sys.stdin):
    p = (x.get("info") or {}).get("props") or {}; n = p.get("node.name", "")
    if "qemu-system" in n or "qemu-system" in p.get("application.process.binary", ""):
        c = p.get("media.class", "")
        if c == "Stream/Input/Audio": print(x["id"], sys.argv[1])
        if c == "Stream/Output/Audio": print(x["id"], sys.argv[2])' "$IN" "$OUT" |
      while read -r id to; do pw-metadata "$id" target.object "$to" >/dev/null; done ;;
  stop)
    python3 - "$R/$U.sock" <<'P'
import json, socket, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); f = s.makefile("rwb"); f.readline()
for c in ("qmp_capabilities", "system_powerdown"):
    f.write(json.dumps({"execute": c}).encode() + b"\n"); f.flush(); f.readline()
P
    echo "shutdown requested" ;;
  *) systemctl --user --no-pager status $U | head -5 ;;
esac
