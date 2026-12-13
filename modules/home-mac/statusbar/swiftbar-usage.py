#!/usr/bin/env python3
"""SwiftBar item: Claude plan window, DeepSeek and OpenRouter balances.

The numbers come from ONE place: the usage dashboard of tower
(services/usage-dashboard). It already holds the API keys (Claude Code OAuth
token of the hermes user, DeepSeek direct, OpenRouter credits) and normalizes
the three providers, so no secret has to live on the Mac.

Endpoints come from ~/.config/swiftbar/urls.yaml (written by the module next to
this file, modules/home-mac/statusbar): tailnet first, public second. The
defaults below are only a fallback for a manual run.
"""

import json
import os
import sys
import time
import urllib.request
from datetime import datetime, timezone

try:  # the Nix module pins pyyaml; a bare system python falls back to defaults
    import yaml
except ImportError:  # pragma: no cover
    yaml = None

CACHE = os.path.expanduser("~/.cache/hermes-swiftbar/usage.json")
CONFIG = os.path.expanduser("~/.config/swiftbar/urls.yaml")
TIMEOUT = 5
DEFAULT_URLS = [
    "http://100.64.0.3:9141/api/data",
    "https://usage.marcpartensky.com/api/data",
]

# Catppuccin Mocha
COL = {
    "text": "#cdd6f4",
    "muted": "#7f849c",
    "lavender": "#b4befe",
    "blue": "#89b4fa",
    "mauve": "#cba6f7",
    "yellow": "#f9e2af",
    "peach": "#fab387",
    "red": "#f38ba8",
}


def load_urls():
    if yaml is None:
        return list(DEFAULT_URLS)
    try:
        with open(CONFIG, encoding="utf-8") as handle:
            raw = yaml.safe_load(handle) or {}
        urls = [str(u) for u in raw.get("urls") or []]
        return urls or list(DEFAULT_URLS)
    except (OSError, ValueError, AttributeError):
        return list(DEFAULT_URLS)


URLS = load_urls()


# --------------------------------------------------------------------------
# helpers
# --------------------------------------------------------------------------
def parse_iso(raw):
    if not raw or not isinstance(raw, str):
        return None
    text = raw.replace("Z", "+00:00")
    try:
        moment = datetime.fromisoformat(text)
    except ValueError:
        try:
            moment = datetime.strptime(text[:19], "%Y-%m-%dT%H:%M:%S")
            moment = moment.replace(tzinfo=timezone.utc)
        except ValueError:
            return None
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=timezone.utc)
    return moment


