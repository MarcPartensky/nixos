#!/usr/bin/env python3
"""Regenerate the self-hosted OpenRouter curation list used by the Hermes model picker.

Hermes resolves an OpenRouter row in the picker from the curated manifest
(``model_catalog.providers.openrouter.url``), not from the provider's live
``/v1/models`` listing -- and the upstream manifest is itself a hand-picked
subset (47 models). A model absent from that subset is therefore
unselectable, even when OpenRouter serves it and it supports tools
(observed 17/12/2026: ``openai/gpt-5.6-sol`` / ``-terra`` live on OpenRouter
but invisible in every picker).

This script therefore generates the list from the live OpenRouter catalog
(public ``/v1/models``, no auth required) instead of mirroring the upstream
manifest:

- filter: tool-calling chat models only (``tools`` supported parameter,
  text output modality), no ``~`` aliases, no suffixed variants
  (``:batch`` / ``:tee`` / ...) and no ``:free`` twin when the paid base id
  exists, context >= 32k, not expired;
- order: pinned ids first, then newest first (``created`` descending), so a
  newly released model lands in the GUI picker's first screen on its own;
- the upstream manifest is still fetched, but only to preserve its entry
  metadata (descriptions, the ``default`` flag) for ids it carries; its
  absence never blocks generation.

Pinned ids are force-included when present in the raw live catalog, even if
the filter above would drop them. A pinned id missing from the live catalog
is reported on stderr instead of vanishing silently (this happened to
``meta/muse-ember-1.1:free`` and to ``tencent/hy4-preview``: the picker
intersection drops unknown ids without a word).

- Guard rails: nothing is written when the live fetch fails, when the filtered
  list falls below a sanity floor, or when it shrinks by more than 30% versus
  the previous file (truncated/malformed feed) -- in those cases the previous
  file is kept and the run still exits 0 when a file exists to keep, so a bad
  network day leaves the picker intact instead of empty. After a successful
  write the derived picker disk caches are re-seeded from the new list, in
  their exact on-disk shapes
  (``cache/openrouter_curated_catalog.json`` and the ``openrouter`` row of
  ``provider_models_cache.json``; see ``_openrouter_catalog_disk_path`` and
  ``_provider_models_cache_path`` in ``hermes_cli/models.py``): a plain purge
  is useless because the long-lived gateway process immediately rewrites
  those caches from its own in-process slots, which only a restart clears.
  Seeding them means every cold process -- CLI, TUI, dashboard, a restarted
  gateway -- serves the new list at once; a still-running gateway keeps serving
  its warmed slots until it is restarted, which no file write can avoid. The
  Desktop ``model.options`` payload is built from the provider cache, not from
  ``fetch_openrouter_models`` (which only the interactive ``/model`` picker
  calls), so seeding that row -- not just the curated cache -- is what makes a
  new model appear in Desktop/mobile/webapp. Its credential fingerprint must
  be preserved verbatim or the entry is (correctly) treated as a cache miss.

The master manifest URLs are fetched directly (never through the override
this script writes, which would be circular).
"""

from __future__ import annotations

import datetime
import json
import os
import sys
import urllib.request
from pathlib import Path

