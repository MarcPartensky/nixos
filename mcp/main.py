#!/usr/bin/env python3
# mcp/main.py
# A single MCP process hosting all the in-house servers.
#
# Why: today each Hermes session starts one process per server
# (32 per session, 133 measured on tower), each with its own Python
# interpreter and its copy of the SDK. Measurement: 54 MB of RSS and 910 ms of startup per
# process, of which 33 ms of interpreter and 1005 ms of SDK import. A single
# process pays that once.
#
# How the existing servers are reused WITHOUT being modified: they do
# `from mcp.server.fastmcp import FastMCP`, which has no composition. So a shim
# is installed in sys.modules so that this name resolves to the standalone
# package `fastmcp` (3.2.3 in nixpkgs), which has import_server / mount. Gain
# measured on 5 real servers: import of 16 to 37 ms each, no failure.
#
# Adding an existing server: an entry in the JSON manifest (name -> path
# of the .py). Adding a new tool without restarting: drop a file in the
# modules directory (decorator `from fastmcp.tools import tool`), served by the
# FileSystemProvider.
import asyncio
import contextlib
import importlib.util
import json
import os
import sys
import time
import types
from contextlib import asynccontextmanager
from pathlib import Path

import fastmcp
from fastmcp import FastMCP
from fastmcp.server.providers import FileSystemProvider

# Seconds a proxied child may stay untouched before it is killed. The
# daemon keeps the CONNECTION definition, not the process: killing a child
# costs one cold start (0.05 s for a Rust binary, 0.5 to 3 s for a Python or
# node one) on the first call that needs it again.
IDLE_TIMEOUT_DEFAULT = float(os.environ.get("MCP_HOST_IDLE", "600"))
REAP_INTERVAL = float(os.environ.get("MCP_HOST_REAP_INTERVAL", "30"))
# Tool schemas are cached on disk so that a listing never has to start a
# child: the hourglass stays empty at rest while `tools/list` answers
# instantly. Same idea as Hermes' own mcp_schema_cache, one layer down.
SCHEMA_CACHE_DIR = Path(os.environ.get("MCP_HOST_CACHE", "/var/lib/mcp/cache"))
SCHEMA_TTL = float(os.environ.get("MCP_HOST_SCHEMA_TTL", "21600"))
SCHEMA_CONCURRENCY = int(os.environ.get("MCP_HOST_SCHEMA_CONCURRENCY", "4"))
SCHEMA_REFRESH_DELAY = float(os.environ.get("MCP_HOST_SCHEMA_DELAY", "5"))

# name -> client, filled by _mount_stdio_proxy, read by the reaper.
_POOL: dict[str, "_PooledClient"] = {}


def _cache_path(name: str) -> Path:
    return SCHEMA_CACHE_DIR / f"{name}.json"


def _load_schema_cache(name: str) -> list[dict] | None:
    """Returns the cached tool schemas of a server, if any and still usable."""
    try:
        payload = json.loads(_cache_path(name).read_text())
        tools = payload.get("tools")
        return tools if tools else None
    except Exception:
        return None


def _cache_age(name: str) -> float:
    try:
        return time.time() - _cache_path(name).stat().st_mtime
    except Exception:
        return float("inf")


def _save_schema_cache(name: str, tools: list[dict]) -> None:
    try:
        SCHEMA_CACHE_DIR.mkdir(parents=True, exist_ok=True)
        tmp = _cache_path(name).with_suffix(".tmp")
        tmp.write_text(json.dumps({"saved": time.time(), "tools": tools}))
        tmp.replace(_cache_path(name))
    except Exception as exc:
        print(
            f"[mcp-host] cannot write schema cache for {name}: {exc}",
            file=sys.stderr,
        )


