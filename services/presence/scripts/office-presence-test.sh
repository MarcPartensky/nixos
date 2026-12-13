#!/usr/bin/env bash
# End-to-end test of the presence location algorithm, without touching the live
# service: a fake `ssh`, `tailscale` and `ss` in PATH feed the real binary, and
# each scenario asserts the location/verdict the service publishes.
#
#   scripts/office-presence-test.sh [path-to-presence-binary]
#
# Scenarios: home, office via the phone egress address, office via the Mac's
# gateway, Mac left at home (the old office false positive), and the learning
# of the office egress address (trusted after 2 distinct days).
set -uo pipefail

BIN=${1:-/nix/store/46v5ip1zplmb77v1zsi8x0q1dlbp2wmz-presence-0.1.0/bin/presence}
n=0
WORK=$(mktemp -d "${TMPDIR:-/tmp}/presence-e2e.XXXXXX")
SHIM=$WORK/bin
mkdir -p "$SHIM"

# ---------------------------------------------------------------- shims
# ssh: value-taking options are consumed, the first remaining token is the
# host, the second the remote command. The host decides which canned output
# is returned, exactly like the real probe would see over the network.
cat >"$SHIM/ssh" <<'SH'
#!/usr/bin/env bash
host=""; cmd=""; skip=0
for a in "$@"; do
  if [ "$skip" = 1 ]; then skip=0; continue; fi
  case "$a" in
    -o|-O|-p|-l|-i|-F|-S|-L|-R|-W|-b|-c|-e|-m|-E|-D|-J|-Q) skip=1; continue ;;
    -*) continue ;;
  esac
  if [ -z "$host" ]; then host="$a"; else cmd="$a"; fi
done
case "$host" in
  phone*) [ "${PHONE_MODE:-on}" = off ] && exit 255; cat "$SCEN/phone.txt" ;;
  mac*)   [ "${MAC_MODE:-on}" = off ] && exit 255; cat "$SCEN/mac.txt" ;;
  *) exit 255 ;;
esac
SH

cat >"$SHIM/tailscale" <<'SH'
#!/usr/bin/env bash
cat "$SCEN/ts.json"
SH

cat >"$SHIM/ss" <<'SH'
#!/usr/bin/env bash
exit 0
SH

