"""Arbitrage: what the same Hermes task would cost and take on another model.

Three sources, none of them a vendor claim:

* the LMArena leaderboard, read from the Hugging Face dataset
  ``lmarena-ai/leaderboard-dataset`` (config ``text``, split ``latest``,
  categories ``overall`` and ``coding``) -- it is the reference ranking for
  "another model", and it carries its own publication date;
* OpenRouter ``/api/v1/endpoints/zdr``, which lists every endpoint that keeps
  no prompt (zero data retention) WITH its own price. One call, no key, and the
  price is the one the endpoint that would really serve the call bills -- not
  the model-level catalog price, which is off by 3 to 4x on a cache-heavy mix
  (0.018 against 0.0042 $/M of cache read on deepseek-v4.1-flash);
* the throughput measured on this machine: ``speed.json``, written by
  speed_probe.py (one fixed call per candidate), completed by the throughput
  read from the agent logs by agent_usage.py for the models actually used.

The module ships numbers; the page does the weighting. Nothing here decides for
the reader: it reprices their real token mix, it does not pick a model.
"""

from __future__ import annotations

import json
import os
import re
import threading
import time
import urllib.request

UA = {"User-Agent": "hermes-research"}
ZDR_URL = "https://openrouter.ai/api/v1/endpoints/zdr"
ROWS_URL = (
    "https://datasets-server.huggingface.co/filter"
    "?dataset=lmarena-ai%2Fleaderboard-dataset&config=text&split=latest"
)
LMARENA_DATASET = "lmarena-ai/leaderboard-dataset"
CATEGORIES = ("overall", "coding")
CANDIDATES = int(os.environ.get("USAGE_DASHBOARD_ARBITRAGE_CANDIDATES", "60"))
TTL = float(os.environ.get("USAGE_DASHBOARD_ARBITRAGE_TTL", "21600"))
ENABLED = os.environ.get("USAGE_DASHBOARD_ARBITRAGE", "1") not in ("0", "false", "")
CACHE_FILE = os.environ.get(
    "USAGE_DASHBOARD_ARBITRAGE_CACHE", "/var/lib/usage-dashboard/arbitrage.json"
)
SPEED_FILE = os.environ.get(
    "USAGE_DASHBOARD_SPEED_FILE", "/var/lib/usage-dashboard/speed.json"
)

# Marc's own routing exclusions (services/hermes/default.nix, provider_routing
# .ignore): jurisdictions and vendors he refuses to send his prompts to.
EXCLUDED_SLUGS = {
    "deepseek",
    "tencent",
    "baidu",
    "nex-agi",
    "xiaomi",
    "streamlake",
    "stepfun",
    "alibaba",
    "siliconflow",
}
# Tiers that would corrupt the comparison: a preemptible endpoint is not the
# same product as a dedicated one, however cheap its token.
EXCLUDED_TAGS = {"fireworks/spot", "novita", "wafer", "ionstream"}


def _get(url: str, tries: int = 4, timeout: int = 90):
    last: Exception | None = None
    for attempt in range(tries):
        try:
            request = urllib.request.Request(url, headers=UA)
            with urllib.request.urlopen(request, timeout=timeout) as response:
                return json.loads(response.read().decode())
        except Exception as exc:  # noqa: BLE001 - network, retried then reported
            last = exc
            if attempt < tries - 1:
                time.sleep(2 * (attempt + 1))
    raise last if last is not None else RuntimeError("unreachable: " + url)


def _norm(name: str) -> str:
    """Slug of a model name, so 'Claude Opus 5.5 (High)' meets 'claude-opus-5.5'."""
    name = re.sub(r"\([^)]*\)", "", name or "")
    return re.sub(r"[^a-z0-9.]", "", name.lower()).replace(".", "")


def _price(raw) -> float:
    try:
        return float(raw) * 1_000_000
    except (TypeError, ValueError):
        return 0.0


