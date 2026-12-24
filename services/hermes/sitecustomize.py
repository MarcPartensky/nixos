"""Hermes-local interpreter hooks, imported by ``site`` at startup.

Installed as ``sitecustomize.py`` by ``services/hermes/default.nix``
(``hermesConstantsManagedHome``), which the module also puts FIRST on the
PYTHONPATH of every Hermes unit: ``site`` imports the first ``sitecustomize`` it
finds on ``sys.path``, and the Nix python ships its own in its site-packages
(measured 2026-12-14: with the hooks directory last, this file never ran and the
MCP schema-cache patch below was dead). Setting PYTHONPATH on the unit works
because the package's own wrapper *appends* its entries to the existing value.

Each import is a patch with its own docstring and its own removal condition:

- ``mcp_ttl_sitecustomize``: an MCP ``ttlMs: 0`` is "no freshness lifetime", not
  "expired at once" (the venv's schema cache treats it as the latter, which turns
  ``lazy: true`` into an eager connect for every server).
- ``prompt_history_sitecustomize``: backports the ``prompt.history.list`` /
  ``prompt.history.add`` verbs that Hermes Mobile >= 5.1.0 and Desktop call; the
  pinned hermes-agent predates them and answered ``-32601``.
- ``picker_overlap_sitecustomize``: the picker's aggregator-overlap dedup lets a
  user-registered routing aggregator (nanogpt) gut the built-in OpenRouter row;
  aggregator-shaped user rows are hidden from that dedup.
- ``matrix_live_send_sitecustomize``: a Matrix send from another process goes
  through the running gateway instead of a second client on the same E2EE device.
"""

import matrix_live_send_sitecustomize  # noqa: F401
import mcp_ttl_sitecustomize  # noqa: F401
import picker_overlap_sitecustomize  # noqa: F401
import prompt_history_sitecustomize  # noqa: F401