class _PooledClient:
    """Client wrapper whose session outlives one MCP call and dies when idle.

    Why not `Client` directly: fastmcp's ProxyProvider does `async with
    client:` around EVERY tool call, and `Client._disconnect()` stops the
    session, hence the child process, as soon as its nesting counter reaches
    0. Mounted through `create_proxy()`, a plain client therefore either
    respawns the child on every call (cold start paid each time) or keeps it
    for the life of the daemon (the 15 permanent children measured on
    02/12/2026, 478 MB).

    Here the wrapper holds ONE permanent reference ("keeper") on the inner
    client, so the per-call enter/exit only moves the counter 1 <-> 2 and
    never stops the session. The reaper is the only thing that stops it, and
    only after `idle_timeout` seconds without a call: the next call
    re-establishes the keeper and pays one cold start.
    """

    def __init__(self, inner, name: str, idle_timeout: float):
        self._inner = inner
        self.name = name
        self.idle_timeout = idle_timeout
        self.in_flight = 0
        self.last_used = time.monotonic()
        self.lock = asyncio.Lock()
        self._keeper = False
        self._reaping = False
        self._broken = False
        self.spawns = 0
        self.reaps = 0

    # Everything else (list_tools, call_tool_mcp, ...) goes to the inner client.
    def __getattr__(self, item):
        return getattr(self._inner, item)

    def is_alive(self) -> bool:
        task = self._inner._session_state.session_task
        return task is not None and not task.done()

    async def list_tools(self, *args, **kwargs):
        """Records the live tool schemas so the next boot needs no child."""
        tools = await self._inner.list_tools(*args, **kwargs)
        try:
            _save_schema_cache(
                self.name,
                [t.model_dump(mode="json", exclude_none=True) for t in tools],
            )
        except Exception as exc:
            print(
                f"[mcp-host] schema dump failed for {self.name}: {exc}",
                file=sys.stderr,
            )
        return tools

    async def __aenter__(self):
        # A reap in progress must not be raced by a new call: the child it is
        # about to kill would die mid-request.
        while True:
            async with self.lock:
                if not self._reaping:
                    self.in_flight += 1
                    self.last_used = time.monotonic()
                    break
            await asyncio.sleep(0.005)
        try:
            if not self._keeper or self._broken or not self.is_alive():
                if self._keeper:
                    # The child died under us (kill, OOM, crash): the session
                    # task can still look alive, so drop it before reconnecting.
                    with contextlib.suppress(Exception):
                        await self._inner._disconnect(force=True)
                    self._keeper = False
                # Announced before the await so concurrent first calls do not
                # each claim to have spawned the same child.
                self._keeper = True
                self._broken = False
                self.spawns += 1
                print(
                    f"[mcp-host] spawning {self.name} "
                    f"(idle timeout {self.idle_timeout:.0f}s)",
                    file=sys.stderr,
                )
                await self._inner.__aenter__()  # permanent reference
            await self._inner.__aenter__()  # reference for this call
        except BaseException:
            self.in_flight -= 1
            self._keeper = False
            raise
        return self

    async def __aexit__(self, exc_type, exc, tb):
        try:
            if exc_type is not None and exc_type.__name__ != "ToolError":
                # A failed call means the pipe may be wedged: never keep a
                # broken session, the next call pays a cold start instead.
                # ToolError is the *server* refusing a request, not a dead pipe.
                self._broken = True
            return await self._inner.__aexit__(exc_type, exc, tb)
        finally:
            self.in_flight = max(0, self.in_flight - 1)
            self.last_used = time.monotonic()

    async def reap(self) -> bool:
        async with self.lock:
            if self.in_flight > 0 or not self.is_alive():
                return False
            self._reaping = True
            try:
                self._keeper = False
                await self._inner._disconnect(force=True)
            except Exception as exc:  # a broken child must not kill the reaper
                print(
                    f"[mcp-host] reap {self.name}: {type(exc).__name__}: {exc}",
                    file=sys.stderr,
                )
                return False
            finally:
                self._reaping = False
            self.reaps += 1
            print(
                f"[mcp-host] reaped {self.name} after {self.idle_timeout:.0f}s idle "
                f"({self.spawns} spawns, {self.reaps} reaps)",
                file=sys.stderr,
            )
            return True


async def _reap_loop() -> None:
    """Kills proxied children that no call has touched for their idle timeout."""
    while True:
        await asyncio.sleep(REAP_INTERVAL)
        now = time.monotonic()
        for client in list(_POOL.values()):
            if now - client.last_used >= client.idle_timeout:
                await client.reap()


async def _refresh_schemas() -> None:
    """Spawns each stale server once, records its schemas, lets it be reaped."""
    sem = asyncio.Semaphore(max(1, SCHEMA_CONCURRENCY))

    async def one(client):
        if _cache_age(client.name) < SCHEMA_TTL:
            return
        async with sem:
            try:
                async with client:
                    tools = await client.list_tools()
                print(
                    f"[mcp-host] schema cached for {client.name}: {len(tools)} tools",
                    file=sys.stderr,
                )
            except Exception as exc:
                print(
                    f"[mcp-host] schema refresh of {client.name} failed "
                    f"({type(exc).__name__}: {exc}); keeping the old cache",
                    file=sys.stderr,
                )

    await asyncio.gather(*(one(c) for c in list(_POOL.values())))