def _lmarena() -> dict:
    """Rating per normalized name, for each category, with the publication date.

    Rows arrive ranked, so the first page holds ranks 1-100: the arbitrage only
    needs the head of the leaderboard, and paginating the whole table (11 320
    rows) would cost two minutes for rows no candidate can come from.
    """
    out: dict[str, dict] = {}
    published = set()
    for category in CATEGORIES:
        rows: list = []
        offset = 0
        while offset < max(100, CANDIDATES):
            url = "%s&where=%%22category%%22%%3D%%27%s%%27&offset=%d&length=100" % (
                ROWS_URL,
                category,
                offset,
            )
            page = _get(url)
            rows += [entry["row"] for entry in page["rows"]]
            offset += 100
            if offset >= page["num_rows_total"]:
                break
            time.sleep(0.5)
        for row in rows:
            published.add(row.get("leaderboard_publish_date"))
            slot = out.setdefault(_norm(row["model_name"]), {"name": row["model_name"]})
            slot[category] = {
                "rating": round(row["rating"], 1),
                "rank": int(row["rank"]),
                "votes": int(row.get("vote_count") or 0),
                "organization": row.get("organization"),
            }
    return {"models": out, "published": sorted(published), "count": len(out)}


def _zdr() -> dict:
    """Cheapest allowed zero-retention endpoint per model, with its real price.

    Keyed by normalized name, so an LMArena name and an OpenRouter id meet:
    ``_norm("Claude Opus 5.5 (High)") == _norm("anthropic/claude-opus-5.5")``.
    """
    endpoints = _get(ZDR_URL)["data"]
    out: dict[str, dict] = {}
    for endpoint in endpoints:
        slug = (endpoint.get("tag") or "").split("/")[0]
        provider_slug = (endpoint.get("provider_name") or "").lower().replace(" ", "-")
        if slug in EXCLUDED_SLUGS or provider_slug in EXCLUDED_SLUGS:
            continue
        if endpoint.get("tag") in EXCLUDED_TAGS:
            continue
        if endpoint.get("status") != 0:
            continue
        pricing = endpoint.get("pricing") or {}
        prompt = _price(pricing.get("prompt"))
        completion = _price(pricing.get("completion"))
        if prompt <= 0 or completion <= 0:
            continue
        cache_read = _price(pricing.get("input_cache_read"))
        # Writing the cache costs the input price unless the endpoint says
        # otherwise; assuming 0 would flatter the models that cache nothing.
        cache_write = _price(pricing.get("input_cache_write")) or prompt
        entry = {
            "model": endpoint["model_id"],
            "model_name": endpoint.get("model_name"),
            "provider": endpoint.get("provider_name"),
            "tag": endpoint.get("tag"),
            "service_tier": endpoint.get("service_tier"),
            "quantization": endpoint.get("quantization"),
            "context": endpoint.get("context_length"),
            "max_completion": endpoint.get("max_completion_tokens"),
            "price": {
                "in": round(prompt, 5),
                "out": round(completion, 5),
                "cache_read": round(cache_read, 5),
                "cache_write": round(cache_write, 5),
            },
            "uptime": endpoint.get("uptime_last_1d"),
            "throughput": endpoint.get("throughput_last_30m"),
            "latency": endpoint.get("latency_last_30m"),
            "cost_score": prompt + completion * 3 + cache_read * 20,
        }
        # Several endpoints serve the same model: keep the cheapest, and index
        # it under every name the model answers to.
        for key in {
            _norm(endpoint["model_id"]),
            _norm(endpoint["model_id"].split("/")[-1]),
            _norm(endpoint.get("model_name") or ""),
            _norm((endpoint.get("model_name") or "").split(":")[-1]),
        } - {""}:
            current = out.get(key)
            if current is None or entry["cost_score"] < current["cost_score"]:
                out[key] = entry
    for entry in out.values():
        entry.pop("cost_score", None)
    return out


