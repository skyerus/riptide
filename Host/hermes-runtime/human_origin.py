"""Authenticated interactive human-origin handoff for Riptide/Hermes -> Codex/Signet.

Preserves fail-closed separation between authenticated human Riptide ingress (SSH forced
command or Ed25519-verified WSS mux with ``--sender``) and all non-human routes (peer
agent bridge, cron, A2A, hosted rooms, automations, synthetic/spoofed display text).

Design invariants:
- Display text prefixes (e.g. ``[Riptide sender: Skye]``) are NEVER treated as authority.
- Ingress grants are minted solely over the mode-0600, peer-UID-verified gateway control
  socket (``riptide-human-origin``), bound to ``(profile_id, principal, action, session_id,
  content_sha256)``, short-lived, and atomically single-use.
- Bad or mismatched consume attempts never consume a valid grant.
- ``ThreadSourceAdapter`` attaches ``threadSource: "user"`` ONLY on brand-new interactive
  human Codex thread creation (``mode == "new_interactive"``) for untainted sessions
  created by an authenticated human; never on resume, steer, fork, cron, agent, goal, or
  redirect, and never retroactively on pre-existing or unverified sessions.
- Non-human turns never reuse a ``"user"``-origin Codex thread and never inject steers into
  a live ``"user"``-origin Codex turn.
"""

from __future__ import annotations

from collections import OrderedDict
from collections.abc import Mapping, Sequence
import contextlib
import contextvars
from dataclasses import dataclass
import hashlib
import hmac
import json
import logging
from pathlib import Path
import secrets
import threading
import time
from typing import Any, Callable, Protocol

logger = logging.getLogger(__name__)

HUMAN_ORIGIN_GRANT_KEY = "riptide.app/humanOriginGrant"
HUMAN_ORIGIN_CONTROL_VERB = "riptide-human-origin"
CODEX_HUMAN_THREAD_SOURCE = "user"
DEFAULT_OWNER_PRINCIPAL = "owner"
SESSION_META_KEY_PREFIX = "riptide.human_origin_session.v1:"

_DEFAULT_INGRESS_TTL_SECONDS = 60.0
_MAX_INGRESS_TTL_SECONDS = 120.0
_DEFAULT_THREAD_GRANT_TTL_SECONDS = 120.0
_MAX_INGRESS_GRANTS = 512
_MAX_ADMISSION_BINDINGS = 1024
_MAX_THREAD_GRANTS = 512
_FORBIDDEN_PRINCIPAL_CHARS = frozenset('[]"`\\$')
_ALLOWED_ACTIONS = frozenset({"create", "prompt", "steer"})
_NON_HUMAN_POLICY_SOURCES = frozenset({
    "cron",
    "automation",
    "local_automation",
    "peer",
    "a2a",
    "agent",
    "hosted_room",
    "system",
    "internal",
})


class ProvenanceError(ValueError):
    """Raised when interactive human-origin provenance fails fail-closed validation."""


@dataclass(frozen=True, slots=True)
class VerifiedOrigin:
    principal: str
    session: str
    admission: str
    generation: int
    origin: str
    is_new_interactive_human: bool


class HostVerifier(Protocol):
    def consume(self, grant: str) -> VerifiedOrigin | None: ...


class ThreadSourceAdapter:
    """Strict, fail-closed adapter that attaches ``threadSource`` only for verified new interactive threads."""

    _ALLOWED = frozenset({"mode", "principal", "session", "admission", "generation"})

    def __init__(self, verifier: HostVerifier) -> None:
        self._verifier = verifier

    def attach_thread_source(self, req: Mapping[str, object], grant: str) -> dict[str, object]:
        if "threadSource" in req:
            raise ProvenanceError("conflicting prefilled threadSource")
        if set(req) - self._ALLOWED:
            raise ProvenanceError("unauthorized request fields")
        if req.get("mode") != "new_interactive":
            raise ProvenanceError("only new_interactive creation may attach threadSource")
        p, s, a, g = req.get("principal"), req.get("session"), req.get("admission"), req.get("generation")
        if (
            not all(isinstance(v, str) and v for v in (p, s, a, grant))
            or isinstance(g, bool)
            or not isinstance(g, int)
        ):
            raise ProvenanceError("invalid binding parameters")
        consume_matching = getattr(self._verifier, "consume_matching", None)
        if callable(consume_matching):
            att = consume_matching(
                grant,
                principal=p,
                session=s,
                admission=a,
                generation=g,
            )
            if (
                not isinstance(att, VerifiedOrigin)
                or att.is_new_interactive_human is not True
                or not isinstance(att.origin, str)
                or not att.origin
            ):
                raise ProvenanceError("missing, non-interactive, or mismatched verified origin")
            return {"threadSource": att.origin}
        att = self._verifier.consume(grant)
        if (
            not isinstance(att, VerifiedOrigin)
            or att.is_new_interactive_human is not True
            or not isinstance(att.origin, str)
            or not att.origin
        ):
            raise ProvenanceError("missing or non-interactive verified origin")
        if isinstance(att.generation, bool) or (att.principal, att.session, att.admission, att.generation) != (
            p,
            s,
            a,
            g,
        ):
            raise ProvenanceError("binding or stale generation mismatch")
        return {"threadSource": att.origin}


