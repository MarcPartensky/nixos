#!/usr/bin/env python3
"""Regenerate the Sablier waiting-page theme from the live game page.

The waiting page shown by Sablier (for every fronted service: homepage, kasm,
capi, cv, ...) is the capybara game. It used to be a hand-copied snapshot of
`capibara.marcpartensky.com`, which went stale as soon as the game was updated:
the door kept serving the old game to every visitor while the game itself had
moved on (measured 09/12/2026: the theme had 10 random climates and no animated
face, the app had 20 ordered climates, a leaderboard and a face).

So the theme is GENERATED from the app page instead of maintained by hand:

  * the leaderboard is stripped (there is no backend behind a waiting page, and
    a panel that says "Leaderboard unavailable" is noise),
  * the boot state and the self-polling meta refresh are handled by the door,
  * the title and the <h1> name the service being started.

Run by the `sablier-theme-sync` unit (see services/sablier/default.nix) on a
timer. Validation is strict on purpose: a page that lost its <canvas> or still
calls /api/ would poison every door, so the script refuses to write it and the
previous theme stays in place.

Usage:
  sync-waiting-theme.py --source http://127.0.0.1:8917/ --out /etc/sablier/themes/capi.html
"""

import argparse
import os
import re
import sys
import tempfile
import urllib.request

LB_START = 'var lbEl=document.getElementById("lb")'
LB_END = "loadLb();if(lbTimer)clearInterval(lbTimer);lbTimer=setInterval(loadLb,30000);"
LB_STUB = (
    'var lbEl={innerHTML:""},meName=null;\n'
    "function loadLb(){return Promise.resolve();}\n"
    "function postScore(){}\n"
)


def fetch(url, timeout=10):
    req = urllib.request.Request(url, headers={"User-Agent": "hermes-research"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read().decode("utf-8", "replace")


def transform(page):
    text = page

    # 1. The door has no /boot.js: the header already tells what is starting.
    text = text.replace('<script src="/boot.js"></script>\n', "")
    text = text.replace('<script src="/boot.js"></script>', "")
    text = re.sub(r'<span data-boot></span>\s*', "", text)

    # 2. No leaderboard panel: nothing can answer /api/ before the app is up.
    text, n_aside = re.subn(r"<aside>.*?</aside>\s*", "", text, flags=re.S)
    if n_aside == 0:
        raise ValueError("leaderboard <aside> not found")

    # 3. Neutralise the leaderboard script (fetch calls to /api/...).
    start = text.find(LB_START)
    end = text.find(LB_END, start)
    if start < 0 or end < 0:
        raise ValueError("leaderboard script block not found")
    text = text[:start] + LB_STUB + text[end + len(LB_END) + 1 :]

    # 4. Head: let the Sablier front own the page identity and the polling.
    text = text.replace(
        "<title>Capybara Runner</title>",
        '<meta name="robots" content="noindex, nofollow">\n'
        "<!-- The waiting page polls itself until Sablier lets the request through. -->\n"
        '<meta http-equiv="refresh" content="15">\n'
        "<title>Sablier</title>",
    )
    text = text.replace(
        "<h1>Capybara Runner</h1>",
        "<h1>Starting {{ .DisplayName }}...</h1>",
    )

    # 5. Never fight the app styling: the game is drawn on the page as-is.
    return text


def validate(text):
    problems = []
    if 'id="cv"' not in text:
        problems.append("no <canvas id=cv>")
    if "{{ .DisplayName }}" not in text:
        problems.append("no {{ .DisplayName }} placeholder")
    if "/api/" in text:
        problems.append("an /api/ call survived")
    if "boot.js" in text:
        problems.append("boot.js reference survived")
    if "<title>Sablier</title>" not in text:
        problems.append("no Sablier title")
    # Sablier parses the theme as a Go template: a stray {{ breaks the render.
    stray = len(re.findall(r"{{", text))
    if stray != 1:
        problems.append(f"{stray} '{{{{' occurrences (expected 1)")
    if problems:
        raise ValueError("; ".join(problems))
    return text


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--source", default="http://127.0.0.1:8917/")
    ap.add_argument("--out", default="/etc/sablier/themes/capi.html")
    ap.add_argument("--check", action="store_true", help="do not write, only report")
    args = ap.parse_args()

    try:
        page = fetch(args.source)
    except Exception as exc:  # noqa: BLE001 - any fetch failure keeps the old theme
        print(f"theme-sync: source unavailable: {exc}", file=sys.stderr)
        return 3

    try:
        theme = validate(transform(page))
    except ValueError as exc:
        print(f"theme-sync: refusing to write: {exc}", file=sys.stderr)
        return 2

    current = ""
    try:
        with open(args.out, encoding="utf-8") as fh:
            current = fh.read()
    except FileNotFoundError:
        pass

    if current == theme:
        print("theme-sync: unchanged")
        return 0
    if args.check:
        print("theme-sync: would change")
        return 10

    directory = os.path.dirname(args.out)
    os.makedirs(directory, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=directory, prefix=".capi-", suffix=".html")
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(theme)
    os.chmod(tmp, 0o644)
    os.replace(tmp, args.out)
    print(f"theme-sync: changed ({len(theme)} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