LIVE_URL = "https://openrouter.ai/api/v1/models"
MASTER_URLS = (
    # Docusaurus site, then the raw copy of the same manifest (Vercel occasionally
    # 403s non-browser clients on the first one).
    "https://hermes-agent.nousresearch.com/docs/api/model-catalog.json",
    "https://raw.githubusercontent.com/NousResearch/hermes-agent/main/website/static/api/model-catalog.json",
)
PROVIDER = "openrouter"
USER_AGENT = "hermes-catalog-refresh/1.0"
# Sanity floor for the filtered live list (282 models on 17/12/2026) and the
# maximum tolerated shrinkage versus the previous file, both aimed at a
# truncated or malformed feed rather than a genuine catalog change.
MIN_LIVE_MODELS = 100
MAX_SHRINK_RATIO = 0.7
MIN_CONTEXT = 32768
# Derived picker caches: both are re-seeded from the new list after each
# successful write (see module docstring); the manifest disk cache is dropped
# (it only feeds default/description lookups on the upstream subset and is
# regenerated on next read). The provider cache is the one the Desktop
# ``model.options`` payload reads (``cached_provider_model_ids``); its
# ``openrouter`` row must keep its existing ``fp`` (credential fingerprint)
# verbatim -- a changed fingerprint makes the entry a cache miss, which is
# correct behaviour for a credential change but would silently drop the seed.
CURATED_CACHE_FILE = "cache/openrouter_curated_catalog.json"
MANIFEST_CACHE_FILE = "cache/model_catalog.json"
PROVIDER_CACHE_FILE = "provider_models_cache.json"
# Ids kept at the top of the list regardless of the upstream subset. Listed
# here (not only on the command line) so a bare
# `python3 refresh-openrouter-catalog.py` -- what the systemd timer runs --
# keeps them, and pinning by position rather than by mere presence, so the
# default model stays first even as newer models arrive.
PINNED_MODELS = (
    # meta/muse-ember-1.1 is served by OpenRouter (live /v1/models, paid) but the
    # upstream curation list omits it. The `:free` variant this used to carry
    # vanished upstream: the live-catalog intersection then dropped the id with
    # no warning and the model became unselectable in every picker (desktop,
    # webapp, mobile, TUI). Re-check with `curl -s
    # https://openrouter.ai/api/v1/models | grep ember` before editing: an id
    # that is not in the live catalog is silently dropped, it never errors.
    "meta/muse-ember-1.1",
    "google/gemma-4-26b-a4b-it",
)


def hermes_home() -> Path:
    return Path(os.environ.get("HERMES_HOME") or (Path.home() / ".hermes"))


