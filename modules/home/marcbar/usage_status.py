#!/usr/bin/env python3
"""One-line AI usage summary for ironbar (script module, poll).

Fetches the usage dashboard payload (server-side cache, refresh 120 s)
and applies the billing rule of that dashboard:

- cash today / cash 30 d: providers whose provider_meta kind is "cash"
  (subscription usage is never billed per token, so it is shown
  separately as an API equivalent, never added to the cash figures);
- subscription equivalent 30 d: kind "subscription", labelled "éq. abo".

Amounts stay in USD, the currency providers bill in. On fetch failure
the last good label is served from ~/.cache/marc-bar/usage.json.
"""

import json
import sys
import time
import urllib.request
from pathlib import Path

URL = "https://usage.marcpartensky.com/api/data"
CACHE = Path.home() / ".cache" / "marc-bar" / "usage.json"
CACHE_MAX_AGE = 24 * 3600


def fr(amount: float, decimals: int = 2) -> str:
    text = f"{amount:,.{decimals}f}"
    return text.replace(",", " ").replace(".", ",")


def label_from_payload(payload: dict) -> str:
    data = payload["data"]
    meta = data.get("provider_meta") or {}

    def kind(provider: str) -> str:
        return ((meta.get(provider) or {}).get("kind")) or "other"

    models_today = (data.get("windows") or {}).get("1", {}).get("models") or []
    today_cash = sum(m.get("cost") or 0 for m in models_today if kind(m.get("provider", "")) == "cash")
    totals = data.get("totals") or {}
    cash30 = totals.get("cash_30") or 0
    sub30 = totals.get("subscription_30") or 0

    label = f"IA {fr(today_cash)} $ ajd · {fr(cash30, 0)} $/30 j cash"
    if sub30 > 0:
        label += f" · {fr(sub30, 0)} $ éq. abo/30 j"
    return label


def cached_label() -> str | None:
    try:
        entry = json.loads(CACHE.read_text())
        if time.time() - entry["ts"] <= CACHE_MAX_AGE:
            return entry["label"]
    except Exception:
        pass
    return None


def main() -> int:
    try:
        request = urllib.request.Request(URL, headers={"User-Agent": "hermes-research"})
        with urllib.request.urlopen(request, timeout=10) as response:
            payload = json.loads(response.read())
        label = label_from_payload(payload)
        try:
            CACHE.parent.mkdir(parents=True, exist_ok=True)
            CACHE.write_text(json.dumps({"ts": time.time(), "label": label}))
        except Exception:
            pass
        print(label)
    except Exception:
        print(cached_label() or "IA ?")
    return 0


if __name__ == "__main__":
    sys.exit(main())