def validate_principal(value: Any) -> str:
    if not isinstance(value, str):
        raise ValueError("principal must be a non-empty string")
    cleaned = value.strip()
    if not (1 <= len(cleaned) <= 64):
        raise ValueError("principal must be 1 to 64 characters")
    if any(ord(ch) < 0x20 or ord(ch) == 0x7F or ch in _FORBIDDEN_PRINCIPAL_CHARS for ch in cleaned):
        raise ValueError("principal contains unsupported characters")
    return cleaned


def resolve_ingress_principal(sender: str | None) -> str:
    """Resolve the verified human-origin principal for authenticated SSH/WSS ingress.

    Multi-human restricted pairings carry their explicit ``--sender`` principal; single-owner
    pairings without ``--sender`` carry the unambiguous ``DEFAULT_OWNER_PRINCIPAL``.
    """
    if sender is None:
        return DEFAULT_OWNER_PRINCIPAL
    return validate_principal(sender)


def content_digest(text: str, image_digests: Sequence[str] = ()) -> str:
    """Canonical SHA-256 digest binding text and ordered image byte digests."""
    h = hashlib.sha256()
    h.update(b"riptide-human-content-v1\x00")
    encoded = (text or "").encode("utf-8")
    h.update(len(encoded).to_bytes(8, "big") + encoded)
    h.update(len(image_digests).to_bytes(4, "big"))
    for img_hex in image_digests:
        b = str(img_hex).encode("ascii")
        h.update(len(b).to_bytes(4, "big") + b)
    return h.hexdigest()


def attachments_content_digest(text: str, attachments: Sequence[Mapping[str, Any]] | None = None) -> str:
    """Compute canonical content digest from gateway ``text`` and staged attachment files."""
    img_digests: list[str] = []
    for item in attachments or ():
        if not isinstance(item, Mapping):
            continue
        raw_path = item.get("path")
        if not isinstance(raw_path, str) or not raw_path:
            continue
        try:
            data = Path(raw_path).read_bytes()
        except OSError:
            return ""
        img_digests.append(hashlib.sha256(data).hexdigest())
    return content_digest(text or "", img_digests)


def extract_grant_from_meta(meta: Any) -> str | None:
    if not isinstance(meta, Mapping):
        return None
    raw = meta.get(HUMAN_ORIGIN_GRANT_KEY)
    if not isinstance(raw, str):
        return None
    token = raw.strip()
    if not (32 <= len(token) <= 128) or any(ch not in "0123456789abcdef" for ch in token):
        return None
    return token


@dataclass(frozen=True, slots=True)
class _IngressGrant:
    profile_id: str
    principal: str
    action: str
    session_id: str | None
    content_sha256: str
    expires_at: float


@dataclass(frozen=True, slots=True)
class _ThreadGrant:
    origin: VerifiedOrigin
    expires_at: float