def endpoint_prices(agent: dict) -> dict:
    """The real price of the upstream that served each model, per model.

    Hermes prices an OpenRouter row from the model-level catalog: one prompt
    rate and one cache-read rate for the whole model. The endpoint that answers
    bills its own, and on a cache-heavy mix the gap is large -- 0.018 against
    0.0042 $/M of cache read on deepseek-v4.1-flash, so the estimate comes out
    3 to 4x the invoice. The agent log names the upstream that really served
    each call (``upstream=DeepInfra``), so the row can be repriced at that
    endpoint's published rate instead of the catalog's.
    """
    seen: dict[str, tuple[str, int]] = {}
    for key, calls in ((agent.get("speed") or {}).get("upstreams") or {}).items():
        parts = key.split("|")
        if len(parts) < 3:
            continue
        model, upstream = parts[0], parts[2]
        if model not in seen or calls > seen[model][1]:
            seen[model] = (upstream, calls)

    out: dict[str, dict] = {}
    for model, (upstream, calls) in seen.items():
        try:
            data = _get(
                "https://openrouter.ai/api/v1/models/%s/endpoints" % model
            )["data"]
        except Exception:  # noqa: BLE001 - an unpriced model stays unpriced
            continue
        match = None
        for endpoint in data.get("endpoints") or []:
            if endpoint.get("provider_name") != upstream:
                continue
            # Same provider can serve several tiers: the cheapest is the one
            # the router picks without a tier pin.
            if match is None or _price(endpoint["pricing"].get("prompt")) < _price(
                match["pricing"].get("prompt")
            ):
                match = endpoint
        if match is None:
            continue
        pricing = match["pricing"]
        prompt = _price(pricing.get("prompt"))
        out[model] = {
            "provider": upstream,
            "tag": match.get("tag"),
            "service_tier": match.get("service_tier"),
            "calls_seen": calls,
            "context": match.get("context_length"),
            "price": {
                "in": round(prompt, 5),
                "out": round(_price(pricing.get("completion")), 5),
                "cache_read": round(_price(pricing.get("input_cache_read")), 5),
                "cache_write": round(
                    _price(pricing.get("input_cache_write")) or prompt, 5
                ),
            },
        }
    return out


def _measured_speed(agent: dict, probe: dict) -> dict:
    """Tokens/s per model, measured on this machine, probe first then logs.

    The probe is one fixed call per candidate; the logs are what the model
    really did on Marc's own traffic. Both are real measurements, and the page
    shows which one it used.
    """
    speed: dict[str, dict] = {}
    for key, row in (probe.get("models") or {}).items():
        if row.get("tok_s"):
            speed[_norm(key)] = {
                "tok_s": row["tok_s"],
                "source": "probe",
                "when": probe.get("generated_at"),
                "tokens_out": row.get("tokens_out"),
                "seconds": row.get("seconds"),
            }
    for key, row in ((agent.get("speed") or {}).get("models") or {}).items():
        model = key.split("|")[0]
        if _norm(model) in speed or not row.get("tok_s_generation"):
            continue
        speed[_norm(model)] = {
            "tok_s": row["tok_s_generation"],
            "source": "logs",
            "when": (agent.get("speed") or {}).get("window", {}).get("last"),
            "calls": row.get("calls"),
            "latency": row.get("latency_median"),
        }
    return speed


