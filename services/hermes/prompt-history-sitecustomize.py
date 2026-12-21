"""Backport: serve `prompt.history.list` / `prompt.history.add` on this host's pin.

Hermes Mobile (>= 5.1.0, upstream f4e046bf #2066) and Desktop add the prompt the
owner just sent to the composer history. The pinned hermes-agent (2026.9.24,
upstream 514e2cbd, ~13k commits behind) neither declares the two verbs in
`tui_gateway/contracts/canonical.py` nor serves them from
`gateway/session_controls.py`, so every send answered

    -32601 unknown method: prompt.history.add — not available on this Hermes backend

and the app rendered that refusal as an error block over the turn (reported
2026-12-14 with a screenshot). Upstream implements both in
`gateway/session_prompt_history.py` (commit 9a9752fd); this host ships that file
as `session_prompt_history.py` and registers it here.

Why a sitecustomize-style hook and not a patch of the package: the agent code lives in
uv2nix's project output, not in the wrapper package this flake overrides, and
`hermes_cli.main` re-prepends that directory to `sys.path` on import — measured
2026-12-14: after `import hermes_cli.main`, `sys.path[0]` is the project
site-packages, so nothing on PYTHONPATH can shadow `gateway`/`tui_gateway`.
A meta_path loader patches the modules the moment they are imported, which is early
enough: `rpc_dispatch` reads the method table per request and `dispatch` calls
`handlers()` per connection.

It is imported by the ``sitecustomize.py`` installed beside it, which `site` imports at
startup only because services/hermes/default.nix puts this directory FIRST on the
PYTHONPATH of every Hermes unit (the Nix python ships its own sitecustomize in the
first entry otherwise, measured 2026-12-14: with the hooks last, neither this module
nor the MCP schema-cache patch ever ran).

Three halves are required, one per route: the contract of the authority route
(`CANONICAL_METHODS`), the authority's own handler table, and — because
`hermes serve --isolated` attaches no authority at all, so its socket answers from
`tui_gateway.server._methods` — the legacy route's contract table and handler.

Loud but harmless: a failure here prints to stderr (journal) and leaves the
backend running rather than breaking every interpreter. Delete this file, its
import in hermes-agent-managed-home.py and `session_prompt_history.py` once the
hermes-agent input moves past 9a9752fd.
"""

import sys
from importlib.abc import Loader, MetaPathFinder

_CONTRACTS = "tui_gateway.contracts.canonical"
_AUTHORITY = "gateway.session_controls"
_LEGACY = "tui_gateway.server"


def _field(params, name):
    """A validated params model or the raw dict (test doubles send either)."""
    return getattr(params, name, None) if not isinstance(params, dict) else params.get(name)