class HumanOriginStore:
    """Thread-safe host-owned store for single-use ingress grants, admission bindings, and thread grants."""

    def __init__(self, *, clock: Callable[[], float] = time.monotonic) -> None:
        self._clock = clock
        self._lock = threading.Lock()
        self._ingress_grants: OrderedDict[str, _IngressGrant] = OrderedDict()
        self._admission_principals: OrderedDict[tuple[str, str], tuple[str, float]] = OrderedDict()
        self._thread_grants: OrderedDict[str, _ThreadGrant] = OrderedDict()
        self._tainted_sessions: set[str] = set()

    def _prune_locked(self, now: float) -> None:
        for grant, entry in list(self._ingress_grants.items()):
            if entry.expires_at <= now:
                self._ingress_grants.pop(grant, None)
        for grant, entry in list(self._thread_grants.items()):
            if entry.expires_at <= now:
                self._thread_grants.pop(grant, None)
        for key, (_, expires_at) in list(self._admission_principals.items()):
            if expires_at <= now:
                self._admission_principals.pop(key, None)

    def mint_ingress_grant(
        self,
        *,
        profile_id: str,
        principal: str,
        action: str,
        session_id: str | None = None,
        content_sha256: str = "",
        ttl_seconds: float = _DEFAULT_INGRESS_TTL_SECONDS,
    ) -> str:
        if not isinstance(profile_id, str) or not profile_id.strip():
            raise ValueError("profile_id is required")
        clean_profile = str(Path(profile_id.strip()).resolve(strict=False))
        clean_principal = validate_principal(principal)
        if action not in _ALLOWED_ACTIONS:
            raise ValueError(f"unsupported action: {action!r}")
        if action == "create":
            clean_sid = None
            clean_digest = ""
        else:
            if not isinstance(session_id, str) or not (1 <= len(session_id.strip()) <= 256):
                raise ValueError("session_id is required for prompt/steer grants")
            clean_sid = session_id.strip()
            if (
                not isinstance(content_sha256, str)
                or len(content_sha256) != 64
                or any(ch not in "0123456789abcdef" for ch in content_sha256)
            ):
                raise ValueError("content_sha256 must be a 64-character lowercase hex digest")
            clean_digest = content_sha256
        if isinstance(ttl_seconds, bool) or not isinstance(ttl_seconds, (int, float)):
            raise ValueError("ttl_seconds must be numeric")
        bounded_ttl = max(1.0, min(float(ttl_seconds), _MAX_INGRESS_TTL_SECONDS))
        now = self._clock()
        token = secrets.token_hex(32)
        with self._lock:
            self._prune_locked(now)
            while len(self._ingress_grants) >= _MAX_INGRESS_GRANTS:
                self._ingress_grants.popitem(last=False)
            self._ingress_grants[token] = _IngressGrant(
                profile_id=clean_profile,
                principal=clean_principal,
                action=action,
                session_id=clean_sid,
                content_sha256=clean_digest,
                expires_at=now + bounded_ttl,
            )
        return token

    def consume_ingress_grant(
        self,
        grant: str | None,
        *,
        profile_id: str,
        action: str,
        session_id: str | None = None,
        accepted_session_ids: Sequence[str] = (),
        content_sha256: str = "",
    ) -> str | None:
        if not isinstance(grant, str) or not grant or not isinstance(profile_id, str) or not profile_id.strip():
            return None
        clean_profile = str(Path(profile_id.strip()).resolve(strict=False))
        allowed_sids = {s for s in accepted_session_ids if isinstance(s, str) and s}
        if isinstance(session_id, str) and session_id:
            allowed_sids.add(session_id)
        now = self._clock()
        with self._lock:
            self._prune_locked(now)
            entry = self._ingress_grants.get(grant)
            if entry is None:
                return None
            if entry.expires_at <= now:
                self._ingress_grants.pop(grant, None)
                return None
            # Validate all bindings BEFORE consuming so a mismatched probe cannot burn a valid grant.
            if entry.profile_id != clean_profile or entry.action != action:
                return None
            if action != "create":
                if not entry.session_id or entry.session_id not in allowed_sids:
                    return None
                if not content_sha256 or not hmac.compare_digest(entry.content_sha256, content_sha256):
                    return None
            self._ingress_grants.pop(grant, None)
            return entry.principal

    def bind_admission(
        self,
        session_id: str,
        admission_id: str,
        principal: str,
        *,
        ttl_seconds: float = 3600.0,
    ) -> None:
        if not session_id or not admission_id or not principal:
            return
        now = self._clock()
        key = (session_id, admission_id)
        with self._lock:
            self._prune_locked(now)
            while len(self._admission_principals) >= _MAX_ADMISSION_BINDINGS:
                self._admission_principals.popitem(last=False)
            self._admission_principals[key] = (principal, now + max(60.0, float(ttl_seconds)))

    def take_admission_principal(self, session_id: str, admission_id: str) -> str | None:
        if not session_id or not admission_id:
            return None
        now = self._clock()
        key = (session_id, admission_id)
        with self._lock:
            self._prune_locked(now)
            entry = self._admission_principals.pop(key, None)
            if entry is None:
                return None
            principal, expires_at = entry
            return principal if expires_at > now else None

    def issue_turn_thread_grant(
        self,
        *,
        principal: str,
        session_id: str,
        admission_id: str,
        generation: int,
        is_new_interactive_human: bool,
        ttl_seconds: float = _DEFAULT_THREAD_GRANT_TTL_SECONDS,
    ) -> str:
        origin = VerifiedOrigin(
            principal=principal,
            session=session_id,
            admission=admission_id,
            generation=generation,
            origin=CODEX_HUMAN_THREAD_SOURCE,
            is_new_interactive_human=bool(is_new_interactive_human),
        )
        now = self._clock()
        token = secrets.token_hex(32)
        with self._lock:
            self._prune_locked(now)
            while len(self._thread_grants) >= _MAX_THREAD_GRANTS:
                self._thread_grants.popitem(last=False)
            self._thread_grants[token] = _ThreadGrant(origin=origin, expires_at=now + max(1.0, float(ttl_seconds)))
        return token

    def consume(self, grant: str) -> VerifiedOrigin | None:
        """HostVerifier implementation: single-use consumption of a turn-bound VerifiedOrigin."""
        if not isinstance(grant, str) or not grant:
            return None
        now = self._clock()
        with self._lock:
            self._prune_locked(now)
            entry = self._thread_grants.pop(grant, None)
            if entry is None or entry.expires_at <= now:
                return None
            return entry.origin

    def consume_matching(
        self,
        grant: str,
        *,
        principal: str,
        session: str,
        admission: str,
        generation: int,
    ) -> VerifiedOrigin | None:
        """Validate bindings BEFORE consuming so mismatched probes cannot burn a valid grant."""
        if not isinstance(grant, str) or not grant:
            return None
        now = self._clock()
        with self._lock:
            self._prune_locked(now)
            entry = self._thread_grants.get(grant)
            if entry is None:
                return None
            if entry.expires_at <= now:
                self._thread_grants.pop(grant, None)
                return None
            att = entry.origin
            if (
                att.is_new_interactive_human is not True
                or isinstance(att.generation, bool)
                or (att.principal, att.session, att.admission, att.generation)
                != (principal, session, admission, generation)
            ):
                return None
            self._thread_grants.pop(grant, None)
            return att

    def revoke_thread_grant(self, grant: str | None) -> None:
        if not isinstance(grant, str) or not grant:
            return
        with self._lock:
            self._thread_grants.pop(grant, None)

    def mark_tainted(self, persistence_store: Any, session_id: str) -> None:
        if not session_id:
            return
        with self._lock:
            self._tainted_sessions.add(session_id)
        self.taint_session_non_human(persistence_store, session_id)

    def is_session_tainted(self, persistence_store: Any, session_id: str) -> bool:
        if not session_id:
            return True
        with self._lock:
            if session_id in self._tainted_sessions:
                return True
        state = self.session_human_origin_state(persistence_store, session_id)
        return bool(state and state.get("tainted") is True)

    @staticmethod
    def _meta_key(session_id: str) -> str:
        return f"{SESSION_META_KEY_PREFIX}{session_id}"

    @classmethod
    def mark_session_human_created(cls, persistence_store: Any, session_id: str, principal: str) -> None:
        if persistence_store is None or not session_id or not principal:
            return
        state_meta = getattr(persistence_store, "state_meta", None)
        if state_meta is None:
            return
        payload = json.dumps(
            {"principal": principal, "created_human": True, "tainted": False},
            sort_keys=True,
            separators=(",", ":"),
        )
        try:
            state_meta.set(cls._meta_key(session_id), payload)
        except Exception:
            logger.debug("Failed to persist human origin session mark for %s", session_id, exc_info=True)

    @classmethod
    def session_human_origin_state(cls, persistence_store: Any, session_id: str) -> dict[str, Any] | None:
        if persistence_store is None or not session_id:
            return None
        state_meta = getattr(persistence_store, "state_meta", None)
        if state_meta is None:
            return None
        try:
            raw = state_meta.get(cls._meta_key(session_id))
            if not raw or not isinstance(raw, str):
                return None
            data = json.loads(raw)
            return data if isinstance(data, dict) else None
        except Exception:
            return None

    @classmethod
    def taint_session_non_human(cls, persistence_store: Any, session_id: str) -> None:
        if not session_id:
            return
        state = cls.session_human_origin_state(persistence_store, session_id)
        if state and state.get("tainted") is True:
            return
        state_meta = getattr(persistence_store, "state_meta", None)
        if state_meta is None:
            return
        base = dict(state) if isinstance(state, dict) else {"created_human": False}
        updated = json.dumps({**base, "tainted": True}, sort_keys=True, separators=(",", ":"))
        try:
            state_meta.set(cls._meta_key(session_id), updated)
        except Exception:
            logger.debug("Failed to taint human origin session mark for %s", session_id, exc_info=True)


