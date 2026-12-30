"""Run ids and bounded daemon session ids shared by every runner.

One id per (case, trial) is what correlates a driven turn with its Opik trace, so
two different pieces of work must never produce the same id and a retry must never
land in the conversation it exists to independently confirm.

A run id names one run of any runner: the UTC second it started, then 8 lowercase hex
digits drawn at random, so two runs started in the same second never share one
(`20261211T160000Z13af21c9`). It has no `-`: a session id joins its parts with `-`,
and a run's sessions are found by its id standing whole among those parts. Runs from
before the suffix carry the timestamp alone; both shapes are read.
"""

from __future__ import annotations

import hashlib
import re
import secrets
from datetime import datetime, timedelta, timezone

_SESS_RE = re.compile(r"[^A-Za-z0-9_-]")
SESS_LIMIT = 90
_RUN_ID = re.compile(r"(\d{8}T\d{6}Z)([0-9a-f]{8})?")
_RUN_ID_SUFFIX = re.compile(r"[0-9a-f]{8}")


def new_run_id(now: datetime, suffix: str) -> str:
    """The id of a run started at `now` (aware, UTC), with the random `suffix` the
    caller draws (`secrets.token_hex(4)`)."""
    if not isinstance(now, datetime) or now.utcoffset() != timedelta(0):
        raise ValueError(f"new_run_id: expected an aware UTC datetime, got {now!r}")
    if not isinstance(suffix, str) or not _RUN_ID_SUFFIX.fullmatch(suffix):
        raise ValueError(f"new_run_id: suffix must be 8 lowercase hex digits, got {suffix!r}")
    return now.strftime("%Y%m%dT%H%M%SZ") + suffix


def is_run_id(value) -> bool:
    """A run id of either shape: timestamp and suffix, or the timestamp alone."""
    return isinstance(value, str) and _RUN_ID.fullmatch(value) is not None


def is_new_run_id(value) -> bool:
    """A run id of the shape every new run is given: timestamp and suffix."""
    found = _RUN_ID.fullmatch(value) if isinstance(value, str) else None
    return found is not None and found[2] is not None


def run_started(run_id: str) -> datetime:
    """The UTC second a run started, read from its id."""
    found = _RUN_ID.fullmatch(run_id) if isinstance(run_id, str) else None
    if not found:
        raise ValueError(f"not a run id: {run_id!r}")
    return datetime.strptime(found[1], "%Y%m%dT%H%M%SZ").replace(tzinfo=timezone.utc)


def sess(*parts: str, limit: int = SESS_LIMIT) -> str:
    """Join `parts` into a session id no longer than `limit`, keeping the tail.

    A plain `[:limit]` silently cut the trial suffix off every id over the cap (83
    of 449 shipped cases), so trials of one case shared a daemon conversation: a
    fail-retry re-entered the context of the attempt it exists to independently
    confirm, and its turns became indistinguishable from that attempt's in Opik
    correlation. `find_turn_trace` requires a UNIQUE candidate, so an
    identically-worded retry turn resolved to None and the case went INCOMPLETE
    with the real verdict masked. Two long case ids sharing a prefix collided the
    same way.

    Overflow therefore compresses the MIDDLE, never the tail: the readable head
    and the trailing parts survive, and a digest of the full id keeps every
    distinct input distinct. A tail that cannot fit at all raises rather than
    yielding an id that no longer identifies its trial.
    """
    if not parts:
        raise ValueError("sess() needs at least one part")
    if not isinstance(limit, int) or isinstance(limit, bool) or limit < 1:
        raise ValueError(f"sess() limit must be a positive int, got {limit!r}")
    full = _SESS_RE.sub("-", "-".join(parts))
    if len(full) <= limit:
        return full
    tail = _SESS_RE.sub("-", str(parts[-1]))
    suffix = f"-{hashlib.sha256(full.encode()).hexdigest()[:8]}-{tail}"
    head = limit - len(suffix)
    if head < 1:
        raise ValueError(f"session id tail {tail!r} does not fit in {limit} chars")
    return full[:head] + suffix


def eval_marker(run_id: str) -> str:
    """One message's eval marker, `e2e-mark-<run id>-<6 hex>`: what a message the runner
    sends where no session can carry the correlation (the operator's Telegram chat, the
    companion socket, the app's chat) appends as `(eval:<marker>)` for its trace to be
    found by. The model reads it, so it names the run and nothing of the suite or the
    case; a fresh one per message keeps two messages of one run apart."""
    if not isinstance(run_id, str) or not run_id or _SESS_RE.search(run_id):
        raise ValueError(f"eval_marker() needs a run id of [A-Za-z0-9_-], got {run_id!r}")
    return f"e2e-mark-{run_id}-{secrets.token_hex(3)}"
