# Gateway hook "matrix-live-send": the ONE Matrix E2EE session, shared.
#
# Problem: `hermes send` outside the gateway opened a second OlmMachine on the
# same device and the same crypto.db. mautrix caches its olm account/sessions in
# memory and has no cross-process lock, so the two processes advance the same
# ratchets separately: some room keys never reach marc's devices and those
# messages stay "Unable to decrypt" (33 lost sessions in 48 h on 24/12/2026).
#
# This hook listens on $HERMES_HOME/matrix-send.sock (0600, hermes only). The
# client side is matrix_live_send_sitecustomize.py. One JSON object per
# connection, read until EOF, one JSON object back:
#   {"op": "send", "chat_id", "message", "media_files", "thread_id"}
#   {"op": "renegotiate", "room_id", "user_id"}   (E2EE watchdog)

import asyncio
import json
import os

MAX_REQUEST = 8 * 1024 * 1024
READ_TIMEOUT = 30
_server = None


def _log(message):
    print("matrix-live-send: " + message, flush=True)


def _live(chat_id, thread_id=None):
    from gateway.config import Platform
    from gateway.outbound import senders

    _, adapter = senders._live_adapter(Platform.MATRIX, chat_id, thread_id)
    if adapter is None or getattr(adapter, "_client", None) is None:
        # Never let the gateway itself fall back to an ephemeral connection.
        raise RuntimeError("Matrix adapter not connected, retry later")
    return senders, adapter


async def _send(request):
    chat_id = request["chat_id"]
    thread_id = request.get("thread_id")
    senders, adapter = _live(chat_id, thread_id)
    media = [(path, bool(voice)) for path, voice in request.get("media_files") or []]
    metadata = {"thread_id": thread_id} if thread_id else None
    return await senders._matrix_send_core(
        adapter, chat_id, request.get("message") or "", media, metadata)


async def _renegotiate(request):
    """Fresh olm sessions toward every device of a user, then a new group session.

    Nothing is deleted: mautrix picks the most recent olm session, and keeping
    the old ones lets it still decrypt what is in flight.
    """
    room_id, user_id = request["room_id"], request["user_id"]
    _, adapter = _live(room_id)
    crypto = adapter._client.crypto
    devices = await crypto.crypto_store.get_devices(user_id) or {}
    async with crypto._megolm_locks[room_id]:
        if devices:
            await crypto._create_outbound_sessions(
                {user_id: devices}, _force_recreate_session=True)
        await crypto.crypto_store.remove_outbound_group_session(room_id)
    return {"success": True, "devices": sorted(devices)}


_OPS = {"send": _send, "renegotiate": _renegotiate}


async def _serve(reader, writer):
    try:
        raw = bytearray()
        async with asyncio.timeout(READ_TIMEOUT):
            while chunk := await reader.read(65536):
                raw += chunk
                if len(raw) > MAX_REQUEST:
                    raise ValueError("request too large")
        request = json.loads(bytes(raw))
        answer = await _OPS[request["op"]](request)
    except Exception as exc:  # noqa: BLE001 - always answer, never hurt the gateway
        answer = {"error": "matrix-live-send: %s: %s" % (type(exc).__name__, exc)}
        _log("request failed: %s" % answer["error"])
    try:
        writer.write(json.dumps(answer, default=str).encode("utf-8"))
        await writer.drain()
    except OSError:
        pass
    finally:
        writer.close()


async def handle(event_type, context):
    global _server
    if _server is not None:
        return
    from hermes_constants import get_hermes_home

    path = os.path.join(str(get_hermes_home()), "matrix-send.sock")
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass
    _server = await asyncio.start_unix_server(_serve, path=path)
    os.chmod(path, 0o600)
    _log("listening on %s" % path)