@dataclass(frozen=True, slots=True)
class TurnOriginContext:
    """Turn-scoped authenticated human origin context bound during execution."""

    principal: str
    session: str
    admission: str
    generation: int
    is_new_interactive_human: bool
    thread_grant: str | None
    verifier: HostVerifier
    tainted: bool = False

    def attach_new_thread_source(self) -> str | None:
        """Consume the single-use grant via ThreadSourceAdapter for brand-new interactive thread creation."""
        if not self.is_new_interactive_human or not self.thread_grant:
            return None
        attached = ThreadSourceAdapter(self.verifier).attach_thread_source(
            {
                "mode": "new_interactive",
                "principal": self.principal,
                "session": self.session,
                "admission": self.admission,
                "generation": self.generation,
            },
            self.thread_grant,
        )
        value = attached.get("threadSource")
        return value if isinstance(value, str) and value else None


CURRENT_TURN_ORIGIN: contextvars.ContextVar[TurnOriginContext | None] = contextvars.ContextVar(
    "riptide_verified_turn_origin",
    default=None,
)
CURRENT_ACP_STRICT_ORIGIN: contextvars.ContextVar[bool] = contextvars.ContextVar(
    "riptide_acp_strict_origin",
    default=False,
)


def get_human_origin_store(owner: Any) -> HumanOriginStore:
    """Return the shared HumanOriginStore anchored on the gateway runner (or authority fallback)."""
    runner = getattr(owner, "runner", None)
    for host in (runner, owner):
        if host is None:
            continue
        store = getattr(host, "_riptide_human_origin_store", None)
        if store is not None:
            return store
    store = HumanOriginStore()
    for host in (runner, owner):
        if host is None:
            continue
        try:
            host._riptide_human_origin_store = store
            return store
        except AttributeError:
            continue
    return store


