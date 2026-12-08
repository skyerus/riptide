"""Bind each Hermes chat to its native Antigravity conversation."""

from hashlib import sha256
import json
import re


SESSION_CONFIG_ID = "antigravity_session"
ACP_GEMINI_DIR = ".riptide-antigravity"
SESSION_META_PREFIX = "riptide.antigravity_session.v1:"
_CONVERSATION_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
_SCREENSHOT_MARKER = re.compile(r"^\[screenshot(?:\s+detail=[A-Za-z0-9_-]+)?\]$")


def valid_conversation_id(value):
    return isinstance(value, str) and bool(_CONVERSATION_ID.fullmatch(value))


def _strip_image_markers(text):
    if not text:
        return ""
    lines = [line for line in text.splitlines() if not _SCREENSHOT_MARKER.fullmatch(line.strip())]
    return "\n".join(lines).strip()


def text_content(content):
    if isinstance(content, str):
        return _strip_image_markers(content)
    if not isinstance(content, list):
        return ""
    joined = "\n".join(
        part["text"]
        for part in content
        if isinstance(part, dict)
        and part.get("type") in ("text", "input_text", "output_text")
        and isinstance(part.get("text"), str)
    )
    return _strip_image_markers(joined)


def _coalesce_turns(turns):
    """Merge adjacent same-role text entries so binding digests match Hermes's conversation coalescing."""
    coalesced = []
    for role, text in turns:
        if coalesced and coalesced[-1][0] == role:
            coalesced[-1] = (role, coalesced[-1][1] + "\n" + text)
        else:
            coalesced.append((role, text))
    return coalesced


def _raw_visible_turns(messages):
    """Extract canonical user/assistant text entries in chronological order prior to coalescing."""
    items = [message for message in (messages or ()) if isinstance(message, dict)]
    if any(isinstance(message.get("row_id"), int) for message in items):
        items = [message for _, message in sorted(
            enumerate(items), key=lambda pair: (pair[1].get("row_id") or 0, pair[0]),
        )]
    turns = []
    for message in items:
        role = message.get("role")
        if role not in ("user", "assistant"):
            continue
        if message.get("display_kind") or message.get("_compressed_summary") or message.get("archived"):
            continue
        text = text_content(message.get("content"))
        if text:
            turns.append((role, text))
    return turns


def visible_turns(messages):
    """Extract canonical user/assistant text turns in chronological order."""
    return _coalesce_turns(_raw_visible_turns(messages))


def fingerprint(turns):
    payload = json.dumps(turns, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    return len(turns), sha256(payload).hexdigest()


def prior_turns_before_user(messages, user_message):
    turns = _raw_visible_turns(messages)
    incoming = text_content(user_message)
    if incoming and turns and turns[-1] == ("user", incoming):
        turns = turns[:-1]
    return _coalesce_turns(turns)


def turns_after_reply(prior_turns, user_message, reply_text):
    turns = list(prior_turns)
    incoming = text_content(user_message)
    if incoming:
        turns.append(("user", incoming))
    final_reply = _strip_image_markers(reply_text) if isinstance(reply_text, str) else ""
    if final_reply:
        turns.append(("assistant", final_reply))
    return _coalesce_turns(turns)


def turns_after_rows(prior_turns, user_message, rows):
    turns = list(prior_turns)
    incoming = text_content(user_message)
    if incoming:
        turns.append(("user", incoming))
    turns.extend(_raw_visible_turns(rows))
    return _coalesce_turns(turns)


def _meta_key(session_id):
    return f"{SESSION_META_PREFIX}{session_id}"


def read_binding(store, session_id):
    if store is None or not isinstance(session_id, str) or not session_id:
        return None
    raw = store.state_meta.get(_meta_key(session_id))
    if not isinstance(raw, str) or not raw:
        return None
    try:
        data = json.loads(raw)
    except ValueError:
        return None
    if not isinstance(data, dict):
        return None
    conversation_id = data.get("conversation_id")
    workspace = data.get("workspace")
    synced_count = data.get("synced_count")
    synced_digest = data.get("synced_digest")
    if (not valid_conversation_id(conversation_id)
            or not isinstance(workspace, str) or not workspace
            or type(synced_count) is not int or synced_count < 0
            or not isinstance(synced_digest, str) or not re.fullmatch(r"[0-9a-f]{64}", synced_digest)):
        return None
    return {
        "conversation_id": conversation_id,
        "workspace": workspace,
        "synced_count": synced_count,
        "synced_digest": synced_digest,
    }


def write_binding(store, session_id, conversation_id, workspace, turns):
    if store is None or not isinstance(session_id, str) or not session_id:
        return False
    if not valid_conversation_id(conversation_id) or not isinstance(workspace, str) or not workspace:
        return False
    count, digest = fingerprint(turns)
    payload = {
        "conversation_id": conversation_id,
        "workspace": workspace,
        "synced_count": count,
        "synced_digest": digest,
    }
    store.state_meta.set(_meta_key(session_id), json.dumps(payload, sort_keys=True))
    return True


def clear_binding(store, session_id):
    if store is None or not isinstance(session_id, str) or not session_id:
        return
    store.state_meta.set(_meta_key(session_id), "")


def resumable_conversation(binding, workspace, prior_turns):
    if binding is None or not workspace or binding["workspace"] != workspace:
        return None
    count, digest = fingerprint(prior_turns)
    if count != binding["synced_count"] or digest != binding["synced_digest"]:
        return None
    return binding["conversation_id"]


def config_response(store, session_id):
    binding = read_binding(store, session_id)
    if binding is None:
        return {"key": SESSION_CONFIG_ID, "value": "", "options": {}}
    return {
        "key": SESSION_CONFIG_ID,
        "value": binding["conversation_id"],
        "options": {
            "workspace": binding["workspace"],
            "synced_count": str(binding["synced_count"]),
            "synced_digest": binding["synced_digest"],
            "gemini_dir": ACP_GEMINI_DIR,
        },
    }