async def _schema_loop() -> None:
    await asyncio.sleep(SCHEMA_REFRESH_DELAY)
    while True:
        await _refresh_schemas()
        await asyncio.sleep(SCHEMA_TTL)


@asynccontextmanager
async def _lifespan(_server):
    reaper = asyncio.create_task(_reap_loop(), name="mcp-host-reaper")
    schemas = asyncio.create_task(_schema_loop(), name="mcp-host-schemas")
    try:
        yield {}
    finally:
        for task in (reaper, schemas):
            task.cancel()
            with contextlib.suppress(asyncio.CancelledError, Exception):
                await task


def _install_shim() -> None:
    """Makes `mcp.server.fastmcp` point to the standalone fastmcp package.

    The existing servers import FastMCP from the official SDK, which cannot
    compose. Their code is not touched: the import target is
    replaced. sys.modules is consulted before disk, so the shim wins.
    """
    fm = types.ModuleType("mcp.server.fastmcp")
    fm.FastMCP = fastmcp.FastMCP
    sys.modules.setdefault("mcp", types.ModuleType("mcp"))
    sys.modules.setdefault("mcp.server", types.ModuleType("mcp.server"))
    sys.modules["mcp.server.fastmcp"] = fm


def _load_server(name: str, path: str):
    """Imports an existing server by path and returns its FastMCP instance."""
    spec = importlib.util.spec_from_file_location(f"hermes_mcp_{name.replace('-', '_')}", path)
    if spec is None or spec.loader is None:
        raise ImportError(f"{name}: unreadable path ({path})")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    for attr in ("mcp", "app", "server"):
        candidate = getattr(module, attr, None)
        if isinstance(candidate, FastMCP):
            return candidate
    raise AttributeError(f"{name}: no FastMCP object (mcp/app/server) in {path}")


def _load_stdio_manifest(path: str) -> dict:
    """Loads the manifest of stdio servers to proxy (name -> command).

    Shape: {"gitea": {"command": "...", "args": [...], "env": {...}}, ...}.
    These servers are started BY THE DAEMON, once for all sessions,
    instead of one process per Hermes session (measurement of 21/11/2026: 26
    stdio servers x 5 sessions = 103 processes, 322 threads, 10.6 GB).
    """
    p = Path(path)
    if not p.is_file():
        return {}
    try:
        return json.loads(p.read_text())
    except Exception as exc:
        print(f"[mcp-host] unreadable stdio manifest ({path}): {exc}", file=sys.stderr)
        return {}


def _mount_stdio_proxy(root: FastMCP, name: str, spec: dict) -> None:
    """Mounts an existing stdio server as a proxy, without modifying its code.

    The proxy is a HOURGLASS: the child is started on the first request that
    touches its tools, kept while calls keep coming, killed after
    `idle_timeout_s` without a call, and restarted transparently by the next
    one. `FastMCPProxy(client_factory=...)` is used directly instead of
    `create_proxy(Client(...))`: the latter calls the factory on EVERY tool
    call, so it either respawns the child each time (one cold start per call)
    or never frees it.
    `namespace=name` is essential: without it the 26 servers expose their
    tools flat and 57 tools with the same name overwrite each other (measurement: 459 tools
    instead of 516). With it, each tool becomes `<server>_<tool>`.
    """
    from fastmcp.client import Client, StdioTransport
    from fastmcp.server.providers.proxy import FastMCPProxy, ProxyTool

    transport = StdioTransport(
        command=spec["command"],
        args=list(spec.get("args") or []),
        env={**os.environ, **(spec.get("env") or {})},
        # keep_alive=False is what makes the hourglass possible: fastmcp's
        # default (True) leaves the subprocess alive after a disconnect, so
        # the reaper closed the session but the 56 MB node/python child kept
        # running (measured on 02/12/2026: reap logged, process still there).
        keep_alive=False,
    )
    idle = float(spec.get("idle_timeout_s") or IDLE_TIMEOUT_DEFAULT)
    pooled = _PooledClient(Client(transport, name=name), name, idle)
    _POOL[name] = pooled

    cached = _load_schema_cache(name)
    if cached:
        import mcp.types as mcp_types

        server = FastMCP(name)
        restored = 0
        for raw in cached:
            try:
                server.add_tool(
                    ProxyTool.from_mcp_tool(
                        lambda: pooled, mcp_types.Tool.model_validate(raw)
                    )
                )
                restored += 1
            except Exception as exc:
                print(
                    f"[mcp-host] cannot restore tool in {name}: {exc}",
                    file=sys.stderr,
                )
        if restored == len(cached):
            root.mount(server, namespace=name)
            print(
                f"[mcp-host] {name}: {restored} tools from schema cache, "
                f"no child started",
                file=sys.stderr,
            )
            return
        # A partial restore would silently hide tools: prefer the live proxy.
        print(
            f"[mcp-host] {name}: only {restored}/{len(cached)} tools restored "
            f"from cache, falling back to the live proxy",
            file=sys.stderr,
        )

    root.mount(
        FastMCPProxy(client_factory=lambda: pooled, name=name),
        namespace=name,
    )