def human_delta(seconds):
    if seconds is None:
        return "?"
    if seconds < 0:
        return "now"
    minutes = int(seconds // 60)
    if minutes < 60:
        return "%d min" % minutes
    hours, minutes = divmod(minutes, 60)
    if hours < 24:
        return "%d h %02d" % (hours, minutes)
    days, hours = divmod(hours, 24)
    return "%d d %d h" % (days, hours)


def reset_text(raw):
    """Local clock time of a reset, plus the remaining delay."""
    moment = parse_iso(raw)
    if moment is None:
        return "reset unknown"
    local = moment.astimezone()
    delta = (moment - datetime.now(timezone.utc)).total_seconds()
    same_day = local.date() == datetime.now().date()
    stamp = local.strftime("%H:%M") if same_day else local.strftime("%a %H:%M")
    return "resets %s (in %s)" % (stamp, human_delta(delta))


def money(value):
    """Short form for the menu bar: $20.7, $1.23, <$0.01."""
    if value is None:
        return "?"
    try:
        amount = float(value)
    except (TypeError, ValueError):
        return "?"
    if amount < 0.01:
        return "<$0.01"
    if amount >= 100:
        return "$%s" % format(amount, ",.0f")
    if amount >= 10:
        return "$%.1f" % amount
    return "$%.2f" % amount


def money_exact(value):
    if value is None:
        return "?"
    try:
        amount = float(value)
    except (TypeError, ValueError):
        return "?"
    if amount < 0.01:
        return "<$0.01"
    return "$%s" % format(amount, ",.2f")


def percent_remaining(window):
    if not isinstance(window, dict):
        return None
    used = window.get("percent")
    if used is None:
        return None
    try:
        return max(0.0, min(100.0, 100.0 - float(used)))
    except (TypeError, ValueError):
        return None


# --------------------------------------------------------------------------
# data
# --------------------------------------------------------------------------
def fetch():
    for url in URLS:
        try:
            request = urllib.request.Request(
                url, headers={"User-Agent": "hermes-swiftbar", "Accept": "application/json"}
            )
            with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
                payload = json.loads(response.read().decode())
            if isinstance(payload, dict) and payload.get("ok") and isinstance(payload.get("data"), dict):
                payload["_source"] = url
                payload["_fetched_at"] = time.time()
                return payload
        except Exception:  # noqa: BLE001 - any failure, try the next URL
            continue
    return None


def read_cache():
    try:
        with open(CACHE, encoding="utf-8") as handle:
            payload = json.load(handle)
        return payload if isinstance(payload, dict) else None
    except (OSError, ValueError):
        return None


# Sections of the dashboard payload the cache has no use for. They are the
# heavy ones (the full agent aggregate is ~500 KB); the plugin only reads
# `claude_plan`, `providers` and the timestamps.
HEAVY = (
    "agent",
    "arbitrage",
    "endpoint_costs",
    "provider_meta",
    "provider_windows",
    "series",
    "series_model",
    "sessions",
    "windows",
)


def write_cache(payload):
    slim = {key: value for key, value in payload.items() if key != "data"}
    data = payload.get("data") or {}
    slim["data"] = {key: value for key, value in data.items() if key not in HEAVY}
    try:
        os.makedirs(os.path.dirname(CACHE), exist_ok=True)
        tmp = CACHE + ".tmp"
        with open(tmp, "w", encoding="utf-8") as handle:
            json.dump(slim, handle)
        os.replace(tmp, CACHE)
    except OSError:
        pass


def provider(payload, ident):
    for entry in payload.get("providers") or []:
        if isinstance(entry, dict) and entry.get("id") == ident:
            return entry
    return {}


# --------------------------------------------------------------------------
# rendering
# --------------------------------------------------------------------------
def severity(claude_remaining, deepseek):
    """Colour of the menu bar item: the most urgent of the two live limits."""
    balance = (deepseek.get("balance") or {}).get("amount")
    if claude_remaining is not None and claude_remaining <= 10:
        return COL["red"]
    if isinstance(balance, (int, float)) and balance < 5:
        return COL["red"]
    if claude_remaining is not None and claude_remaining <= 30:
        return COL["peach"]
    if isinstance(balance, (int, float)) and balance < 10:
        return COL["peach"]
    return COL["lavender"]


def render(payload, stale_reason=None):
    data = payload.get("data") or {}
    plan = data.get("claude_plan") or {}
    plan_data = plan.get("data") or {}
    session = plan_data.get("session")
    weekly = plan_data.get("weekly")
    breakdown = plan_data.get("breakdown") or []
    deepseek = provider(data, "deepseek")
    openrouter = provider(data, "openrouter")

    claude_remaining = percent_remaining(session)
    weekly_remaining = percent_remaining(weekly)
    ds_balance = deepseek.get("balance") or {}
    or_balance = openrouter.get("balance") or {}
    ds_amount = ds_balance.get("amount")
    or_amount = or_balance.get("amount")

    claude_bit = "C ?" if claude_remaining is None else "C %d%%" % round(claude_remaining)
    bar = " · ".join([claude_bit, "DS %s" % money(ds_amount), "OR %s" % money(or_amount)])
    colour = COL["yellow"] if stale_reason else severity(claude_remaining, deepseek)
    tooltip = (
        "Claude 5 h window: %s remaining. DeepSeek: %s. OpenRouter: %s."
        % (
            "?" if claude_remaining is None else "%d %%" % round(claude_remaining),
            money_exact(ds_amount),
            money_exact(or_amount),
        )
    )
    lines = ["%s | color=%s size=12 tooltip=%s" % (bar, colour, tooltip)]

    # --- Claude ----------------------------------------------------------
    lines.append("Claude Code · plan windows | size=12 color=%s" % COL["lavender"])
    if plan.get("state") != "ok":
        lines.append(
            "%s | size=11 color=%s" % (plan.get("message") or plan.get("state") or "no data", COL["peach"])
        )
    if session is not None:
        lines.append(
            "session 5 h: %s remaining | size=11 color=%s"
            % ("?" if claude_remaining is None else "%d %%" % round(claude_remaining), COL["text"])
        )
        lines.append(
            "  %s%% used · %s | size=11 color=%s"
            % (session.get("percent"), reset_text(session.get("resets_at")), COL["muted"])
        )
    if weekly is not None:
        lines.append(
            "week: %s remaining · %s | size=11 color=%s"
            % ("?" if weekly_remaining is None else "%d %%" % round(weekly_remaining), reset_text(weekly.get("resets_at")), COL["text"])
        )
    extra = plan_data.get("extra_usage") or {}
    if extra.get("enabled"):
        lines.append(
            "extra usage: %s of %s | size=11 color=%s"
            % (money_exact(extra.get("used")), money_exact(extra.get("limit")), COL["muted"])
        )
    split = [
        "%s %s%%" % (row.get("name"), row.get("percent_of_limit"))
        for row in breakdown
        if row.get("percent_of_limit")
    ]
    if split:
        lines.append("week split: %s | size=11 color=%s" % (", ".join(split), COL["muted"]))

    # --- DeepSeek --------------------------------------------------------
    lines.append("---")
    lines.append("DeepSeek direct | size=12 color=%s" % COL["blue"])
    if ds_balance:
        lines.append("%s left | size=11 color=%s" % (money_exact(ds_amount), COL["text"]))
        burn = (deepseek.get("burn_7") or {}).get("per_day")
        runway = deepseek.get("runway_days")
        parts = []
        if isinstance(burn, (int, float)):
            parts.append("%s/day (7 d)" % money_exact(burn))
        if isinstance(runway, (int, float)):
            parts.append("runway %s" % human_delta(runway * 86400))
        detail = ", ".join(ds_balance.get("detail") or [])
        if detail:
            parts.append(detail)
        if parts:
            lines.append("%s | size=11 color=%s" % (" · ".join(parts), COL["muted"]))
    else:
        lines.append("no data | size=11 color=%s" % COL["peach"])

    # --- OpenRouter ------------------------------------------------------
    lines.append("---")
    lines.append("OpenRouter | size=12 color=%s" % COL["mauve"])
    if or_balance:
        used_pct = or_balance.get("used_pct")
        suffix = "" if not isinstance(used_pct, (int, float)) else " · %d%% consumed" % round(used_pct)
        lines.append("%s left%s | size=11 color=%s" % (money_exact(or_amount), suffix, COL["text"]))
        burn = (openrouter.get("burn_7") or {}).get("per_day")
        detail = ", ".join(or_balance.get("detail") or [])
        parts = []
        if isinstance(burn, (int, float)):
            parts.append("%s/day (7 d)" % money_exact(burn))
        if detail:
            parts.append(detail)
        if parts:
            lines.append("%s | size=11 color=%s" % (" · ".join(parts), COL["muted"]))
    else:
        lines.append("no data | size=11 color=%s" % COL["peach"])

    # --- footer ----------------------------------------------------------
    # The link prefers the HTTPS endpoint: a click may happen off the tailnet.
    public = [u for u in URLS if u.startswith("https://")] or URLS
    base = public[0].rsplit("/api/", 1)[0] if public else "https://usage.marcpartensky.com"
    lines.append("---")
    lines.append("Open usage dashboard | href=%s" % base)
    lines.append("Refresh | refresh=true")
    if stale_reason:
        lines.append("%s | size=10 color=%s" % (stale_reason, COL["peach"]))
    else:
        age = payload.get("age_seconds")
        suffix = " · collected %s ago" % human_delta(age) if isinstance(age, (int, float)) else ""
        lines.append("tower usage dashboard%s | size=10 color=%s" % (suffix, COL["muted"]))
    return "\n".join(lines)


def main():
    payload = fetch()
    if payload is not None:
        write_cache(payload)
        print(render(payload))
        return 0
    cached = read_cache()
    if cached is not None:
        cached_at = cached.get("_fetched_at")
        age = human_delta(time.time() - cached_at) if isinstance(cached_at, (int, float)) else "?"
        print(render(cached, stale_reason="dashboard unreachable, cache %s old" % age))
        return 0
    print("C ? · DS ? · OR ? | color=%s size=12" % COL["red"])
    print("---")
    print("usage dashboard unreachable | size=11 color=%s" % COL["red"])
    for url in URLS:
        print("%s | size=10 color=%s" % (url, COL["muted"]))
    print("Refresh | refresh=true")
    return 0


if __name__ == "__main__":
    sys.exit(main())