def register_human_origin_control_verb(runner: Any, server: Any) -> None:
    """Register the private, SO_PEERCRED-gated control-socket verb for minting ingress grants."""
    if server is None or not hasattr(server, "private_handlers"):
        return
    origin_store = get_human_origin_store(runner)

    def _mint(params: dict[str, Any], peer_subject: str) -> dict[str, Any]:
        if not peer_subject or not isinstance(params, dict):
            raise PermissionError("authenticated local peer required")
        allowed = {"profile_id", "principal", "action", "session_id", "content_sha256", "ttl_seconds"}
        if set(params) - allowed:
            raise ValueError("unexpected parameters for riptide-human-origin")
        grant = origin_store.mint_ingress_grant(
            profile_id=params.get("profile_id"),
            principal=params.get("principal"),
            action=params.get("action"),
            session_id=params.get("session_id"),
            content_sha256=params.get("content_sha256") or "",
            ttl_seconds=params.get("ttl_seconds", _DEFAULT_INGRESS_TTL_SECONDS),
        )
        return {"grant": grant}

    server.private_handlers[HUMAN_ORIGIN_CONTROL_VERB] = _mint


def accepted_session_lineage(authority: Any, session_id: str) -> tuple[str, ...]:
    """Return all session IDs in ``session_id``'s compression lineage owned by ``authority``."""
    ids: list[str] = [session_id]
    try:
        from gateway.session_persistence import authority_persistence

        lineage = authority_persistence(authority).lineage.lineage(session_id)
        for item in lineage or ():
            if isinstance(item, str) and item and item not in ids:
                ids.append(item)
    except Exception:
        pass
    return tuple(ids)


def _active_admission_id(authority: Any, session_id: str, generation: int) -> str | None:
    live = getattr(authority, "sessions", {}).get(session_id)
    if live is not None:
        stream = getattr(live, "event_stream", None)
        execution = getattr(stream, "execution", None) if stream is not None else None
        if isinstance(execution, dict) and execution.get("execution_generation") == generation:
            aid = execution.get("admission_id")
            if isinstance(aid, str) and aid:
                return aid
    try:
        from hermes_scope import current_scope

        scope = current_scope()
        turn_id = getattr(scope, "turn_id", None)
        if isinstance(turn_id, str) and turn_id:
            return turn_id
    except Exception:
        pass
    return None


