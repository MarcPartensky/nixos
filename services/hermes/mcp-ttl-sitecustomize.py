"""Upstream fix: `ttlMs: 0` in an MCP `tools/list` reply must not expire the cache.

Hermes's MCP schema cache (`tools/mcp_schema_cache.py`) records the SEP-2549
freshness hint of every `tools/list` reply and then rejects the entry when
`(now - written_at) * 1000 >= ttl_ms`. Every FastMCP server on this host
answers `ttlMs: 0` (meaning: no freshness lifetime), so Hermes stores 0 and
the entry is stale the instant it is written. Consequence: `lazy: true`
silently falls back to the eager connect for every server, which is exactly
the startup stampede lazy exists to remove. Measured on tower 2026-12-05:
`_register_lazy_from_cache` returned 0 parked servers and 7 eager ones;
with the patch below it parks all 7 and registers 673 tools with zero
connections.

Installed as a PYTHONPATH `sitecustomize` module (services/hermes in the NixOS
flake), so `site` imports it before any Hermes code. It costs nothing at
startup: `tools` is not imported here, a meta_path hook patches the module the
moment something imports it.

Delete this file once the pinned hermes-agent treats a non-positive `ttl_ms`
as "no TTL" (or stops writing the hint when it is <= 0).
"""

import sys
from importlib.abc import Loader, MetaPathFinder

_TARGET = "tools.mcp_schema_cache"


def _wrap_get_cached_entry(module):
    original = getattr(module, "get_cached_entry", None)
    if original is None or getattr(original, "_hermes_ttl_zero_fix", False):
        return

    def get_cached_entry(server_name, fingerprint):
        with module._cache_lock:
            entry = module._load_all().get(server_name)
        if not isinstance(entry, dict) or entry.get("fingerprint") != fingerprint:
            return None
        ttl_ms = entry.get("ttl_ms")
        written_at = entry.get("written_at")
        # A non-positive ttl is "no freshness lifetime", not "expired at once".
        if (
            isinstance(ttl_ms, (int, float))
            and ttl_ms > 0
            and isinstance(written_at, (int, float))
        ):
            import time

            if (time.time() - written_at) * 1000.0 >= float(ttl_ms):
                return None
        return entry

    get_cached_entry._hermes_ttl_zero_fix = True
    get_cached_entry.__wrapped__ = original
    module.get_cached_entry = get_cached_entry


def _wrap_write_cache_entry(module):
    original = getattr(module, "write_cache_entry", None)
    if original is None or getattr(original, "_hermes_ttl_zero_fix", False):
        return

    def write_cache_entry(server_name, fingerprint, **kwargs):
        ttl_ms = kwargs.get("ttl_ms")
        if isinstance(ttl_ms, (int, float)) and ttl_ms <= 0:
            # Do not record a hint Hermes would read back as "expired".
            kwargs["ttl_ms"] = None
        return original(server_name, fingerprint, **kwargs)

    write_cache_entry._hermes_ttl_zero_fix = True
    write_cache_entry.__wrapped__ = original
    module.write_cache_entry = write_cache_entry


def _apply(module):
    try:
        _wrap_get_cached_entry(module)
        _wrap_write_cache_entry(module)
    except Exception:  # never break an interpreter because of this patch
        pass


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
