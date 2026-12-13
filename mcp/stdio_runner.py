#!/usr/bin/env python3
"""Serve one existing FastMCP server file over stdio.

The single MCP host (modules/nixos/mcp-host-rs) only knows how to spawn a
command over stdio: it has no in-process mounting like the Python host
(mcp/main.py). This runner is the bridge for the hand-written `.py` servers:
it imports the file by path, finds its FastMCP instance and serves it on
stdin/stdout.

Usage:
    python stdio_runner.py <name> <path/to/server.py>

The import shim is the same as mcp/main.py: several servers import FastMCP
from `mcp.server.fastmcp` (the official SDK, which cannot compose) instead of
the standalone package, and their code is not touched for that.
"""

from __future__ import annotations

import importlib.util
import os
import sys
import tempfile
import types
from pathlib import Path


def install_shim() -> None:
    import fastmcp

    fm = types.ModuleType("mcp.server.fastmcp")
    fm.FastMCP = fastmcp.FastMCP
    sys.modules.setdefault("mcp", types.ModuleType("mcp"))
    sys.modules.setdefault("mcp.server", types.ModuleType("mcp.server"))
    sys.modules["mcp.server.fastmcp"] = fm


def load_server(name: str, path: str):
    """Return the FastMCP instance served by `path`.

    Two shapes exist in this repo:
      - a full server file that instantiates FastMCP (`mcp`, `app` or `server`);
      - a hot module (services written for mcp/main.py's FileSystemProvider)
        that only decorates functions with `@tool` from `fastmcp.tools`.
    The second shape gets a one-file directory so FileSystemProvider sees only
    its own module: pointing it at the shared modules dir would serve every
    sibling module from each child and duplicate the tools.
    """
    import fastmcp

    spec = importlib.util.spec_from_file_location(
        f"hermes_mcp_{name.replace('-', '_')}", path
    )
    if spec is None or spec.loader is None:
        raise ImportError(f"{name}: unreadable path ({path})")
    module = importlib.util.module_from_spec(spec)
    # Some servers resolve data files relative to their own directory.
    here = os.path.dirname(os.path.abspath(path))
    sys.path.insert(0, here)
    spec.loader.exec_module(module)
    for attr in ("mcp", "app", "server"):
        candidate = getattr(module, attr, None)
        if isinstance(candidate, fastmcp.FastMCP):
            return candidate

    from fastmcp.server.providers import FileSystemProvider

    root = tempfile.mkdtemp(prefix=f"mcp-{name}-")
    os.symlink(os.path.abspath(path), os.path.join(root, os.path.basename(path)))
    return fastmcp.FastMCP(name, providers=[FileSystemProvider(Path(root))])



def main() -> None:
    if len(sys.argv) < 3:
        print(__doc__, file=sys.stderr)
        raise SystemExit(2)
    name, path = sys.argv[1], sys.argv[2]
    install_shim()
    server = load_server(name, path)
    # Nothing may be printed on stdout before the protocol stream: banners and
    # logs go to stderr, which the host records.
    server.run(transport="stdio", show_banner=False)


if __name__ == "__main__":
    main()
