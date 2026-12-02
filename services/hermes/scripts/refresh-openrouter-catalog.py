#!/usr/bin/env python3
"""Regenerate the self-hosted OpenRouter curation list used by the Hermes model picker.

Hermes resolves an OpenRouter row in the picker from the curated manifest
(``model_catalog.providers.openrouter.url``), not from the provider's live
``/v1/models`` listing. A model that is absent from the upstream manifest is
therefore unselectable, even when OpenRouter serves it and it supports tools.
This script mirrors the upstream master manifest's ``openrouter`` block and
injects the extra model ids given on the command line, so they become regular
OpenRouter entries (favourite-able, same profile, same ZDR / routing policy).

The master URL is fetched directly (never through the override this script
writes, which would be circular). Nothing is written when the fetch or the
manifest shape fails: a failed refresh keeps the previous file, so the picker
never loses its list.
"""

from __future__ import annotations

import json
import os
import sys
import urllib.request
from pathlib import Path

MASTER_URLS = (
    # Docusaurus site, then the raw copy of the same manifest (Vercel occasionally
    # 403s non-browser clients on the first one).
    "https://hermes-agent.nousresearch.com/docs/api/model-catalog.json",
    "https://raw.githubusercontent.com/NousResearch/hermes-agent/main/website/static/api/model-catalog.json",
)
PROVIDER = "openrouter"
# The GUI picker renders only the first 50 models of a provider row until the user
# searches, so an extra model inserted at the very end would stay invisible.
INSERT_AT = 1
USER_AGENT = "hermes-catalog-refresh/1.0"
# Models the upstream curation list does not carry, kept locally. Listed here (and
# not only on the command line) so a bare `python3 refresh-openrouter-catalog.py`
# -- what the systemd timer runs -- keeps them. Arguments are added on top.
EXTRA_MODELS = ("google/gemma-4-26b-a4b-it",)


def hermes_home() -> Path:
    return Path(os.environ.get("HERMES_HOME") or (Path.home() / ".hermes"))


def fetch_manifest(url: str, timeout: float = 15.0) -> dict | None:
    req = urllib.request.Request(
        url, headers={"Accept": "application/json", "User-Agent": USER_AGENT}
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return json.loads(resp.read().decode())
    except Exception as exc:  # noqa: BLE001 - any failure means "try the next URL"
        print(f"warn: {url}: {exc}", file=sys.stderr)
        return None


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

    extras: list[str] = []
    for model_id in (*EXTRA_MODELS, *argv[1:]):
        model_id = model_id.strip()
        if model_id and model_id not in extras:
            extras.append(model_id)
    manifest = None
    for url in MASTER_URLS:
        manifest = fetch_manifest(url)
        if isinstance(manifest, dict):
            break
    if not isinstance(manifest, dict):
        return give_up("master manifest unreachable")

    block = ((manifest.get("providers") or {}).get(PROVIDER)) or {}
    models = [m for m in (block.get("models") or []) if isinstance(m, dict) and m.get("id")]
    if not models:
        return give_up("master manifest carries no openrouter models")

    known = {m["id"] for m in models}
    added: list[str] = []
    for offset, model_id in enumerate(extras):
        if model_id in known:
            continue
        models.insert(
            min(INSERT_AT + offset, len(models)),
            {"id": model_id, "description": "", "metadata": {"source": "local-curation"}},
        )
        known.add(model_id)
        added.append(model_id)

    out = {
        "version": 1,
        "updated_at": manifest.get("updated_at"),
        "metadata": manifest.get("metadata") or {},
        "providers": {PROVIDER: {**block, "models": models}},
    }
    tmp = dest.with_name(dest.name + ".tmp")
    tmp.write_text(json.dumps(out, indent=1) + "\n", encoding="utf-8")
    os.replace(tmp, dest)
    print(f"ok: {len(models)} openrouter models, {len(added)} injected "
          f"({', '.join(added) if added else 'none'}) -> {dest}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
