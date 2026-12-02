"""Measure the real decode speed of each arbitrage candidate, once a day.

The arbitrage needs a throughput for models Marc does not run: the LMArena
ranking says nothing about speed and OpenRouter no longer publishes
``throughput_last_30m`` (it comes back null on every endpoint). So the number is
measured here, on this account, with one fixed call per candidate:

* same prompt for everyone (a fixed filler that the cache cannot shortcut),
* ``max_tokens`` capped and ``stream`` on, so the first token and the last one
  are both timed -- the decode rate is ``(n - 1) / (last - first)``, which
  excludes the queue time and the prefill that the total duration would hide,
* ``provider.only`` pinned on the endpoint the arbitrage priced, otherwise the
  measurement would describe another host than the price does,
* a cap on how many candidates are probed and on the output length, so a run
  costs cents.

Output: speed.json, read by arbitrage.py. The keys are the OpenRouter model ids.
"""

from __future__ import annotations

import json
import os
import time
import urllib.request

API = "https://openrouter.ai/api/v1/chat/completions"
ARBITRAGE_CACHE = os.environ.get(
    "USAGE_DASHBOARD_ARBITRAGE_CACHE", "/var/lib/usage-dashboard/arbitrage.json"
)
OUT = os.environ.get("USAGE_DASHBOARD_SPEED_FILE", "/var/lib/usage-dashboard/speed.json")
AGENT_FILE = os.environ.get(
    "AGENT_USAGE_OUT", "/var/lib/usage-dashboard-agent/agent-usage.json"
)
KEY_FILE = os.environ.get("USAGE_DASHBOARD_INFERENCE_KEY_FILE", "")
LIMIT = int(os.environ.get("USAGE_DASHBOARD_SPEED_LIMIT", "24"))
MAX_TOKENS = int(os.environ.get("USAGE_DASHBOARD_SPEED_MAX_TOKENS", "256"))
TIMEOUT = int(os.environ.get("USAGE_DASHBOARD_SPEED_TIMEOUT", "120"))

# Long enough that the prefill is not the whole call, dull enough that no model
# refuses it. The same text goes to everyone.
PROMPT = (
    "Reply with a numbered list of short, plain sentences describing how a "
    "ledger is reconciled: one sentence per step, no headings, no code, no "
    "commentary before or after the list. Keep going until you run out of "
    "steps you can state without repeating yourself."
)


def api_key() -> str:
    if KEY_FILE:
        try:
            with open(KEY_FILE, encoding="utf8") as handle:
                value = handle.read().strip()
            if value:
                return value
        except OSError:
            pass
    return os.environ.get("OPENROUTER_API_KEY", "").strip()