def fetch_json(url: str, timeout: float = 30.0):
    req = urllib.request.Request(
        url, headers={"Accept": "application/json", "User-Agent": USER_AGENT}
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return json.loads(resp.read().decode())
    except Exception as exc:  # noqa: BLE001 - caller decides the fallback
        print(f"warn: {url}: {exc}", file=sys.stderr)
        return None


def _supports_tools(model: dict) -> bool:
    return "tools" in (model.get("supported_parameters") or [])


def _is_chat_model(model: dict) -> bool:
    """True unless the architecture metadata says non-text output (image/audio/...).

    Missing metadata is tolerated: the tool-support filter is the strict gate.
    """
    arch = model.get("architecture") or {}
    outputs = arch.get("output_modalities")
    if outputs is not None and outputs != ["text"]:
        return False
    modality = arch.get("modality") or ""
    return not modality or modality.endswith("->text")


def _is_variant(model_id: str, live_ids: set[str]) -> bool:
    """True for aliases and suffixed twins of a base model.

    Drops ``~vendor/...`` latest-aliases and every ``:suffix`` variant
    (``:batch``, ``:tee``, ...), except a ``:free`` twin whose paid base id
    is not itself in the live catalog (free-only models stay selectable).
    """
    if model_id.startswith("~"):
        return True
    if ":" not in model_id:
        return False
    base, _, suffix = model_id.rpartition(":")
    if suffix == "free":
        return base in live_ids
    return True


def select_live_models(models: list, today: str) -> dict[str, dict]:
    """Filter the raw live catalog down to picker-worthy chat models, by id."""
    live_ids = {m["id"] for m in models if isinstance(m, dict) and m.get("id")}
    selected: dict[str, dict] = {}
    for model in models:
        if not isinstance(model, dict) or not model.get("id"):
            continue
        model_id = model["id"]
        if not _supports_tools(model) or not _is_chat_model(model):
            continue
        if _is_variant(model_id, live_ids):
            continue
        if (model.get("context_length") or 0) < MIN_CONTEXT:
            continue
        expiration = model.get("expiration_date") or ""
        if expiration and expiration <= today:
            continue
        selected[model_id] = model
    return selected


def main(argv: list[str]) -> int:
    dest = hermes_home() / "model-catalog-openrouter.json"

    def give_up(reason: str) -> int:
        """Keep yesterday's file rather than blank the picker. A refresh that
        fails but has a list to fall back on is not a unit failure (exit 0): it
        only warns in the journal, and the timer retries on its next pass. Only
        a cold home with nothing to keep fails, so a first install stays loud."""
        if dest.exists():
            print(f"warn: {reason}, keeping {dest}", file=sys.stderr)
            return 0
        print(f"error: {reason} and no {dest} to fall back on", file=sys.stderr)
        return 1

    pinned: list[str] = []
    for model_id in (*PINNED_MODELS, *argv[1:]):
        model_id = model_id.strip()
        if model_id and model_id not in pinned:
            pinned.append(model_id)

    previous_ids: list[str] = []
    if dest.exists():
        try:
            previous = json.loads(dest.read_text(encoding="utf-8"))
            previous_ids = [
                m["id"]
                for m in (((previous.get("providers") or {}).get(PROVIDER) or {}).get("models") or [])
                if isinstance(m, dict) and m.get("id")
            ]
        except Exception:  # noqa: BLE001 - unreadable previous file: no shrink guard, no diff
            previous_ids = []

    live_payload = None
    for _attempt in range(2):
        live_payload = fetch_json(LIVE_URL)
        if isinstance(live_payload, dict):
            break
    if not isinstance(live_payload, dict):
        return give_up("live OpenRouter catalog unreachable")
    live_models = live_payload.get("data") or []
    if not isinstance(live_models, list) or not live_models:
        return give_up("live OpenRouter catalog carries no models")
    live_by_id = {
        m["id"]: m for m in live_models if isinstance(m, dict) and m.get("id")
    }

    today = datetime.datetime.now(datetime.timezone.utc).date().isoformat()
    selected = select_live_models(live_models, today)
    if len(selected) < MIN_LIVE_MODELS:
        return give_up(
            f"live catalog filtered to {len(selected)} models, below the "
            f"{MIN_LIVE_MODELS} sanity floor"
        )

    # The upstream manifest now only contributes entry metadata (descriptions,
    # the `default` flag) and the provider block; it no longer gates the list.
    manifest = None
    for url in MASTER_URLS:
        manifest = fetch_json(url, timeout=15.0)
        if isinstance(manifest, dict):
            break
    block = {}
    upstream_entries: dict[str, dict] = {}
    if isinstance(manifest, dict):
        block = dict(((manifest.get("providers") or {}).get(PROVIDER)) or {})
        for entry in block.pop("models", None) or []:
            if isinstance(entry, dict) and entry.get("id"):
                upstream_entries[entry["id"]] = entry
    else:
        print("warn: upstream manifest unreachable, generating without its metadata", file=sys.stderr)
    block.setdefault("metadata", {"display_name": "OpenRouter"})

    missing_pinned = [model_id for model_id in pinned if model_id not in live_by_id]
    for model_id in missing_pinned:
        print(
            f"warn: pinned model {model_id} is absent from the live OpenRouter "
            "catalog and will be unselectable in every picker: "
            f"curl -s {LIVE_URL} | grep {model_id} to re-check",
            file=sys.stderr,
        )

    ordered_ids: list[str] = []
    for model_id in pinned:
        if model_id in live_by_id and model_id not in ordered_ids:
            ordered_ids.append(model_id)
            selected.setdefault(model_id, live_by_id[model_id])
    ordered_ids.extend(
        model_id
        for model_id, _model in sorted(
            selected.items(), key=lambda item: -(item[1].get("created") or 0)
        )
        if model_id not in ordered_ids
    )

    if previous_ids and len(ordered_ids) < MAX_SHRINK_RATIO * len(previous_ids):
        return give_up(
            f"generated list shrank to {len(ordered_ids)} models from "
            f"{len(previous_ids)} (>{(1 - MAX_SHRINK_RATIO) * 100:.0f}% drop), refusing to write"
        )

    models = []
    for model_id in ordered_ids:
        entry = dict(upstream_entries.get(model_id) or {})
        entry.setdefault("id", model_id)
        entry.setdefault("description", "")
        entry.setdefault("metadata", {"source": "openrouter-live"})
        models.append(entry)

    out = {
        "version": 1,
        "updated_at": (
            manifest.get("updated_at") if isinstance(manifest, dict) else None
        )
        or datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "metadata": (manifest.get("metadata") or {}) if isinstance(manifest, dict) else {},
        "providers": {PROVIDER: {**block, "models": models}},
    }
    tmp = dest.with_name(dest.name + ".tmp")
    tmp.write_text(json.dumps(out, indent=1) + "\n", encoding="utf-8")
    os.replace(tmp, dest)

    # Re-seed the picker's curated disk cache in its exact on-disk shape
    # ({fetched_at, curated: [[id, description], ...]}): cold processes read
    # it with allow_stale and serve it verbatim, so this is what makes a new
    # model visible without waiting out its TTL. The manifest cache is only
    # dropped: it regenerates from the master fetch on next read.
    curated_cache = hermes_home() / CURATED_CACHE_FILE
    try:
        seed_tmp = curated_cache.with_name(curated_cache.name + ".tmp")
        seed_tmp.write_text(
            json.dumps(
                {
                    "fetched_at": datetime.datetime.now(datetime.timezone.utc).timestamp(),
                    "curated": [[entry["id"], entry.get("description") or ""] for entry in models],
                }
            )
            + "\n",
            encoding="utf-8",
        )
        os.replace(seed_tmp, curated_cache)
    except OSError as exc:  # noqa: BLE001 - reseeding is best-effort, TTLs are the backstop
        print(f"warn: could not seed {curated_cache}: {exc}", file=sys.stderr)
    # Same re-seed for the provider-models disk cache row the Desktop picker
    # actually reads. Its shape is ``{fp, at, models}`` (plus ``fallback`` on
    # curated-fallback rows): keep the existing ``fp`` exactly (see
    # PROVIDER_CACHE_FILE above) and refresh ``at`` so the row is served as
    # fresh for its TTL instead of as stale-while-revalidate. A row whose
    # ``fp`` we cannot find (cold home, rotated credentials) is left alone:
    # ``cached_provider_model_ids`` then falls through to a live fetch, which
    # is the correct behaviour for a credential change. The whole file is
    # rewritten under the same lock name Hermes uses
    # (``provider_models_cache.json.lock``) so a concurrent gateway write
    # cannot clobber the other providers' rows with its older snapshot.
    provider_cache = hermes_home() / PROVIDER_CACHE_FILE
    try:
        now_ts = datetime.datetime.now(datetime.timezone.utc).timestamp()
        try:
            with open(provider_cache, encoding="utf-8") as fh:
                provider_rows = json.load(fh)
        except Exception:  # noqa: BLE001 - missing/corrupt cache: nothing to seed into
            provider_rows = None
        existing = provider_rows.get(PROVIDER) if isinstance(provider_rows, dict) else None
        if isinstance(existing, dict) and existing.get("fp") and isinstance(existing.get("models"), list):
            lock_path = provider_cache.with_name(provider_cache.name + ".lock")
            lock_fd = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o644)
            try:
                import fcntl

                fcntl.flock(lock_fd, fcntl.LOCK_EX)
                # Re-read under the lock: another process may have refreshed
                # the fingerprint (credential rotation) since the first read.
                try:
                    with open(provider_cache, encoding="utf-8") as fh:
                        provider_rows = json.load(fh)
                except Exception:  # noqa: BLE001 - fall back to the first read
                    pass
                existing = provider_rows.get(PROVIDER) if isinstance(provider_rows, dict) else None
                if isinstance(existing, dict) and existing.get("fp"):
                    existing["models"] = ordered_ids
                    existing["at"] = now_ts
                    existing.pop("fallback", None)
                    seed_tmp = provider_cache.with_name(provider_cache.name + ".tmp")
                    seed_tmp.write_text(
                        json.dumps(provider_rows) + "\n", encoding="utf-8"
                    )
                    os.replace(seed_tmp, provider_cache)
                else:
                    print(
                        f"warn: no usable {PROVIDER} row in {provider_cache}, "
                        "leaving the provider cache to a live fetch",
                        file=sys.stderr,
                    )
            finally:
                os.close(lock_fd)
        else:
            print(
                f"warn: no usable {PROVIDER} row in {provider_cache}, "
                "leaving the provider cache to a live fetch",
                file=sys.stderr,
            )
    except OSError as exc:  # noqa: BLE001 - reseeding is best-effort, TTLs are the backstop
        print(f"warn: could not seed {provider_cache}: {exc}", file=sys.stderr)
    try:
        (hermes_home() / MANIFEST_CACHE_FILE).unlink(missing_ok=True)
    except OSError as exc:  # noqa: BLE001 - purge is best-effort, TTLs are the backstop
        print(f"warn: could not purge {hermes_home() / MANIFEST_CACHE_FILE}: {exc}", file=sys.stderr)

    added = [model_id for model_id in ordered_ids if model_id not in previous_ids]
    removed = [model_id for model_id in previous_ids if model_id not in ordered_ids]
    print(
        f"ok: {len(models)} openrouter models "
        f"(+{len(added)} -{len(removed)} vs previous run) -> {dest}"
    )
    if added:
        print(f"added: {', '.join(added)}")
    if removed:
        print(f"removed: {', '.join(removed)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