chmod +x "$SHIM"/*

# ---------------------------------------------------------------- fixtures
# The Mac probe output, as MAC_CMD prints it.
mac_home='hidle_ns=3000000000
display=on
console_user=marc
gw=192.168.1.1
gw_mac=74:37:5f:a1:dd:70
lid=No
power=ac'

mac_home_idle='hidle_ns=3000000000000
display=off
console_user=marc
gw=192.168.1.1
gw_mac=74:37:5f:a1:dd:70
lid=Yes
power=batt'

mac_office='hidle_ns=900000000000
display=off
console_user=marc
gw=10.20.0.1
gw_mac=24:2d:6c:df:87:92
lid=Yes
power=batt'

# phone in the pocket: screen off, so it never counts as the active device
# the phone reports its own egress address (works even when tailscale relays)
phone_office_ip='screen_state=0
device_state=0:DEFAULT
battery=3
plug=0
net_ip=203.0.113.44'
phone_home_ip='screen_state=0
device_state=0:DEFAULT
battery=3
plug=0
net_ip=192.168.1.102'
phone_on='screen_state=0
device_state=0:DEFAULT
battery=Charging
plug=1'

ts_home='{"Self":{"Addrs":["192.168.1.200:41641"]},"Peer":{"p":{"HostName":"Xiaomi 13T Pro","Online":true,"CurAddr":"192.168.1.102:41641"}}}'
ts_away='{"Self":{"Addrs":["192.168.1.200:41641"]},"Peer":{"p":{"HostName":"Xiaomi 13T Pro","Online":true,"CurAddr":"172.56.160.102:41641"}}}'
ts_office='{"Self":{"Addrs":["192.168.1.200:41641"]},"Peer":{"p":{"HostName":"Xiaomi 13T Pro","Online":true,"CurAddr":"203.0.113.44:41641"}}}'
ts_none='{"Self":{"Addrs":["192.168.1.200:41641"]},"Peer":{"p":{"HostName":"Xiaomi 13T Pro","Online":false,"CurAddr":""}}}'

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
ko() { fail=$((fail + 1)); printf '  FAIL %s\n     %s\n' "$1" "${2:-}"; }

# run_scenario <name> <mac: on|off> <phone: on|off> <mac fixture> <ts fixture> [office ip list]
run_scenario() {
  local name=$1 mac_mode=$2 phone_mode=$3 mac_fx=$4 ts_fx=$5 ips=${6:-} phone_fx=${7:-}
  SCEN=$WORK/$name
  mkdir -p "$SCEN"
  printf '%s\n' "$mac_fx" >"$SCEN/mac.txt"
  printf '%s\n' "${phone_fx:-$phone_on}" >"$SCEN/phone.txt"
  printf '%s\n' "$ts_fx" >"$SCEN/ts.json"
  # a state dir per scenario, with the automation windows the tower uses
  STATE=$SCEN/state
  mkdir -p "$STATE/ssh"
  printf '%s' '{"automation_windows":[{"days":"*","start":"00:00","end":"23:59"}]}' >"$STATE/presence.json"
  export SCEN STATE
  # one port per scenario: a leftover process must never answer for the next one
  n=$((n + 1))
  local port=$((19140 + n))
  env -i \
    PATH="$SHIM:/run/current-system/sw/bin:/usr/bin:/bin" \
    TZ=America/New_York \
    SCEN="$SCEN" \
    MAC_MODE="$mac_mode" PHONE_MODE="$phone_mode" \
    PRESENCE_STATE_DIR="$STATE" \
    HERMES_HOME="$SCEN/hermes" \
    PRESENCE_PORT=$port PRESENCE_HOST=127.0.0.1 \
    PRESENCE_MAC_HOST=maclan PRESENCE_MAC_FALLBACK=mac PRESENCE_PHONE_HOST=phone \
    PRESENCE_HOME_GW=74:37:5f:a1:dd:70 \
    PRESENCE_OFFICE_GW=24:2d:6c:df:87:92 \
    PRESENCE_OFFICE_IP="$ips" \
    PRESENCE_TICK=1 PRESENCE_MAC_EVERY=1 PRESENCE_PHONE_EVERY=1 PRESENCE_NET_EVERY=1 \
    PRESENCE_SAMPLE_SECONDS=1 \
    PRESENCE_HISTORY_SECONDS=3600 \
    "$BIN" >"$SCEN/log" 2>&1 &
  local pid=$!
  local i
  # Readiness = the server answers AND a probe has run (checked_at set):
  # a snapshot taken before the first probe would show "inconnu".
  for i in $(seq 1 60); do
    sleep 0.5
    curl -sf "http://127.0.0.1:$port/api/state" -o "$SCEN/api.json" 2>/dev/null || continue
    python3 - "$SCEN/api.json" <<'READY' && break
import json, sys
d = json.load(open(sys.argv[1]))
dev = d.get("devices", {})
sys.exit(0 if (dev.get("mac", {}).get("checked_at") or dev.get("phone", {}).get("checked_at")) else 1)
READY
  done
  # /api/state serves a cache refreshed every PRESENCE_SAMPLE_SECONDS (1 here):
  # let the three probes (mac, phone, tailscale) all land before the snapshot
  sleep 2.5
  curl -sf "http://127.0.0.1:$port/api/state" -o "$SCEN/api.json" 2>/dev/null || true
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  if [ ! -s "$SCEN/api.json" ]; then
    ko "$name: service answers" "$(tail -3 "$SCEN/log")"
    return
  fi
  ok "$name: service answers"
}

# field <scenario> <python expression on `d`>
field() {
  python3 - "$WORK/$1/api.json" "$2" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["presence_"] = d.get("presence", {})
print(eval(sys.argv[2]))
PY
}

check() { # check <scenario> <expr> <expected> <label>
  local got
  got=$(field "$1" "$2")
  if [ "$got" = "$3" ]; then ok "$4 ($got)"; else ko "$4" "expected [$3] got [$got]"; fi
}

echo "== 1. at home: phone and Mac on the home wifi"
run_scenario home on on "$mac_home" "$ts_home"
check home 'd["devices"]["location"]' home "home: location"
check home 'd["presence"]["state"]' at_mac "home: verdict"

echo "== 2. at the office: Mac left at home, phone on the declared office egress"
run_scenario office_phone off on "$mac_home_idle" "$ts_office" "203.0.113.44"
check office_phone 'd["devices"]["location"]' work "office_phone: location"
check office_phone 'd["presence"]["state"]' away_work "office_phone: verdict"
check office_phone 'd["devices"]["office"]["phone_on_office"]' True "office_phone: evidence"

echo "== 3. at the office: the Mac itself on the office gateway"
run_scenario office_mac on off "$mac_office" "$ts_none"
check office_mac 'd["devices"]["location"]' work "office_mac: location"
check office_mac 'd["devices"]["mac"]["office_gw"]' True "office_mac: gateway known"
check office_mac 'd["presence"]["state"]' away_work "office_mac: verdict"

echo "== 4. Mac left at home, phone elsewhere: no confident 'home' anymore"
run_scenario mac_left on on "$mac_home_idle" "$ts_away"
check mac_left 'd["devices"]["location"]' unknown "mac_left: location"
check mac_left 'd["devices"]["location_why"]' 'Mac left at home (capot fermé), phone away (172.56.160.102)' "mac_left: reason"

echo "== 5. learning: the office gateway teaches the office egress address"
run_scenario learn1 on on "$mac_office" "$ts_office"
check learn1 'd["devices"]["office"]["phone_ip"]' 203.0.113.44 "learn1: address seen"
if grep -q '203.0.113.44' "$WORK/learn1/state/office_ips.json" 2>/dev/null; then
  ok "learn1: address recorded ($(cat "$WORK/learn1/state/office_ips.json"))"
else
  ko "learn1: office_ips.json written" "$(ls "$WORK/learn1/state")"
fi
# one day is not enough: the same address must not be trusted yet
# fresh state dir: only the learned office_ips.json is carried over (a copy of
# devices.json would be restored at startup and hide the probing)
SCEN=$WORK/learn2
mkdir -p "$SCEN/state"
cp "$WORK/learn1/state/office_ips.json" "$SCEN/state/"
run_scenario learn2 off on "$mac_home_idle" "$ts_office" ""
check learn2 'd["devices"]["location"]' 'out?' "learn2: 1 day not trusted"
# two distinct days: trusted, the phone alone says office
SCEN=$WORK/learn3
mkdir -p "$SCEN/state"
printf '%s' '{"203.0.113.44":{"days":["2026-12-09","2026-12-10"],"last":1797000000}}' >"$SCEN/state/office_ips.json"
run_scenario learn3 off on "$mac_home_idle" "$ts_office" ""
check learn3 'd["devices"]["location"]' work "learn3: 2 days trusted"

echo "== 6. relayed phone (no tailscale endpoint): its own egress address decides"
run_scenario relay off on "$mac_home_idle" "$ts_none" "203.0.113.44" "$phone_office_ip"
check relay 'd["devices"]["location"]' work "relay: location"
check relay 'd["devices"]["office"]["phone_ip"]' 203.0.113.44 "relay: phone ip"

echo "== 7. learning from the phone's own address, and never from a private one"
run_scenario learn4 on on "$mac_office" "$ts_none" "" "$phone_office_ip"
if grep -q '203.0.113.44' "$WORK/learn4/state/office_ips.json" 2>/dev/null; then
  ok "learn4: public address learned"
else
  ko "learn4: public address learned" "$(cat "$WORK/learn4/state/office_ips.json" 2>/dev/null)"
fi
run_scenario learn_private on on "$mac_office" "$ts_none" "" "$phone_home_ip"
if grep -q '192.168.1.102' "$WORK/learn_private/state/office_ips.json" 2>/dev/null; then
  ko "learn_private: a LAN address must not be learned" "$(cat "$WORK/learn_private/state/office_ips.json")"
else
  ok "learn_private: LAN address refused"
fi

echo
printf '%s passed, %s failed  (%s)\n' "$pass" "$fail" "$WORK"
[ "$fail" -eq 0 ] || exit 1
