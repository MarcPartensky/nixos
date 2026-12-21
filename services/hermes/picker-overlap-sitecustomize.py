"""Refine the picker's aggregator-overlap strip: a user-registered *aggregator* row must not gut a
built-in aggregator row.

`hermes_cli.inventory._strip_aggregator_overlaps` drops, from every TRUE routing aggregator row
(``openrouter``, ``custom:*`` proxies), the models a *user-defined* provider row also serves. The
rule assumes a user-registered provider is a SPECIFIC upstream, so its route should win over the
duplicate entry in the aggregator's catalog.

A user-registered ROUTING AGGREGATOR breaks that assumption. On this host (2026-12-16) ``nanogpt``
(nano-gpt.com, 604 models spanning 87 vendors) covers almost the whole OpenRouter curated list, so
the OpenRouter row was cut from 48 models to 6 — `meta/muse-ember-1.1` among the casualties. That
row is the ONLY source the pickers read (`/api/model/options` -> `provider.models`; the mobile,
webapp, desktop and TUI pickers all render it), so Muse Ember 1.1 was unselectable under the
OpenRouter provider in Hermes Mobile even after the curated list named the live id.

Fix: a user-defined row whose models span at least ``_MIN_VENDORS`` distinct ``vendor/model``
prefixes is an aggregator, not a specific provider; its catalog is hidden from the dedup for the
duration of the call and restored immediately after (the row itself is untouched). Measured on the
rows of this host: nanogpt 87 vendors (masked), pool 8, g4f/laptop-abl/kimi-k3-global/hugues 0
(still counted, which is what the rule wants: those are real single-upstream routes).

Why a sitecustomize-style hook and not a patch of the package: the agent's Python tree lives in
uv2nix's project output, not in the wrapper package this flake overrides (see
prompt-history-sitecustomize.py for the same delivery mechanism and the measurements behind it).
This hook is imported by the ``sitecustomize.py`` installed beside it, which ``site`` imports at
interpreter startup only because services/hermes/default.nix puts this directory FIRST on the
PYTHONPATH of every Hermes unit.

Cheap by construction: the wrapper only runs if something builds a picker payload, and it adds one
pass over the rows' model ids. A failure here prints to stderr (journal) and leaves the original
behaviour in place rather than breaking every interpreter.

Delete this file, its import in sitecustomize.py and the install line + anchor in default.nix once
the pinned hermes-agent skips aggregator-shaped user rows on its own.
"""

import sys
from importlib.abc import Loader, MetaPathFinder

_TARGET = "hermes_cli.inventory"

# Distinct `vendor/` prefixes above which a user-defined row is an aggregator, not an upstream.
# This host's rows, measured 2026-12-16: nanogpt 604 models / 87 vendors (masked), pool 28/8,
# g4f 174/0, laptop-abl 16/0, kimi-k3-global 6/0, hugues 6/0. Ten separates them with margin on
# both sides: a genuine single-upstream route would have to re-expose ten vendors to be masked.
_MIN_VENDORS = 10


def _vendor_count(row) -> int:
    """Distinct ``vendor/`` prefixes among a row's model ids (0 when the row uses bare names)."""
    vendors = set()
    for model in row.get("models") or []:
        if not isinstance(model, str) or "/" not in model:
            continue
        vendor = model.split("/", 1)[0].strip().lower()
        if vendor:
            vendors.add(vendor)
    return len(vendors)


def _mask_aggregator_rows(rows) -> list:
    """Empty the catalog of every aggregator-shaped user row; return ``[(row, models), ...]``."""
    masked = []
    for row in rows:
        if not isinstance(row, dict) or not row.get("is_user_defined"):
            continue
        models = row.get("models")
        if not models or _vendor_count(row) < _MIN_VENDORS:
            continue
        masked.append((row, models))
        row["models"] = []
    return masked


def _strip_with_aggregator_guard(original):
    """Wrap ``_strip_aggregator_overlaps`` so aggregator-shaped user rows cannot strip a row."""

    def strip(rows):
        masked = _mask_aggregator_rows(rows)
        try:
            return original(rows)
        finally:
            for row, models in masked:
                row["models"] = models

    strip.__name__ = getattr(original, "__name__", "strip")
    strip.__doc__ = getattr(original, "__doc__", None)
    setattr(strip, "_aggregator_guard", True)
    return strip


def _patch(module) -> None:
    original = getattr(module, "_strip_aggregator_overlaps", None)
    if original is None or getattr(original, "_aggregator_guard", False):
        return
    module._strip_aggregator_overlaps = _strip_with_aggregator_guard(original)


def _apply(module) -> None:
    if module.__name__ != _TARGET:
        return
    try:
        _patch(module)
    except Exception as error:  # keep the backend up; the journal says what broke
        print(f"picker-overlap patch: {module.__name__} failed: {error!r}", file=sys.stderr)


class _PatchLoader(Loader):
    def __init__(self, loader):
        self._loader = loader

    def create_module(self, spec):
        return self._loader.create_module(spec)

    def exec_module(self, module):
        self._loader.exec_module(module)
        _apply(module)

    def __getattr__(self, name):
        return getattr(self._loader, name)


class _PatchFinder(MetaPathFinder):
    def find_spec(self, fullname, path=None, target=None):
        if fullname != _TARGET:
            return None
        for finder in sys.meta_path:
            if finder is self:
                continue
            find_spec = getattr(finder, "find_spec", None)
            if find_spec is None:
                continue
            try:
                spec = find_spec(fullname, path, target)
            except Exception:
                continue
            if spec is None:
                continue
            if spec.loader is not None:
                spec.loader = _PatchLoader(spec.loader)
            return spec
        return None


if not any(isinstance(f, _PatchFinder) for f in sys.meta_path):
    sys.meta_path.insert(0, _PatchFinder())

# Belt and braces: this hook runs at interpreter startup (before any picker import), but patch the
# target too if something already loaded it.
_loaded = sys.modules.get(_TARGET)
if _loaded is not None:
    _apply(_loaded)