def _declare_legacy(module) -> None:
    """Serve both verbs on the legacy ``tui_gateway`` route as well.

    ``hermes serve --isolated`` (the Hermes Mobile backend) attaches no session authority, so
    its socket answers from ``server._methods`` instead of ``AuthorityConnection``: the two
    contract tables are separate (``registry.METHODS`` vs ``registry.CANONICAL_METHODS``) and a
    verb must be declared in the table of the route that serves it. Harmless on a backend that
    does have an authority: the authority answers first and this entry stays unused.
    """
    from tui_gateway.contracts import registry
    from tui_gateway.contracts.base import Result
    from tui_gateway.contracts.common import ProfileParams
    from persistence.core.errors import AuthorityRefusal

    import session_prompt_history as history

    if "prompt.history.add" in getattr(module, "_methods", {}):
        return

    class PromptHistoryListParams(ProfileParams):
        """``profile`` only (inherited): one owner, one history, every surface."""

    class PromptHistoryListResult(Result):
        """Newest first, unique, at most 1000."""

        entries: list[str]

    class PromptHistoryAddParams(ProfileParams):
        text: str

    class PromptHistoryAddResult(Result):
        ok: bool

    for name, params, result, doc in (
        ("prompt.history.list", PromptHistoryListParams, PromptHistoryListResult,
         "The machine owner's prompt history for this profile, newest first."),
        ("prompt.history.add", PromptHistoryAddParams, PromptHistoryAddResult,
         "Append one prompt the owner sent to the profile's prompt history."),
    ):
        if name not in registry.METHODS:
            registry.method(name, params=params, result=result, doc=doc)

    def list_history(rid, params):
        try:
            home = history.home_for(params if isinstance(params, dict) else params.model_dump())
        except AuthorityRefusal as refusal:
            return module._err(rid, 4030, str(refusal))
        return {"jsonrpc": "2.0", "id": rid, "result": {"entries": history.read_entries(home)}}

    def add_history(rid, params):
        text = _field(params, "text")
        if not isinstance(text, str):
            return module._err(rid, -32602, "invalid params: text must be a string")
        try:
            home = history.home_for(params if isinstance(params, dict) else params.model_dump())
        except AuthorityRefusal as refusal:
            return module._err(rid, 4030, str(refusal))
        if text.strip():
            history.append_entry(home, text.strip())
        return {"jsonrpc": "2.0", "id": rid, "result": {"ok": True}}

    module.register_method("prompt.history.list", list_history)
    module.register_method("prompt.history.add", add_history)


def _declare(module) -> None:
    """Declare both verbs exactly like upstream's canonical.py does."""
    from tui_gateway.contracts import registry

    if "prompt.history.add" in registry.CANONICAL_METHODS:
        return

    Result = module.Result
    ProfileParams = module.ProfileParams
    canonical_method = module.canonical_method

    class PromptHistoryListResult(Result):
        """Newest first, unique, at most 1000: the owner's prompts from every surface."""

        entries: list[str]

    class PromptHistoryAddParams(ProfileParams):
        text: str

    class PromptHistoryAddResult(Result):
        ok: bool

    canonical_method(
        "prompt.history.list",
        params=ProfileParams,
        result=PromptHistoryListResult,
        doc="The machine owner's prompt history (`<profile home>/.hermes_history`, the file the "
        "classic CLI and the TUI complete from), for Desktop's composer suggestions.",
    )
    canonical_method(
        "prompt.history.add",
        params=PromptHistoryAddParams,
        result=PromptHistoryAddResult,
        doc="Append one prompt the owner sent from Desktop to the profile's prompt history "
        "(skipped when it repeats the newest entry).",
    )


def _register(module) -> None:
    """Register the two handlers in `AuthorityConnection.handlers()`."""
    authority = getattr(module, "AuthorityConnection", None)
    if authority is None:
        return
    original = authority.handlers
    if getattr(original, "_hermes_prompt_history_fix", False):
        return

    def handlers(self):
        registered = original(self)
        from session_prompt_history import handlers as prompt_history_handlers

        # setdefault, not update: a future upstream registration wins.
        for name, handler in prompt_history_handlers(self).items():
            registered.setdefault(name, handler)
        return registered

    handlers._hermes_prompt_history_fix = True
    handlers.__wrapped__ = original
    authority.handlers = handlers


_PATCHES = {_CONTRACTS: _declare, _AUTHORITY: _register, _LEGACY: _declare_legacy}


def _apply(module) -> None:
    patch = _PATCHES.get(module.__name__)
    if patch is None:
        return
    try:
        patch(module)
    except Exception as error:  # keep the backend up; the journal says what broke
        print(f"prompt-history patch: {module.__name__} failed: {error!r}", file=sys.stderr)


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
        if fullname not in _PATCHES:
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

# Belt and braces: this hook runs at interpreter startup (before any gateway import), but
# patch whatever a target module already loaded, then let the finder catch the rest.
for _name, _patch in _PATCHES.items():
    _module = sys.modules.get(_name)
    if _module is not None:
        _apply(_module)
