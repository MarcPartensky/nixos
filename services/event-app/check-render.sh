#!/usr/bin/env bash
# Headless render check for the events app, run on the laptop (never on tower).
#   usage: check-render.sh [base-url]
# Defaults to the local instance through an ssh tunnel; pass
# https://event.marcpartensky.com/ to exercise Pangolin + newt end to end.
set -uo pipefail
CHROME=/nix/store/7d79gfynv59x9lv4dd3n6haqw5kl4jcq-chromium-154.0.8037.57/bin/chromium
BASE="${1:-http://127.0.0.1:9181/}"
OUT=/tmp/evcheck
mkdir -p "$OUT"

run() {  # run <name> <url-suffix>
  local name="$1" suffix="$2"
  "$CHROME" --headless=new --no-sandbox --enable-unsafe-swiftshader --use-angle=swiftshader \
    --hide-scrollbars --window-size=1440,2000 --virtual-time-budget=15000 --dump-dom \
    "${BASE}${suffix}" > "$OUT/$name.html" 2>"$OUT/$name.err" || echo "CHROME-FAIL $name"
  python3 - "$OUT/$name.html" "$name" <<'PY'
import re, sys
html = open(sys.argv[1], encoding="utf-8", errors="replace").read()
# The inline script tag (after #list) carries the card template too: cut it out
# so the counts reflect what the browser actually rendered. The div gets a
# style attribute at runtime, so match on the bare id.
marker = 'id="list"'
body = html[html.find(marker):].split('<script', 1)[0] if marker in html else html
cards = len(re.findall(r'<article class="card"', body))
days = len(re.findall(r'class="daybar"', body))
stats = re.search(r'id="stats"[^>]*>(.*?)</div>', html, re.S)
stats = re.sub(r'<[^>]+>', '', stats.group(1)).strip() if stats else "MISSING"
first = re.search(r'<h3>(.*?)</h3>', body, re.S)
empty = '<div class="empty">' in body
print(f"[{sys.argv[2]}] cards={cards} days={days} empty={empty}")
print(f"    stats: {stats}")
print(f"    first: {(first.group(1)[:70] if first else '-')}")
PY
}

run default ""
run today "#p=today"
run free_meetup10 "#p=all&s=meetup&pm=free&ma=10&r=10"
run tags_weekend "#p=weekend&g=Book%20Club|Social"
run search_karaoke "#p=all&q=karaoke"
run map_view "#p=7&v=map"