def probe(model: str, provider: str, key: str) -> dict:
    """One streaming call; returns the measured rate or the error, never raises."""
    body = json.dumps(
        {
            "model": model,
            "messages": [{"role": "user", "content": PROMPT}],
            "max_tokens": MAX_TOKENS,
            "temperature": 0,
            "stream": True,
            "provider": {"only": [provider], "allow_fallbacks": False},
            "usage": {"include": True},
        }
    ).encode()
    request = urllib.request.Request(
        API,
        data=body,
        headers={
            "Authorization": "Bearer " + key,
            "Content-Type": "application/json",
            "User-Agent": "hermes-research",
        },
    )
    started = time.time()
    first = None
    last = None
    tokens = 0
    usage = {}
    upstream = None
    try:
        with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
            for raw in response:
                line = raw.decode("utf8", "ignore").strip()
                if not line.startswith("data:"):
                    continue
                payload = line[5:].strip()
                if payload == "[DONE]":
                    break
                try:
                    event = json.loads(payload)
                except ValueError:
                    continue
                if event.get("usage"):
                    usage = event["usage"]
                upstream = event.get("provider") or upstream
                choices = event.get("choices") or []
                if choices:
                    delta = choices[0].get("delta") or {}
                    # A reasoning model streams its thinking before its answer:
                    # both are output tokens, both mark the clock.
                    if delta.get("content") or delta.get("reasoning") or delta.get(
                        "reasoning_content"
                    ):
                        now = time.time()
                        first = first if first is not None else now
                        last = now
                        tokens += 1
    except Exception as exc:  # noqa: BLE001 - a failed probe is a datum
        return {"model": model, "provider": provider, "error": str(exc)[:200]}

    completed = (usage.get("completion_tokens") or tokens)
    elapsed = (last or time.time()) - started
    spread = (last - first) if (first is not None and last is not None) else 0.0
    decode = None
    kind = None
    # A stream that arrives in a burst (a buffering proxy, a provider that sends
    # everything at once) shows a spread of a few milliseconds and a rate in the
    # tens of thousands of tokens per second: that measures the socket, not the
    # model. Only a stream that actually spread over the call is a decode rate.
    if completed > 1 and spread > 0.25 * elapsed and spread > 0.2:
        decode = round((completed - 1) / spread, 1)
        kind = "decode"
    elif completed > 1 and elapsed > 0:
        # Fallback: the whole call, which includes the queue and the prefill.
        # Lower than the truth, and labelled as such.
        decode = round(completed / elapsed, 1)
        kind = "total"
    if decode is None:
        return {
            "model": model,
            "provider": provider,
            "upstream": upstream,
            "error": "no tokens streamed (out=%s, %.1fs)" % (completed, elapsed),
        }
    return {
        "model": model,
        "provider": provider,
        "upstream": upstream,
        "tokens_out": completed,
        "ttft": round(first - started, 2) if first else None,
        "seconds": round(elapsed, 2),
        "spread": round(spread, 2),
        "tok_s": decode,
        "tok_s_kind": kind,
        "tok_s_total": round(completed / elapsed, 1) if elapsed > 0 else None,
        "cost": usage.get("cost"),
    }


def main() -> None:
    key = api_key()
    if not key:
        print("[speed] no OpenRouter key, nothing measured")
        return
    try:
        with open(ARBITRAGE_CACHE, encoding="utf8") as handle:
            candidates = json.load(handle).get("candidates") or []
    except (OSError, ValueError):
        candidates = []
    if not candidates:
        # Fresh install: the dashboard builds the cache on its own thread, but
        # this timer can fire first. Build it here rather than skip the run.
        print("[speed] no arbitrage cache yet, building it")
        try:
            import arbitrage

            arbitrage.refresh_once(AGENT_FILE)
            with open(ARBITRAGE_CACHE, encoding="utf8") as handle:
                candidates = json.load(handle).get("candidates") or []
        except Exception as exc:  # noqa: BLE001
            print("[speed] arbitrage build failed: %s" % exc)
    if not candidates:
        print("[speed] no candidates, nothing measured")
        return

    # Only the endpoints the arbitrage priced, and only the cheapest ones: the
    # list is already sorted by LMArena rank, and a probe costs money.
    targets = [
        (entry["model"], (entry.get("tag") or "").split("/")[0])
        for entry in candidates[:LIMIT]
        if entry.get("tag")
    ]
    measured: dict[str, dict] = {}
    for model, provider in targets:
        row = probe(model, provider, key)
        if row.get("tok_s"):
            measured[model] = row
            print(
                "[speed] %-46s %6.1f tok/s (ttft %.2fs, %s out)"
                % (model, row["tok_s"], row["ttft"] or 0, row["tokens_out"]),
                flush=True,
            )
        else:
            print("[speed] %-46s failed: %s" % (model, row.get("error")), flush=True)
        time.sleep(1)

    payload = {
        "generated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "prompt_tokens": None,
        "max_tokens": MAX_TOKENS,
        "models": measured,
    }
    directory = os.path.dirname(OUT)
    if directory:
        os.makedirs(directory, exist_ok=True)
    with open(OUT + ".tmp", "w", encoding="utf8") as handle:
        json.dump(payload, handle)
    os.replace(OUT + ".tmp", OUT)
    print("[speed] %d/%d measured -> %s" % (len(measured), len(targets), OUT))

    # Fold the fresh numbers into the arbitrage straight away, so the page does
    # not wait for the next scheduled refresh to show them.
    try:
        import arbitrage

        state = arbitrage.refresh_once(AGENT_FILE)
        print("[speed] arbitrage refresh: %s" % state)
    except Exception as exc:  # noqa: BLE001
        print("[speed] arbitrage refresh skipped: %s" % exc)


if __name__ == "__main__":
    main()
