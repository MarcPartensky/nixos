"""Send Matrix messages through the running gateway instead of a second E2EE client.

`_send_matrix_via_adapter` (gateway/outbound/senders.py) reuses the live adapter
only when it runs INSIDE the gateway process. Everywhere else (`hermes send`,
the desktop/mobile backends) it opens the same device and the same crypto.db a
second time, which desynchronizes the olm ratchets: SEE
hooks/matrix-live-send/handler.py, the server side of this patch.

Rules:
- inside the gateway: unchanged;
- nobody listens on $HERMES_HOME/matrix-send.sock (gateway down): unchanged, the
  ephemeral connection is then the only client and is safe;
- somebody listens: its answer is final, errors included. Falling back to the
  ephemeral path there would recreate the very conflict this removes.

Delete this file and the hook once hermes-agent routes standalone Matrix sends
through its own gateway.
"""

import functools
import sys
from importlib.abc import Loader, MetaPathFinder

_TARGET = "gateway.outbound.senders"
_TIMEOUT = 150


async def _ask_gateway(request):
    """The gateway's answer, or None when no gateway listens."""
    import asyncio
    import json
    import os

    from hermes_constants import get_hermes_home

    path = os.path.join(str(get_hermes_home()), "matrix-send.sock")
    try:
        reader, writer = await asyncio.open_unix_connection(path)
    except (FileNotFoundError, ConnectionRefusedError):
        return None
    except OSError as exc:
        return {"error": f"Matrix send failed: gateway socket: {exc}"}
    try:
        async with asyncio.timeout(_TIMEOUT):
            writer.write(json.dumps(request).encode("utf-8"))
            writer.write_eof()
            answer = json.loads(await reader.read())
        if isinstance(answer, dict):
            return answer
        return {"error": "Matrix send failed: invalid answer from the gateway"}
    except (OSError, ValueError, TimeoutError) as exc:
        return {"error": f"Matrix send failed: gateway socket: {type(exc).__name__}: {exc}"}
    finally:
        writer.close()


def _in_gateway():
    run = sys.modules.get("gateway.run")
    ref = getattr(run, "_gateway_runner_ref", None)
    return ref is not None and ref() is not None


def _apply(module):
    original = module._send_matrix_via_adapter
    if getattr(original, "_hermes_live_send", False):
        return

    @functools.wraps(original)
    async def _send_matrix_via_adapter(pconfig, chat_id, message, media_files=None, thread_id=None):
        if not _in_gateway():
            answer = await _ask_gateway({
                "op": "send", "chat_id": chat_id, "message": message, "thread_id": thread_id,
                "media_files": [[str(path), bool(voice)] for path, voice in media_files or []],
            })
            if answer is not None:
                return answer
        return await original(pconfig, chat_id, message, media_files, thread_id)

    _send_matrix_via_adapter._hermes_live_send = True
    module._send_matrix_via_adapter = _send_matrix_via_adapter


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
            find_spec = getattr(finder, "find_spec", None)
            if finder is self or find_spec is None:
                continue
            spec = find_spec(fullname, path, target)
            if spec is not None:
                if spec.loader is not None:
                    spec.loader = _PatchLoader(spec.loader)
                return spec
        return None


sys.meta_path.insert(0, _PatchFinder())