def build(agent: dict) -> dict:
    """The arbitrage payload: candidates repriced, and the task token mixes."""
    started = time.time()
    lmarena = _lmarena()
    zdr = _zdr()
    try:
        with open(SPEED_FILE, encoding="utf8") as handle:
            probe = json.load(handle)
    except (OSError, ValueError):
        probe = {}
    speed = _measured_speed(agent, probe)

    # LMArena decides the candidate set: it is the ranking of "another model".
    ranked = sorted(
        (
            (name, row)
            for name, row in lmarena["models"].items()
            if row.get("overall") and row["overall"]["rank"] <= CANDIDATES
        ),
        key=lambda item: item[1]["overall"]["rank"],
    )

    candidates = []
    unmatched = []
    for slug, row in ranked:
        endpoint = zdr.get(slug)
        if endpoint is None:
            # On the leaderboard but with no zero-retention endpoint: it cannot
            # be a candidate, and saying so is part of the answer.
            unmatched.append(row["name"])
            continue
        measured = speed.get(slug) or speed.get(_norm(endpoint["model"])) or {}
        candidates.append(
            {
                "key": slug,
                "model": endpoint["model"],
                "name": row["name"],
                "organization": row["overall"].get("organization"),
                "rating": row["overall"]["rating"],
                "rank": row["overall"]["rank"],
                "votes": row["overall"]["votes"],
                "rating_coding": (row.get("coding") or {}).get("rating"),
                "rank_coding": (row.get("coding") or {}).get("rank"),
                "provider": endpoint["provider"],
                "tag": endpoint["tag"],
                "context": endpoint["context"],
                "price": endpoint["price"],
                "uptime": endpoint["uptime"],
                "tok_s": measured.get("tok_s"),
                "speed_source": measured.get("source"),
                "speed_when": measured.get("when"),
                "speed_calls": measured.get("calls"),
                "latency": measured.get("latency") or endpoint["latency"],
            }
        )

    tasks = []
    for window in ("30", "7"):
        source = (agent.get("windows") or {}).get(window) or {}
        if not source.get("tasks"):
            continue
        tasks = [
            {
                "task": row["task"],
                "calls": row["calls"],
                "tokens_in": row.get("tokens_in", 0),
                "tokens_out": row.get("tokens_out", 0),
                "cache_read": row.get("cache_read", 0),
                "cache_write": row.get("cache_write", 0),
                "reasoning": row.get("reasoning", 0),
                "cost_now": row["cost"],
                "models_now": [
                    {
                        "model": entry["model"],
                        "provider": entry["provider"],
                        "cost": entry["cost"],
                        "tokens_in": entry["tokens_in"],
                        "tokens_out": entry["tokens_out"],
                        "cache_read": entry["cache_read"],
                        "cache_write": entry["cache_write"],
                        "calls": entry["calls"],
                    }
                    for entry in source.get("task_models", [])
                    if entry["task"] == row["task"]
                ],
            }
            for row in source["tasks"]
        ]
        break

    return {
        "generated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "seconds": round(time.time() - started, 1),
        "sources": {
            "lmarena": {
                "dataset": LMARENA_DATASET,
                "config": "text",
                "categories": list(CATEGORIES),
                "published": lmarena["published"],
                "models": lmarena["count"],
            },
            "openrouter": {"endpoint": ZDR_URL, "retention": "zero", "models": len(zdr)},
            "speed": {
                "probe": SPEED_FILE if probe else None,
                "probe_at": probe.get("generated_at"),
                "log_window": (agent.get("speed") or {}).get("window"),
                "measured": len(speed),
            },
        },
        "policy": {
            "retention": "zero",
            "excluded_providers": sorted(EXCLUDED_SLUGS),
            "excluded_tiers": sorted(EXCLUDED_TAGS),
        },
        "candidates": candidates,
        "unmatched": unmatched,
        "tasks": tasks,
        # The real rate of the upstream that served each model, so the page can
        # show what the OpenRouter line really cost against what Hermes wrote.
        "endpoint_prices": endpoint_prices(agent),
    }


# ---------------------------------------------------------------- background
# The build costs two slow HTTP fetches; a page load must never wait for it.
# The service starts one thread that refreshes the cache, and requests read the
# file. A stale file is served while the refresh runs, and its age is published.
_LOCK = threading.Lock()


def _write(payload: dict) -> None:
    directory = os.path.dirname(CACHE_FILE)
    if directory:
        os.makedirs(directory, exist_ok=True)
    temporary = CACHE_FILE + ".tmp"
    with open(temporary, "w", encoding="utf8") as handle:
        json.dump(payload, handle)
    os.replace(temporary, CACHE_FILE)


def load(agent_file: str) -> dict:
    """Last built arbitrage, plus how old it is."""
    if not ENABLED:
        return {"status": "disabled"}
    try:
        with open(CACHE_FILE, encoding="utf8") as handle:
            payload = json.load(handle)
    except (OSError, ValueError):
        return {"status": "pending"}
    try:
        with open(agent_file, encoding="utf8") as handle:
            agent = json.load(handle)
    except (OSError, ValueError):
        agent = {}
    payload["status"] = "ok"
    payload["age_seconds"] = int(
        time.time() - os.path.getmtime(CACHE_FILE)
    )
    payload["agent_generated_at"] = agent.get("generated_at")
    return payload


def refresh_once(agent_file: str) -> dict:
    """Rebuild and cache; never raises, the dashboard keeps serving."""
    with _LOCK:
        try:
            with open(agent_file, encoding="utf8") as handle:
                agent = json.load(handle)
        except (OSError, ValueError) as exc:
            return {"status": "error", "error": "agent usage unreadable: %s" % exc}
        try:
            payload = build(agent)
        except Exception as exc:  # noqa: BLE001 - reported, not fatal
            return {"status": "error", "error": str(exc)}
        try:
            _write(payload)
        except OSError as exc:
            return {"status": "error", "error": "cache unwritable: %s" % exc}
        return {"status": "ok", "generated_at": payload["generated_at"],
                "candidates": len(payload["candidates"]), "seconds": payload["seconds"]}


def refresh_loop(agent_file: str) -> None:
    while True:
        state = refresh_once(agent_file)
        if state["status"] != "ok":
            print("[arbitrage] refresh failed: %s" % state.get("error"), flush=True)
        time.sleep(TTL)
