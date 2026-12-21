"""Hermes-local backport of upstream ``gateway/session_prompt_history.py`` (commit 9a9752fd).

Why it exists: the Hermes Mobile app and Desktop send ``prompt.history.list`` /
``prompt.history.add`` from that upstream commit (2026-12-13 on), while the
hermes-agent pin on this host predates it by ~13k commits. The session authority
answered ``-32601 unknown method: prompt.history.add — not available on this Hermes
backend`` and the app surfaced that refusal as a chat error over the turn. This module
serves the same two verbs from the same ``<profile home>/.hermes_history`` file the
classic CLI and the TUI complete from.

Delete it (and its registration in ``prompt-history-sitecustomize.py``) once the
flake's hermes-agent input is bumped past 9a9752fd: upstream then ships the module
and the ``canonical_method`` declarations itself. It is importable as a top-level
module from the sitecustomize directory (``hermesConstantsManagedHome``), not as a
member of the ``gateway`` package, which stays untouched in the store.

The classic CLI and the TUI keep every prompt the owner typed in ``<profile home>/.hermes_history``
(prompt_toolkit's ``FileHistory`` format) and ghost-complete new input from it. Desktop reads and
appends the same file through the owner, so a prompt typed on any surface completes on every other.
Only the machine owner reads it: it spans every chat, so a peer or bot principal never does.
"""
from __future__ import annotations

import asyncio
from pathlib import Path

from persistence.core.errors import AuthorityRefusal

# Newest unique entries returned; a ghost suggestion of a huge paste helps no one.
_MAX_ENTRIES = 1000
_MAX_ENTRY_CHARS = 2000


def _history_file(connection, params) -> Path:
    authority, actor = connection.authority, connection.actor
    from gateway.owner_identity import host_owner_subject, same_owner
    if ('session:submit' not in actor.capabilities or actor.profile_id != authority.profile_id
            or not same_owner(host_owner_subject(), actor.subject)):
        raise AuthorityRefusal('permission_denied')
    from gateway.session_tui_ops import _profile_home
    home = _profile_home(authority)
    if params.get('profile'):
        from hermes_cli.profiles import profile_matches_home
        if not profile_matches_home(params['profile'], home):
            raise AuthorityRefusal('profile_mismatch')
    return home / '.hermes_history'


def _read(path: Path) -> list[str]:
    from prompt_toolkit.history import FileHistory
    seen, entries = set(), []
    for text in FileHistory(str(path)).load_history_strings():  # newest first
        text = text.strip()
        if not text or len(text) > _MAX_ENTRY_CHARS or text in seen:
            continue
        seen.add(text)
        entries.append(text)
        if len(entries) >= _MAX_ENTRIES:
            break
    return entries


def _append(path: Path, text: str) -> None:
    from prompt_toolkit.history import FileHistory
    history = FileHistory(str(path))
    # The CLI never stores the same prompt twice in a row; neither does Desktop.
    if next(iter(history.load_history_strings()), None) != text:
        history.store_string(text)


def home_for(params: dict) -> Path:
    """The profile home this request names, for the legacy ``tui_gateway`` route.

    That route has no authority to ask (``hermes serve --isolated`` attaches none), and a
    backend process serves exactly one profile: its own ``HERMES_HOME``. A request naming a
    different profile is refused, as the authority route does.
    """
    from hermes_constants import get_hermes_home
    home = get_hermes_home()
    name = params.get('profile')
    if name:
        from hermes_cli.profiles import profile_matches_home
        if not profile_matches_home(name, home):
            raise AuthorityRefusal('profile_mismatch')
    return home


def read_entries(home: Path) -> list[str]:
    return _read(home / '.hermes_history')


def append_entry(home: Path, text: str) -> None:
    _append(home / '.hermes_history', text)


async def list_history(connection, ref, params):
    if set(params) - {'profile'}:
        raise AuthorityRefusal('invalid_params')
    path = _history_file(connection, params)
    return {'entries': await asyncio.to_thread(_read, path)}


async def add_history(connection, ref, params):
    text = params.get('text')
    if set(params) - {'profile', 'text'} or not isinstance(text, str):
        raise AuthorityRefusal('invalid_params')
    path = _history_file(connection, params)
    if text.strip():
        await asyncio.to_thread(_append, path, text.strip())
    return {'ok': True}


def _declare_contracts() -> None:
    """Declare the two verbs in ``CANONICAL_METHODS`` when the pinned registry lacks them.

    ``AuthorityConnection.dispatch`` validates the params against the declared model and
    runs ``check_params_accepted`` / ``check_result`` on it: an undeclared name would
    raise there instead of answering. Idempotent, so an upstream bump that declares them
    itself keeps working.
    """
    from tui_gateway.contracts.base import Result
    from tui_gateway.contracts.common import ProfileParams
    from tui_gateway.contracts.registry import CANONICAL_METHODS, canonical_method
    if 'prompt.history.add' in CANONICAL_METHODS:
        return

    class PromptHistoryListResult(Result):
        """Newest first, unique, at most 1000: the owner's typed prompts from every surface."""

        entries: list[str]

    class PromptHistoryAddParams(ProfileParams):
        text: str

    class PromptHistoryAddResult(Result):
        ok: bool

    canonical_method('prompt.history.list', params=ProfileParams, result=PromptHistoryListResult,
                     doc="The machine owner's prompt history (`<profile home>/.hermes_history`, the file the "
                         "classic CLI and the TUI complete from), for Desktop's composer suggestions.")
    canonical_method('prompt.history.add', params=PromptHistoryAddParams, result=PromptHistoryAddResult,
                     doc="Append one prompt the owner sent from Desktop to the profile's prompt history "
                         "(skipped when it repeats the newest entry).")


def handlers(connection):
    from functools import partial
    _declare_contracts()
    return {'prompt.history.list': partial(list_history, connection),
            'prompt.history.add': partial(add_history, connection)}