def build(manifest: dict, modules_dir: Path | None, stdio: dict | None = None) -> FastMCP:
    """Builds the root server: existing servers + hot modules."""
    _install_shim()
    root = FastMCP("hermes-tools", lifespan=_lifespan)
    failed = {}
    for name, path in sorted(manifest.items()):
        try:
            # mount() is synchronous and establishes a dynamic connection;
            # import_server() is async (copy at import): do not call it
            # without await, otherwise no tool is mounted and no error is
            # raised (the only symptom is a RuntimeWarning).
            # No namespace: the tools already carry their app's prefix
            # (shlink_health, beef_logs...), so renaming them would break the skills
            # and crons that cite them by their full name.
            root.mount(_load_server(name, path))
        except Exception as exc:  # a broken server must not prevent the others
            failed[name] = f"{type(exc).__name__}: {exc}"
    for name, spec in sorted((stdio or {}).items()):
        try:
            _mount_stdio_proxy(root, name, spec)
        except Exception as exc:
            failed[f"stdio:{name}"] = f"{type(exc).__name__}: {exc}"
    if modules_dir and modules_dir.is_dir():
        # reload=True: without it, FileSystemProvider scans the directory only
        # once at startup, so dropping a .py into /var/lib/mcp/modules
        # exposes nothing before a daemon restart (observed on 14/11/2026:
        # adguard.py placed, 99 tools served, no adguard_*). The re-scan happens
        # per request, on a directory of a few files: zero cost.
        root.add_provider(FileSystemProvider(modules_dir, reload=True), namespace="")
    for name, err in failed.items():
        print(f"[mcp-host] FAILURE {name}: {err}", file=sys.stderr)
    return root


def main() -> None:
    manifest_path = os.environ.get("MCP_HOST_MANIFEST", "/etc/mcp-host/servers.json")
    modules_dir = Path(os.environ.get("MCP_HOST_MODULES", "/var/lib/mcp/modules"))
    host = os.environ.get("MCP_HOST_ADDR", "127.0.0.1")
    port = int(os.environ.get("MCP_HOST_PORT", "4780"))

    manifest = {}
    p = Path(manifest_path)
    if p.is_file():
        manifest = json.loads(p.read_text())
    else:
        print(f"[mcp-host] manifest absent ({manifest_path}), starting with modules only", file=sys.stderr)

    stdio = _load_stdio_manifest(os.environ.get("MCP_HOST_STDIO", "/etc/mcp-host/stdio.json"))
    if stdio:
        print(
            f"[mcp-host] {len(stdio)} stdio servers proxied by this daemon "
            f"(idle {IDLE_TIMEOUT_DEFAULT:.0f}s, reap every {REAP_INTERVAL:.0f}s)",
            file=sys.stderr,
        )

    root = build(manifest, modules_dir, stdio)
    print(f"[mcp-host] {len(manifest)} servers + {modules_dir} on http://{host}:{port}/mcp", file=sys.stderr)
    # Configurable transport: this machine's Hermes runtime does not have
    # mcp.client.streamable_http, so streamable-http fails with
    # "requires HTTP transport but ... not available". SSE, however, works.
    transport = os.environ.get("MCP_HOST_TRANSPORT", "sse")
    print(
        f"[mcp-host] {len(manifest)} servers + {modules_dir} on "
        f"http://{host}:{port} (transport {transport})",
        file=sys.stderr,
    )
    root.run(transport=transport, host=host, port=port)


if __name__ == "__main__":
    main()
