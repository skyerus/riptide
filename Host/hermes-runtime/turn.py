"""Project a complete Antigravity ACP turn into the current Hermes conversation."""

from base64 import b64decode
from binascii import Error as Base64Error
from types import SimpleNamespace

from .owner import CURRENT
from .transport import ACPFailure, ACPProcess, TurnOutput


def _prompt_blocks(content):
    if isinstance(content, str):
        return [{"type": "text", "text": content}]
    blocks = []
    for part in content if isinstance(content, list) else []:
        if part.get("type") == "text":
            blocks.append({"type": "text", "text": part["text"]})
            continue
        if part.get("type") == "image_url":
            url = part.get("image_url", {}).get("url", "")
            header, sep, data = url.partition(",")
            if sep and header in {"data:image/png;base64", "data:image/jpeg;base64"} and len(data) <= 1400000:
                try:
                    b64decode(data, validate=True)
                except Base64Error:
                    pass
                else:
                    blocks.append({"type": "image", "mimeType": header[5:-7], "data": data})
                    continue
        raise ACPFailure("This attachment cannot be sent to Antigravity over ACP")
    if not blocks:
        raise ACPFailure("Antigravity did not receive a supported prompt")
    return blocks


def _approve(tool):
    from agent.redact import redact_approval_display
    from tools.approval import _gateway_notify_cb
    from tools.approval_context import get_current_session_key
    from tools.approval_gateway_wait import _await_gateway_decision

    session_key = get_current_session_key()
    notify = _gateway_notify_cb(session_key)
    if notify is None:
        return None
    title = redact_approval_display(str(tool.get("title") or "Antigravity tool"))
    operation = str(tool.get("toolCallId", ""))[:180]
    details = redact_approval_display(str(tool.get("rawInput") or ""))[:1600]
    data = {"command": title, "description": details or "Antigravity requests permission for this operation.",
            "pattern_key": "antigravity-acp:" + operation, "allow_permanent": False, "allow_session": False}
    decision = _await_gateway_decision(session_key, notify, data, identity=operation)
    return decision.get("choice") if decision.get("resolved") else None


def _context(agent, messages):
    from agent.codex_runtime import _codex_developer_instructions
    from agent.codex_runtime_history_seed import render_history_seed
    return "\n\n".join(part for part in (
        _codex_developer_instructions(agent),
        render_history_seed(messages),
    ) if part)


def run_selected_turn(agent, state):
    """Return None when the configured Hermes execution route should handle this turn."""
    selection = CURRENT.get()
    if selection is None:
        return None
    from agent.codex_runtime import (
        _close_codex_session, _consume_user_interrupt, _persist_projected_messages,
        _stored_codex_thread_id, _store_codex_thread_id, _transform_codex_reply, _turn_result,
    )

    workspace, config = selection
    output = TurnOutput(agent._fire_stream_delta,
                        getattr(agent, "tool_start_callback", None) or (lambda *_: None),
                        getattr(agent, "tool_complete_callback", None) or (lambda *_: None),
                        state.turn_id,
                        compaction=getattr(agent, "codex_compaction_callback", None))
    stop_reason, error, attempted = None, None, False
    try:
        if not config:
            raise ACPFailure("Antigravity is unavailable in this Hermes workspace")
        blocks = _prompt_blocks(state.user_message)
        if context := _context(agent, state.messages):
            blocks.insert(0, {"type": "text", "text": context})
        def prepare_handoff():
            # Only retire Codex after ACP accepted the workspace. The next Codex
            # turn must seed its model-side thread from the combined transcript.
            if _stored_codex_thread_id(agent) is not None:
                _store_codex_thread_id(agent, None)
                if _stored_codex_thread_id(agent) is not None:
                    raise ACPFailure("Hermes could not save the Codex handoff.")
            _close_codex_session(agent)

        attempted = True
        with ACPProcess(config["argv"], workspace, lambda: bool(agent._interrupt_requested),
                        output.update, _approve) as process:
            stop_reason = process.turn(blocks, config.get("mcp_servers") or [], before_prompt=prepare_handoff,
                                       settings=config["settings"])
        if stop_reason not in {"end_turn", "cancelled"}:
            error = "Antigravity ended the turn early (" + str(stop_reason) + ")."
    except InterruptedError:
        stop_reason = "cancelled"
    except ACPFailure as exc:
        error = str(exc)
    except (OSError, KeyError, ValueError, TypeError):
        error = "The official Antigravity ACP connection failed."
    interrupted = _consume_user_interrupt(agent)
    rows = list(output.rows())
    if text := "".join(output.text):
        rows.append({"role": "assistant", "content": text})
    turn = SimpleNamespace(final_text=text, interrupted=interrupted[0] or stop_reason == "cancelled",
                           projected_messages=rows)
    reply = _transform_codex_reply(agent, turn, state.turn_id)
    persisted = _persist_projected_messages(agent, turn, state.messages) if rows else False
    if rows and getattr(agent, "_session_db", None) is not None and not persisted:
        error = "The Antigravity turn could not be saved to Hermes."
    result = _turn_result((turn.interrupted, interrupted[1]), state.messages, api_calls=int(attempted),
                          completed=stop_reason == "end_turn" and not error,
                          error=error, agent_persisted=bool(getattr(agent, "_session_db", None)), **reply)
    if error and not text:
        result["final_response"] = error
        result["failed"] = True
    return result