def _is_non_human_admission(authority: Any, admission_id: str | None) -> bool:
    if not admission_id:
        return True
    try:
        from gateway.session_persistence import authority_persistence

        row = authority_persistence(authority).admissions.get(admission_id=admission_id)
    except Exception:
        # Fail closed when admission persistence cannot be read.
        return True
    if row is None:
        return True
    payload = getattr(row, "payload", None)
    if isinstance(payload, dict):
        if "local_automation_v1" in payload:
            return True
        if payload.get("automation") is True:
            return True
    return False


@contextlib.contextmanager
def verified_turn_origin_scope(approval_owner: Any, policy: Any):
    """Bind turn-scoped verified human-origin provenance for ACP turns (fail-closed)."""
    from .profile_mcp import (
        _ACTIVE_HYDRATED_SIGNET_TURNS,
        CURRENT_CRON_ACTIVE,
        CURRENT_CRON_MANDATE_ID,
        close_signet_turn_context,
    )

    turn_origin: TurnOriginContext | None = None
    strict_acp = False
    origin_store: HumanOriginStore | None = None
    thread_grant: str | None = None
    hydrated_turns: list[tuple[Path, str, str | None]] = []

    in_cron = CURRENT_CRON_ACTIVE.get() or bool((CURRENT_CRON_MANDATE_ID.get() or "").strip())
    if in_cron:
        strict_acp = True
    elif approval_owner is not None:
        authority, session_id, generation = approval_owner
        policy_source = getattr(policy, "source", None) if policy is not None else None
        if policy_source == "acp":
            strict_acp = True
            origin_store = get_human_origin_store(authority)
            persistence_store = None
            with contextlib.suppress(Exception):
                from gateway.session_persistence import authority_persistence

                persistence_store = authority_persistence(authority)
            admission_id = _active_admission_id(authority, session_id, generation)
            principal = None
            if admission_id and not _is_non_human_admission(authority, admission_id):
                principal = origin_store.take_admission_principal(session_id, admission_id)
            if principal is not None and isinstance(generation, int) and not isinstance(generation, bool):
                sess_state = origin_store.session_human_origin_state(persistence_store, session_id)
                session_tainted = origin_store.is_session_tainted(persistence_store, session_id)
                is_new_human = bool(
                    sess_state
                    and sess_state.get("created_human") is True
                    and not session_tainted
                    and sess_state.get("principal") == principal
                )
                thread_grant = (
                    origin_store.issue_turn_thread_grant(
                        principal=principal,
                        session_id=session_id,
                        admission_id=admission_id,
                        generation=generation,
                        is_new_interactive_human=True,
                    )
                    if is_new_human
                    else None
                )
                turn_origin = TurnOriginContext(
                    principal=principal,
                    session=session_id,
                    admission=admission_id,
                    generation=generation,
                    is_new_interactive_human=is_new_human,
                    thread_grant=thread_grant,
                    verifier=origin_store,
                    tainted=session_tainted,
                )
            else:
                origin_store.mark_tainted(persistence_store, session_id)
        elif policy is None or (
            isinstance(policy_source, str) and policy_source.strip().lower() in _NON_HUMAN_POLICY_SOURCES
        ):
            strict_acp = True
            origin_store = get_human_origin_store(authority)
            persistence_store = None
            with contextlib.suppress(Exception):
                from gateway.session_persistence import authority_persistence

                persistence_store = authority_persistence(authority)
            origin_store.mark_tainted(persistence_store, session_id)

    origin_token = CURRENT_TURN_ORIGIN.set(turn_origin)
    strict_token = CURRENT_ACP_STRICT_ORIGIN.set(strict_acp)
    hydrated_token = _ACTIVE_HYDRATED_SIGNET_TURNS.set(hydrated_turns)
    try:
        yield turn_origin
    finally:
        pending_close = list(hydrated_turns)
        hydrated_turns.clear()
        for p_home, conv_id, t_id in pending_close:
            with contextlib.suppress(Exception):
                close_signet_turn_context(home=p_home, session_id=conv_id, turn_id=t_id)
        if origin_store is not None and thread_grant is not None:
            origin_store.revoke_thread_grant(thread_grant)
        _ACTIVE_HYDRATED_SIGNET_TURNS.reset(hydrated_token)
        CURRENT_ACP_STRICT_ORIGIN.reset(strict_token)
        CURRENT_TURN_ORIGIN.reset(origin_token)
